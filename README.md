# SeeMo 相机监看器（iPhone）

一个用 Swift 编写的横屏 iPhone 监看器。相机的 HDMI 画面通过 Accsoon SeeMo 进入手机，摄影师可以在同一屏查看实时画面、对焦峰值、曝光工具、示波器和音频电平。当前版本专注于监看。对焦峰值用于辅助手动判断清晰区域；人物识别、LiDAR 测距和镜头马达控制尚未实现。

## 能做什么

| 拍摄任务 | 可用工具 |
| --- | --- |
| 确认信号 | 查看附件连接、输入分辨率、信号状态、解码率与显示更新率。连接详情可区分相机报告的帧率和 App 实际处理速率。 |
| 检查焦点与构图 | 调整峰值辅助，双指放大、平移查看局部，双击还原。支持画幅遮罩、安全框、中心标记、旋转和镜像。 |
| 判断曝光与颜色 | 调整斑马纹阈值，查看伪色、直方图、波形图和矢量示波器。示波统计取自显示 LUT 之前的信号。 |
| 预览 N-Log | 按相机实际 HDMI 输出选择 SDR 或 Nikon N-Log 预设。N-Log 支持 SDR 预览转换、3D LUT 选择与强度调节，也可从文件导入兼容的 `.cube`。 |
| 监看声音 | 收到支持的 AAC 音频后显示声道峰值电平。 |
| 整理界面 | 可按画面、工具数据的优先级调整布局，按需显示或隐藏工具栏。 |

## 准备环境

- 使用 macOS、Xcode 和 iOS SDK。工程使用 Swift 5 语言模式，最低部署版本为 **iOS 15.6**，目标为 iPhone 真机。
- 已验证的连接方式为 **Nikon 相机 HDMI 输出 → Accsoon SeeMo → Lightning → iPhone 12 Pro**。当前视频接收路径处理 H.264。其他相机或转接组合的兼容性需分别验证。
- 完整 App 依赖经授权取得的 **Accsoon SeeMo iOS SDK**。源码归档仅包含 App 的桥接入口和工程引用。厂商 Demo、SDK 二进制、头文件和手册请通过自己的授权渠道获取。

### 放置本地依赖

在项目根目录下准备以下结构。两个 framework 应使用授权 SDK 中配套的完整目录，并保留原名。编译本项目只需要 SDK 的 framework，Demo 和手册无需放入工程。

```text
SeemoProvided/
└── SDK/
    └── Frameworks/
        ├── ACNBaseFoundation.framework/
        └── ACNBasicCommunication.framework/
resources/
└── 3DLUT/
```

Xcode 会将 `resources/3DLUT/` 作为目录资源复制到 App。首次从归档取用时，先创建这个目录。

```sh
mkdir -p resources/3DLUT
```

空目录即可用于基础监看。要使用菜单中的 Nikon 技术转换和 RED 风格预设，请将自己有权使用的对应 LUT 放入该目录，并保留原文件名。预设文件名见 [MonitorCore.swift](App/MonitorCore.swift) 中的 `MonitorLUTStore.nikonEntries`。归档不分发这些第三方 LUT。App 也支持在设备上导入自己的 3D Cube LUT，支持的网格边长为 2 至 65。

## 构建与首次使用

1. 在 Xcode 中打开 `SeeMoMonitor.xcodeproj`，选择共享方案 `SeeMoMonitor`。
2. 在 target 的 **Signing & Capabilities** 中选择自己的开发团队，并按签名需要设置 Bundle Identifier。将已配对的 iPhone 选作运行设备。
3. 连接相机、SeeMo 和 iPhone，开启相机的 HDMI 实时输出，然后在 Xcode 中运行 App。
4. 首次出图后，轻点顶部状态栏打开连接详情，核对输入规格和更新率。再选择与 HDMI 输出相符的色彩预设，开启所需的峰值、曝光或构图工具。若停在“等待相机 HDMI”，先查看连接详情中的附件状态和相机的输出设置。

本地依赖准备好后，可在仓库根目录执行设备 SDK 编译检查。下面的命令生成无签名 Debug 构建，安装到手机时使用上面的签名步骤。

```sh
xcodebuild -project SeeMoMonitor.xcodeproj \
  -scheme SeeMoMonitor -configuration Debug \
  -destination 'generic/platform=iOS' \
  -derivedDataPath .build/DerivedData \
  CODE_SIGNING_ALLOWED=NO build
```

## 在 Mac 上验证

从项目根目录运行。前两项直接用 Xcode 的 Swift 编译器检查核心逻辑，干净的源码归档即可运行，无需设备或厂商 SDK。

| 命令 | 覆盖内容 | 额外条件 |
| --- | --- | --- |
| `bash scripts/check-core.sh` | H.264 分帧、队列容量、数据所有权、旧会话隔离、音频分帧和日志一致性 | 无 |
| `bash scripts/check-core.sh --monitor-core` | 监看参数、显示坐标、缩放与旋转、LUT 解析和任务调度 | 无 |
| `bash scripts/check-core.sh --monitor-image` | 图像处理、采样和五个预设 LUT 的显示路径 | 可用的 Metal 设备、上述五个本地 LUT |
| `bash scripts/check-core.sh --color-validation` | 合成 SDR 与 Nikon N-Log 输入的数值验证，输出 JSON 和 CSV 报告 | 可用的 Metal 设备，以及 `resources/3DLUT/N-Log_BT2020_to_REC709_BT1886_size_33.cube` |
| `bash scripts/check-core.sh --tracer-log /path/to/events.jsonl` | 检查一份已有设备会话日志的内部一致性 | 自行提供本地日志 |

真机实时出图、附件通信和实际相机音频需要接上设备观察。Debug 下如需单帧色彩诊断，可在 Debug 的 **Active Compilation Conditions** 中保留 `DEBUG` 并加入 `COLOR_VALIDATION`，重新构建后从连接详情进入。

## 源码导航

| 位置 | 职责 |
| --- | --- |
| [SeeMoMonitorApp.swift](App/SeeMoMonitorApp.swift)、[SeeMoBridge.h](App/SeeMoBridge.h) | SwiftUI 监看界面、附件会话、解码与显示协调，以及 Swift 到本地 SDK 的桥接 |
| [StreamCore.swift](App/StreamCore.swift)、[MonitorAudioMeter.swift](App/MonitorAudioMeter.swift) | 视频流分帧、会话与输入变更处理、音频电平计算 |
| [MonitorCore.swift](App/MonitorCore.swift)、[MonitorRendering.swift](App/MonitorRendering.swift) | 监看参数与坐标变换、LUT 解析，以及 Core Image / Metal 渲染 |
| [MonitorScopes.swift](App/MonitorScopes.swift)、[MonitorUIStyle.swift](App/MonitorUIStyle.swift) | 示波工具、图表与监看界面的样式 |
| [ColorValidationCore.swift](App/ColorValidationCore.swift)、[ColorValidationProbe.swift](App/ColorValidationProbe.swift)、[ColorValidationLive.swift](App/ColorValidationLive.swift) | 色彩数值验证、探针和可选的真机诊断界面 |
| [check-core.sh](scripts/check-core.sh) | 各项本地检查的统一入口 |
