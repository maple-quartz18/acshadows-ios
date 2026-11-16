# mac/inject —— AC Shadows macOS 侧注入层

原 `ac-inject` 仓库，已并入本仓。功能：

| 开关 | 作用 |
| --- | --- |
| `AC_PROFILE=1` | 打点日志（管线、scaler、帧间隔） |
| `AC_FORCE_SCALE=0` | 保持 HiDPI（默认 `1` = 关闭 HiDPI：drawable 按 1x 渲染，性能优先） |
| `AC_PIPELINE_CACHE=0` | 关闭管线二进制归档缓存（默认开） |
| `AC_FG=1` | 实验：MetalFX Frame Interpolator + 双 present（默认关） |
| `AC_OFFLINE=1` | **离线模式**：可达性伪造不可达 + 拦截非 loopback connect（已在游戏内验证进离线分支） |
| `AC_WEBCLEAN=1` | 启动前清掉被 launchd 收养的孤儿 WebKit XPC（修第二次启动登录框黑屏） |
| `AC_CURSOR_GUARD=0` | 关闭失焦鼠标保护（默认开：见下文「失焦鼠标保护」） |
| `AC_TRACE_TRIGGER=1` | 对 `BenchmarkStart` 触发函数（`0x101ab1348`）做 inline hook，只读打点，默认关 |
| `AC_LOGIN_USER/PASS` | 登录助手（WKWebView 捕获 → JS 注入；未在游戏内跑通，保留备用） |

## 构建

```zsh
./build.sh          # 产出 libac_inject.dylib（ad-hoc 签名）
```

## 启动

```zsh
AC_FORCE_SCALE=1 AC_WEBCLEAN=1 AC_OFFLINE=1 \
  ./ac-run.sh "$PWD/libac_inject.dylib"
```

`ac-run.sh` 默认指向 `/Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app`，
可用 `AC_APP=/path/to.app` 覆盖；日志默认 `/tmp/ac-run.log`（`AC_LOG=...` 覆盖）。

## 已验证结论

- 游戏链接 MetalFX 仅 `MTLFXTemporalScalerDescriptor`，**无帧生成**（无 `MTLFXFrameInterpolator` 导入）
- 离线分支存在（`offline mode` / `OFFLINE_HUB_UNAVAILABLE` / `OFFLINE_WEBSTORE_UNAVAILABLE`）
- 存档为明文 ACDB 容器：`~/Library/Autosave Information/saves/*.sav`

## 代码导航与行为边界（2026-11-05 静态观察，仍然有效）

> 原「交接记录」里的磁盘/环境快照（dylib 字节数、mtime、SIP 状态、`/tmp/ac-run.log` 是否存在）
> 已过期删除——这些值每次都变，需要时现场测。

**锚点表（行号会漂移，一律 grep 定位）**

| 文件 | 锚点关键词 |
| --- | --- |
| `src/ac_inject.m` | `ac_init`（唯一安装入口，`__attribute__((constructor))`）、`ac_env_on`（开关解析）、`ac_hook_method`（换 IMP + 取原实现）、`ac_log` |
| 管线归档 | `ac_archive_ensure` / `ac_archive_save` / `ac_archive_add_render` / `ac_archive_add_compute` / `ac_archive_add_mesh` / `ac_bind_archive` |
| 管线钩子 | `hook_render_pipeline` / `hook_compute_pipeline` / `hook_mesh_pipeline` / `hook_compute_function`（老式入口转 descriptor） |
| MetalFX | `ac_find_temporal_scaler_class`（先试 `_MFXTemporalScalingEffectV4`，再按协议扫描）、`hook_encode`、`ac_fg_after_scaler`、`ac_present_hook` |
| 帧生成 | `gInterp` / `gInterpOut` / `gFGDrawable` / `g_origPresent` / `ac_make_tex` |
| 离线 | `AC_INTERPOSE` / `ac_connect` / `ac_sc_flags` / `ac_nw_status` / `ac_is_loopback` |
| 失焦鼠标 | `ac_warp` / `ac_associate` / `ac_hide_cursor` / `ac_cursor_guard_install` / `ac_nscursor_hide`（NSCursor 类方法） |
| drawable | `hook_next_drawable`（关闭 HiDPI：`contentsScale` 覆盖为 1.0 + 帧间隔打点 + 帧生成取第二个 drawable） |
| 登录 | `ac_login_setup` / `ac_do_login` / `ac_login_via_js` / `hook_wv_init` / `ac_pad_tick` |
| `ac-run.sh` | `AC_WEBCLEAN`（孤儿 WebKit XPC 清理）、`AC_OFFLINE`（环境透传）、`AC_GAME_ARGS`、`AC_LOGIN_USER/AC_LOGIN_PASS` |
| `build.sh` | 单条 `clang -dynamiclib` + `codesign -`（无优化级别、无 `-O2`，改动后需重跑） |

**读代码时注意到的行为边界（未验证，仅静态观察，供后续排查参考）**

1. `ac_env_on(name, dflt)` 与本仓 iOS 侧 `ACEnvOn` 语义相反：这里**缺失即取 dflt**，默认开的三项是 `AC_PROFILE/AC_FORCE_SCALE/AC_PIPELINE_CACHE`，`AC_FG/AC_OFFLINE` 默认关。
2. `AC_FORCE_SCALE` 在每个 `nextDrawable` 里把 `contentsScale` 覆盖为 1.0（即关闭 HiDPI），仅当原值 `>1.0` 时改写并首次打一行日志；游戏若写回 2.0，下一帧会被再次覆盖。
3. `AC_FG` 每帧会调用两次 `nextDrawable`（第一次返回给游戏，第二次存进 `gFGDrawable` 供插值帧用），drawable 池紧张时第二次可能取不到或阻塞，这是「实验」标注的实际风险点。
4. `ac_present_hook` 是在**第一次** scaler encode 时才安装到该 command buffer 具体类上；此前发生的 present 不受拦截。若首帧前就 present，帧生成会缺帧。
5. `ac_hook_method` 找不到方法时只把 `outOrig` 置 NULL、不报错，成败只能看 `ac_init` 里的 `钩子安装失败` 日志行 —— 判断「hook 是否真的挂上」必须看日志，不能看进程是否存活。
6. 日志全部走 stderr（`ac-run.sh --stderr /tmp/ac-run.log`），没有独立 fd/崩溃安全写路径；进程异常退出时日志尾部可能不完整。
7. 登录助手依赖 `-[WKWebView initWithFrame:configuration:]` 存在 + 登录页 `input[type=email]/input[name*=email i]` 选择器命中；README 标注「未在游戏内跑通」，属未验证代码路径。

**基线跑法（每次改动后都先跑这个，否则无法归因）**

```zsh
./build.sh
AC_WEBCLEAN=1 AC_OFFLINE=1 ./ac-run.sh "$PWD/libac_inject.dylib"
```

**必须给绝对路径**：`ac-run.sh` 把参数原样交给 `open --env DYLD_INSERT_LIBRARIES=…`，而 `open` 的 cwd 是 `/`，
传 `./libac_inject.dylib` 会 dyld 加载失败。核对日志：`inject init`、各 `钩子 … ok/missing`、
`WARMSTATS shards scan/ok/fail`、`offline: 拦截 connect`。

**其他未做项**：`AC_FG` 转正前先解决双 `nextDrawable` 取帧策略（同帧复用或显式三缓冲预算）；
登录助手要先抓登录页真实 DOM 再改选择器。本仓库未纳入 git，动手前建议先 `git init` 并把当前
dylib/源码作为基线提交。

**与仓内其他部分的关系**：`docs/plan.md` P6 的离线方案明确「复用 `AC_OFFLINE=1` 的三处拦截」，即本模块的 `connect`/可达性/`nw_path` 实现是 iOS 侧离线分支的上游参考；但 `AGENTS.md` 红线要求 iOS 兼容层工作不碰 `mac/`，两边改动不要交叉。

## S0 预热基线（已作废，2026-11-06）

原节记录冷启动/热启动两轮对比（`p50_ms` 0.12 vs 0.18、热启动 `adds≈10451` 等）与"按预置规则停止 S1+ 投入"的结论，
**前提已被推翻**：那轮"热启动"的 `adds≈10451` 说明 keys 一条都没跳过；后续会话进一步查明，
分片其实载入成功（`scan=25 ok=25 fail=0`），是切片时的 keys 重置与阈值误判把预热吃掉了。
两轮数据已删除，勿再引用。根因与修法见 1 节末，判据见「§D 未完成」。

## 顺带修掉的阻塞 bug（2026-11-05）

- **`ac_connect` 无限递归**：`dlsym(RTLD_NEXT, "connect")` 在 `__interpose` 下解析回自身，
  导致约 3300 层递归后 SIGILL（见 `~/Library/Logs/DiagnosticReports/scimitar-*-215829.ips`，
  崩溃线程 `recursionInfoArray` 指向 `ac_connect`）。已加自指检测，兜底改走
  `syscall(SYS_connect)`；`SCNetworkReachabilityGetFlags` / `nw_path_get_status` 同样加了自指兜底。
- **`atexit` 不执行**：游戏终止路径不走 `exit()`，统计改为在管线创建路径上按 10 s 节流落盘
  （`warmstats-<pid>.txt` 每次覆盖，`final=0` 表示运行中快照）。

## 失焦鼠标保护（2026-11-05）

**问题**：窗口模式下游戏持续 `CGWarpMouseCursorPosition`、`CGAssociateMouseAndMouseCursorPosition(0)`
并在失焦后继续隐藏光标，把光标拽回游戏窗口且系统级锁定鼠标，导致其他窗口点不动。

**做法**（默认开，`AC_CURSOR_GUARD=0` 可关；仅在**游戏不是当前活动应用**时生效，前台行为不变）：

| 拦截 | 失焦时的处理 |
| --- | --- |
| `CGWarpMouseCursorPosition` | 直接返回 `kCGErrorSuccess`，不再把光标拉回窗口 |
| `CGAssociateMouseAndMouseCursorPosition(0)` | 改成 `1`，不允许系统级锁定鼠标 |
| `CGDisplayHideCursor` / `+[NSCursor hide]` | 忽略；`hide/unhide` 是**类方法**，`ac_hook_method` 需传 `YES` |
| `NSApplicationDidResignActiveNotification` | 主动 `CGAssociate(1)` + `CGDisplayShowCursor` + `[NSCursor unhide]`，日志 `失焦：恢复鼠标关联并显示光标` |

实测：启动/切走时该日志正常出现，`NSCursor hide` 钩子安装成功（不再出现 `钩子安装失败`）。
鼠标能否在失焦后正常点击其他窗口需在真机游玩时确认——这一步自动化测不到。

## 性能检测入口逆向（2026-11-05）

目标：不依赖菜单点击坐标，直接从内部触发「性能检测」。静态结论（偏移相对 image base `0x100000000`）：

| 地址 | 作用 |
| --- | --- |
| `0x106b33ec0` | 返回 action id `0x9FDD3F6D`（即 `BenchmarkStart` 的 32 位 id） |
| `0x1017de1d0` | `FindActionById(manager, id)`：节点 `+0x44` 存 id |
| `0x1017de5c8` | `(manager, flag, node, 1)` 动作执行/可用性判定 |
| **`0x101ab1348`** | **跑分触发函数**：`[this+0x59]` 非 0 → 取 manager → 校验 `[this+0x60]` → 调上面两个 |
| `0x1032ead6c` | 无参 thunk：把 `"BenchmarkStart"+id` 注册进名字表（不是触发） |
| `0x10a09daac` | `benchmark/benchmark.dat` 读盘与解析 |

`AC_TRACE_TRIGGER=1` 会在 `0x101ab1348` 入口写 16 字节跳板（`ldr x16,#8; br x16; .quad`），
hook 打印 `obj / [obj+0x59] / [obj+0x60] / 调用次数`，随后经 trampoline 执行被搬走的前 4 条指令
（`sub sp,#0x50` + 3 组 `stp`，均非 PC 相对），再跳回原函数 `+0x10`。

- 需要 `vm_protect(..., VM_PROT_WRITE|VM_PROT_COPY)` 短暂改写 `__TEXT`，再改回 `RX` 并 `sys_icache_invalidate`。
- 入口字节会先校验必须是 `0xd10143ff`（`sub sp, sp, #0x50`），不匹配则跳过，避免版本不符时挂错。
- 实测已挂钩成功（`fn=0x10634d348 base=0x10489c000`，游戏正常运行）；启动/菜单阶段该函数**零调用**，
  说明它只由具体 UI 事件触发，hook 本身不改变流程。

## iOS 侧先例：TouchController 虚拟手柄（只借验收方法，2026-11-06）

iPadOS 26+ 有系统框架 `TouchController`（`TCTouchController`），iOS 侧曾用它做出**真 GCController**：
出现在 `GCController.controllers` 里、`extendedGamepad` profile 完整、合成触摸能让 `buttonA.isPressed`
真值翻转。**Mac 上没有这个框架**，且它的接入约束（主线程 attach、surface 尺寸同步、窗口未建好时
兜底挂 key window）都围绕「触摸 surface 叠加」这一 iOS 特有形态——**只能借验收方法，不能借实现**。

可直接照抄的三条判据：① `controllers` 里出现虚拟手柄并发 `GCControllerDidConnectNotification`；
② `extendedGamepad` profile 完整可读；③ 程序化改输入态后 `isPressed` 真值翻转。
外加一条探针习惯：hook `+[GCController controllers]`，看引擎到底有没有查过、何时查的。

机械细节（源码锚点 `app/Host/ACTouchControls.m`、`AC_TC_SELFTEST` 自检流程、`ACInstallControllersProbe()`）
见 `agents.md` 第 2 条，此处不重复。

## 本轮成果（2026-11-06，第五个 AI）

### 0. 假设清算：以下结论已被实测推翻，不要再引用

新版 AI 最容易踩的坑是把旧结论当事实继续叠加方案。逐条对账（证据时间 2026-11-06 20:0x）：

| 旧假设 | 现状 | 证据 |
|---|---|---|
| 新建 `MTLBinaryArchive` 容量上限 ≈ 48 MB / 42 MB | **推翻**。单片实测 287 MB 且写入成功，"42 MB 就 `MDB_MAP_FULL`"只在早期单档案实验里成立 | `pipelines-21.metallib` = 287,555,296 B，mtime 20:06 |
| 一台机器归档总量约 40 MB / 分片 1 MB 级 | **推翻**。25 片、合计 1.1 GB，单片刻度从 250 KB 到 287 MB 全谱系 | `du -sh ~/Library/Caches/ac-inject` = 1.1G |
| "36 片载入正常，覆盖率 92.9% 说明预热有效" | **推翻（原因与初判不同）**。分片**确实载入成功**（`scan=25 ok=25 fail=0 load_ms=1094`），但开跑 5 秒后就"写满"切新片，`ac_shard_open_new()` 把 `gArchiveMode` 覆写成 `new` 并 `ac_keys_reset()` → keys 清空、后续 `adds≈created`。`coverage=92.5%` 仍是"全新计入"的一侧数字 | `warmstats-28810.txt`、`/tmp/ac-run.log` 第 2 行 + 第 1240/8933/9653… 行 |
| 引擎没做预编译库，第 1/2 级还有收益 | **推翻**。`data=11832 / mtlb=11832`，211–220 MB 全是预编译 metallib | 见 10.3 |
| 第 4/5 级（`metal-source` + `metal-tt`）值得投入 | **第四级可用、第五级作废**（目标设备同 `applegpu_g18g`） | 见 10.5 |
| forge 解压算法是优化点 | **推翻**。Oodle2，解出只有 metallib，推不出管线描述符 | 见 10.4 |

**由此得到的真问题排序**：① 分片载入为什么整体失败（`archive=new` 吞噬了 1.1 GB 的既有成果，
预热链路当前等于没接）；② 归档体积与分片策略（1.1 GB 不可分发）；③ 才是"再多预编译一级"。

### 1. PSO 归档：容量结论已过期，分片机制仍在

**历史实验（保留，但仅作参照，结论已被上表推翻）**

早期用探针 [tools/capN.m](file:///Volumes/LexarSSD/Applications/acshadows-ios/mac/inject/tools/capN.m) 建 4 个并行空归档，
观察到 10,000 条 → 44,090,720 B 成功、11,000 条 → `MDB_MAP_FULL`。
当时的结论是"mapsize ≈ 48 MB、可用到 ~42 MB"。**该结论无法解释现状**（单文件 287 MB 写入成功），
说明容量随「新建 vs 从文件加载」以及进程内并发状态显著变化，`AC_SHARD_SOFT = 40 MB` 只是触发阈值，
**不是**文件大小的上界：实测单片可远超它。

探针新增了载入诊断，可在**不跑游戏**的情况下复核分片能否载入：

```zsh
clang -fobjc-arc -framework Foundation -framework Metal -o /tmp/capN tools/capN.m
/tmp/capN load            # 默认扫 ~/Library/Caches/ac-inject，逐个 newBinaryArchiveWithDescriptor(url:)
```

2026-11-06 实测结果：`ok=25 fail=0 load_ms=272`，**独立进程里 25 个分片全部载入成功**。
内存口径要看 `phys_footprint` 而不是 RSS：

```
rss=785 MB  footprint=86 MB  metal_alloc=0.1 MB   (recommendedMaxWorkingSetSize=12124 MB)
RELEASED  footprint 86 -> 17 MB   metal 0.1 -> 0.1 MB
```

结论两条：① 785 MB 主要是**文件映射的干净页**，不占 Metal 分配、也不进 GPU working set，
按显存口径算是 **0**，真实占用 86 MB 且释放后能还回去；② 所以 `archive=new` 不是"文件坏了"
也不是"载入太占内存"，而是**游戏进程内**的条件差异（内存压力 / 调用时机 / 代码路径），
排查方向应转向 inject 侧埋点（已在 `WARMSTATS shards` 行落地），而不是文件本身。

**已实现（`src/ac_inject.m`，搜 `AC_SHARD_SOFT` / `ac_shard_advance`）**

- 分片文件 `pipelines-<n>.metallib` + 同名 `.keys`；`AC_SHARD_SOFT = 40 MB` **只是触发阈值，不是上界**
  （实测单片 287 MB：估算 `gShardSize + gShardNew*per` 偏低时，切片会在远大于 40 MB 的位置才发生）；
- 启动时扫描目录、按编号升序载入**全部分片**，`binaryArchives` 绑定整个数组；
- 写入前用 `gBytesPerEntry`（上次 大小/条数）估算，接近阈值**先同步序列化再切**，
  避免「内存里有、落盘失败、整片丢失」；
- 递归互斥锁 `gArchiveLock` 串行化 add / save / 切片（此前无锁导致同一进程内
  serialize 与 add 并发，出现 `Nothing to serialize` 与虚假写满，容量呈 55→18→4.8 MB 衰减）；
- `Nothing to serialize` 视为空档，**不触发切片**；序列化失败**不写 keys**；
- keys 为**全局单文件** `pipelines.keys`，不再与单个归档字节数强绑定（旧做法在切片与归档增长时
  反复作废，等于让预热永远从零开始）；序列化失败时仍不写 keys。

**实现缺陷（2026-11-06 晚，已用日志定位并修复）**：载入本身没问题，坏在**切片判定与 keys 语义**。
一次真实会话（pid 28810）的完整时间线：

```
[AC] 33.231 归档载入: 25 片，当前写入 pipelines-24（2 MB）        ← 载入成功
[AC] 38.511 归档分片写满（19 MB），切换下一片 → pipelines-25      ← 5 秒后就判"满"
[AC] 51.296 归档分片写满（280 MB）→ pipelines-26
[AC] 53.234 归档分片写满（39 MB）→ pipelines-27
[AC] 06.648 归档分片写满（28 MB）→ pipelines-28
[AC] 30.996 归档分片写满（2 MB）→ pipelines-29                    ← 2 MB 也判"满"
```

三处联动缺陷与对应修法：

| 缺陷 | 后果 | 修法 |
|---|---|---|
| `gBytesPerEntry = gShardSize / gKeyCount`，而 keys 该片只剩 17 条 → 算出 ~120 KB/条 | `est` 几秒就冲破 `AC_SHARD_SOFT`，19 MB / 2 MB 也判"写满"（也解释了历史 250 KB–287 MB 的碎片谱系） | 改为**本 session 实测增量**(字节/新增条数) 做 EWMA + `ac_per_clamp()` 钳到 **4 KB–1 MB**；总量按增量维护（`gTotalShardBytes += size - gShardSize`），切片时上一片贡献不被清零 |
| 切片时 `ac_keys_reset()` | keys 被按分片清空 → 已归档 PSO 全部重加（`adds≈created`、`coverage` 虚高） | keys 改为**全局单文件** `pipelines.keys`（v2 头只记分片规模、不参与失效判定）；切片只 `ac_keys_save()` 不重置；首次升级会从 31 个旧 `pipelines-*.keys` **迁移 36,056 条** |
| `ac_shard_open_new()` 覆写 `gArchiveMode = "new"` | `WARMSTATS archive=` 谎报冷启动，把"载入成功+切片"伪装成"载入失败" | 新增 `gShardRolled` 计切片次数，`archive` 只在从未载入成功时才报 `new`；输出格式变为 `archive=loaded rolled=N` |

**升级后第一件事**：确认 `WARMSTATS` 出现 `archive=loaded rolled=0|N` 且 `adds` 明显小于 `created`；
若 `adds` 仍接近 `created`，说明 keys 命中链路（指纹计算）还有问题，别再归因于载入。

**1.1 per-entry 估算改成本 session 实测增量（2026-11-06 晚）**

旧做法 `gShardSize / gKeyCount` 会被 keys 条数与实际条目数不一致带偏，实测算出 ~151 KB/条
却被 64 KB 上限钳死 → 判满偏晚 → 单片涨到 287 MB。现在：

- `gBytesPerEntry` 用**本次落盘的字节增量 ÷ 新增条数**做 EWMA（7:3），只接受 4 KB–1 MB 的测量值；
- `ac_per_clamp()` 上限从 64 KB 放宽到 **1 MB**（151 KB 是真实值，重型 render PSO 的二进制本来就大）；
- 切片阈值因此重新变得可控，日志里 `归档估算: 每条 …B` 应稳定在几万到十几万字节。

**1.2 K3 覆盖集裁剪（2026-11-06 晚，opt-in）**

`MTLBinaryArchive` 不能删单条，只能重建；所以裁剪单位是**整片淘汰**。

- keys 升级到 **v3**：每行 `<指纹> <命中次数> <所属分片>`。命中次数在 `ac_keys_hit()` 里累加，
  是"值不值得留"的唯一客观信号（游戏这次又请求了它）。旧 v2/迁移格式仍可读，count 默认 1、shard=-1。
- 启动时若设置了 `AC_ARCHIVE_KEEP_MB=N` 且全部分片超过 N MB，就按「片内 keys 累计命中次数」从低到高
  整片删除，**同时删掉该片的 keys**（否则会跳过已被删除的归档，造成永久未命中）。
- 淘汰结果写进 `WARMSTATS trim evicted_shards=… evicted_keys=… archive_mb=…`。

用法：`AC_ARCHIVE_KEEP_MB=512 ./ac-run.sh "$PWD/libac_inject.dylib"`。
**默认不开**（未设置即不裁剪），因为删文件不可逆；建议先跑几局把命中次数养起来再开。
诚实的代价：某片里若有"只在某个剧情点用一次"的 PSO，被裁掉后下次到那里会重新编译一次。

### 2. 工具 `acstool`（`/Volumes/LexarSSD/Applications/acst/tools/acstool.c`）

单文件 C，`clang -O2 -o acstool acstool.c`。段偏移、基址、函数起点全部从 Mach-O 读取，无硬编码。

| 子命令 | 用途 |
|---|---|
| `info` | 段布局 + 函数起点总数（本二进制 661,120） |
| `s <子串>` | 找 ASCII 字符串 → vmaddr |
| `fn <addr>...` / `fn --range lo hi` | 地址归属函数 / 列区间函数起点 |
| `str <vmaddr>` | ADRP+ADD（取地址）、ADRP+LDR（解引用）、ADRP+LDR W 三种引用 |
| `bl <vmaddr>` | BL 直接调用者 |
| `imm <hex>` | `movz`+`movk` 装载 32 位常量（精确 imm16 匹配） |
| `w <vmaddr> [n]` | 原始指令字 + 自动解 ADRP 页目标 / BL 目标 / ldr 全局地址 |
| `vtable <vmaddr> [n]` | 虚表槽位 + TEXT 归属 + 所属函数 |
| `actions <注册函数>` | 反查动作注册表：输出 `id  名称` 全表 |

产物：`actions.txt`（262 条 `id → 名称`，搜 `Benchmark` 只有 `BenchmarkStart` /
`BenchmarkShowPrevious` 两项）。

### 3. 逆向结论（地址相对镜像基址，ASLR 无关）

| 偏移 | 含义 |
|---|---|
| `0x9FDD3F6D` / `0x50549140` | BenchmarkStart / BenchmarkShowPrevious |
| `0x384C27F3` / `0xC6F3598` / `0x22DA8086` | OptionsApply / OptionsResetToDefault / OptionsResetSelectedOptionToDefault |
| `0x101ab1348` | **设置页刷新分发器**：`[obj+0x59]` 门 → 宽高比对 → 依次 exec 上述动作（含 benchmark 块，见下） |
| `0x1017de1d0` / `0x1017de5c8` | FindActionById / 动作执行 |
| `0x101432600` | 名字+id 注册表插入（262 个调用者） |
| `0x1029617e0` | BenchmarkStart 动作对象构造器：装 vtable `0x10b8c51e8`，注册 `("BenchmarkStart", 0x9FDD3F6D)` 到 `0x10bf26350` |
| `0x106b33ec0` 等 | 各动作的 id getter（vtable `+0x40` 槽） |

### 4. 「自动开始跑分」四条证伪（不要重复踩）

1. `benchmark.dat` 加载函数 `0x10a09daac`：跑分全程 0 命中 → Mac 走别的资源路径；
2. `0x101ab1348` 的 benchmark 块：真实运行中 `FindActionById(0x9FDD3F6D)` **一次都没发生**，
   日志里 exec 的是 Options 三个动作 → 该函数是设置页刷新；
3. 直接调用：`manager = *(0x10bf26350)` 有效但 `FindActionById` 返回 **NULL**；
   游戏自己用的 manager（历史日志 `0x126a026d0`）里也只有 Options，没有 Benchmark；
4. 结论：**action manager 是「每页面一个实例」**，`BenchmarkStart` 只注册进「跑分页面」
   的 manager，页面未打开时任何 manager 里都查不到。

保留实现：`ac_bench_exec_try()`（搜该名），任一 manager → Find → `exec(manager,1,node,1)`；
一旦能拿到跑分页 manager 即可直接开跑，无需再改逻辑。

### 5. 开关一览（本轮新增/变更）

| 变量 | 默认 | 作用 |
|---|---|---|
| `AC_PIPELINE_CACHE` | 1 | 管线归档（分片）总开关；`0` 完全关闭 |
| `AC_TEXSTATS` | 0 | 纹理 usage 统计（device+heap 两级 hook，含 heap 容量/placement 归属/`metal_alloc` 显存口径、峰值 footprint、Top8 大纹理），10 s 节流写 stderr 与 `~/Library/Caches/ac-inject/texstats-<pid>.txt` |
| `AC_RENDER_SCALE` | 1.0 | 内部渲染比例：`contentsScale` 直接取该值。`0.75` → 像素量 56%，显存/带宽同比降、画面略软；`>1` 会开 HiDPI（需同时 `AC_FORCE_SCALE=1` 才生效） |
| `AC_TEXCLEAN` | 0 | 清 `ShaderWrite` 标志（**已实测必崩，仅保留做对照实验**） |
| `AC_TEXCLEAN_VIEW` | 0 | 清 `PixelFormatView` 标志（**已实测必崩：清到第 36 个纹理即 abort**） |
| `AC_TRACE_TRIGGER` | 0 | 挂钩 trigger/find/exec 并打印 id 与 manager |
| `AC_TRACE_LOADER` | 0 | 挂钩 `benchmark.dat` 加载（Mac 上不命中） |
| `AC_TRACE_FILE` | 0 | interpose openat/write/close，过滤 `saves|benchmark|.forge` |
| `AC_EXEC_BENCH` | 未设 | 秒数；到点执行 `ac_bench_exec_try()` |
| `AC_PROBE_ACTION` | 0 | 记录 manager 并打印动作节点（未完成） |
| `AC_CURSOR_GUARD` | 1 | 失焦时阻止游戏拽回/隐藏光标 |

### 6. 当前状态与下一步

- **未做**：K3 覆盖集裁剪、K2 命中校验（>5 ms 创建计数对比）。优先级见 §D。
- **虚拟手柄路线已定性为 entitlement 阻塞**：`IOHIDUserDevice` 需要
  `com.apple.developer.hid.virtual.device`（`MacOSX27.2.sdk` 的 `IOHIDUserDevice.h` 明文），
  该 entitlement 只能由 Apple 签发——**关 SIP 无效、root 无效**（`sudo ./vpadroot --test` 实测同样失败），
  DriverKit HIDDriverKit 同理。注入在游戏进程内的 dylib 更不可能拿到。
- **剩下两条可行路线**：① 键盘导航 `acst/tools/keysend.m`（`activate` 置前台 + 发方向键/Return，无需 root）；
  ② 进程内伪造 GCController（swizzle `+[GCController controllers]` 返回代理对象，由引擎自己轮询）。
- **客观验收信号（不靠截图）**：键盘驱动菜单进入设置/跑分页时，注入层会打印 `find id=0x384c27f3`（OptionsApply）
  等行；页面没打开时该函数零调用。手柄打开跑分页后用 `ac_bench_exec_try()` 作「已到页面」判定。
- **输入别抢 handler**：伪造手柄**不要注册** `pressedChangedHandler`，让 scimitar 自己轮询
  ——注册会与游戏自身输入路径抢槽位（iOS 侧 ACHaptics 已踩过）。

## 本次会话总结与 iPad 移植建议（2026-11-06）

### A. 本轮实际完成的事（按验证强度排序）

| 项 | 状态 | 证据 |
|---|---|---|
| **进程内伪造 GCController** | ✅ 真机跑通 | 游戏日志 `+[GCController controllers] 被调用 #1（真实=0）`；`tap down` 使主菜单选中项从「公元 1579 年」移到「公元前 431 年 奥德赛」；`tap a` 关闭「在线服务错误」弹窗 |
| PSO 分片归档 | ⚠️ 待修 | 载入成功（`scan=25 ok=25 fail=0 load_ms=1094`），但 5 秒后即误判"写满"切片 → `gArchiveMode` 被覆写成 `new`、`ac_keys_reset()` 清空 keys → `adds≈created`、预热失效。根因见 1 节末（`gBytesPerEntry` 被污染） |
| 签名/entitlement 定性 | ✅ 闭环 | `Signature=adhoc`、`TeamIdentifier=not set`、entitlements 仅剩 2 条沙盒项 |
| Ubisoft 网络链路 | ✅ 证伪非网络问题 | stash：44 ms、`Ubi-Forwarded-By: ue1-p-us-im-nginx-*` 有响应 |
| `Ubi-AppId` 提取 | ✅ 内存实证 | `5eec4427-17ae-460d-8d5c-349e79a65c4b`，服务器对它返回 401「ticket missing」而非 400 invalid |
| DLC 隔离 | ✅ 22 GB / 186 文件 | 清单 580→389、595→409，启动验证无缺失报错 |

### B. 失败链条（务必不要在 iPad 上重复踩）

```
改 Info.plist（CFBundleVersion 1.0.35→1.0.350）
   ↓ codesign: invalid Info.plist (plist or signature have been modified)
必须重签 → ad-hoc（无证书）→ TeamIdentifier 丢失
   ↓
Security 框架拒绝所有需要身份的调用
   ↓
[MobileAuth] ubiservices::sharedPref_get : error : -34018  (errSecMissingEntitlement)
   ↓
拿不到 security ticket → 育碧 WS 返回 1008 → 游戏误报「无法连接到互联网 ANIMUS-7-00000」
   ↓
StoreKit 同样失效 → DLC 授权不成立 → 弹「缺失内容」
```

**关键认知**：`-34018` 与 Apple ID 是否登录、SIP 是否关闭、是否 root、代理是否可用**全都无关**。
它是签名身份问题，ad-hoc 签名天然无解（手写 `keychain-access-groups` 会被 AMFI 直接 SIGKILL）。

### C. 给 iPad 移植的 7 条建议（重点）

**1. 把「账号 / 内购 / Keychain」从设计阶段就划为不可用**

iPad 版必然走侧载或重签，签名身份一定丢。不要设计任何依赖 `StoreKit`、`Keychain`、
`NSUserDefaults(suiteName:)` 共享容器、iCloud 同步的功能路径。启动即走离线分支，
并在 UI 层明确隐藏所有需要在线授权的入口（避免用户点进去看到错误弹窗）。

Mac 上的教训是：Game Center / StoreKit 相关的弹框会在最不合适的时机抢焦点
（`storeuid` 进程的 AMS 登录框盖住游戏画面），而它无法被游戏自身的 UI 屏蔽。

**2. 手柄方案优先用「进程内伪造 GCController」，不要先试 IOHIDUserDevice**

Mac 实测：`IOHIDUserDevice` 需要 Apple 私有 entitlement `com.apple.developer.hid.virtual.device`，
**root 无效、关 SIP 无效**（`sudo ./vpadroot --test` 同样失败）。iOS 上更严，不要浪费时间。

已验证有效的方案（可直接移植）：

- 定义 `ACPadButton` / `ACPadAxis` / `ACPadDpad` / `ACPadExtended` / `ACPadController` 五个纯 NSObject 代理类；
- swizzle `+[GCController controllers]` → 返回 `@[gFakePad]`，`+[GCController current]` → 返回 `gFakePad`；
- 错峰多次 post `GCControllerDidConnectNotification`（实测游戏只绑定两个通知常量，
  **不绑定** `_OBJC_CLASS_$_GCController`，所以通知比类方法更关键）；
- **不要依赖回调**：实测 `handler: btn=0 prof=0` 恒为 0，引擎是逐帧轮询，
  只要 `isPressed` / `value` 状态正确即可；但回调仍建议实现，作为兼容兜底；
- 未实现的 selector 一律返回 nil（`gamepad` / `microGamepad` / `motion` / `battery` / `haptics` / `light`），
  `physicalInputProfile` 返回 `extendedGamepad`。

iOS 侧已有 TC（TouchController）先例，但那是 iPadOS 26+ 私有框架，覆盖面窄、随系统版本可能消失。
**伪造 GCController 是纯公开 API 的 swizzle，更稳、更通用，建议作为主方案。**

**3. PSO 分片实现可以搬，但不要相信"mapsize ≈ 48 MB / 42 MB 上限"**

`MTLBinaryArchive` 的容量会随「新建空档 vs 从文件加载」和进程内并发状态明显变化：早期单档案实验
得到 42 MB 就 `MDB_MAP_FULL`，而现网单片已实测到 **287 MB 写入成功**、总量 1.1 GB / 25 片。
所以**别把 40 MB 当硬上限去设计**——它是触发切片的阈值，实测会大幅超出。
iPad 的 GPU/CPU 更弱，PSO 组装开销占比更高，预热收益应该更明显。

必须照搬的三条：

- 单片阈值设 **40 MB 并在估算偏高时宁可早切**（把 `gBytesPerEntry` 的偏差方向算清，
  否则会出现单片 287 MB 与单片 250 KB 并存的极端分裂）；
- add / save / 切片全部串行化（递归互斥锁），否则会出现虚假写满（实测 55→18→4.8→0.5 MB 衰减）；
- `Nothing to serialize` 视为空档**不切片**，序列化失败**不写 keys**。

**必须先修的坑（Mac 上已实测踩中）**：`archive=new` 说明分片整体载入失败后代码静默新建，
既丢了预热成果又在 `WARMSTATS` 里看不出来。移植时**第一件事**是给载入失败加计数与降级，
否则 iPad 上同样会"看起来覆盖率 92%、实际每局都从零编"。

**已知 bug（尚未修）**：Mac 上出现日志 `归档分片写满（1 MB），切换下一片` 并切到第 40 片，
与 `AC_SHARD_SOFT = 40 MB` 矛盾，疑为 `gShardSize` 初始化或空档归零被误判。
现网分片大小实测从 250 KB / 346 KB / 2.4 MB 到 287 MB，**两个方向都失控**，
说明估算值 `gBytesPerEntry` 在多次载入/切换后被污染。移植前必须先定位，否则条目会被摊薄到无意义的碎片里。

**4. 绝对不要改 Info.plist**

Mac 上仅把 `CFBundleVersion` 从 `1.0.35` 改成 `1.0.350`，就让整个 bundle 变成
`invalid Info.plist (plist or signature have been modified)`，进而引发上面整条失败链。
iPad 侧同理，且更难恢复（没有 `codesign -s -` 这种简单重签路径）。

如果需要版本号相关的兼容处理，放在运行时 hook 里，不要碰 bundle 内的 plist。

**5. 网络问题不要先怀疑代理**

Mac 上花了不少时间查代理，最终 stash 证明：DNS 正常、TLS 正常、44 ms、
服务器返回 `Ubi-Forwarded-By: ue1-p-us-im-nginx-*`（育碧 nginx 真的有响应）、
游戏进程有三条活跃 TLS 连接。**失败点在认证，不在网络。**

排查顺序建议：先看应用层响应头（有没有 `Ubi-*` 头 → 说明穿透成功），再看 entitlement，
最后才怀疑网络。

**6. 调试能力要提前规划**

Mac 上能 `lldb -p <pid>` 直接 attach（因为 SIP 关闭），可以扫内存、下断点、提取运行时字符串。
iPad 上没有这个便利：

- 调试版：`debugserver` + lldb 远程，但需要 `get-task-allow`，与「丢 entitlement」的结论冲突；
- 发布版：只能靠注入库自己打日志（stderr / 文件 / socket）；
- 建议在注入层内置一套「内存扫描」能力（本轮扫 `Ubi-AppId` 用的就是
  `SBProcess.GetMemoryRegions()` + 分段 `ReadMemory` + `bytes.find`），不依赖外部调试器。

**7. DLC / 内容包裁剪可以照做，注意 chunk 嵌套**

实测结构：`dlc_20/` 里还嵌套了 `dlc_20/dlc_20/`（18 个 webm），
用 `ls` 生成路径清单会漏掉，必须用 `find -type f`。
剥离清单里的条目不会影响本体（三轮启动验证 PSO 覆盖率 93.1% / 92.8% / 92.9%，差异在噪声内）。

但注意：**DLC 的入口和宣传物料在 forge 包内部**（`DataMacOS_Japan.forge` 8.7 G 等），
无法单独剥离；点进去只会弹「缺失内容」，不影响本体流程，属可接受残留。

**8. 纹理 usage / Apple GPU 无损压缩：已实测，别再踩（2026-11-06）**

Mac 版实测（`AC_TEXSTATS=1`，hook device 的 `newTextureWithDescriptor:`/iosurface/shared/
heap 三个入口 + heap 实例化后挂 `newTextureWithDescriptor(:offset:)`；游戏不走裸 device 路径，
**必须挂 heap**）：一个完整加载周期累计 **11,291 个纹理 / 34.0 GB 分配**，分布：

| bucket | 数量 | 体积 | Apple GPU 无损压缩 |
|---|---|---|---|
| read+rt（正常） | 3935 | 18.5 GB | ✅ 保留 |
| `shaderWrite` | 1005 | 4.7 GB | ❌ 被关 |
| `PixelFormatView` | **5712** | **10.5 GB** | ❌ 被关 |
| write+view | 635 | 252 MB | ❌ 被关 |
| 非 private 存储 | 86 | — | ❌ |

**≈15.5 GB（45%）的纹理带宽损失给了这两个标志**，这是 iPad 版带宽预算的底线数据
（iPad 带宽不到 Mac 一半，这 45% 实打实吃帧率）。

**A/B 清理实验已做，结论：注入层清标志 = 必崩，死路**：

| 配置 | 运行 | 结果 |
|---|---|---|
| `AC_TEXCLEAN_VIEW=0`（只统计） | 2 | ✅✅ 存活 |
| `AC_TEXCLEAN_VIEW=1`（清 view 标志） | 2 | 💀💀 **每次都恰好清到第 36 个就 abort** |

清掉的 36 个全是 1x1/4x4 占位纹理——引擎随后对它们 `makeTextureView` 做格式视图，
Metal validation 断言 → 引擎 CrashAnalyzer 主动 `abort("Terminating process")`。
注意崩溃线程名（USHttpEngine/Loading Thread）是假象：abort 是全局终止路径，
先撞上的线程背锅，与纹理无关（曾因此误判为网络/资源问题）。

**定性**：育碧的 descriptor 是「全家桶复制粘贴」惯性（5712 个 view 标志里绝大多数
体积上不需要重解释，4x4 占位纹理带 view 纯属浪费）——**脏**；但运行时真的消费这些
标志——**自洽**。省回这 10.5 GB 压缩只能在引擎内部按真实用途收紧 usage，注入层不可达。

给 iPad 的操作建议：**移植时不要动任何 usage 标志**；`AC_TEXSTATS=1` 的分布
（hook device+heap 两级）可直接复用作为 iPad 侧的带宽诊断基线；hook 注意
`MTLPixelFormatDepth16Unorm`（不是 D16Unorm），且 descriptor 属性要用强类型
`MTLTextureDescriptor *` 访问（id 上点语法会撞多个同名方法编译错误）。

**8.1 量化补全与一次静默回归（2026-11-06 晚）**

上面那组 11,291 / 34.0 GB 是**早期构建**的结果。近期会话的 `texstats-<pid>.txt` 只有
`total=1 bytes=0.0MB`——统计实际上已经失效，原因是 `hook_new_heap` 里用了一个一次性开关
`gHeapHooked`：**只挂第一个 heap 实例的类**。引擎存在多个 heap 具体类时，后续 heap 上的
placement 纹理全部漏统计。已修：

- **挂全部 heap 类**：用 `gHeapClassesDone` 集合记录已挂钩的类名，每出现新类补挂一次；
  原始 IMP 存在**类对象的关联对象**里（`kACHeapOrigKey`），不再共用一个全局函数指针
  （否则第二个类会调用错的原实现）。
- **累计 heap 容量**：`newHeapWithDescriptor:` 里累加 `heap.size`，并记 `count`。
- **placement 纹理按 heap 归属**：`newTextureWithDescriptor:` / `:offset:` 命中时，
  按描述符估算字节（`w*h*d*array*bpp`）累加到该 heap 的关联对象，并用
  `NSHashTable weakObjectsHashTable` 保留弱引用以便 dump 时遍历存活 heap（不延长生命周期）。
- 汇总用 Metal 权威口径 `heap.usedSize`，与描述符估算值并列输出，两者差异即"heap 里还有非纹理资源"。

**8.2 口径警告：`total` / `bytes` / `util` 都是累计值，不是当前占用**

首次跑通后（pid 28810）立刻踩到三个误读陷阱，读数前务必看完：

```
TEXSTATS total=194960 bytes=255116.9MB      ← 累计创建过 19.5 万个纹理、共 255 GB「分配过」
TEXSTATS vram metal_alloc=4889.2MB max_working_set=12124.2MB footprint=8985.0MB
TEXSTATS heap count=1514 cap=4698.8MB placement_tex=194874/254781.8MB util=5422.3% live=197
TEXSTATS heap used_total=0.0MB live_cap=4352.1MB fill=0.0%
```

1. **`total` / `bytes` / `placement_tex` 是累计**，含流式加载反复创建销毁的纹理，会到 255 GB，
   不代表显存。**当前显存看 `metal_alloc`（4.9 GB）**。
2. **`util` 无意义**（这里 5422%）：分子是累计纹理字节，分母是累计 heap 容量，量纲不可比。
   该字段应忽略，等改成"存活纹理字节/容量"后再看。
3. **`usedSize` 在这些 heap 上恒为 0**（`fill=0.0%`）：这批是 `type=1`（placement heap），
   `heap.usedSize` 不可用。所以"heap 填了多少"目前**无法从 Metal 侧读到**，只能靠 placement
   纹理累计值间接推断，而它又是累计的——这是待补的口径缺口。
4. `heap count` 与 `cap` 是累计创建过的 heap 数/容量；`live` / `live_cap` 才是当前存活。
   实测存活 heap 容量占 `metal_alloc` 约 **90%**——heap 预分配就是显存主体，这是降显存的抓手。
   （具体数值见 `acst/acst.md` 的 WhiteRoom 实测表；早期一批数字取自登录/警告框阶段，已作废。）
   **WhiteRoom 的读数必须标注角色数**：无存档时默认展示 2 个主角、读档后只展示活跃的 1 个，
   两种状态的角色资产不同，显存不可比（机制见 `acst/acst.md` 同名小节）。

**8.3 字节口径已换成 Metal 对齐尺寸（2026-11-06 晚）**

上面那些 `bytes` 早期是 `w*h*d*array*bpp` 的粗估，会低估行对齐与填充；已改为
`[device heapTextureSizeAndAlignWithDescriptor:]`（buffer 用 `heapBufferSizeAndAlignWithLength:options:`），
失败时才回退到估算。同时修掉两个把 `other` 算成负数的口径错误：

- `newBufferWithLength:options:` 内部会走 `:offset:` 变体，两个 hook 各记一遍 → **2×**。
  按 offset 建 `offset→len` 映射去重后，`heaprow` 才自洽（`maxend ≤ cap`，整块 heap 里
  塞两个 608 MB buffer 的假象消失）。
- `other = metal_alloc - heap_cap - heap 外纹理/buffer`。heap 容量已含其中的资源，
  再加一遍必然为负。修正后 `other` 稳定在 **约 3%（160 MB 量级）**，账基本平。

**一个仍未解决的残余**：`inside_heap` 的 tex+buf 之和仍大于 `heap_cap`（实测超出约 50%），
指向纹理记账对"一个 descriptor 建出多个 mip/切片"的处理仍偏粗（每块都按整尺寸计）。
不影响 `other`（只依赖 heap_cap），但 bucket 数字用于决策前需再校一次。

新增输出行（写 `texstats-<pid>.txt`）：

```
TEXSTATS vram metal_alloc=…MB max_working_set=…MB footprint=…MB
TEXSTATS heap count=… cap=…MB placement_tex=…/…MB util=…% live=…
TEXSTATS heap used_total=…MB live_cap=…MB fill=…%
TEXSTATS heaprow cap=…MB used=…MB tex=…MB type=… storage=…     ← 按 cap 倒序，最多 10 行
```

读法：`metal_alloc` 是 Metal 真正分配的总字节（显存口径的分子）；`heaprow` 定位到具体 heap；
`used_total / live_cap` 反映 heap 预分配是否浪费（fill 低说明容量开太大，这也是可优化项）。

**8.2 驻留拆分：把 `metal_alloc` 算平（2026-11-06 晚，已与 Metal HUD 对齐）**

`AC_TEXSTATS=1` 实测 `metal_alloc=5393.4MB`，**与 Metal HUD 显示的显存一致**，口径确认可信；
同局 `footprint=10216.8MB` 是主机内存，两者不要混用。

但 bucket 是**累计分配**（同局 283 GB），回答不了"5.4 GB 驻留里谁占的"。故新增存活跟踪：
用 `NSHashTable weakObjectsHashTable` 持有纹理/buffer 的弱引用（**不延长生命周期**），
dump 时对每个存活对象取 `allocatedSize` 求和——这是 Metal 自己的权威占用值，不是描述符估算。

```
TEXSTATS live metal_alloc=…MB tex=N/…MB buf=N/…MB other=…MB
TEXSTATS live bucket=<name> count=N bytes=…MB      ← 仅存活对象，可与上面 tex 相加核对
```

`other` 是 `metal_alloc` 减去存活纹理与 buffer 后的余量（heap 元数据、acceleration structure、
间接命令缓冲等）。**核对方式**：`tex + buf + other ≈ metal_alloc`；若 `other` 异常大，
说明还有第三条分配路径（如 `newHeapWithDescriptor:` 之外的共享/IO 资源）没被覆盖。

Texture 注册点：device 的 `newTextureWithDescriptor:` / `:iosurface:plane:` / `newSharedTextureWithDescriptor:`，
以及 heap 的 `newTextureWithDescriptor:` / `:offset:`（引擎主路径）。
Buffer 注册点：device 与 heap 的 `newBufferWithLength:options:`。

**9. Metal 3 binary archive harvesting：PSO 预编译收益靠它，别指望 Metal 4（2026-11-06 修正）**

- **Metal 4 显式编译不可达**：`MTL4Compiler`、Function Descriptors、模块化编译 API 改的是引擎
  **构建管线的方式**，注入层无从下手。
- **Metal 3 形态可达**：`MTLBinaryArchive`（iOS 14+）+ 描述符上可写的 `binaryArchives`，
  配合 `addRenderPipelineFunctions(descriptor:)` 与 `serialize(to:)`，**不需要引擎源码**。
  链路：拦截 PSO 创建 → 绑定预建 archive → 顺带收集新增 → 序列化。
  第四级（`metal-source` 提 `.mtlp-json`）可用，第五级（`metal-tt`）已作废，见 10.5。

**版本兼容：不是硬失效，而是后台升级（2026-11-06 修正）**：二进制存档里仍保留 air64 IR
切片，但 Metal 会在**操作系统更新或 App 安装时后台异步地把离线生成的存档优雅升级**，
保证前向兼容。所以不要把它写成「升级后必然失效」，正确表述是：

- 升级窗口期内，新版本首次运行可能仍回落到 IR 重编译（此时旧二进制尚未升级完）；
- 因此升级后应**重新观测**首次启动与关卡加载的预热指标，别把这段一次性回落误判成
  hook 失效或分片损坏；
- 兜底仍然要有：archive 里保留 IR 切片就是 Metal 自己的回退路径，别手工裁剪。

**与本项目现状的关系（2026-11-06 修正）**：链路代码在跑，但**预热尚未真正生效**——
`WARMSTATS` 里所有长会话都是 `archive=new`，磁盘上 25 片 / 1.1 GB 没有被载入，
`coverage=92.6%` 只是"全新档案内 add/created"。定位应写成「已实现、载入待修」，而不是
「已稳定」。离线链路只用到第四级（`metal-source`），第五级已否决（10.5）。

**10. 离线编译（Offline Compilation）与 -Os 尺寸优化：把 GPU 二进制生成搬到构建时**

**10.1 分级与现状（原「演进脉络 / 工作流」已删）**

GPU 二进制生成分四级：源码→AIR（CPU 密集）、AIR→Metal 库、库→PSO（GPU 二进制，**卡顿主源**）、
PSO 缓存。实测引擎已把前两级搬到构建时（10.3），第四级由 `MTLBinaryArchive` 承担，
所以本项目只做第三级。原节的 Metal 编译通识与 `metal -N` / `metal-tt` 命令示例对本品已无用途，故删。

**10.2 `-Os`（Optimize for Size）**

Metal 编译器默认会做**函数内联**与**循环展开**——前者省掉调用开销、后者暴露并行性并省分支，
但两者都会让代码体积膨胀。`-Os` 限制这类尺寸扩展型变换：

- 好处：GPU 二进制更小、编译时间更短；
- 代价：运行时性能可能下降（取决于具体程序）。
- Blender 3D 实测：Apple Silicon 上编译着色器管线**最多快 1.4×**，渲染时间影响很小甚至无影响；
  Intel GPU 上同场景渲染**最高快 1.6×**（较小程序能利用更少的指令缓存缺失/寄存器溢出）。
- 启用方式三种：

```
Xcode:  Build Settings → Metal Compiler - Build Options → Optimization Level → Size
命令行: xcrun metal -Os large_shader.metal
运行时: MTLCompileOptions.optimizationLevel = MTLLibraryOptimizationLevelSize
```

**对本项目的意义**：`-Os` 不改变 PSO 数量，只压低单个程序的二进制体积，因此对**归档体积**
有效（1.1 GB 现状下这是真需求），对**创建耗时**无效。但它只能作用于我们自己构建的管线，
而我们的管线本来就是运行时抓来的——想用 `-Os` 就得走"第四级导出 `.mtlp-json` → `metal -N` 重编"
这条路，属于**重编译现有描述符**，不是省掉一次编译。帧率敏感的重型 shader 别默认开，
先用 Blender 那套口径（编译时间 vs 渲染时间）在本机量一遍再决定。
注意：**引擎自己没用 `-Os`**（实测 `optimizationLevel=0`，见 10.3），我们改不了它的库。

**10.3 实测结论：引擎只做到第 2 级（2026-11-06 实测）**

探针：在 `object_getClass(gDev)` 上挂 `newLibraryWithSource:options:error:` 与
`newLibraryWithData:error:` 两个**纯透传**统计钩子（只计数/计时，不改返回值、不挂 archive），
输出到 `WARMSTATS library` 行。判据见 10.1 的分级说明。

```
WARMSTATS library verdict=precompiled-data
  source count=0 fail=0 chars=0
| data   count=10413 avg_ms=0.01 max_ms=0.16 bytes=196802215 mtlb=10413

（同 session 后续）
WARMSTATS library verdict=mixed
  source count=3 fail=0 avg_ms=0.14 chars=11091
| data   count=11245 avg_ms=0.01 max_ms=0.16 bytes=211547095 mtlb=11245
```

判读：

- `mtlb / data = 11245 / 11245`，**100% 命中真 MTLB 容器**。forge 里存的是压缩过的
  预编译 metallib，运行时解压后喂 `newLibraryWithData`。这也解释了为什么在 forge 里
  搜 `MTLB` 魔数会得到一堆假头（`metal-lipo` 报 `bad minor version number`）。
- 211 MB、平均 0.01 ms、最慢 0.16 ms → **第 1、2 级（源码→AIR→Metal 库）已被搬到构建时，
  且开销可忽略**，这里没有可捡的收益。
- `source count=3`、累计 11091 字符、亚毫秒 → 是 HUD/叠加层一类**小工具着色器**，
  引擎主体没有走运行时源码编译。
- 同类实测顺带记到编译选项：`languageVersion=131075`（Metal 2.3）、
  `optimizationLevel=0`（Default）→ **引擎没有用 Size 优化**，即 10.2 的 `-Os` 未被启用。
- 同期 PSO 侧：`record created=10030 capable=10030 adds=9292 coverage=92.6% unhooked=0`。

**结论**：收益范围严格限定在第 3 级——每 session 约 1 万条 PSO 的 GPU 二进制生成。
第 1、2 级已由发行版做掉，别再把"帮它做预编译库"写进方案。

**10.4 forge 解压线：查过，不做**

- `scimitar` **静态链接 Oodle2**：字符串里有 `/Users/oodle/devel_current/projects/oodle2/core/newlz_arrays_huff.cpp`、
  `newlz_arrays_tans.cpp`、`lzb_decode_inner.inl`，以及 `OodleLZ_Decompress` ×14、
  `OodleLZ_GetAllChunksCompressor` 等。算法属 Oodle 的 newLZ 家族（Kraken/Mermaid/Leviathan/Selkie），
  是商业授权编解码器，无公开格式规范；不是导出符号，`dlsym` 取不到，要定位只能靠 rizin。
- **不做的硬理由**：forge 解出来的只是 **metallib（着色器库）**，而归档需要的是**管线描述符**
  （函数配对、像素格式、顶点布局、混合状态），这些东西只在运行时由引擎组装，
  **无法从 metallib 反推**，喂不进 `addRenderPipelineFunctions`。这是格式边界，不是工作量问题。
- 引擎是**全量加载**：启动期一次灌 211 MB，"按需少解压"没有空间。
- 唯一还成立的方向是「把解压结果落盘，换下次启动跳过解压」，但那属于**加载时间**另一笔账，
  且必须先测出解压占启动时间的比例（本次未测）；加上 Oodle 授权与产物不可重分发的约束，
  不进路线。
- **结论**：Oodle 只是打包格式，不是优化点。PSO 层才是唯一目标。

**10.5 第四、五级实测结论：第四级可用，第五级作废（2026-11-06）**

第四级（从运行时归档提取描述符）**已验证可用**：

```bash
xcrun metal-source --flatbuffers=json -o=<outdir> ~/Library/Caches/ac-inject/pipelines-N.metallib
```

以 `pipelines-0.metallib`（31 MB）为例，产物：

```
air64_v29/descriptor/<SHA256>.mtlp-json      4.6 MB/分片
    render_pipelines  = 538
    compute_pipelines = 597      （合计 1135 条，1072 个唯一 library label）
applegpu_g18g/object/*                        1582 个 Mach-O（0xfeedfacf）11 MB
applegpu_g18g/metallib/*                      3 个生成库 11 MB
```

**第五级（`metal-tt` 离线生成 GPU 二进制）作废**，两条独立理由，任一条都足够：

1. **目标设备同架构**。本机与 iPad 都是 `applegpu_g18g`，归档里的 `applegpu_g18g/object/*`
   已经是成品二进制，`metal-tt -arch` 没有第二个架构可编。合法 arch 名实测为
   `applegpu_g13g/g14g/g14s/g16g/g16p/g18g`（不带后缀的 `g13`/`g16` 无效）——记下来只为将来换机。
2. **它原本就跑不通**。`metal-tt` 报
   `applegpu-nt: error: cannot resolve metallib file '_Path_not_available_for_lib_from_data_with_UUID_…'`：
   引擎用 `newLibraryWithData` 建库（见 10.3），描述符里没有库路径，归档内也不含输入库的 AIR，
   只有描述符 + 已编译对象。要补得靠运行时落库字节（`AC_LIBDUMP`）+ label 映射，**不做**。

**仍需实测的一点**：macOS 上生成的归档拿到 iOS 能否直接加载（同 arch、不同 Metal 版本/平台）。
失败时会静默回落到运行时重编，不会崩——所以判据不能是"没报错"，而必须是
`WARMSTATS` 里 `archive=loaded`、`adds` 显著小于 `created`、且 `WARMSTATS shards` 的 `fail=0`。

**归档规模实测（同 session）**：25 个分片、合计 **1.1 GB**、单分片最大 290 MB（`pipelines-21`）、
`keys` 累计 27011 条。README 早期「42 MB 上限、1 MB 分片」的说法已与现状不符——分发前必须做
K3 覆盖集裁剪，这件事的优先级高于任何"再加一级预编译"的想法。

### D. 未完成 / 留给下一个 AI

- **P0：切片判定 / keys 语义 / 状态上报** ✅ **已修（2026-11-06 晚）**：见 1 节末的表格。
  待验证：`archive=loaded rolled=N` 且 `adds ≪ created`；若 `adds` 仍接近 `created`，问题在指纹计算，
  与载入无关。
- **P1：显存口径**：`heap.usedSize` 在 placement heap 上恒为 0，`util` 是累计值无意义。
  要回答"heap 里到底填了多少"，需改成按存活纹理记账（弱表 + 关联对象），再算真实占用。
- **分片 1 MB 误判 bug 与 P0 同源**，随 `gBytesPerEntry` 修法一并解决。
- 因此「选项 → 系统 → 性能检测」的人工路径尚未打通，`ac_bench_exec_try()` 仍缺「已到页面」信号；
- K2 命中校验（>5 ms 创建计数对比）、K3 覆盖集裁剪未做。




