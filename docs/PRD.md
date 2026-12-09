# Nexus Droid — 产品需求文档 (PRD)

> **文档状态**: v1.0 Baseline（供主程开发与独立冷峻终审官直接使用）  
> **产品家族**: Nexus 原生 macOS 工具家族（`Nexus.app` · `Nexus Menu Bar.app` · `Nexus Memory System.app` · `Nexus Memory Migrate.app` · **`Nexus Droid.app`**）  
> **目标平台**: macOS 15+ SDK / Apple Silicon (`arm64`) 原生 Swift 6 + SwiftUI 桌面工作站 + Companion CLI (`nexus-droid`) + MCP Server  
> **核心定位**: 以 **Google 官方 Android Studio ARM64 AVD 引擎** 为唯一底层虚拟化基座，提供超越 **MuMuPlayer Pro** 与 **Genymotion Desktop** 的零臃肿、高稳定、高隔离、可编排原生安卓模拟器工作站。

---

## 1. 背景、痛点与产品愿景

### 1.1 起源与实证根因
在 Apple Silicon macOS 上长期运行多开安卓环境时，第三方商业模拟器（以 MuMuPlayer macOS 为代表）反复暴露出致命的稳定性瓶颈：
- 反复触发 **`错误码 22000（安卓设备进程无响应）`**，根因在于其封闭内核中的 `virtio-balloon` 动态内存回收缺陷、老旧 MoltenVK/WebView 渲染栈以及商业授权/宿主守护进程脆弱性；
- 第三方模拟器内置修改版镜像往往滞后于 Google Play Services (GMS) 与 WebView 生态，在真实 Google 登录、Gmail、YouTube 及现代风控场景下频繁异常。

前期工程实证已确认：**官方 Google ARM64 AVD (`google_apis_playstore;arm64-v8a`) + Apple HVF 硬件虚拟化 + Metal GPU + Magisk Root + Clash Meta 单节点固定家宽 VPN** 在 Apple Silicon Mac 上运行极其丝滑，原生兼容官方 Play Store、GMS、GSF、Gmail、YouTube 及真实 Google Sign-In。但官方 Android Studio Device Manager 存在明显产品断层：重度依赖完整 IDE、缺乏多开中控与资源预算看板、不支持按用途一键配机、没有 Root/LSPosed/系统 CA 抓包自动化、无法按实例绑定固定家宽节点，且 Mac ↔ Android 中文剪贴板与改机能力近乎空白。

### 1.2 产品愿景与五大核心信条
**Nexus Droid** 旨在填补「官方引擎的极致纯净稳定」与「专业多开/逆向/自动化工作站体验」之间的空白，遵循以下五条不可妥协的产品信条：

1. **官方零臃肿引擎 (Official Engine First)**：100% 驱动本机官方 Android SDK（`emulator`、`adb`、`avdmanager`、`sdkmanager`、官方 gRPC/Console 接口），零闭源内核驱动、零商业授权联网校验、零广告/遥测。
2. **实例级强隔离与零污染 (Strict Per-Instance Isolation)**：
   - Root 后的 `ramdisk` 按实例/镜像隔离加载（`emulator -ramdisk <path>`），绝不破坏 SDK 原始 `ramdisk.img.orig`，也不污染同系统镜像的非 Root 实例；
   - **既有未纳管 AVD 绝对保护红线**：对用户已有且未经纳管的原生 AVD（如 `Pixel_9_API_36_Daily`），默认标记为 `External (Protected)` 只读受保护状态，严禁自动修改配置、刷入 Root 或删除。
3. **凭据零落盘与仓库洁净 (Secret-Safe Hygiene)**：绝不将任何代理服务器认证凭据、订阅链接、真实节点明文或大体积 APK/IMG/QCOW2 二进制写入 Git 仓库、普通应用日志或可导出配置模板。
4. **Desktop ↔ CLI / MCP 严格功能对等 (Strict Parity)**：所有核心生命周期、改机、Root、家宽绑定、抓包、剪贴板与快照能力均由共享核心 `NexusDroidCore` 驱动，`Nexus Droid.app`、`nexus-droid` CLI 与 `nexus-droid mcp`（stdio JSON-RPC 2.0）保持 1:1 能力对等，原生服务人类用户与 AI Agent 编排。
5. **Nexus 家族原生视觉工艺 (Native Tahoe Liquid Glass)**：深度继承同家族 [`nexus-menu-bar`](file:///Users/vincentadamnemessis/.t3/projects/nexus-menu-bar) 的 Swift 6 / SwiftUI 原生架构与 macOS Tahoe Liquid Glass 视觉语言，并严格接入 **UI Quality OS (UIOS)** 设计与运行时验收闭环。

---

## 2. 深度竞品与底层生态调研

### 2.1 三大参照体系核心剖析

#### A. MuMuPlayer Pro (macOS Apple Silicon)
- **底层机制**：基于 Apple `Virtualization.framework` / `Hypervisor.framework` + `virtio-balloon` 动态内存气球回收，每实例映射独立 localhost ADB 端口（如 `5555`/`5557`）。
- **值得超越的产品亮点**：
  - 极低门槛的多开管理器（卡片列表、批量启停、窗口一键平铺、快捷克隆）；
  - 可视化「改机」面板（品牌/型号/工信部入网型号 MIIT/IMEI/手机号一键切换与随机生成，配置结构如 `vm_profiles_backup.json`）；
  - 拖拽安装 APK、共享文件夹、按键映射、原生帧率上限控制。
- **结构性短板与痛点**：
  - `virtio-balloon` 在 Apple Silicon 统一内存承压或多开场景下极易导致 guest `adbd`/系统进程僵死（`Error 22000`）；
  - 商业订阅制与本地授权守护进程强耦合，离线或网络策略变更时易触发校验阻断；
  - 闭源定制系统镜像更新慢（WebView/Play Services 滞后），不支持灵活升级 Android 13–16 官方镜像与现代 Magisk/Zygisk/LSPosed 生态；
  - 缺乏实例级固定家宽代理编排、防 DNS 泄露与 Android 14+ Conscrypt 系统 CA 自动化注入。

#### B. Genymotion Desktop (macOS Apple Silicon)
- **底层机制**：Apple Silicon 原生 `arm64-v8a` 虚拟化镜像（无需 x86 翻译层），配官方命令行工具 `gmtool`。
- **值得超越的产品亮点**：
  - 业界标杆级 **开发者右侧硬件模拟工具栏 (Widgets)**：GPS 坐标与 GPX 轨迹回放、电池/充电状态模拟、网络制式与弱网限速（Wi-Fi/5G/4G/3G/丢包/延迟）、多传感器、摄像头/媒体注入、指纹生物认证模拟；
  - 规范的 `gmtool` CLI（`list`/`create`/`start`/`stop`/`clone`/`delete`），适合 CI/自动化集成。
- **结构性短板与痛点**：
  - 默认镜像不含官方 GMS，需通过第三方 Open GApps 二次刷入并重启，账号风控与 Play Services 兼容性逊于 Google 官方 `google_apis_playstore` 镜像；
  - 商业许可昂贵（免费个人版限制重重且限制自动化/高级组件）；
  - 不提供 Magisk/Zygisk/LSPosed 现代模块化 Root 管理、不提供实例级 Clash Meta 固定家宽编排、不提供一键抓包 CA 注入与深度改机。

#### C. Android Studio AVD（官方基准能力实勘）
对本机实装的 **Android Emulator `36.6.11.0`** 与 **ADB `37.0.0`** 进行源码/Proto 级实地核验，确认其具备极强但被严重低估的底层能力：
- **官方 gRPC 控制面**（SDK 内置 `emulator_controller.proto`、`snapshot_service.proto`、`ui_controller_service.proto`）：
  - `EmulatorController` 原生暴露 `setClipboard` / `getClipboard` / `streamClipboard`（UTF-8 且内置同客户端防回环过滤）、`setGps` / `getGps`、`setBattery` / `getBattery`、`setSensor`、`sendFingerprint`、`sendKey` / `sendTouch` / `sendMouse`、`sendSms` / `setPhoneNumber`、`getStatus`（含精准 `booted` 与单调递增 `heartbeat` 心跳！）、`getScreenshot` / `streamScreenshot`、`streamLogcat`、`setVmState`；
  - `SnapshotService` 原生暴露 `ListSnapshots`、`SaveSnapshot`、`LoadSnapshot`、`DeleteSnapshot`、`GetScreenshot`（含快照缩略图）；
  - 通过 `-grpc <port> -grpc-use-token`（或 `-grpc-use-jwt`）安全鉴权，并在 `$HOME/Library/Caches/TemporaryItems/avd/running/pid_<pid>_info.ini` 自动写入发现信息；
- **官方 Console TCP 控制面**（`5554..5584` 偶数端口 + `~/.emulator_console_auth_token` 鉴权）：补齐 gRPC 未暴露的 **`network speed` / `network delay` / `gsm signal` 弱网与蜂窝模拟**，并兼容外部启动的存量 AVD；
- **官方独立启动参数 `-ramdisk <file>`**：允许为单个 Root 实例指定隔离的 Magisk patched ramdisk，彻底打破传统 `rootAVD` 覆盖全局系统镜像 `ramdisk.img` 的痛点；
- **已验证的官方坑点（必须内建免疫）**：
  1. `config.ini` 中 `hw.ramSize=3072` **严禁带 `M` 后缀**（带 `M` 会被模拟器静默忽略并回退到 ~2.4 GB）；
  2. `avdmanager`/`sdkmanager` 必须注入 `JAVA_HOME=/Applications/Android Studio.app/Contents/jbr/Contents/Home`，且 `avdmanager` 脚本在 macOS 上存在非致命 stderr 告警（第 173 行 `test: : integer expression expected`），命令执行器不可误判为失败；
  3. 仅靠模拟器自带 Qt 剪贴板共享或 `adb shell input text` / `service call clipboard` 在 Android 13+ 上极易丢失中文 UTF-8 字符，需采用 gRPC UTF-8 主通道 + 中文直输/IME 兜底通道的双层架构。

### 2.2 竞品 16 维能力对比矩阵

| 维度 | MuMuPlayer Pro (macOS) | Genymotion Desktop (macOS) | Android Studio AVD (原生) | **Nexus Droid (MVP)** | **Nexus Droid (V1 → Pro)** |
|---|---|---|---|---|---|
| **虚拟化与稳定性** | 闭源 `virtio-balloon`（易报 22000 僵死） | 原生 ARM64 较稳 | 官方 HVF + Metal（极稳） | 官方 HVF + Metal + **gRPC 心跳防僵死监测** | + OOM 预警、自愈重启与多开内存预算护栏 |
| **GMS / Play Store 真实度** | 改版内置（WebView 滞后） | 需刷 Open GApps | 官方 `google_apis_playstore` | **100% 官方 GMS / Play Store** | 全面支持 API 30–36 多版本按需下载 |
| **商业授权与隐私** | 付费订阅 + 联网校验 | 商业授权分级 | 免费开源 (Apache/GPL) | **完全本地零授权、零遥测** | 开源/本地签名 `.app` + DMG 分发 |
| **场景化一键创建** | 仅基础机型模板 | 按手机机型列表 | 繁琐手工向导 | **4 大按用途预设（轻量谷歌/抓包逆向/极简自动化/自定义）** | + 团队共享模板导入导出 |
| **设备指纹与改机** | GUI 改机（基础属性） | 仅硬件型号 | 无 | **真实机型库 + Luhn IMEI + `resetprop` + MuMu JSON 导入** | + Zygisk/LSPosed Java 层全栈 Hook |
| **Root / 模块生态** | 简单开关（无现代 Zygisk） | 传统 su（无 Magisk 生态） | 手工 `rootAVD` 极繁琐 | **非污染 `-ramdisk` 隔离 `rootAVD` + 自动 Shell `su`** | + Magisk/Zygisk/LSPosed (JingMatrix)/Shamiko/PIF/Frida 勾选管理 |
| **实例级固定家宽 VPN** | 无（仅全局宿主代理） | 无 | 仅基础 `-http-proxy`（不支持 UDP/防漏） | **Clash Party 解析 + 递归 `dialer-proxy` + CMFA Room 注入 + Always-on VPN + 防 Fake-IP DoH + 出口 IP 核验** | + 自动 Kill-Switch + 出口城市联动 GPS/时区/语言 + 备用节点一键热切 |
| **系统 CA 抓包注入** | 手工折腾 | 手工折腾 | 手工折腾 | 架构预留 + 预设配置 | **一键抓包模式（API 33 `/system` 挂载 + API 34–36 APEX Conscrypt `nsenter` + SSL Pinning 辅助）** |
| **Mac ↔ Android 双向剪贴板** | 基础支持（偶发失效） | 基础支持 | Qt 桥接（中文常断/无隐私过滤） | **gRPC UTF-8 双向流 + 隐私过滤（屏蔽密码管理器）+ 防回环 + 焦点隔离** | + 中文直输/IME 兜底通道（100% CJK 保障） |
| **硬件仿真 Widgets** | 基础定位/摇一摇 | **标杆级**（GPS/GPX/电量/弱网/传感/指纹） | 藏于深层 Extended Controls | GPS（含城市预设）+ 电量 + 截图 + ADB 终端 | 全面对齐 Genymotion（GPX、2G/3G/4G/5G 弱网、传感、录屏、指纹、应用管理、Logcat） |
| **多开编排与平铺** | 优秀 | 较弱 | 极弱 | 实时 RSS/CPU 看板 + 批量启停 | + 窗口自动网格平铺 + 克隆并重生成身份 + 多快照缩略图回滚 |
| **APK / XAPK / 文件传输** | 拖拽安装 + 共享目录 | 拖拽安装 | 仅基础拖拽 APK | 拖拽安装 APK / XAPK / Split-APK (`install-multiple`) | + 双向文件传输与共享目录同步 |
| **AI Agent / CLI 自动化** | 弱（仅基础 ADB） | `gmtool` CLI（无 MCP） | 分散多命令行工具 | **`nexus-droid` CLI (`--json`) 与核心引擎同源** | + **`nexus-droid mcp` (stdio JSON-RPC 2.0)** 全工具开放 |
| **存量 AVD 保护** | 不适用 | 不适用 | 混杂列表易误操作 | **受保护外部 AVD 隔离（绝不触碰 `Pixel_9_API_36_Daily`）** | 支持显式「纳管/解管」与无损快照备份 |
| **原生 macOS 体验** | Qt/Electron 感较重 | Qt 界面 | Java/IntelliJ 嵌套 | **纯 Swift 6 / SwiftUI Tahoe Liquid Glass + 中英双语 + 3 态深浅外观** | + 可选 Menu Bar 极速悬浮控台 + 完整无障碍支持 |
| **凭据与安全边界** | 封闭黑盒 | 常规本地文件 | 明文命令行参数易泄露 | **凭据零落盘/内存生成即推即删 + Keychain + 日志脱敏** | + 抓包高危常驻警示条 + 资产 SHA-256 校验 |

---

## 3. 目标用户画像与核心用户旅程

### 3.1 核心用户画像
1. **多账号与跨境业务运营者（核心首发场景）**：需要在单台 32 GB Apple Silicon Mac 上同时稳定运行 2–4 台轻量安卓实例（如韩国首尔、英国布里斯托、美国奥斯汀固定家宽），每台拥有完全独立的手机指纹、固定住宅出口 IP、对齐的时区/GPS/语言，丝滑使用官方 Play Store、Gmail 与 YouTube，且绝不能发生账号串 IP、串剪贴板或内存暴涨崩机。
2. **移动端安全研究员与逆向工程师**：需要快速拉起预装 Magisk + Zygisk + LSPosed (JingMatrix) + 系统级 MITM CA 证书 + Frida-server 的干净测试机，一键对接 Proxyman / Charles / Reqable / mitmproxy 抓包，支持快照秒级回滚环境，且随时明确知道系统 CA 的启用状态。
3. **移动端开发者与 AI Agent 自动化工程师**：需要极简低占用 Android 11/13 实例（支持无头 `-no-window`）、一键 Logcat / ADB Shell / 拖拽装包、通过 `nexus-droid` CLI 或 MCP Server 让 AI Agent 自主编排设备启停、装包、改定位、取截图与执行测试闭环。

### 3.2 关键端到端用户旅程（MVP 黄金路径）
1. **首次启动环境自检**：打开 `Nexus Droid.app` → 自动发现 Android SDK、JBR `JAVA_HOME`、`emulator`/`adb`/已安装系统镜像（`android-33` 与 `android-36`）→ 自动识别已有 `Pixel_9_API_36_Daily` 并打上 **`受保护外部设备`** 锁标（绝不修改）。
2. **按用途创建实例**：点击 `+ 新建设备` → 选择 **「轻量谷歌 / 多账号预设」**（默认 Android 13 API 33 `google_apis_playstore;arm64-v8a`、2 vCPU、3072 MB 纯整数内存、720×1600 @ 320dpi、关闭动画与虚拟摄像头）→ 选择机型模板或导入 `vm_profiles_backup.json` → 勾选 Magisk Root → 从本机 Clash Party 列表中选定唯一固定家宽节点（如 `🇰🇷 UR-KR-SKB-Seoul`）→ 勾选「自动对齐出口城市 GPS 与时区」。
3. **可视化自动化装配**：观察装配进度条依次完成：创建 AVD & 写入合规 `config.ini` → 准备隔离 Magisk Ramdisk → 冷启动并等待 gRPC `booted=true` → 授权 Shell `su` → 写入持久化 `resetprop` 改机脚本 → 安装 CMFA 并原子化注入单节点防 Fake-IP 配置 → 开启 Always-on VPN → 发起机内出口 IP 核验。
4. **日常并发工作流**：在主仪表盘并排看到 `AVD_KR_Seoul`（🇰🇷 绿色在线 · 3.x GB RSS）与 `AVD_UK_Bristol`（🇬🇧 绿色在线 · 3.x GB RSS）→ 一键窗口平铺 → 在 Mac 复制中文/英文内容并直接粘贴至当前聚焦的模拟器窗口 → 流畅登录真实 Google 账号、收发 Gmail、观看 YouTube。

---

## 4. 功能需求规格（FR-01 ~ FR-10）

> 优先级标注：`P0` = MVP 阻塞交付（含首轮 Dogfooding）；`P1` = V1.0 完整工作站；`P2` = Pro 进阶能力。

### FR-01：Android SDK 环境自检与存量 AVD 无损发现 (`P0`)
- **需求描述**：
  - 自动探测并允许配置 `ANDROID_HOME`（默认 `~/Library/Android/sdk`）与 `JAVA_HOME`（优先探测 `/Applications/Android Studio.app/Contents/jbr/Contents/Home`，兼容 Homebrew/系统 JDK 17+）。
  - 实时检测 `emulator`、`adb`、`avdmanager`、`sdkmanager` 版本、Apple HVF 可用性、磁盘余量与已安装 `arm64-v8a` 系统镜像清单。
  - 扫描 `~/.android/avd/*.ini` 列出全部本地 AVD，并将非 Nexus Droid 创建的存量实例标记为 **`External (Protected)`**：允许查看状态、启动/停止、打开 ADB 终端，但**默认锁定禁止 Root 刷写、改机覆盖、VPN 注入与删除**（仅当用户显式二次确认「解除保护并纳管」后方可变更）。
  - 兼容并屏蔽 `avdmanager` macOS 脚本第 173 行非致命 stderr 警告，按退出码与 stdout 精准解析。
- **验收标准**：
  - `nexus-droid doctor --json` 在本机返回 `sdkReady: true`、`jbrDetected: true`、列出 `android-33` 与 `android-36` 镜像，且 `Pixel_9_API_36_Daily` 标记为 `protectionState: "externalProtected"`，SHA-256 哈希在任何操作前后 100% 不变。

### FR-02：场景驱动创建向导（「按用途选配」）(`P0` 基础预设 / `P1` 完整镜像下载与自定义)
- **四大内置场景预设**：

| 预设名称 | 默认镜像 (`arm64-v8a`) | 硬件规格 | 系统与优化项 | 默认附加能力 |
|---|---|---|---|---|
| **轻量谷歌 / 多账号**（默认甜点） | `android-33;google_apis_playstore` | 2 vCPU · **3072 MB** · 8 GB Disk · 720×1600 @ 320dpi | GPU=`host` (Metal)、关闭开机与过渡动画、关闭前后虚拟摄像头 | 设备改机、可选 Magisk Root、固定家宽 VPN 绑定 |
| **抓包 / 逆向分析** | `android-33;google_apis_playstore` (API 33 `/system` CA 最简；支持选 API 34–36) | 2–4 vCPU · 3072–4096 MB · 10 GB Disk · 720×1600 @ 320dpi | GPU=`host`、关闭动画 | Magisk Root + Zygisk + LSPosed (JingMatrix) + 系统 CA 注入 + 宿主代理 `10.0.2.2:<port>` + 可选 Frida-server |
| **极简自动化 / 无头** | `android-30/33;google_apis` 或 `playstore` | 2 vCPU · 2048 MB · 6 GB Disk · 720×1280 @ 280dpi | 支持 `-no-window` 无头启动、关闭音频与摄像头 | 自动 ADB 就绪 + gRPC 启用 + 轻量快速快照 |
| **自定义高阶配置** | `sdkmanager` 可选 Android 11–16 (API 30–36)，支持 `google_apis_playstore` / `google_apis` / `default` | 自定义 vCPU (1–8)、RAM (纯整数 MB)、Disk (4–64 GB)、分辨率/DPI、FPS 上限 | GPU 模式 (`host`/`auto`/`swiftshader`/`swangle`)、音频/摄像头开关 | 全模块自由组合 |

- **硬性不变量**：
  - 生成或更新 `config.ini` 时，**`hw.ramSize` 必须写入纯整数兆字节（如 `hw.ramSize=3072`）**，严禁携带 `M`/`MB`/`G` 后缀，并在启动后通过 gRPC `getStatus().vmConfig.ramSizeBytes` 或 `adb shell cat /proc/meminfo` 自动反向校验实际内存达到预期（误差 ≤ 10%）。
  - 轻量预设默认自动下发动画关闭三件套（`window_animation_scale 0`、`transition_animation_scale 0`、`animator_duration_scale 0`）。

### FR-03：设备身份与改机系统（「超越 MuMu 改机」）(`P0` 基础改机与 MuMu 导入 / `P2` LSPosed Java 层全栈 Hook)
- **内置真实机型预设库**：Samsung Galaxy S23 Ultra (`SM-S9180` / `SM-S918B` / `SM-S918N`)、Samsung Galaxy S24 Ultra、Google Pixel 7 / 8 / 9、Redmi K60 Ultra (`23078RKD5C`)、Xiaomi 14、OnePlus 12，每款包含真实品牌、厂商、型号、MIIT/区域代号、合法 TAC 号段前缀与一致的 Build Fingerprint 组合。
- **一键合规生成器**：
  - **Luhn 合规 IMEI 生成器**：基于选定机型真实 8 位 TAC 前缀 + 6 位随机序列号 + 严格 Luhn 校验位（第 15 位），内置独立校验函数确保 100% 通过 Luhn 校验；
  - 支持自定义与随机生成：IMSI、ICCID、手机号、Brand、Manufacturer、Model、MIIT Model、Serial No、64-bit Hex `ANDROID_ID`、OUI 合规 Wi-Fi / Bluetooth MAC、Build Fingerprint、系统语言 (`persist.sys.locale`) 与时区 (`persist.sys.timezone`)。
- **MuMuPlayer 迁移导入与 Profile 导出**：
  - 无损解析 `/Users/vincentadamnemessis/Documents/MooPlayer/vm_profiles_backup.json`（按实勘字段 `vms.<key>.device.{brand,model,miit,imei,phoneNumber}` 与 `hardware.{cpuCount,memoryMB,resolution,dpi,maxFpsLimit,rootEnable}`）；
  - 支持导入/导出 Nexus Droid 标准设备身份 JSON（**严禁包含任何代理凭据或账号 token**）。
- **分层生效机制与诚实边界声明**：
  - **Layer 1（MVP 标配 · Native / Property 层）**：通过每实例独立的 Magisk `/data/adb/post-fs-data.d/90-nexus-identity.sh` 执行 `resetprop -n` 持久化伪装构建属性与基带标识，配合 `service.sh` 设置 `settings put secure android_id` 与时区/语言；
  - **Layer 2（Pro 扩展 · Java / ART 层）**：通过 Zygisk + LSPosed 模块读取 `/data/adb/nexus-droid/identity.json` 拦截 `TelephonyManager.getImei/getSubscriberId/getSimSerialNumber`、`WifiInfo.getMacAddress` 与 `Build.*` 反射读取；
  - **诚实能力提示**：UI 中明确提示「`resetprop` 可覆盖系统属性与常见风控；高强度 Play Integrity `MEETS_DEVICE_INTEGRITY` / 银行级 RASP 需搭配 Zygisk + PlayIntegrityFix + Shamiko；AVD 缺乏真实硬件 TEE Keybox，无法凭空伪造 `MEETS_STRONG_INTEGRITY`」。

### FR-04：Root / Magisk / Zygisk / LSPosed 模块生态 (`P0` 隔离 Root 与自动 `su` / `P1-P2` 模块勾选生态)
- **非污染 `rootAVD` 自动化（核心架构突破）**：
  - 首次对某系统镜像执行 Root 时，强制先校验/创建 `$SDK/system-images/.../ramdisk.img.orig` 不可变备份并记录 SHA-256；
  - 在隔离暂存流程中调用 `rootAVD`（API 34–36 自动附加 `FAKEBOOTIMG`）生成 Magisk patched ramdisk，将其缓存至 `~/Library/Application Support/NexusDroid/ramdisks/<sysimg-sha256>-magisk-<ver>.img`，并立即确保 SDK 原路径 `ramdisk.img` 与 `ramdisk.img.orig` 保持一致；
  - 所有 Root 实例启动时自动附加 `-ramdisk <cached-patched-ramdisk>`，实现：**同镜像下多台 Root 实例复用一次修补、非 Root 实例 100% 零污染**。
- **自动授权 Shell 永久 `su` 与健康检查**：
  - 装配完成自动授权 `com.android.shell` (UID 2000) 永久 `su` 权限，并以 **stdin 管道规范 (`adb shell su` stdin)** 执行 `id` 验证返回 `uid=0(root)`；严禁使用会被非 root shell 截断分号的 `adb shell su -c "cmd1; cmd2"`。
- **模块勾选管理器 (`P1`/`P2`)**：
  - 支持勾选安装、启用/禁用与状态检测：Magisk、Zygisk 开关、**LSPosed（JingMatrix / Vector 维护分支，兼容 Android 13–16）**、System CA / AlwaysTrustUserCerts、PlayIntegrityFix、Shamiko（启用 Shamiko 时自动提醒并联动关闭 Magisk `Enforce DenyList`）、Frida-server（按需启停并显示监听端口）。
  - 支持优先复用本地离线资产（如用户 staging 目录或本机缓存），所有下载/安装资产强制校验 SHA-256。

### FR-05：实例级固定家宽 VPN 自动化（Clash Meta / mihomo）(`P0` 核心链路 / `P1` 容灾切换与高级防漏)
- **宿主机 Clash Party 配置只读解析**：
  - 只读读取 `~/Library/Application Support/mihomo-party/work/config.yaml`（可自定义路径），提取所有节点与策略组元数据供用户在 UI/CLI 列表中选择（**界面仅展示节点名、国家/地区图标、协议类型，永不回显密码/UUID/敏感主机地址**）；
  - **递归依赖链解析（关键防坑）**：当目标家宽落地节点配置了 `dialer-proxy`（链式代理中转）时，自动递归解析其引用的前置中转节点或中转策略组；提供「中转健康策略」（优先采用实测稳定的中转分组，允许配置过滤已知易 EOF 断连的不稳定中转节点，并生成 `url-test` 健康探测中转组）。
- **单实例防 Fake-IP 极简配置生成**：
  - 每次下发时在内存中动态装配目标 AVD 专属的最小化 Clash Meta 配置：
    - `mode: global`、`ipv6: false`（杜绝 IPv6 旁路泄露）、`allow-lan: false`、`unified-delay: true`、`tcp-concurrent: true`；
    - **抗宿主 Clash Party Fake-IP 劫持 DNS 模板（强制铁律）**：`proxy-server-nameserver` **强制使用纯 IP 形态 DoH**（`https://223.5.5.5/dns-query`、`https://1.12.12.12/dns-query`），避免明文 UDP 53 被 Mac 宿主 Clash Party TUN 劫持为 `198.18.x.x` 导致无法拨号；`nameserver` 使用经隧道解析的远端 DoH（`https://1.1.1.1/dns-query`、`https://8.8.8.8/dns-query`）。
- **CMFA (`com.github.metacubex.clash.meta`) 事务级注入与无人值守拉起**：
  - 自动安装 CMFA ARM64 APK → `am force-stop com.github.metacubex.clash.meta` → 完整拉取 `profiles`、`profiles-wal`、`profiles-shm` → 宿主端执行 `PRAGMA wal_checkpoint(TRUNCATE); PRAGMA journal_mode=DELETE;` → 依据实勘 Room DDL 写入 `imported` 与 `selections`（锁定 `GLOBAL` 指向目标家宽节点）并推送 `files/imported/<uuid>/config.yaml` → 清理设备端残留 `-wal`/`-shm` 并修正包 UID `chown` + `chmod 660` + `restorecon -R` → 授予 `appops set com.github.metacubex.clash.meta ACTIVATE_VPN allow` → 写入 `settings put secure always_on_vpn_app com.github.metacubex.clash.meta`（可选 `always_on_vpn_lockdown 1` 防漏开关）→ 通过已实勘的 `ExternalControlActivity` (`com.github.metacubex.clash.meta.action.START_CLASH`) 静默拉起 VPN。
  - **临时凭据即推即毁**：宿主机临时目录（`0700`）中的 `config.yaml` 与暂存 DB 在 ADB 推送完成后于 `defer` 中立即安全删除。
- **实时出口核验与环境联动**：
  - 从 **AVD 内部** 发起轻量化出口探针，核验并展示当前出口 IP、国家/城市旗标、ASN 与延迟；
  - 若检测出口国家与绑定节点不符、VPN 断开或出现 IPv6/DNS 异常，仪表盘立即亮起红色/琥珀色告警胶囊；
  - 提供「一键对齐出口环境」：根据绑定的固定家宽城市（如 Seoul / Bristol / Austin）同步写入虚拟 GPS 坐标、时区（`Asia/Seoul` / `Europe/London` / `America/Chicago`）与系统语言。

### FR-06：一键系统 CA 抓包模式 (`P1` Android 13 / `P2` Android 14–16 Conscrypt & SSL Pinning)
- **宿主抓包工具自动发现**：预设 Proxyman (`9090`)、Charles (`8888`)、Reqable (`9000`)、mitmproxy (`8080`)、Burp Suite (`8080`) 及自定义 `10.0.2.2:<port>`，自动检测本机监听端口与常见 CA 证书路径。
- **证书自动规范化**：接收 `.pem` / `.crt` / `.cer` / `.der`，通过 `openssl x509 -subject_hash_old` 自动转换为 Android 系统信任库所需的 `<8-hex-hash>.0` 格式并计算指纹。
- **按 Android API 版本智能分流注入**：
  - **Android ≤ 13 (API 33)**：通过独立 Magisk Systemless 模块 `/data/adb/modules/nexus_ca_certs/system/etc/security/cacerts/<hash>.0` 注入（无需破坏只读系统分区，一键开启/卸载）；
  - **Android 14–16 (API 34–36)**：内置基于 `AlwaysTrustUserCerts` 原理的 Magisk APEX 注入模块，启动时合并 `/apex/com.android.conscrypt/cacerts` 到 tmpfs 并经 `nsenter` 传播挂载命名空间至 `zygote` / `zygote64` 及已启动进程，使所有 App 原生信任抓包 CA。
- **代理路由与 VPN 共存策略**：
  - 一键写入/撤销 `settings put global http_proxy 10.0.2.2:<port>`（关闭时恢复 `:0` 并清除残留属性）；
  - 当同一实例同时配置「固定家宽 VPN」与「本地抓包代理」时，明确向用户提供两种无冲突模式：① *暂停机内 VPN，直连宿主抓包代理（由宿主代理链向上游家宽）*；② *在机内 Clash 配置插入指向宿主 `10.0.2.2:<port>` 的转发规则*，杜绝静默断网。
- **显式安全警示**：只要实例存在激活的自定义系统 CA，卡片与详情页必须展示常驻琥珀色 `MITM CA ACTIVE` 徽章，防止测试后遗忘。

### FR-07：Mac ↔ Android 双向剪贴板同步（中文 UTF-8 零乱码保障）(`P0` 核心同步 / `P1` 中文直输兜底与高级路由)
- **双通道架构**：
  - **主通道（gRPC 实时双向流）**：Mac 端监听 `NSPasteboard.general.changeCount`（250ms 轻量轮询，无后台重负载）→ 推送 UTF-8 `ClipData` 至 `EmulatorController.setClipboard`；反向订阅 `EmulatorController.streamClipboard` 实时回写 Mac 剪贴板（利用官方 gRPC 同客户端防回环特性 + 本地 SHA-256 哈希去重与 350ms 抑制窗彻底消灭死循环）。
  - **中文 UTF-8 直输兜底通道 (`P1`)**：针对 Android 13+ 偶发后台剪贴板权限或 IME 吞字场景，在工具栏与快捷键提供「一键发送/粘贴中文文本」，支持经由轻量广播 IME（`ADBKeyboard`）或 `app_process` `IClipboard` 注入桥直接将 UTF-8 字符串可靠送入当前输入框。
- **隐私防火墙与多开防串号隔离（硬性安全需求）**：
  - **敏感内容强制拦截**：自动跳过带 `org.nspasteboard.ConcealedType`、`org.nspasteboard.TransientType`、`org.nspasteboard.AutoGeneratedType` 或密码管理器（1Password / Bitwarden / Apple Passwords）标记的剪贴板条目，且超过 256 KB 的超大内容不自动推送；
  - **默认焦点单播路由**：多开场景下，默认仅向 **当前聚焦或显式钉选的单一 AVD** 同步剪贴板（绝不默认广播到所有多账号设备，防止账号 A 的验证码/密码泄露给账号 B），同时支持逐实例一键开关。

### FR-08：实例生命周期、多开编排与开发者工具箱 (`P0` 核心启停监控 / `P1-P2` 完整工作站)
- **生命周期与多开编排**：
  - 启动（Fast Boot / Cold Boot / Headless 无头）、优雅关机（gRPC `SHUTDOWN` / Console `kill`）、强制终止、批量启动/批量停止；
  - **实时宿主遥测**：通过 macOS `libproc` (`proc_pid_rusage`) 与 gRPC `getStatus` 实时展示每实例宿主 RSS 内存、CPU 占用、运行时长、ADB 序列号（`emulator-5554`）、gRPC 端口与心跳健康状态；顶栏汇总所有 AVD 总内存占用并在逼近 Apple Silicon 统一内存安全阈值（如 > 65% 物理内存）时发出柔和预警；
  - **窗口一键平铺 (`P1`)**：支持并排双屏、2×2 四宫格、主副布局与「置顶全部设备窗口」；
  - **多快照管理 (`P1`)**：基于官方 `SnapshotService` 创建命名快照、展示快照缩略图、秒级回滚与删除；
  - **无损克隆与重塑身份 (`P2`)**：克隆现有 AVD 时可选「自动生成全新 IMEI / Android ID / MAC 与独立端口」，避免双胞胎指纹冲突。
- **开发者与虚拟硬件工具箱**：
  - 拖拽安装 `.apk`、`.xapk`、`.apkm` 与 Split-APK（自动解压并调用 `adb install-multiple`）(`P0`/`P1`)；
  - 虚拟 GPS 定位（城市预设 Seoul/Bristol/Austin + 手动经纬度 `P0`；GPX 轨迹回放 `P2`）；
  - 虚拟弱网与蜂窝模式（Wi-Fi / 5G / 4G / 3G / 2G / 延迟与速率限制，经 Console TCP 驱动）(`P1`)；
  - 电量/充电器/传感器/指纹认证模拟 (`P1`/`P2`)；
  - 一键截图（直接复制或存盘）、屏幕录制（MP4）、实时 Logcat 查看器（按级别/Tag/包名/关键词过滤）、一键打开预绑定 `ANDROID_SERIAL` 的 ADB 终端、已安装应用管理器（启动/强停/清数据/卸载）(`P0` 截图与终端 / `P1` 其余)。

### FR-09：Companion CLI (`nexus-droid`) 与 MCP Server 严格对等 (`P0` 核心 CLI / `P1` 全命令 + MCP)
- CLI 二进制内嵌于 `/Applications/Nexus Droid.app/Contents/Resources/bin/nexus-droid`，安装脚本自动原子化软链至 `~/.local/bin/nexus-droid`。
- **统一子命令矩阵**（全局 `--json` 机器可读输出与规范退出码；与 `Sources/NexusDroidCLI/main.swift` 的 `printHelp()` 逐项一致）：
  - `nexus-droid doctor`：SDK/JBR/HVF/镜像与存量保护状态自检
  - `nexus-droid list`：列出 AVD 实例与运行态
  - `nexus-droid create <name> [--preset lightweight-google|packet-capture|minimal-automation|custom] [--api <n>] [--cpu <n>] [--ram <MB>] [--width <px>] [--height <px>] [--dpi <n>] [--device-preset <id>] [--import-mumu <vmKey>] [--proxy-node <name>] [--city <name>] [--provision] [--prebuilt-clash <path>] [--no-root] [--rollback-on-failure]`
  - `nexus-droid start <name> [--cold] [--headless] [--proxy <host:port>] [--no-wait] [--no-isolated-ramdisk]` / `stop <name>` / `stop-all`
  - `nexus-droid clone <src> <dst>`
  - `nexus-droid delete <name> --confirm-dangerous`（`--yes` 为别名；受保护 AVD 始终拒绝）
  - `nexus-droid identity presets [--brand <brand>] [--region <region>] [--search <query>]` / `identity show <name>` / `identity generate-imei [--tac <prefix>]` / `identity import-mumu [--file <path>]` / `identity apply <name> [--preset <id>] [--import-mumu <vmKey>] [--imei <imei>]`
  - `nexus-droid root <name> --confirm-dangerous [--grant-shell] [--zygisk <on|off>] [--install-module <zip>] [--install-frida <bin>]` / `root <name> --inspect`（只读检查无需确认）
  - `nexus-droid proxy nodes [--residential-only]` / `proxy bind <name> --node <nodeName> [--fallback <nodeName>] [--prebuilt <yamlPath>] [--lockdown] [--align-gps]` / `proxy verify-egress <name>` / `proxy capture-on <name> [--host <ip>] [--port <n>]` / `proxy capture-off <name>` / `proxy install-ca <name> --cert <path> [--api <n>] --confirm-dangerous`
  - `nexus-droid clipboard push <name> <text|->`（`-` 从 stdin 读取）/ `clipboard pull <name>`
  - `nexus-droid gps set <name> (--city <seoul|bristol|austin|tokyo|singapore|london|newYork> | --lat <lat> --lon <lon>)`
  - `nexus-droid network set <name> <full|lte|hsdpa|umts|edge|gprs>`
  - `nexus-droid snapshot list <name>` / `snapshot save <name> <tag>` / `snapshot load <name> <tag>` / `snapshot delete <name> <tag>`
  - `nexus-droid apk install <name> <path...>` / `apk list <name>`
  - `nexus-droid screenshot <name> -o <out.png>`
  - `nexus-droid logcat <name> [--lines <n>] [--filter <tag>]`
  - `nexus-droid tile [--columns <n>]`
  - `nexus-droid protect lock|unlock <name> [--confirm-dangerous]`（`unlock` 必须显式确认）
  - `nexus-droid verify <name> [--expected-country KR|GB] [--cold-reboot] [--no-google] [--screenshots-dir <path>]`
  - `nexus-droid mcp`：标准 stdio JSON-RPC 2.0 MCP Server（`protocolVersion: 2024-11-05`），暴露设备查询、启停、装包、截图、剪贴板、GPS、出口核验与受控命令执行工具，并通过 `DistributedNotificationCenter` 实时同步状态至正在运行的 GUI。

### FR-10：首个真实 Dogfooding 里程碑（M1 验收门禁）(`P0`)
必须使用 **`Nexus Droid` 自身**（GUI + CLI 闭环，严禁手工绕过）在本机完成以下两台轻量 Android 13 家宽实例的端到端创建、装配与实机核验：
1. **`AVD_KR_Seoul`**：
   - 镜像：`system-images;android-33;google_apis_playstore;arm64-v8a`
   - 规格：`2 vCPU` · `hw.ramSize=3072`（机内 `/proc/meminfo` 核验 ~3 GB）· `720×1600 @ 320dpi` · Metal `host` GPU · 动画与摄像头关闭
   - Root：隔离 `-ramdisk` Magisk Root，Shell 永久 `su` 返回 `uid=0`
   - 身份：独立设备指纹 + 合法 Luhn IMEI（可从 MuMu 备份或模板导入）
   - 网络：绑定 Clash Party 中 `🇰🇷 UR-KR-SKB-Seoul` 固定家宽节点（单节点 Global + IP DoH `proxy-server-nameserver` + CMFA Always-on VPN），机内出口 IP 核验归属韩国 SKB、无 DNS/IPv6 泄露
   - 体验：双向中文/英文剪贴板正常，真实 Google Sign-In + Play Store + Gmail + YouTube 流畅可用。
2. **`AVD_UK_Bristol`**：
   - 同规格轻量 Android 13 配置，独立端口（`5556` / gRPC `8555`）、独立设备指纹与不同 Luhn IMEI、绑定 `🇬🇧 UR-UK-Three-Bristol` 固定家宽节点，机内出口 IP 核验归属英国且与 `AVD_KR_Seoul` 并发双开稳定运行（总 RSS 处于合理预算，无僵死/断连）。
3. **绝对保护核验**：既有 `Pixel_9_API_36_Daily` 的 `.ini`、`config.ini` 与 `android-36` 系统镜像 `ramdisk.img` 字节级零改动；`android-33` 原始 `ramdisk.img.orig` 完好保留。

---

## 5. UI/UX 信息架构与视觉设计规范（对齐 Nexus 家族 & UIOS）

### 5.1 视觉血统与设计令牌继承
Nexus Droid 完整继承 [`nexus-menu-bar`](file:///Users/vincentadamnemessis/.t3/projects/nexus-menu-bar/.ui-os/DESIGN.md) 的 **macOS Tahoe Liquid Glass (`liquid-glass`)** 视觉语言，保持整个 `Nexus` 本地应用家族高度一致的精致质感：
- **色彩体系**：
  - 家族主品牌青色：`brandPrimary` (`#0891B2`)、`brandPrimaryHover` (`#06B6D4`)、`brandDeepTeal` (`#0E7490`)、`brandAccentSurface` (`rgba(8, 145, 178, 0.14)`)；
  - Nexus Droid 领域辅助翠绿：`droidEmerald` (`#10B981`) 用于标识 Android 核心引擎与健康运行指示；
  - 语义状态色：`live` (`#22C55E` 运行中/VPN 已连通)、`offline` (`#94A3B8` 已停止)、`warning` (`#F59E0B` 启动中/MITM CA 已激活/内存预警)、`danger` (`#EF4444` 出口泄露/进程僵死/校验失败)；
  - 严格支持 **3 态外观自动跟随**（`System` / `Light` / `Dark`）、**High Contrast 高对比度描边增强**、**Reduce Transparency 降级实色背景** 与 **Reduce Motion 动效降级**。
- **材质与排版**：
  - 主窗背景采用 `NSVisualEffectView` (`.underWindowBackground` + `.behindWindow`)，核心卡片复用 `LiquidGlassCard`（`.regularMaterial` + 顶部微光渐变 + hairline 描边，圆角体系 `radiusPanel: 14` / `radiusCard: 10` / `radiusTile: 7` / `radiusPill: 999`）；
  - 字体采用原生 **SF Pro** + 自动 **PingFang SC** 中文回退；所有端口、RSS 内存、CPU%、延迟、分辨率、IMEI 与 ADB 序列号严格使用 `.monospaced` / `.monospacedDigit()` 防止数值跳动；
  - 完整中英双语 (`System` / `简体中文` / `English`) 响应式 `L10n`。

### 5.2 主工作站信息架构 (IA)

```
┌────────────────────────────────────────────────────────────────────────────────────────┐
│ [● ● ●]  Nexus Droid      [ 设备工作台 | 镜像与模块 | 抓包与网络 | 诊断与设置 ]       │
│          统一透明标题栏     [总内存 6.2/32 GB] [SDK 就绪] [剪贴板: KR_Seoul] [+ 新建]  │
├──────────────────────────────────────────────────────────┬─────────────────────────────┤
│  批量工具条: [全部启动] [窗口平铺 ▾] [全部停止]  [搜索]  │  右侧折叠检查器 (Inspector) │
│  筛选胶囊:   [全部(3)] [运行中(2)] [已纳管(2)] [外部(1)] │  [概览][改机][家宽][Root]  │
│                                                          │  [抓包][工具箱][快照][日志] │
│  ┌─────────────────────────┐ ┌─────────────────────────┐ │ ─────────────────────────── │
│  │ ● AVD_KR_Seoul    [运行]│ │ ● AVD_UK_Bristol  [运行]│ │  实例: AVD_KR_Seoul         │
│  │ Android 13 · API 33     │ │ Android 13 · API 33     │ │  状态: 心跳正常 · 14m 22s   │
│  │ [🇰🇷 KR · 出口已核验]    │ │ [🇬🇧 UK · 出口已核验]    │ │  端口: ADB 5554 · gRPC 8554 │
│  │ [Root] [Zygisk] [3.1GB] │ │ [Root] [3.0GB] [18%CPU] │ │  内存: 3,072 MB (RSS 3.1GB) │
│  │ ─────────────────────── │ │ ─────────────────────── │ │                             │
│  │ [聚焦] [剪贴板] [终端] ⋯│ │ [聚焦] [剪贴板] [终端] ⋯│ │  固定家宽节点:              │
│  └─────────────────────────┘ └─────────────────────────┘ │  [🇰🇷 UR-KR-SKB-Seoul ▾]    │
│                                                          │  Always-on VPN: [ON]        │
│  ── 受保护的外部 AVD (只读) ───────────────────────────  │  防泄露锁定:    [OFF]       │
│  ┌─────────────────────────────────────────────────────┐ │  [立即核验出口] [对齐定位]  │
│  │ 🔒 Pixel_9_API_36_Daily · Android 16 · [已停止]     │ │                             │
│  │    外部创建 · 受保护只读 · [启动] [打开目录]        │ │  快捷动作:                  │
│  └─────────────────────────────────────────────────────┘ │  [拖放 APK/XAPK 到此安装]   │
└──────────────────────────────────────────────────────────┴─────────────────────────────┘
```

### 5.3 核心交互视图拆解
1. **主工作站窗口 (`WorkstationWindow`, 默认 `1120×740`, 最小 `900×600`)**：
   - 采用 `nexus-menu-bar` 验证过的「统一透明标题栏 + 顶部胶囊分段导航 + 主画布 + 右侧上下文 Inspector」布局，避免冗长三栏挤压核心实例卡片空间；
   - **实例卡片信息密度控制**：每张卡片固定呈现 5 个高价值信号：① 运行与心跳态、② 系统版本与硬件规格、③ 出口国家旗标/核验状态、④ 安全与功能微徽章（`Root` / `Zygisk` / `MITM CA` / `Protected`）、⑤ 实时 `RSS / CPU` 与单行高频动作条；支持直接将 `.apk` / `.xapk` 拖拽到任意卡片上触发安装。
2. **场景化创建向导 Sheet (`CreateAVDWizardSheet`)**：
   - 3 步流畅表单：Step 1 选用途场景（4 张大卡片）→ Step 2 设备身份、硬件与家宽绑定（含 MuMu JSON 一键导入与 Luhn IMEI 刷新按钮）→ Step 3 实时装配流水线（逐阶段显示进度、耗时与可展开脱敏日志，任一步失败均可单步重试或安全回滚）。
3. **可选状态栏极速控台 (`MenuBarExtra`, `P1`)**：
   - 复用 `nexus-menu-bar` 的 `FloatingRevealPanelController` 模式，允许不切换主窗口即可一眼查看所有运行中实例的出口旗标/RSS、一键切换剪贴板同步目标、一键平铺窗口或启停设备。

### 5.4 UI Quality OS (UIOS) 工程验收门禁
- 遵循本机 UI/UX 治理规范：在 Phase 1 进入实际 SwiftUI 界面开发前，主开发需触发 **UI Quality OS (`uios-orchestrate`)** 生成并冻结本仓库的 `.ui-os/DESIGN.md` 与 `.ui-os/tokens.dtcg.json`（与 `nexus-menu-bar` 对齐且补充 Nexus Droid 领域令牌），并在每个阶段交付前通过真实窗口截图与无障碍检查验证（覆盖 Light/Dark、中英双语、High Contrast 与异常态）。

---

## 6. 非功能性需求与质量底线

1. **高稳定性与防僵死**：
   - 进程监管器每 3 秒探测运行中实例的 `EmulatorStatus.heartbeat` 与 macOS 进程态；若心跳连续 15 秒停滞或 QEMU 异常退出，立即在 UI 标红提示并提供一键诊断日志/安全重启，彻底消除类似 MuMu Error 22000 的黑盒假死。
2. **资源与性能指标**：
   - `Nexus Droid.app` 冷启动至主界面可交互时间 **≤ 600 ms**；
   - 空闲驻留内存 **≤ 120 MB**，2 台 AVD 运行时主程序监控轮询 CPU 占用 **≤ 1.5%**；
   - 双开轻量 Android 13（各配 2 vCPU / 3072 MB）在 32 GB M2 Pro 上总 RSS 目标 **≤ 8.5 GB**。
3. **安全、隐私与合规红线**：
   - **Git 仓库绝对洁净**：禁止提交任何代理配置文件、订阅链接、敏感认证凭据、`.apk`、`.img`、`.qcow2` 或未脱敏截图/日志；
   - **高危操作显式确认**：Root 刷写、系统 CA 注入、解除外部 AVD 保护与删除实例均须显式二次确认并记录审计/回滚日志；
   - **剪贴板零泄密**：密码管理器标记内容绝对阻断同步。
4. **可维护性与可测试性**：
   - `NexusDroidCore` 与所有外部进程/网络交互均通过协议抽象（`CommandExecuting`、`ADBTransport`、`EmulatorGRPCTransport`、`ConsoleTransport`），保证 100% 单元测试可脱离真实模拟器在 CI 秒级运行，同时具备真实本机集成与 Dogfooding 测试套件。

---

## 7. MVP → V1.0 → Pro 分期里程碑规划

| 阶段 | 核心目标 | 必须交付范围 | 独立冷峻终审官放行门禁 (Exit Gate) |
|---|---|---|---|
| **Phase 0：工程骨架与 SDK 基座** | 搭建 Swift 6 SPM 多模块骨架、SDK 发现与安全读写引擎 | `Package.swift`（`Core`/`SDK`/`Transport`/`Provisioning`/`Clipboard`/`App`/`CLI`）、`SDKLocator`、`ConfigINIParser`（强约束整数 `hw.ramSize`）、`PortAllocator`、外部 AVD 保护锁、`nexus-droid doctor`/`list`、基础单测与 `.gitignore` 密钥防线 | `swift build` / `swift test` 全绿；`doctor` 精准识别本机 SDK/JBR/镜像；验证 `Pixel_9_API_36_Daily` 锁定只读；静态扫描确认零硬编码凭据 |
| **Phase 1：MVP 与首轮真实 Dogfooding** | 完成核心闭环并**用 Nexus Droid 亲手装配双开 Android 13 家宽机** | 场景化创建向导（轻量谷歌预设）、非污染 `-ramdisk` 隔离 `rootAVD` + 自动 Shell `su`、真实机型库 + Luhn IMEI + MuMu JSON 导入 + `resetprop` 改机、Clash Party 解析（含递归 `dialer-proxy`）+ 防 Fake-IP DoH 配置生成 + CMFA Room SQLite 事务注入 + Always-on VPN + 机内出口核验、gRPC UTF-8 双向剪贴板（含隐私过滤与焦点路由）、基础 SwiftUI 工作站（经 UIOS 设计对齐）+ `build-and-install.sh` 打包至 `/Applications/Nexus Droid.app` + `~/.local/bin/nexus-droid` | **实机 Dogfooding 全项通关**：`AVD_KR_Seoul`（韩国 SKB）与 `AVD_UK_Bristol`（英国 Three）双开稳定运行、`/proc/meminfo`≈3GB、Shell `su` 返回 `uid=0`、出口 IP 与国家核验通过且无 DNS/IPv6 泄露、双向中英文剪贴板通过、真实 Play Store/Gmail/YouTube 正常、**`Pixel_9_API_36_Daily` 与 `ramdisk.img.orig` 字节级无污染** |
| **Phase 2：V1.0 完整开发者工作站** | 对齐并超越 MuMuPlayer Pro + Genymotion 日常核心体验 | 抓包/逆向预设与一键系统 CA 注入（Android 13 `/system` Magisk 模块 + 宿主代理自动发现 + `MITM CA ACTIVE` 常驻警示）、Zygisk & LSPosed (JingMatrix) / Shamiko / PIF / Frida 模块勾选管理器、中文直输兜底通道、多快照管理（含缩略图）、窗口自动平铺、APK/XAPK/Split-APK 拖拽安装、弱网/电量/传感器模拟、实时 Logcat 查看器与 App 管理器、`nexus-droid mcp` 全量上线、可选状态栏极速控台 | 全量单测 + 契约测试 + 实机 Proxyman/mitmproxy HTTPS 解密验收 + 快照保存/回滚验收 + CLI/GUI/MCP 状态一致性验收 + UIOS 多外观/双语截图审查通过 |
| **Phase 3：Pro 专业进阶与开源发布** | 覆盖 Android 14–16 现代抓包与深度拟真，具备对外发布水准 | Android 14–16 APEX Conscrypt CA 注入（tmpfs + `nsenter` 命名空间传播）、LSPosed Java 层全栈设备指纹 Hook 模块、克隆并自动重塑全套身份、GPX 轨迹回放与摄像头媒体注入、卡片实时微型画面流预览、GitHub Actions CI/Release（`.zip`/`.dmg`/`SHA256SUMS.txt`）与自动更新 | Android 14/15/16 真机镜像 CA 抓包闭环验证 + 克隆实例零指纹冲突验证 + inside-out 逐层 `codesign --verify --strict --verbose=2` 全通过 + 终审官 `PASS` 签发 |

---

## 8. 附：主开发与终审官交接清单

- **主程开发（`Nexus Droid · 核心开发与MVP落地`）**：
  - 架构与实现蓝图请严格依据 [`docs/ARCHITECTURE.md`](./ARCHITECTURE.md)；
  - UI 构建前必须遵循 UIOS 流程并参考 [`nexus-menu-bar`](file:///Users/vincentadamnemessis/.t3/projects/nexus-menu-bar) 的组件和打包脚手架；
  - 本机离线 staging 资产路径（`/Users/vincentadamnemessis/Documents/AndroidAVD/staging/avd33_setup/` 与 `/Users/vincentadamnemessis/Documents/MooPlayer/vm_profiles_backup.json`）仅作为运行时外部输入源，严禁拷入仓库。
- **独立冷峻终审官（`Nexus Droid 独立冷峻终审官`）**：
  - 建议将项目专属评分量表与历轮 `audit-report.v1` 产物存放在 `~/.config/nexus-droid-audit/`；
  - 将「不修改 `Pixel_9_API_36_Daily`」、「零凭据/大二进制入库」、「`hw.ramSize` 整数内存实测」、「防 Fake-IP DoH 与实机出口验证」、「中英文剪贴板与密码管理器防泄露」列为 **P0 一票否决红线**。
