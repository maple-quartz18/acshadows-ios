# acshadows-ios

> **仓库快照说明（2026-11-16）：** `build/game/` 通过 Git LFS 备份，包含游戏二进制；本仓库不包含游戏资源、设备日志及本机签名配置。历史文档中的路径、状态和待办可能已变化。上传副本中的设备 UDID 和开发团队 ID 已替换为占位符；使用设备脚本及签名构建前，需按脚本要求配置自己的值。

把 **Assassin's Creed Shadows（macOS 原生 arm64 版）** 移植到 **iPad**（iOS 27）的移植工程仓。

思路与工具链参考 `/Volumes/LexarSSD/Library/emu`（github.com/brolnickij/emu，SnowRunner→iOS 的做法）：
游戏原始机器码在设备上直接跑，不云串流、不 JIT、不越狱。
本私人仓库的 `build/game/` 包含从本机安装转换的游戏二进制备份，不含游戏资源。

## 目标设备

| 项 | 值 |
| --- | --- |
| 设备 | iPad（iOS 27） |
| 可用空间 | **400 GB** |
| 游戏资源 | 163 个条目，**170.6 GB**（`du`） |
| 签名 | 免费 Apple ID（Personal Team）即可 |

## 源 App 事实（已实测）

```
Assassin's Creed Shadows.app
  Info.plist   CFBundleShortVersionString 1.0.35 / CFBundleVersion 84.86
  bundle id    com.ubisoft.assassinscreed.Red.mobile
  LC_BUILD_VERSION platform 1 (macOS), minos 15.0
  架构         arm64 thin
```

| 文件 | 大小 | 角色 |
| --- | --- | --- |
| `Contents/MacOS/scimitar` | 214,476,560 B | MH_EXECUTE，主程序（代码都在这里） |
| `Contents/MacOS/libaegir_f.dylib` | 63,412,784 B | 引擎附属库 |
| `Contents/MacOS/libmemorywrapper_f.dylib` | 21,072 B | 附属库 |

链接框架：`AppKit`、`Metal`、`MetalFX`、`QuartzCore`、`CoreGraphics`、`WebKit`、`libswiftMetal/QuartzCore`(weak)。

渲染路径（Mac 侧已确认）：Metal 4 + MetalFX **Temporal 上采样**（`MTLFXTemporalScalerDescriptor`，
内部类 `_MFXTemporalScalingEffectV4`）；**没有帧生成**（无 `MTLFXFrameInterpolator` 导入）。

## 关键结论（决定移植难度）

1. **不是 "Designed for iPad"**：`platform 1` + 链接 AppKit → 需要 emu 式的 AppKit→UIKit 兼容层。
2. **离线可行**：已在 Mac 上验证 —— 伪造可达性不可达（`SCNetworkReachabilityGetFlags`→0、
   `nw_path_get_status`→unsatisfied、`connect` 拒绝非 loopback）后，游戏进入离线分支并有离线提示。
   因此 **iOS 端不需要 WebKit / 登录页兼容层**，这是最大的一块障碍被消除。
3. 主二进制是 MH_EXECUTE（emu 原流程校验的是 dylib），需要改造为"宿主 app 直接重打包主执行文件"。
4. 资源 170.6 GB < iPad 400 GB，**不需要裁剪**也能全量传输（但 USB 传输耗时按小时计）。

## 目录

```
config.example.json     目标设备/签名/游戏路径配置
data/acshadows.json     游戏 manifest（版本、二进制指纹、链接框架、能力标记）
data/resources.json     资源清单（163 项，含大小，供传输与校验）
docs/plan.md            分阶段计划与验收标准
app/                    宿主 app 与 Compat 兼容层（待建）
patches/                二进制补丁（平台判定、离线开关等）
mac/inject/            macOS 侧注入层（原 ac-inject 仓库）
tools/ios_stage.py     P1：暂存 + 平台改写
acst.md                存档研究：ACDB 容器格式、PC/Mac 差异、ACST 实测结论
```

## 与 emu 的关系

- `tools/`（`doctor/setup/prepare/build/install/resources`）从 emu 复制后改造，保留其命令语义
- `app/Compat` 复用 emu 的 AppKit→UIKit shim 思路，但按 AC Shadows 实际用到的 AppKit 子集裁剪
- 参考 emu 的 `CoreBinder_AI_Porting_Kit`（interpose/pin）与 `analysis/metalfx`

## 手柄振动（Core Haptics）

首页（游戏启动失败时也停留在此）面板：`app/Host/ACHaptics.*` + `app/Host/ACHapticsPanel.*`。
行为对齐 `/Volumes/LexarSSD/Library/emu/app/Compat/GamepadHaptics.m` 与
`~/Xcodeproject/AI and ML on Apple` 的 `GamepadHaptics.swift`：

- 60 Hz 轮询 `GCController.current`，不注册 `pressedChangedHandler`（该槽位会与游戏输入路径抢占）
- 只认上升沿 + 0.12 s 去抖；换柄那一 tick 把 `prevPressed` 对齐为基线并作废旧柄的去抖窗口
- `CHHapticEngine` 长驻，`resetHandler` / `stoppedHandler` 用代数校验实例身份，
  系统停掉时置空、下次触发重建；进后台停轮询并释放引擎
- 配置四项（buttonSpec / intensity / sharpness / durationMs），默认 all / 1.0 / 0 / 500 ms，
  上限 1000 ms，改动用 0.3 s 防抖写 `UserDefaults`，进后台 `flushPersist`
- 诊断写 `Documents/ac-haptics.log`（Files.app 可见）

## 状态

- [x] 指纹与能力摸底（见 `data/acshadows.json`）
- [x] 资源清单（`data/resources.json`）
- [x] Mac 侧离线模式验证（`../ac-inject`，`AC_OFFLINE=1`）
- [ ] 宿主 app 能在 iPad 上启动到主菜单
- [ ] Metal 4 / MetalFX Temporal 在 iPadOS 27 上跑通
- [ ] 触摸覆盖层
