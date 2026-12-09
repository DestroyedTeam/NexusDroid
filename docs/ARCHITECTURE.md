# Nexus Droid — 系统架构与工程设计规范 (ARCHITECTURE)

> **文档状态**: v1.0 Baseline（基于本机实勘 Android Emulator `36.6.11.0`、ADB `37.0.0`、CMFA `2.11.37` APK 源码元数据、`rootAVD` 脚本及同家族 [`nexus-menu-bar`](file:///Users/vincentadamnemessis/.t3/projects/nexus-menu-bar) 架构）  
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

