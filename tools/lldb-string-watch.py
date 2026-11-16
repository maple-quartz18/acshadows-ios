#!/usr/bin/env python3
"""一条命令复现"std::string 析构释放坏指针"这类崩溃。

背景（已经查实的那次）：
  Mac Catalyst 直启（`main()` 里直接调游戏 entry，见 app/Host/main.m）后约 130 ms，
  ScimitarMain 线程在 `operator delete(void*) +516` 崩溃，x8 = 0xffffdead00000008。
  调用者是 libc++ `std::string` 析构：
      ldursb w8, [x29, #-0x69]   ; 读 capacity 最高位（long/short 标志）
      tbz    w8, #0x1f, skip    ; 短字符串(SSO) 不释放
      ldur   x0, [x29, #-0x80]   ; 长字符串 → data 指针
      bl     __ZdlPv             ; operator delete
  也就是说：某个 std::string 的 data 指针不是合法堆块。

用法：
  python3 tools/lldb-string-watch.py                # 真机 Catalyst 包，自动启动 + 附加 + 抓现场
  python3 tools/lldb-string-watch.py --watch        # 命中后额外给出"下次如何挂 watchpoint"的命令
  python3 tools/lldb-string-watch.py --print-only   # 只打印将要执行的 lldb 命令，不启动任何东西

为什么需要 AC_DEBUG_WAIT：崩溃发生在 entry() 之后约 130 ms，正常启动根本来不及附加 lldb。
脚本会临时 `launchctl setenv AC_DEBUG_WAIT`、启动后在超时前附加，结束时还原环境。
"""
import argparse
import os
import plistlib
import re
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
APP = ROOT / "build" / "DerivedDataCatalyst" / "Build" / "Products" / "Debug-maccatalyst" / "ACShadows.app"
GAME = Path("/Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents")
BUNDLE_ID = "dev.acshadows.ios"
MODULE_PATH = ROOT / "build" / "generated" / "lldb_string_watch_mod.py"

# lldb 侧的 python 模块。文件名带连字符不能直接 import，所以由驱动脚本写到 build/generated/。
LLDB_MODULE = r'''import lldb

SLOT_OFFSET = 0x80          # 被检查的 std::string 在调用者帧里的位置：fp - 0x80
SCIMITAR = "scimitar.dylib"
_stopped = False


def _process(frame):
    return frame.GetThread().GetProcess()


def _read_u64(frame, address):
    err = lldb.SBError()
    data = _process(frame).ReadMemory(address, 8, err)
    if not err.Success() or len(data) < 8:
        return None
    return int.from_bytes(data, "little")


def _read(frame, address, size):
    err = lldb.SBError()
    data = _process(frame).ReadMemory(address, size, err)
    return data if err.Success() else None


def _frame_fp(frame):
    return frame.GetFP()


def _describe(frame, label):
    proc = _process(frame)
    print("\n=== %s ===" % label)
    thread = frame.GetThread()
    for i in range(min(8, thread.GetNumFrames())):
        f = thread.GetFrameAtIndex(i)
        print("  #%d pc=%#x %s" % (i, f.GetPC(), f.GetFunctionName() or "?"))


def _in_image(target, ptr):
    """用 `image lookup` 判断这个地址是否落在某个已加载镜像里。

    直接遍历 SBModule 的 section 在部分 lldb 版本上会抛 AttributeError，
    而回调里抛异常等于"静默放行"，会让脚本永远等不到现场 —— 所以这里走命令接口。
    """
    interpreter = target.GetDebugger().GetCommandInterpreter()
    result = lldb.SBCommandReturnObject()
    interpreter.HandleCommand("image lookup --address %#x" % ptr, result)
    if not result.Succeeded():
        return None
    output = result.GetOutput() or ""
    if "not in any module" in output:
        return None
    return "image"


def check_delete(frame, bp_loc, internal_dict):
    """断在 operator delete：只有参数"不像堆指针"时才停下来。

    注意顺序：先用纯寄存器判断（不涉及任何 lldb 命令），再查镜像归属。
    `image lookup --address` 在遇到 0xffffdead… 这种非法地址时会失败，
    如果在回调里抛异常，lldb 会静默放行 —— 那样恰好放过唯一有价值的现场。
    """
    global _stopped
    try:
        ptr = frame.FindRegister("x0").GetValueAsUnsigned()
    except Exception as error:
        print("callback 读 x0 失败: %s" % error, flush=True)
        return False

    import os
    verbose = os.path.exists("/tmp/ac_lldb_verbose")
    aligned = (ptr & 0xF) == 0
    poisoned = (ptr >> 48) == 0xFFFF
    suspicious = (not aligned) or poisoned or ptr == 0
    image = None
    if not suspicious:
        try:
            image = _in_image(frame.GetThread().GetProcess().GetTarget(), ptr)
        except Exception as error:
            print("callback 判镜像失败(%#x): %s" % (ptr, error), flush=True)
            image = None
    if verbose:
        print("DELETE x0=%#x aligned=%s poison=%s image=%s"
              % (ptr, aligned, poisoned, image), flush=True)
    if image:
        suspicious = True
    if not suspicious:
        return False
    _stopped = True

    process = _process(frame)
    target = process.GetTarget()
    print("!!! 疑似坏 delete: x0=%#x (未对齐或毒化)" % ptr)
    try:
        print("    lr=%#x fp=%#x" % (frame.FindRegister("lr").GetValueAsUnsigned(),
                                     _frame_fp(frame)))
    except Exception:
        pass

    caller = frame.GetThread().GetFrameAtIndex(1)
    if caller:
        fp = _frame_fp(caller)
        _describe(frame, "崩溃线程")
        # 调用者：取 delete 调用点附近的反汇编
        dispatcher = target.GetDebugger().GetCommandInterpreter()
        dispatcher.HandleCommand("frame select 1", lldb.SBCommandReturnObject(), False)
        if fp:
            slot = fp - SLOT_OFFSET
            print("\n=== 调用者帧里的 std::string 候选 (fp-0x80 = %#x) ===" % slot)
            words = [_read_u64(frame, slot + 8 * i) for i in range(3)]
            if words[0] is None:
                print("  该槽不可读（可能已经被栈重用）")
            else:
                data_ptr, size, capacity = words
                long_flag = bool((capacity or 0) >> 63 & 1)
                print("  data = %#x" % (data_ptr or 0))
                print("  size = %#x" % (size or 0))
                print("  cap  = %#x  (long=%s)" % (capacity or 0, long_flag))
                if data_ptr is not None and (data_ptr & 0xF) != 0:
                    print("  → data 指针未对齐，极可能是把非堆指针当字符串缓冲用了")
                if long_flag and data_ptr and (data_ptr >> 48) == 0xFFFF:
                    print("  → data 指针是毒化值：对象已被释放过（double free 倾向）")
        dispatcher.HandleCommand("bt 12", lldb.SBCommandReturnObject(), False)
        dispatcher.HandleCommand("register read x0 x1 x8 x9 x19 x20 x21", lldb.SBCommandReturnObject(), False)
        dispatcher.HandleCommand("disassemble -c 6 -s $pc - 24", lldb.SBCommandReturnObject(), False)
    return True


def _module_base(target, name=SCIMITAR):
    for i in range(target.GetNumModules()):
        module = target.GetModuleAtIndex(i)
        if module.GetFileSpec().GetFilename() == name:
            return module.GetObjectFileHeaderAddress().GetLoadAddress(target)
    return None


def fault_loop(debugger, command, result, internal_dict):
    """把断点下在"崩溃那条指令"本身（operator delete +516），绕开所有入口拷贝。

    为什么需要它：`breakpoint set -r "operator delete"` 只覆盖了 12 个符号入口，
    但崩溃那条调用链始终没经过它们（38 次命中全是 x0 对齐的合法堆指针）。
    断在指令级就能确认这条调用到底从哪个入口进来，并顺便标记 x0 的归属段。
    """
    debugger.SetAsync(True)
    target = debugger.GetSelectedTarget()
    process = target.GetProcess()
    # 用正则断点拿到所有"operator delete"入口的运行时地址，再各 +516。
    # 直接 FindSymbols 拿不到这些局部符号（它们的名字是 _ZdlPv 之类的 mangled 名）。
    entry = target.BreakpointCreateByRegex("operator delete")
    faults = []
    for index in range(entry.GetNumLocations()):
        location = entry.GetLocationAtIndex(index).GetAddress()
        module = location.GetModule()
        if not module:
            continue
        if module.GetFileSpec().GetFilename() != "scimitar.dylib":
            continue                      # 只看游戏自己那份，别管系统 libc++ 的同名函数
        symbol = location.GetSymbol()
        name = (symbol.GetName() or "") if symbol else ""
        if not name.startswith("operator delete"):
            continue                      # 排掉 operator new 之类的近名符号
        address = location.GetLoadAddress(target)
        if address != lldb.LLDB_INVALID_ADDRESS:
            faults.append(address + 516)
    target.BreakpointDelete(entry.GetID())
    if not faults:
        print("没有解析到 operator delete 入口（scimitar 还没加载？）", flush=True)
        return
    for fault in faults:
        target.BreakpointCreateByAddress(fault)
    print("崩溃指令断点 %d 个（operator delete +516）" % len(faults), flush=True)
    interpreter = debugger.GetCommandInterpreter()
    import time
    while True:
        process.Continue()
        for _ in range(400):
            if process.GetState() != lldb.eStateRunning:
                break
            time.sleep(0.05)
        if process.GetState() == lldb.eStateExited:
            print("进程退出（没命中崩溃指令）", flush=True)
            return
        if process.GetNumThreads() == 0:
            print("进程消失（崩溃）", flush=True)
            return
        culprit = None
        for index in range(process.GetNumThreads()):
            candidate = process.GetThreadAtIndex(index)
            if candidate.GetStopReason() != lldb.eStopReasonNone:
                culprit = candidate
                break
        if not culprit:
            continue
        frame = culprit.GetFrameAtIndex(0)
        print("\n=== 命中崩溃指令 ===", flush=True)
        _print_backtrace(culprit, 10)
        try:
            x0 = frame.FindRegister("x0").GetValueAsUnsigned()
            x8 = frame.FindRegister("x8").GetValueAsUnsigned()
            print("   x0=%#x x8=%#x" % (x0, x8), flush=True)
            out = lldb.SBCommandReturnObject()
            interpreter.HandleCommand("image lookup --address %#x" % x0, out)
            print("   x0 归属: %s" % (out.GetOutput() or "").strip(), flush=True)
            out = lldb.SBCommandReturnObject()
            interpreter.HandleCommand("memory region %#x" % x0, out)
            print("   x0 区域: %s" % (out.GetOutput() or "").strip().splitlines()[:3], flush=True)
        except Exception as error:
            print("   读寄存器失败: %s" % error, flush=True)
        return


def _print_bt(thread, depth=10):
    print("   thread=%s" % (thread.GetName() or "?"), flush=True)
    for i in range(min(depth, thread.GetNumFrames())):
        frame = thread.GetFrameAtIndex(i)
        print("   #%d pc=%#x %s" % (i, frame.GetPC(), frame.GetFunctionName() or "?"), flush=True)


def init_loop(debugger, command, result, internal_dict):
    """检查 AE_MemoryWrapper_* 到底有没有被调用、谁调的、参数是什么。"""
    debugger.SetAsync(True)
    target = debugger.GetSelectedTarget()
    process = target.GetProcess()
    entry = target.BreakpointCreateByRegex("AE_MemoryWrapper")
    locations = entry.GetNumLocations()
    print("AE_MemoryWrapper 断点 %d 个位置" % locations, flush=True)
    import time
    seen = 0
    while True:
        process.Continue()
        for _ in range(400):
            if process.GetState() != lldb.eStateRunning:
                break
            time.sleep(0.05)
        if process.GetState() == lldb.eStateExited:
            print("进程退出（共命中 %d 次）" % seen, flush=True)
            return
        if process.GetNumThreads() == 0:
            print("进程消失（崩溃），共命中 %d 次" % seen, flush=True)
            return
        culprit = None
        for index in range(process.GetNumThreads()):
            candidate = process.GetThreadAtIndex(index)
            if candidate.GetStopReason() != lldb.eStopReasonNone:
                culprit = candidate
                break
        if not culprit:
            continue
        frame = culprit.GetFrameAtIndex(0)
        name = frame.GetFunctionName() or "?"
        seen += 1
        print("\n=== 命中 %d: %s ===" % (seen, name), flush=True)
        _print_bt(culprit, 8)
        try:
            print("   x0=%#x x1=%#x x2=%#x x8=%#x"
                  % (frame.FindRegister("x0").GetValueAsUnsigned(),
                     frame.FindRegister("x1").GetValueAsUnsigned(),
                     frame.FindRegister("x2").GetValueAsUnsigned(),
                     frame.FindRegister("x8").GetValueAsUnsigned()), flush=True)
        except Exception:
            pass


def _print_string(frame, process, slot):
    """把槽里的 std::string 三字和内容都打出来。

    libc++ 版式（arm64）：
      长字符串：data@[0], size@[8], cap@[16]（cap 最低位 = 1 表示 long）
      短字符串：字符直接放在 [0..22]，size 放在 [23]
    所以"是不是长字符串"要看 cap 的最低位，而不是最高位。
    """
    err = lldb.SBError()
    raw = process.ReadMemory(slot, 24, err)
    if not err.Success() or not raw or len(raw) < 24:
        print("   slot-> 读不出来", flush=True)
        return
    data_ptr = int.from_bytes(raw[0:8], "little")
    size = int.from_bytes(raw[8:16], "little")
    cap = int.from_bytes(raw[16:24], "little")
    is_long = cap & 1
    text = ""
    if is_long and data_ptr and size < 4096:
        blob = process.ReadMemory(data_ptr, size, err) if size else b""
        if err.Success() and blob:
            text = bytes(blob).decode("utf-8", "replace")
    else:
        text = bytes(raw[:23]).split(b"\x00")[0].decode("utf-8", "replace")
    print("   slot-> data=%#x size=%#x cap=%#x long=%d  text=%r"
          % (data_ptr, size, cap, bool(is_long), text), flush=True)


def _print_backtrace(thread, depth=8):
    print("   thread=%s" % (thread.GetName() or "?"), flush=True)
    count = min(depth, thread.GetNumFrames())
    for i in range(count):
        frame = thread.GetFrameAtIndex(i)
        print("   #%d pc=%#x %s" % (i, frame.GetPC(), frame.GetFunctionName() or "?"), flush=True)


def watch_loop(debugger, command, result, internal_dict):
    """按"每次调用"重挂 watchpoint，抓到崩溃前最后那次调用的栈槽。

    不能靠在入口回调里 step-inst：lldb 在回调里单步会重入断点、输出全是噪声。
    直接断在 base + 0x1b741cc + 36（序言执行完、x29 = sp 已生效）就绕开了这件事。
    """
    debugger.SetAsync(True)
    target = debugger.GetSelectedTarget()
    process = target.GetProcess()
    base = _module_base(target)
    if not base:
        print("找不到 scimitar.dylib", flush=True)
        return
    body = target.BreakpointCreateByAddress(base + 0x1b741cc + 36)
    print("函数体断点已设置（每次调用都会重挂 watchpoint）", flush=True)
    interpreter = debugger.GetCommandInterpreter()
    import time
    arms = 0
    hits = 0
    while True:
        process.Continue()
        # 不用 SBListener：批量模式里事件会被 CLI 那套监听器吃掉，
        # WaitForEvent 只会超时。这里改成轮询进程状态，简单可靠。
        for _ in range(400):
            if process.GetState() != lldb.eStateRunning:
                break
            time.sleep(0.05)
        state = process.GetState()
        if state == lldb.eStateExited:
            print("进程退出", flush=True)
            return
        if state != lldb.eStateStopped:
            continue
        thread = process.GetSelectedThread()
        frame = thread.GetFrameAtIndex(0)
        reason = thread.GetStopReason()
        if reason == lldb.eStopReasonBreakpoint:
            fp = frame.GetFP()
            arms += 1
            for _ in range(target.GetNumWatchpoints()):
                previous = target.GetWatchpointAtIndex(0)
                if previous and previous.IsEnabled():
                    target.DeleteWatchpoint(previous.GetID())
            out = lldb.SBCommandReturnObject()
            interpreter.HandleCommand("watchpoint set expression -s 8 -w write -- %d"
                                      % (fp - SLOT_OFFSET), out)
            print("ARM #%d fp=%#x slot=%#x" % (arms, fp, fp - SLOT_OFFSET), flush=True)
        elif reason == lldb.eStopReasonWatchpoint:
            hits += 1
            print("\n=== WATCH HIT #%d (arm #%d) pc=%#x %s ==="
                  % (hits, arms, frame.GetPC(), frame.GetFunctionName() or "?"), flush=True)
            _print_backtrace(thread, 6)
            # 命中时把槽里刚写进去的三字打印出来（data/size/cap）
            slot = (frame.GetFP() or 0) - SLOT_OFFSET if frame.GetFP() else None
            if slot:
                _print_string(frame, process, slot)
        else:
            if process.GetNumThreads() == 0:
                print("\n!!! 进程消失（崩溃），exit=%d" % process.GetExitStatus(), flush=True)
                return
            print("\n!!! 停止原因 %d（多半就是崩溃），现场：" % reason, flush=True)
            culprit = thread
            for index in range(process.GetNumThreads()):
                candidate = process.GetThreadAtIndex(index)
                if candidate.GetStopReason() != lldb.eStopReasonNone:
                    culprit = candidate
                    break
            _print_backtrace(culprit, 10)
            frame = culprit.GetFrameAtIndex(0)
            try:
                print("   x0=%#x fp=%#x pc=%#x" % (frame.FindRegister("x0").GetValueAsUnsigned(),
                                                   frame.GetFP(), frame.GetPC()), flush=True)
            except Exception:
                pass
            return
'''

LLDB_SCRIPT = """
command script import {module}
breakpoint set --shlib scimitar.dylib -r "operator delete"
breakpoint command add -F lldb_string_watch_mod.check_delete 1
continue
bt 10
frame select 1
register read x0 x1 x8 x9 lr fp
disassemble -c 8 -s '($pc - 32)'
memory read --format x --size 8 --count 3 '($fp - 0x80)'
quit
"""

# --arm-watch 用：把事件循环交给模块里的 watch_loop，由它按"每次调用"重挂 watchpoint。
LLDB_ARM_SCRIPT = """
command script import {module}
script lldb_string_watch_mod.watch_loop(lldb.debugger, "", None, None)
quit
"""

LLDB_FAULT_SCRIPT = """
command script import {module}
script lldb_string_watch_mod.fault_loop(lldb.debugger, "", None, None)
quit
"""

LLDB_INIT_SCRIPT = """
command script import {module}
script lldb_string_watch_mod.init_loop(lldb.debugger, "", None, None)
quit
"""


def write_module():
    MODULE_PATH.parent.mkdir(parents=True, exist_ok=True)
    MODULE_PATH.write_text(LLDB_MODULE)
    return MODULE_PATH


def app_binary():
    return APP / "Contents" / "MacOS" / "ACShadows"


def set_env(key, value):
    subprocess.run(["launchctl", "setenv", key, value], check=False)


def unset_env(key):
    subprocess.run(["launchctl", "unsetenv", key], check=False)


def launch(wait_seconds):
    """用 open 启动（终端直接 exec 拿不到前台状态，viewDidAppear 不会来）。"""
    marker = Path.home() / "Documents" / "ac-launch-marker"
    if marker.exists():
        marker.unlink()
    set_env("AC_GAME_ROOT", str(GAME))
    set_env("AC_DEBUG_WAIT", str(wait_seconds))
    subprocess.run(["open", "-n", str(APP)], check=True)
    for _ in range(40):
        subprocess.run(["sleep", "0.25"], check=False)
        result = subprocess.run(["pgrep", "-f", "Debug-maccatalyst/ACShadows.app"],
                                capture_output=True, text=True)
        if result.stdout.strip():
            return int(result.stdout.split()[0])
    raise SystemExit("启动超时：没找到 ACShadows 进程")


def run_lldb(pid, module, script_text=None):
    script = (script_text or LLDB_SCRIPT).format(module=module)
    with tempfile.NamedTemporaryFile("w", suffix=".lldb", delete=False) as handle:
        handle.write(script)
        script_path = handle.name
    commands = ["lldb", "-b"]
    # attach 需要先进入目标进程，再 source 脚本
    argv = ["lldb", "-b", "-o", "process attach --pid %d" % pid, "-s", script_path,
            "-o", "quit", str(app_binary())]
    print("$ " + " ".join(argv), flush=True)
    result = subprocess.run(argv, capture_output=True, text=True)
    output = result.stdout + result.stderr
    print(output)
    Path(script_path).unlink(missing_ok=True)
    return output


def map_address(value):
    """把崩溃时的 x0（镜像内地址）映射到最近的符号。

    直接解析 Mach-O 的 LC_SYMTAB / nlist_64：`nm -n` 在 189 MB 的 dylib 上要跑几分钟，
    而这里只做一次线性扫描。不依赖 lldb，纯离线，ASLR 无关（用镜像内偏移）。
    """
    import struct
    binary = ROOT / "build" / "game" / "scimitar.dylib"
    if not binary.is_file():
        raise SystemExit("缺少 %s" % binary)
    data = memoryview(binary.read_bytes())
    magic, _, _, _, ncmds, sizeofcmds = struct.unpack_from("<IIIIII", data, 0)
    if magic != 0xFEEDFACF:
        raise SystemExit("不是 64 位 Mach-O: %#x" % magic)
    offset = 32
    symtab = None
    image_base = None
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<II", data, offset)
        if cmd == 0x2:                       # LC_SYMTAB
            symoff, nsyms, stroff, strsize = struct.unpack_from("<IIII", data, offset + 8)
            symtab = (symoff, nsyms, stroff)
        elif cmd == 0x19:                    # LC_SEGMENT_64
            name = bytes(data[offset + 8:offset + 24]).split(b"\0")[0].decode()
            vmaddr = struct.unpack_from("<Q", data, offset + 24)[0]
            if image_base is None or vmaddr < image_base:
                image_base = vmaddr
        offset += cmdsize
    if not symtab or image_base is None:
        raise SystemExit("解析失败：没有 LC_SYMTAB / LC_SEGMENT_64")
    symoff, nsyms, stroff = symtab
    # 运行时地址 → 镜像内偏移（地址低 32 位以上都来自统一的 __TEXT 基址）
    file_offset = value
    if file_offset > 0x1_0000_0000:          # lldb 打的是 vmaddr，带 0x100000000 基址
        file_offset -= image_base
    best = None
    for index in range(nsyms):
        position = symoff + index * 16
        strx, ntype, nsect, ndesc = struct.unpack_from("<IBBH", data, position)
        nvalue = struct.unpack_from("<Q", data, position + 8)[0]
        if (ntype & 0x0E) != 0x0E:           # 只要 N_SECT（已定义）符号
            continue
        if nvalue > file_offset:
            continue
        if best is None or nvalue > best[1]:
            name = bytes(data[stroff + strx:stroff + strx + 200]).split(b"\0")[0].decode("utf-8", "replace")
            best = (name, nvalue)
    if not best:
        return "（没有落在任何符号内，偏移 %#x）" % file_offset
    return "%s + %#x（符号起点 %#x）" % (best[0], file_offset - best[1], best[1])


def latest_fault_value():
    """从最近一次 --catch-fault 的日志里取出 x0。"""
    logs = ROOT / "build" / "logs" / "fault-catch"
    if not logs.is_dir():
        return None
    for path in sorted(logs.glob("run-*.log"), key=lambda item: item.stat().st_mtime, reverse=True):
        for line in path.read_text(errors="replace").splitlines():
            # 优先用 lldb 给出的"归属地址"（已换算成镜像内 vmaddr，不受 ASLR 影响）；
            # 直接拿运行时 x0 会差一个加载基址，映射到符号里会偏出几个 MB 甚至上 GB。
            match = re.search(r"scimitar\.dylib\[(0x[0-9a-f]+)\]", line)
            if match:
                return int(match.group(1), 16), path
        for line in path.read_text(errors="replace").splitlines():
            match = re.search(r"x0=(0x[0-9a-f]+)", line)
            if match:
                return int(match.group(1), 16), path
    return None


def print_watch_hint():
    print("""
手动挂 watchpoint（在命中开始时做，才能抓到"谁写的"）：
  1) lldb -p <pid>
  2) breakpoint set --shlib scimitar.dylib -n ___lldb_unnamed_symbol_101b741cc
  3) continue            # 命中函数入口
  4) thread step-inst -c 3   ; register read fp
  5) watchpoint set expression -s 8 -- '$fp - 0x80'
  6) continue            # 命中时 bt 即写入者
如果第 6 步等到的是崩溃而不是 watchpoint，说明那个槽从未被写过 ——
即 std::string 是**未初始化**的（某条分支跳过了构造函数），问题转为"分支条件被我们的探测值带偏"。
""")


def analyze(output):
    """从一次运行的输出里抽出：重挂次数、命中次数、可疑的长字符串。"""
    arms = len(re.findall(r"ARM #", output))
    hits = len(re.findall(r"WATCH HIT #", output))
    bad = []
    for line in output.splitlines():
        if "slot->" not in line:
            continue
        match = re.search(r"data=(0x[0-9a-f]+) size=(0x[0-9a-f]+) cap=(0x[0-9a-f]+) "
                          r"long=(\d)  text=(\S*)", line)
        if not match:
            continue
        data_ptr = int(match.group(1), 16)
        cap = int(match.group(2 if False else 3), 16)
        is_long = match.group(4) == "1"
        text = match.group(5)
        # 长字符串 + data 不是 16 字节对齐 → 就是那个坏样本
        if is_long and data_ptr and (data_ptr & 0xF) != 0:
            bad.append((line.strip(), text))
    crashed = "进程消失" in output or "停止原因" in output
    return arms, hits, bad, crashed


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--wait", type=int, default=12, help="进游戏前留出的附加窗口（秒）")
    parser.add_argument("--watch", action="store_true", help="命中后打印手动挂 watchpoint 的步骤")
    parser.add_argument("--arm-watch", action="store_true",
                        help="按每次调用重挂 watchpoint，抓崩溃前最后一次调用的栈槽")
    parser.add_argument("--catch-fault", action="store_true",
                        help="直接把断点下在崩溃那条指令（operator delete +516）")
    parser.add_argument("--map-address", default=None,
                        help="把镜像内地址映射到符号，例如 --map-address 0x10cd6d5e1")
    parser.add_argument("--map-last", action="store_true",
                        help="用最近一次 --catch-fault 日志里的 x0 做符号映射")
    parser.add_argument("--init-check", action="store_true",
                        help="检查 AE_MemoryWrapper_* 是否被调用、谁调的、参数是什么")
    parser.add_argument("--print-only", action="store_true", help="只打印将要执行的 lldb 命令")
    parser.add_argument("--repeat", type=int, default=1,
                        help="连跑 N 次（命中次数会在 1~19 之间抖动，多跑几次更容易抓到长字符串）")
    args = parser.parse_args()

    if args.map_address or args.map_last:
        if args.map_address:
            value = int(args.map_address, 16)
        else:
            found = latest_fault_value()
            if not found:
                raise SystemExit("没有找到 --catch-fault 的日志，或日志里没有 x0")
            value, path = found
            print("使用 %s 里的 x0 = %#x" % (path.name, value), flush=True)
        print("映射结果: %s" % map_address(value))
        return 0

    module = write_module()
    if args.print_only:
        print("module:", module)
        script = (LLDB_INIT_SCRIPT if args.init_check else
                  LLDB_FAULT_SCRIPT if args.catch_fault else
                  LLDB_ARM_SCRIPT if args.arm_watch else LLDB_SCRIPT)
        print(script.format(module=module))
        return 0

    logs = ROOT / "build" / "logs" / ("init-check" if args.init_check else
                                      "fault-catch" if args.catch_fault else "string-watch")
    logs.mkdir(parents=True, exist_ok=True)
    summary = []
    for index in range(1, max(args.repeat, 1) + 1):
        print("\n################ 第 %d/%d 次 ################" % (index, args.repeat), flush=True)
        pid = launch(args.wait)
        print("attached target pid=%d" % pid, flush=True)
        try:
            script = (LLDB_INIT_SCRIPT if args.init_check else
                      LLDB_FAULT_SCRIPT if args.catch_fault else
                      LLDB_ARM_SCRIPT if args.arm_watch else None)
            output = run_lldb(pid, module, script)
        finally:
            subprocess.run(["kill", "-9", str(pid)], check=False)
            unset_env("AC_DEBUG_WAIT")
            marker = Path.home() / "Documents" / "ac-launch-marker"
            if marker.exists():
                marker.unlink()
        path = logs / ("run-%d.log" % index)
        path.write_text(output)
        arms, hits, bad, crashed = analyze(output)
        summary.append((index, arms, hits, bad, crashed, path))
        print("→ 本次：重挂 %d 次，watchpoint 命中 %d 次，%s；日志 %s"
              % (arms, hits, "崩溃" if crashed else "未崩溃", path.name), flush=True)
        for line, text in bad:
            print("   ！可疑长字符串 text=%r" % text, flush=True)
            print("     %s" % line, flush=True)

    if len(summary) > 1:
        print("\n================ 汇总 ================")
        print("运行 | 重挂 | 命中 | 崩溃 | 可疑长字符串")
        for index, arms, hits, bad, crashed, _ in summary:
            print("  %d  |  %d  |  %d  |  %s  |  %s"
                  % (index, arms, hits, "是" if crashed else "否",
                     bad[0][1] if bad else "-"))
        total_bad = sum(len(item[3]) for item in summary)
        print("\n可疑样本合计 %d 个；日志目录 %s" % (total_bad, logs))

    if args.watch:
        print_watch_hint()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
