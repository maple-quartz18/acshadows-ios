# Mac 版「正常启动」契约实测（2026-11-06）

目的：把 Mac 版游戏**不靠注入也能启动**的真实条件记录下来，供 iPad 主项目判断
「哪些做法可复用、哪些一到 iOS 就必须换」。

实测机器：Apple M6（`applegpu_g18g`），macOS 26，SIP 已关闭。
样本：`/Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app`。

## 1. 结论先看

| 问题 | 实测答案 | 对 iPad 的意义 |
|---|---|---|
| 不注入能启动吗？ | **能**。`open -a` 直接起，45 s 时 RSS 744 MB、窗口已 key，日志有 MetalFX HUD 指标 | 注入层是**增益**不是**前提**；iPad 侧不要把它当启动必需项 |
| 需要关 SIP 吗？ | 启动**不需要**；只有 `DYLD_INSERT_LIBRARIES` 注入需要 | iOS 没有 SIP 概念，但也没有 dyld 注入 → 注入路线**不可移植**，必须走"改二进制/重打包" |
| 需要有效签名吗？ | **不需要**。`Signature=adhoc`、`TeamIdentifier=not set`、无 hardened runtime | iOS **必须**有效签名（adhoc 只对 Mac 成立）。iPad 侧必须整包重签，这是硬分界 |
| Gatekeeper 会拦吗？ | `spctl` 明确报 `invalid Info.plist (plist or signature have been modified)`，但**已安装的 app 仍能启动** | iPad 侧没有等价"已安装即放行"，改包后必须能装上（自签/开发者证书） |
| 需要 App Store receipt 吗？ | 二进制里有 `StoreKitHandler` 与 `Couldn't read receipt data with error:` 的**软失败**路径，466 ms 内就起窗口 | 不要为绕过 receipt 做特殊处理，它不是启动阻塞点 |
| 是不是移动版代码？ | **不是**。`LC_BUILD_VERSION platform=1`（macOS）、`minos 15.0`、二进制内 `UIKit` 命中 **0** 次；bundle id 里的 `.mobile` 只是命名 | 别假设"Mac 版就是 iPad 版的壳"，两边代码路径要分开验证 |

## 2. 启动事实清单（可复现）

```bash
A="/Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app"
codesign -dvvv "$A"          # Format=app bundle with Mach-O thin (arm64)/Signature=adhoc/TeamIdentifier=not set
codesign -d --entitlements :- "$A"
plutil -p "$A/Contents/Info.plist" | grep -E "CFBundle|LSMinimum"
otool -l "$A/Contents/MacOS/scimitar" | grep -A5 LC_BUILD_VERSION
open -a "$A" --stderr /tmp/ac-normal.log
```

- 架构：arm64 单薄二进制（`lipotype: Non-fat`），无 `Contents/Frameworks`（框架全部静态链接进 214 MB 主二进制）
- 最低系统：`LSMinimumSystemVersion = 15.0` / `minos 15.0` / `sdk 15.0`
- entitlements 只有两条：`com.apple.security.files.user-selected.read-write`、`com.apple.security.network.client`
- 分发形态：`_MASReceipt` 存在 + `com.apple.appstore.*` 扩展属性（App Store 渠道）
- 引擎接受的开机开关很少，实测只命中 `nostartupvideo`、`fixeddt` 两个
- 启动后立刻出现的子系统：`AppKit` 窗口、`MetalFX`、`libMTLHud`（HUD 指标注册）

启动时序（无注入，`/tmp/ac-normal.log`）：

```
0.00 s  applicationWillBecomeActive / DidBecomeActive
0.04 s  Mouse Connected（外设枚举）、cursor hotspot/height（光标资源预热）
3.35 s  windowDidBecomeKey
3.58 s  [libMTLHud] metalfx.timing / frame-interval / fps 指标注册
3.74 s  HUD 菜单项（Command-F8/F9/F11/F12）注册
```

## 3. 与「注入版」启动的差别

| 维度 | 正常启动 | `ac-run.sh` 注入启动 |
|---|---|---|
| SIP | 无关 | **必须关闭**（否则 `DYLD_*` 被剥离） |
| 签名 | adhoc 即可 | dylib 需 adhoc 签名，app 不动 |
| 离线 | 走引擎自身网络失败路径（会弹在线服务错误） | `AC_OFFLINE=1` 伪造不可达 + 拦截 `connect` |
| PSO 归档 | 引擎自己的 Metal 缓存 | 额外 `pipelines-*.metallib` 分片（预热命中率实测 99.6%） |
| 手柄 | 真实 GCController | 可注入伪造手柄（Mac 上用于自动化） |

## 4. 给 iPad 主项目的可复用清单

**能直接复用的（与平台无关）**

1. **资产与着色器管线**：forge 里是 Oodle2 压缩的预编译 metallib（启动期一次灌 211 MB），
   iPad 用同一套资产即可，不需要重新编译着色器。
2. **PSO 归档格式**：目标设备同为 `applegpu_g18g`，运行时 archive 里的 GPU 二进制可直接搬，
   不需要 `metal-tt` 重编（详见 `mac/inject/README.md` 10.6）。
3. **Metal 特性基线**：引擎用 MetalFX + Metal 3 binary archive；`minOS 15.0` 说明基线版本别低于此。
4. **启动开关**：`nostartupvideo`、`fixeddt` 两个在 iPad 上同样有效（`AC_GAME_ARGS` 透传）。

**一到 iOS 就必须换掉的**

1. **注入方式**：iOS 无 `DYLD_INSERT_LIBRARIES` → 只能改二进制/重打包，或走越狱环境。
2. **签名**：Mac 的 adhoc 放行在 iOS 不存在，必须整包签名（自建 app 用开发者证书）。
3. **离线伪造**：Mac 用 interpose `connect`/`SCNetworkReachability`/`nw_path`；iOS 侧对应实现
   已在 `mac/inject` 验证过语义，但要在 iOS 兼容层重写（`docs/plan.md` P6 已引用）。
4. **手柄**：Mac 上 `GCController` 可用；iPad 侧需伪造（已有方案与验收判据）。

**不要做的事**

- 不要因为 Mac 上 `spctl` 报 invalid 就以为启动会失败——它只是不通过 Gatekeeper 评估。
- 不要改 bundle 内 `Info.plist`：本机 `CFBundleVersion` 已被从 `84.86` 改成 `1.0.350`（旁边留了
  `Info.plist.bak-20261106`），这正是让签名失效的那一步，收益为零。
- 不要把 `.mobile` 这个 bundle id 后缀当成"这就是移动版"的证据，实测是纯 macOS 二进制。
