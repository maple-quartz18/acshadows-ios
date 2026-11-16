# agents.md — AI 协作交接文档

> 本文件由第一个接手本项目的 AI（GLM-5.3，2026-11-04/05 会话）创建，为后续 AI 会话留位。
> **接手规则：动代码前读完本文件；离场前在文末「会话日志」追加一条记录。**

## 阅读须知（第三个 AI 必读，2026-11-05 第二个 AI 补写）

1. **所有行号都不可信**：本文件正文里的 `xxx.m:123` 只是写文档当时的坐标，两个 AI 各自改动后已漂移（实测 `ACUIKitCache` 从 229 漂到 242）。**一律用 grep 锚点定位**，锚点表见文末。引用行号前当轮 grep 确认。
2. **`UNIMPL` 行数 ≠ 调用次数**：第二个 AI 把 `ACUnimplemented` 改成按「类+selector」去重，日志里每个 selector 只出现一次；真实调用量看 `UNIMPL_CUMULATIVE total=` 的增量，且该计数到 20000 就刻意停手。
3. **`+[NSApplication reportException:]` 是行为改动，不是纯插桩**：它吞掉异常从而终止自激循环。若你怀疑"异常被吞掩盖了线索"，临时删掉这个实现即可回到旧行为。
4. **交接时没有进程在跑**：文档里出现的 pid 都是瞬时值，动手前先 `./tools/devlog.sh alive`。
5. **只做 `-fsyntax-only` 不算验证**：兼容层改动必须 `ios_compat.py` 重建 + `ios_build.py` 落包 + 真机看到四行基线，才算一轮。

## 项目一句话

iOS 宿主 app（UIKit 外壳）+ MacCompat.framework（手写 AppKit 子集，把 NSWindow/NSView/NSScreen/NSApplication 映射到 UIKit），让改写成 dylib 的游戏 `build/game/scimitar.dylib` 在 iPad 上跑起来。游戏跑在自建线程，宿主主线程持 UIKit 主循环。

## 红线（先读这个，违反会毁掉别人的工作）

- **不碰** `build/game/scimitar.dylib`、任何补丁字节、`mac/` 目录。
- **D1/D2 已闭环不要回退**：D1 = ACGapCG.m 快照 read-then-retain UAF 修复（锁配对读写）；D2 = ACAppKit.m scene 枚举挪主线程 + UIScreen 参数缓存。
- **本仓库未纳入 git**（全部 untracked），没有 diff 安全网。改文件前先确认内容，别做"盲覆盖"式写入。
- `ACEnvOn(name)` 语义是**默认全开**（环境变量缺失 = 开）。新加开关请用"显式 opt-in"模式（`getenv` 判存在且非 '0'，参考 main.m 的 `AC_VERIFY`），别用 ACEnvOn。
- 游戏线程不能碰 UIKit；MacCompat 内部跨线程共享值一律走 `sUIKitCacheLock`（ACAppKit.m），不要另起一套锁。

## ⚠️ 并发会话警告（已收敛，2026-11-05）

**结论先说：不存在恶意覆盖。** 本项目先后有两个 AI 会话（第一个 GLM-5.3 → 第二个 DeepSeek-V4.1-Flash），第二个已完成交接并离场，**当前没有并发写者**。第一个 AI 当时误把第二个 AI 的改动当成"外部入侵"，第二个 AI 已在下面逐条澄清。

历史事故记录（仅供理解文件为何有变动痕迹，不必再防御）：

1. **三处 `#import <UIKit/UIKit.h>` 被删**（main.m:1、ACTouchControls.h:2、ACHapticsPanel.h:2），导致全 app 编译挂。均已恢复。发现过程：本 AI 会话开始时编译全绿，中途插入新代码后编译突然报 UIKit 类型全丢。
2. `ACHaptics.m` / `ACHapticsPanel.h` 在 21:40:14 被外部改动（内容完整、能编译，是 haptics 相关工作，但本 AI 无法 diff 确认改了什么）。
3. `ACAppKit.m` 头部被追加了 UNIMPL 插桩（`ACUnimplemented`：按"类+selector"去重、累计摘要、cls 指针/镜像/IMP 决定性诊断，约 50 行），且 **mtime 为 20:48:22**——时间戳不可信，判断文件是否被动过不能只看 mtime，要用 grep 锚点对比。
   - **补充说明（第二个 AI, DeepSeek-V4.1-Flash, 2026-11-05）**：这段 UNIMPL 插桩**是本 AI 自己的改动**，不是外部入侵；主题是「UNIMPL 日志冲爆治理 + 启动回归定位」（详见第 5 轮）。**请勿删除**，它目前是定位 `+[NSApplication reportException:]` 风暴的关键工具。同轮的插桩还包括：`+[NSApplication reportException:]` 显式实现（限流打印 name/reason/callStack）、`resolveClassMethod` 的 `added/imp` 日志、main.m 的 `EXCEPTION 安装[1/4]~[4/4]` 与 `PROBE 开始/返回` 两行。
   - 关于 `#import <UIKit/UIKit.h>` 被删：第二个 AI 本轮的所有构建（`ios_compat.py` + `ios_build.py`）均编译通过，未改动任何 import，**不是本 AI 所为**；但同意「改代码前后跑编译矩阵」这条建议。
4. 外部会话的工作主题看起来是正当的（UNIMPL 日志冲爆治理、haptics），import 删除疑似坏合并/过度清理。

**给下一个 AI 的操作建议**：每次写代码前后跑一遍「验证流程」的编译矩阵；引用行号前当轮 grep 确认（行号会漂移）；发现 UIKit 类型编译错误先查 import 是否又被删。

## 已完成工作（时间正序）

### 第 1 轮：D1/D2（前一会话，已闭环）
见红线说明。文件：`app/Compat/ACGapCG.m`、`app/Compat/ACAppKit.m`。

### 第 2 轮：四步修复（2026-11-04，本 AI）

| 项 | 内容 | 位置（行号会漂移，用锚点 grep） |
|---|---|---|
| H1 | `-[NSWindow setFrame:]`：游戏线程只锁内写 `_frame` + `ac_applyFrameValue:` 落定数值（立即读回），`_uiWindow`/root bounds/`layer.frame` 全部主队列 | ACAppKit.m，搜 `ac_applyFrameValue` |
| H2 | `-[NSApplication isActive]` 只读 `sApplicationActive` 缓存，由 DidBecomeActive/WillResignActive 通知维护 | ACAppKit.m:743 附近 |
| M2 | 主屏 scale/bounds 缓存 + `ACUIKitCacheFillOnMain/Ensure`，同一把 `sUIKitCacheLock`（ACAppKit.m:229 附近） | 搜 `ACUIKitCache` |
| 残留 | `NSWindow.contentView` 显式加锁 getter/setter + ivar（`_uiWindow` 注明主线程独享） | 搜 `_contentView` |
| H3 | `ACMissingDesktopObject` 兜底 IMP 按返回类型分派：10 个模板（对象/void/NSInteger/CGFloat/float/BOOL/CGRect/CGSize/CGPoint/NSRange），先查 `methodReturnType` 再按 selector 名推断（setter→void、is/has/... 前缀→BOOL、名表→结构体标量、默认 id） | ACAppKit.m:95-210 区域，搜 `ACIMPForReturnType` |
| stub | `tools/ios_compat.py` 不再生成 `void f(void)`：整数族→`uintptr_t`，其余→`void *` 返回 0 并留注释 | 搜 `INTEGER_HINTS` |
| 触控 | `forwardTouches` phase==2（ended/cancelled）**无条件** `releaseSlot:`（旧代码被 `handled=YES` 短路，槽位只增不减，10 次触摸后全丢）；槽满 -1 降级只丢事件不挤占 | ACTouchControls.m:490 附近 |
| H4 | 崩溃第一现场快照（AS-safe）：`ACCrashPrepare` 预开 fd + dyld 镜像表；`ACCrashWriteSnapshot` 只做寄存器快照 + 查表 + 手写数字 + 单次 `write()`，输出 `Documents/crash-snapshot.log`（含 sig/code/addr/tid/main/pc/lr/sp/fp/x0-x28/镜像名+偏移）；handler 第一行调用，先于一切 getenv/fopen/dladdr。**旧分析/恢复路径保留未删**（AC_SKIP_SELECT 等恢复补丁依赖它），取舍见「会话日志」 | main.m:287 起，搜 `ACCrash` |

### 第 3 轮：真机验证 harness + 编排脚本（2026-11-05，本 AI）

- **设备侧自检**（main.m:1024-1489，搜 `真机验证`）：`AC_VERIFY=1` 时 `-[ACController start]` 顶部截获（main.m:2530 附近），跑完直接返回不起游戏。9 个用例：V1/V2 frame 读回与 hammer（H1）、V3 主屏缓存并发无撕裂（M2）、V4 isActive 一致性（H2）、V5 contentView 竞争、V6 兜底 IMP 类型分派（H3）、V7a/V7b 触控槽位（V7b 是 phase-2 修复的直接验证：合成 UITouch 走 forwardTouches 全通路）、V8 crash-snapshot 字段核对、V9 主动崩溃触发（`AC_VERIFY_CRASH=1`）。
- **宿主侧脚本** `tools/device-verify.sh`：两轮式（崩溃轮 → 复检轮 → 拉日志判分，FAIL>0 exit 1）。用法见脚本头注释。`summary` 子模式已用合成日志演练过 PASS/FAIL 判分。
- MacCompat 类对宿主不可见，harness 全部走 `NSClassFromString` + 显式签名 `objc_msgSend`（main.m 搜 `ACSendId`）。

### 第 4 轮：import 事故恢复（2026-11-05，本 AI）

三处被删的 `#import <UIKit/UIKit.h>` 恢复（main.m:1 / ACTouchControls.h:2 / ACHapticsPanel.h:2），并确认外部会话在 ACAppKit.m 加的 UNIMPL 插桩与我的改动共存可编译。**ACHaptics.m 的外部改动内容仍未人工复核。**

### 第 5 轮：启动回归定位（2026-11-05，第二个 AI：DeepSeek-V4.1-Flash）

**背景**：H1/H2/M2/H3、触控槽位释放、崩溃前置快照（H4）、stub 按返回类型分类这批改动此前只做了 `-fsyntax-only`，未真正进包（包内 MacCompat 仍是旧构建）。本轮先重建进包，真机验证时发现**新回归**。

**① 重建进包（成功）**
- `python3 tools/ios_compat.py` → 5 件产物（MacCompat / CompatCoreGraphics / CompatSystemConfiguration / ACGap / libswiftCoreCompat 全部 19:26 刷新）。**注意版本**：此后 20:44、20:48 又重建过两次；**以 20:48 那份为最新**——`build/game/MacCompat` = 163968 B，签名后包内 = **182768 B**。断言时：182768 = 新（含 `existingImp`），163968 / 146488 = 旧。
- `python3 tools/ios_build.py --keep-profile` → BUILD SUCCEEDED，`devicectl install` sequence 8504。
- 编译：0 error，源码 0 warning（唯一 warning 是工具链 `ld: -undefined error is deprecated`）。
- 符号断言：`_sSnapshotLock`、`_OBJC_CLASS_$_UIPasteboard`、`_os_unfair_lock_lock/unlock`、`__dispatch_main_q` 全部在册。
- scimitar 六处补丁字节复核不变：`000020d4`×3（`0x3878c00/c10/c20`）、`62000014`、`9d6de116`、`e6ab9314`。

**② 真机回归（FAIL）**：19:27:22 / 19:31:38 两轮启动一致复现
```
START → LOCALE 对齐/复查 → （之后仅）LOG UNIMPL +[NSApplication reportException:]  ×20976
```
- 无 `PROBE` / `FRAMEWORKS` / `LOADED MacCompat` / `SIGNALS` / `MAP`；CRASH=0。
- 进程静默消失（非信号）：`Documents/crash-snapshot.log` 已创建但 **0 字节**，未经过信号 handler（a9 同款系统终止签名）。
- 四项验证全部 FAIL/未证实：启动崩溃 FAIL、数组推进 FAIL（`known=` 从未打出）、触控与前后台从未到可交互状态。

**③ 插桩定位（本轮核心产出）**
- 卡点：`main.m` 引导序列 `ACAlignLocale → ACInstallExceptionLogging → @try StageEnvironmentProbes`。日志停在 `EXCEPTION 安装[3/4]`，`[4/4]` 与 `PROBE 开始` 均未打出 → 卡在 `class_getInstanceMethod/class_getClassMethod(appClass, reportException:)`。
- 机制判断：`NSApplication : ACMissingDesktopObject`，`+reportException:` **从未实现** → 每次调用抛 unrecognized selector → 系统 run loop 捕获后又调它 → 自激循环（约 2 万次/30 秒）。`ACInstallExceptionLogging` 用的是 `class_getInstanceMethod`（实例方法），类方法缺失时它返回 nil 并提前 return，所以「EXCEPTION 记录已安装」从未打印。
- 新增插桩（与第 2/3 轮改动共存，均可编译）：
  | 位置 | 内容 |
  |---|---|
  | ACAppKit.m `ACUnimplemented` | 按「类+selector」去重，首次打印 `cls= image=(dladdr) existingImp= nsapp=`，每 1000 次一行 `UNIMPL_CUMULATIVE`，>20000 停手。**日志行数只代表不同 selector 的数量，不代表调用次数** |
  | ACAppKit.m `+[NSApplication reportException:]` | 显式实现（此前缺失），限流打印异常 `name/reason/callStackSymbols`（前 5 次全量，之后每 200 次一行），@try 包裹防二次抛。**这是行为改动（吞异常、终止自激），不是纯日志**；要观察原始行为就临时移除 |
  | ACAppKit.m `+resolveClassMethod:` | selector == `reportException:` 时打印 `added/imp/encoding` |
  | main.m `ACInstallExceptionLogging` | 拆成 `[1/4]~[4/4]` 四步，打印 `appClass`、实例方法/类方法指针，两种情况各自 Stage |
  | main.m `StageEnvironmentProbes` | 首尾加 `PROBE 开始（Metal 设备查询）` / `PROBE metal 设备查询返回` |
- 插桩收益：日志从 20976 行降到 27 行，并锁定「卡点是类探测不是 Metal 初始化」。

**④ 新发现的矛盾（未闭环，交接重点）**
- 已给 `NSApplication` 补上显式 `+reportException:`，静态核实 `otool -oV` 确认**元类方法表里确实有**（imp `0x8028`，包内二进制 182768 B 含 `existingImp` 字符串），但设备日志仍打**旧格式** `LOG UNIMPL + NSApplication reportException:`（无 `cls=`），`REPORTEXC` 一次没出现。
- 结论：**设备上运行的是上一版 MacCompat**（20:44 那版），不是包里 20:48 那份。已排除：app 容器里无第二份 MacCompat、`rpath` 只有 `@executable_path/Frameworks`、包内只有一份框架。
- 旁证：同轮宿主侧新代码**已生效**（`EXCEPTION 安装[1/4]` 等新行都打出来了）→ 宿主新、框架旧。
- 另一条线索：本轮 `START root=.../4E3B925C/...` 而 `PREPARE root 已存在 .../CEE0CB2E/...` 是两个不同数据容器 UUID（`ACShadows.ini` 里没有 root 配置），说明存在旧容器路径残留；但**未证明与框架旧版本有关**。
- 交接时的设备状态：诊断构建已装（sequence 8520，bundle `36F8EDE5`）。曾观察到进程 pid 12493 跑到 `PREFLIGHT OK items=165 resourcesDir=1`（比上一轮「30 秒内消失」明显改善，但尚不能归因）。**交接时该进程已退出**——动手前先 `./tools/devlog.sh alive`，不要假设它还在跑。

**⑤ 下一步建议（给下一位）**
1. **先证实设备端框架版本**：在 main.m `LOADED MacCompat` 之前加一行自检，`stat` 打印 `MacCompat` 的 size/mtime（新=182768，旧=163968/146488），或用 `afcclient` 直接读 bundle 容器。**不要盲判**。
2. 若确认设备确实加载旧框架：优先怀疑 iOS 重装未替换 Frameworks 或 dyld 闭包缓存；**不可卸载 app**（170 GB 资源在数据容器里）。可尝试重启设备 / 改框架 install_name 版本号后重装。
3. 若框架已是最新但仍是旧行为 → 回到「同名 `NSApplication` 冲突」假设，用 `cls=/image=` 字段（现已在插桩里）定性。
4. 回归判据（恢复基线）：必须看到 `PROBE 开始` → `PROBE metal=Apple M5` → `FRAMEWORKS` → `LOADED MacCompat` 四行齐全，再做后续验证。
5. 详细取证链已写入 `docs/plan.md`（搜 `reportException 风暴`），与本轮同步。

## 验证流程（每轮改完必跑）

```bash
SDK=$(xcrun --sdk iphoneos --show-sdk-path) && cd /Volumes/LexarSSD/Applications/acshadows-ios
for f in app/Host/main.m app/Host/ACTouchControls.m app/Host/ACHaptics.m \
         app/Host/ACHapticsPanel.m app/Compat/ACAppKit.m app/Compat/ACAppKitExtras.m \
         app/Compat/ACGapCG.m app/Compat/ACAllocAudit.mm; do
  for extra in "" "-DAC_GAP_BUILD=1"; do
    xcrun --sdk iphoneos clang -fsyntax-only -arch arm64 -miphoneos-version-min=17.0 \
      -fobjc-arc -fblocks $extra -Iapp/Host -Iapp/Compat -isysroot "$SDK" "$f"
  done
done
# 标准：16/16 通过，0 error 0 warning
```

真机回归（需先落包安装）：`tools/device-verify.sh run`（设备需解锁在前台；UDID 用 `AC_DEVICE_UDID` 覆盖，默认同 devlog.sh）。

## 待办 / 下一个 AI 的起点

0. **【路线变更，2026-11-10】恢复点已从"真机探针"改为"静态反编译"，先做这一步**：
   Mac 版镜像已归档并完成 Ghidra 全量分析（`acst/artifacts/ghidra-project`，查询单函数 5 秒），
   且已验证与 `build/game/scimitar.dylib` 的 `__TEXT` **同源**（1.896 亿字节仅 3779 字节差异，
   全在 Mach-O 头/load commands；抽查 4 个地址指令完全一致）。
   因此 `docs/plan.md` 堵点分析里那批地址可以**直接反编译**，不需要 iPad：

   ```zsh
   G=$HOME/tools/ghidra_12.1.4_PUBLIC
   cd /Volumes/LexarSSD/Applications/acst
   $G/support/analyzeHeadless artifacts/ghidra-project ACShadows \
     -process scimitar -noanalysis -scriptPath tools/ghidra \
     -postScript DumpFunctions.java 0x106640e28 0x106641168 0x10669ba64
   ```

   **先查 `plan.md`「未验证假设」第 1 条**：`reader+0x44` 的 count 到底是 14bit 压缩，
   还是位宽/偏移解错了。若是解错，则**不需要运行期证据，静态即可修**——
   这是当前成本最低的破局路径。
0.1 **【最高优先·旧】** 确认设备端 MacCompat 到底是不是包里那份：包内 20:48 版 182768 B（含 `existingImp`），但设备日志仍打旧格式 UNIMPL → 强烈怀疑设备加载旧框架。先在 `LOADED MacCompat` 前加 `stat` 自检（或 afcclient 读 bundle），拿到 size 再判断。**恢复基线**：`PROBE 开始 → PROBE metal=Apple M5 → FRAMEWORKS → LOADED MacCompat` 四行齐全才算回到 11-04 的可运行状态。
1. **跑真机验证**：`tools/device-verify.sh run`，判分看最后一轮 SUMMARY。重点观察：V7b（触控修复的直接证据）、V8（崩溃快照能否定位 `scimitar+0x…`——镜像表上限 32 个镜像，游戏加载镜像 >32 时可能漏 scimitar，需要的话调大 `AC_CRASH_IMAGE_LIMIT`）、V4 细节行（前后台切换的实际表现要人工切后台观察）。
2. **setFrame 异步时序**：真机上游戏是否在 `setFrame:` 后立即读 `layer.frame`（数值已同步、layer 异步）。
3. **复核 ACHaptics.m / ACHapticsPanel.h** 的外部改动内容（本 AI 只验证了可编译）。
4. **建议 git init + 首次提交**：没有版本控制是 import 事故无法 diff 定位的根因。
5. 与外部会话协调工作边界，避免再次互相覆盖。

## 工作方法教训（2026-11-05 晚，第三个 AI 自评，写给后续 AI）

1. **真机数据不足时，不要用脑内推演代替取证**。本轮最贵的浪费：反复在"R1 分配器 vs R2 解析 desync"之间靠纯推理摇摆，推演出的中间结论（resolve 风暴机制、A1 语义等）大多被随后的真机数据推翻。正确节奏：探针一次抓全字段（寄存器 + 游标相位 + 缓冲字节 + loader 状态一起上），让设备自己说话。
2. **垃圾值本身就是信号**：`size=0xfbf800015a` 这种明显异常的值出现时，应当立刻把它当作"上游在喂垃圾"的证据往解析层追，而不是先纠结寄存器语义和分配器路径。
3. **历史会话的旧假设要趁早廉价验证**：AC_FAKE_CPU（"3 字节 desync 与芯片相关"）这类上一轮遗留假设，一次 A/B 就能永久排除，应排在深度取证之前，而不是事后补试。
4. **排除嫌疑与找根因是同一件工作**：还原补丁 A/B 看似"绕路"，但它同时排除了最大嫌疑并证实补丁保命——这类实验只要一轮就值得跑。
5. **dladdr 的"最近镜像"归属不可信**：pc 略超出镜像范围时会错归到别的镜像（本轮把 scimitar 洞穴 pc 归给 MacCompat，导致 SIGTRAP 探针全体失效、进程被杀）。按镜像名扫 `_dyld_get_image_name` 才是可靠做法。
6. **本项目前序 AI 的结论可能有错**（如"设备加载旧框架"被本轮证伪）：继承任何结论前先 grep 证据链，不要盲信文档里的"未闭环判断"。

## Mac 侧移植要点（2026-11-06，来自 mac/inject/README.md 第四/五个 AI 会话，详读原文）

**iPad 移植必读，按优先级：**

0. **Mac 版启动契约已实测归档** → `docs/mac-launch-contract.md`。三条最关键：
   ① 不注入也能正常启动（注入是增益不是前提）；② 启动不需要关 SIP、不需要有效签名
   （adhoc + 无 hardened runtime 即可），**但这两条在 iOS 全部不成立**，iPad 必须整包签名；
   ③ 二进制是纯 macOS（`platform=1`、`minos 15.0`、`UIKit` 命中 0），bundle id 里的 `.mobile`
   只是命名，别当成"Mac 版就是 iPad 版"。可直接复用的是资产管线、PSO 归档（同 `applegpu_g18g`）
   与 `nostartupvideo`/`fixeddt` 两个开机开关。

   **⚠️ 第 ② 条的准确含义（2026-11-09 补，防止误读）**：
   它是**重签之后的结果**，不是**前提条件**。真实因果是
   「要关 App Sandbox → 必须改 `Info.plist` → 签名失效 → ad-hoc 重签 → 平台二进制标记消失
   → DYLD_INSERT 顺带可用」。**如果包体保持 App Store 原版（Apple 签名）**，
   dyld 会忽略 `DYLD_*` 环境变量，此时注入**必须** `csrutil disable`（本机一直处于该状态）。
   换句话说：**SIP 关闭 + 原版包体 = 可注入且不损坏收据**，这条路径当时没走是因为
   "关沙盒"这个更强的需求已经先一步把包体改了。

   **⚠️ 重装后再做运行时分析：三条无损路线（2026-11-09 定）**

   | 路线 | 改包体 | 保收据/联机 | 额外磁盘 | 前提 |
   | --- | --- | --- | --- | --- |
   | **SIP + 原版注入** | ❌ | ✅ | 0 | 包体原封 |
   | 副本 + 符号链接资源 | 只改副本 | ✅（原版不动） | 265 MB | 原版别删 |
   | lldb attach 读内存 | ❌ | ✅ | 0 | SIP 关闭 |

   首选第一条：`csrutil status` 已是 `disabled`（本机一直如此），
   原版 App Store 包体保持 Apple 签名 → `DYLD_INSERT_LIBRARIES` 可用，收据/沙盒/联机全在。

   **必须知道的判据（否则会误判）**：`LSSupportsGameMode` 是 **WindowServer/`gamed` 在进程外**
   读取的键，注入层改不了。若原版缺这个键，Game Mode 无解，只能走"副本 + 改 plist"。
   重装后一条命令定论：

   ```zsh
   plutil -p "<原版>.app/Contents/Info.plist" | grep -i game
   ```

   - 有输出 `LSSupportsGameMode => true` → 之前没 Game Mode 是 ad-hoc 重签导致的，SIP 路线直接可用；
   - 无输出 → 原版就没有，走副本方案：

   ```zsh
   rsync -a --exclude 'Resources' "<原版>.app/" "/tmp/HookCopy.app/"
   ln -s "<原版>.app/Contents/Resources" "/tmp/HookCopy.app/Contents/Resources"
   # 在副本上加 LSSupportsGameMode，然后
   codesign --force --deep -s - "/tmp/HookCopy.app"
   ```

   **⚠️ 归档的 plist 不是原版**：`acst/artifacts/game-binary/Info.plist` 与
   `.bak-20261106` 两份 mtime 都是 `2026-11-06 11:44`、仅差 `CFBundleVersion`
   的 2 字节，**都是改后状态**。原始签名已被 ad-hoc 重签覆盖，签名里的 Info.plist 哈希也已丢失，
   因此"原版有没有某个键"**无法从归档证明**，只能重装后实测。别再拿这两份当"原版基线"。

   **沙盒与存档路径的连带影响**：原版包体 = 沙盒开启 = 存档回到
   `~/Library/Containers/<bundleid>/Data/Library/…`；注入层的日志也要写容器内路径，
   不能写 `/tmp`（`/tmp` 对沙盒进程仍可用，但容器内更稳）。已有 15 份存档备份 + 7 份样本，分析不受影响。

1. **认证失败链必然复现**：侧载 = 无签名身份 → `errSecMissingEntitlement(-34018)` →
   拿不到 security ticket → 育碧 WS 1008 → 误报"无法连接互联网 ANIMUS-7-00000"。
   账号/StoreKit/Keychain/共享容器一律划为不可用；启动即走离线分支。
   **离线三件套：代码已落地，待真机验证** → `app/Compat/ACOffline.m`。
   Mac 侧语义（`connect` 只放行回环/`AF_UNIX`、`nw_path_get_status → unsatisfied`、
   reachability `flags=0`、`dlsym` 自指兜底）已原样移植；**机制换了**：iOS 没有 `DYLD_INSERT`，
   宿主主可执行文件的 interpose 表对后 dlopen 的 `scimitar.dylib` 也无效（见 `ACAllocAudit.mm`），
   所以改用 fishhook 式改符号指针——`MacCompat` 作为依赖先初始化，在其 constructor 里
   改写 scimitar 镜像的 `__la_symbol_ptr`/`__nl_symbol_ptr`。
   已通过 iPhoneOS SDK 编译检查（`-target arm64-apple-ios17.0`）。**未上真机**，
   验证判据：`AC_OFFLINE=1` 启动后 syslog 出现 `[ACOffline] scimitar 镜像已改写 3 个符号指针`
   + `拦截 connect`，且不再弹 ANIMUS-7；`AC_OFFLINE` 未设置时必须完全不动
   （日志 `AC_OFFLINE!=1，保持在线行为`）。
2. **虚拟手柄**：`IOHIDUserDevice` 死路（需 Apple 私有 entitlement，root/关 SIP 无效）。
   可行方案 = 进程内伪造 GCController（swizzle `+[GCController controllers]`/`current`
   返回纯 NSObject 代理 + 错峰 post `GCControllerDidConnectNotification` +
   **不注册 pressedChangedHandler**（引擎逐帧轮询，只看 isPressed 真值）+ 未实现 selector 返回 nil）。
   Mac 实测能移菜单/关弹窗。iOS 现用 TC 框架可跑但是 iPadOS 26+ 私有框架，伪造方案更稳可作后备。
   **TC 侧机械细节（从 mac/inject/README 迁入，勿再散落）**：源码锚点 `app/Host/ACTouchControls.m`
   （`TCTouchController` / `runSelfTest`）；`TCTouchController.controller` 返回的是真 `GCController`
   （在 `GCController.controllers` 里、`productCategory` 正常、会发 `GCControllerDidConnectNotification`）；
   机械证明用 `[controller handleTouchBeganAtPoint:point index:0]` 让 `pad.buttonA.isPressed` 由 0 变 1
   （`AC_TC_SELFTEST=1`，按下即时/200ms 双读 + 抬起三段）。接入约束：attach 必须主线程、surface 入层级后
   要同步尺寸给 TC（MTKView 才出 drawable）、窗口未建好时兜底挂 key window 根视图，建好后靠
   `ACGameWindowAttached`（userInfo 带 hostView）迁移覆盖层。探针 `ACInstallControllersProbe()` 挂
   `+[GCController controllers]` 记录"引擎查过没有/何时查/调用方镜像"（`AC_TC_PROBE=0` 关闭）——
   这是验证虚拟手柄被消费的唯一非猜测证据。
3. **PSO 分片归档 + Metal 3 harvesting**（性能项）：**旧结论「LMDB mapsize ≈48MB / 实用上限 42MB」已被实测推翻**
   （2026-11-06：单片 287MB 写入成功、总量 25 片 1.1GB；40MB 只是切片触发阈值，不是上界）。
   照抄三条纪律：单片阈值 40MB 且估算偏高时宁可早切（现网分片从 250KB 到 287MB 两个方向都失控）；
   add/save/切片全串行化（递归互斥锁，否则虚假写满实测 55→18→4.8MB 衰减）；`Nothing to serialize` 不切片。
   **⚠️ 移植第一件事**：`archive=new` 不是"载入失败"——实测 `scan=25 ok=25 fail=0 load_ms=1094` 载入全成功，
   烂在后面：开跑 5 秒就误判"写满"切片（`gBytesPerEntry` 被 keys 条数污染，算出 120KB/条），
   `ac_shard_open_new()` 把 `gArchiveMode` 覆写成 `new`、`ac_keys_reset()` 清空 keys →
   已归档 PSO 全部重加、`adds≈created`、`coverage` 虚高。修法：per 用全分片总字节/总条目并 clamp、
   keys 跨分片保持全局、`archive` 字段拆成 `loaded+rolled(N)` 两个维度。
   **收益来源要说清**：Metal 4 显式编译（`MTL4Compiler`/Function Descriptors/QoS）注入层不可达；
   可达的是 Metal 3 路径——`MTLBinaryArchive`(iOS 14+) 的 `addRenderPipelineFunctions(descriptor:)` /
   `addComputePipelineFunctions(descriptor:)` / `serialize(to:)`，配合描述符上可写的
   `binaryArchives` 命中预编译，**不需要引擎源码**。
   **离线编译链路的实际结论（2026-11-06）**：只有第四级可用——`metal-source --flatbuffers=json`
   能把运行时 archive 提成 `.mtlp-json`（每分片 4.6MB，538 render + 597 compute）。
   第五级 `metal-tt` **作废**：本机与 iPad 同为 `applegpu_g18g`，归档内已是成品二进制；
   且描述符是 `_Path_not_available_for_lib_from_data_with_UUID_…`（引擎用 `newLibraryWithData`），
   `metal-tt` 本来也跑不通。别再照抄 `metal-tt shaders.metallib descriptors.mtlp-json` 这条老命令当方案。
   **版本兼容口径**：存档保留 air64 IR 切片，但 Metal 会在 OS 更新/App 安装时**后台异步升级**，
   不是硬失效；升级窗口内首次可能回落 IR 重编译，此时要重新观测预热指标，别误判成 hook 失效。
   **`-Os` 尺寸优化**：默认 inline/unroll 会膨胀体积，`-Os` 收敛二者 → 二进制更小、编译更快，
   代价是运行时性能可能降。Blender 实测 Apple Silicon 编译 PSO 最多快 1.4×、渲染基本无损；Intel 渲染最高快 1.6×。
   启用：Xcode `Metal Compiler → Optimization Level = Size` / `xcrun metal -Os` /
   `MTLCompileOptions.optimizationLevel = MTLLibraryOptimizationLevelSize`。它只对**归档体积**有效、
   对创建耗时不省（且需走"提 .mtlp-json → metal -N 重编"的路才用得上），帧率敏感重型 shader 别默认开。
   **未修 bug**：`gShardSize` 误判切出 1MB 碎片，移植前先修。
   **实测定级（2026-11-06，`WARMSTATS library` 行）**：引擎只做到第 2 级——`data=11245 / mtlb=11245`
   全部是真 MTLB 容器、共 211 MB、平均 0.01 ms；`source=3` 仅 11091 字符（HUD 类小工具着色器）。
   且 `optimizationLevel=0`（Default），**未启用 `-Os`**。所以收益严格限定在 PSO 层（`created≈1 万/session`），
   别再提"帮它做预编译库"。
   **forge 解压线：查过不做**。`scimitar` 静态链接 Oodle2（`OodleLZ_Decompress`×14、`newlz_arrays_*.cpp` 路径串），
   商业编解码器、非导出符号。硬理由：解出来只有 metallib，**推不出管线描述符**（函数配对/像素格式/顶点布局/混合状态
   只在运行时组装），喂不进 `addRenderPipelineFunctions`；引擎启动期全量灌 211 MB，"少解压"无空间。
   唯一成立方向是"解压结果落盘换启动时间"，属加载时间另一笔账且未测，不进路线。
   **第四/五级实测（2026-11-06）**：第四级 `xcrun metal-source --flatbuffers=json -o=<dir> pipelines-N.metallib`
   可用，每分片吐一个 4.6 MB 的 `.mtlp-json`（538 render + 597 compute = 1135 条，1072 个唯一 library label）。
   **第五级 `metal-tt` 作废**：本机与 iPad 同为 `applegpu_g18g`，归档内 `applegpu_g18g/object/*`
   （1582 个 Mach-O）已是成品二进制，无第二架构可编；且它本就被
   `cannot resolve metallib file '_Path_not_available_for_lib_from_data_with_UUID_…'` 卡死
   （引擎 newLibraryWithData 建库、归档不含输入 AIR）。故 `AC_LIBDUMP` 与 label 映射都不做。
   待验：macOS 生成的归档在 iOS 上能否直接加载（同 arch 不同平台；失败会静默回落重编，不会崩）。
   **归档体积实测**：25 分片 / 1.1 GB / 单分片最大 290 MB / keys 累计 27011 → 早期「42MB 上限」已失效，
   分发前必须 K3 覆盖集裁剪，优先级高于任何"再加一级预编译"。
4. **红线：绝对不碰"OS 校验签名"的 bundle 内 Info.plist**（Mac 实测：只改
   `CFBundleVersion 1.0.35→1.0.350` 就触发签名失效整条失败链）；版本兼容放运行时 hook。
   **适用范围要精确**：指宿主 app（iPad 上就是我们自建的 app）和 Mac 上的游戏 .app——
   这些的 plist 一个字节都不能碰。游戏原 bundle 在 iPad 工作流里只是零件仓库：dylib
   拆出后用我们自己的证书 `codesign --force` 重签（原 bundle 在 Mac 上已被改过 plist +
   ad-hoc 重签，但 dylib 是独立 Mach-O，重签即刷新，不受原封印影响）；数据文件（.forge）
   不参与签名随便搬。原 bundle 的 plist 在 iPad 上无任何环节读取，其被修改与 iPad 无关。
5. **DLC 裁剪可照做**：清单剥离不影响本体（PSO 覆盖率 92.9%±噪声）；注意
   `dlc_20/dlc_20/` 嵌套目录要用 `find -type f` 生成清单；DLC 入口在 forge 内部无法剥离，
   点进去弹"缺失内容"属可接受残留。
6. **iPad 无 lldb 便利**：调试能力要内置（注入层自带内存扫描/文件日志），
   `get-task-allow` 与丢 entitlement 冲突，别指望远程调试。
7. **逆向工具现成**：`acst/tools/acstool.c`（`w`/`vtable`/`bl`/`imm`/`actions` 子命令，
   读 Mach-O 段表自动解析，无硬编码）——Mount 链反汇编优先用它，别再手搓 llvm-mc 管线。
   **2026-11-09 补：已升级为 Ghidra 持久项目，可直接反编译 iOS 侧地址**
   → `acst/artifacts/ghidra-project`（3.5 GB，已完整分析一次，查询单函数 5 秒）。
   **同源性已验证**：`build/game/scimitar.dylib` 与归档的 Mac 原版
   `acst/artifacts/game-binary/scimitar` 的 `__TEXT` 都是 189,612,032 字节，
   仅 3779 字节不同（全在 Mach-O 头 / load commands，因 executable→dylib 改写），
   抽查 `0x106640e28` / `0x106641168` / `0x10669ba64` / `0x1002fbe5c` 四处指令字节完全一致。
   **所以 plan.md 里所有地址都能直接在归档项目里反编译**：

   ```zsh
   G=$HOME/tools/ghidra_12.1.4_PUBLIC
   cd /Volumes/LexarSSD/Applications/acst
   $G/support/analyzeHeadless artifacts/ghidra-project ACShadows \
     -process scimitar -noanalysis -scriptPath tools/ghidra \
     -postScript DumpFunctions.java 0x106640e28 0x106641168
   ```

   注意：Ghidra 因 rebase 上限跳过了 `LC_DYLD_INFO_ONLY`，**全局数据指针的 xref 会缺**；
   loader 侧看的是寄存器/结构体偏移（`ldr x8,[x7,#0xd8]` 这类），不受影响。
8. **纹理 usage / 无损压缩（2026-11-06 实测定性）**：Mac 版 34 GB 纹理分配中 ~15.5 GB（45%）
   因带 `ShaderWrite`/`PixelFormatView` 标志而**关掉 Apple GPU 无损压缩**——iPad 带宽减半，
   这 45% 直接吃帧率，性能预算按此底线算。**注入层清标志 = 必崩**（A/B 实验各 2 轮：
   清到第 36 个纹理引擎即 abort，引擎运行时真的消费这些标志做 makeTextureView）。
   救回压缩只能改引擎内部 usage；`AC_TEXSTATS=1`（hook device+heap 两级）可复用作 iPad 带宽诊断。
   **2026-11-06 晚补：该统计曾静默失效**（`hook_new_heap` 的 `gHeapHooked` 只挂第一个 heap 类，
   近期 `texstats` 只剩 `total=1`）。已改为**挂全部 heap 类 + 累计 `heap.size`/`usedSize` +
   placement 纹理按 heap 关联对象归属**，并新增 `TEXSTATS vram/heap/heaprow` 行
   （`metal_alloc` 是显存口径分子）。诊断显存/带宽前先确认统计非空。
   另：PSO 归档**不占显存**（实测 `metal_alloc=0.1MB`、footprint 86MB 且可释放），别拿预热换显存。
   详见 `mac/inject/README.md`「本次会话总结」第 8 / 8.1 条。

## 日志/产物地图（都在设备 app 容器 Documents/ 下）

`guest-load.log`（主日志，Stage()/ACLog 写入）、`ac-verify.log`（自检结果）、`crash-snapshot.log`（崩溃快照）、`ac-touch.log`（触控）、`ac-haptics.log`（振动）。拉取用 `tools/devlog.sh pull`（也管 syslog/存活检查）。

## 会话日志（追加式，离场前写）

| 日期 | AI | 做了什么 / 留给下一位什么 |
|---|---|---|
| 2026-11-04/05 | GLM-5.3（第一个） | D1/D2 修复；H1-H4 四步修复 + 编译验证；真机验证 harness（AC_VERIFY）+ device-verify.sh；三次 import 误删恢复。**留给下一位**：跑 `device-verify.sh run` 判分；复核 ACHaptics.m 外部改动；git init；注意并发会话（见上方警告）。 |
| 2026-11-05 | DeepSeek-V4.1-Flash（第二个） | 把 H1-H3 + 触控 + 崩溃快照重建进包（MacCompat 19:26，0 error/0 源码 warning），装机后**发现新回归**：LOCALE 之后 `+[NSApplication reportException:]` 自激 20976 次，PROBE/FRAMEWORKS/LOADED 全无，进程静默死亡（crash-snapshot 0 B）。用 5 处插桩把卡点收敛到 `ACInstallExceptionLogging` 的 `class_getInstanceMethod` 处，并判定机制为「`+reportException:` 从未实现 → unrecognized selector → run loop 反复上报」。**未闭环**：诊断构建已装（seq 8520；曾观察到进程跑到 `PREFLIGHT OK`，**交接时已退出**），但设备日志仍是旧格式 → 怀疑设备加载旧 MacCompat。**留给下一位**：先核实设备端框架 size（见待办 0），再谈修复；插桩代码**不要删**。详细取证见 `docs/plan.md` 搜 `reportException 风暴`。 |
| 2026-11-05 | 第三个 AI | **待办 0 闭环（离线取证，未连设备）**：全量日志（/tmp/aclog）显示本轮 UNIMPL 为新格式（`cls=/image=/existingImp=`）→ **设备上就是新框架 182768，上一轮"旧框架"结论被推翻**；`existingImp` 非空证明 `+reportException:` 类方法已在册；`RESOLVE +[...]`（类侧插桩）全库 0 行 → **风暴实为实例方法 `-reportException:` 查找失败的自激循环**（真实 AppKit 形态就是实例方法）。**修复**：ACAppKit.m 补显式实例方法 `-[NSApplication reportException:]`（与类方法共用限流日志 `ACLogReportException`），`resolveInstanceMethod` 加与类侧对等的 `RESOLVE -[...]` 插桩（added=0 即关键反证）。16/16 编译矩阵通过；`ios_compat.py` 重建 MacCompat = **164056 B**（mtime 晚于源码；otool 确认实例+类两处方法表均含 reportException:）。**未落包未装机**（按指示不连 iPad）。**留给下一位**：`ios_build.py --keep-profile` 落包装机 → `devlog.sh pull` 判据：① `EXCEPTION 安装[4/4]`+`已安装` 出现 ② `PROBE/FRAMEWORKS/LOADED` 基线四行齐全 ③ 若仍风暴看 `RESOLVE -[...]` 的 added 值与 `REPORTEXC` 的 name/reason（终于能看到底层异常是什么）。 |
| 2026-11-05 | 第三个 AI（晚） | **黑屏根因收敛到 loader chunk 目录为空**（详见 plan.md 搜 `loader chunk 现场实锤`）：修 reportException 实例方法后游戏已能起 26 线程+窗口挂载，但黑屏；A1/A2/A3 探针扩证（修了 dladdr 错归镜像导致探针失效的 bug）→ 解析器正确/数据完整/资源在场，[loader+0xd8]=NULL 无任何 chunk，跨 manifest seek 无 chunk 可用→毒值。A/B 证实 ensure/reader 补丁无罪（还原即 SEGV 0xdead，已恢复补丁版）。AC_FAKE_CPU 无效。装机 seq 8624。**留下一位**：按 plan.md `下一轮主攻` 三步走（反汇编 Mount 链 0x106640e28 找 chunk 目录构建者 → 判空因 → 修构建或宿主造目录）。注意 host 洞穴探针在 main.m `ACTrapProbe`，洞穴 c00/c10/c20 已占。 |
| 2026-11-06 | 第四个 AI（DeepSeek-V4.1-Flash 续，与用户同一会话） | **数据重导 + 空目录闪退修复 + 项目暂停**。①用户删除旧数据（与现 Mac 版对不上）后重导 174GB，管线整理为 `docs/data-pipeline.md`；②定位「空数据也闪退」：旧会话为占位建的 `.keep` 使 `PreflightProblem` 的 `items.count==0` 判空失效 → 自检放行 → 无 boot.forge 直接进游戏 → 哨兵崩溃。修复 `PreflightProblem` 过滤点文件，**第一版仍被宿主自建的 `Resources` 符号链接绕过**（同一坑踩两遍），补排除 `Resources`；`ACDescribeResources` 同口径过滤。实测空目录现在 `PREFLIGHT SKIP 资源目录是空的` 且进程存活。③Xcode 账号掉线时验证了应急签名通道：`CODE_SIGNING_ALLOWED=NO` 编译 + 沿用未过期 profile 走 `ios_build.assemble` 手动签名，可完全脱离账号（profile 已续期至 2026-11-13）。④chunk count 实证未完成：lldb `device process attach` 需 sleep 25 等启动，Mount 在断点装好前即过去，`process continue` 永久等待无输出（不是环境故障）；另 `taskpolicy -c user-initiated` 在本机被拒（QoS clamp 解析错误）。**项目已暂停**，暂停记录（事实基线 / 三类困难 / 未验证假设 / 恢复第一步）写在 `docs/plan.md` 末尾「项目暂停记录」。**留给下一位**：恢复时**放弃 lldb 附加**，改用 main.m `ACTrapProbe` 洞穴 brk 穷人断点把 count / reader 指针 / 实到字节数写进 guest-load.log；洞穴 c00/c10/c20 已占。另：开发团队已解散，Mac 包为冻结基线，不必再考虑未来版本迁移。 |
| 2026-11-09 | DeepSeek-V4.1-Flash（续） | **删游戏前归档 + 反编译链路打通**。①游戏删除准备：`acst/artifacts/` 落盘 486 条 `CRC32(类名)` 表（`classhash.txt`，`InventorySaveData=0x28898cc6` 校验通过）、262 条动作表、关键地址表、3 份崩溃报告、`Info.plist` 与 265 MB 二进制（sha256 核对一致）；`backup-saves-20261108` 备份 15 个 `.sav` + ini；删除 482 MB PSO 缓存。②REA 6.8.0 + Ghidra 12.1.4 打通：REA 只接受 `12.1.x`；官方 arm64 zip **不含** `os/mac_arm_64` 原生反编译器，须在 `support/gradle` 跑 `Decompiler:linkDecompileMac_arm_64Executable` / `linkSleighMac_arm_64Executable` 再拷到 `Ghidra/Features/Decompiler/os/mac_arm_64/`；REA 只读环境变量，`GHIDRA_INSTALL_DIR` 写进 `~/Library/Application Support/Trae CN/User/mcp.json` 并重启 REA 进程。③**定点反编译**（`acst/tools/ghidra/DumpFunctions.java`）：`-noanalysis` + 脚本反汇编/建函数/反编译，导入 8 秒、三个函数 149 秒；**关键坑**：不设 `DecompileOptions.grabFromProgram` 会得到 `completed=true / hf!=null / getDecompiledFunction()==null`。产物在 `acst/artifacts/decompiled/`，`0x1002fbe5c` 伪代码直接可见魔数 `0x1004fa9957fbaa33`。④全量分析项目：`acst/artifacts/ghidra-project`（3.5 GB），总耗时 **3007 秒**，保存成功；之后 `-process -noanalysis` 查询单函数 **5.1 秒**。耗时榜首 `Objective-C Message Analyzer 933s`；`Disassemble` 仅 60 秒（此前 2G 堆卡 16 分钟是 GC 抖动，6G 堆解决）。⑤Ghidra 跳过 `LC_DYLD_INFO_ONLY`：`RebaseTable.COUNT_LIMIT=100_000` 而单条 opcode 要求 108193 次；全表实为 **124 万条** rebase（`__DATA_CONST` 106 万 + `__DATA` 18 万），已写 `acst/tools/dyld_rebase.py` 独立解析。**留给下一位**：用持久项目按 `addresses.txt` 继续定位装备字段；数据指针 xref 因 rebase 未应用会缺失。 |
| 2026-11-09（晚） | DeepSeek-V4.1-Flash（续） | **装备 schema 彻底解出 + 项目收尾**。①`LoadoutItemSaveData` = 16 字节 `{Slot@0x00, ItemID@0x08}`：从二进制 `__DATA` 的类描述符表直接读出（类描述符 `0x10d5d7ec0`，大小槽 `+0x30 = 0x10`，成员描述符步长 `0x58`），成员类型哈希 `0x0c3c8f59`/`0x893a928f` 用词表 CRC32 碰撞还原为 `Slot`/`ItemID`。②装备槽位 schema：`FUN_101d36244` 构造 6 个描述符（Body/Head/WeaponSlot1/2 带 Level，Horse=坐骑/Trinket=饰品 不带），成员字段 `Rarity`/`Id`/`Stats`/`Level`/`VisualId`，每条 `0x38` 字节。③存档以 **CRC32(名字)** 为键：二进制 260,276 个字符串算 CRC32 反查 `ManualSave06` 命中 **1998 处**，记录 0 的"不可读字典"全部翻译（`tools/namemap.py`）。④rec3 换帽落点：改动只在 6 处（`+0xf9` 值变长 +2、`+0x196` 删除 −1、`+0x175`/`+0x182`/`+0x1c7`/`+0x1d1` 原地变），`HubRedSaveMetaData`（`+0x1d9`）两版相同**不是外观数据**，真正外观在 `+0xb3..+0x1d9`。⑤rec13/14/24/37 压缩：**载荷首字节 0x40 = 压缩、0x00 = 明文**（61 条记录 27/4 完全分离），`B` 字段是解压后大小；LZ4/deflate/zlib/lzma/bz2 全失败 → Oodle2，静态不可解。⑥三条硬边界已确认：`0x9e4c9ab2` 名字（83% 标识符编译期哈希、字符串未输出，17% 可解析率佐证）、TLV 变长值提取、Oodle 流。新增工具 `tools/findhash`（滑窗 CRC32）、`tools/trydecomp.py`、`tools/namemap.py`、`tools/ghidra/*.java`。**留给下一位**：静态到此为止，再深入需重装游戏做运行时 hook。 |
| 2026-11-09（晚·收尾） | DeepSeek-V4.1-Flash（续） | **元数据成员表解出，项目收尾**。①定位方法定型：**类名字符串的 xref 直接给出注册器**（`"AssassinSaveGameMetaData"@0x10a8ee995 → FUN_1035afc48`，5 秒一次）。②`AssassinSaveGameMetaData` 成员表：`+0x10`/`+0x28`/`+0x30`/`+0x78`/`+0x80`/`+0x88`/`+0x90`/`+0x98`/`+0xa0`/`+0xa8`(=`DifficultyMode`, `0xedb19556`)/`+0xac`/`+0xb0`；基类由 `FUN_101de7430` 单独注册（`Location`/`PlayerLevel`/`AppPlayTime` 都来自基类）。③`HubRedSaveMetaData` 只有两个 u32（`+0x78`/`+0x7c`），与 rec3 尾部的 `501, 654` **精确对上**，成员表路径交叉验证成立。④流格式解出：`[名字哈希:4][嵌套类型哈希 | 00 00 <u16 len> 0b <值>]`。⑤**唯一剩余阻塞**：容器内元素是**位打包数组**不是记录列表（294 字节里合法长度前缀 0 个；`0x00`×33、`0x01`×20、`>0x80` 仅 17%；换帽改动分散 6 处）。规则定义在 `FUN_10079bea0`（16 KB），需逐段读。⑥收尾结论：容器/类型/字段布局全部拿到，再往下性价比明显下降，建议停。**留给下一位**：若继续，读 `FUN_10079bea0` 解位打包；若重装游戏，按 `agents.md` 第 0 条的"SIP + 原版注入"路线（无损，保收据），先用 `plutil -p | grep -i game` 判定 `LSSupportsGameMode`。 |
| 2026-11-10 | DeepSeek-V4.1-Flash（续） | **iOS 侧恢复路线切换：真机探针 → 静态反编译**。①验证同源：`build/game/scimitar.dylib` 与归档 Mac 原版 `__TEXT` 同为 189,612,032 字节，仅 3779 字节不同且全在 Mach-O 头/load commands（executable→dylib 改写）；抽查 `0x106640e28`/`0x106641168`/`0x10669ba64`/`0x1002fbe5c` 四处指令字节完全一致 → **`plan.md` 里所有地址都能在归档 Ghidra 项目里直接反编译，不需要 iPad**。②工具链升级：从 `acstool`+`otool -tv`+awk 手搓，升级为 `analyzeHeadless -process scimitar -noanalysis -postScript DumpFunctions.java <addr...>`，**单函数 5 秒**（全量分析只在 2026-11-09 做过一次，已落盘 3.5 GB）。③写入 `agents.md` 第 7 条与「待办」新第 0 项，明确先查 `plan.md`「未验证假设」第 1 条（`reader+0x44` 的 count 是 14bit 压缩还是位宽/偏移解错）——若是解错则**静态即可修，不需要运行期字节级证据**，这是当前成本最低的破局路径。④存档逆向侧同步收尾：见 `acst/acst.md` 9.11–9.13（成员表、流格式、位打包否定证据）。**注意**：Ghidra 因 rebase 上限跳过了 `LC_DYLD_INFO_ONLY`，全局数据指针 xref 缺失，但 loader 分析看的是寄存器/结构体偏移，不受影响。 |
| 2026-11-10 | GPT-6.1 Sol Fast | 按用户要求安装 Apple 官方 `apple/game-porting-toolkit` 的全部 24 个 skills 到项目 `.opencode/skills/`，含配套参考资料共 58 文件，与上游提交 `4f42344c90be22112f46becc3fb9687f423f2f88` 做 SHA-256 一致性核对；来源与 Apache-2.0 许可保存在 `.opencode/vendor/apple-game-porting-toolkit/`。OpenCode 已热发现新技能；未改游戏源码、二进制、签名或构建配置，未运行构建或连接设备。 |
| 2026-11-10 | GPT-6.1 Sol Fast | 按用户要求将 Apple Game Porting Toolkit 全部 24 skills（58 文件）另装到用户级 `~/.config/opencode/skills/`，逐文件 SHA-256 与项目副本核对一致，许可证与来源记录保留在全局 vendor 目录；当前项目副本保留。供 Shader Inline ML 等其他项目的 OpenCode 会话自动发现，未修改这些项目或游戏源码。 |
| 2026-11-16 | GPT-6.1 Terra | 按用户授权清理本机 `Config/Local.xcconfig`、日志、`build/app`、DerivedData、缓存、生成物和空 `patches/`；保留 `build/game`、`.git`、`opencode.json` 与 `mac/`。使用独立临时副本准备私人仓库；备份副本中设备 UDID、团队 ID 已替换为占位符，恢复构建需重新配置；未修改游戏源码或连接设备。 |
| （下一个 AI 在此追加） | | |

## 锚点表（唯一可信的定位方式，2026-11-05 第二个 AI 提供）

行号会漂移，**用这些 grep 关键词定位**（全部已实测可命中）：

| 文件 | 锚点关键词 |
|---|---|
| `app/Compat/ACAppKit.m` | `ACUnimplemented`（UNIMPL 插桩）、`+[NSApplication reportException:]`（异常上报实现）、`ACIMPForReturnType`（H3 兜底 IMP）、`ACMissingDesktopObject`（兜底类）、`ACUIKitCache`（M2 主屏缓存）、`ac_applyFrameValue`（H1）、`sUIKitCacheLock` |
| `app/Compat/ACAppKitExtras.m` | `UIPasteboard`（剪贴板桥） |
| `app/Compat/ACGapCG.m` | `sSnapshotLock`（D1 快照锁） |
| `app/Host/main.m` | `ACCrashPrepare` / `ACCrashWriteSnapshot`（H4 快照）、`ACInstallExceptionLogging`（异常 hook）、`StageEnvironmentProbes`（Metal 探测）、`真机验证`（AC_VERIFY harness）、`START root=` / `PREPARE root 已存在`（引导日志）、`PreflightProblem`（启动门控，含点文件/Resources 过滤）、`ACDescribeResources`（首页资源摘要）、`ACTrapProbe`（洞穴 brk 探针） |
| `app/Host/ACTouchControls.m` | `slotForTouch`、`无可用槽位` |
| `tools/ios_compat.py` | `INTEGER_HINTS`（stub 按返回类型分类） |
| `tools/ios_build.py` | `def assemble`（框架落包 + 逐层签名） |
| `tools/devlog.sh` | `pull_files`（日志快路径） |

## 最短上手命令（第三个 AI 直接抄）

```bash
cd /Volumes/LexarSSD/Applications/acshadows-ios
./tools/devlog.sh alive                      # 1) 先确认进程在不在（大概率不在）
./tools/devlog.sh pull | head -40            # 2) 看本轮：有 PROBE/FRAMEWORKS/LOADED = 基线正常
python3 tools/ios_compat.py                  # 3) 改兼容层后：重建 MacCompat
python3 tools/ios_build.py --keep-profile    # 4) 编宿主 + 落包 + 签名 + 装机（一条命令）
```

**基线四行**（缺任何一行都说明没跑到游戏加载，别急着分析别的问题）：
`PROBE 开始（Metal 设备查询）` → `PROBE metal=Apple M5 family=Apple9` → `FRAMEWORKS …` → `LOADED MacCompat (NSApp 已就绪)`
