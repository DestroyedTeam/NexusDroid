# Nexus Droid `v0.2.2` / `v0.2.3` Architecture RFC — Apple `iPhone Mirroring` 原生模拟器窗口重塑方案

- **Document ID**: `RFC-V0.2.2-MIRRORING-WINDOW`（文件名保留 `V0_3_0_IPHONE_MIRRORING_WINDOW_RFC.md` 以兼容既有终审台账与跨线程引用）
- **Status**: **Approved** — 已获用户与独立冷峻终审官正式拍板确认，锁定为终审 `RUBRIC.md` v1.7（`UX-07`）基准
- **Target Release**: **`v0.2.2` / `v0.2.3`**（随分期 PR 通过 `skip-release` / `release:patch` 自动发版，暂不升 `v0.3.0`；与 `v0.2.1` PR #5 `FR-17` Paste Interop 解耦）
- **Target Platform**: macOS 15+ (Apple Silicon `arm64`, Swift 6, **零外部 SwiftPM 依赖** — 仅使用 Apple 原生系统框架)
- **Baseline Verified Environment**: macOS Apple Silicon · Android Emulator `36.6.11.0` (`emu-36-6-release`) · ADB `37.0.0` · Nexus Droid `v0.2.0`/`v0.2.1` (`Package.swift` zero third-party deps)
- **Protected Assets Boundary**: 严禁触碰或修改宿主已有受保护 AVD（`Pixel_9_API_36_Daily`）；严禁将 `.jar`/`.apk`/`.img` 等二进制或代理凭据提交至 Git

---

## 1. 背景与 `UX-07` 四大核心痛点

在 `v0.2.0` 架构中，Nexus Droid 通过外部启动 Android Emulator 原生 Qt 进程（`qemu-system-aarch64`），再由 `EmulatorCompanionDockManager` 轮询 `CGWindowListCopyWindowInfo` 将一个 `.nonactivatingPanel` 伴随工具条强行贴附在模拟器窗口右边缘（试图遮盖/替代失效的 54pt 原生 Qt 右边栏）。真实高频使用暴露出以下 4 项结构性缺陷：

| 编号 | 用户实机痛点 | 现有 `v0.2.0` 架构根因 | `v0.2.2` / `v0.2.3` 期望终态（对标 Apple `iPhone Mirroring`） |
| :--- | :--- | :--- | :--- |
| **P1** | **Dock 栏显示名称与控制台不一致** | 窗口宿主是外部无 Bundle ID 进程 `qemu-system-aarch64`（`bundleIdentifier == nil`），Dock/Cmd+Tab 展示系统级进程名而非中控台自定义 `displayName` | 每个运行中设备窗口归属 `Nexus Droid.app`（`dev.nexus.droid`），Dock 不再出现多余的 `qemu-system-aarch64` 图标，Window 菜单/窗口标题与中控台 `displayName` 100% 同步 |
| **P2** | **外挂浮层拖动拖影 + 露底丑陋 Qt 右边栏** | `EmulatorCompanionDockManager` 属于跨进程独立 `NSPanel`，拖动 Qt 窗口时存在轮询帧差与视觉撕裂，底下 `54×506` 原生 Qt `ToolWindow` 直接露馅 | **彻底消灭外挂浮层与 Qt 右边栏**：模拟器以后端无界面引擎运行，画面与交互直接渲染在 Nexus Droid 自身原生 `NSWindow` 中，0 浮层、0 拖影、0 露底 |
| **P3** | **缺失 macOS 标准左上角红黄绿三键** | Qt 自定义无边框/异形皮肤窗口未采用标准 AppKit `NSWindow` 窗口栏 | 原生 AppKit `NSWindow`（`.titled` + `.closable` + `.miniaturizable` + `.resizable` + `.fullSizeContentView`），提供完整原生红黄绿三键（关闭/最小化/缩放） |
| **P4** | **缺少 Apple `iPhone Mirroring` 悬停自动隐藏顶部栏** | 传统常驻标题栏与外置右边栏破坏沉浸式移动设备观感 | 默认呈纯净圆角无边框手机画幅；仅当指针移入窗口顶部特定触发带时，平滑淡入标准三键 + 自定义 `displayName` + 精简快捷操作（Home / 多任务 / 返回 / 旋转 / 扩展控制抽屉），移出后自动淡出隐藏 |

---

## 2. 方案 B（保留 Qt 窗口修补）实证排查与天花板结论

在决定是否重构窗口渲染链路前，我们对本机 Android Emulator `36.6.11.0` 二进制与 `.proto` 接口进行了实证取证，结果证明 **方案 B 在 macOS 安全与 Qt 源码边界下存在不可逾越的硬天花板**：

### 2.1 四项实证取证结论

1. **Google Hardened Runtime 代码签名锁死 Dock 名称与进程注入（无法绕过）**
   - 实测 `codesign -dvvv .../emulator/qemu/darwin-aarch64/qemu-system-aarch64`：
     - `Identifier=qemu-system-aarch64`（无 `.app` bundle，`Info.plist` 为空）
     - `flags=0x10000(runtime)`（**Hardened Runtime + Library Validation**）
     - `Authority=Developer ID Application: Google LLC (EQHXZ8M8AV)`
   - **天花板**：无法通过修改二进制/`Info.plist`、重签（会破坏 Google 签名且每次 SDK 更新失效）或 `DYLD_INSERT_LIBRARIES` 注入来更改其 Dock 图标/名称、注入 AppKit Traffic Lights 或隐藏内部 Qt `QWidget`。使用外层 `.app` Wrapper 脚本仅影响启动器，无法改变真正拥有窗口的 `qemu-system-aarch64` 子进程 Dock 表现。
2. **Qt `ToolWindow`（右侧 54pt 工具栏）无任何官方隐藏开关**
   - 实测 `emulator -help-all` 与 `strings qemu-system-aarch64`：
     - `-no-skin` / `skin.dynamic=no` / `showDeviceFrame=no` 仅关闭手机外观边框（bezel），**绝不关闭** `ToolWindow`（`EmulatorQtWindow` 构造时必然创建独立无边框 `54×506` `ToolWindow` 附着在 `main.maxX, main.minY + 28`）。
     - 实测 `ui_controller_service.proto`：`UiController` gRPC 服务仅提供 `showExtendedControls` / `closeExtendedControls` / `setUiTheme` / `getUserConfig`，**不存在隐藏右侧 `ToolWindow` 的 RPC**。
     - `-qt-hide-window` 会连同主画面窗口一起隐藏（专为 Android Studio Running Devices 嵌入式渲染设计），无法“只藏右边栏而保留 Qt 主画面”。
3. **跨进程贴边浮层存在物理帧差（macOS WindowServer 边界）**
   - 非同一进程窗口无法通过 `NSWindow.addChildWindow(_:ordered:)` 绑定到 WindowServer 合成事务中；跨进程只能依赖 `CGWindowListCopyWindowInfo` 轮询或 AX 通知追赶，快速拖动时在 120Hz ProMotion 屏上必然出现 1–3 帧滞后与露底。
4. **焦点与快捷键复杂度居高不下**
   - 保持 Qt 外部窗口意味着前台进程始终无 Bundle ID，Nexus Droid 必须继续依赖高敏感度的 **Accessibility TCC + `CGEventTap`**（`MacShortcutBridge`）才能拦截 `Cmd+C/V/X/A/Z`，且 NemessixPaste 侧必须走无 Bundle ID 合成标识与额外焦点归还路径。

### 2.2 方案 B 定论

| 痛点维度 | 方案 B（保留 Qt 窗口） | 结论 |
| :--- | :---: | :--- |
| P1 Dock 名称与控制台一致 | ❌ 不可实现（Hardened Runtime 锁死） | **否决** |
| P2 彻底消灭浮层拖影与 Qt 右边栏 | ❌ 不可实现（无隐藏 `ToolWindow` 开关，跨进程无法原子跟随） | **否决** |
| P3 原生 macOS 红黄绿三键 | ❌ 不可实现（无法注入 Qt 窗口） | **否决** |
| P4 Apple `iPhone Mirroring` 悬停顶部栏 | ❌ 不可实现 | **否决** |

> **决策**：正式**否决方案 B 作为主路线**。仅在高级设置中保留一个显式降级开关 **「使用经典 Qt 窗口启动（Classic Qt Window Fallback）」**，用于极端调试场景（如需要原生 Qt Extended Controls 虚拟场景相机调试）。

---

## 3. 方案 A（首选架构）：无头 QEMU 后端 + Nexus Droid 原生 `iPhone Mirroring` `NSWindow`

### 3.1 总体架构图

```mermaid
flowchart TB
    subgraph NDApp["Nexus Droid.app (dev.nexus.droid · 单一原生 macOS 进程)"]
        CC["Control Center 主控台 · Parallels 风格实例管理"]
        WM["DeviceWindowManager · 多实例原生 NSWindow 生命周期"]

        subgraph MirrorWin["MirroringDeviceWindow (每台运行中 AVD 一个原生 NSWindow)"]
            Chrome["iPhone Mirroring 悬停顶栏 · AppKit NSTrackingArea + 原生三键 + 快捷按钮"]
            Canvas["VideoSurfaceView · AVSampleBufferDisplayLayer + Metal"]
            BootFallback["Boot / FLAG_SECURE 回退层 · gRPC getScreenshot"]
            InputRouter["Native Input & Shortcut Router · 触控/滚轮/物理键盘/IME/原生 Cmd+C/V"]
            AudioOut["Per-Window Audio Player · AVAudioEngine 独立音量与静音"]
            DropZone["原生拖放接收器 · APK 安装 / 图片进相册 / 文件进 Downloads"]
        end

        PasteBridge["PasteInteropEngine + NSPasteboard · 直接感知焦点窗口 AVD，零 CGEventTap"]
        AssetMgr["AssetBootstrapEngine · 按需拉取 scrcpy-server JAR + SHA-256 白名单"]
    end

    subgraph Guest["Android Emulator 后端 (qemu-system-aarch64-headless · 0 Qt / 0 Dock 图标)"]
        QEMU["HVF + Metal (-gpu host -no-window -no-audio -grpc)"]
        ScrcpySrv["scrcpy-server (Apache-2.0, ~70 KB · H.264 + RAW PCM + Control)"]
        GRPC["EmulatorController gRPC (开机画面 / FLAG_SECURE 回退 / GPS / 快照)"]
    end

    WM --> MirrorWin
    Canvas <== "ADB Forward Localhost · H.264 -> VideoToolbox 硬解 60fps" ==> ScrcpySrv
    AudioOut <== "ADB Forward Localhost · 48kHz RAW PCM 音频流" ==> ScrcpySrv
    InputRouter == "Control Socket · Touch / Key / SET_CLIPBOARD" ==> ScrcpySrv
    BootFallback <== "gRPC + Token · 开机画面与 FLAG_SECURE 兜底" ==> GRPC
    InputRouter -. "电源/旋转/快照/定位" .-> GRPC
    PasteBridge <--> MirrorWin
    AssetMgr -. "校验 SHA-256 后推送至 /data/local/tmp" .-> ScrcpySrv
```

### 3.2 核心后端选型实证：`-no-window` vs `-qt-hide-window`（Apple Silicon `arm64`）

对本机 `~/Library/Android/sdk/emulator/qemu/darwin-aarch64/` 两个真实二进制进行 `otool -L` 与符号实证比对，结果具有决定性意义：

| 对比维度 | `-no-window -gpu host`（**首选默认**） | `-qt-hide-window -gpu host`（**兼容回退**） |
| :--- | :--- | :--- |
| **实际执行二进制** | `qemu-system-aarch64-headless`（43 MB） | `qemu-system-aarch64`（53 MB） |
| **Qt / Chromium WebEngine 链接** | **0 个 `libQt6*` 动态库**（彻底摆脱 Qt 6.5.3 与 `libQt6WebEngineCore`） | 链接 9 个 `libQt6*` 动态库（含 Chromium WebEngine） |
| **每实例内存节省** | 省去 ~150–250 MB Qt/WebEngine 宿主机常驻内存（多开 3 台可省 ~600 MB） | 仍加载完整 Qt GUI 框架与隐藏窗口句柄 |
| **macOS Dock 栏表现** | **天然 0 Dock 图标**，不抢占 Cmd+Tab 列表 | Qt `QApplication` 仍可能向 WindowServer 注册进程/隐藏图标 |
| **Apple Silicon GPU 硬件加速** | 实测 `otool -L` 完整链接 `Hypervisor.framework`、`Metal.framework`、`OpenGL.framework`、`libemugl_common.dylib`、`VideoToolbox.framework`。**关键注意**：必须显式传 `-gpu host`（若传 `-gpu auto`，内部 `auto-no-window` 策略会降级为 SwiftShader 软渲！） | 完整链接 `Metal.framework` + `Hypervisor.framework`，`-gpu host` 走 Metal |
| **Vulkan / GLES 3.x** | 由 `libemugl_common` + Metal/MoltenVK 提供，与有窗模式同源 | 同左 |
| **音频（Audio）** | **重大优势**：QEMU 保持现有 `-no-audio`（防宿主 CoreAudio 双重回声与抢占），Android 内部 AudioFlinger 仍正常混音，由 `scrcpy-server` 通过 Audio Socket 捕获流式推送至 Nexus Droid 原生 `AVAudioEngine`，获得**每台设备独立静音/音量滑块** | 同左（若不开 `-no-audio` 会导致所有模拟器音频混在一起且无法按窗口静音） |
| **摄像头 / 传感器 / GPS** | `AVFoundation.framework` 已链接至 headless 二进制；`-camera-front/back` 与 gRPC 传感器/GPS/电池/网络全量可用 | 同左（额外支持 Qt 虚拟场景 3D 房间） |
| **Quick Boot 快照** | 支持 `-snapshot` 与 gRPC `SnapshotService` 保存/恢复；需在 PR 1 实机验证 `-no-window -gpu host` 跨冷启动/热快照加载兼容性（若某些旧版系统镜像存在快照兼容差异，自动退回 `-qt-hide-window -gpu host`） | 与 Android Studio Running Devices 100% 同路径，Quick Boot 验证最成熟 |

> **关键工程守则（Launch Flag 契约）**：
> 1. 默认 Mirroring 模式启动参数：`["-avd", avdName, "-port", "\(port)", "-grpc", "\(grpcPort)", "-grpc-use-token", "-gpu", "host", "-no-window", "-no-audio", "-no-boot-anim"]`（当用户硬件配置显式选择 `swiftshader_indirect` 时遵从用户设置，但**禁止**在 `-no-window` 下传 `-gpu auto`）。
> 2. 启动后探测日志若出现 `cannot initialize host GPU in headless mode` 或 Quick Boot 快照加载失败，引擎自动记录诊断并热降级至 `-qt-hide-window -gpu host` 重试一次。
> 3. **PR 1 Day-1 强制实机冒烟基线**：在一次性临时测试 AVD（严禁使用 `Pixel_9_API_36_Daily`）上实测 `-no-window -gpu host` 的 `dumpsys SurfaceFlinger` / OpenGL Renderer（确认非 SwiftShader）、Dock 零图标、Quick Boot 存取与 60fps 帧率。

---

## 4. 画面、音频与输入传输通道对比与首选架构

### 4.1 三大技术路线定量横评

| 评估维度 | 路线 1：嵌入式 `scrcpy-server` + 原生 Swift `VideoToolbox` (**首选主通道**) | 路线 2：Emulator gRPC `streamScreenshot` (`RGBA8888`/`PNG`/`MMAP`) (**首选辅助/兜底通道**) | 路线 3：Emulator WebRTC |
| :--- | :--- | :--- | :--- |
| **本地 SDK 可用性** | 按需从 GitHub Release 拉取单一 ~70 KB `scrcpy-server` JAR（Apache-2.0），`AssetBootstrapEngine` 固定 SHA-256 校验 | 本地 SDK 已内置 `emulator_controller.proto` | **实证缺失**：本地 Emulator `36.6.11.0` 无 `rtc_service.proto`；官方已将 WebRTC 剥离至外部代理容器 |
| **外部 SwiftPM 依赖** | **0 外部依赖**（纯 Swift `Network` + `VideoToolbox` / `AVSampleBufferDisplayLayer` + `AVAudioEngine`，无需 SDL2，无需 FFmpeg LGPL/GPL 动态库） | 需自行维护 HTTP/2 + Protobuf 帧编码（当前代码库仅实现精简子集） | 需引入重型 `WebRTC.xcframework`（~120 MB+），违背轻量原生定位 |
| **帧率与端到端延迟** | **60–120 fps，端到端 15–35 ms**（Apple Silicon Media Engine 硬件解码） | `PNG` 仅 15–25 fps（CPU 编码过重）；`RGBA8888` 在 1080×2400@60fps 达 **622 MB/s** 带宽；`MMAP` 在 `emulator_controller.proto:1330` 官方注释明确警告 `can result in tearing` 且 macOS 跨进程共享内存稳定性差 | 30–60 fps，但 ICE/DTLS/SRTP 建连开销与本机 CPU 软编极重 |
| **单实例宿主 CPU/GPU** | **极低**：Apple Silicon VideoToolbox 硬件解码 1080p@60fps 仅占 **~1–3% CPU** | 中高：60fps 大图拷贝 + 纹理上传占用显著内存带宽与 CPU | 高（软件编码/加密栈） |
| **多开 2–4 台资源开销** | **极优**：4 路 60fps 并发解码总 CPU < 10%，且非前台/静止画面 H.264 零码率（仅帧变化编码） | 4 路并发易触发内存带宽瓶颈与帧率雪崩 | 不可接受 |
| **音频流支持** | **原生支持**（Android 11+ `audio=true&audio_codec=raw` 48kHz 16-bit Stereo PCM，0 第三方音频解码库；或 `aac` 走原生 `AudioToolbox`） | **不支持音频流** | 支持但架构过重 |
| **触控 / 滚轮 / 键盘 / 剪贴板** | **原生统一 Control Socket**：多点触控、精准压感、平滑滚轮、物理键码、**原子 `SET_CLIPBOARD(paste=true)` 完美支持中文 UTF-8**、实时回推设备剪贴板变更 | 需分别调用 `sendTouch`/`sendKey`/`sendMouse` RPC，且无原生 UTF-8 剪贴板粘贴原语 | 仅 DataChannel 转发 |
| **启动期画面 & `FLAG_SECURE`** | **唯二短板**：(1) 需等 `adbd` + `SurfaceFlinger` 启动完成（开机前 ~5–10 秒无流）；(2) 银行/密码/DRM 等 `FLAG_SECURE` 窗口被 SurfaceFlinger 置黑 | **天然互补**：直接从 QEMU 帧缓冲抓图，**覆盖开机 Boot Animation 与 `FLAG_SECURE` 界面** | 同 gRPC |

### 4.2 最终架构结论：**混合双引擎流水线（Hybrid Dual-Engine Pipeline）**

采用 **「嵌入式 `scrcpy-server` 主引擎 + gRPC `getScreenshot` 轻量兜底引擎」** 的混合架构，同时实现 **0 第三方 SwiftPM 依赖** 与 **无短板全生命周期覆盖**：

```mermaid
stateDiagram-v2
    [*] --> Booting_GRPC: 启动 headless QEMU (-no-window -gpu host)
    Booting_GRPC --> Connecting_Scrcpy: ADB online 且 boot_completed=1，推送校验后的 scrcpy-server
    Booting_GRPC: gRPC 低频抓图 (4-8 fps) 展示开机画面
    Connecting_Scrcpy --> Active_Scrcpy: Video/Audio/Control 握手完成，首帧硬解上屏
    Active_Scrcpy --> SecureScreen_Fallback: 检测到 FLAG_SECURE 黑屏且用户确认临时预览
    SecureScreen_Fallback --> Active_Scrcpy: 退出受保护页面自动切回 60fps H.264
    Active_Scrcpy --> Reconnecting: ADB 短暂抖动或屏幕旋转重置
    Reconnecting --> Active_Scrcpy: 500ms 指数退避自动重连
    Active_Scrcpy --> [*]: 用户关闭窗口或停止实例
```

#### `scrcpy-server v5.1` 纯 Swift 客户端协议核心规格（Zero-Dependency Wire Contract）

1. **资产托管与校验**：
   - 复用 `v0.2.0` 已落地的 `AssetBootstrapEngine`：新增受管资产项 `scrcpyServer`（固定官方 `Genymobile/scrcpy` `v5.1` Release 独立 `scrcpy-server-v5.1` 文件，734,514 字节，Apache-2.0，**固定 SHA-256 哈希白名单**），存放在 `~/Library/Application Support/NexusDroid/assets/scrcpy-server-5.1.jar`。
   - 每次会话先进行 `lstat` 非符号链接 + SHA-256 校验，再通过 `adb -s <serial> push` 推送至**按会话隔离的远端 JAR 路径** `/data/local/tmp/nexus-scrcpy-server-<scid>.jar`（避免多会话并发覆写与 `cleanup=true` 竞态，会话退出时清理远端文件）。
2. **安全本地隧道（Localhost-Only + 随机 `scid`）**：
   - 每个实例生成 31-bit 随机 `scid`（例如 `scid=3a7f1c09`），通过 `adb -s <serial> forward tcp:0 localabstract:scrcpy_<scid>` 绑定 OS 自动分配的 `127.0.0.1` 临时端口（规避多开端口冲突与外部网络暴露）。
   - `scrcpy-server v5.1` 启动参数：`CLASSPATH=/data/local/tmp/nexus-scrcpy-server-<scid>.jar app_process / com.genymobile.scrcpy.Server 5.1 scid=<hex> tunnel_forward=true video=true audio=true audio_codec=raw control=true video_codec=h264 max_fps=60 video_bit_rate=12000000 max_size=0 send_device_meta=true send_frame_meta=true send_stream_meta=true send_dummy_byte=true cleanup=true`
   - *注*：`v5.1` 以 `send_stream_meta=true` 替代旧版 `send_codec_meta=true`；高刷新率显示器或高性能场景允许用户在设置中选择 `60 / 90 / 120 fps` 与码率档位；多开 ≥ 3 台时支持后台非聚焦窗口自动降频或依赖 H.264 静止零帧率特性节流。
3. **纯 Swift VideoToolbox 硬解管线（`ScrcpyVideoDecoder`）**：
   - **Handshake（`v5.1` 流头格式）**：视频 Socket 先读取 1 字节哑元（`tunnel_forward=true` & `send_dummy_byte=true`）+ 64 字节 NUL 填充 UTF-8 设备名（`send_device_meta=true`）+ **4 字节大端视频 Codec 头**（`codec_id = 0x68323634` `"h264"`，`0` 表示禁用，`1` 表示错误；`v5.1` 不再在流头发送 12 字节宽/高 Codec Meta，分辨率改由 `PACKET_FLAG_SESSION` 包下发）。
   - **12 字节 Packet Framing（`v5.1` `Streamer.java`）**：循环读取 12 字节大端头（`uint64 ptsAndFlags` + `uint32 packetSize`）：
     - **Bit 63（`PACKET_FLAG_SESSION = 1 << 63`）**：12 字节会话元数据头（**无后续负载字节**），布局为 `uint32 flags`（Bit 0 为 `isClientResize`）+ `uint32 width` + `uint32 height`，用于通告初始画幅尺寸以及屏幕旋转/动态缩放后的分辨率变更（无需重建窗口）。
     - **Bit 62（`PACKET_FLAG_CONFIG = 1 << 62`）**：编解码配置包，提取 Annex-B（`0x000001` / `0x00000001`）分隔的 SPS / PPS NAL 单元，通过 `CMVideoFormatDescriptionCreateFromH264ParameterSets` 重建 `CMFormatDescription`（完美支持屏幕旋转/分辨率热切换）。
     - **Bit 61（`PACKET_FLAG_KEY_FRAME = 1 << 61`）**：关键帧（IDR）标志位；低 61 位为微秒级展示时间戳 `PTS`。
     - 数据帧：将 Annex-B 起始码转换为 4 字节大端 AVCC 长度前缀，封装为 `CMBlockBuffer` + `CMSampleBuffer`（附带 `kCMSampleAttachmentKey_DisplayImmediately = true` 消除渲染缓冲队列延迟），直接投入 `AVSampleBufferDisplayLayer.sampleBufferRenderer.enqueue(_:)`，全程由 Apple Silicon 媒体引擎零拷贝硬解上屏。
4. **纯 Swift 原始 PCM 音频管线（`ScrcpyAudioPlayer`）**：
   - 音频 Socket 异步读取 **4 字节大端音频 Codec 头**（`codec_id = 0x00726177` `"\0raw"`，`0` = 禁用，`1` = 采集错误；避免音频初始化阻塞视频首帧），随后按相同 12 字节大端头帧格式接收 `audio_codec=raw`（48 kHz, 2 ch, 16-bit Signed Int PCM）数据，无需任何第三方 Opus/FFmpeg 解码器，直接填充 `AVAudioPCMBuffer` 喂入 `AVAudioPlayerNode`（挂载于每窗口独立 `AVAudioEngine`），原生实现**按窗口静音/调节音量**与低延迟播放（< 40ms 缓冲水位防欠载）。
   - 若系统版本 < Android 11（无音频捕获），服务端返回 `codec_id = 0`（Disabled）或 `1`（Error），客户端静默禁用音频按钮不报错。
5. **Control Socket 双向输入与剪贴板**：
   - **触控 / 手势**：将 `NSView` 点坐标按当前画幅比例（含旋转角度）映射为精确设备像素坐标，发送 `INJECT_TOUCH_EVENT`（`ACTION_DOWN`/`MOVE`/`UP`），双指触控板滚动映射为 `INJECT_SCROLL_EVENT`（支持平滑滚动，过滤零增量滚动事件），`Option + 拖动` 模拟双指捏合缩放（Pinch-to-Zoom，与 Apple `iPhone Mirroring` / Android Studio 习惯一致）。
   - **剪贴板长度边界（`v5.1`）**：遵循 `scrcpy-server v5.1` `SET_CLIPBOARD` 上限 **`CLIPBOARD_TEXT_MAX_LENGTH = 262_130`** 字节（256 KiB 控制消息缓冲扣除 14 字节包头；设备回推 `TYPE_CLIPBOARD` 总消息上限 `256 KiB`），并叠加 `ClipboardPrivacyFilter` 对称隐私过滤与 UTF-8 边界安全截断。
   - **物理键盘与中英文 IME**：
     - 英文/数字/方向键/回车/退格/Tab：直接由 `NSView.keyDown` 映射为 `INJECT_KEYCODE`（含 `SHIFT`/`ALT`/`CTRL`/`META` metaState）。
     - **中文 / 日韩文 / Emoji 输入法（关键 UX 亮点）**：让 `VideoSurfaceView` 实现 AppKit `NSTextInputClient` 协议！当用户在 macOS 原生搜狗/系统拼音输入法中打字组合并按空格上屏时，`insertText(_:replacementRange:)` 直接捕获最终 UTF-8 字符串，经 `SET_CLIPBOARD(paste=true)` 或 `INJECT_TEXT`（纯 ASCII）毫秒级直出到 Android 光标处——**彻底解决原生 Qt 模拟器长期无法直接用 Mac 拼音输入法打中文的顽疾**，且无需弹出额外输入小框！

### 4.3 多开资源预算估算（Apple Silicon M2 Pro 32 GB 实测推算）

| 并发实例数 | 后端 QEMU CPU/RAM (`-no-window -gpu host`) | Nexus Droid 渲染 + 解码开销 (`VideoToolbox`) | 相对 `v0.2.0` Qt 方案收益 |
| :---: | :--- | :--- | :--- |
| **1 台** | ~2.5–3.5 GB RAM（按 AVD 配置） | ~1.5–3% CPU，~60 MB RAM | 省 ~200 MB Qt/WebEngine 内存，0 浮层，0 额外 Dock 图标 |
| **2 台** | ~5–7 GB RAM | ~3–5% CPU，~110 MB RAM | 省 ~400 MB 内存，拖动 120Hz 零滞后 |
| **4 台** | ~10–14 GB RAM | ~6–10% CPU（非活跃静止画面近 0%），~200 MB RAM | 省 ~800 MB 内存，Dock 依然清爽只有 1 个 Nexus Droid 图标 |

---

## 5. Apple `iPhone Mirroring` 交互与 AppKit/SwiftUI 工程规格

本节精确拆解 macOS Sequoia `iPhone Mirroring` 的窗口美学与行为细节，并提供**无闪烁、无焦点撕裂**的 AppKit 原生工程实现蓝图。

### 5.1 视觉形态与几何规范

```text
+--------------------------------------------------+  <-- 窗口整体圆角 26pt (竖屏) / 18pt (横屏)
|  (●) (●) (●)    [HK · Pixel 9 Pro]   [←][⌂][▢][⋯]|  <-- 顶部 34pt 悬停浮现栏 (平时 opacity=0, 不占画幅高度)
|--------------------------------------------------|      (高斯模糊 UltraThinMaterial 渐变遮罩，仅悬停时平滑淡入)
|                                                  |
|                                                  |
|             Android 实时画面画幅                  |  <-- 全铺满窗口内容区 (.fullSizeContentView)
|         (AVSampleBufferDisplayLayer)             |      严格等比缩放 (contentAspectRatio 锁定)
|                                                  |      支持四角等比拖拽缩放 (S/M/L 三档快捷键 Cmd+1/2/3)
|                                                  |
|                                                  |
+--------------------------------------------------+  <-- 无侧边栏！无外挂浮层！无底部厚边框！
```

1. **纯净无边框手机画幅（Idle / Normal State）**：
   - 默认状态下，标准红黄绿三键与顶部控制条 `alphaValue = 0`，不占用画面像素，手机屏幕 100% 铺满窗口并由外层 `CALayer.cornerRadius` + 1px 半透明高光描边（`NSColor.white.withAlphaComponent(0.14)`）与柔和系统投影呈现精致的硬件质感。
   - **禁止**在窗口外侧挂载任何独立 `NSPanel` 浮动侧栏；所有扩展操作收纳在顶部悬停栏最右侧的 **`⋯`（扩展控制 Popover）** 与 **右键上下文菜单** + **菜单栏快捷键**中。
2. **顶部悬停 Reveal Bar（Hover State）**：
   - **触发区**：窗口顶部 **36 pt** 高的全宽热区（`topHoverRevealHeight = 36`），在鼠标静止于手机画面中部操作 App（如点击 Android 状态栏下拉通知中心）时设置 **120 ms 悬停防误触延迟（Hover Intent Delay）**，避免快速划过屏幕顶部时顶栏反复闪烁；一旦鼠标移入顶部 10 pt 边缘则立即响应（0 ms 延迟）。
   - **展开内容**（左 → 中 → 右）：
     - **左侧**：原生 macOS 红黄绿三键（`standardWindowButton(.closeButton / .miniaturizeButton / .zoomButton)`），垂直居中于 34 pt 顶栏内。
       - *关闭红键语义（关键防呆）*：点击红键默认 **「隐藏镜像窗口，中控台一键再次打开（不中断后台代理/任务）」**，按住 `Option` 点红键或中控台点停止则彻底关机；该策略可在设置中切换。
     - **中间**：实例自定义 **`displayName`**（单行截断 `truncatesTail`）+ 极简状态微点（绿=已连接，琥珀=代理/定位活跃，灰=重连中），支持按住顶部空白区直接拖拽移动窗口（`isMovableByWindowBackground = false`，仅顶栏区域驱动 `performDrag(with:)`，防止在 Android 画面内滑动手势误拖窗口！）。
     - **右侧精简动作组（最多 4 个高内聚图标按钮，24×24pt 命中区）**：
       1. **`←` Back**（返回，快捷键 `Cmd+[`）
       2. **`⌂` Home**（主屏，快捷键 `Cmd+Shift+H` / `Cmd+1`）
       3. **`▢` Recents**（多任务切换，快捷键 `Cmd+2`）
       4. **`⋯` Controls Popover**（点击弹出原生 `NSPopover`，附着于本窗口，随窗口原子移动、零滞后！内部收纳完整原侧边栏功能：电源/重启、音量+/-、**独立音频静音开关**、横竖屏旋转、截屏到剪贴板/文件、录屏、快速定位/代理查看、安装 APK、打开 ADB 终端、快速快照、剪贴板手动推送、切换经典 Qt 窗口）。
   - **退出滞回（Hysteresis）**：当鼠标移出顶部 44 pt 区域（比触发区多 8 pt 缓冲带）且 **`⋯` Popover 未打开**、**未处于拖拽窗口中**时，延迟 **220 ms** 后以 `0.18s easeOut` 动画淡出隐藏。

### 5.2 AppKit 关键实现坑位与避坑指南（必读）

> **绝对禁止使用 SwiftUI `.onHover` 直接驱动标题栏显隐！**
> 在 macOS 15+ 上，改变 SwiftUI 视图层级或 `NSWindow.titlebarAppearsTransparent` 会触发窗口布局重算，引起 `onHover` 反复收发 `false → true` 无限抖动死循环。

**标准 AppKit 实现契约（`MirroringWindowController` + `MirroringNSWindow`）**：
1. **窗口配置**：
   - `styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]`
   - `titlebarAppearsTransparent = true`
   - `titleVisibility = .hidden`（由自定义顶栏渲染 `displayName`，同时仍赋值 `window.title = avd.displayName` 供 macOS **Window 菜单、Mission Control、Stage Manager、WindowTiler** 正确显示！）
   - `isOpaque = false` + `backgroundColor = .clear` + `hasShadow = true`
   - `contentAspectRatio = NSSize(width: deviceWidth, height: deviceHeight)`（旋转时同步更新 `contentAspectRatio` 并按当前窗口面积平滑动画缩放至新宽高比）。
2. **原生三键稳定控制**：
   - 通过 `window.standardWindowButton(.closeButton/.miniaturizeButton/.zoomButton)` 获取原生按钮引用，保留在系统 `NSTitlebarView` 中（不从父视图移除，保证 VoiceOver 与全屏/Stage Manager 状态机完好），统一通过 `NSAnimationContext.runAnimationGroup` 调节 `animator().alphaValue`（`0.0` ↔ `1.0`）并在 `0.0` 时对顶部覆盖条设置 `hitTest` 透传，避免遮挡 Android 状态栏点击！
3. **`NSTrackingArea` 精准追踪**：
   - 在 `contentView` 顶部挂载专用 `HoverRevealOverlayView`，注册 `NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self)`。
   - 当 `popover.isShown == true` 或用户正在拖动顶栏时锁定 `isRevealLocked = true`，防止顶栏中途消失。
4. **窗口标题与多开识别**：
   - `window.title = avd.displayName`（同步修改中控台名称时即时更新 `window.title` 与顶栏标签）。
   - 支持 **`WindowTiler` 直接平铺原生 `MirroringNSWindow`**（取代此前靠 AppleScript / AX 移动外部 `qemu-system-aarch64` 窗口的脆弱链路，**彻底免除 WindowTiler 对 Accessibility 权限的依赖！**）。
5. **原生拖放直达手机画面（Drag & Drop）**：
   - `VideoSurfaceView` 注册 `registerForDraggedTypes([.fileURL, .png, .tiff, .string])`：
     - 拖入 `.apk` → 弹窗确认（受保护 AVD 拦截）后 `adb install -r`；
     - 拖入图片/视频 → 推送至 `/sdcard/Pictures/NexusDroid/` 并触发 MediaScanner；
     - 拖入压缩包/文档 → 推送至 `/sdcard/Download/NexusDroid/` 并显示原生顶部轻 Toast（`已发送 3 个文件至 Downloads`）。

---

## 6. 生态级连带红利：键盘/快捷键与 NemessixPaste (`Nexus Paste`) 极致简化

采用方案 A 后，所有模拟器窗口成为 **`Nexus Droid.app` 自身的原生 `NSWindow`**，带来三个跨越式的系统级红利：

1. **彻底摆脱 `Cmd+C / V / X / A / Z` 对 Accessibility TCC / `CGEventTap` 的硬依赖**
   - 在 `v0.2.0` 中，为了给外部 `qemu-system-aarch64` 拦截 `Cmd+C/V/X/A/Z`，不得不引入 `MacShortcutBridge` 并要求用户去“系统设置 → 辅助功能”授权全局 `CGEventTap`。
   - 在 `v0.2.2` 原生窗口内，`Cmd+C / Cmd+V / Cmd+X / Cmd+A / Cmd+Z` 直接走 **macOS 标准 `NSResponder` / `NSMenu` First Responder 链路**（`copy(_:)`, `paste(_:)`, `cut(_:)`, `selectAll(_:)`, `undo(_:)`）：
     - **0 TCC 弹窗、0 全局事件钩子、0 误拦截其他 App 风险**；
     - `Cmd+V` 同时支持纯文本/中文 UTF-8（直走 `scrcpy` `SET_CLIPBOARD(paste=true)`）、剪贴板图片（推送至相册/粘贴板）与文件 URL；
     - `MacShortcutBridge` 仅在用户主动切换回「Classic Qt Window Fallback」时按需保留。
2. **NemessixPaste（未来 `Nexus Paste`）深度互通大幅降维升级**
   - **现状（`v0.2.1` + NemessixPaste `v0.3.4`）**：NemessixPaste 必须特殊识别无 Bundle ID 的 `qemu-system-aarch64` 进程，通过 `targetPid` 去反查是哪台模拟器。
   - **升级（`v0.2.2` 前向兼容，零破坏）**：
     - 焦点在 Nexus Droid 原生镜像窗口时，前台应用拥有真实 Bundle ID **`dev.nexus.droid`** 与精准 `NSApp.keyWindow` 身份！
     - **`nexus.paste.interop.v1` 协议完全向后兼容**：`PasteInteropEngine` 收到 `interop.sock` 请求时，若 `targetPid == getpid()`（即前台是 Nexus Droid 自身进程！），直接读取当前活跃（或最近活跃）的 `MirroringNSWindow` 对应的 `avdName` 进行精准路由；若 `targetPid` 是外部 `qemu-system-aarch64`（Classic Qt 模式），沿用原有 `v0.2.1` PID 反查逻辑。
     - **额外体验收益**：即使在未走 `interop.sock` 的普通复制粘贴流程里，由于 Nexus Droid 原生窗口能直接响应标准 `Cmd+V`（`paste(_:)`）且拥有完整 `NSPasteboard` 读取权，NemessixPaste 发出的 `Cmd+V` 也能被 `MirroringNSWindow` 瞬间捕获并自动分流文本/图片/文件到当前手机！同时 `PasteInteropEngine` 出站仍严格携带 `dev.nexus.droid.origin` 标记防回环，与 NemessixPaste `v0.3.4` 100% 互通。
3. **WindowTiler 多开宫格平铺零权限化**
   - `WindowTiler` 直接排布 `DeviceWindowManager` 管理的原生 `MirroringNSWindow` 集合（支持按 2/3/4 台自动网格排布、一键前置全部设备、多窗口同步操作预留），无需再猜测外部 QEMU 窗口标题或请求辅助功能权限。

---

## 7. 安全边界、风险清单与缓解措施

| 风险 / 边界 | 潜在问题 | 架构级硬缓解措施 |
| :--- | :--- | :--- |
| **供应链安全（`scrcpy-server`）** | 外部下载 JAR 若被篡改可能导致设备端提权或数据窃取 | `AssetBootstrapEngine` 强制 HTTPS + **编译期固定版本与 SHA-256 哈希白名单**校验；校验失败直接拒绝推送并清理临时文件；严禁将二进制提交进 Git 仓库 |
| **ADB 转发端口暴露** | 绑定 `0.0.0.0` 会让局域网其他主机窥屏或控制设备 | 强制 `adb forward tcp:0 localabstract:scrcpy_<random31bitScid>`，仅监听 `127.0.0.1` 回环且每次会话使用随机 `scid`；会话断开立即执行 `adb forward --remove` 清理 |
| **受保护 AVD 隔离（`Pixel_9_API_36_Daily`）** | 镜像窗口侧的 APK 拖放、剪贴板自动同步或 Root 快捷项误写受保护 AVD | `MirroringWindowController` 复用既有 `isProtectedAVD` 只读保护守卫：受保护 AVD 镜像窗口只允许查看画面与普通交互，显式拦截 APK 拖放安装与任何系统配置写入 |
| **`FLAG_SECURE` 黑屏（密码/银行/支付页）** | `scrcpy-server` 依赖 SurfaceFlinger 捕获，在 `FLAG_SECURE` 界面会呈现黑屏 | 实现可感知的 **gRPC `getScreenshot` 自动兜底**：默认弹出顶部非侵入提示「当前页面受安全保护，点击临时通过模拟器帧缓冲显示」或按用户偏好自动切换（防止未经同意截取敏感密码屏，兼顾安全与可用性） |
| **`-no-window -gpu host` 兼容性差异** | 少数旧系统镜像或特定 Snapshot 在 `-no-window` 下可能与 Metal/Quick Boot 冲突 | (1) PR 1 Day-1 实机矩阵验证；(2) 启动健康检测失败时自动热降级至 `-qt-hide-window -gpu host`；(3) 设置中保留「Classic Qt Window」一键回退开关 |
| **高刷与发热（多开 3–4 台）** | 4 台同时播放视频或高帧率游戏可能导致解码或编码发热 | 默认单窗 `max_fps=60`；窗口最小化或被完全遮挡（`occlusionState` 不包含 `.visible`）时自动暂停画面渲染/降低帧率，恢复可见瞬间请求关键帧（IDR）恢复 |
| **隐私与敏感剪贴板** | 1Password / 密码管理器复制的密钥通过 `Cmd+V` 或自动同步泄露到日志 | 严格复用 `SecretRedactor` 与 `org.nspasteboard.ConcealedType` / `TransientType` 硬拦截逻辑，日志永不打印剪贴板明文 |

---

## 8. `v0.2.2` / `v0.2.3` 分期 PR 拆解与终审官 `UX-07` 验收矩阵

已锁定在 PR #5（`v0.2.1`）合入 `main` 后，按 **3 个边界清晰、每期均可独立编译与实机验证的 PR** 推进（通过 `skip-release` / `release:patch` 控制发版节奏），严格遵循零外部 SwiftPM 依赖原则与 UI Quality OS（UIOS）视觉门禁：

### PR 拆分路线图

| 阶段 | PR 范围 | 核心交付物（Core + App） | 里程碑验证目标 |
| :--- | :--- | :--- | :--- |
| **Phase 1 (PR · `skip-release`)** | **无头引擎 + `scrcpy-server` 纯 Swift 解码与输入底座** | 1. `AssetBootstrapEngine` 新增 `scrcpyServer`（固定 SHA-256）；<br/>2. `AVDManager` 支持 `DisplayBackendMode`（`.nativeMirroring` 默认 `-no-window -gpu host` / `.hiddenQtMirroring` / `.classicQtWindow`）与自动降级；<br/>3. `NexusDroidCore/Mirroring/`：`ScrcpySession`、`ScrcpyVideoDecoder`（Annex-B → AVCC + `VideoToolbox`/`AVSampleBufferDisplayLayer`）、`ScrcpyControlChannel`（触控/滚轮/键码/`SET_CLIPBOARD`）、`ScrcpyAudioPlayer`（RAW PCM `AVAudioEngine`）；<br/>4. 基础无修饰测试渲染窗 + 单元测试（Annex-B 解析、Packet 帧头解包、坐标旋转映射、Control 二进制编码）。 | 在临时测试 AVD 上跑通 `-no-window -gpu host`（确认 Metal 硬解非 SwiftShader、Dock 零 `qemu` 图标、60fps 流畅渲染、触控/打字/音频可用）。 |
| **Phase 2 (PR · `release:patch` → `v0.2.2`)** | **Apple `iPhone Mirroring` 原生 `NSWindow` + 悬停顶栏 + 生态互通收口** | 1. `MirroringNSWindow` & `MirroringWindowController`（AppKit `.fullSizeContentView` + `NSTrackingArea` 滞回悬停显隐 + 原生红黄绿三键 + `displayName` + `←`/`⌂`/`▢`/`⋯` Popover）；<br/>2. `VideoSurfaceView` 实现 `NSTextInputClient`（原生中文拼音 IME 直打）+ 原生 `NSResponder` `Cmd+C/V/X/A/Z`（零 TCC）+ 原生拖拽 APK/图片/文件；<br/>3. 开机期 gRPC `getScreenshot` 画面衔接 + `FLAG_SECURE` 兜底切换；<br/>4. `PasteInteropEngine` 扩展 `targetPid == getpid()` 路由至活跃 `MirroringNSWindow`（100% 兼容 NemessixPaste `v0.3.4`）+ `WindowTiler` 直管原生镜像窗。 | **通过 UI Quality OS（UIOS）视觉门禁**（默认无边框态 / 顶栏悬停态 / `⋯` Popover 态 / 横竖屏切换态实机截图验收）；中英文直接输入、拖放文件与 NemessixPaste 互通实机全通。 |
| **Phase 3 (PR · `release:patch` → `v0.2.3`，或视节奏并入 `v0.2.2`)** | **多开调优、Classic Qt 回退与 `v0.2.3` 发布收尾** | 1. 窗口遮挡（`occlusionState`）节能降帧 + 2–4 台并发稳定性与 CPU/RAM 压测；<br/>2. 设置页新增「窗口模式（原生镜像 / 经典 Qt 窗口）」「关闭镜像窗行为（后台保持 / 同时关机）」「帧率上限（60/90/120）」；<br/>3. `EmulatorCompanionDockManager` 与 `MacShortcutBridge` 仅在 Classic Qt 回退模式下激活（默认镜像模式下零启动、零轮询开销）；<br/>4. 更新 `docs/PRD.md`、`docs/ARCHITECTURE.md`、`CHANGELOG.md` 并执行终审全量门禁。 | 多开 2–3 台长时间拖拽/切换/剪贴板互传无泄漏、无闪烁、无残留进程，达到 `v0.2.2` / `v0.2.3` 发布标准。 |

### 独立冷峻终审官 `UX-07` 可测试验收矩阵（Acceptance Matrix）

| 验收项 ID | 对应痛点 | 自动化 / 实机验收动作 | 硬性通过标准（Pass Criteria） |
| :--- | :---: | :--- | :--- |
| **`UX07-01`** | **P1 Dock 统一** | 启动 2 台自定义 `displayName`（如 `Tokyo Test`、`US Dev`）的测试 AVD | (1) `lsappinfo list` 与 macOS Dock 栏**不存在**任何 `qemu-system-aarch64` 图标；(2) Nexus Droid `Window` 菜单与 Mission Control 准确显示 `Tokyo Test` 与 `US Dev`；(3) 改名后窗口标题即时同步 |
| **`UX07-02`** | **P2 零浮层零拖影** | 以 120Hz 快速画圈拖动镜像窗口 5 秒并录屏/截帧；检查 `CGWindowListCopyWindowInfo` | (1) 进程中**不存在**任何 `NonActivatingCompanionPanel` 独立窗口与 `ToolWindow` Qt 窗口；(2) 画面与边框完全一体，0 拖影、0 露底 |
| **`UX07-03`** | **P3 原生三键** | 悬停窗口顶部边缘，依次点击黄键（最小化）、绿键（缩放/平铺）、红键（按偏好隐藏或关机） | 三个标准 `NSWindow` 按钮均响应原生 macOS 窗口行为，且最小化恢复后画面立即恢复流畅 |
| **`UX07-04`** | **P4 悬停顶栏** | (a) 鼠标置于画面中央操作 App 10 秒；(b) 移入顶部 36pt 区域；(c) 移出底部；(d) 反复划过顶部边缘验证防抖 | (a) 正常使用时顶栏与三键 `alpha == 0` 呈纯净圆角手机画幅；(b) 悬停平滑淡入（无闪烁死循环）；(c) 移出后 220ms 滞回平滑淡出；(d) 打开 `⋯` Popover 时顶栏保持锁定不消失 |
| **`UX07-05`** | **性能与硬解** | 在 1 台及 2 台并发镜像窗口内滑动信息流/播放视频，采集 `dumpsys` 与宿主进程 `ps`/CPU | (1) Android 端 GPU Renderer 为宿主机 Metal/Host（非 SwiftShader）；(2) 单路 60fps 时 Nexus Droid App CPU 占用 `< 8%`；(3) 横竖屏旋转时窗口等比动画切换无黑边裁剪 |
| **`UX07-06`** | **零 TCC 输入与 Paste 互通** | 关闭辅助功能权限（`AXIsProcessTrusted == false`），在镜像窗口内直接用 macOS 拼音输入中文 + `Cmd+C/V/X/A/Z` + 从 NemessixPaste 粘贴纯文本/图片/`.zip` | 全程零 TCC 权限弹窗、中文直打上屏、热键准确生效、NemessixPaste 通过 `interop.sock` 精准投递至当前焦点镜像窗且无回环 |
| **`UX07-07`** | **开机/安全页/回退** | 观察冷启动前 10 秒画面；打开含 `FLAG_SECURE` 的测试界面；切换设置至 Classic Qt 回退模式启动 | 开机期 gRPC 平滑衔接不长期黑屏；`FLAG_SECURE` 界面触发安全提示/兜底；Classic Qt 开关可正常回退 |
| **`UX07-08`** | **安全与保护红线** | 核查 `Package.swift`、Git diff、`adb forward --list` 与 `Pixel_9_API_36_Daily` | 零外部 SwiftPM 依赖；零大二进制/明文密钥入库；转发端口仅限本机且退出后清空；`Pixel_9_API_36_Daily` 完好无损 |

---

## 9. 已正式拍板锁定的 3 项产品默认策略（2026-12-13 Confirmed）

以下 3 项默认策略已获用户与独立冷峻终审官正式确认，并固化至终审 `RUBRIC.md` v1.7（`UX-07`）：

1. **架构路线 [已锁定]**：采用 **方案 A（`-no-window -gpu host` + 嵌入式 `scrcpy-server` VideoToolbox 硬解主引擎 + gRPC 开机/`FLAG_SECURE` 兜底 + Apple `iPhone Mirroring` 原生 `NSWindow`）**，并在高级设置保留 Classic Qt Window 回退开关；目标版本锁定 **`v0.2.2` / `v0.2.3`**。
2. **点击原生红色关闭键（Close Button）默认语义 [已锁定]**：**仅隐藏/关闭镜像窗口，保持 AVD 在后台继续运行**（不打断代理、抓包或挂机任务，可从中控台一键重新唤出画面）；按住 `Option` 点红键或在中控台点 Stop 时执行关机（同时在设置中提供「关闭窗口时自动停止模拟器」选项）。
3. **`FLAG_SECURE` 受保护界面默认策略 [已锁定]**：**顶部轻提示「当前页面受系统保护，点击临时启用帧缓冲预览」**（用户显式点击后临时切 gRPC 帧缓冲显示，离开页面自动切回 `scrcpy`），并在设置中提供「自动回退显示受保护页面」开关。
