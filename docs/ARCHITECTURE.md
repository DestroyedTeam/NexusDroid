# Nexus Droid — 系统架构与工程设计规范 (ARCHITECTURE)

> **文档状态**: v1.1 / v2.0（含 v1.0/v0.1.0 基线 + Section 10 中控台/控制栏/键盘/语言解耦/手动代理/混合状态机增量架构；基于本机实勘 Android Emulator `36.6.11.0`、ADB `37.0.0`、CMFA `2.11.37` APK 源码元数据、`rootAVD` 脚本及同家族 [`nexus-menu-bar`](file:///Users/vincentadamnemessis/.t3/projects/nexus-menu-bar) 架构）  
> **技术栈**: Swift `6.0` 语言模式（本机 Swift `6.4.2` / Xcode `27.2`）· SwiftPM · SwiftUI + AppKit (macOS 15+ SDK / Apple Silicon `arm64`) · `grpc-swift-2` · `Yams` · SQLite3 (`libsqlite3`) · 官方 Android SDK / AVD

---

## 1. 系统总览与进程拓扑

Nexus Droid 采用 **「单核双端 + 双通道控制面 + 隔离虚拟化执行层」** 架构。GUI 应用（`Nexus Droid.app`）与命令行/AI 代理工具（`nexus-droid` CLI & MCP）共同静态链接同一个无 UI 依赖的核心库 **`NexusDroidCore`**，确保业务逻辑、状态模型与安全校验 100% 同源，杜绝桌面端与 CLI 行为漂移。

```mermaid
flowchart TB
    subgraph HostUserSpace["macOS Apple Silicon 用户态 (宿主层)"]
        GUI["Nexus Droid.app\n(SwiftUI + AppKit + Menu Bar Extra)"]
        CLI["nexus-droid CLI / MCP Server\n(stdio JSON-RPC 2.0)"]
        CORE["NexusDroidCore\n(编排 Actors · 领域模型 · 状态与安全守卫)"]
        KEYCHAIN["macOS Keychain\n(自定义代理凭据)"]
        STATE["~/Library/Application Support/NexusDroid/\n(workspace.json · ramdisks/ · journals/ · tmp[0700])"]
        CLASH_SRC["Host Clash Party config.yaml\n(只读来源，绝不落盘复制)"]
        PASTEBOARD["macOS NSPasteboard\n(隐私过滤 + 焦点路由)"]

        GUI --> CORE
        CLI --> CORE
        GUI <-->|"DistributedNotificationCenter\n(状态重载 & 指令协同)"| CLI
        CORE --> STATE
        CORE --> KEYCHAIN
        CORE -. "只读解析" .-> CLASH_SRC
        PASTEBOARD <--> CORE
    end

    subgraph ControlPlane["本地回环控制面 (127.0.0.1 仅本机)"]
        GRPC["gRPC HTTP/2 + Bearer Token\n(127.0.0.1:8554+ / pid_info.ini)"]
        CONSOLE["Emulator Console TCP\n(127.0.0.1:5554+ / auth_token)"]
        ADB["ADB Daemon & Transport\n(127.0.0.1:5037 / serial)"]
        SDKCLI["avdmanager / sdkmanager\n(JBR JAVA_HOME 注入)"]
    end

    subgraph GuestInstances["官方 Google ARM64 AVD 实例群 (Apple HVF + Metal GPU)"]
        subgraph AVD1["AVD_KR_Seoul (API 33 · 隔离 -ramdisk)"]
            G1_MAGISK["Magisk + post-fs-data.d\n(resetprop 改机 / CA 模块 / Zygisk)"]
            G1_CMFA["Clash Meta for Android\n(Always-on TUN VPN + IP DoH)"]
            G1_CLIP["Guest Clipboard / IME / GMS"]
        end
        subgraph AVD2["AVD_UK_Bristol (API 33 · 隔离 -ramdisk)"]
            G2_MAGISK["Magisk + 独立指纹 & IMEI"]
            G2_CMFA["Clash Meta for Android\n(独立 UK 固定家宽出口)"]
        end
        subgraph EXT["Pixel_9_API_36_Daily (External Protected)"]
            E1["🔒 只读保护 · 原始 ramdisk.img\n绝不自动写入或修补"]
        end
    end

    CORE --> GRPC
    CORE --> CONSOLE
    CORE --> ADB
    CORE --> SDKCLI
    GRPC <--> AVD1
    GRPC <--> AVD2
    CONSOLE <--> AVD1
    CONSOLE <--> AVD2
    ADB <--> AVD1
    ADB <--> AVD2
    ADB -. "仅只读查询/启停" .-> EXT
```

---

## 2. Swift 6 SPM 模块拆解与目录规划

沿袭同家族 [`nexus-menu-bar/Package.swift`](file:///Users/vincentadamnemessis/.t3/projects/nexus-menu-bar/Package.swift) 的纯净多 Target 分层设计，同时将重型第三方依赖（`grpc-swift-2`、`Yams`）严格隔离在独立底层子模块中，避免污染主 UI 编译速度与领域层测试。

### 2.1 `Package.swift` 目标依赖图

```mermaid
flowchart LR
    App["NexusDroid\n(Executable · SwiftUI/AppKit)"] --> Core["NexusDroidCore\n(Domain · Orchestrator · Store)"]
    CLI["nexus-droid\n(Executable · CLI + MCP)"] --> Core
    Core --> SDK["NexusDroidSDK\n(SDK/AVD/INI/Ports/Process)"]
    Core --> Transport["NexusDroidTransport\n(ADB · Console TCP · gRPC)"]
    Core --> Provision["NexusDroidProvisioning\n(Root · Spoof · Clash · CA)"]
    Core --> Clip["NexusDroidClipboard\n(NSPasteboard · UTF-8 Bridge)"]
    Provision --> SDK
    Provision --> Transport
    Clip --> Transport
    Tests["NexusDroidTests\n(Unit · Contract · Mock · E2E)"] --> Core
    Tests --> SDK
    Tests --> Transport
    Tests --> Provision
    Tests --> Clip
```

### 2.2 模块职责明细

| Target / 目录 | 职责边界 | 核心类型与组件 | 外部依赖 |
|---|---|---|---|
| **`NexusDroidSDK`** (`Sources/NexusDroidSDK`) | Android SDK 工具链发现、受控子进程执行、AVD 配置读写、端口池分配与进程资源遥测 | `SDKLocator`、`SDKCommandRunner`、`AVDRepository`、`ConfigINIParser`、`PortAllocator`、`HostProcessTelemetry` (`libproc`)、`AVDProtectionGuard` | 仅 Foundation / Darwin (`libproc`) |
| **`NexusDroidTransport`** (`Sources/NexusDroidTransport`) | 与运行中 AVD 的三栖通信（gRPC、Console TCP、ADB）及发现文件监控 | `DiscoveryFileWatcher`、`EmulatorGRPCClient`（包装生成的 `EmulatorController`/`SnapshotService`/`UiController` 桩代码）、`EmulatorConsoleClient` (`NWConnection`)、`ADBClient`、`RootShellPipe` | `grpc-swift-2`、`grpc-swift-nio-transport`、`grpc-swift-protobuf`、`swift-protobuf`、Network.framework |
| **`NexusDroidProvisioning`** (`Sources/NexusDroidProvisioning`) | 场景配机、改机指纹、非污染 Root、模块管理、Clash Meta 固定家宽与系统 CA 注入流水线 | `ScenarioPresetFactory`、`IdentityGenerator`（Luhn IMEI/MAC/Android ID）、`MuMuProfileImporter`、`IdentitySpoofApplier`、`RootAVDEngine`、`RamdiskCacheManager`、`MagiskModuleInstaller`、`ClashConfigParser`、`ClashProfileBuilder`、`CMFARoomInjector`、`EgressVerifier`、`SystemCAInjector` | `Yams`（仅解析 Clash YAML）、系统 `libsqlite3`、`CryptoKit` |
| **`NexusDroidClipboard`** (`Sources/NexusDroidClipboard`) | Mac ↔ Android 双向剪贴板同步、隐私过滤、防回环去重与中文直输兜底 | `PasteboardMonitor`、`ClipboardPrivacyFilter`、`ClipboardSyncCoordinator`、`CJKFallbackInjector` | AppKit (`NSPasteboard`)、`CryptoKit` |
| **`NexusDroidCore`** (`Sources/NexusDroidCore`) | 顶层领域聚合、并发编排 Actors、原子化状态持久化、日志脱敏、Keychain 桥接、窗口平铺与 MCP Handler | `DroidEngine`、`InstanceLifecycleActor`、`ProvisioningPipelineActor`、`WorkspaceStore`、`RollbackJournal`、`SecretRedactor`、`KeychainStore`、`WindowTiler`、`MCPServerHandler` | Security.framework、`os.Logger`、ApplicationServices、CoreGraphics、AppKit |
| **`NexusDroid`** (`Sources/NexusDroid`) | 原生 macOS SwiftUI + AppKit 工作站界面与可选状态栏悬浮面板 | `NexusDroidApp`、`DesignTokens`（继承 Liquid Glass）、`L10n`、`WorkstationWindowController`、`MenuBarPopoverController`、`DashboardView`、`InstanceInspectorView`、`CreateAVDWizardSheet`、`LogcatViewerView` | SwiftUI、AppKit、ApplicationServices (可选 AX 窗口平铺) |
| **`NexusDroidCLI`** (`Sources/NexusDroidCLI`) | `nexus-droid` CLI 参数解析、TTY/JSON 双模输出与 `nexus-droid mcp` stdio JSON-RPC 2.0 入口 | `main.swift`、`CLICommandRouter`、`JSONOutputFormatter`、`StdioMCPTransport` | `swift-argument-parser`（可选）或轻量零依赖解析器 |
| **`NexusDroidTests`** (`Tests/NexusDroidTests`) | 单元测试、真实格式契约测试、Mock 传输集成测试与显式开关驱动的本机实机验收测试 | `ConfigINITests`、`LuhnIMEITests`、`MuMuImporterTests`、`ClashChainParserTests`、`CMFARoomSQLiteTests`、`SecretRedactorTests`、`ClipboardLoopTests`、`ProtectionGuardTests`、`LiveDogfoodE2ETests` | Swift Testing (`Testing`) |

### 2.3 Swift 6 严格并发模型
- **UI 投影层**：`DroidWorkspaceStore` 标记为 `@MainActor @Observable`，作为所有 SwiftUI 视图的唯一只读数据流源，避免跨线程 UI 状态竞争。
- **I/O 与编排层**：所有阻塞或有状态外部操作均封装在独立 `actor` 中（`InstanceLifecycleActor`、`PortAllocatorActor`、`GRPCConnectionPool`、`ClipboardSyncActor`、`ProvisioningPipelineActor`）；数据 DTO 全部遵循 `Sendable`、`Codable`、`Equatable`。
- **子进程安全模型 (`SDKCommandRunner`)**：
  - 强制使用 `Process.executableURL` + `arguments: [String]`（严禁拼接 shell 字符串防命令注入）；
  - 使用独立并发 `Task` 异步排空 `stdout` 与 `stderr` 管道防止 64 KB pipe buffer 死锁；
  - 统一绑定超时与 `Task` 取消回调（取消时按 `SIGTERM` → 2s 宽限 → `SIGKILL` 清理进程组，绝不遗留孤儿进程）。

---

## 3. 核心子系统深度工程设计

### 3.1 AVD 引擎、`config.ini` 强契约与进程监管器

#### 1. SDK 与 JBR 环境变量注入
- `SDKLocator` 默认探测顺序：用户显式配置 → `ANDROID_HOME` / `ANDROID_SDK_ROOT` → `~/Library/Android/sdk`。
- `JAVA_HOME` 默认探测顺序：用户显式配置 → `/Applications/Android Studio.app/Contents/jbr/Contents/Home` → `/usr/libexec/java_home -v 17+`。
- 运行 `avdmanager` / `sdkmanager` 时注入 `JAVA_HOME`、`ANDROID_HOME` 与 `SKIP_JDK_VERSION_CHECK=1`，且针对本机已实勘的 `avdmanager` 第 173 行 stderr 警告，采用 **「退出码 == 0 即成功 + 结构化 stdout 解析」** 策略，严禁因非致命 stderr 文本误报失败。

#### 2. `config.ini` 规范化序列化契约
```ini
# Nexus Droid 轻量 Android 13 (API 33) 黄金基准片段
PlayStore.enabled = yes
abi.type = arm64-v8a
hw.cpu.arch = arm64
hw.cpu.ncore = 2
hw.ramSize = 3072                  # ⚠️ 硬铁律：必须为纯整数 MB，严禁带 M 后缀！
disk.dataPartition.size = 8G
hw.lcd.width = 720
hw.lcd.height = 1600
hw.lcd.density = 320
hw.gpu.enabled = yes
hw.gpu.mode = host                 # Apple Silicon Metal 硬件加速
hw.camera.back = none              # 关闭虚拟摄像头降低后台开销与崩溃面
hw.camera.front = none
hw.audioInput = no                 # 轻量模式按需关闭麦克风，保留音频输出
hw.audioOutput = yes
fastboot.forceColdBoot = no
fastboot.forceFastBoot = yes
```
- **写入前强校验**：`ConfigINIParser.validate()` 对 `hw.ramSize` 施加正则 `^[0-9]+$` 与区间 `[1024, 16384]` 强校验；任何带 `M`/`MB`/`G` 后缀的值在序列化层直接抛出 `ConfigValidationError.invalidRamSizeFormat`。
- **启动后反向实测**：AVD 就绪后自动读取 `EmulatorStatus.vmConfig.ramSizeBytes`（或 `adb shell awk '/MemTotal/{print $2}' /proc/meminfo`），验证 Guest 真实可见内存 ≥ 目标配置的 85%。

#### 3. 多开端口池与启动参数矩阵
- `PortAllocatorActor` 统一分配并持久化实例建议端口，启动前用 TCP loopback bind 探针与 `adb devices` 实时防冲突：
  - Console 端口：偶数 `5554, 5556, ..., 5584`（对应 ADB 端口 `5555, 5557, ...`，ADB 序列号 `emulator-<consolePort>`）；
  - gRPC 端口：`8554 + (consolePort - 5554) / 2`（如 `5554 -> 8554`、`5556 -> 8555`）。
- 标准启动参数组装：
  ```text
  $ANDROID_HOME/emulator/emulator
    -avd <avdName>
    -port <consolePort>
    -grpc <grpcPort>
    -grpc-use-token
    -gpu <host|auto|swiftshader|swangle>
    -no-boot-anim
    [-ramdisk <isolatedCachedRamdiskPath>]   # 仅 Root 实例注入！
    [-timezone <IANA_TZ>]                    # 与绑定家宽城市对齐
    [-no-snapshot-load]                      # 首次装配/Root/改机后冷启生效
    [-no-window]                             # 极简无头模式
  ```
- **防 Error-22000 僵死心跳监控器**：
  - 每 3 秒调用 gRPC `getStatus()` 检查 `uptime` 与 `heartbeat` 是否单调递增，同时通过 `proc_pid_rusage(pid)` 采集精准宿主 `ri_phys_footprint`（真实统一内存占用，比传统 RSS 更贴合 macOS Activity Monitor）与 CPU 时间差；
  - 若 `heartbeat` 连续 5 个周期（15 秒）停滞但 QEMU 进程仍在，判定为 `Unresponsive (Guest Hang)` 并在 UI 高亮告警 + 提供「安全快照转储 / 强制重启」一键恢复。

---

### 3.2 三栖控制面路由设计（gRPC + Console TCP + ADB）

经实地核验本机 `emulator/lib/*.proto`，明确三大通道的能力分工与降级策略，避免单一通道短板：

| 业务能力 | 首选通道 | 精准调用原语（已实勘验证） | 降级 / 互补通道 |
|---|---|---|---|
| **启动就绪与防僵死心跳** | gRPC (`EmulatorController`) | `getStatus()` → `booted`, `heartbeat`, `vmConfig` | `adb shell getprop sys.boot_completed` |
| **Mac ↔ Android 双向剪贴板** | gRPC (`EmulatorController`) | `setClipboard(ClipData)` / `streamClipboard()` | `CJKFallbackInjector` (广播 IME / `app_process`) |
| **虚拟 GPS 定位** | gRPC (`EmulatorController`) | `setGps(GpsState(passiveUpdate: false, lat, lon, ...))` | Console TCP `geo fix <lon> <lat> [alt]` |
| **电量 / 传感器 / 指纹 / 短信** | gRPC (`EmulatorController`) | `setBattery` / `setSensor` / `sendFingerprint` / `sendSms` | Console TCP `power` / `sensor` / `finger` |
| **多快照管理与缩略图** | gRPC (`SnapshotService`) | `ListSnapshots` / `SaveSnapshot` / `LoadSnapshot` / `DeleteSnapshot` / `GetScreenshot` | Console TCP `avd snapshot save/load/delete` |
| **实时截图 / 卡片微缩画面** | gRPC (`EmulatorController`) | `getScreenshot(PNG)` / `streamScreenshot` | `adb exec-out screencap -p` |
| **弱网与蜂窝制式限速** | **Console TCP（原生独有）** | `network speed <profile>` / `network delay <ms>` / `gsm signal` | （`emulator_controller.proto` 未暴露该 RPC） |
| **优雅关机** | gRPC (`EmulatorController`) | `setVmState(SHUTDOWN)` | Console TCP `kill` → `SIGTERM` |
| **Root 脚本 / APK / SQLite / VPN / 系统设置** | **ADB (`ADBClient`)** | `install` / `install-multiple` / `push` / `pull` / `shell` / `RootShellPipe` | — |

#### 关键协议细节
1. **gRPC 发现与鉴权**：`DiscoveryFileWatcher` 监控 `$HOME/Library/Caches/TemporaryItems/avd/running/pid_<pid>_info.ini`，读取 `grpc.port` 与 `grpc.token`，每条 gRPC 请求附加 HTTP/2 Header `authorization: Bearer <grpc.token>`（Pro 阶段可选升级至 `-grpc-use-jwt` + 每次启动生成临时 ES256 JWK 放入 `grpc.jwks` 目录）。
2. **ADB Root 管道铁律（保留实战坑点 #4）**：
   - `RootShellPipe` 严禁拼装 `adb shell su -c "cmd1; cmd2"`（非 root shell 会提前切分 `;` 导致后半段降权或失败）；
   - 必须通过 `adb -s <serial> shell su` 标准输入喂入原子脚本并在末尾追加退出码哨兵：
     ```sh
     set -eu
     # <parameterized root commands>
     printf '\n__NEXUS_EXIT_CODE__:%d\n' "$?"
     ```
   - Swift 端解析哨兵退出码，确保任意子步骤失败都能精准感知并触发回滚。

---

### 3.3 非污染 Root (`rootAVD`)、Magisk 与模块生态架构

#### 1. 隔离 Ramdisk 缓存机制（杜绝 SDK 系统镜像污染）
传统 `rootAVD` 会直接覆写 `$ANDROID_HOME/system-images/.../ramdisk.img`，导致同一镜像下的所有 AVD 被动带上 Root。Nexus Droid 通过以下 6 步流程彻底解决污染问题：

```mermaid
sequenceDiagram
    participant P as RootAVDEngine
    participant SDK as SDK System Image Dir
    participant Cache as NexusDroid/ramdisks/
    participant EMU as Ephemeral Patch AVD

    P->>SDK: 1. 检查 ramdisk.img.orig；若无则复制备份并记录 SHA-256
    P->>Cache: 2. 查询缓存 {orig_sha256}-magisk-{ver}.img
    alt 缓存命中
        Cache-->>P: 直接返回隔离 ramdisk 路径（秒级复用！）
    else 缓存未命中
        P->>SDK: 3. 获取系统镜像级互斥锁，验证 ramdisk.img == ramdisk.img.orig
        P->>EMU: 4. 拉起目标 AVD 并调用 rootAVD.sh (API 34+ 自动附加 FAKEBOOTIMG)
        EMU-->>SDK: rootAVD 输出修补后的 ramdisk.img
        P->>Cache: 5. 原子拷贝修补产物至 {orig_sha256}-magisk-{ver}.img (校验非空)
        P->>SDK: 6. defer 块强制将 ramdisk.img.orig 还原至 ramdisk.img 并复核 SHA-256
    end
    P-->>EMU: 7. 后续该 Root 实例永久通过 -ramdisk {cachedPath} 启动
```

- **并发锁与故障自愈**：步骤 3–6 受镜像路径互斥锁 + `RollbackJournal` 保护；即使中途崩溃，下次启动 `Nexus Droid` 检测到未闭环 Journal 会自动比对 SHA-256 并从 `ramdisk.img.orig` 还原 SDK 目录。

#### 2. Shell 永久 `su` 授权与 Zygisk / LSPosed 编排
- **Magisk 自动授权 Shell (`UID 2000`)**：
  - 安装 Magisk APK 并冷启动隔离 ramdisk 后，初始化 Magisk policy 数据库 `/data/adb/magisk.db`（`policies` 表写入 `uid=2000, policy=2 (ALLOW), until=0, logging=1, notification=0`），随后执行 `RootShellPipe("id")` 强校验返回 `uid=0(root)`。
- **模块清单与不变量检查**：
  - 所有支持的一键模块（`LSPosed JingMatrix / Vector`、`AlwaysTrustUserCerts`、`PlayIntegrityFix`、`Shamiko`、`Frida-server`）由统一 `ModuleCatalog` 描述版本号、适用 API 范围（13–16）、下载 URL 或本地 staging 路径与 **强制 SHA-256 校验值**；
  - **Shamiko 不变量**：检测到勾选 `Shamiko` 时，自动确保 Magisk 数据库中 `settings` 表的 `zygisk=1` 且 `denylist=0`（Enforce DenyList 必须关闭，仅维持 DenyList 目标应用清单）。

---

### 3.4 设备身份与改机流水线

#### 1. 数据模型与校验算法
- `DeviceIdentityProfile`（纯非敏感元数据，可自由导出/共享）：
  - `brand`, `manufacturer`, `model`, `device`, `product`, `miitModel`, `buildFingerprint`, `securityPatch`, `imei`, `imsi`, `iccid`, `phoneNumber`, `serialNo`, `androidId`, `wifiMac`, `bluetoothMac`, `locale`, `timezone`。
- **Luhn IMEI 算法**：
  - 取真实机型 8 位 TAC + 6 位密码学随机数字（`SecRandomCopyBytes`）→ 从右向左偶数位乘 2（大于 9 则减 9）求和 → 计算 `(10 - (sum % 10)) % 10` 作为第 15 位校验码；导入或手工编辑的 IMEI 均经实时 Luhn 校验并标记合法性。
- **MuMuPlayer 导入器 (`MuMuProfileImporter`)**：
  - 精确对接实勘的 `/Users/vincentadamnemessis/Documents/MooPlayer/vm_profiles_backup.json`：
    - `vms.<id>.vmName` → 建议实例名
    - `vms.<id>.device.{brand, model, miit, imei, phoneNumber}` → 映射到 `DeviceIdentityProfile`（缺失字段如 `buildFingerprint`/`serialNo`/`androidId`/`wifiMac` 按对应机型模板自动补全）
    - `vms.<id>.hardware.{cpuCount, memoryMB, resolution, dpi, maxFpsLimit, rootEnable}` → 映射到 AVD 硬件配置建议值（可被轻量预设覆写）。

#### 2. 机内两层持久化落盘
- **Layer 1 (`P0` · Magisk `post-fs-data.d` + `service.sh`)**：
  - 写入 `/data/adb/post-fs-data.d/90-nexus-identity.sh` (`0755`)，开机早期调用 `resetprop -n` 写入 `ro.product.brand`、`ro.product.manufacturer`、`ro.product.model`、`ro.product.name`、`ro.product.device`、`ro.product.vendor.*`、`ro.product.system.*`、`ro.build.fingerprint`、`ro.serialno`、`ro.boot.serialno` 及 `persist.sys.timezone`；
  - 写入 `/data/adb/service.d/90-nexus-identity-late.sh` (`0755`)，等待 `sys.boot_completed=1` 后应用 `settings put secure android_id <hex16>` 并通过 gRPC `setPhoneNumber` 同步模拟器基带手机号。
- **Layer 2 (`P2` · Zygisk / LSPosed Java Hook)**：
  - 将同一份 `identity.json` 写入 `/data/adb/nexus-droid/identity.json`（仅 root & 模块可读），由 companion LSPosed 模块按包名作用域 Hook `TelephonyManager` / `Settings.Secure` / `WifiInfo` / `Build`。

---

### 3.5 Clash Meta 固定家宽 VPN 自动化引擎（实勘验证版）

本子系统将前期实证踩过的所有深坑固化为确定性代码流水线：

#### 1. 宿主 Clash Party 配置解析与递归 `dialer-proxy` 依赖图 (`ClashConfigParser`)
- 只读读取 `~/Library/Application Support/mihomo-party/work/config.yaml`（基于 `Yams` 解析至内存结构体，绝不将原文件或含密码节点复制到应用持久化目录）；
- **递归依赖追踪算法**：
  1. 用户选定落地家宽节点 `N`（例如 `🇰🇷 UR-KR-SKB-Seoul`）；
  2. 检查 `N["dialer-proxy"]`：
     - 若为空：仅需导出 `[N]`；
     - 若指向单个代理节点 `R`：递归纳入 `R` 及其可能的下一跳 `dialer-proxy`（检测环路防死循环）；
     - 若指向策略组 `G`（如前置中转组）：递归解析 `G` 内所有成员代理节点，并应用 **中转健康过滤器**（默认优先保留高稳定分组如 `ᴬ`-group 中转节点，过滤掉已知易 EOF 的不稳定中转规则，并生成 `type: url-test`、`url: https://www.gstatic.com/generate_204`、`interval: 300`、`tolerance: 80` 的健康选优组）。
- **单实例极简配置模板 (`ClashProfileBuilder`)**：
  ```yaml
  mixed-port: 7890
  allow-lan: false
  mode: global
  log-level: info
  ipv6: false
  unified-delay: true
  tcp-concurrent: true
  dns:
    enable: true
    listen: 0.0.0.0:1053
    enhanced-mode: fake-ip
    fake-ip-range: 198.18.0.1/16
    fake-ip-filter:
      - '*.lan'
      - '*.local'
      - 'time.*.com'
      - 'ntp.*.com'
      - 'localhost.ptlogin2.qq.com'
    default-nameserver:
      - 223.5.5.5
      - 119.29.29.29
    proxy-server-nameserver:          # ⚠️ 防坑铁律 #2：纯 IP DoH，绕过宿主 Clash Party Fake-IP 劫持！
      - https://223.5.5.5/dns-query
      - https://1.12.12.12/dns-query
    nameserver:                       # 经固定家宽隧道解析，确保 DNS 出口同属目标国家
      - https://1.1.1.1/dns-query
      - https://8.8.8.8/dns-query
  proxies:
    # <仅包含目标家宽节点 + 递归解析出的最小健康中转节点集，内存动态注入>
  proxy-groups:
    - name: GLOBAL
      type: select
      proxies:
        - <SELECTED_RESIDENTIAL_NODE>
        # [可选：1 个用户指定的备用节点]
    # [若存在前置中转，自动生成 url-test 前置中转组]
  rules:
    - MATCH,GLOBAL
  ```

#### 2. CMFA (`com.github.metacubex.clash.meta`) Room SQLite 事务注入流程
经实地反查本机 `cmfa.apk` (`v2.11.37.Meta`) 的 `AndroidManifest.xml` 与 DEX Room DDL，确认真实数据结构如下：
- **包名**：`com.github.metacubex.clash.meta`
- **数据库目录**：`/data/data/com.github.metacubex.clash.meta/databases/profiles`（含 `profiles`、`profiles-wal`、`profiles-shm`）
- **配置目录**：`/data/data/com.github.metacubex.clash.meta/files/imported/<uuid>/config.yaml`
- **实勘表结构**：
  - `imported (uuid TEXT PRIMARY KEY, name TEXT, type TEXT, source TEXT, interval INTEGER, upload INTEGER, download INTEGER, total INTEGER, expire INTEGER, createdAt INTEGER, ageSecretKey TEXT)`
  - `selections (uuid TEXT, proxy TEXT, selected TEXT, PRIMARY KEY(uuid, proxy), FOREIGN KEY(uuid) REFERENCES imported(uuid) ON UPDATE CASCADE ON DELETE CASCADE)`
- **8 步原子化注入流水线（防坑铁律 #5）**：
  1. 确保已安装 `cmfa.apk` 并完成首次冷启动初始化目录，随后执行 `am force-stop com.github.metacubex.clash.meta`；
  2. 在 `0700` 临时目录中，通过 `RootShellPipe` 拷贝 `profiles`、`profiles-wal`、`profiles-shm` 到 `/data/local/tmp/nexus_cmfa/` 并 `adb pull` 至宿主；
  3. 宿主使用 `libsqlite3` 打开 `profiles`，**首先执行 `PRAGMA wal_checkpoint(TRUNCATE); PRAGMA journal_mode=DELETE;`**，确保 WAL 日志彻底合并并退出 WAL 模式；
  4. 在 SQLite 事务中 `INSERT OR REPLACE INTO imported (...)` 写入固定 `uuid`（`type='File'`）并写入 `selections (uuid, 'GLOBAL', '<targetNodeName>')`；同时更新 CMFA 激活配置指针（`service.xml` / `active_profile`）；
  5. 推送合并后的干净 `profiles` DB 及生成的 `config.yaml` 到设备对应路径，**强制删除设备端残留的 `profiles-wal` 与 `profiles-shm`**，读取 `/data/data/com.github.metacubex.clash.meta` 原属 `UID:GID` 执行 `chown -R`、`chmod 660` 与 `restorecon -R`；
  6. 授予免弹窗 VPN 权限与开机自启：
     ```sh
     appops set com.github.metacubex.clash.meta ACTIVATE_VPN allow
     settings put secure always_on_vpn_app com.github.metacubex.clash.meta
     settings put secure always_on_vpn_lockdown 0   # 开启 Kill-Switch 时设为 1
     ```
  7. 经已实勘的导出控制入口拉起服务：
     ```sh
     am start-activity -a com.github.metacubex.clash.meta.action.START_CLASH \
       -n com.github.metacubex.clash.meta/com.github.kr328.clash.ExternalControlActivity
     ```
  8. `defer` 立即安全擦除并删除宿主机 `0700` 暂存目录及设备端 `/data/local/tmp/nexus_cmfa/`，随后执行 **机内出口核验**（检查 `tun0` 接口存在、通过 HTTPS 探针验证出口 IP/国家/ASN 与预期一致，且测试 `ipv6` 不可达/不泄露）。

---

### 3.6 系统 CA 抓包注入架构（Android 13 vs Android 14–16）

```mermaid
flowchart TD
    A["输入抓包代理 CA 证书\n(Proxyman / Charles / Reqable / mitmproxy PEM/DER)"] --> B["宿主机 OpenSSL 规范化\n提取 subject_hash_old → 生成 {hash}.0 + PEM 摘要"]
    B --> C{"探测目标 AVD\nro.build.version.sdk"}
    C -- "API ≤ 33 (Android 13)" --> D["写入 Magisk 模块\n/data/adb/modules/nexus_ca_certs/\nsystem/etc/security/cacerts/{hash}.0\n(0644, u:object_r:system_file:s0)"]
    C -- "API ≥ 34 (Android 14–16)" --> E["部署 APEX Conscrypt 模块\n(AlwaysTrustUserCerts 机制)"]
    E --> E1["post-fs-data / service.sh：\n1. 在 tmpfs 合并原 /apex/com.android.conscrypt/cacerts + 注入证书\n2. bind-mount 覆写 APEX 信任目录\n3. nsenter 传播挂载至 zygote / zygote64 与运行中 App 命名空间"]
    D --> F["应用代理路由策略\n(http_proxy 10.0.2.2:{port} 或 Clash 规则联动)"]
    E1 --> F
    F --> G["机内 HTTPS 信任探针验证 + UI 常驻琥珀色 MITM CA ACTIVE 警示"]
```

- **一键干净回滚**：关闭抓包模式时，同时清除 `settings put global http_proxy :0`、移除 `nexus_ca_certs` 模块（或置 `remove` 标志）并在下次重启后验证证书已彻底撤销。

---

### 3.7 Mac ↔ Android 双向剪贴板同步架构（CJK 安全与隐私防线）

```mermaid
sequenceDiagram
    participant Mac as macOS NSPasteboard
    participant Filter as PrivacyFilter + Dedupe
    participant Sync as ClipboardSyncActor
    participant GRPC as EmulatorController gRPC
    participant Guest as Android Guest Clipboard

    Note over Mac,Guest: 方向 1：Mac → Android（焦点单播 / 指定目标）
    Mac->>Filter: changeCount 变更 (250ms 轮询)
    Filter->>Filter: 拦截 Concealed/Transient/1Password/Bitwarden/超过 256KB
    Filter->>Filter: 计算 UTF-8 SHA-256，若命中 350ms 回环抑制窗则丢弃
    Filter->>Sync: 通过校验的 UTF-8 文本
    Sync->>GRPC: setClipboard(ClipData(text: utf8String)) [仅发往当前焦点/钉选 AVD]
    GRPC->>Guest: 原子写入 Guest 主剪贴板

    Note over Mac,Guest: 方向 2：Android → Mac（长连接流推送）
    Guest->>GRPC: 用户在 Android 内复制内容
    GRPC-->>Sync: streamClipboard() 推送 ClipData(UTF-8)\n(官方 gRPC 自动滤除同客户端写入回声)
    Sync->>Filter: 记录 SHA-256 至回环抑制窗 (350ms)
    Sync->>Mac: NSPasteboard.clearContents() + setString(utf8, .string)
```

- **CJK 中文直输兜底桥 (`CJKFallbackInjector`, `P1`)**：
  - 当某些 Android 13/14 App 拦截剪贴板或模拟器 Qt 窗口焦点导致 `Cmd+V` 吞掉中文时，用户可通过快捷键（如 `Cmd+Shift+V`）或面板按钮触发「中文直输」，将 UTF-8 字符串 Base64 编码后通过 `ADBKeyboard` 广播（`ADB_INPUT_B64`）或轻量 `app_process` 注入器直接送入当前焦点输入框，彻底避开 `adb shell input text` 仅支持 ASCII 与 `service call clipboard` 多字节乱码缺陷。

---

## 4. 持久化存储与本地数据目录规范

所有运行时状态统一存放于宿主机非 Git 目录 **`~/Library/Application Support/NexusDroid/`**，严禁污染项目源码树或 `~/.android/avd/` 以外的共享目录：

```text
~/Library/Application Support/NexusDroid/
├── workspace.json                # 原子写入(.tmp-<UUID> + replaceItemAt)：纳管实例清单、保护标记、预设参数、
│                                 # 仅存 VPN 节点引用名（如 "🇰🇷 UR-KR-SKB-Seoul"），严禁存密码/服务器/UUID！
├── preferences.json              # 外观(System/Light/Dark)、语言(zh-Hans/en)、SDK/JBR/Clash 路径、内存预警阈值
├── identity-profiles/            # 可复用的设备改机模板 JSON（无任何敏感凭据）
├── ramdisks/                     # 隔离 Magisk Ramdisk 缓存：{orig_sha256}-magisk-{ver}.img + manifest.json
├── assets-cache/                 # 已校验 SHA-256 的模块与工具包缓存（或指向外部 staging 目录的只读引用）
├── journals/                     # 故障回滚日志（ramdisk 修补、CA 模块安装、AVD 变更的事务日志）
├── logs/                         # 按日轮转的结构化日志（经 SecretRedactor 强制脱敏）
└── tmp/                          # 权限 0700，仅用于 Clash YAML/SQLite 推送期间的瞬时暂存，defer 立即擦除删除
```

- **跨进程同步**：`nexus-droid` CLI/MCP 修改 `workspace.json` 或发起实例动作后，发送 `DistributedNotificationCenter` 通知（`dev.nexus.droid.reloadWorkspace` / `dev.nexus.droid.instanceStateChanged`），正在运行的 `Nexus Droid.app` 毫秒级增量刷新，与 `nexus-menu-bar` 的 IPC 模式保持一致。

---

## 5. 安全边界与威胁模型（红线设计）

### 5.1 信任域划分
1. **Zone A — macOS 可信宿主域**：`Nexus Droid.app`、`nexus-droid` CLI、macOS Keychain、`0700` 临时目录。
2. **Zone B — Localhost 受控回环通道 (`127.0.0.1`)**：gRPC（Bearer Token / JWT）、Console TCP（`0600` auth token）、ADB Server（`5037`）。严禁监听 `0.0.0.0`。
3. **Zone C — Guest Android 不可信/高权限域**：运行第三方 Android App、Magisk Root、MITM CA 与 TUN VPN。默认假定 Guest 内任意 App 可能试图探测模拟器、读取剪贴板或探测宿主机服务。
4. **Zone D — 外部网络与固定家宽代理链路**：宿主机 Clash Party 配置来源与远端住宅代理出口。

### 5.2 七大不可妥协安全边界

| 安全边界 | 威胁场景 | 强制架构控制措施 | 终审验证方式 |
|---|---|---|---|
| **SB-01：凭据零落盘与全局脱敏** | 代理认证凭据、订阅链接或敏感主机地址泄露到 Git、日志、报错弹窗或 MCP 输出 | ① 仅在内存构造临时 Clash YAML 并经 `0700` tmp 推送后在 `trap`/`defer` 中立即删除；② 实例元数据仅保存节点显示名；③ 自定义代理凭据不落盘到仓库或普通配置；④ `SecretRedactor` 全局拦截常见认证键与 URL 凭据字段；⑤ `.gitignore` + CI 密钥扫描 | 扫描仓库、`~/Library/Application Support/NexusDroid/` 与运行日志确认零代理凭据残留 |
| **SB-02：控制面仅回环 + 强鉴权** | 局域网其他设备或本机恶意进程未授权操控模拟器 | 所有模拟器强制附加 `-grpc-use-token`（绑定 localhost），读取 `0600` 的 `pid_<pid>_info.ini` 与 `~/.emulator_console_auth_token`；Guest Clash 强制 `allow-lan: false` | `lsof -i` 验证无 `*:8554` / `*:5554` 对外暴露，无 token 请求 gRPC 返回 `UNAUTHENTICATED` |
| **SB-03：存量 AVD 与 SDK 零污染** | 误删或误改 `Pixel_9_API_36_Daily`，或 Root 污染非 Root 实例 | `AVDProtectionGuard` 硬性拦截非纳管外部 AVD 的一切写操作；`RamdiskCacheManager` 强制维护 `ramdisk.img.orig` SHA-256 并使用 `-ramdisk` 隔离启动 | 对比测试前后 `Pixel_9_API_36_Daily` 与 `ramdisk.img.orig` 的 SHA-256 完全一致 |
| **SB-04：剪贴板隐私防火墙与防串号** | 1Password 密码或账号 A 验证码自动广播泄漏给账号 B 的安卓 App | 严格过滤 `ConcealedType` / `TransientType` / `AutoGeneratedType` 及主流密码管理器 UTI；多开默认仅**聚焦单播**，严禁默认全局广播 | 单元测试模拟带 `ConcealedType` 的剪贴板写入，断言推送调用次数 == 0 |
| **SB-05：高危能力显式门禁与常驻警示** | 忘记关闭 MITM 系统 CA 或误执行破坏性擦除 | Root 刷写、系统 CA 注入、解除外部保护、删除实例强制二次确认；MITM CA 激活期间卡片与顶栏常驻琥珀色 `MITM CA ACTIVE` 徽章 | UI 状态验收检查与 CLI `--confirm-dangerous` 显式标志检查 |
| **SB-06：零 Shell 注入与参数白名单** | 恶意 AVD 名称或节点名称触发命令注入 | 宿主进程全量走 `Process` argv 数组（禁用 `sh -c`）；AVD 名严格校验 `^[A-Za-z0-9_.-]{1,64}$`；设备端 `RootShellPipe` 路径与 SQLite 参数全部参数化绑定（绝不字符串拼接 SQL） | 针对含 `; rm -rf` / `'` / `$()` 的畸形输入编写专项注入防御单测 |
| **SB-07：第三方 Android 资产供应链校验** | 篡改或损坏的 APK/Magisk/模块包进入系统 | 内置清单元数据强校验 SHA-256；用户导入本地 APK 时展示包名、签名摘要与版本号；严禁将 `.apk`/`.img`/`.qcow2` 提交至 Git | 损坏哈希资产单测必须硬失败拒装；Git 仓库大文件与二进制检查 |

---

## 6. UI/UX 工程架构与打包分发规范（对齐 `nexus-menu-bar`）

### 6.1 SwiftUI + AppKit 混合架构
- **应用激活策略**：与 `nexus-menu-bar`（纯状态栏 `.accessory`）不同，`Nexus Droid` 是主桌面工作站，默认使用 `.regular`（常规 Dock 图标与 `Cmd+Tab` 切换）；当用户开启「后台驻留菜单栏」并关闭主窗口时，优雅切换至 `.accessory` 保留菜单栏控台，点击 Dock 或状态栏图标瞬时恢复主窗。
- **窗口与视觉组件复用**：
  - `WorkstationWindowController`（`NSWindow`）：`.fullSizeContentView` + `.unified` 透明标题栏 + `VisualEffectBackground(.underWindowBackground)`；
  - 完整移植并扩展 `nexus-menu-bar` 的设计基元：`LiquidGlassCard`、`NexusBadgePill`、`NexusActionButton`、`NexusIconButton`、`NexusChipToggle`、`NexusSegmentedControl`、`NexusSwitchStyle`；
  - 统一 `AppAppearanceMode` (`system`/`light`/`dark`) 与 `AppleInterfaceThemeChangedNotification` 监听；
  - **窗口平铺引擎 (`WindowTiler` + `NexusDroidService.tileWindowsWithReport`)**：`WindowTiler` 先用 `CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements])` 按窗口 owner/名称匹配 `Android Emulator` 与 `qemu-system-aarch64` 并去重 PID；再用 `AXIsProcessTrusted()` 检查辅助功能 TCC 授权。**未授权时不移动任何窗口**，返回 `WindowTilingResult(tiledCount: 0, accessibilityGranted: false, warning: ...)`，由 GUI 卡片与 CLI `tile` 输出明确的系统设置引导；已授权时按 `ceil(sqrt(n))`（或用 `--columns` 指定）计算网格，通过 `NSAppleScript` 驱动 System Events 设置窗口位置（等价于脚本化 `osascript`），逐窗口收集错误并以 `warning` 返回，绝不崩溃。

### 6.2 打包、签名与发布流水线（对齐 `nexus-menu-bar/scripts/build-and-install.sh`）
- `scripts/generate-icon.py`：生成高分辨率 `assets/NexusDroid.icns`（呼应 Nexus 家族液态玻璃青绿几何标识）。
- `scripts/build-and-install.sh`：
  1. `swift build -c release --arch arm64` 构建 `NexusDroid` 与 `nexus-droid`；
  2. 组装 `dist/Nexus Droid.app`（`Contents/MacOS/NexusDroid`、`Contents/Resources/bin/nexus-droid`、`Contents/Resources/NexusDroid.icns`、规范 `Info.plist`，`CFBundleIdentifier = dev.nexus.droid`，`LSMinimumSystemVersion = 15.0`）；
  3. **inside-out 逐层签名**：内嵌 CLI（`dev.nexus.droid.cli`）→ 主 GUI 二进制（`dev.nexus.droid`）→ 外层 `.app`；默认允许 `"Nexus Local Development"` 或 ad-hoc `"-"`（无 Hardened Runtime），`--release-sign` 则强制非 ad-hoc 证书并附加 `--options runtime`，ad-hoc 会被 fail-closed 拒绝；每层均用 `codesign --verify --strict --verbose=2` 独立验证（不再使用废弃的深层签名捷径）；
  4. 原子化替换 `/Applications/Nexus Droid.app` 并原子软链 `~/.local/bin/nexus-droid`。
- `.github/workflows/ci.yml`（仓库当前唯一 CI 工作流）：`push` / `pull_request` 运行全新克隆导出编译 + `swift test` + 密钥/二进制红线扫描 + `--no-install` 打包/签名 dry-run；导出树通过 `NEXUS_GIT_COMMIT="${GITHUB_SHA}"` 写入真实 `git_commit` 并断言 `PROVENANCE.json` 绝不为 `"uncommitted"`；有开发证书时验证 `--release-sign` 的 `hardened_runtime == true` 与 `flags=0x10000(runtime)`，无证书时验证 ad-hoc `--release-sign` 必须非零退出。仓库当前**不含** Tag 自动发布工作流，`.zip` / `.dmg` / 独立 CLI `.tar.gz` 发布产物属于后续里程碑（发布前须经独立冷峻终审官 `PASS` 门禁）。

---

## 7. 关键架构决策记录 (ADR)

| ADR | 决策主题 | 最终选型 | 放弃方案与核心权衡 |
|---|---|---|---|
| **ADR-001** | 桌面客户端技术栈 | **纯 Swift 6 + SwiftUI + AppKit (SPM)** | 放弃 Electron/Tauri：与 `nexus-menu-bar` 保持同一技术家族与 Tahoe Liquid Glass 原生质感，空闲内存 < 120 MB（把宝贵统一内存留给 AVD 而不是 Chromium），零跨语言桥接复杂度。 |
| **ADR-002** | 模拟器控制通道 | **三栖融合：`grpc-swift-2` + Console TCP + ADB** | 放弃纯 ADB：gRPC 原生提供 `streamClipboard`、毫秒级 `setGps`、`SnapshotService` 与防僵死 `heartbeat`；放弃纯 gRPC：实勘确认弱网限速 (`network speed/delay`) 仅在 Console TCP 存在，且兼容未开 gRPC 的外部 AVD。 |
| **ADR-003** | Root Ramdisk 隔离 | **版本化 Ramdisk 缓存 + `emulator -ramdisk <file>`** | 放弃原地覆盖 `$SDK/.../ramdisk.img`：官方模拟器原生支持 `-ramdisk`，隔离缓存既彻底保护原始系统镜像与非 Root 实例，又让多台同版本 Root 实例共享一次修补结果。 |
| **ADR-004** | 实例级固定家宽方案 | **Guest 端 Clash Meta TUN Always-on VPN + IP DoH** | 放弃宿主 `-http-proxy`：`-http-proxy` 无法接管 UDP/QUIC/非 HTTP 代理感知应用（GMS/Play Store/YouTube 频出异常）且难防 DNS 泄露；Guest 端 CMFA TUN + IP-based DoH 经实测完美隔离多实例出口与宿主 Fake-IP。 |
| **ADR-005** | 系统 CA 抓包注入 | **按 API 分支：API ≤ 33 Magisk `/system` 挂载；API ≥ 34 Conscrypt `nsenter`** | 放弃单一 `/system/etc/security/cacerts` 方案：Android 14+ 迁移至只读签名 APEX `com.android.conscrypt` 且存在 Zygote 挂载命名空间隔离，必须按 API 分支才能跨 Android 13–16 稳定生效。 |
| **ADR-006** | SwiftPM 外部依赖克制 | **仅引入 `grpc-swift-2` 套件 + `Yams`（隔离在底层子 Target）** | 放弃手写 HTTP/2 + Protobuf 帧解析（维护成本高且易违背流控/重连细节）；同时限制依赖仅在 `Transport`/`Provisioning` 层出现，保持 `SDK`/`UI` 层轻快可测，SQLite 直接复用 macOS 系统 `libsqlite3`。 |

---

## 8. 自动化测试矩阵与终审官验收契约

### 8.1 五层验证金字塔
1. **L1 单元测试（CI 必跑，< 5 秒）**：`ConfigINIParser`（拒绝 `3072M`、接受 `3072`）、Luhn IMEI 生成与校验、MAC/Android ID 生成、端口分配与冲突避让、`ClipboardPrivacyFilter`（拦截密码管理器 UTI）与回环去重、`SecretRedactor`、`AVDProtectionGuard`、参数注入拦截。
2. **L2 真实格式契约测试（CI 必跑）**：脱敏后的 `vm_profiles_backup.json` 样本解析、含多层 `dialer-proxy` 与策略组的 Clash YAML 递归解析与防 Fake-IP DoH 模板校验、用真实 `libsqlite3` 创建 WAL 模式 `profiles` 数据库（完全采用实勘 CMFA DDL）验证 `wal_checkpoint(TRUNCATE)` + `journal_mode=DELETE` + `imported`/`selections` 事务注入。
3. **L3 Mock 传输层集成测试（CI 必跑）**：Mock `ADBTransport` / `EmulatorGRPCTransport` / `ConsoleTransport`，端到端测试完整创建→Root→改机→VPN 绑定→失败回滚→取消清理的状态机正确性。
4. **L4 宿主实机 Dogfooding 验收（M1/M2/M3 发版必跑）**：在真实 Apple Silicon Mac 上通过 `Nexus Droid.app` 与 `nexus-droid` CLI 完整驱动 `AVD_KR_Seoul` 与 `AVD_UK_Bristol`，实测内存、Root、出口 IP、DNS/IPv6 防漏、中英文剪贴板、Play Store/Gmail/YouTube 与抓包 HTTPS 解密。
5. **L5 独立冷峻终审官只读放行（`audit-report` + `html_render`）**：由常驻终审会话执行独立白盒 Diff 审计、黑盒实机抽检、UIOS 视觉核验与红线否决检查，出具统一 `audit-report.v1` 报告，仅获得明确 `PASS` 方可合并主干、打 Tag 或覆盖安装 `/Applications/Nexus Droid.app`。

### 8.2 终审官 P0 一票否决红线清单
- ❌ **红线 1**：`Pixel_9_API_36_Daily` 或 SDK 原始 `ramdisk.img.orig` 发生任何未授权字节变更。
- ❌ **红线 2**：Git 工作区、提交历史、应用持久化 JSON 或脱敏日志中出现任何代理密码、UUID、订阅链接、真实敏感节点凭据或大体积 `.apk`/`.img`/`.qcow2`。
- ❌ **红线 3**：`config.ini` 写入带 `M` 后缀的 `hw.ramSize`，或实机 `/proc/meminfo` 未达到设定内存。
- ❌ **红线 4**：生成的 Clash 配置缺少纯 IP DoH `proxy-server-nameserver`、`ipv6: false` 或未清理设备端 `-wal`/`-shm`。
- ❌ **红线 5**：任意 ADB Root 多命令调用仍使用不安全的 `adb shell su -c "cmd1; cmd2"`，或宿主命令执行使用 `sh -c` 字符串拼接。
- ❌ **红线 6**：剪贴板同步未拦截 `ConcealedType` / 密码管理器内容，或在多开场景下默认向所有实例广播剪贴板。
- ❌ **红线 7**：仅凭单元测试宣称集成成功，未在真实 macOS 与真实 AVD 上完成端到端实机验证。

---

## 9. v0.1.0 MVP 实装架构对齐说明（Zero-Dependency Swift 6 实现基线）

为实现秒级离线构建、零外部 SwiftPM 供应链风险与极简桌面内存占用，v0.1.0 MVP 采用 **零外部依赖纯 Swift 6 + macOS 系统框架** 实现上述所有核心架构能力与安全红线：

| 架构能力 | v0.1.0 实际落盘模块 | 工程说明 |
|---|---|---|
| **SPM Target 结构** | `NexusDroidCore` · `NexusDroidApp` · `NexusDroidCLI` · `NexusDroidCoreTests` | 将 SDK、Transport、Provisioning、Clipboard、MCP 聚合在无 UI 依赖的 `NexusDroidCore` 库，供 App 与 CLI 100% 同源复用。 |
| **gRPC 控制面** | `EmulatorGRPCClipCodec` + `AVDManager.checkGRPCHeartbeat`（HTTP/2 `h2c` + Bearer Token + 纯 Swift Protobuf 编解码） | 无需引入重型 `grpc-swift-2` 依赖，直接原生驱动 `EmulatorController` 的 `setClipboard`/`getClipboard`/`getStatus`（`booted`、`heartbeat`、`ramSizeBytes`）。 |
| **Clash YAML 解析与生成** | `ClashNetworkEngine`（纯 Swift 块/流式 YAML 解析器 + 节点注册表 + 强红线校验） | 无需外部 `Yams` 依赖；支持宿主机配置 + 预置配置注册表，强制校验 `ipv6: false`、`allow-lan: false` 与 IP DoH `proxy-server-nameserver`。 |
| **崩溃自愈与端口锁** | `RollbackJournal` + `PortAllocator` + `ProtectedAVDGuard` + `ProtectedAssetBaseline` | 持久化事务日志与启动自动恢复 + SHA-256 强制校验；跨进程文件锁防端口竞态；全写路径统一门禁保护外部受保护 AVD。 |
| **统一装配流水线 & MCP** | `ProvisioningPipelineActor` + `MCPServerHandler` (`nexus-droid mcp`) | 阶段化编排 `创建→冷启→内存/心跳核验→隔离Root→改机回读→固定家宽/防漏核验→剪贴板冒烟`，并原生暴露 stdio JSON-RPC 2.0 MCP 服务。 |
| **宿主物理内存遥测** | `AVDManager`（`libproc` `proc_pid_rusage` `ri_phys_footprint` + `ps` 兼容回退） | 精确采集 Apple Silicon 真实物理内存占用与 65% 宿主内存预算预警。 |

---

## 10. v1.1 / v2.0 升级专项系统架构（6 大核心子系统技术设计）

> **设计前提与实勘纠正**：
> 1. 保留 `v0.1.0` **零外部 SwiftPM 依赖** 的高编译效率与极简供应链优势，新增能力优先复用 macOS 系统库（`libcurl.4` 含 `nghttp2`、`libsqlite3`、`Network.framework`、`Security.framework`、`Darwin`/`kqueue`/`libproc`）；
> 2. **发现文件命名实勘纠正**：Android Emulator `36.6.11.0` 在 `$HOME/Library/Caches/TemporaryItems/avd/running/` 下实际写入的文件名为 **`pid_{pid}.ini`**（如 `pid_66531.ini`，内含 `avd.name`、`port.serial`、`port.adb`、`grpc.port`、`grpc.token`），解析器须同时兼容 `pid_{pid}.ini` 与 `pid_{pid}_info.ini` 且强制执行 PID 存活校验。

---

### 10.1 持久 HTTP/2 gRPC 控制面升级（消除 `/usr/bin/curl` 进程风暴）

#### 1. 传输方案对比与选型结论

| 备选方案 | 外部 SPM 依赖 | `h2c` 先验 HTTP/2 | 单次 `sendKey` 延迟 | 服务端流 (`streamClipboard`) | 架构结论 |
|---|---|---|---|---|---|
| 现状：每次调用 fork `/usr/bin/curl --http2-prior-knowledge` | 0 | 支持 | 35–80 ms（剪贴板轮询 ~80 次 fork/分） | 不适用 | ❌ 淘汰（仅作应急降级） |
| `grpc-swift-2` (`GRPCNIOTransport` + `SwiftProtobuf`) | ~25+ 间接包 | 支持 | < 2 ms | 原生 `AsyncSequence` | 🟡 备选（仅未来需 >60Hz 双向音视频流时引入独立 Target） |
| **macOS 系统 `libcurl` (`CURL_HTTP_VERSION_2_PRIOR_KNOWLEDGE`) 持久句柄池 + 现有零依赖 Protobuf 编解码** | **0**（仅 `.linkedLibrary("curl")`） | **原生支持**（本机实勘 `libcurl 8.14.1 + nghttp2 1.69.0`） | **< 2 ms**（复用同一长连接，0 fork） | **原生支持**（`CURLOPT_WRITEFUNCTION` 流式拆 5 字节 gRPC 帧） | ✅ **首选推荐方案** |

#### 2. `EmulatorGRPCClient` 持久连接池设计
- 新增无 UI 依赖组件 `EmulatorGRPCClient`（`actor`），按 `avdName` 维护单条持久 HTTP/2 `h2c` 连接上下文（连接 `127.0.0.1:{grpcPort}`，复用 `authorization: Bearer {grpc.token}` 头）；
- 扩展现有 `EmulatorGRPCClipCodec` 为统一 **`EmulatorGRPCWireCodec`**（纯 Swift 零依赖，按实勘 `emulator_controller.proto` / `snapshot_service.proto` 字段号编解码）：
  - `ClipData` (`1: string text`)
  - `KeyboardEvent` (`1: codeType`, `2: eventType`, `3: keyCode`, `4: key`, `5: text`)
  - `PhysicalModelValue` (`1: target`, `3: ParameterValue { repeated float data = 1; }`)
  - `GpsState` (`1: passiveUpdate`, `2: latitude`, `3: longitude`, `6: altitude`, `7: satellites`)
  - `Fingerprint` (`1: isTouching`, `2: touchId`)
  - `ImageFormat` (`1: format=PNG`, `2: width`, `3: height`) → `Image` (`5: bytes image`)
  - `VmRunState` (`1: state` — `RUNNING=0, PAUSED=3, SHUTDOWN=7`)
  - `SnapshotPackage` (`1: snapshot_id`)

#### 3. 原生控制栏 14 项全量动作传输路由表

| 控制动作 | 主通道（持久 HTTP/2 gRPC） | 精准降级通道（ADB / Console TCP） | 工程细节与防坑点 |
|---|---|---|---|
| **返回 / 主页 / 多任务** | `sendKey(eventType: keypress, key: "GoBack" \| "GoHome" \| "AppSwitch")` | `adb shell input keyevent 4 \| 3 \| 187` | Proto 已实勘支持 W3C Phone Keys，响应 < 5 ms |
| **电源（短按 / 长按）** | 短按：`sendKey(keypress, key: "Power")`；长按：`keydown("Power")` + 700ms + `keyup("Power")` | `adb shell input keyevent 26` / `--longpress 26` | 长按可靠调出系统关机/重启菜单 |
| **音量 `+` / `-`** | `sendKey(codeType: Evdev, eventType: keypress, keyCode: 115 \| 114)` | `adb shell input keyevent 24 \| 25` | 使用标准 Linux Evdev `KEY_VOLUMEUP=115` / `KEY_VOLUMEDOWN=114` |
| **屏幕旋转 `90°`** | `setPhysicalModel(target: ROTATION, data: [0, 0, deg])` | 同步执行 `settings put system accelerometer_rotation 0; settings put system user_rotation {0..3}` | 双写策略保证即使 App 锁定竖屏或忽略加速度计也立刻旋转 |
| **截屏** | `getScreenshot(ImageFormat(PNG))` | `adb exec-out screencap -p` | 内存直得 PNG `Data`，同时写入 `NSPasteboard`（`.png`）与指定目录 |
| **录屏 (MP4)** | — | `adb shell screenrecord --bit-rate 8000000 /sdcard/Movies/nd_rec_{ts}.mp4` | 停止时通过 `adb shell kill -INT {guestPid}` 发送 `SIGINT` 等待 1.5s 完整写出 MP4 `moov` 索引后再 `adb pull` 并清理机内临时文件，杜绝损坏视频 |
| **暂停 / 恢复 VM** | `setVmState(PAUSED \| RUNNING)` | Console TCP `avd pause` / `avd resume` | 对标 Parallels 瞬时冻结 CPU 而不丢失 RAM 状态 |
| **GPS 定位** | `setGps(passiveUpdate: false, lat, lon, ...)` | Console TCP `geo fix {lon} {lat}` | 必须设 `passiveUpdate=false` 防止被 Qt Location UI 以 1Hz 覆写 |
| **APK / XAPK 安装** | — | `adb install -r` / 解压 XAPK 后 `adb install-multiple -r` | 整条侧栏与实例行统一支持 `UTType.fileURL` 拖拽 |
| **ADB 终端** | — | `NSWorkspace` / AppleScript 打开首选终端并 `export ANDROID_SERIAL=emulator-{port}` | 支持配置 Terminal.app / Ghostty / iTerm2 |
| **快照管理** | `SnapshotService.{List\|Save\|Load\|Delete}Snapshots` | Console TCP `avd snapshot ...` | 支持读取缩略图预览 |
| **剪贴板 & 中文直输** | `setClipboard` / `streamClipboard` + `sendKey(Ctrl+V)` | `cmd clipboard` / `ADBKeyboard` (`ADB_INPUT_B64`) | 强制经 `ClipboardPrivacyFilter` 双向过滤 |
| **指纹 / 深浅色 / 摇一摇** | `sendFingerprint` / `setSensor` | `cmd uimode night yes\|no` | — |

---

### 10.2 每 PID 贴边伴随控制条 (`PerPIDCompanionRailManager`) 与窗口本体直接交互架构

#### 1. 本机实勘 QEMU/Qt `ToolWindow` 窗口几何与失效定位
对实跑的 Android Emulator `36.6.11.0`（内嵌 **`Qt 6.5.3` / `libQt6CoreAndroidEmu.6.5.3.dylib`**，进程 `bundle=nil`）执行 `CGWindowListCopyWindowInfo` 取证结果：

| 实例 / PID | 主显示窗 (`CGWindow`) | 故障右侧窄工具条 (`Qt ToolWindow`) | 精确几何关系 |
|---|---|---|---|
| `AVD_KR_Seoul` (`PID 66531`) | `WID=2571` · `Android Emulator - AVD_KR_Seoul:5554` · `360×828 @ (503, 165)` | `WID=2572` · `name=""` · **`54×506 @ (863, 193)`** | `tool.X == main.maxX` (`503+360=863`)，`tool.Y == main.minY + 28` |
| `AVD_UK_Bristol` (`PID 4218`) | `WID=2932` · `Android Emulator - AVD_UK_Bristol:5558` · `360×828 @ (100, 100)` | `WID=2933` · `name=""` · **`54×506 @ (460, 128)`** | `tool.X == main.maxX` (`100+360=460`)，`tool.Y == main.minY + 28` |

- **Qt 级不可修补结论**：官方 `emulator` 无隐藏 `ToolWindow` 的 CLI/INI 开关；Qt `6.5.3` `QCocoaWindow` 在无 Bundle ID 进程 + macOS 27.3 + `window.scale = -1.000000` 下的 `Qt::Tool` 点击吞噬与 `QtWebEngineProcess` 卡顿属上游框架缺陷。因此采用 **每 PID 独立原生 `.nonactivatingPanel` 原地覆盖替换**。

#### 2. `PerPIDCompanionRailManager` 多开独立贴边与智能 Z-Order 架构
- **一机一实例会话池**：维护 `[pid_t: EmulatorCompanionRailSession]`，随 `InstanceStateReconcilerActor` 发现运行中的 QEMU PID 自动创建、随 `kqueue NOTE_EXIT` 毫秒级销毁，确保多开 2–4 台模拟器各自拥有独立贴边条，点击 `AVD_KR_Seoul` 侧栏只控 `PID 66531`、点击 `AVD_UK_Bristol` 侧栏只控 `PID 4218`。
- **窗口识别与坐标转换铁律**：
  - 主显示窗判定：`ownerPID == pid` && `layer == 0` && `isOnscreen == true` && `(name.hasPrefix("Android Emulator - ") || (width >= 200 && height >= 300))`；
  - 故障 `Qt ToolWindow` 槽位判定：`ownerPID == pid` && `name.isEmpty` && `width in 40...72` && `height >= 300` && `abs(tool.minX - main.maxX) <= 12`；
  - **多屏坐标系防坑**：CoreGraphics（左上角原点）转 AppKit（左下角原点）**必须**以主屏幕 **`NSScreen.screens.first!.frame.height`** 为基准（严禁使用随焦点变化的 `NSScreen.main`！）：`appKitY = primaryHeight - cgRect.origin.y - cgRect.height`；
  - **原地覆盖替换几何（默认）**：`panelFrame = CGRect(x: toolRect.minX, y: appKitTop - panelHeight, width: max(54, toolRect.width), height: max(506, toolRect.height))`（屏幕右缘不足时自动贴附 `mainWindow.minX - 56`；「并排模式」贴附 `toolRect.maxX + 6`）。
- **不抢焦点与防遮挡 Z-Order 状态机**：
  - `EmulatorCompanionRailPanel`：`styleMask: [.borderless, .nonactivatingPanel]`、`canBecomeKey = false`（仅在打开 GPS/快照/中文输入 Popover 时临时允许 key）、`canBecomeMain = false`，点击按钮直接调用绑定 PID 的 `EmulatorGRPCClient` / `ADBController`，**绝不触发 `NSApp.activate` 抢走模拟器窗口焦点**；
  - **遮挡自动隐身**：通过 `CGWindowListCopyWindowInfo([.optionOnScreenAboveWindow], mainWindowID)` 判定目标模拟器窗口是否被其他进程的大窗口遮盖（或最小化/`isHidden`/位于非当前 Space）；
    - 当 `frontmostPID == pid`（该模拟器前台聚焦）：`panel.level = .floating`，`orderFront(nil)` 牢牢覆盖在 `ToolWindow` 之上；
    - 当该模拟器虽非前台但**未被遮挡**且可见（如双开并排办公）：保留可见贴边；一旦被其他应用窗口覆盖区域 ≥ 30%、最小化或隐藏，立即 `panel.orderOut(nil)` 避免漂浮遮挡无关软件；
- **双级追踪引擎（零 TCC 即可贴边，授 AX 升 60fps）**：
  - **Tier 0（零 TCC 可用）**：只要模拟器窗口在屏，利用公开 `CGWindowListCopyWindowInfo` 以 `150ms` 轻量节拍追踪各 PID 窗口 `bounds` 与遮挡状态（无需辅助功能权限即可完成精准贴边！）；
  - **Tier 1（`AXIsProcessTrusted() == true` 自动升级）**：为每个 QEMU PID 注册 `AXObserver`（监听 `kAXMovedNotification` / `kAXResizedNotification` / `kAXWindowMiniaturizedNotification` / `kAXWindowDeminiaturizedNotification`）实现 60fps 零延迟贴边同步。

#### 2. 现有右侧详情面板 6 处源码缺陷的定向修复设计
1. **统一状态派生与复合视图身份**：
   - 将 `InstanceDetailView` 与 `ToolkitTabView` 的 `.task(id: instance.name)` 改为 `.task(id: InstanceLoadKey(name: instance.name, state: instance.state))`，当 `stopped → running` 时自动拉取快照、已安装应用与 Logcat；
   - 给 `InstanceOverviewTab`、`IdentityTabView`、`NetworkTabView` 绑定 `.id(instance.name)` 或同步 `onChange(of: instance.metadata)`，彻底杜绝切换 AVD 时的 `@State` 脏值串台；
   - 将 `NetworkTabView` 中 `selectedThrottle` 的触发从 `.onChange(of: selectedThrottle)` 改为显式用户交互回调（Picker binding `set:` 仅在用户主动变更时调用 `setNetworkProfile`），根除切实例误发 ADB 命令。
2. **激活 `RootModulesTabView` 死复选框**：将 `checkedRecommendations` 与模块真实安装状态（检测 `/data/adb/modules/*`）及底部「安装/同步所选模块」按钮闭环打通。
3. **补齐忙态与停机态守卫**：`ToolkitTabView` 已安装应用按钮增加 `|| !isRunning || isBusy` 守卫；概览/网络/抓包按钮统一绑定 `viewModel.isBusy(instance.name)`。
4. **响应式窄窗防裁切**：`InstanceDetailView` 顶栏 6 标签包裹在 `ScrollView(.horizontal, showsIndicators: false)` 或自适应紧凑布局中，`instanceHeaderCard` 与 `snapshotBarCard` 窄于 `640pt` 时自动折行或折叠次级按钮到溢出菜单，并移除 `Menu` 标签上阻断悬停的 `.allowsHitTesting(false)`。

---

### 10.3 物理键盘透传、`Cmd+C/V/X/A/Z` 映射与中文输入法桥架构

#### 1. 硬件键盘基线 (`AVDConfigINI`)
- `AVDConfigINI.applying(_:)` 强制写入：
  ```ini
  hw.keyboard = yes
  hw.keyboard.charmap = qwerty2
  hw.keyboard.lid = yes
  ```
- 启动前检查受管实例 `config.ini`，若发现历史遗留的 `hw.keyboard = no`，在 UI 显示非侵入式修复徽章并支持 CLI `nexus-droid hardware repair-keyboard <avd>`（受保护外部 AVD 严禁自动改写）。

#### 2. `ForegroundEmulatorResolver` + `ShortcutBridgeEngine`（前台模拟器窗口直接默认生效）

- **多开前台 PID 实时路由 (`ForegroundEmulatorResolver`)**：监听 `NSWorkspace.didActivateApplicationNotification` / `didDeactivateApplicationNotification`，将 `frontmostApplication.processIdentifier` 实时映射至 `InstanceStateReconcilerActor` 中存活的 `(avdName, serial, grpcPort, grpcToken)`；多开场景下切换聚焦 `AVD_KR_Seoul` ↔ `AVD_UK_Bristol` 在 `< 5ms` 内完成目标切换，用户**无需切回 Nexus Droid 主控台**即可直接操作键盘、`Cmd+C/V/X/A/Z` 与中文直输。
- **默认启用与零重启热激活**：当 `AXIsProcessTrusted() == true` 时，`ShortcutBridgeEngine` 默认处于激活态；若尚未授权，用户在伴随条点击引导前往系统设置授权后，1 秒节拍探测权限就绪并自动启动 `CGEventTap` 与 `AXObserver`，无需重启 App。

#### 3. `Cmd+C/V/X/A/Z` 混合 UTF-8 粘贴管线与防误触守卫

```mermaid
sequenceDiagram
    participant User as 用户 (模拟器窗口聚焦)
    participant Tap as ShortcutBridgeEngine (CGEventTap)
    participant Filter as ClipboardPrivacyFilter
    participant GRPC as EmulatorGRPCClient (libcurl h2c)
    participant QEMU as Emulator Qt 窗口 (已验证 PID)

    User->>Tap: 按下 Cmd + V (keyCode=9, flags=Command)
    Tap->>Tap: 校验 frontmostPID ∈ runningEmulatorPIDs？
    alt 非模拟器前台 或 命中系统键 (Cmd+Q/W/H/M/Tab/Space)
        Tap-->>QEMU: 原样放行，零干预
    else 命中白名单编辑键 Cmd+C / X / A / Z
        Tap->>QEMU: 仅将修饰位 Command 改写为 Control (不改物理键码)
        Note over GRPC,QEMU: 若为 Cmd+C/X，streamClipboard 自动回传至 Mac 剪贴板
    else 命中 Cmd+V (智能 UTF-8/中文粘贴)
        Tap->>Tap: 吞掉原始 Cmd+V keyDown，进入异步粘贴管线
        Tap->>Filter: 读取 NSPasteboard.general 并执行对称隐私检查
        alt 命中密码管理器 / ConcealedType / 敏感凭据
            Filter-->>User: 阻断同步 + 显示轻提示 "敏感内容已拦截"
        else 安全 UTF-8 文本 (含中英文/Emoji/多行)
            Filter->>GRPC: setClipboard(ClipData(utf8)) (5ms 级持久 h2c)
            GRPC-->>Tap: HTTP/2 200 + grpc-status: 0 ACK
            Tap->>QEMU: 合成发送单次 Ctrl+V (postToPid: emuPID)
        end
    end
```

- **防卡键与容错机制**：
  - 监听 `kCGEventTapDisabledByTimeout` 与 `kCGEventTapDisabledByUserInput`，自动尝试 `CGEvent.tapEnable(tap:enable:true)` 并在连续超时时熔断回退至安全模式，绝不拖慢系统输入事件管线（`CGEventTap` 回调本身**严格非阻塞**：`Cmd+V` 回调立即返回 `nil` 吞掉事件并派发至高优 `Task` 完成 `setClipboard` + `CGEvent.postToPid`！）；
  - 仅在 `eventType == .keyDown` 触发混合粘贴，同步吞掉对应的 `Cmd+V` `.keyUp`（防止孤立 `v` 释放事件）；绝不修改 `flagsChanged` 事件，杜绝 `Ctrl`/`Cmd` 修饰键粘滞。
- **零 TCC 中文输入法直输桥 (`CJKQuickInputBar`)**：
  - 呼出轻量 `NSPanel` 输入条（原生支持 macOS 拼音/Rime/搜狗完整组字候选框）；用户提交后通过 `setClipboard(utf8)` + gRPC `sendKey(Ctrl+V)`（若目标输入框禁止粘贴，可切换 `ADBKeyboard` `ADB_INPUT_B64` 模式）提交纯 UTF-8 文本，并自动调用 `NSRunningApplication(processIdentifier: emuPID)?.activate()` 归还窗口焦点。

---

### 10.4 地区伪装与系统显示语言解耦架构

#### 1. 领域模型升级（消除 `city.defaultLocale` 强耦合）
```swift
public enum DisplayLocalePolicy: Codable, Equatable, Sendable {
    case englishUS                      // "en-US" (默认推荐)
    case chineseSimplified              // "zh-CN"
    case customOverride(String)         // 需显式 Opt-in，校验 BCP-47 格式 ^[a-z]{2,3}(-[A-Z][a-z]{3})?(-[A-Z]{2})?$

    public var bcp47Tag: String {
        switch self {
        case .englishUS: return "en-US"
        case .chineseSimplified: return "zh-CN"
        case .customOverride(let tag): return tag
        }
    }
}
```
- **核心代码修改边界（供主开发精准定位）**：
  1. `DroidModels.swift:725-733`：将 `CityGPSPreset.defaultLocale` 语义明确为 `suggestedRegionalLocale`（仅供高级手动覆写参考，不再作为默认系统语言）；在 `DeviceIdentity` 增加 `displayLocalePolicy: DisplayLocalePolicy = .englishUS`（向后兼容旧 JSON 解码：已有 `locale == "zh-CN"` 映射 `.chineseSimplified`，`"en-US"` 映射 `.englishUS`，其余保留 `.customOverride` 并提示用户是否切回 `en-US`）；
  2. `DeviceIdentityEngine.swift:289` (`generateRandomIdentity`)、`:332` (`alignIdentity(_:to:)`)、`:378` (`importMuMuBackup`)：**彻底移除用 `city.defaultLocale` 覆盖 `locale` 的逻辑**！`alignIdentity` 仅对齐 `timezone` 与 `region`（及对应城市的 GPS），完全保持用户的 `displayLocalePolicy` 不变；
  3. `DeviceIdentityEngine.swift:460,491,553`（持久化与实时生效脚本）：针对 Android 13–16 `LocaleService` 优先级陷阱，同时写入：
     ```sh
     resetprop -n persist.sys.locale "$LOCALE_TAG"
     settings put system system_locales "$LOCALE_TAG"
     am update-config --locale "$LOCALE_TAG" >/dev/null 2>&1 || true
     ```
  4. **既有实例无损纠正**：对已装配的 `AVD_KR_Seoul` 提供一键「恢复系统语言为 en-US / zh-CN（保留首尔时区与 GPS）」动作。

---

### 10.5 手动自定义代理与 Keychain 零明文融合架构

#### 1. 数据流与存储边界
```swift
public enum OutboundProxySource: Codable, Equatable, Sendable {
    case clashPartyNode(nodeName: String, fallbackNodeName: String?)
    case manualCustom(ManualProxyReference)
}

public struct ManualProxyReference: Codable, Equatable, Sendable {
    public let id: UUID
    public let displayLabel: String
    public let scheme: ManualProxyScheme    // .socks5 | .http | .https
    public let maskedEndpoint: String       // 仅保存脱敏展示，如 "socks5://•••:1080"
    public let udpEnabled: Bool
    public let tlsEnabled: Bool
    public let keychainAccount: String      // "manual-proxy:\(avdName):\(id.uuidString)"
}
```
- **`ManualProxyKeychainStore`（基于 `Security.framework`）**：
  - 使用 `kSecClassGenericPassword`、`kSecAttrService = "dev.nexus.droid.manual-proxy"`、`kSecAttrAccessible = kSecAttrAccessibleWhenUnlockedThisDeviceOnly`、`kSecAttrSynchronizable = kCFBooleanFalse`（禁止 iCloud 同步敏感代理凭据）；
  - 仅在 `provisionClashMetaVPN` 与连通性预检瞬间读取至内存结构 `ManualProxySecret`，推入设备后立即释放并擦除宿主 `0700` 暂存 YAML；
  - 实例删除或切回 Clash Party 模式时自动调用 `SecItemDelete` 清理孤立 Keychain 条目。
- **与 Clash Meta TUN 防漏框架融合 (`ClashNetworkEngine`)**：
  - `generateManualProxyConfigYAML(secret:)` 构造单节点 `proxies:` 条目（`type: socks5` 或 `type: http`、`tls: true/false`、`udp: secret.scheme == .socks5 ? secret.udpEnabled : false`），包裹在完全相同的安全外壳中（`mode: global`、`allow-lan: false`、`ipv6: false`、`dns.enhanced-mode: redir-host`、IP DoH `proxy-server-nameserver`、`rules: [MATCH,GLOBAL]`），**强制经过 `validateFixedIPConfigYAML` 校验**；
  - 当协议为 `HTTP`/`HTTPS` 时，显式禁用代理侧 `udp: false` 且保持 `MATCH,GLOBAL`（不添加 `DIRECT` 旁路规则），确保 UDP/DNS 不会绕过 TUN 裸奔泄露真实宿主 IP；
  - 扩展 `SecretRedactor` 增加正则拦截 `(?i)\b(?:socks5h?|https?)://[^/\s:@]+:[^/\s@]+@[^\s]+` 与 `host:port:user:pass` 格式，杜绝手输凭据出现在报错横幅、日志或 MCP 返回值中。

---

### 10.6 高可靠实时状态机与 4 信号事件驱动同步架构

#### 1. 7 态有限状态机 (`InstanceLifecycleState`)

```mermaid
stateDiagram-v2
    [*] --> stopped
    stopped --> starting : 启动命令 / 检测到新存活 PID
    starting --> booting : 发现 pid.ini 或 ADB offline
    booting --> running : gRPC booted=true 或 sys.boot_completed=1
    running --> unresponsive : gRPC 心跳停滞 ≥ 15s 且 ADB 无响应
    unresponsive --> running : 心跳恢复
    running --> stopping : 用户点击停止 / CLI stop
    booting --> stopping : 取消启动 / 停止
    unresponsive --> stopping : 强制重启 / 停止
    starting --> crashed : kqueue NOTE_EXIT (非零退出)
    booting --> crashed : kqueue NOTE_EXIT (非零退出)
    running --> stopped : kqueue NOTE_EXIT (正常退出=0)
    running --> crashed : kqueue NOTE_EXIT (异常退出/OOM/信号)
    stopping --> stopped : kqueue NOTE_EXIT 确认进程消亡
    crashed --> starting : 重新启动
    crashed --> stopped : 用户确认/清除告警
```

> **正交所有权模型**：`protectionState`（`managed` / `externalProtected` / `externalUnlocked`）与运行态严格正交。`externalProtected` 允许实时观测运行态、聚焦窗口与打开只读终端，同时硬门禁一切写入/Root/改机/删除操作，彻底解决“外部运行中实例显示异常或无状态”的割裂问题。

#### 2. `InstanceStateReconcilerActor` 四信号融合设计

```mermaid
flowchart LR
    S1["信号 1：kqueue EVFILT_PROC\nDispatchSource.makeProcessSource(.exit)\n(5ms 内核级进程退出回调)"] --> REC["InstanceStateReconcilerActor\n(单调 generation 序列化状态归并)"]
    S2["信号 2：avd/running 目录监听\nDispatchSource.makeFileSystemObjectSource\n(pid_{pid}.ini 增删 + kill(pid,0) + proc_pidpath 门禁)"] --> REC
    S3["信号 3：ADB 持久推送流\nNWConnection 127.0.0.1:5037\nhost:track-devices (0 fork, 瞬断防抖)"] --> REC
    S4["信号 4：自适应低频 Watchdog\n(仅运行态 3s libproc/gRPC 心跳 +\n15s/休眠唤醒全量对账)"] --> REC
    REC -->|"AsyncStream(WorkspaceSnapshot)\n(单调递增 generation 防乱序)"| VM["@MainActor DroidViewModel\n(自动清理退出实例全部瞬态缓存)"]
```

#### 3. 关键工程不变量（根治全部 6 处状态漂移缺陷）
1. **内核级退出感知 (`ProcessExitMonitor`)**：`startInstance` 必须保留 `launchDetached` 返回的 `pid_t` 并立即注册 `DispatchSource.makeProcessSource(identifier: pid, eventMask: [.exit])`；同时对外部启动发现的 `pid_{pid}.ini` 同样注册该监听器。触发 `.exit` 时毫秒级取消源（防 `kqueue` 描述符泄漏）、推进状态至 `stopped`/`crashed`、并原子清理该实例的 `egressByAVD`、`rootStatusByAVD`、`snapshotsByAVD`、`installedAppsByAVD`、`logcatByAVD` 与 `clipboardSyncTargetAVD`。
2. **强制 PID 存活与防复用门禁 (`LivePIDVerifier`)**：任何读取 `pid_{pid}.ini` 的路径（`PortAllocator`、`EmulatorGRPCClient`、`InstanceStateReconcilerActor`）必须同时通过：① `kill(pid, 0) == 0 || errno == EPERM`；② `proc_pidpath(pid)` 包含 `qemu-system` 或 `emulator`（防止 OS 复用了同一 PID 给无关进程）。死亡 `.ini` 自动忽略不占端口。
3. **ADB `host:track-devices` 持久流与防抖保护**：
   - 使用 `NWConnection` 长连接 `127.0.0.1:5037` 发送 `0012host:track-devices`，按 4 字节 ASCII 十六进制长度帧实时接收设备变化；解析 `emu avd name` 时严格过滤 `ERROR` 与 `KO:` 前缀；
   - **瞬断免疫不变量**：当 ADB 通道断开或单个设备瞬时丢失，但 `LivePIDVerifier` 仍确认对应 QEMU PID 存活时，绝不将状态降级为 `stopped`，且不清空 `egressByAVD` 或终止剪贴板同步，仅标记 `adbTransportDegraded = true` 并等待 3 秒重连自愈。
4. **幂等三阶段停机算法 (`stopInstance`)**：
   - 状态置为 `.stopping` → 阶段 1：若有在线 gRPC/ADB，发送 `setVmState(SHUTDOWN)` / `emu kill`（捕获 `device not found` 视为已停机不报错），等待 `kqueue .exit`（10s）→ 阶段 2：若 PID 仍活，发送 `SIGTERM` 等待 3s → 阶段 3：若仍未退，发送 `SIGKILL` 等待 2s → 核验 `kill(pid, 0) != 0` 后清理该 AVD 残留 `*.lock` 文件，状态收敛为 `.stopped` 并幂等返回成功。
5. **休眠唤醒与跨进程协同**：订阅 `NSWorkspace.didWakeNotification` 与 `DistributedNotificationCenter`（`dev.nexus.droid.instanceStateChanged`），唤醒或 CLI 变更后立即触发一次带单调 `generation` 编号的全量对账；ViewModel 丢弃任何 `snapshot.generation < currentGeneration` 的过时回调，彻底消灭并发竞态。

---

### 10.7 增量架构决策记录 (ADR-007 ~ ADR-011) 与新增终审红线

#### 增量 ADR 清单

| ADR | 决策主题 | 最终选型 | 核心权衡 |
|---|---|---|---|
| **ADR-007** | gRPC 持久传输层 | **macOS 系统 `libcurl` (`CURL_HTTP_VERSION_2_PRIOR_KNOWLEDGE`) + 现有零依赖 Protobuf 编解码** | 相比每次 fork `/usr/bin/curl` 消除 ~80 次/分进程创建并压低 `sendKey` 延迟至 `< 2ms`；相比引入 `grpc-swift-2` 保持 0 外部 SPM 依赖与秒级编译。 |
| **ADR-008** | 替代 QEMU Qt 右侧工具条 | **原生 AppKit `.nonactivatingPanel` 停靠/悬浮控制栏（全量走 gRPC + ADB）** | 彻底绕开 Qt `ToolWindow` 在 macOS Apple Silicon 的点击失效与 `QtWebEngineProcess` 卡死问题；具备 AX 磁吸与零 TCC 悬浮双模式降级。 |
| **ADR-009** | `Cmd+C/V/X/A/Z` 与中文输入法策略 | **三层方案：`hw.keyboard=yes` + 显式授权 PID 白名单 `CGEventTap`（`Cmd+V` 先 gRPC 剪贴板再 `Ctrl+V`）+ 零 TCC `CJKQuickInputBar`** | 避免向非模拟器应用泄露钩子、严禁劫持 macOS 系统快捷键，且通过原生输入框桥完美规避 QEMU `evdev` 不支持中文键码的底层限制。 |
| **ADR-010** | 地区伪装与系统语言解耦 | **`GeoAlignmentPolicy` ⊥ `DisplayLocalePolicy`（默认 `en-US`，可选 `zh-CN`，其他语言显式覆写）** | 根除韩国/日本节点把系统 UI 变成不可读小语种的痛点，兼顾海外账号低风控与人工可操作性，并双写 `persist.sys.locale` + `system_locales` 适配 Android 13–16。 |
| **ADR-011** | 手动代理与状态机同步 | **手动代理统一进 Clash Meta TUN + macOS Keychain 零明文；状态同步升级为 `kqueue` + `pid.ini` + ADB `track-devices` + Watchdog 四信号事件机** | 手动代理天然继承防 DNS/IPv6 泄露红线且零凭据落盘；事件驱动状态机将退出感知从 4s 缩短至 < 500ms 并消除僵尸/瞬断漂移。 |

#### 新增终审官 P0 一票否决红线（延续 8.2 节）
- ❌ **红线 8（系统语言越权篡改）**：绑定首尔/东京等非英语/中文地区节点或执行城市对齐时，未经用户显式选择 `.customOverride`，自动将系统 `locale` / `system_locales` 改为 `ko-KR`/`ja-JP` 等小语种。
- ❌ **红线 9（物理键盘缺失或系统快捷键劫持）**：新建受管 AVD 仍写入 `hw.keyboard=no`；或 `CGEventTap` 在非模拟器前台进程触发、或拦截 `Cmd+Q/W/H/M/Tab/Space` 等系统快捷键、或在未授辅助功能权限时崩溃。
- ❌ **红线 10（手动代理凭据落盘或旁路泄露）**：手动输入的代理 IP/用户名/密码以明文出现在 `workspace.json`、日志、报错提示、MCP 返回或 Git 中；或手输代理绕过 Clash Meta TUN 直接退化为不防漏的裸 HTTP 代理。
- ❌ **红线 11（状态机鬼影/僵尸与误清状态）**：外部关闭模拟器后 > 1 秒仍显示 `running` 或残留已退出实例的 Root/应用/出口状态；或 `pid_*.ini` 未做 `kill(pid, 0)` + `proc_pidpath` 校验导致端口耗尽或误报在线；或单次 ADB 抖动误停剪贴板同步。
- ❌ **红线 12（侧栏控制面回归进程风暴或损坏媒体）**：持续轮询/高频侧栏按键仍高频 fork `/usr/bin/curl`；或录屏停止采用 `SIGKILL` 导致拉取的 MP4 损坏无法播放。

---

### 10.8 Nexus Paste (原 NemessixPaste 0.3.x) ↔ Nexus Droid 跨产品剪贴板互通协议 (`Interop v1`)

为打通同家族两大桌面工具（**NemessixPaste → Nexus Paste** 与 **Nexus Droid**），定义轻量、零网络暴露、向后兼容更名的双边契约：

#### 1. 架构协同全景

```mermaid
sequenceDiagram
    participant Paste as Nexus Paste (0.3.x)\nMacAppWindowManager + paste_profile.rs
    participant Bridge as Nexus Droid Interop Bridge\n(interop.sock [0600] / CLI 降级)
    participant Droid as NexusDroidCore\n(gRPC h2c + ADB Push + MediaScanner)
    participant AVD as Target Android Emulator\n(已校验 PID 映射至唯一 AVD)

    Note over Paste,AVD: 场景：用户在模拟器窗口内呼出 Nexus Paste 选中文本/图片/文件粘贴
    Paste->>Paste: 1. 捕获前台无 BundleID 进程 (合成 ID: unbundled.qemu-system-aarch64 + PID)
    Paste->>Paste: 2. paste_profile.rs 命中 TargetAppFamily::AndroidEmulator
    Paste->>Paste: 3. 立即收起 Shelf (hideSearchWindow) 并归还焦点至 targetPID
    alt 检测到 Nexus Droid interop.sock 在线
        Paste->>Bridge: 4. 发送 JSON Interop v1 投递请求 (targetPID, kind, payload/paths, explicitUserAction=true)
        Bridge->>Droid: 5. 校验 getpeereid 同 UID + 映射 targetPID → avdName/serial/grpcPort
        Droid->>AVD: 6a. Text: gRPC setClipboard(utf8) + sendKey(Ctrl+V)
        Droid->>AVD: 6b. Image: adb push /sdcard/Pictures/NexusPaste/ + MEDIA_SCANNER
        Droid->>AVD: 6c. File/APK: adb push /sdcard/Download/NexusPaste/ (APK 可选 install)
        Droid-->>Paste: 7. 返回 delivered / fallback JSON 回执 (零 Cmd+V 误触发)
    else Nexus Droid 未运行 (独立 Android Studio AVD 降级)
        Paste->>AVD: 写入 NSPasteboard (附来源标记) + 归还焦点 + 注入 Ctrl+V (非 Cmd+V!)
    end
```

#### 2. 共享 `NSPasteboard` 来源标记与双边防回环协议
- **统一 UTI 标记（平滑兼容更名 · 已由 NemessixPaste `v0.3.1+` / `c516fb09` 锁定上线）**：
  - Nexus Paste 出站标记：`com.destroyedteam.nemessixpaste` + `dev.nexus.paste.origin`；
  - Nexus Droid 出站标记（Android → Mac 文本/截屏/文件）：`dev.nexus.droid.origin`（UTF-8 JSON：`{"avdName":"...","kind":"text|image|file","serial":"...","ts":...}`，**单条目负载严格 `<= 4096 bytes`**，支持多条目粘贴板；NemessixPaste 侧 `parseNexusDroidOrigin` 读取 `avdName` 与 `kind` 并忽略未知字段）。
- **双边防碰撞规则**：
  1. **Nexus Droid 侧**：保留 `ConcealedType` / 密码管理器 / 敏感凭据正则硬拦截；对携带 `com.destroyedteam.nemessixpaste` / `dev.nexus.paste.origin` 的非敏感条目允许同步（不被 `TransientType` 误杀）；自动忽略自身 `dev.nexus.droid.origin` 防回环；
  2. **Nexus Paste 侧**：读取到 `dev.nexus.droid.origin` 时正常入库并展示 `Nexus Droid · {avdName}` 来源徽章，绝不回推到源 AVD，且不因 `LazyFilePasteboardProvider` 触发重复采集。

#### 3. 本地互通桥接口规范 (`~/Library/Application Support/NexusDroid/interop.sock`，NemessixPaste `v0.3.1+` / `c516fb09` 已锁定线级契约)
- **目录与 Socket 权限硬要求**：
  - 父目录 `~/Library/Application Support/NexusDroid` **必须属主为当前用户、无组/其他写权限（`0700`）、无符号链接**；
  - Socket 路径必须为 `S_IFSOCK` 且权限 **`0600`**，服务端与客户端均在连接后强制校验 `getpeereid == geteuid()`（仅限本机同用户进程），绝不监听 TCP；
  - **CLI 降级入口**（客户端仅在 `ENOENT`/`ECONNREFUSED` 时触发，**5 秒超时**，无 shell 拼接；PR #48 已放行 `~/.local/bin/nexus-droid` 符号链接 `toRealPath()` 校验）：`nexus-droid interop-deliver --pid <emuPid> --stdin-json`。
- **线级帧格式与响应契约（`schema: "nexus.paste.interop.v1"`）**：
  - **请求帧**：单行 JSON + `\n`，客户端发送完毕后立即调用 **`shutdown(SHUT_WR)`**；精确字段名（核验自 `NexusDroidInterop.kt:78-89`）：`schema`、`requestId`、`sourceApp`（`"dev.nexus.paste"`）、`targetPid`（camelCase `Int64`）、`explicitUserTrigger`（`Bool`，为 `true`）、`kind`（`text|image|files|composite`）、可选 `text`（为 null 时省略）、`filePaths`（字符串数组，纯文本时为 `[]`）、`apkInstallPolicy`（默认 `"ask"`）、`clearGuestClipboardAfterSec`（默认 `0`）：
  ```json
  {
    "schema": "nexus.paste.interop.v1",
    "requestId": "uuid",
    "sourceApp": "dev.nexus.paste",
    "targetPid": 66531,
    "explicitUserTrigger": true,
    "kind": "text | image | files | composite",
    "text": "UTF-8 string (omitted when null)",
    "filePaths": [],
    "apkInstallPolicy": "ask",
    "clearGuestClipboardAfterSec": 0
  }
  ```
  - **响应帧（单行 JSON + `\n`）**：
    - `{"status":"delivered"}\n`：服务端已接管/完成投递，NemessixPaste 立即结束（**绝不补发 `Cmd+V` 或 `Ctrl+V`**）；
    - `{"status":"fallback"}\n`：服务端要求降级，NemessixPaste 写入原生剪贴板、轮询确认焦点后注入 **`Ctrl+V`**（绝不发 `Cmd+V`）。
  - **超时预算、大文件异步确认与 `Ctrl+V` 共存（实勘 `NexusDroidInterop.kt:40-42`）**：
    - 客户端 UDS 限制 `CONNECT_TIMEOUT = 500ms`、`READ_TIMEOUT = 8,000ms`、`MAX_RESPONSE_BYTES = 64 KiB`（CLI 降级 `5,000ms`）；
    - 纯文本与常规图片/小文件在 `< 1s` 内同步完成并返回 `{"status":"delivered"}\n`；
    - 大体积 `.zip` / 视频 / 多文件批次（`adb push` 耗时可能接近或超过 8 秒），UDS 服务端在完成 `targetPid`、文件存在性、路径安全与大小上限校验并入队后台传输后，须在 `< 500ms` 内返回 `{"status":"delivered","queued":true}\n`（并通过 macOS Toast 提示进度与最终落盘路径），避免客户端超时误触发 `Ctrl+V` 纯文本降级；
    - `MacShortcutBridge` 仅拦截 `Cmd+C/V/X/A/Z`，对 NemessixPaste 降级注入的 `Ctrl+V` 事件**严格原样透传、绝不二次拦截**。
- **安全校验铁律**：
  - 校验 `targetPid` 必须属于运行中的 `qemu-system` / `emulator` 且非 `externalProtected`（外部受保护 AVD 仅允许纯文本剪贴板，禁止未经授权的 APK 自动安装与磁盘写入）；
  - 所有推送至 `/sdcard/Pictures/NexusPaste/` 与 `/sdcard/Download/NexusPaste/` 的文件名严格剥离路径分隔符与 `..`（防路径穿越），单文件大小与总批次受显式上限保护；
  - `explicitUserTrigger == false` 时必须经过全量 `ClipboardPrivacyFilter` 阻断敏感凭据；`explicitUserTrigger == true` 时单次定向投递目标 PID 对应 AVD，严禁跨实例广播。

#### 4. 增量 ADR 与终审红线补充
- **ADR-012（跨产品互通解耦）**：采用同 UID 本地 Unix Socket (`interop.sock`) + `NSPasteboard` 双命名空间标记，而非直接耦合 JVM/Rust/Swift 运行时库，使 **Nexus Paste (Kotlin/Rust)** 与 **Nexus Droid (Swift 6)** 可独立发版、优雅降级且无缝过渡至 `Nexus Paste` 品牌更名。
- ❌ **红线 13（Nexus Paste 家族互通回归）**：在运行中的 Android Emulator (`qemu-system-aarch64`, `bundleIdentifier == nil`) 前台窗口呼出 Nexus Paste 执行粘贴后，若面板未自动收起、误粘贴到背后其他应用、触发 Mac↔Android 剪贴板死循环，或图片/文件投递存在路径穿越/越权安装受保护外部 AVD，一律判定不通过。

- ❌ **红线 14（目标模拟器窗口直控与实景取证缺失）**：仅在 Nexus Droid 主控台内实现控制按钮或仅截取主控台界面作为验收证据，未在运行中的真实 `qemu-system-aarch64` 模拟器窗口本体上验证每 PID 独立贴边覆盖控制条（移动/缩放/遮挡/不抢焦点）、以及多开按前台 QEMU PID 直接生效的物理键盘与 `Cmd+C/V/X/A/Z` 直通，一律判定不通过。
