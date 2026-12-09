# Nexus Droid — 产品需求文档 (PRD)

> **文档状态**: v1.1 / v2.0（含 v1.0 MVP 基线 + Section 9 中控台与核心交互升级增量规格）  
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

---

## 9. v1.1 / v2.0 中控台与核心交互升级专项规格（FR-11 ~ FR-17）

> **增量修订背景**：在 `v0.1.0` MVP 达成双机真实 Dogfooding 基线后，基于实机体验反馈与源码/运行时深度取证（覆盖 `Sources/NexusDroidApp/`、`Sources/NexusDroidCore/`、Android Emulator `36.6.11.0` `emulator_controller.proto` 及真实 `AVD_*.avd/config.ini`），制定以下 6 项中控台与交互体验升级规格，作为 `v1.1 → v2.0` 主程开发与终审官验收的权威依据。

---

### FR-11：Parallels Desktop Control Center 对标与 Nexus Droid 中控台 v2 蓝图 (`P1`)

#### 1. Parallels Desktop Control Center (macOS) 核心交互范式提炼
对标 macOS 虚拟化标杆 **Parallels Desktop Control Center**，其专业与高效源于五个可迁移范式：
1. **高扫视密度控制中枢（List / Card 双视图）**：每台虚拟机呈现实时状态微缩略图（运行中显示最新画面微缩图与绿色脉动点，停止时显示居中半透明 `▶` 启动浮层，挂起/暂停显示琥珀色 `⏸`，异常/僵死显示红色告警），一眼掌握全部设备状态。
2. **悬停即达的一键操作条 (Hover Quick Actions)**：鼠标悬停实例行即平滑浮现高频动作，无需点进详情页即可完成 **启动 / 暂停(Freeze) / 停止 / 快照 / 聚焦窗口 / 配置齿轮 (`⚙`)**。
3. **全量右键上下文菜单 (Context Menu)**：覆盖完整生命周期与运维入口（`启动` / `冷启动` / `无头启动` / `暂停/恢复` / `重启` / `优雅关机` / `强制结束` / `聚焦窗口` / `显示停靠控制栏` / `剪贴板同步` / `截屏` / `打开 ADB 终端` / `快照管理…` / `克隆并重塑身份…` / `配置…` / `在 Finder 中显示` / `锁定/解锁保护` / `删除…`）。
4. **“中控列表”与“深度配置”适度解耦**：中控台聚焦运行态监控、窗口调度与高频快捷操作；重度硬件/改机/Root/抓包参数收纳在清晰的上下文配置抽屉或配置标签中，避免窄窗（`920×620`）下 6 标签栏与头部按钮拥挤裁切。
5. **窗口双向协同**：双击或点击运行中实例行立即前置对应模拟器窗口，并自动将独立设备控制栏绑定到该活跃实例。

#### 2. Nexus Droid Control Center v2 信息架构与体验升级要求
- **左侧实例列表升级为 Parallels 级中控列表**：
  - 支持 **实时状态微指示灯**（7 态区分：`已停止` 灰、`启动中/引导中` 青色旋转、`运行正常` 绿、`已暂停` 蓝、`疑似僵死` 琥珀脉冲、`异常崩溃` 红、`装配中` 进度环）；
  - 可选开启 **低频微缩略图**（可见时 `0.25 Hz` 拉取轻量缩略图，窗口最小化或遮挡时自动暂停，零多余电量消耗）；
  - 悬停行浮现精简动作组：停止态 `[▶ 启动] [⚙]`，运行态 `[▣ 聚焦] [■ 停止] [📸 快照] [⚙]`；
  - 补全标准 macOS 右键上下文菜单，所有高危项（强制结束、解锁保护、删除）分组置于菜单底部并以分隔线隔离。
- **修复现存右侧主工作区 6 项实勘缺陷（P0/P1 必改）**：
  1. 修复窄窗（`920pt` 宽、左侧栏 `348pt` 时右侧仅 `572pt`）下 6 标签 `NexusSegmentedControl`、`instanceHeaderCard` 与 `snapshotBarCard` 水平拥挤裁切：6 标签改用自适应可滚动/紧凑胶囊条，头部动作区支持自动折叠至溢出菜单 `⋯`；
  2. 修复 `InstanceOverviewTab`、`NetworkTabView`、`IdentityTabView` 切换实例时 `@State` 残留串台，并消除切换运行中实例时 `selectedThrottle` 的 `.onChange` 误触发 `setNetworkProfile` ADB 调用；
  3. 修复 `InstanceDetailView` / `ToolkitTabView` 仅以 `.task(id: instance.name)` 触发刷新的缺陷：改为按复合状态键 `(instance.name, instance.state)` 触发，确保选中的停止实例启动后自动加载快照、应用列表与 Logcat；
  4. 修复 `RootModulesTabView` 中 7 个 `checkedRecommendations` 复选框无绑定执行逻辑的“死控件”缺陷，接入真实模块批量安装/状态同步流程；
  5. 修复 `ToolkitTabView` 缓存应用列表中 `Launch`/`Stop`/`Uninstall` 按钮缺少 `!isRunning` 禁用守卫导致停机态仍可误点的问题，并补齐概览/网络/抓包动作的 `isBusy` 并发锁；
  6. 移除 `Menu` 内 `NexusIconButton` 上的 `.allowsHitTesting(false)` 悬停吞噬问题，恢复一致的 Tahoe Liquid Glass 悬停反馈。

---

### FR-12：已启动模拟器窗口右侧 Qt 窄工具栏失效根因与每 PID 贴边伴随控制条 (`P0/P1`)

> **目标窗口纠偏铁律**：本需求针对的核心对象是 **已启动的 Android 模拟器窗口本体（`qemu-system-aarch64`）右边缘附着的那条极窄竖向工具栏**（绝非 Nexus Droid 主控台内部面板）。所有硬件按键、快捷动作、物理键盘与快捷键都必须**在当前打开且聚焦的模拟器窗口本体上直接生效**，多开时按前台 QEMU PID 独立路由，严禁要求用户切回 Nexus Droid 主控台操作；验收截图亦必须**直接截取运行中的真实模拟器窗口本体与贴边伴随条**。

#### 1. 实机 WindowServer 与 Qt 6.5.3 根因取证（含 Qt 级修复可行性结论）
对本机实跑的 `AVD_KR_Seoul` (`PID 66531`) 与 `AVD_UK_Bristol` (`PID 4218`) 执行 `CGWindowListCopyWindowInfo` 与二进制符号实勘：
- **WindowServer 实景结构**：每个模拟器进程同时创建两个 `layer=0` 窗口——主显示窗（`name='Android Emulator - AVD_*:port'`, `360×828`）与独立无边框右侧窄工具栏 `ToolWindow`（`name=''`, **`54×506`**, 紧贴 `X = mainWindow.maxX, Y = mainWindow.minY + 28`）；
- **为何在 macOS 上频繁不可点击/失效**：
  1. **Qt `6.5.3` (`libQt6CoreAndroidEmu.6.5.3.dylib`) 在 macOS 26/27 (Tahoe) 的 `QCocoaWindow` 缺陷**：`qemu-system-aarch64` 是无 Bundle ID（`bundle=nil`）的裸 Mach-O 进程，其独立无边框 `Qt::Tool` 窄窗在失焦点击、Retina 自动缩放（`window.scale = -1.000000`）及 Spaces/Stage Manager 切换时，Cocoa QPA 极易吞噬首击激活事件或发生 Hit-Test 坐标偏移，导致按钮完全点不动；
  2. **`QtWebEngineProcess` 事件循环阻塞与 App Nap**：点击 `...` 扩展控制伴生 3 个重型 Chromium `QtWebEngineProcess` 子进程加载地图，在代理环境下易阻塞 Qt 主循环，且后台 App Nap 会节流 UI 事件泵；
  3. **启动参数/Qt 级修复评估结论**：经核验二进制与 AOSP 源码，官方 `emulator` **不存在任何 CLI 参数或 `advancedFeatures.ini` 开关**可在窗口模式下隐藏或替换 `ToolWindow`（`-qt-hide-window` 会隐藏整个模拟器窗口）；轻微缩放窗口或切软件渲染仅能临时刷新，无法根治，且 Qt 原生条本身缺失 APK 拖拽、中文直输、ADB 终端、出口核验与无损录屏。**结论：放弃修补 Qt 6.5.3 窄条，改由 Nexus Droid 原生伴随控制条按 PID 原地无缝替代。**

#### 2. 每 PID 独立贴边原生伴随控制条 (`Per-PID Emulator Companion Rail`) 产品规格
为**每一台已启动的模拟器窗口本体**按 `pid_t` 独立挂载一条原生 Tahoe Liquid Glass `.nonactivatingPanel` 竖向伴随控制条（点击任意按钮**绝不抢夺该模拟器窗口的输入焦点**，多开 2–4 台各自独立贴边、互不串控）：
- **无缝原地覆盖替换（默认推荐）**：精准对齐并覆盖原版故障 `54×506` Qt `ToolWindow` 槽位（`X = mainWindow.maxX`, `Y = mainWindow.minY + 28`, `Width = 54~56pt`, `Height ≥ 506pt`），使 `[模拟器屏幕 360pt][Nexus Droid 原生侧栏 54pt]` 浑然一体，杜绝难看的双侧边栏堆叠（同时在设置中保留「并排停靠（保留原版 Qt 条）」备选）；
- **零 TCC 贴边 + AX 60fps 丝滑跟随**：
  - 未授辅助功能权限时，即可通过公开 `CGWindowListCopyWindowInfo` 自动贴边跟随（200ms 轻量追踪）并支持自由拖拽备选；
  - 授予辅助功能权限后，自动升级为每 PID `AXObserver` 实时 60fps 零延迟贴边跟随（移动/缩放/前置/最小化即时联动）；
- **智能 Z-Order 与遮挡隐身**：基于 `CGWindowList` 遮挡检测，对应模拟器窗口被其他应用遮挡、最小化、隐藏 (`Cmd+H`) 或切至其他桌面 Space 时，该 PID 伴随条自动隐身，绝不突兀浮在其他工作软件之上。
- **14 项全量设备操作清单**（底层全部走持久 HTTP/2 gRPC `EmulatorController` + ADB 降级，彻底摆脱 Qt UI）：

| 分组 | 控制项 | 交互与行为规格 |
|---|---|---|
| **物理导航** | 返回 (`Back`) / 主页 (`Home`) / 多任务 (`Recents`) | 单击即时响应（延迟目标 `< 30 ms`），支持快捷键与 Tooltip 提示 |
| **硬件按键** | 电源 (`Power`) | 单击锁屏/亮屏；长按（≥ 600ms）或右键菜单触发 Android 电源菜单 |
| **音频与显示** | 音量 `+` / 音量 `-` | 即时调节媒体/系统音量 |
| **屏幕方向** | 向左/向右旋转 `90°` | 同步驱动物理旋转传感器 + 系统 `user_rotation`，保证竖屏锁定应用也能即时旋转 |
| **捕获与媒体** | 截屏 (`Screenshot`) | 一键抓图并同时写入剪贴板 + 保存 PNG，右下角弹出可点击的缩略图 Toast |
| **捕获与媒体** | 录屏 (`Screen Record`) | 点击开始录制（红色脉动计时点），再次点击优雅发送 `SIGINT` 无损封装 MP4 并自动拉取到 Mac 访达 |
| **工具弹层** | 虚拟定位 (`GPS`) | 弹出轻量化 Popover：一键切换城市预设 / 与出口 IP 城市对齐 / 手输经纬度 |
| **安装与传输** | 安装 APK / XAPK | 点击打开文件选择器，且**整条控制栏本身支持直接拖放 `.apk`/`.xapk`/`.apkm` 触发安装** |
| **开发调试** | ADB 终端 (`Terminal`) | 一键在首选终端（Terminal / Ghostty / iTerm2）打开预注入 `ANDROID_SERIAL` 的 Shell |
| **状态回滚** | 快照 (`Snapshots`) | 弹出 Popover 一键快速保存命名快照或秒级回滚 |
| **输入互通** | 剪贴板与中文直输 (`Clipboard & CJK`) | 一键切换自动同步、即时推/拉剪贴板，及呼出 `CJK Quick Input Bar` (`Cmd+Shift+I`) |
| **快捷扩展** | 更多工具 (`⋯`) | 切换 Android 深浅色模式、模拟指纹验证、摇一摇传感器、切换实体键盘时是否显示软键盘、一键呼出中控台 |

---

### FR-13：宿主机物理键盘互通与 macOS 原生快捷键映射 (`P0` 基线修复 / `P1` 快捷键与中文直输)

#### 1. 根因实勘
- 经实勘当前磁盘配置，`AVD_KR_Seoul.avd/config.ini` 与 `AVD_UK_Bristol.avd/config.ini` 均为 **`hw.keyboard=no`**（`AVDConfigINI.swift` 未写入该键，继承了 `avdmanager` 默认值），导致 Mac 实体键盘根本无法向模拟器打字；
- Android 系统期待 `Ctrl+C/V/X/A/Z`，而 macOS 习惯 `Cmd+C/V/X/A/Z`；
- 经实勘 `emulator_controller.proto:134-160`，gRPC `sendKey(key/text)` 仅支持可打印 ASCII (`32..126`)，任意 UTF-8 中文符号会被 QEMU 忽略，且 macOS 中文输入法组合态直接打字无法经 `evdev` 键码透传。

#### 2. 三层无冲突键盘与输入法互通规格
1. **Layer A — 实体键盘默认全通（零 TCC，P0 必做）**：
   - 新建与更新受管 AVD 时强制写入 `hw.keyboard = yes`、`hw.keyboard.charmap = qwerty2`、`hw.keyboard.lid = yes`；
   - 对已存在的受管旧 AVD（若检测到 `hw.keyboard=no`），在概览卡片提示并支持一键修复启用（下次启动生效）；
   - 提供「连接物理键盘时仍显示屏幕软键盘」开关（写入 `settings put secure show_ime_with_hard_keyboard 1/0`），兼顾习惯直接在机内用 Gboard 拼音输入的用户。
2. **Layer B — 前台聚焦模拟器窗口默认直通 `Cmd+C/V/X/A/Z`（按前台 QEMU PID 路由，P1）**：
   - **默认即用、免切回主控台**：用户打开任意模拟器窗口并聚焦其中时，无需切回 Nexus Droid 主控台；只要系统已授予辅助功能权限，**快捷键直通默认自动开启**（若尚未授权，在伴随控制条顶部给出一次轻量引导直达「系统设置 → 辅助功能」，授权后毫秒级热激活，无需重启 App）；
   - **多开按前台 QEMU PID 精准路由**：同时打开 `AVD_KR_Seoul` (`PID A`) 与 `AVD_UK_Bristol` (`PID B`) 时，点击哪台模拟器窗口，所有快捷键、剪贴板推送与中文直输即自动路由至该前台 PID 对应的唯一 AVD（绝不串台、绝不干预任何非模拟器 macOS 应用）；
   - **仅重映射 5 组编辑快捷键**：`Cmd+C`→`Ctrl+C`、`Cmd+X`→`Ctrl+X`、`Cmd+A`→`Ctrl+A`、`Cmd+Z` / `Cmd+Shift+Z`→`Ctrl+Z` / `Ctrl+Shift+Z`、以及 **`Cmd+V` 混合 UTF-8 安全粘贴**（先经 `ClipboardPrivacyFilter` 过滤并原子推送 Mac UTF-8 剪贴板至该前台 PID 的 gRPC 端点，确认 ACK 后向该 PID 注入 `Ctrl+V`）；
   - **零误触防线与优雅降级**：严禁拦截 `Cmd+Q/W/H/M/Tab/Space/`、`Cmd+Shift+3/4/5` 等任何系统快捷键；未授权辅助功能时平稳降级（`hw.keyboard=yes` + `Ctrl+V` + 剪贴板自动同步 + 伴随条一键粘贴 100% 可用）。
3. **Layer C — 贴附当前模拟器窗口底部的中文输入法直输条 (`CJK Quick Input Bar`, 零 TCC, P1)**：
   - 在当前聚焦的模拟器窗口按 `Cmd+Shift+I` 或点该窗口伴随控制条 `文/A`，直接在**该模拟器窗口底部居中**弹出极简原生输入框（完整支持 macOS 拼音 / 搜狗 / 鼠须管 Rime / 微信输入法），按 `Enter` 自动以 UTF-8 注入当前前台模拟器 PID 并立即归还窗口焦点。
---

### FR-14：系统显示语言默认仅中/英文策略（与地区伪装彻底解耦）(`P0`)

#### 1. 问题根因
当前实现中 `DroidModels.swift:725-733`（`CityGPSPreset.defaultLocale` 将首尔设为 `ko-KR`、东京设为 `ja-JP`）与 `DeviceIdentityEngine.swift:289,332,378` 在生成身份、城市对齐与导入 MuMu 备份时强制用 `city.defaultLocale` 覆盖系统语言，导致绑定韩国/日本节点后 Android 界面自动变成韩文/日文，严重阻碍日常操作；同时 `IdentityTabView` 与创建向导均缺失系统语言选择器。

#### 2. 解耦规则与产品规格
- **严格双轴解耦**：
  - **地理/网络环境轴（随绑定家宽节点/城市联动）**：仅同步 `egressCountry`、`timezone`（如 `Asia/Seoul`）、`GPS` 坐标与可选地区元数据；**绝对不得修改系统显示语言 (`displayLocale`)**。
  - **系统显示语言轴（独立显式控制）**：
    - 顶层提供二选一默认控件：**`English (en-US)`（默认推荐）** 与 **`简体中文 (zh-CN)`**；
    - 折叠收纳「高级：强制覆盖为其他地区语言」子项（默认关闭），仅当用户显式展开并确认提示（*“切换为韩语/日语等本地语言会使系统设置与弹窗难以阅读，仅建议在目标 App 强校验系统语言时使用”*）后，才允许手动指定 `ko-KR` / `ja-JP` / `en-GB` 等自定义 BCP-47 标签。
- **风控与可用性权衡（向用户透明呈现）**：
  - **`en-US` + 目标地区时区/GPS/家宽 IP（默认推荐）**：国际通用度最高，Google Play / Gmail / YouTube 及绝大多数海外应用对 `en-US` 容忍度极高（符合大量跨国居民、开发者与双语用户习惯），兼顾零阅读障碍与低风控摩擦；
  - **`zh-CN` + 目标地区时区/GPS/家宽 IP**：日常中文阅读最友好，适用于常规社媒与内容消费；仅在极严苛本土金融/KYC App 下略增语言-地区熵值；
  - **显式本地语言覆盖 (`ko-KR` 等)**：最低地区-语言差异，仅在明确遭遇 App 强校验系统语言时按需启用。
- **Android 13–16 真实生效保障**：同时写入 `persist.sys.locale` 与 `settings put system system_locales`（并支持 `am update-config --locale` 即时刷新），杜绝 `LocaleService` 覆盖回退。

---

### FR-15：手动输入自定义出口 IP / 代理方案 (`P1`)

#### 1. 产品入口与安全警示设计
在「网络与家宽」标签页及创建向导中，将出站代理来源升级为清晰双模式：
1. **Clash Party 固定家宽节点（默认推荐）**：只读解析宿主机 Clash Party 配置、自动追踪 `dialer-proxy` 中转链与健康选优。
2. **手动自定义代理（高级 · 不建议日常使用）**：
   - 选择该模式时展示常驻琥珀色提示条：**“不建议日常手输代理：裸代理缺少多节点中转优选与自动容灾；若填写 HTTP 代理则无法转发 UDP/QUIC 流量。仅建议在自建单 IP 住宅 SOCKS5、临时调试节点或无 Clash Party 场景下使用。”**
   - **支持协议与表单**：
     - 协议选择：`SOCKS5`（推荐，支持 `UDP` 开关与可选 `TLS`）、`HTTP`、`HTTPS`（选 HTTP/HTTPS 时明确提示“仅支持 TCP，已自动阻断直连 UDP 防止 DNS/WebRTC 泄露”）；
     - 支持快捷粘贴单行代理 URI（`socks5://user:pass@host:port`、`http://user:pass@host:port`、`host:port:user:pass`），解析填充后立即清空粘贴框；密码框强制使用 `SecureField` 掩码输入；
     - 表单字段：显示标签、服务器地址、端口、可选用户名/密码、预期出口国家/城市预设（用于核验与定位/时区对齐）、可选防漏锁 (`always_on_vpn_lockdown`)；
     - 提供「测试宿主机连通性」预检按钮（验证 TCP/SOCKS5 可达后再写入 AVD）。
- **核心架构原则**：手动代理**同样强制经由机内 Clash Meta (`cmfa`) Always-on TUN VPN 落地**（复用全部 `ipv6: false`、`allow-lan: false`、`dns.enhanced-mode: redir-host`、IP DoH `proxy-server-nameserver` 与 `tun0` 出口核验红线），绝不退化为不防漏的裸 `-http-proxy`；且完整地址/账号/密码**仅存 macOS Keychain，零明文落盘**。

---

### FR-16：高可靠实时状态机与混合同步体验规格 (`P0`)

#### 1. 痛点根除目标
彻底解决“用户在模拟器窗口点红色 `✕` 关闭或进程异常退出后，Dashboard 仍长达数秒显示运行中、残留旧 Root/App/日志状态，或因外部启动/ADB 瞬断导致实例无法管理/误停剪贴板”的漂移问题。

#### 2. 体验验收指标
- **外部退出秒级收敛**：点击模拟器窗口关闭或外部 `kill` 进程后，中控台状态在 **`≤ 500 ms`** 内切换为 `已停止`（或 `异常退出`），并自动清空瞬态缓存（出口状态、运行态 Root 探测、在线应用按钮、实时日志与剪贴板同步目标）；
- **瞬断免疫**：`adb` 守护进程瞬时重连或单次查询抖动期间，只要内核级确认模拟器 PID 仍存活，UI **绝不闪回 `已停止`**，也**绝不误杀已开启的出口状态与剪贴板同步**；
- **全态可见与幂等操作**：启动过程清晰展示 `启动中 → 引导中 → 运行中`，区分 `运行中` 与 `疑似僵死 (Unresponsive)`；点击 `停止` 对任意状态（含 ADB 失联但 QEMU 存活的僵尸进程）均能可靠优雅关机并在超时后升级清理，绝不抛误导性 `avdNotRunning` 阻塞管理；
- **App 重启自动接管**：关闭并重新打开 `Nexus Droid.app` 时，自动重新绑定所有仍在运行的纳管/外部 AVD 的 PID、端口与控制面，即开即控。

---

### FR-17：Nexus 家族跨产品剪贴板深度互通（NemessixPaste → Nexus Paste 0.3.x 协同规格）(`P1/P2`)

#### 1. 跨产品实勘根因（基于 `/Volumes/NexusHub/NemessixPaste` 源码取证）
经实地核查同家族剪贴板应用 **NemessixPaste**（`com.destroyedteam.nemessixpaste`，后续更名 **`Nexus Paste`**）源码，精准定位其在 Android Emulator (`qemu-system-aarch64`) 窗口下「粘贴后不自动消失 / 交互异常 / 图片与文件无法互通」的 4 项根因：
1. **无 Bundle ID 进程被焦点捕获硬拒绝**：`MacosApi.swift:550`（`!(application.bundleIdentifier ?? "").isEmpty`）、`MacosApi.swift:1533`（`getCurrentActiveAppInfo`）及 `MacAppUtils.kt:232`（`require(bundleIdentifier.isNotBlank())`）均强制要求前台目标拥有非空 `bundleIdentifier`；而官方 `qemu-system-aarch64` 为独立 Mach-O 二进制（`bundleIdentifier == nil`），导致 NemessixPaste 无法捕获模拟器焦点（甚至回退粘贴到模拟器背后的前一个 App），引发面板无法正常自动关闭或焦点错乱；
2. **`Cmd+V` 与 `Ctrl+V` 键位语义冲突**：即使成功归还焦点，NemessixPaste `simulatePasteCommand` 注入的是 macOS `Cmd+V`，而非 Android 模拟器期待的 `Ctrl+V` / gRPC UTF-8 注入；
3. **来源标记与隐私过滤潜在碰撞**：NemessixPaste 使用 `com.destroyedteam.nemessixpaste` 标记与 `LazyFilePasteboardProvider`（延迟文件提供器），而 Nexus Droid 当前仅读取 `NSPasteboard.string(forType: .string)` 且未区分家族来源标记，导致双向同步易丢失图片/文件、或无法在历史中标注 `Android · AVD` 来源；
4. **纯文本 gRPC 限制**：官方 `EmulatorController.ClipData` 仅支持 `string text`，图片、文件（APK/XAPK/PDF/视频）及富文本复合内容无法仅靠模拟器原生剪贴板直传。

#### 2. 双向深度兼容产品规格（Nexus Paste 0.3.x ↔ Nexus Droid）
- **无痛聚焦与自动收起（P0 兼容）**：
  - Nexus Paste 侧支持为无 `bundleIdentifier` 进程（如 `qemu-system-aarch64`）生成稳定合成标识，在模拟器窗口呼出并选中条目粘贴后，**面板必须 100% 立即自动收起并将焦点准确归还给原模拟器 PID 窗口**，严禁误贴到背后窗口或滞留屏幕；
- **全模态内容打通（文本 / CJK / 图片 / 文件 / APK / 富文本）**：
  - **纯文本 / URL / 代码 / 中文 UTF-8**：经共享本地互通桥直达目标 AVD（gRPC `setClipboard` + `Ctrl+V`，含 `ADBKeyboard` 兜底），零乱码、零延迟；
  - **图片（PNG / JPEG / WEBP / TIFF / 截图）**：自动转码/落盘推送至 `/sdcard/Pictures/NexusPaste/` 并触发 `MEDIA_SCANNER_SCAN_FILE`（立即出现在相册/微信/Telegram/Gmail/Chrome 选图首位），同步支持 `content://` 剪贴板粘贴与 macOS 轻提示；反向（Android 截屏/复制图片到 Mac）写入 `NSPasteboard` 并附带 `dev.nexus.droid.origin` 来源标记，供 Nexus Paste 自动归档并显示设备来源徽章；
  - **文件（PDF / 视频 / 压缩包 / 文档 / APK·XAPK）**：普通文件自动推送至 `/sdcard/Download/NexusPaste/<safeName>` 并刷新媒体库；`.apk`/`.xapk`/`.apkm` 文件支持智能弹出「直接安装到当前模拟器 / 仅传至下载目录」；
  - **富文本图文混排（Composite）**：复用 Nexus Paste 既有 `composite` 拆分能力，将内嵌图推送至相册、正文文本无损粘贴，彻底杜绝 HTML 乱码或裂图；
- **安全与隐私零妥协**：
  - 后台自动同步继续严格拦截 `ConcealedType` / 密码管理器与正则敏感凭据；
  - 仅当用户在 Nexus Paste 面板中 **显式主动点击/回车** 将某条目单次直投到当前聚焦的特定 AVD 时，才允许按用户明确意图定向投递（绝不广播到其他多开实例，且支持投递后可选 30 秒自动清空机内剪贴板）；
- **品牌更名平滑兼容**：双方在 0.3.x 及后续版本同时兼容 `com.destroyedteam.nemessixpaste` 与 `dev.nexus.paste` 双命名空间标记，确保改名 `Nexus Paste` 期间零断层。

---

### 9.7 v1.1 / v2.0 分期落地与可测试验收门禁

| 里程碑 | 聚焦范围 | 对应需求 | 量化验收标准（供主开发自测与终审官核验） |
|---|---|---|---|
| **v1.1-A（P0 稳定性与核心纠偏）** | 4 信号事件驱动状态机 + `hw.keyboard=yes` + 中/英文系统语言解耦 + 右侧面板 6 项缺陷修复 | `FR-16`, `FR-13 (Layer A)`, `FR-14`, `FR-11 (缺陷修复)` | ① 外部关闭模拟器 ≤ 500ms 收敛至 `stopped` 且零残留缓存；② ADB 重启测试下在线实例不闪断；③ 新建及迁移后 `AVD_KR_Seoul` 满足 `hw.keyboard=yes` 且系统界面保持 `en-US`（时区仍 `Asia/Seoul`、GPS 仍首尔）；④ 窄窗 `920×620` 无裁切、无切换 AVD `@State` 串台、无死复选框 |
| **v1.1-B（每 PID 贴边控制条与手动代理）** | 每 PID 独立原生 `.nonactivatingPanel` 伴随控制条（原地覆盖 `54×506` Qt 窄条 + 14 项动作 + 持久 `libcurl` HTTP/2 gRPC）+ 手动自定义代理（Clash TUN + Keychain）+ 零 TCC `CJK Quick Input Bar` | `FR-12`, `FR-13 (Layer C)`, `FR-15` | ① **直接截取运行中的真实 `AVD_KR_Seoul` + `AVD_UK_Bristol` 双模拟器窗口本体**，证实各自独立贴边覆盖原版 Qt 窄条、移动/缩放/遮挡同步准确且点击不抢焦点；② 14 项侧栏动作直接作用于目标模拟器窗口逐项验证通过（含 MP4 录屏可播、旋转即时生效、拖拽 APK 安装）；③ `sendKey` < 25ms 且 0 `/usr/bin/curl` fork；④ 手动 SOCKS5 经 CMFA 生效且 Keychain 零明文落盘 |
| **v1.2 / v2.0（Parallels 级中控台、快捷键与 Nexus Paste 互通）** | Parallels 风格中控台（悬停快捷条、右键全量菜单、微缩略图、磁吸停靠追踪）+ 显式授权 `Cmd+C/V/X/A/Z` 智能映射 + **Nexus Paste (0.3.x) 跨产品多模态剪贴板互通桥** | `FR-11`, `FR-13 (Layer B)`, `FR-17` | ① 悬停与右键菜单覆盖全部生命周期与快照动作；② 开启辅助功能权限后，在模拟器聚焦下 `Cmd+C/V/X/A/Z` 全通（含中文 UTF-8 `Cmd+V` 粘贴与密码管理器 `ConcealedType` 阻断），同时 `Cmd+Q/W/Tab/Space` 零误拦截；③ 关闭辅助功能权限时优雅降级零崩溃；④ 经 UIOS Light/Dark/High Contrast 双语截图复核与终审官 `PASS` |
