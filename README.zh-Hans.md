# MiniWatts

[English](README.md) · **简体中文**

[![Build](https://github.com/JieHou3/MiniWatts/actions/workflows/build.yml/badge.svg)](https://github.com/JieHou3/MiniWatts/actions/workflows/build.yml)

一个用 Apple 私有 API 做的 iPhone 和 iPad 电池与充电信息 app。它读取设备自己的电源管理传感器——也就是 iOS 用来控制充电的那一套——显示充电器正在输出多少、其中有多少真正进到电芯、剩下的以多少热量散掉，以及这期间设备里每一个温度传感器的读数。

| 功率 | 温度 | 充电器 | 历史 |
|:-:|:-:|:-:|:-:|
| <img src="docs/screenshots/power.jpg" width="200" alt="功率"> | <img src="docs/screenshots/thermal.jpg" width="200" alt="温度"> | <img src="docs/screenshots/adapter.jpg" width="200" alt="充电器"> | <img src="docs/screenshots/history.jpg" width="200" alt="历史"> |

> **只能自签安装。** 用了私有 API，所以永远上不了 App Store，需要你自己签名安装。它不含任何网络代码：读到的数据不会离开你的手机。

## 相比源项目的更新与新增功能

本项目基于原项目 [ResistanceTo/MiniWatts](https://github.com/ResistanceTo/MiniWatts)（v1.7.1）扩展开发，新增了 USB-PD 协议识别、苹果 SPR/EPR AVS 动态协议识别，以及 `20V 3.25A` 等高电流固定档的精准判断与展示：

- **USB-PD SPR/EPR AVS 与协议识别**：
  - 结合 USB-PD `Source_Capabilities` 规格顺序与实时 `AdapterVoltage`，准确识别 iOS 在 `UsbHvcMenu` 中按上限电压/电流上报的 `SPR AVS`（`9–15 V` / `9–20 V`）和 `EPR AVS`（`15–28/36/48 V`）档位，不再与固定档混在一起显示为两个重复的 `20.0 V × 3.00 A`。
  - 保留并标注系统未解码的 `65535 × 65535`（`0xFFFF`）APDO 占位条目（如 PPS），将其显示为 `可调档位 (APDO)`，不再直接丢弃。
  - 在 **握手信息** 中新增 **协议** 一行，清晰区分 `USB-PD · SPR AVS`、`USB-PD · EPR AVS`、`USB-PD 3.1 · EPR Fixed`、`USB-PD · Fixed`、`USB-PD · APDO`、`传统 USB` 与 `无线`。
- **实际握手合约与选中档位区分显示**：
  - **协商档位**优先展示当前实际运行的 `AdapterVoltage × Current` 合约（例如 SPR AVS 下的 `18.0 V × 3.00 A (54 W)`），并在广播规格列表中正在运行的动态档位下方直接提示 `当前运行 18.0 V × 3.00 A · 54 W`。
  - 当选中档位的上限与实际握手电压/电流不一致时，新增 **选中档位** 一行展示菜单上限（如 `AVS · 9–20 V × 3.00 A (60 W)`）。
- **高电流及 EPR 固定档支持（`20 V × 3.25 A`、`20 V × 3.35 A`、`20 V × 3.50 A`、`28 V × 5.00 A` 等）**：
  - 按协议类别、电压、电流和索引规范排序；支持小数瓦数显示（如 `52.5 W`、`65 W`、`67 W`）。
  - 为每条规格增加协议徽章（`PD` / `EPR` / `AVS` / `EPR AVS` / `APDO`），并在 `20 V` 档位被限制在 `3.00 A` 时提示需要带 E-Marker 芯片的 5 A 线材才能开启 `20 V × 3.25 A` 等超 3 A 固定档。
- **AVS 动态调压兼容、诊断导出与本地化**：
  - 在 AVS/APDO 动态调压模式下自动跳过按固定档 5% 容差触发的线缆压降告警（`isInputSagging`），避免误报。
  - 在 **原始数据** 导出文本的 `# Derived power checks` 中附带协议、当前合约与菜单索引摘要。
  - 完整适配英文与简体中文界面文案。
- **充电功率历史图新增电压与电量曲线（支持独立开关与按秒查看）**：
  - 在 **历史记录** 的“进行中”曲线图和 **充电曲线** 详情图中同步叠加 **电压（V）**（琥珀色实线，左侧纵轴）与 **电池电量（%）**（紫色虚线），直观展现 AVS 动态调压与功率随时间的变化关系。
  - 支持在图表上左右滑动/点击任意时刻，顶部实时显示第 n 秒的输入功率、充入电芯功率、电压与电量百分比；可在 **设置 → 历史曲线图** 或直接点击图表下方的图例项独立开启/关闭这两条曲线。
- **保持真实传感器读数与增强 HID 底层探测**：
  - 坚持只展示真实硬件传感器返回的数据（不做主观乘 2 估算），同时在 **原始数据 → 枚举所有 HID 服务** 中扩展输出所有 HID Usage Page 的 `LocationID` SMC 键名、`Transport` 属性及 `kIOHIDEventTypePower` 子字段，方便在 iPhone 18 Pro 超过 30 W 充电时排查第二路电流是否暴露在其他 HID 服务上。
- **双路分流 + 系统功耗估算模型 & 电量增长速率反推模型（支持自由切换与对比图表）**：
  - **双路+系统功耗模型**：在保持原始传感器与原始数据绝对真实的前提下，针对 `iPhone19,x` 超过 30 W 的双路分流架构，读取实时 PMU SoC 与 LDO 系统功耗（`P_sys`）并从第二路中剔除重复计算：`P_in ≈ 2 × P_in_Q0 − P_sys`，避免简单 `×2` 造成的 3–5 W 偏差。
  - **双向欧姆定律内阻跳变检测（`ImpedanceSplitDetector` + `PMUConfiguration`）**：支持从初始单路爬坡（$V = V_0 - R_{\text{base}} I$）或双路降功率区间（按 `0.05 A` 分桶拟合 $V = V_0 - 2 R_{\text{base}} I$ 反推 $R_{\text{base}} = R_{\text{dual}}/2$）自动建立线缆基准内阻；不仅可在 15 V PD 上于 1–2 秒内识别双路切入（$R_{\text{app}} / R_{\text{base}} \approx 2\times$），也能在 18 V AVS 约 50% 退回单路时捕捉内阻回落至 $1\times$（或 `IQ0u` 陡升且 `VQ0u` 同步回升），直接纠正后期锁死在 `1500 mA` 的 `PMUConfiguration`，并加入 `10–11 W` 低功率热限流保护门限，避免低温/高温限流阶段被误翻倍。
  - **方案 B（严格锚定校准 + 5% 中点对齐的库仑积分估算）**：在真实电量跳变完成校准系数 `k = ΔE_电量 / ∫P_cell` 之前保持等待校准；针对 `powerd` 对真实电量按 5% 四舍五入的特点将向上跳变锚点对齐至 `p - 2.5%`，消除与状态栏 1% 读数之间系统性的 `+2.5%` 偏差，并在单/双路切换时自动清零重校。
  - **Apple 机型预设、健康度百分比、充电限制排除与完整历史 CSV 导出**：内置 iPhone 15–18 / iPad Pro & Air 电池预设、支持精确到小数点后两位的电池健康度/实际容量比例（如 `100.66%`）、手动 `Wh` 输入、充电上限设置（`80%–95%`）及“充满上限时界面映射为 100%”折算；**历史记录**页（进行中卡片与详情页右上角）均支持一键导出包含估算电量、系统功耗、分流状态与校准系数的完整 `.csv` 日志。
  - **自由切换与独立功率估算对比图**：在功率主页与设置中均可一键切换 **原始传感 / 双路+功耗 / 电量速率** 显示模式，并在功率主页与历史记录详情页新增 **功率估算** 专属对比曲线（同图叠加原始传感、双路+系统功耗与电量速率三条曲线，支持按秒滑动查看）。
- **充电后台持续记录 & 灵动岛/悬浮窗功率同步**：
  - 仅在插电充电时启用无声混音后台保活会话（`.playback` + `[.mixWithOthers]`，不打断音乐或通话、不接管锁屏媒体卡片），无需悬浮窗或一直停留在前台，切去别的 App 或锁屏后依然保持 1 Hz 连续采集、双路/库仑估算与历史曲线不断档；拔线瞬间自动停止保活（支持在 **设置 → 记录** 随时开关；关闭时仍对短时切屏提供约 25–30 秒后台缓冲）。
  - **灵动岛 / 锁屏实时活动** 与 **悬浮读数窗口** 同步跟随你当前选择的 **双路+功耗 / 电量速率** 估算功率模式。

## 安装

从 [Releases](https://github.com/JieHou3/MiniWatts/releases) 下载最新的
`MiniWatts-unsigned.ipa`，用你自己的 Apple ID 签名安装——[Sideloadly](https://sideloadly.io)、
[AltStore](https://altstore.io)、[SideStore](https://sidestore.io) 和 Xcode 都可以。
免费 Apple ID 可用，但应用 7 天后过期，需要重新签名。

运行要求：iPhone 或 iPad，iOS 17 或更高版本。

也可以在 SideStore 或 AltStore（包括 LiveContainer 自带的 SideStore）里添加这个源，从源里安装，之后新版本会作为更新出现：

```
https://github.com/JieHou3/MiniWatts/releases/latest/download/apps.json
```

LiveContainer 无法运行 App 扩展，所以装在 LiveContainer 里的 MiniWatts 没有小组件，也没有实时活动。

MiniWatts 带有主屏幕与锁定屏幕小组件，以及充电时的实时活动。签名时小组件扩展会多占用一个 App ID——免费 Apple ID 每周只能注册 10 个；如果签名工具提示移除扩展，移除后就没有小组件了。

## 它做不到的事

传感器叫什么、怎么换算、甚至有没有这个传感器，都因设备机型而异，而且没有任何官方文档。这个版本是在 iPhone Air 上开发和验证的，换一个机型，某项读数可能不存在，也可能名字和实际含义对不上。不可能出现的数值——比如真有人看到充电芯片显示 −9199 °C——会保留在 Raw data 里供诊断，但不会进入派生温度；一个看着合理、实际却是错的数值仍然拦不住。看到反常的数字，请带上机型标识反馈。

只能显示 iOS 真正交给沙盒应用的数据。电池健康度和循环次数被从注册表里过滤掉了；配件电量（Watch、AirPods）返回的是空列表；无线充电不暴露输入电流，所以用 MagSafe 时只能看到进入电芯的部分；放电功率没有对应传感器，只能按电量百分比估算。充电暂停只能靠行为推断，推断出来的应用会标注 `inferred`。

有线充电的实时输入功率是在手机 USB-C 电源轨上测得的（`VQ0u × IQ0u`）。充电器标称功率是协商出来的上限，而墙上功率计还包含充电器和线缆的损耗；它们测量的是电源路径上的不同位置，因此不应期待两者数值相同。

小组件何时刷新由 iOS 决定，通常每 15 到 60 分钟一次，每个小组件都会标明数据的读取时间。实时活动只在 MiniWatts 运行时更新；App 被挂起后会显示为已暂停。这两者都做不到每秒刷新一次——刷新次数由系统分配，App 说了不算。

想在别的 App 里也看到每秒变化的读数，可以在设置里打开悬浮读数：一个画中画小窗，开着的时候 MiniWatts 会一直运行，所以锁屏后也能继续记录这次充电。代价是更耗电，用完需要自己关掉。它不播放任何声音——画中画本来是视频功能，App 声明音频播放能力也只是因为它。

## 构建

Xcode 26 或更高版本，iOS 17 部署目标，无第三方依赖。

```bash
./scripts/build-ipa.sh                             # 不签名，Releases 发布的就是这个
TEAM_ID=ABCDE12345 ./scripts/build-ipa.sh signed   # 签名，装自己的设备
```

[`CLAUDE.md`](CLAUDE.md) 是这个项目的工程笔记：沙盒具体封了哪些 API、结论是怎么验证出来的、每个传感器最后查明是什么，以及这个项目已经踩过的 Swift 6 隔离陷阱。

## 许可

Apache 2.0，见 [LICENSE](LICENSE)。本项目衍生自原仓库
[ResistanceTo/MiniWatts](https://github.com/ResistanceTo/MiniWatts)。读取 PMU 的方法衍生自
[ios-charging-monitor](https://github.com/gregsramblings/ios-charging-monitor)（MIT），
`BatteryCenterBridge` 有两处细节参考自 [Batsie](https://github.com/leptos-null/Batsie)。
两者都记录在 [NOTICE](NOTICE) 中，上游的 MIT 声明也逐字保留在那里。

私有 API 可能在任何一次 iOS 更新中变化或消失。
