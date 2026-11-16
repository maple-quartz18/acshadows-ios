# ACS（macOS）文件打开追踪：主菜单 vs 性能检测

> 2026-11-05。数据来源：`opensnoop -n scimitar`（需 sudo），用户在游戏内分别操作
> 「进入主菜单」与「点击性能检测」时抓取。本文保存**原文**与**解读**，供后续
> 预热（shader prewarm）、跑分复现、存档研究三方复用。
>
> 机器：Mac18,5 / Apple M6 / macOS 27.2 (26B123)
> 游戏：`com.ubisoft.assassinscreed.Red.mobile` 1.0.35 (84.86)，可执行 `scimitar`
> 游戏根：`/Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources`
> （`Resources` 是指向 `/Volumes/LexarSSD/Applications/ACShadows-Contents/Resources` 的软链）

---

## 0. 结论速览

| 问题 | 结论 |
| --- | --- |
| 性能检测会加载游戏存档吗 | **不会**。全程没有打开任何 `AutoSave*.sav` / `ManualSave*.sav` |
| 性能检测的场景来自哪里 | 打包资源 `Resources/benchmark/benchmark.dat`（73,432 B）+ `DataMacOS_Japan*` 区域包 |
| 性能检测会写什么 | `~/Documents/benchmark_session_results.bin`（跑一次后 306,050 B） |
| 主菜单会读哪些存档类文件 | 只有 `~/Library/Autosave Information/saves//Options.sav`（注意双斜杠，路径拼接痕迹） |
| 主菜单在读什么 | `shared_00` / `boot` / `WhiteRoom` 三组包，WhiteRoom 即主菜单那间 3D 房间 |
| `benchmark_session_results.bin` 是否为存档 | **不是**。无 `ACDB FE 00` 魔数、无 `.sav` 标记，是明文跑分结果结构 |

对预热的意义：跑分是**确定性相机路径**，可作为理想固定路线做 A/B（删归档 vs 留归档）；
但它只覆盖 Japan 区域的跑分 cell，与日常游玩（和泉攝津，同属 Japan 世界）共用同一批
`DataMacOS_Japan*` 包，所以预热覆盖面基本重合，差在具体 cell。

---

## 1. 原文 A：点击「性能检测」时打开的文件

```
  501  31993 scimitar      29 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_Japan_ext.forge 
  501  31993 scimitar      29 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_Japan_ext.forge 
  501  31993 scimitar      40 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_Japan_ext_gi.forge 
  501  31993 scimitar      40 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_Japan_ext_gi.forge 
  501  31993 scimitar      41 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_Japan_ext_patch_01.forge 
  501  31993 scimitar      41 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_Japan_ext_patch_01.forge 
  501  31993 scimitar      42 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_Japan_ext_patch_02.forge 
  501  31993 scimitar      42 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_Japan_ext_patch_02.forge 
  501  31993 scimitar      47 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_Japan_ext_gi_patch_01.forge 
  501  31993 scimitar      47 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_Japan_ext_gi_patch_01.forge 
  501  31993 scimitar      48 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_Japan.forge 
  501  31993 scimitar      48 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_Japan.forge 
  501  31993 scimitar      49 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_Japan_nav.forge 
  501  31993 scimitar      49 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_Japan_nav.forge 
  501  31993 scimitar      50 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_Japan_floor.forge 
  501  31993 scimitar      50 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_Japan_floor.forge 
  501  31993 scimitar      51 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_Japan_metal.forge 
  501  31993 scimitar      51 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_Japan_metal.forge 
  501  31993 scimitar      52 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_Japan_sound.forge 
  501  31993 scimitar      52 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_Japan_sound.forge 
  501  31993 scimitar      53 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_Japan_sound_eng.forge 
  501  31993 scimitar      53 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_Japan_sound_eng.forge 
  501  31993 scimitar      54 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_Japan_patch_01.forge 
  501  31993 scimitar      54 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_Japan_patch_01.forge 
  501  31993 scimitar      55 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_Japan_patch_02.forge 
  501  31993 scimitar      55 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_Japan_patch_02.forge 
  501  31993 scimitar      56 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_Japan_nav_patch_01.forge 
  501  31993 scimitar      56 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_Japan_nav_patch_01.forge 
  501  31993 scimitar      57 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_Japan_sound_patch_01.forge 
  501  31993 scimitar      57 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_Japan_sound_patch_01.forge 
  501  31993 scimitar      58 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_Japan_sound_eng_patch_01.forge 
  501  31993 scimitar      58 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_Japan_sound_eng_patch_01.forge 
  501  31993 scimitar      59 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_Japan_sound_eng_patch_02.forge 
  501  31993 scimitar      59 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_Japan_sound_eng_patch_02.forge
```

字段顺序为 `UID PID COMM FD PATH`。每条出现两次，`opensnoop` 对同一 `open` 常见
重复上报（进入 `open` 与返回各一次），**不代表游戏开了两个句柄**。

### 1.1 对应的实际文件大小

```
DataMacOS_Japan_ext.forge                     24G
DataMacOS_Japan_ext_patch_01.forge           9.7G
DataMacOS_Japan_ext_patch_02.forge           1.8G
DataMacOS_Japan_ext_gi.forge                 8.7G
DataMacOS_Japan_ext_gi_patch_01.forge        1.0G
DataMacOS_Japan.forge                        8.7G
DataMacOS_Japan_nav.forge                    3.0G
DataMacOS_Japan_nav_patch_01.forge           411M
DataMacOS_Japan_patch_01.forge               857M
DataMacOS_Japan_patch_02.forge               565M
DataMacOS_Japan_floor.forge                  634M
DataMacOS_Japan_metal.forge                   15M
DataMacOS_Japan_sound.forge                   96K
DataMacOS_Japan_sound_eng.forge              124M
DataMacOS_Japan_sound_eng_patch_01.forge      52M
DataMacOS_Japan_sound_eng_patch_02.forge     160K
DataMacOS_Japan_sound_patch_01.forge         6.1M
```

（同目录另有 `_sound_bra/fre/ger/ita/jap/spa` 各语言包，本次未打开。）

### 1.2 解读

1. **跑分只加载 Japan 区域全套**：`Japan.forge`(核心) + `_ext`(外景) + `_nav`(导航网格)
   + `_floor` + `_metal` + `_sound`，再叠 `_patch_01/02` 覆盖层与 `_gi` 全局光照包。
   这是一次完整区域装载，不是局部切片。
2. **`DataMacOS_Japan_metal.forge` 仅 15 MB**：区域的 Metal 着色器/管线数据是**按区域
   随包预编译**的。这与 S0 实测吻合——运行期 PSO 组装为主，编译耗时中位数 0.12 ms，
   97%+ 创建低于 1 ms。
3. **本清单中没有任何 `.sav`**：跑分不读存档，也不写槽位档。
4. **`_sound_patch_01` 存在但 `_sound.forge` 仅 96 KB**：说明 `_sound.forge` 只是索引/骨架，
   实际音频在语言包与 patch 里；对预热无影响（不产生 PSO）。

---

## 2. 原文 B：进入「主菜单」时打开的文件

```
  501  31993 scimitar      11 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_shared_00.forge 
  501  31993 scimitar      11 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_shared_00.forge 
  501  31993 scimitar      12 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_shared_00_metal.forge 
  501  31993 scimitar      12 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_shared_00_metal.forge 
  501  31993 scimitar      13 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_shared_00_sound_eng.forge 
  501  31993 scimitar      13 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_shared_00_sound_eng.forge 
  501  31993 scimitar      14 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_shared_00_patch_01.forge 
  501  31993 scimitar      14 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_shared_00_patch_01.forge 
  501  31993 scimitar      15 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_shared_00_sound_eng_patch_01.forge 
  501  31993 scimitar      15 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_shared_00_sound_eng_patch_01.forge 
  501  31993 scimitar      16 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_shared_00_sound_eng_patch_02.forge 
  501  31993 scimitar      16 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_shared_00_sound_eng_patch_02.forge 
  501  31993 scimitar      17 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_boot.forge 
  501  31993 scimitar      17 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_boot.forge 
  501  31993 scimitar      18 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_boot_metal.forge 
  501  31993 scimitar      18 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_boot_metal.forge 
  501  31993 scimitar      19 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_boot_sound.forge 
  501  31993 scimitar      19 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_boot_sound.forge 
  501  31993 scimitar      20 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_boot_sound_eng.forge 
  501  31993 scimitar      20 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_boot_sound_eng.forge 
  501  31993 scimitar      21 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_boot_patch_01.forge 
  501  31993 scimitar      21 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_boot_patch_01.forge 
  501  31993 scimitar      22 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_boot_patch_02.forge 
  501  31993 scimitar      22 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_boot_patch_02.forge 
  501  31993 scimitar      23 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_boot_sound_patch_01.forge 
  501  31993 scimitar      23 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_boot_sound_patch_01.forge 
  501  31993 scimitar      24 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_boot_sound_eng_patch_01.forge 
  501  31993 scimitar      24 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_boot_sound_eng_patch_01.forge 
  501  31993 scimitar      25 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_boot_sound_eng_patch_02.forge 
  501  31993 scimitar      25 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_boot_sound_eng_patch_02.forge 
  501  31993 scimitar      29 /Users/<user>/Library/Autosave Information/saves//Options.sav 
  501  31993 scimitar      -1 /Users/<user>/Documents/benchmark_session_results.bin 
  501  31993 scimitar      13 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_boot_sound_eng.forge 
  501  31993 scimitar      13 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_boot_sound_eng.forge 
  501  31993 scimitar      15 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_boot_sound_eng_patch_01.forge 
  501  31993 scimitar      15 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_boot_sound_eng_patch_01.forge 
  501  31993 scimitar      16 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_boot_sound_eng_patch_02.forge 
  501  31993 scimitar      16 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_boot_sound_eng_patch_02.forge 
  501  31993 scimitar      20 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_shared_00_sound_eng.forge 
  501  31993 scimitar      20 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_shared_00_sound_eng.forge 
  501  31993 scimitar      24 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_shared_00_sound_eng_patch_01.forge 
  501  31993 scimitar      24 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_shared_00_sound_eng_patch_01.forge 
  501  31993 scimitar      25 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_shared_00_sound_eng_patch_02.forge 
  501  31993 scimitar      25 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_shared_00_sound_eng_patch_02.forge 
  501  31993 scimitar      33 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_WhiteRoom.forge 
  501  31993 scimitar      34 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_WhiteRoom.forge 
  501  31993 scimitar      35 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_WhiteRoom_nav.forge 
  501  31993 scimitar      33 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_WhiteRoom_nav.forge 
  501  31993 scimitar      35 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_WhiteRoom_floor.forge 
  501  31993 scimitar      35 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_WhiteRoom_floor.forge 
  501  31993 scimitar      36 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_WhiteRoom_metal.forge 
  501  31993 scimitar      36 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_WhiteRoom_metal.forge 
  501  31993 scimitar      37 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_WhiteRoom_patch_01.forge 
  501  31993 scimitar      37 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_WhiteRoom_patch_01.forge 
  501  31993 scimitar      38 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_WhiteRoom_nav_patch_01.forge 
  501  31993 scimitar      38 /Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents/Resources/DataMacOS_WhiteRoom_nav_patch_01.forge 
```

### 2.1 解读

1. **三组包**：`shared_00`（全局共享资产）、`boot`（启动期 UI/字体/引导）、
   `WhiteRoom`（主菜单那间 3D 房间，玩家角色站立处）。每组都带 `_metal` 着色器包
   与 `_patch_01` 覆盖层。
2. **`Options.sav` 是唯一被读的存档类文件**，路径为
   `~/Library/Autosave Information/saves//Options.sav`（**双斜杠**，路径拼接残留，
   说明代码里是 `dir + "/" + name` 而 `dir` 已以 `/` 结尾）。它是设置档，不含进度。
3. **`benchmark_session_results.bin` 的 FD 为 `-1`**：即 `open` 失败（ENOENT）。
   这是菜单阶段在探测「上次跑分会话是否存在」，用于决定是否显示"查看上次结果/
   继续上次跑分"。抓取时该文件尚不存在；之后跑完一次即生成。
4. **没有任何 `AutoSave*.sav` / `ManualSave*.sav`**：主菜单不读进度档，符合
   "先选档再进世界"的流程。
5. `DataMacOS_WhiteRoom_nav.forge` 被 `fd 33` 与 `fd 35` 交替引用，属正常的多句柄
   复用，不是重复加载。

---

## 3. `~/Documents/benchmark_session_results.bin` 结构观察

文件：306,050 B，2026-11-05 22:40 生成，明文（熵 4.41 bit/B）。

```
00000000: ffc3 f41d 0b00 0000 fb47 8542 d3f4 803c  .........G.B.....<
00000010: 4967 7d3c 7b98 a141 65d4 cf3b 79e7 503c  Ig}<{..Ae..;y.P<.
00000020: ddb2 1d43 1cc7 4a3d e3a9 973c 3baf da42  ...C...J=...<...B
00000030: ea07 0b00 0500 0500 1600 2800 1600 3a02  ..........(...(..
```

| 偏移 | 观察值 | 推断 |
| --- | --- | --- |
| 0x00 | `ff c3 f4 1d` | 魔数（非 `ACDB FE 00`，与存档无关） |
| 0x04 | `0b 00 00 00` = 11 | 段数 / 记录数 |
| 0x08 | `66.64` | 疑似平均 FPS 或帧数统计量 |
| 0x0C–0x2C | `0.0157 / 0.0155 / 20.1995 / 0.0063 / 0.0128 / 157.6987 / 0.0495 / 0.0185 / 109.3422` | 秒为单位的量（≈15.7 ms、6.3 ms、49.5 ms）与 20.2 / 157.7 / 109.3（疑似 FPS 的倒数关系或分位值） |
| 0x40 | `08 00 00 00 "Apple M6"` | 长度前缀字符串，GPU 名称 |
| 0x50 / 0x84 / 0x90 | `"Apple M6"` ×4 | GPU 名称重复存于多个段 |
| 0x6F | `"26B123"` | OS build |
| 0x178 | `09 00 00 00 "VG28UQL1A"` | 长度前缀字符串，显示器型号（4K 屏 EDID 名） |
| 0x188+ | `00078000 00043800 00006400 00007800 00005a00` | 疑似分辨率/刷新/时序整数 |
| 0x1A8+ | `0x4129` `0x41c0` 等小端半字 | 疑似时间戳或分位索引 |
| 0x200+ 起 | 大量 `(a,a)` 成对 float（26 段连续区，如 0x188–0x1b8、0xca0–0xcd0） | **每帧两条相同时间戳**（帧时间 / 呈现时间），是帧序列本体 |

**判定**：这是「跑分会话结果」文件，含环境信息（GPU / OS build / 显示器）与逐帧时间
序列，可用于独立复算 FPS、1% low、帧时间曲线。**不可作为游戏存档使用**（无 ACDB 容器、
无槽位语义）。

---

## 4. 对项目的直接影响

### 4.1 预热（shader prewarm）

- 跑分是**确定性相机路径**，比人工巡游更适合做固定路线 A/B 对照。
- 跑分只加载 `DataMacOS_Japan*`，日常游玩（和泉攝津）共用同一批包，因此跑分录到的
  管线与日常游玩**高度重合**；差异在具体 cell。
- `DataMacOS_Japan_metal.forge` 仅 15 MB ⇒ 着色器已随包预编译，运行期主要成本在 PSO
  组装；这与 S0 基线（p50 0.12 ms、97%+ 低于 1 ms）一致，也是 S0 判定为"收益不足"的
  机理支撑。

### 4.2 存档研究（acst）

- Mac 版存档路径确认为 `~/Library/Autosave Information/saves/`，主菜单只读
  `Options.sav`，进度档在选档界面才加载。
- 跑分不产生存档，因此"提取跑分加载的存档"这一需求在文件层面**无解**；可提取的只有
  `benchmark_session_results.bin`（结果）与 `benchmark/benchmark.dat`（场景定义，
  73 KB，熵 7.78，压缩/可能加密）。

### 4.3 工具建议

- 若后续需要更多证据，用 `sudo fs_usage -w -f filesys scimitar` 可拿到 `read/write`
  偏移，比 `opensnoop` 多一层信息（能区分"打开"与"实际读取哪一段"）。
- 查 `open` 失败原因（如 `fd = -1`）用 `sudo opensnoop -n scimitar -e`（带 errno）。

---

## 5. 复现命令

```zsh
# 追踪（需密码）
sudo opensnoop -n scimitar

# 只看 forge / 存档相关
sudo opensnoop -n scimitar | grep -Ei "forge|saves|benchmark"

# 更细：读写偏移
sudo fs_usage -w -f filesys scimitar | grep -Ei "forge|saves|benchmark"

# 跑分结果文件
ls -l ~/Documents/benchmark_session_results.bin
xxd -l 64 ~/Documents/benchmark_session_results.bin

# 跑分场景定义（压缩/加密，仅能看大小与熵）
ls -l "$(dirname "$(readlink -f "/Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app")")/Resources/benchmark/benchmark.dat"
```

---

## 6. 相关文档

- 存档格式与 ACST 实测：`/Volumes/LexarSSD/Applications/acst/acst.md`
- 注入层开关与失焦鼠标保护、S0 预热基线：
  `/Volumes/LexarSSD/Applications/acshadows-ios/mac/inject/README.md`
