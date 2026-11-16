# iPad 数据读取管线（2026-11-06 整理）

游戏数据从 Mac 包到引擎消费的完整链路。数据重导（对齐当前 Mac 版）时按此核对。

## 0. 数据从哪来、放哪里

```
Mac 游戏包  /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/
            Contents/Resources/          ← 数据源（.forge / ShaderData.bin / ini / 字体…）
                │  传输：USB-AFC / 雷电5（devicectl copy to、Finder、文件 App 均走同一 AFC 通道）
                │  纪律：断点续传 + 逐文件 SHA-256 校验（历史：170GB 传输中断过）
                ▼
iPad 容器   <HOME>/Documents/ACShadows/   ← GameRoot()（main.m:1004）
                                          ← AC_GAME_ROOT 环境变量可覆盖
```

**布局约定**（main.m `ACPrepairResourcesLayout`）：
- 标准布局 = Resources **里面的文件**直接放在根目录（`ACShadows/DataMacOS_boot.forge`）；
- 若用户把整个 `Resources/` 层一起拷进来，宿主自动补符号链接 `ACShadows/Resources -> .`
  （相对链接 `"."`，不用绝对路径——容器 UUID 每次安装都变，绝对链接会失效）；
- 空目录不建链接；宿主预建根目录是为了「文件」App 里可以直接粘贴 174GB。

**版本对齐**：数据必须取自**当前 Mac 版**包（数据与 scimitar 二进制需配对，
旧数据 + 新二进制是「资源目录在场但内容对不上」的失败形态）。
开发团队已解散，Mac 版不再更新，当前包即冻结基线，无需再考虑后续版本迁移。

## 1. 读取链路（游戏 → 宿主 interpose → 文件）

```
scimitar 按 macOS 布局拼路径
  "<bundle>/Contents/Resources/DataMacOS_boot.forge"
        │ open()/fopen() —— 被 ACAllocAudit.mm 的 __DATA,__interpose 拦截
        ▼
  ac_open / ac_fopen（ACAllocAudit.mm:839/858）
        ├─ 先原样 open —— bundle 只读、iOS 无 Contents 层 → ENOENT
        ├─ ENOENT 时 ACBuildRedirect() 改写（:827）：
        │     marker = "/ACShadows.app/Contents/Resources/"
        │     "<HOME>/Documents/ACShadows/<marker 之后的相对路径>"
        ├─ 重试 open 成功 → 记 OPEN_REDIRECT 行（guest-load.log，上限 64 行）
        └─ 返回 fd/fp —— 之后 forge 挂载、seek、chunk 全是普通文件语义
```

要点：
- **改写是 ENOENT 驱动的**：文件不在预期位置时才触发；命中后不打 TRACE_OPEN
  （redirect 分支提前 return）——所以「TRACE_OPEN 很少 ≠ 没读数据」；
- `AC_TRACE_OPEN=1` 只记 dladdr 命中 scimitar 的调用方（上限 3000 行）；
- 存档路径保持游戏原样（含 `saves//Options.sav` 双斜杠拼接残留，移植时别"顺手修"）。

## 2. 启动自检 PREFLIGHT（main.m:2588/2609）

| 日志 | 含义 |
| --- | --- |
| `PREPARE root 已存在/created` | GameRoot 目录状态 |
| `PREFLIGHT OK root=… items=N resourcesDir=D` | 数据在场，items=文件数，D=Resources 链接存在 |
| `PREFLIGHT SKIP 资源目录是空的 items=0` | **数据未导入/被清** → 启动流程跳过加载（本轮实测即此状态） |
| `PREPARE Resources 链接 created` | 自动补了 Resources→. 符号链接 |

首页另有资源摘要（路径 + 文件数 + 总字节），崩过一次后仍保留，用于肉眼确认"资源到底找到没有"。

## 3. 数据侧子系统（读取成功之后）

1. **forge 挂载拓扑**（macOS opensnoop 实测时间线，docs/opensnoop-acshadows-20261105.md）：
   `shared_00` 组先挂（本体/_metal/_sound_eng/_patch_01/_sound_eng_patch_01/02）→
   `boot.forge` open → **同一头部解析内**立即 open 全部 8 个子包
   （boot_metal/boot_sound/boot_sound_eng/boot_patch_01/02/boot_sound_patch_01/boot_sound_eng_patch_01/02）。
   iPad 侧当前堵点：boot.forge open 后 0 个子包——见下。
2. **streaminginstall.ini**：App Store 分块清单，`[FileToChunk]` 段（boot.forge=3 等）。
   随 Resources 一起部署；引擎有同名模块标识（字符串 file offset 0xa872967）。
3. **Mount/chunk 体系（当前黑屏堵点，2026-11-06 反汇编定案）**：
   - 子项列表在 reader+0x44(u32 count,14bit)/+0x48(数组)，由头部解析（0x106640e28）填；
   - 编排函数 0x10669ba58 调搬运（0x106641168）后：`count==0 ⇒ 跳过整个 append 循环`
     （0x10669ba64 cbz），且 count==0 路径带着 0xdead 哨兵（0xffffdead00000008）继续——
     与历史 SEGV 0xdead 崩溃签名吻合；
   - loader+0xd8 不是 Mount 时"写入"的：全库唯一写入形态是容器 ctor 的自指针初始化
     （空态=自指非 NULL）；真机观察到 NULL ⇒ **该容器的构造从未发生**；
   - 修复方向：让 count 解析到正确值（修读取层语义），不是伪造目录。

## 4. 观测通道速查

| 通道 | 开关/工具 | 位置 |
| --- | --- | --- |
| 主日志 | `tools/devlog.sh pull/tail/alive` | 容器 Documents/guest-load.log |
| 路径重定向 | 自动 | guest-load.log 的 OPEN_REDIRECT 行 |
| open 全量追踪 | `AC_TRACE_OPEN=1` | 同上（限 3000 行） |
| boot 分片校验 | `AC_HASH_BOOT=1` | 输出 boot.forge 分片 SHA-256（对齐本地） |
| 调试暂停 | `AC_DEBUG_WAIT=<秒>` | 进游戏前 sleep，给 lldb 留窗口 |
| 分配审计 | `AC_ALLOC_AUDIT=1` | Documents/alloc-audit.log |
| 崩溃快照 | 自动 | Documents/crash-snapshot.log |

## 5. 重导 runbook（数据已清，按当前 Mac 版重灌）

1. Mac：核对源包版本（`defaults read <app>/Contents/Info CFBundleVersion`），
   记录 `Contents/Resources/` 清单与总字节；
2. 传输（雷电 5 / USB 同一 AFC 通道）：
   `xcrun devicectl device copy to --device <UDID> --domain-type appDataContainer
    --domain-identifier dev.acshadows.ios --source <本地暂存>/<文件> --destination Documents/ACShadows/<文件>`
   逐文件执行（AFC 单文件通道；中断重跑即续传，大小+SHA-256 双校验）；
3. 设备侧核对：首页资源摘要 items/总字节 vs Mac 清单；`AC_HASH_BOOT=1` 校验 boot.forge；
4. 冒烟：裸启（修复开关默认全开）→ devlog pull 看 `PREFLIGHT OK` 与
   `OPEN_REDIRECT DataMacOS_boot.forge`；
5. 走 chunk count 实证（lldb 条件断点已就绪 /tmp/bp3.lldb，或 brk 穷人断点）。
