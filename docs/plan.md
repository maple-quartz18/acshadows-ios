# AC Shadows → iPad 移植计划

前置：Mac(Apple silicon) + Xcode 27、iPad(iOS 27, 400 GB 可用)、免费 Apple ID 签名。
不包含任何游戏文件；所有输入来自你本机的 `Assassin's Creed Shadows.app`。

## 当前状态（2026-11-04 05:05）：walk 守卫链推进到 +0x801d5f8，进程首次稳定存活 5 分钟

**-3 之墙已拆除**。lldb（`device select` + `device process attach -n ACShadows`，
注意 devicectl 的 PID 与全局 PID 不同命名空间、进程名为 ACShadows 而非 scimitar）
抓到真凶：reader（scimitar+0x3cb678）的**内联 refill 循环**（不经过独立的
ensure 函数）在流耗尽后的重试不复查边界，游标每次 +0xc 游走过相邻引擎页
（~600KB），compact memmove（reader+0x214）从游走游标搬移时撞守护页。

### 构建期文件补丁（已写入 build/game/scimitar.dylib，随正常签名安装）

| 偏移 | 原指令 | 新指令 | 作用 |
|---|---|---|---|
| 0x161b54-6b | ensure 栈 cookie 检查 | cbnz w21,done / stp xzr×2 / add / stp / nop | 流干时窗口伪造 32 字节零（零=记录终止符） |
| 0x3cb884 | mov x2,x20 | tbnz w20,#31,+0x1c | 负 leftover（游标毒化）跳过 memmove、重同步 |
| 0x3cb8f0 | mov x0,x22 | cbz w20,0x3cb734 | pathA 流干→走 tag-0 终止（游戏自身 EOF 语义） |
| 0x3cb974 | mov x0,x24 | cbz w20,0x3cb734 | pathB 流干→同上 |
| 0x3cb7f4/0x3cb84c | str x26,[x0] | str xzr,[x0] | BigArray 错误码改存 0（空数组语义） |

### 运行期恢复（main.m，全部环境变量开关）

- `AC_FIX_SENTINEL=1`：引擎错误哨兵 0xffffdead0000000N 被解引用时，
  持有哨兵的寄存器指向静态零页重执行（错误降级为空对象）。
- `AC_FIX_BLOB`/`AC_SKIP_*`/`AC_BOOTSTRAP_ENGINE`/OPEN_REDIRECT：见下。
- SIGTRAP 已并入完整转储（65-67 轮曾静默死于 signal 5——包括一次宿主自身
  的 %@/char* 误用 bug，atos 定位后修复）。

### 本轮里程碑

游戏从「2812 行日志 + 卡死在同一崩溃」推进到 **8632 行 + 穿越装载进入
引擎核心**（ScimitarMain 线程到达内存分配器选择/校验代码，
出现 "Invalid pointer not allocated by our allocators" / DLMalloc/TCMalloc/
RPMalloc 字符串）。剩余阻塞为同类引擎错误哨兵族（0xdead0005 BigArray、
0xdead0008 配置等）在不同站点的解引用——FIX_SENTINEL 已能恢复多数，
迭代收敛中。

### walk 守卫链（「无效即钳制/干净中止」，全部文件补丁）

| 站点 | 补丁 | 语义 |
|---|---|---|
| +0x66608 / +0x6660c | `b 0x103955b04` / `b 0x103955b20` | reader#1：cursor < base 时钳制为 base |
| +0x3cb6cc | `b 0x103878a20` | reader#2 同构拷贝，同上 |
| +0x10cdb8 | `b 0x103878a60` | operator new 返回 0：跳过虚调用走干净中止 |
| +0x138de84 | `b 0x103878a80` | 同 callee（0x10053e98c）返回 0，写入 x27 |
| +0x801d5e8 | `b 0x103878b00` | 迭代器索引：`idx >= ([x0+0x40]&0x3fffffff)` 时归零 |

第 87 轮（`/tmp/acpull87/guest-load.log`，20614→24406 行）：
- `+0x801d5f8` 越界读（idx=0x51691、cap=1、addr=0x122010004）**消失**
- 进程在 iPad 上稳定存活 **5 分钟以上**（pid 8747，无新 .ips）
- Loading Thread 有真实推进：2s/10s 在 `+0x801c3d0` 派发链路处理
  `w1=0x41fd`（16893 字节块）→ 30s 已换新 ctx(0x12b693d50) 继续迭代
- 新观察：该 ctx 的 cap=`0x40000`，迭代器逐个虚派发，CPU 32s@30s 采样 →
  需要更长窗口确认是「大循环」还是「容量被污染导致的病理慢循环」

### 下一步

1. 继续迭代：每轮跑 3-5 分钟，统计 FIX_SENTINEL 命中与新崩溃站点的收敛趋势。
2. 若哨兵恢复打满（256 次上限），按站点逐个分析语义（0xdead000N 的 N 对应
   引擎错误码表，reader 附近的 movk #0xdead 序列可全部枚举）。
3. 延长采样窗口（2/10/30s → 2/10/30/60/120s）并记录 Loading Thread 的
   idx/cap，判定 0x40000 容量是真是假，再决定是否给容量本身加钳制。
4. lldb 常备配方：`device select <UDID>` → `device process attach -n ACShadows`
   （配 `--start-stopped` 启动 + 断点 `breakpoint set --shlib scimitar.dylib
   --address <VMA>`，挂起时 pending 断点在 dlopen 后自动解析）。

## 2026-11-04 05:50：黑屏闪退修复——恢复机制默认开启

**用户报障「崩溃黑屏幕」**：第 87 轮进程（devicectl 带环境变量）约 5-8 分钟后
**静默死亡**（无 CRASH 日志、无 .ips，主线程停在 sleep 循环的 SAMPLE 后消失，
疑似 jetsam/看门狗）；用户随后点图标裸启两次，**环境变量全部丢失** → 无
AC_LEAK_DELETE → ScimitarMain 在 `+0x270f8c` 分配器校验崩（哨兵
`0xffffdead00000008`，"Invalid pointer not allocated by our allocators"，
DLMalloc/TCMalloc/RPMalloc 字符串可见）→ 黑屏闪退。

### 修复：开关默认全开（`ACEnvOn`）

[main.m](file:///Volumes/LexarSSD/Applications/acshadows-ios/app/Host/main.m) 新增
`ACEnvOn()`：未设置=开，显式 `=0` 才关（保留 A/B 能力）。10 个恢复开关全部
迁移：LEAK_DELETE、BOOTSTRAP_ENGINE、OWN_SIGNALS、FIX_SENTINEL、FIX_NULL、
FIX_BLOB、SKIP_SELECT、SKIP_HTTP、SKIP_IOKIT、FORCE_RETRY。

**关键坑**：改 `app/Compat/ACAppKit.m` 后必须重跑
`python3 tools/ios_compat.py`——Xcode 工程引用的是 `build/game/MacCompat.framework`
**预编译框架**，`ios_build.py` 只拷贝签名不重编；签名会刷新二进制 mtime，
造成「已重建」的假象（第 88 轮因此 BOOTSTRAP 仍走旧逻辑，靠反汇编
`cset w23,eq` vs `ldrb+cmp #0x30` 才定位）。

### 第 89 轮验证（无环境变量启动，等效点图标）

- LEAK / SIGNALS / BOOTSTRAP×4（EngineCaps+PlayerOptions）/ MARKER 全部自动生效
- **0 CRASH**，`+0x270f8c` 消失；Loading Thread 正常走（cpu 10.9s→32.8s）
- 点图标与 devicectl 启动行为现已一致

### 遗留（下一迭代）

1. **第 87 轮进程的静默死亡**：~5-8 分钟、无日志无 .ips。方向：jetsam 内存
   击穿（查 JetsamEvent）/ 看门狗。长跑观察第 89 轮进程是否同样死法。
2. 主线程长期停在 `scimitar+0x2c12588` 的 sleep 循环（MacCompat usleep），
   Loading Thread cap=0x40000 的迭代是否病理慢循环仍未判定。
3. 补丁 forge 是否真的从未被挂载（见下一节，需动态取证）。

## 2026-11-04 forge 挂载拓扑（静态逆向结论）

用户假设「`boot_patch_01/02` 从未被打开 = 黑屏根因」，本轮做静态验证，结论如下。

### 全库只有 3 个 Mount 调用点

对 `0x1023d23b8`（真正的 `Mount(name, result, flags)`）做全量 BL 扫描，只有：

| 调用点 | 所在函数 | 含义 |
| --- | --- | --- |
| `0x1023cff44` | `0x1023cff10` MountBootWrap | boot 挂载包装 |
| `0x10669b8b8` | `0x10669b734` | 未命中已挂载列表时，直接挂载该名字 |
| `0x10669bb6c` | `0x10669b734` | 遍历「父 bigfile 的头部子项列表」逐个挂载 |

`MountBootWrap` 本身只有两个调用者：`0x1023cf95c`（启动序列）与 `0x102d06ee8`。
**因此除 boot 外的所有 forge（含全部 `*_patch_*`）只能经由 `0x10669b734` 挂载。**

### 挂载名的来源（两层，均为运行时）

1. **boot**：硬编码 `format("%s_%s", 平台名, "boot")` → `MacOS_boot`
   （`0x1023cf938`–`0x1023cf95c`）；每次 Mount 再派生 `<name>_ext`（`0x1023d2440`–`0x1023d247c`）。
2. **其余**：`0x10669b734` 内部
   - 先检查全局「已挂载」标志 `0x10ce39720`，未挂载则直接返回 -1（`0x10669b764`）；
   - `0x10329acb8` 用 `0x102078744`（返回平台名）＋ `0x102078790`（由世界对象取组名）拼出
     `数据名 = 平台 + "_" + 组`（拼接格式 `0x10a88c927 = "_%s"`）；
   - `0x10663f7dc` 在已挂载 bigfile 列表里查找该名字（内部走文件系统 vtable `+0x128`，
     再与 `[entry+0x20]` 的名称比较）；
   - **命中** → `0x106640e28` 读该 bigfile 的头部、`0x106641168` 把头部里的
     **子 bigfile 名字列表**拷出 → 循环 `Mount` 每一个（`0x10669bb6c`）；
   - **未命中** → 直接 `Mount` 该名字（`0x10669b8b8`），**不会**展开任何子项。

### 由此回答两个问题

- **挂载列表来自何处**：不是配置文件。全库无 `patch_`/`_patch`/`FileToChunk` 字面量，
  `DataMacOS_boot.forge` 头 64KB 与尾 4MB 也找不到任何 `*_patch_*` 明文；
  唯一列出补丁名的文本是 `streaminginstall.ini`（App Store 分块清单，chunk 4 = patch+字体）——
  它是给系统安装器用的，游戏二进制里没有解析它的代码。**所以补丁 forge 名只能来自
  父 bigfile 的头部子项列表（运行时数据），而不是代码拼出的名字。**
- **是否需要 manifest walk 先成功**：**是，结构上是硬前置**。`0x10669b734` 的子项挂载
  完全建立在 `0x106640e28`（读头部）+ `0x106641168`（取子项列表）成功返回之上；
  一旦头部读取返回空列表，循环体一次都不执行，补丁 forge 永远不会被 Mount，
  也就不会出现任何 open/openat 调用。

### 尚未证明的部分（需动态）

头部读取失败是否会真实发生、失败点是否落在我们加的 5 个钳制守卫
（`0x66608/0x6660c`、`0x3cb6cc`、`0x10cdb8`、`0x138de84`、`0x801d5e8`）里，
静态无法判定。动态取证配方（设备需解锁）：

```
xcrun devicectl device process launch --device YOUR_DEVICE_UDID \
  --terminate-existing --environment-variables '{"AC_TRACE_OPEN":"1"}' dev.acshadows.ios
```

注意开关是 `AC_TRACE_OPEN`（不是 `AC_LOG_FILES`；后者属于未被宿主使用的
`tools/ACFileAudit.m`）。`TRACE_OPEN` 上限 3000 行、只记录 `dladdr` 含 `scimitar` 的调用方。
判据：日志中出现 `DataMacOS_boot_patch_01.forge` 的 open → 引擎确实会请求补丁 forge，
问题在其后的头部解析；完全没有 → 头部子项列表为空，即 walk 未成功。

### 动态取证结果（2026-11-04 14:02–14:10，AC_TRACE_OPEN=1 轮次）

- 4 分钟窗口内：`TRACE_OPEN` 仅 2 条（`ACShadows.ini`×2，直接命中容器路径），
  `OPEN_REDIRECT` 仅 2 条（`DataMacOS_boot.forge`×2，bundle 绝对路径 → 容器重定向），
  **0 个其他 forge、0 个补丁 forge、0 崩溃**。
- 注意 `ac_open` 的重定向分支会提前 return，跳过 TRACE_OPEN 记录——所以
  OPEN_REDIRECT 的 2 条就是 open 的全部 forge 请求，两者互补不遗漏。
- 结论：**引擎在打开 boot.forge 后再未发起任何 forge 打开**。结合静态拓扑
  （子项挂载完全依赖 `0x106640e28`/`0x106641168` 的头部读取），判定为
  **头部子项列表为空/walk 未走到**，而不是「请求了补丁 forge 但打开失败」。

### walk 不终止机制（2026-11-04 下午，反汇编 + 双轮 CPU 采样闭环）

新日志（重启后 pid 9618 轮）与死亡轮（pid 9603）行为一致：Loading Thread
以 100% 单核（每 60s 采样 +60s CPU）无限空转，MAP `known=` 全程冻结，
死亡轮烧到 632s CPU 被系统击杀，新轮烧到 1351s+ 仍存活。反汇编定案：

- **walk = 分段流读取器**：`0x10801d8c0`（F2）按字节消费 manifest 流，
  窗口耗尽时调 `0x10801d554`（refill 迭代器）：`[x0+0x88]`=段号 idx，
  `[x0+0x40]&0x3fffffff`=段数 cap（实测 0x40000），`[x0+0x38]`=段表
  （每段 8 字节：word0=窗口长度，word1=文件偏移），经 `[x0+0x30]->vt+0xb0`
  虚调用按偏移装载数据。bit4（`[x0+0xd1]`）是「本段已推进」闩锁。
- **越界即回卷（我们的守卫缺陷）**：消费者 desync 后越过流尾，refill 在
  idx=cap 时原本 OOB 读（旧崩溃点 `+0x801d5f8`——证明早期轮次几分钟内就能
  走完一遍）；我们的索引守卫把 idx 归零 → 流被**倒回段 0 重走整遍**，
  消费者拿到新鲜合法数据，永不停止。100% CPU + 零分配 + 零 I/O 阻塞
  （重走已驻留数据）与观测完全吻合。
- **结果链**：walk 永不完成 → `0x106640e28`/`0x106641168` 不产出子 forge
  列表 → `0x10669bb6c` 子挂载循环不执行 → 补丁 forge 0 次 open → 黑屏；
  数分钟后进程被静默击杀（a9 复现，击杀时刻不定）。

修复方向（下一迭代，两处配合）：
1. trampoline `0x103878b00` 的越界分支从「idx=0」改为跳 `0x10801d59c`
   （空窗口+返回），消除回卷；
2. F2 在 refill 后若窗口仍为空（cursor==limit）则短读返回（需在
   `0x10801db08` 后加微型 trampoline：cmp cursor/limit，相等跳 `0x10801d928`
   返回），让消费者拿到干净 EOF 而非垃圾数据——期望引擎按 EOF 正常收尾
   manifest 并进入挂载阶段。病根（desync 本身）仍需沿
   `0x138dc8c → 0x10053e98c` 的记录解析继续追。

### 修复落地与结果（2026-11-04 下午，两处补丁已部署）

补丁内容（全部经字节级验证 + objdump 复核）：
- Fix 1 @`0x103878b14`：`b 0x10801d59c`（空窗口+返回），`0x103878b18` nop
  ——refill 越界不再把 idx 归零，消除回卷。
- Fix 2 @`0x103878b40`（新 trampoline）：`cmp w8,w9; b.eq 0x10801d928;
  b 0x10801d904`，入口 `0x10801db10 → b 0x103878b40`——F2 refill 后窗口
  仍空则短读返回。

实测结果（新 bundle 52D650C4 轮）：
- **空转消除**：Loading Thread CPU 从 60s/min 降到 ~0（48ms 后全阻塞）。
- **walk 终止**：Loading Thread tid 更换（1841886→1843591），首个线程
  任务结束退出——manifest walk 不再无限重走。
- **新状态=安静死锁**：全进程所有线程均在内核等待、零 CPU；新 Loading
  Thread 阻塞在 `F1(0x10138dc9c vt+0x48 读字节) → P(0x100063fd0 带计时
  作用域) → W(0x1000dbe94 锁获取慢路径) → pthread wait`，锁对象
  `[x21]+0x1a8`。最可能解释：首个 Loading Thread 走短读异常退出路径时
  **泄漏了这把锁**，后续加载任务永久等锁。
- 补丁 forge 仍未挂载（仍只有 boot.forge×2 重定向），进程存活未崩。

判定：短读语义与流协议不匹配——协议里流的结束靠流内 end-of-data 记录，
不该读到物理尾；消费者把「数据不够」当作「等异步完成」而非 EOF。
**desync（a17）现已是唯一剩余堵点**：要么修 desync 让消费者自然读到
end-of-data 记录，要么找到泄漏的锁/错误路径让短读走正确的清理流程。

下一迭代候选（按性价比排序）：
1. lldb 附加死锁进程（时序已无意义，安全），读锁对象 owner 字段验证
   「tid 1841886 泄漏锁」假设，定位泄漏点的调用链；
2. 沿 `0x138dc8c → 0x10053e98c` 加一次性 PEEK 诊断（崩溃处理器已有
   同款），抓 desync 首次发生时的 cursor/end 与字节现场；
3. 若确认泄漏在 walk 清理路径，在短读返回前补一次锁释放等价物。

### a18 验证结果（2026-11-04 晚，设备实测）：不成立

现场指令两跳解析（`llvm-objdump` + `dyld_info -fixups`）：
- `__text 0x10805e334` → `__stubs 0x10a7ef2d0` → `__la_symbol_ptr 0x10BEE9068`
  → `libc++/__ZNSt3__118condition_variable4waitERNS_11unique_lockINS_5mutexEEE`。
  即 Loading Thread 卡在 `0x1000dbf48` 调的是 **`std::condition_variable::wait`**，
  不是 `std::mutex::lock`（`x0=this` 条件变量、`x1=unique_lock&`）。
- 相邻 stub `0x10805e310` → `0x10BEE8CC0` = `libsystem/_os_unfair_lock_trylock`
  （`0x1000dbec0 this+0x40`），与阻塞点不是同一个原语。

判据：
1. 等待对象是条件变量（`434f4e45` = 条件变量签名+状态位），64 字节内
   **没有任何 tid 形态的值**，不存在"持有者已死"的 owner 字段。
2. 两次转储（2s/10s）该对象 8 个字逐字节相同 → 状态冻结、无人改动。
3. Loading Thread tid 全程恒定（本轮 1878591、上轮 1873136），cpu 只有
   42–43 ms → **没有"首个线程退出→新线程等它的锁"这条链**。
4. `[x21]+0x1a8 = [x21]+0x1a0 = [x21]+0x1b0 = 0` → a18 指名的锁槽为空。

修正结论：这是 **lost wakeup**——Loading Thread 在条件变量上等一次从未到达的
通知（没有加载任务被投递），是流水线停摆的结果，而不是 mutex 被死线程占住。
堵点仍回到 a17 desync（及其后续挂载/任务投递）。

附带修正：`ACWaitTarget` 的锁地址由 `x1` 改为 `x0`（`x1` 实际是 mgen/ugen
组合，如 `0x10100000200`），并给 `libsystem_kernel` 加兜底分支。

### a17 首次空窗口现场（2026-11-04 晚，SPIN 探针 + 段表/缓冲字节）

做法：把 Fix2 的短读分支 `0x103878b4c` 临时写成 `b .`（`0x14000000`）当"穷人断点"，
命中后由 `DumpAllThreads` 的 SPIN 明细一次性打印 walker 字段、段表、两块 256KB 缓冲
的头/尾与"最后一个非零字节偏移"。取证完成后已还原为 `0x151e9377`（`b 0x10801d928`）。

现场（本轮 pid 新起一轮，数据与上一轮逐字节一致）：

```
SPIN pc=scimitar@+0x3878b4c lr=+0x801db00
  x0=x19=walker  x1=x20=0xdb74417c
  字段: cursor(+a8)=0x40000  limit(+98)=0x40000  idx(+88)=1  (+40&0x3fffffff)=1
  +0x30=子对象  +0x38=walker+0x48（段表内联在对象里）  +0x90/+0xa0=两块 256KB 缓冲
SEGTBL @walker+0x48: 0x41f9000123e6 0 0 0 0 0 0 0
  → 唯一一段：len=0x123e6(74614)、offset=0x41f90001；其余 7 段全 0
WIN len=0x40000 cur=0x40000 lastNZ(+90)=0x123e3 lastNZ(+a0)=0x64b6
  → 窗口声明 256KB，实际数据只到 0x64b6（25.7KB），其余 ~230KB 全是 0，游标却已走满
```

调用链（帧指针）：`F2(+0x801db00) ← +0x138dc8c ← +0x555ce8 ← +0x5557f0 ← +0x7fea6d0`，
正是 a17 命名的那处站点。反汇编 `0x138dc38–0x138dc88`：

```
ldr x8,[x20]; ldr x8,[x8,#0x58]; add x1,sp,#0x178; blr   ; 读第 1 个 u32
ldr x8,[x20]; ldr x8,[x8,#0x58]; add x1,sp,#0x17c; blr   ; 读第 2 个 u32
str wzr,[sp,#0x18c]
ldr x8,[x20]; ldr x8,[x8,#0x58]; add x1,sp,#0x18c; blr   ; 读第 3 个 u32
ldr w1,[sp,#0x18c]                                        ; w1 = 0xdb74417c
ldr x8,[x20]; ldr x8,[x8,#0x48]; blr                      ; 按该值"走到流的新位置"
```

结论（a17 定性）：
1. **流只有 1 段**（段表 cap=1，`idx=1` 已等于 cap），段长 `0x123e6` 与 `+0x90`
   缓冲里最后一个非零字节 `0x123e3` 吻合 —— 唯一真实数据段就是这 74.6KB，
   末 3 字节本身是 0。
2. **窗口长度被写成了请求量而不是实到量**：refill 路径 `0x10801da9c–0x10801dabc`
   `str w21,[x23,#0x98]` 用的是"请求的剩余量"，`blr vt+0x68`（真正填充 +0x90 缓冲）
   的返回值被丢弃；实测 limit=0x40000 而有效数据只有 0x64b6 → 消费者把 ~230KB 零
   当成流字节一路吃满窗口。
3. 解析器随后在 `0x138dc60` 读到第 3 个 u32 = `0xdb74417c`（3.43GB，落在 20GB forge
   的合法范围，像"归档内绝对位置"而非"长度"），把它当作流内步进量喂给 `vt+0xb0`，
   窗口已满且无下一段 → F2 空转（无 `b .` 时表现为短读返回后线程转入 condvar 等待）。
4. 因此 **desync 的表现点在第 3 个字段被当作步进量的那一步**，而病根在上游：
   段表只有 1 段、窗口 over-declared（零填充被当作数据）。修窗口上限（用实到长度）
   能先消掉"吃零"，但要让第 3 个字段合法，仍需 stream/段表能表达稀疏跳转。

## 进主菜单的修复方案（2026-11-04，基于 a17 现场）

### 方案要点

a17 现场把问题收敛成两个互斥根因，先用一轮诊断判定，再执行对应修复：

- **R1（分配器）**：段表只注册了 1 段（cap=1、`idx=1`），而文件显然是 20GB 的多段
  bigfile。段注册需要一次 ~256KB 的分配；我们自己在 `0x10cdb8` 加的"new 返回 0 →
  跳过虚调用"守卫会**把失败静默吞掉**，表现就是段表永远只有 1 段，后续变成
  "seek 到 0xdb74417c 失败 → 吃零空转 → 无子 forge → 黑屏"。
- **R2（解析）**：段表本来就只该有 1 段，是 record 解析在 74.6KB 段尾就 desync，
  把第 3 个 u32（0xdb74417c，3.43GB）当流内步进量。

两者都表现为同一个现象，判据见"阶段 1"。

### 阶段 0：窗口诚实化（低风险，必做）

现状：refill 把**请求量**写进窗口上限（`0x10801da9c–0x10801dabc`，`str w21,[x23,#0x98]`），
实测 limit=0x40000 而实到数据只有 0x64b6 → 消费者把 ~230KB 零当流字节吃满窗口，
既烧 CPU 又把游标推到窗口尽头，后续一切判断都失真。

改法（二选一，先确认 `vt+0x68` 语义再定）：

1. 若 `vt+0x68`（填充 +0x90 缓冲）返回实到字节数 → 把 `0x10801dabc` 的
   `str w21,[x23,#0x98]` 改成存返回值（`str w0,[x23,#0x98]`，必要时 `cmp+umin` 兜底）。
2. 若不返回 → 在 code cave（复用 `0x103878b00` 段）加 ~12 条指令：从 limit 往回扫
   最后一个非零字节，把结果写回 +0x98/+0xac。

预期：`cursor==limit` 在真实数据尽头成立 → 我们已部署的 Fix2 返回短读 →
seek 返回 0 → 走既有 a17 守卫（`0x138de84`）→ walk 正常收尾，不再吃零空转。

### 阶段 0 执行结果（2026-11-04 晚）：假设证伪，不做字节改动

按"先确认 `vt+0x68` 语义"执行，结论是 `limit=请求量` **不是缺陷**，"窗口不诚实"
这条前提整条塌掉。证据链（全部静态可复算，无猜测）：

1. **先解析出子对象的类**（此前一直缺这一步）：SPIN 转储的 `SUBOBJ` 首字是 vtable，
   两轮分别是 `0x143acdb30`（base `0x1380f8000`，对应日志 `MAIN_CALL` 第 97181 行）
   与 `0x144dd5b30`（base `0x139400000`，第 100867 行），两轮换算出的**文件偏移完全
   一致 = `0xb9d5b30`**。该 vtable 第 13 槽（`vt+0x68`）= `0x10801c1c4`；
   独立确认：`0x10801d350` 有编译器去虚化比较 `adr x9, 0x10801c1c4` 与
   `[loader]->vt[0x68]`，两者相等才走内联路径。
2. **`vt+0x68` 返回常量 1，不是字节数**。`0x10801c1c4` 本体只有三步：
   `bl 0x10005efd8`（x0 = 全局流对象 `[0x10c51d000+0xe20]`，x1 = 目标缓冲，
   x2 = 请求量）→ `[this+0xac] += 请求量` → `mov w0,#1; ret`。真正拷贝在
   `0x10005efd8`（分段搬运循环：推进源游标 `[obj+0xe0]`、递减余量 `[obj+0xe8]`、
   累加已拷 `[obj+0x28c]`），出口不设 x0，剩余量 w24 也不外传 ——
   **整条链上没有一层暴露"实到字节数"**，所以方案 1（存返回值）无法实现。
3. **`str w21,[x23,#0x98]`（0x10801dabc）是"余量暂存"路径，w21 本身就是精确值**：
   `0x10801da90` 先 `w21 = [sp+0x18] - w19`，其中 `w19 = min(剩余请求, 块大小)`
   （`0x10801da44` csel），所以 w21 = 块大小 − 本次要给的量 = 该次应搬进 bufA 的
   剩余字节数；随后 `vt+0x68(loader, bufA, w21)` 正是按这个量搬。按量写窗口是自洽的。
4. **被抓到的 `cursor==limit==0x40000` 根本不是这条路径**，而是 refill
   `0x10801d554` 的"段耗尽哨兵"：`idx(+0x88)=1 >= cap(+0x40&0x3fffffff)=1` →
   `0x10801d59c: ldr w8,[x0,#0xc8]; cursor=limit=w8`（`+0xc8` 是最大窗口常量，
   `0x10801d334` 用它做"请求不得超过上限"的检查）。哨兵值天然是 cursor==limit
   （可用量 0），拿来和 `lastNZ(+90)=0x123e3/lastNZ(+a0)=0x64b6` 对比，
   是把哨兵误读成"数据窗口上限"。
5. 因此"消费者把 ~230KB 零吃满窗口"的推断不成立：那 0x40000 只是哨兵，不是窗口。
   **阶段 0 不需要任何补丁**（若强上"回扫最后非零字节"的 trampoline，等于在正确代码上
   制造新的截断错误）。

顺带确认已部署守卫现状（第 3 条结论依赖它们）：`0x103878b00`（Fix1）确实用
`idx=[x0+0x88]` 对 `cap=[x0+0x40]&0x3fffffff`，越界跳 `0x10801d59c`（空窗口），
在界内跳 `0x10801d5fc`（原段装载路径，x8 已由 `ldp x8,x10,[x0,#0x30]` 取好）；
`0x103878b40`（Fix2）= `cmp cursor,limit; b.eq 0x10801d928`（短读返回）。

**遗留（交给阶段 2-B）**：读取层 `cbz w0`（`0x10801d9a0`）是死分支（恒为 1），
所以"数据在段尾自然结束"与"搬运被源耗尽截断"在引擎层不可区分 —— 这一层的诚实度
是下一阶段才需要动的东西，且必须和 A3（`0x138dc88`）的现场一起看。

### 阶段 1：一轮打点判定 R1 / R2（关键分叉）

用"brk 探针"替代 `b .` 空转：在宿主 `ACFatalSignalHandler` 里加 SIGTRAP 分支，
打点后 `pc += 4` 跳过 `brk` 继续执行（等于自带 tracepoint，不接 lldb、不空转）。
打三个点（每个只记前 N 次，避免日志膨胀）：

| 点 | 站点 | 记录内容 | 判据 |
|---|---|---|---|
| A1 | `0x10cdb8`（operator new 返回 0 的守卫） | 请求 size、返回地址 | 命中 = **R1 成立** |
| A2 | 段表注册处（写 `+0x88` idx / `+0x48` 条目） | 每次 push 的 (len, off, idx) | 只 push 1 次且 A1 无命中 = **R2 成立** |
| A3 | `0x138dc88`（seek 调用） | 三个 u32 字段 + 当前 cursor/limit | 确认 0xdb74417c 的来处与窗口相位 |

A1 的站点需要先静态确认（`0x10cdb8` 附近是 `b 0x103878a60` 的跳板，真正判零处在
`0x103878a60` 的 trampoline 里）。

### 阶段 2-A：R1 成立时 —— 修分配器

1. 先确认引擎选中的分配器：日志里的 DLMalloc/TCMalloc/RPMalloc 选择串 + `+0x270f8c`
   的校验点在 `AC_LEAK_DELETE` 下的行为。
2. 让大块分配成功：
   - 若是宿主的 `malloc_zone`/`ACLeakDelete` 把大块转到了不可增长的 arena → 在兼容层放行
     ≥1MB 的分配直接走系统 malloc；
   - 若是引擎自带的 arena 上限（64KB/1MB 阈值）在 iOS 上不适用 → 打补丁改阈值。
3. **去掉静默吞**：`0x10cdb8` 守卫保留"干净中止"，但要先记录一次命中，避免再次
   出现"段表只 1 段却查不出原因"。

判据：段表 cap 随读取递增、`idx` 能走到 2 以上；不再出现 0xdb74417c 的 seek。

### 阶段 2-B：R2 成立时 —— 修解析起点

1. 用阶段 1 的 A3 数据算出三个 u32 在流中的绝对位置（`cursor` − 已消费量）。
2. 与 forge 文件同偏移字节对齐（注意段描述里的 offset 是**归档内偏移**，实测该处
   文件字节与缓冲不同 → 内容是解码后的，需要按"解码器输出"对齐，不能直接比对）。
3. 找到三字段结构里真正的"长度/位置"字段，修正字段偏移或宽度（大概率是
   `sp+0x18c` 那个字段取错了槽位）。

### 阶段 3：验收（判定是否到达主菜单）

1. `./tools/devlog.sh pull -k 'OPEN_REDIRECT|TRACE_OPEN'`：出现
   `DataMacOS_boot_patch_01/02.forge`、`boot_metal` 的 open → 子 bigfile 列表已产出。
2. `MAP known=` 是否增长、是否出现 swapchain/render 采样。
3. 截图确认主菜单（而不是黑屏/闪退）。

### 风险与回滚

- 所有改动都是 dylib 字节补丁或宿主 `.m`，逐条可逆；每轮结束记录偏移与原始指令。
- 阶段 0 会让消费者更早拿到 EOF：若上层把"短读"当成致命错误，症状会变成新的崩溃/
  死锁——那说明 R2（解析）才是主线，回到阶段 2-B。

## 阶段 2-B 取证结果（2026-11-05 晚，探针扩充轮：R2 解析 desync 被证伪，真根因指向段表注册）

### 方法
main.m A3 探针扩充（不碰补丁字节）：x20 实测就是 walker 本体，打印 cursor(+0xa8,u32)/
limit(+0x98)/idx/cap、栈上 sp+0x160..0x1a0 全字段、解码流 bufA 头 96 字节。另修一个
SIGTRAP 探针的致命 bug：imageBase 原用 dladdr 缓存，pc 略越界时被错归到 MacCompat
（快照里 `MacCompat+0x39d94c20` 即此 artifact），本轮改用 `_dyld_get_image_name` 精确扫
scimitar 基址。附带：AC_FAKE_CPU=1 A/B 对照 = **无差异**（f178 逐字节相同），CPU/机型
假设排除，desync 完全确定。

### 关键现场（全部来自真机解码流转储）
1. **解码流是明文可读的合法 manifest**：bufA 头部可见
   `[u32 hash][u32 len][u32 skip]` + 名字串（"PlayerOptions"、"PlayerOptions_ImageCalibration"）。
   例：`9104d04e 0b040000 0e000000` = hash=0x4ed00491, len=0x40b, skip=0xe —— 与 A3 栈上
   f178/f17c/f18c **逐字段吻合**，解析器读法（3 次独立 u32 虚调用）完全正确。
2. 前三次 seek（0x16/0xe/0x23）都是合法的小跳转，记录边界推进正常
   （cursor 0xc → 0x426 → 0x456）。
3. 第 4 条记录 `[0xd05f8b01][0x20161][0xdb756100]`：skip=0xdb756100（3.4GB）**不是垃圾，
   是归档内绝对位置**（数据 blob 引用）。seek 后 refill 需要"覆盖该位置的新段"，
   但段表 `cap=1`（唯一一段 = manifest 段 len=0x123e6 @ off=0x41f9）→ 段耗尽哨兵 →
   Fix1 空窗口返回 → walk 终止 → 补丁 forge 永不挂载 → 黑屏。
4. A1_NEWFAIL 的 x21（真实 size 寄存器）= 0xfbf800015a（≈1TB）：分配失败是 walk 终止后
   的下游垃圾，不是 R1 的段表分配失败本体。

### 修正后的根因链
walk 解析正确、seek 合法；**缺的是段表覆盖**：macOS 上段表在 Mount/头部解析阶段被
预填了覆盖全归档的多条段（idx 永远到不了 cap）；iOS 上只有 1 条 → 第一次跨段 seek 就死。
头部解析阶段正是 ensure（0x161b54 伪造零终止）+ reader 三处（0x3cb884/f0/974）补丁的
作用区——**自家补丁提前终止头部解析 → 段表只注册 1 段**是当前最大嫌疑
（补丁注释自述"等价于 macOS 上读相邻 arena 数据后的自然结束"，是模仿未定义行为的
hack；iOS 内存布局不同 → chunk==0 更早出现 → 提前终止）。

### 下一步（待授权/继续）
1. 反汇编 Mount/头部解析（0x106640e28/0x106641168）与段表 push 点，确认 cap 写入者；
2. 给 ensure/reader 补丁路径加 brk 探针（同 A1/A2/A3 手法，构建期文件补丁），
   验证"伪造零终止提前命中"假设；
3. 若证实：改为"流耗尽时先尝试推进下一 chunk，真 EOF 才终止"，或直接还原该四处补丁
   做 A/B（需先从原始 dylib 抄回原指令字）。

### A/B 结果（2026-11-05 晚，还原补丁轮）：自家补丁无罪，是保命的

从 Mac 原版 dylib（同尺寸 214476560B，偏移一致）抄回 4 处原始字节
（ensure@0x161b54 24B + reader@0x3cb884/0x3cb8f0/0x3cb974 各 4B）还原后装机：
- walk 在 **seek#2 之后就 SEGV**：`CRASH signal=11 addr=0xffffdead00000005 code=2
  thread=Loading Thread`（0xdead 毒值 + 尾部小整数 = 引擎自己的"空 chunk"毒标记）。
- 补丁 forge 依旧 0 次打开（OPEN_REDIRECT 仍只有 boot.forge×2）。
- 结论：**ensure/reader 补丁不是 cap=1 的原因，反而在挡毒值解引用**；补丁版
  （活着但黑屏）严格优于还原版（必崩）。已恢复补丁版（seq 8616）。

### 资源侧排除
设备 Documents/ACShadows 下**全部子 forge 在场**（boot_metal/boot_patch_01/
sound_bra/sound_eng_patch_01/sound_ita/sound_spa_patch_01/CrystalCave_dlc…），
Mac 原版 boot.forge = 20683161600B（20.7GB），3.4GB 的 seek 位置合法。

### 根因链最终版（2026-11-05 晚）
解析器正确 + 数据完整 + 资源在场；缺的是 **loader 的 chunk 供应**：walk 的跨 manifest
seek（0xdb756100）需要 loader 提供覆盖该位置的新 chunk；loader 在 iOS 上返回
毒值/0（chunk 不可用）→ 有补丁=walk 安静终止（黑屏），无补丁=SEGV。
下一层问题：**loader 的 chunk 目录从哪来、为什么只认 manifest 段**——沿
`0x10005efd8`（分段搬运循环，源游标 [obj+0xe0]、余量 [obj+0xe8]、已拷 [obj+0x28c]）
与其所属 loader 的 vtable（vt+0xb0 装载）反汇编，找 chunk 目录的构建者；
同时核对 streaminginstall.ini（App Store 分块清单）在引擎里的消费路径——
若引擎按分块状态判断"chunk 未下载"，我们全量拷贝的文件也照样被判缺块。

### streaminginstall 线索（2026-11-05 晚）
- 设备侧 Documents/ACShadows 下补丁 forge 全在场（见上），资源侧排除完毕。
- bundle 的 `streaminginstall.ini` 有 `[FileToChunk]` 段：`DataMacOS_boot.forge=3`、
  各 forge=3、字体=4 —— 文件→chunk 映射。
- 二进制里有字符串 `streaminginstall`（file offset 0xa872967），上下文是
  `quitloading/profilingdatarecorder/streaminginstall/debugwatchdog/watchdogsoftasser…`
  —— 一组子系统名（此前 docs 判断"没有解析它的代码"需修正：至少存在同名模块标识）。
- **主嫌疑升级**：loader 对 0xdb756100 处 chunk 报毒值/0 = "chunk 不可用"。
  App Store 流式安装的可用性判断（分块下载状态）在侧装载环境里大概率返回"未下载"，
  即使文件完整在场。修复方向：找到 chunk 可用性判断点（0x10005efd8 分段搬运循环的
  上游 / loader vtable vt+0xb0 装载链），让"文件在场"覆盖"分块状态"，或
  patch 判空分支恒为可用。与 ensure 补丁的注释（"流耗尽（chunk==0）"）完全互证。

### loader chunk 现场实锤（2026-11-05 晚，A3_LOADER 探针轮）
A3 探针再扩：打印 loader（x20）+0xd8 当前 chunk 对象 / +0xe0 / +0xe8 / +0xf0。
真机数据（seq 8624 轮）：
```
TRAP A3_LOADER chunk=0 srccur=0x82d rem=0x82d base=0x12bf10160   （seek#1 时）
TRAP A3_LOADER chunk=0 srccur=0x804 rem=0x804 base=0x12bf10160   （seek#2 起）
TRAP A3_LOADER chunk=0 srccur=0x804 rem=0x20161d05f8b ...        （hit3/4 rem 被记录数据污染）
```
- **[loader+0xd8] = NULL：loader 根本没有挂任何 chunk 对象**。0x5efd8 搬运循环
  `cbz x20(chunk), 失败分支` 每次都走失败路径。
- walker 仍拿到 74.6KB manifest 数据 —— 来自 base=0x12bf10160 的缓冲（Mount 时
  直读的头部区），与 chunk 体系无关。跨出头部区的 seek 无 chunk 可用 → 毒值/终止。
- rem(+0xe8) 在 hit3/4 变成 0x20161d05f8b = 记录字段拼接值 —— 该槽位被解析数据污染，
  或 +0xe0/+0xe8 语义与假设有出入（下轮核对）。
- **定案**：不是"分块状态判未下载"，而是 **loader 的 chunk 目录整个为空**——
  Mount/头部解析阶段从未建立任何 chunk。macOS 上该目录由头部解析填充
  （覆盖全归档），iOS 上这一步没发生。

### 下一轮主攻（唯一堵点）
1. 反汇编 Mount 链 `0x106640e28`（读头部）/`0x106641168`（取子项列表）与
   chunk 目录构建函数（找写 [loader+0xd8] 的代码），确认 chunk 目录的预期来源；
2. 判定"目录为空"是头部解析提前终止（老 ensure 时代的 bug 遗留？）还是
   目录构建路径在 iOS 上根本没被调用；
3. 修复形态二选一：修目录构建；或宿主侧造 chunk 目录（仿 macOS 数据喂给 loader）。
   注意 0x5efd8 失败分支 `cbz x20,#304`（0x5f06c→0x5f19c）可作探针位。

### macOS 目标状态锚定（2026-11-05 晚，opensnoop 实测：docs/opensnoop-acshadows-20261105.md）
用户在 Mac 真机上抓的主菜单 opensnoop 给出决定性时间线：
- **fd 11-16**：`shared_00` 组先挂（本体/_metal/_sound_eng/_patch_01/_sound_eng_patch_01/02）；
- **fd 17**：`boot.forge` open → **fd 18-25 立即**连续 open 全部 8 个子包
  （boot_metal/boot_sound/boot_sound_eng/boot_patch_01/boot_patch_02/
  boot_sound_patch_01/boot_sound_eng_patch_01/02）——**子项枚举发生在父包 open 之后、
  任何深度 seek 之前，且一次头部解析内完成**（含 chunk 目录构建）；
- 对照 iPad：boot.forge open（OPEN_REDIRECT×2）后 0 个子包打开，walk 死在第一次跨区
  seek（0xdb756100 = 头部深处的子项/chunk 表位置）。
- **定准分叉点**：macOS 的 loader 在头部解析内就能服务跨区 seek（chunk 目录当场建好）；
  iPad 的 loader 不能。结合 A/B（还原补丁也死）→ 排除"自家补丁截断"，指向
  **头部解析读取层在 iPad 上的特有失败**（如实到字节数语义/一次 read 的行为差异）。
- 次要：`Options.sav` 路径含双斜杠（`saves//Options.sav`，拼接残留），移植存档路径时
  保持同样行为；`benchmark_session_results.bin`（魔数 ffc3f41d，明文跑分结果）与存档无关。

## 2026-11-04 日志拉取快路径（tools/devlog.sh）

实测瓶颈不在 devicectl 传输（3.15MB 仅 0.17s），而在：
1. idevicesyslog 不带过滤 = 洪水（10s 产出 12,582 行 / 1.83MB，相关率 0.33%）且流式挂住；
2. guest-load.log 累积 14+ 轮历史（51k 行），每轮全量重读，本轮增量其实只有 ~3.6k 行；
3. 旧流程一次日志检查要 5–8 条独立命令（往返/授权开销以分钟计）。

`tools/devlog.sh`（用法见脚本头注释）：`pull [-k 关键词]` 拉取+只出本轮增量+可选过滤、
`tail [N]`、`syslog [秒]`（限时+进程/jetsam 过滤，10s 只出 402B）、`alive`（存活+尾部快照）。
单命令 0.37s、输出 6 行/616B，关键信息（TRACE_OPEN/OPEN_REDIRECT/CRASH）经 diff 验证无丢失。

## 已落地的机制（历史）

- `AC_BOOTSTRAP_ENGINE=1`：宿主在游戏 run loop 里替引擎构造 EngineCaps/PlayerOptions
  单例（USHttpEngine 线程空指针崩溃 33→0）。注意：调试器附加会改变时序，
  引导构造可能提前触发引擎分配器的 brk（x23 null）——调试时可不带此开关。
- `AC_TRACE_OPEN=1` + OPEN_REDIRECT：scimitar 的 open/fopen 全量追踪；macOS bundle
  `Resources/` 路径自动改写到容器 `Documents/ACShadows/`（DataMacOS_boot.forge 等全部命中）。
- `AC_FIX_BLOB=1`：blob 加载器打开失败时的 NULL 解引用恢复。
- 崩溃处理器 PEEK：memcmp 家族崩溃时转储比较双方/游标/引擎页头尾/流对象/ctx 字节。
- 设备资源自检：`AC_HASH_BOOT=1` 输出 boot.forge 分片 SHA-256（已验证与本地一致）。
- 设备曾有 148 个 Zero KB 资源（ShaderData.bin/全部字体/视频/forge 补丁）已重推修复。

## P0 环境与指纹（已完成）

- [x] 二进制指纹（`data/acshadows.json`）
- [x] 资源清单（`data/resources.json`，163 项 / 170.6 GB）
- [x] 平台判定：`platform 1 (macOS)`、`arm64`、链接 AppKit（不是 Designed for iPad）
- [x] 能力摸底：Metal 4 + MetalFX Temporal（无帧生成）
- [x] Mac 侧离线模式验证：可达性伪造 + connect 拦截 → 游戏进入离线分支

## P1 宿主 app 重打包（下一步）

目标：把 `scimitar`（MH_EXECUTE）作为宿主可执行文件重打包为 iOS app，先让它**能启动到第一帧**。

要点：
1. 生成 iOS 目标 app bundle：`Info.plist`（`MinimumOSVersion 17.0+`、`CFBundleExecutable=scimitar`）
2. 主二进制改 `LC_BUILD_VERSION` 平台 macOS→iOS（或改用 `LC_VERSION_MIN_IPHONEOS`），保留 arm64
3. 重定向 `Contents/MacOS` 下的 dylib 加载路径，`@rpath` 指向 app 内 `Frameworks/`
4. 先不接 Compat，用最小 stub 观测第一个缺失符号/崩溃点，形成"缺什么补什么"清单

验收：设备上能出现窗口（黑屏可接受），日志能看到引擎初始化。

## P2 AppKit→UIKit 兼容层

复用 emu `app/Compat` 形式：把 `AppKit/Cocoa/Carbon/CoreServices/IOKit` 等按需 shim。

做法：
- 逐个补齐缺失符号，优先 `NSApplication/NSWindow/NSView/NSMenu/NSEvent/NSScreen`
- 输入：`NSEvent` 键盘/鼠标事件映射到触摸（与 P5 合并考虑）
- `GameWindow/GameView` 在 Mac 上是自绘窗口，iOS 端映射到 `UIWindow + CAMetalLayer`

验收：主菜单可用（点击/方向输入有效）。

## P3 资源传输

- 走 USB（AFC），断点续传，逐文件 SHA-256 校验
- 目标容器放 `Library/Application Support/` 或 app 的 Documents（取决于游戏路径解析）
- 全量 170.6 GB，按 ~20–40 MB/s 估算需要数小时

验收：`resources verify` 全通过，游戏能读到 forge 并进主菜单。

## P4 渲染

- Metal 4 on iPadOS 27：先确认 `_MFXTemporalScalingEffectV4` 在 iPad 可用
- 若 MetalFX Temporal 不支持：降级为 `MTLFXTemporalScalerDescriptor` 旧路径，或先关掉上采样跑 native 分辨率
- 分辨率/帧率：iPad 上以 1080p 级别起步，再逐步抬

验收：进游戏世界，画面正确、无 Metal 校验错误。

## P5 输入（触摸覆盖层）

- 左摇杆/右摇杆/ABXY/肩键/LT-RT + 菜单键
- 复用 emu 的 touch overlay 思路（透明覆盖层 + 命中区域映射到虚拟按键/鼠标)

验收：能移动、攻击、开菜单。

## P6 离线与存档

- 离线：复用 `AC_OFFLINE=1` 的三处拦截（可达性/ nw_path / connect）
- 存档：路径适配到 iOS 容器（Mac 上是 `~/Library/Autosave Information/saves`）
- 迁移：把 Mac 存档按 `.sav` 明文 ACDB 直接拷进容器（已验证 Mac 版就是明文容器）

验收：离线进游戏、读档、存档、重启读回。

## 风险清单

| 风险 | 影响 | 处置 |
| --- | --- | --- |
| AppKit 子集过大 | P2 工期不可控 | 只补运行路径实际用到的符号，按崩溃顺序增量补 |
| MetalFX 在 iPad 能力差异 | 画面/性能 | 先关，再逐项开 |
| 170 GB 传输中断 | 部署慢 | 断点续传 + 逐文件校验 |
| 主二进制是 EXECUTE | emu 流程不直接适用 | P1 直接改平台字段 + 重打包 |
| 反作弊/完整性校验 | 启动失败 | 已观察 Mac 版 ad-hoc 可运行；iOS 端先跑通再评估 |

## 2026-11-04 晚：兼容层 H1-H3 重建后启动回归（reportException 风暴）

背景：宿主兼容层第二轮修复（ACAppKit.m H1 setFrame 收敛主队列 / H2 isActive 读缓存 /
M2 主屏 CGRect 锁内拷贝 / contentView 加锁 getter / H3 按返回类型分派的 IMP 模板族 +
resolve 阶段 UNIMPL 打点；ACTouchControls 槽位无条件释放；main.m ACCrashPrepare/
ACCrashWriteSnapshot 崩溃前置快照；ios_compat.py stub 按返回类型分类）。编译 0 error、
签名安装成功，但真机两轮启动（19:27:22 / 19:31:38）一致回归。

现场（run3/run4 各 ~20979 行）：
- `START → LOCALE 对齐/复查` 之后仅 `LOG UNIMPL +[NSApplication reportException:]`
  20976 行；无 PROBE / FRAMEWORKS / LOADED / SIGNALS / MAP；CRASH=0；进程随后静默消失
  （a9 同款系统终止签名）。crash-snapshot.log 已创建但 0 KB——死亡路径没经过信号 handler。
- 风暴约每秒几十到一百多次，量级 ≈ 主线程 runloop 每帧抛一次异常并被上报。

定位链：
- 引导序列 main.m:2373-2377 = ACAlignLocale → ACInstallExceptionLogging →
  @try StageEnvironmentProbes。LOCALE 已打全（ACAlignLocale 完成）；「EXCEPTION 记录
  已安装」（main.m:1059）未打出、PROBE 未打出 → 卡点在 ACInstallExceptionLogging 内部
  或 StageEnvironmentProbes 第一行 MTLCreateSystemDefaultDevice() 之前，日志无法区分。
- `+[NSApplication reportException:]`（类方法）MacCompat 从未实现：ACAppKit.m 无字面
  调用、ACStubs.m 无此 stub。上一构建（18:17）同一调用只出现 1 次 UNIMPL 后继续 →
  调用方是系统侧行为（macabi/Catalyst 风格异常上报），新构建下变成每帧一次。
- H3 的 resolveClassMethod/resolveInstanceMethod（ACAppKit.m:154-168）对每个未实现
  selector 先 ACUnimplemented 打点再 class_addMethod。同一 selector 打点 20976 次 =
  解析未生效或每次消息都走转发，本身即是嫌疑点。
- 设备 iPadOS 27.0（build 24A5355q，iPad Pro 11-inch M5）；scimitar.dylib
  LC_BUILD_VERSION: platform=macOS、minos 17.0、sdk 27.0。

结论：本轮四项验证（启动崩溃/数组推进/触控/前后台）全部失败或未证实；scimitar.dylib
与 6 处补丁字节复核未变（000020d4×3、62000014、9d6de116、e6ab9314）。

待定修复（二选一或先后）：
1. 插桩定位：给 reportException: 的兜底 IMP 打一次异常参数（name/reason/callStack），
   一轮构建拿到"谁在每帧抛异常"。
2. 回退二分：撤销 ACAppKit.m 本轮改动（仓库无 git 提交历史，需手动回退），恢复 18:17
   行为基线再逐项放回。

教训：兼容层改动必须在真机看到 PROBE/FRAMEWORKS/LOADED 三行冒烟通过，再做后续验证。

## Mount 链反汇编定案：chunk 目录为什么为空（2026-11-06，REArm64 字节扫描 + objdump）

**方法**：Hopper 全库分析未完成期间，用 llvm-objdump 定点反汇编 + 全库指令编码扫描
（/tmp/scan_d8*.py、scan_ctor.py，中间产物在 /tmp）。地址=vmaddr（__TEXT base 0x100000000）。

### 结论：Mount 链里根本不存在 [loader+0xd8] 的写入指令

全库四种编码的指针写入盘点（STR imm12 / STUR imm9 / STP pair，非 sp 基址）：

| 形态 | 数量 | 位置 | 语义 |
| --- | --- | --- | --- |
| `str x0, [x0, #0xd8]` | 2 | 0x10a04aeec、0x10a04b38c | 同一类两个 ctor（vtable `0x10bd03818`），+0xd8 自指针 = libc++ 式内嵌 end node（空容器态=自指，**非 NULL**） |
| `stur xzr, [xN, #0xd8]` | 2 | 0x106e70b58、0x106f8f704 | 其他类 ctor 内的零初始化 |

头部解析（0x106640e28）、子项列表搬运（0x106641168）、编排函数（0x10669b43c，
含 0x10669b994/0x10669ba58 两个调用）三个函数体及其周边 **零次 0xd8 访问**。
⇒ chunk 目录不是 Mount 时"写入"的，容器在构造时就已挂好（自指空态），
Mount 只负责向里 append 条目。

### 真正的门：子项 count==0 时整个构建循环被跳过

```
reader+0x44(u32 count, 14bit) / +0x48(数组)   ← 子项列表原本就在 reader 上
0x106641168：把 reader+0x48 的 {ptr,count} 搬到调用者 out 参数
编排函数 0x10669ba5c：
    ldr w8, [sp,#0x38]          ; count
    ubfiz x9, x8, #3, #14       ; count*8
    cbz w9, 0x10669bbfc         ; count==0 ⇒ 构建循环整体跳过
构建循环（0x10669ba98+）：向容器 [x0]=数组 / [x0+8]=count(14bit) 逐条 append
0x10669bbd8（循环收尾处）：movk x28, #0xdead, lsl #32
    ⇒ x28 = 0xffff_0000_dead_0008 哨兵，count==0 路径带着它继续走
```

**0xdead 哨兵与此前 A/B 轮的 `SEGV 0xdead` 崩溃签名吻合**——空列表路径在静态代码里
就有毒指针喂下去，坐实了当年的崩溃机制。

### 定案（候选 A/B 之裁）

- **候选 A 成立（精确化）**：不是"头部解析在半途被掐"这种笼统说法，而是
  **子项 count==0 ⇒ 编排函数跳过 append 循环 ⇒ 目录保持构造时的空态**。
- 候选 B 证伪：编排函数确实被调用并到达了构建点；构建点是被数据（count）跳过的，
  不是没被调用。
- 真机实证方向（下一步）：lldb 断点 0x10669ba58 返回处读 [sp+0x38]——
  若为 0，则沿 reader+0x44 的填充方回溯是哪一次 read 提前返回导致解析得 0 条
  （重点怀疑：读取层"伪造零终止"补丁把子项名表截断）。
- 修复形态随之确定：**不需要伪造目录**——让 count 解析到正确值即可
  （修读取层语义，而非造结构）。

### 附带发现

- `0x10663f7dc` = forge.find_child(name)：子项双表在 forge 对象
  +0x2f8/+0x300(count) 与 +0x31c/+0x324(count)，flag 字节 +0x3c4 选表。
- 二进制 -fno-rtti（vtable[-8]=0），拿不到类名；该类（vtable 0x10bd03818）
  全库无外部 vtable 引用、ctor 无外部 BL 调用者——构造只发生在同 TU 内。
- 工具链备忘：Hopper（REA provider）全库初始分析约 10+ 分钟 CPU（205MB dylib），
  定点 llvm-objdump 可不等它直接干活；`xcrun llvm-objdump -D --start-address …`
  对 stripped Mach-O 可用，`-d` 无符号时输出为空。

---

# ⏸ 项目暂停记录（2026-11-06）

**状态：暂停。** 下一步动作（chunk count 真机实证）尚未执行，核心堵点未解决。

> **2026-11-10 更新：恢复路线变了，先走静态，不要先上真机。**
> Mac 版镜像已归档到 `acst/artifacts/game-binary/scimitar` 并完成 Ghidra 全量分析
> （`acst/artifacts/ghidra-project`，3.5 GB，单函数查询 5 秒）。
> 已验证它与 `build/game/scimitar.dylib` 的 `__TEXT` **同源**：长度同为 189,612,032，
> 仅 3779 字节不同且全在 Mach-O 头 / load commands；抽查
> `0x106640e28`/`0x106641168`/`0x10669ba64`/`0x1002fbe5c` 四处指令字节完全一致。
> 所以本文档里所有 `scimitar+0x…` 地址都能**直接在归档项目里反编译，不需要 iPad**：
>
> ```zsh
> G=$HOME/tools/ghidra_12.1.4_PUBLIC
> cd /Volumes/LexarSSD/Applications/acst
> $G/support/analyzeHeadless artifacts/ghidra-project ACShadows \
>   -process scimitar -noanalysis -scriptPath tools/ghidra \
>   -postScript DumpFunctions.java 0x106640e28 0x106641168 0x10669ba64
> ```
>
> **先查下面「未验证假设」第 1 条**：`reader+0x44` 的 count 是 14bit 压缩，
> 还是位宽/偏移解错了？如果是解错，则**不需要运行期字节级证据，静态即可修**。

## 暂停时的事实基线

| 项 | 状态 |
| --- | --- |
| 数据 | 已按当前 Mac 版重导完毕（用户确认），旧版数据已删除（与现 Mac 版对不上） |
| 宿主 app | 已安装，含空目录门控修复：`PreflightProblem` 忽略点文件与宿主自建 `Resources` 链接 |
| 启动行为 | 空数据时停在首页并输出 `PREFLIGHT SKIP 资源目录是空的`，不再闪退（已实测） |
| 签名 | profile 续期至 2026-11-13；`tools/ios_build.py` 正常管线可用 |
| 数据管线 | 已整理为 docs/data-pipeline.md |
| 核心堵点 | loader chunk 目录为空 / 子项 count 读回 0；未取得运行期字节级证据 |

## 困难总结

### 一、工程摩擦（可解，但持续消耗时间）

1. **174GB 传输 + AFC 单文件通道**：`devicectl copy to` 一次一个文件，无原生断点续传；
   `devicectl` **没有删除命令**，传错东西无法远程清理，只能改宿主代码规避。
2. **免费 Apple ID 约束**：profile 固定 7 天到期；Xcode 账号会话会掉（本次掉过一次）。
   应急绕过已验证：`CODE_SIGNING_ALLOWED=NO` + 沿用旧 profile 手动签名
   （`ios_build.assemble`），可在 profile 未过期时完全脱离账号。

### 二、观测能力不足（最拖慢定位的一类）

1. **崩溃静默**：`SIGNALS 已收回宿主 handler` 之后 crash-snapshot.log 不再写入；
   系统侧也拿不到 `.ips`（本机 CrashReporter/MobileDevice 目录为空）。
   崩溃等于零证据。
2. **lldb 远程附加时序不可控**：必须 attach 后 `sleep 25` 等游戏跑起来，但 Mount
   可能在断点装好前就过去；断点不命中则 `process continue` 永久等待，无输出无超时。
   2026-11-06 的"卡住"就是这么来的：附加 + Mount 竞速失败，而非环境故障。
   另注：`taskpolicy -c user-initiated` 在部分 macOS 版本被拒（需 `-c 40` 或省略），
   会直接报 QoS clamp 解析错误。
3. 结论：**运行期实证通道不可靠**，这是"count 到底读到什么"至今仍为反汇编推断的原因。

### 三、技术核心（唯一真堵点）

1. iPad 上 `[loader+0xd8] = NULL`，`0x5efd8` 搬运循环每次走 `cbz x20` 失败分支；
2. 子项列表 `reader+0x44`(count, 14bit)/`+0x48`(数组) 读回 0 → 编排函数 `0x10669ba64 cbz`
   跳过整个 append 循环 → 带 `0xdead` 哨兵继续 → 与历史 SEGV 签名吻合；
3. macOS 同一代码能在头部解析内建好 chunk 目录并立即服务跨区 seek，iOS 不能
   —— 指向"读取层语义差异（实到字节数 / 单次 read 行为）"，但**尚无字节级证据**。

## 未验证假设（恢复时不得当作结论）

1. count 字段为 14bit 压缩存储，还是位宽/偏移解码错误（读回 0 可能只是解析错）；
2. `[loader+0xe0]/+0xe8` 语义（真机出现过记录字段拼接值 `0x20161d05f8b`，可能被污染）；
3. "chunk 目录构造从未发生" vs "构造了但被提前终止"——两者修复形态完全不同。

## 恢复时的第一步（已定，勿再走弯路）

**放弃 lldb 附加方案**，改用已验证的 brk 穷人断点：在宿主 cave 埋打点，运行期把
count / reader 指针 / 读到的字节数写进 guest-load.log。零附加、零竞速，一次启动取证据。

## 本次新增的两个工程坑（已修，供后续参考）

1. `.keep` 占位文件使 `items.count == 0` 判空失效 → 自检误放行 → 无数据直接进游戏 →
   引擎哨兵崩溃闪退。修复：`PreflightProblem` 过滤点文件。
2. 上述 `.keep` 又触发宿主自动补 `Resources -> .` 符号链接，**第一版修复仍被绕过**
   （同一坑踩两遍）。修复：同时排除 `Resources` 条目。
   首页资源摘要 `ACDescribeResources` 已同口径过滤，避免显示与实际不一致。

## 恢复环境清单（2026-11-08，工作区删除前固化）

原工作区 `/Users/<user>/Documents/Trae-CN/temp_20261105_01` 已删除；**本仓库即唯一工程根**，
后续会话直接以 `/Volumes/LexarSSD/Applications/acshadows-ios` 作为工作区打开。

| 项 | 值 |
| --- | --- |
| 工程根 | `/Volumes/LexarSSD/Applications/acshadows-ios`（未纳入 git，改文件前先读内容） |
| 设备 UDID | `YOUR_DEVICE_UDID` |
| Bundle ID | `dev.acshadows.ios` |
| 数据落位 | 设备容器 `Documents/ACShadows/`（约 174GB，团队已解散，为冻结基线） |
| 构建/装机 | `python3 tools/ios_build.py`（含重签发）；兼容层改动先 `python3 tools/ios_compat.py` |
| 日志 | `./tools/devlog.sh pull` / `alive`；主日志 `Documents/guest-load.log` |
| 签名 | 免费 Apple ID，profile **2026-11-13 到期**；恢复工作前需重新 `ios_build.py` 签发续期 |
| 账号掉线应急 | `CODE_SIGNING_ALLOWED=NO` 编译 + 沿用未过期 profile 调 `ios_build.assemble` 手动签名 |

**注意**：`taskpolicy -c user-initiated` 在本机被拒（QoS clamp 解析错误），跑重任务时改用
`taskpolicy -c utility` 或省略；本会话验证过 `-c utility` 可用。
