import Foundation
import Observation
import NexusDroidCore
import SwiftUI

// MARK: - Language Model

/// Bilingual language preference for Nexus Droid (简体中文 / English / System).
enum AppLanguage: String, CaseIterable, Codable, Sendable, Identifiable {
    case system = "system"
    case zhHans = "zh-Hans"
    case en = "en"

    /// Stable key shared with `@AppStorage`.
    static let storageKey = "nexusDroid.language"

    var id: String { rawValue }

    /// Resolves `.system` against the user's preferred macOS languages.
    static var systemPreferred: AppLanguage {
        let preferred = Locale.preferredLanguages.first ?? "en"
        return preferred.lowercased().hasPrefix("zh") ? .zhHans : .en
    }

    var effective: AppLanguage {
        self == .system ? Self.systemPreferred : self
    }

    var isChinese: Bool {
        effective == .zhHans
    }

    /// Human-readable name for a language picker. The option "System" is
    /// localized in the language the user is currently browsing.
    func displayName(in language: AppLanguage = .system) -> String {
        switch self {
        case .system:
            return language.isChinese ? "跟随系统" : "System"
        case .zhHans:
            return "简体中文"
        case .en:
            return "English"
        }
    }
}

// MARK: - Observation Store

/// Reactive, UserDefaults-backed language store.
///
/// Usage:
/// ```swift
/// @State private var localization = LocalizationStore.shared
/// // or, in a view that only needs re-render on change:
/// @AppStorage(LocalizationStore.storageKey) private var languageRaw = AppLanguage.system.rawValue
/// ```
@MainActor
@Observable
final class LocalizationStore {
    static let shared = LocalizationStore()

    /// Stable key shared with `@AppStorage`.
    static let storageKey = AppLanguage.storageKey

    var language: AppLanguage {
        didSet {
            guard language != oldValue else { return }
            defaults.set(language.rawValue, forKey: Self.storageKey)
        }
    }

    @ObservationIgnored
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let stored = defaults.string(forKey: Self.storageKey)
        self.language = stored.flatMap(AppLanguage.init(rawValue:)) ?? .system
    }

    var effectiveLanguage: AppLanguage { language.effective }

    var isChinese: Bool { language.isChinese }

    var locale: Locale {
        Locale(identifier: isChinese ? "zh-Hans" : "en")
    }

    var strings: DroidStrings {
        DroidStrings(language: effectiveLanguage)
    }

    func tr(_ zh: String, _ en: String) -> String {
        isChinese ? zh : en
    }

    func setLanguage(_ newValue: AppLanguage) {
        language = newValue
    }
}

// MARK: - Static Helper

/// Zero-dependency bilingual helper.
///
/// - `L10n.tr("中文", "English")` uses the current `LocalizationStore` language
///   and is `@MainActor` because it observes app-wide UI state.
/// - `L10n.tr(.zhHans, "中文", "English")` is nonisolated and safe to call from
///   background engine / CLI formatting code.
enum L10n {
    @MainActor
    static var language: AppLanguage {
        LocalizationStore.shared.language
    }

    @MainActor
    static var strings: DroidStrings {
        LocalizationStore.shared.strings
    }

    @MainActor
    static func tr(_ zh: String, _ en: String) -> String {
        LocalizationStore.shared.tr(zh, en)
    }

    @MainActor
    static func t(_ zh: String, _ en: String) -> String {
        tr(zh, en)
    }

    nonisolated
    static func tr(_ language: AppLanguage, _ zh: String, _ en: String) -> String {
        language.isChinese ? zh : en
    }

    nonisolated
    static func t(_ language: AppLanguage, _ zh: String, _ en: String) -> String {
        language.isChinese ? zh : en
    }

    nonisolated
    static func resolved(_ language: AppLanguage) -> AppLanguage {
        language.effective
    }
}

// MARK: - Navigation Enums

/// Primary tabs of the Nexus Droid workstation window.
enum NexusDroidTab: String, CaseIterable, Codable, Identifiable, Sendable {
    case overview
    case hardware
    case identity
    case rootModules
    case networkIP
    case toolkitLogcat

    var id: String { rawValue }

    var systemImage: String {
        switch self {
        case .overview: return "square.grid.2x2"
        case .hardware: return "cpu"
        case .identity: return "person.text.rectangle"
        case .rootModules: return "shield.lefthalf.filled"
        case .networkIP: return "network"
        case .toolkitLogcat: return "wrench.and.screwdriver"
        }
    }
}

/// Steps of the scenario-driven "按用途选配" creation wizard.
enum NexusDroidWizardStep: Int, CaseIterable, Identifiable, Sendable {
    case preset = 1
    case hardware = 2
    case identity = 3
    case rootNetwork = 4
    case review = 5

    var id: Int { rawValue }
}

// MARK: - Bilingual Strings

/// All user-facing Nexus Droid copy, resolved once for a concrete language.
struct DroidStrings: Sendable {
    let language: AppLanguage

    init(language: AppLanguage) {
        self.language = language.effective
    }

    var isZh: Bool { language == .zhHans }

    func t(_ zh: String, _ en: String) -> String {
        isZh ? zh : en
    }

    // MARK: App / Sidebar

    var appName: String { "Nexus Droid" }
    var tagline: String { t("原生 Android 工作站", "Native Android Workstation") }
    var appSubtitle: String {
        t("官方 AVD 引擎 · Magisk Root · 固定住宅 IP", "Official AVD Engine · Magisk Root · Fixed Residential IP")
    }

    var sidebarInstances: String { t("实例", "Instances") }
    var sidebarNewInstance: String { t("新建实例", "New Instance") }
    var sidebarSearchPlaceholder: String { t("搜索实例…", "Search instances…") }
    var sidebarNoInstances: String { t("还没有 Android 实例", "No Android instances yet") }
    var sidebarNoInstancesHint: String {
        t(
            "使用「新建实例」按用途快速创建第一个 AVD。",
            "Use New Instance to provision your first scenario-driven AVD."
        )
    }
    var sidebarDoctor: String { t("环境诊断", "Doctor") }
    var sidebarSettings: String { t("设置", "Settings") }
    var sidebarAbout: String { t("关于 Nexus Droid", "About Nexus Droid") }
    var sidebarProtected: String { t("受保护", "Protected") }
    var sidebarRefreshing: String { t("正在刷新…", "Refreshing…") }
    var sidebarNoMatches: String { t("没有匹配的实例", "No matching instances") }

    func instancesCount(_ count: Int) -> String {
        t("\(count) 个实例", "\(count) instance\(count == 1 ? "" : "s")")
    }

    // MARK: Tabs

    func tabTitle(_ tab: NexusDroidTab) -> String {
        switch tab {
        case .overview: return t("概览", "Overview")
        case .hardware: return t("硬件", "Hardware")
        case .identity: return t("设备身份", "Identity")
        case .rootModules: return t("Root 与模块", "Root & Modules")
        case .networkIP: return t("网络与 IP", "Network & IP")
        case .toolkitLogcat: return t("工具与 Logcat", "Toolkit & Logcat")
        }
    }

    func tabSubtitle(_ tab: NexusDroidTab) -> String {
        switch tab {
        case .overview: return t("实时状态、遥测与快捷操作", "Live status, telemetry, and quick actions")
        case .hardware: return t("CPU、内存、分辨率与 GPU 模式", "CPU, memory, resolution, and GPU mode")
        case .identity: return t("品牌、IMEI、指纹与 MuMu 档案导入", "Brand, IMEI, fingerprint, and MuMu profile import")
        case .rootModules: return t("Magisk、Zygisk、LSPosed 与证书注入", "Magisk, Zygisk, LSPosed, and certificate injection")
        case .networkIP: return t("固定住宅 IP、路由节点与抓包", "Fixed residential IP, routing nodes, and capture")
        case .toolkitLogcat: return t("剪贴板、APK、GPS、Logcat 与 ADB", "Clipboard, APK, GPS, Logcat, and ADB")
        }
    }

    // MARK: Overview

    var overviewTitle: String { t("实例概览", "Instance Overview") }
    var overviewSubtitle: String {
        t("实时引擎状态与宿主机资源", "Live engine state and host resources")
    }
    var overviewNoSelection: String { t("选择一个实例查看详情", "Select an instance to inspect it") }
    var overviewQuickActions: String { t("快捷操作", "Quick Actions") }
    var overviewHostTelemetry: String { t("宿主机遥测", "Host Telemetry") }
    var overviewEngine: String { t("AVD 引擎", "AVD Engine") }
    var overviewADB: String { t("ADB 串口", "ADB Serial") }
    var overviewConsolePort: String { t("控制台端口", "Console Port") }
    var overviewEgress: String { t("出口 IP", "Egress IP") }
    var overviewRoot: String { t("Root 状态", "Root Status") }
    var overviewUptime: String { t("运行时长", "Uptime") }
    var overviewLastBoot: String { t("最近启动", "Last Boot") }
    var overviewNoTelemetry: String { t("实例未运行，暂无遥测数据", "Instance is not running — no telemetry yet") }
    var overviewProtectedNotice: String {
        t(
            "该 AVD 受保护，Nexus Droid 不会修改、Root 或删除它。",
            "This AVD is protected. Nexus Droid will never modify, root, or delete it."
        )
    }

    // MARK: Hardware

    var hardwareTitle: String { t("硬件配置", "Hardware Configuration") }
    var hardwareSubtitle: String {
        t("与 config.ini 保持一致的纯整数内存（MB）", "Pure integer RAM in MB, matching config.ini exactly")
    }
    var hardwareCPU: String { t("vCPU 核心", "vCPU Cores") }
    var hardwareRAM: String { t("内存", "Memory") }
    var hardwareDisk: String { t("磁盘", "Disk") }
    var hardwareResolution: String { t("分辨率", "Resolution") }
    var hardwareDPI: String { t("DPI", "DPI") }
    var hardwareFPS: String { t("帧率上限", "FPS Cap") }
    var hardwareGPU: String { t("GPU 模式", "GPU Mode") }
    var hardwareAPI: String { t("Android API", "Android API") }
    var hardwareImage: String { t("系统镜像", "System Image") }
    var hardwareABI: String { t("ABI", "ABI") }
    var hardwareHeadless: String { t("无头运行", "Headless") }
    var hardwareAnimations: String { t("系统动画", "System Animations") }
    var hardwareCameras: String { t("虚拟摄像头", "Virtual Cameras") }
    var hardwareKeyboard: String { t("模拟外接物理键盘 (hw.keyboard=yes)", "Hardware Keyboard (hw.keyboard=yes)") }
    var hardwareKeyboardHint: String {
        t(
            "开启后可直接使用 Mac 键盘在模拟器中输入，无需点击虚拟软键盘。",
            "Type directly into Android text fields using your Mac keyboard."
        )
    }
    var hardwareEnabled: String { t("开启", "On") }
    var hardwareDisabled: String { t("关闭", "Off") }
    var hardwareEditHint: String {
        t(
            "修改后需重启实例才能生效。内存始终以纯整数 MB 写入，绝不附加 “M”。",
            "Changes apply after restart. RAM is always written as pure integer MB — never with an “M” suffix."
        )
    }
    var hardwareApply: String { t("应用并重启", "Apply & Restart") }
    var hardwareResetDefaults: String { t("恢复预设默认值", "Reset to Preset Defaults") }

    // MARK: Identity

    var identityTitle: String { t("设备身份与改机", "Device Identity & Spoofing") }
    var identitySubtitle: String {
        t("真实机型预设 + 持久化 resetprop", "Real device presets + persistent resetprop")
    }
    var identityPreset: String { t("机型预设", "Device Preset") }
    var identityBrand: String { t("品牌", "Brand") }
    var identityManufacturer: String { t("制造商", "Manufacturer") }
    var identityModel: String { t("型号", "Model") }
    var identityMIIT: String { t("入网型号", "MIIT Model") }
    var identityDevice: String { t("设备代号", "Device") }
    var identityProduct: String { t("产品代号", "Product") }
    var identitySerial: String { t("序列号", "Serial") }
    var identityIMEI: String { t("IMEI", "IMEI") }
    var identityIMSI: String { t("IMSI", "IMSI") }
    var identityICCID: String { t("ICCID", "ICCID") }
    var identityPhone: String { t("手机号", "Phone Number") }
    var identityAndroidID: String { t("Android ID", "Android ID") }
    var identityWiFiMAC: String { t("Wi-Fi MAC", "Wi-Fi MAC") }
    var identityBTMAC: String { t("蓝牙 MAC", "Bluetooth MAC") }
    var identityFingerprint: String { t("Build 指纹", "Build Fingerprint") }
    var identityGenerateIMEI: String { t("生成合法 IMEI", "Generate Valid IMEI") }
    var identityLuhnValid: String { t("Luhn 校验通过", "Luhn checksum valid") }
    var identityLuhnInvalid: String { t("Luhn 校验失败", "Luhn checksum invalid") }
    var identityImportMuMu: String { t("导入 MuMu 档案", "Import MuMu Profile") }
    var identityExportProfile: String { t("导出档案", "Export Profile") }
    var identityRestoreProfile: String { t("恢复档案", "Restore Profile") }
    var identityApply: String { t("写入身份", "Apply Identity") }
    var identityReset: String { t("重置身份", "Reset Identity") }
    var identityPersistHint: String {
        t(
            "通过 Magisk post-fs-data.d 持久化；重启后依然保持。",
            "Persisted through Magisk post-fs-data.d and survives reboots."
        )
    }
    var identityDisplayLanguage: String { t("系统显示语言 (System Display Language)", "System Display Language") }
    var identityDisplayLanguageNote: String {
        t(
            "时区与 GPS 自动跟随所选地区节点；为确保可操作性，系统显示语言默认仅限英文或中文。",
            "Timezone & GPS follow the selected region node; display language defaults strictly to English or Chinese for usability."
        )
    }
    var identityOverrideLocale: String {
        t("高级：强制指定其他语言 (Override with custom locale)", "Advanced: Override with custom locale")
    }
    var identityCustomLocalePlaceholder: String {
        t("自定义区域代码，例如 ko-KR / ja-JP / en-GB", "Custom BCP-47 locale, e.g. ko-KR / ja-JP / en-GB")
    }

    // MARK: Root & Modules

    var rootTitle: String { t("Root 与 Magisk 模块", "Root & Magisk Modules") }
    var rootSubtitle: String {
        t("rootAVD 自动备份 ramdisk.img.orig", "rootAVD with automatic ramdisk.img.orig backup")
    }
    var rootStatus: String { t("Root 状态", "Root Status") }
    var rootRooted: String { t("已 Root", "Rooted") }
    var rootNotRooted: String { t("未 Root", "Not Rooted") }
    var rootMagiskVersion: String { t("Magisk 版本", "Magisk Version") }
    var rootZygisk: String { t("Zygisk", "Zygisk") }
    var rootLSPosed: String { t("LSPosed", "LSPosed") }
    var rootShellAutoGrant: String { t("Shell 永久 su", "Permanent Shell su") }
    var rootRamdiskBackup: String { t("ramdisk 备份", "ramdisk Backup") }
    var rootInstallRootAVD: String { t("安装 Magisk Root", "Install Magisk Root") }
    var rootUninstall: String { t("卸载 Root", "Remove Root") }
    var rootModules: String { t("推荐模块", "Recommended Modules") }
    var rootInstalledModules: String { t("已安装模块", "Installed Modules") }
    var rootNoModules: String { t("尚未安装模块", "No modules installed") }
    var rootInstallModule: String { t("安装模块", "Install Module") }
    var rootRemoveModule: String { t("移除模块", "Remove Module") }
    var rootModuleEnabled: String { t("已启用", "Enabled") }
    var rootModuleDisabled: String { t("已停用", "Disabled") }
    var rootProtectedHint: String {
        t("受保护实例禁止执行 Root 操作。", "Root operations are disabled for protected instances.")
    }

    func moduleTitle(_ kind: RecommendedModuleKind) -> String {
        switch kind {
        case .magisk: return t("Magisk（rootAVD）", "Magisk (rootAVD)")
        case .zygisk: return t("Zygisk 运行时", "Zygisk Runtime")
        case .lsposed: return t("LSPosed（Zygisk）", "LSPosed (Zygisk)")
        case .systemCA: return t("系统 CA 注入", "System CA Injector")
        case .playIntegrityFix: return t("PlayIntegrityFix", "PlayIntegrityFix")
        case .shamiko: return t("Shamiko（隐藏 Root）", "Shamiko (Root Hiding)")
        case .fridaServer: return t("Frida Server（arm64）", "Frida Server (arm64)")
        }
    }

    func moduleSubtitle(_ kind: RecommendedModuleKind) -> String {
        switch kind {
        case .magisk:
            return t(
                "补丁 ramdisk，自动备份 ramdisk.img.orig 并永久授权 Shell su。",
                "Patch the ramdisk, back up ramdisk.img.orig, and permanently grant Shell su."
            )
        case .zygisk:
            return t("在 Magisk 设置数据库中启用 Zygisk。", "Enable Zygisk inside Magisk's settings database.")
        case .lsposed:
            return t(
                "面向 IMEI / SSL Pinning / 逆向的 Java 层 Xposed Hook。",
                "Java-layer Xposed hooks for IMEI, SSL pinning, and reverse engineering."
            )
        case .systemCA:
            return t(
                "将代理 CA 注入 Android 13 的 /system/etc/security/cacerts（14+ 使用 Conscrypt）。",
                "Inject the proxy CA into Android 13 /system/etc/security/cacerts (Conscrypt on 14+)."
            )
        case .playIntegrityFix:
            return t(
                "改善 Root 环境下的 Play Integrity / GMS 兼容性。",
                "Improve Play Integrity and GMS compatibility on rooted AVDs."
            )
        case .shamiko:
            return t(
                "通过 DenyList 对银行与社交 App 隐藏 Root。",
                "Hide root from sensitive banking and social apps via DenyList."
            )
        case .fridaServer:
            return t(
                "在 27042 端口运行动态插桩守护进程。",
                "Run the dynamic instrumentation daemon on port 27042."
            )
        }
    }

    // MARK: Network & IP

    var networkTitle: String { t("网络、固定 IP 与抓包", "Network, Fixed IP & Capture") }
    var networkSubtitle: String {
        t("解析宿主 Clash Party 节点并绑定单实例出口", "Parse host Clash Party nodes and bind a per-instance egress")
    }
    var networkBoundNode: String { t("绑定节点", "Bound Node") }
    var networkFallbackNode: String { t("回退节点", "Fallback Node") }
    var networkNoNode: String { t("未绑定节点", "No node bound") }
    var networkLiveEgress: String { t("实时出口", "Live Egress") }
    var networkRefreshEgress: String { t("刷新出口 IP", "Refresh Egress IP") }
    var networkCountry: String { t("国家 / 地区", "Country / Region") }
    var networkCity: String { t("城市", "City") }
    var networkThrottle: String { t("网络制式", "Network Profile") }
    var networkPacketCapture: String { t("抓包模式", "Packet Capture") }
    var networkCaptureEnabled: String { t("抓包已开启", "Capture Enabled") }
    var networkCaptureDisabled: String { t("抓包已关闭", "Capture Disabled") }
    var networkProxyHost: String { t("代理主机", "Proxy Host") }
    var networkProxyPort: String { t("代理端口", "Proxy Port") }
    var networkProxyScheme: String { t("协议", "Scheme") }
    var networkInstallCA: String { t("注入系统 CA", "Install System CA") }
    var networkHostRouting: String { t("宿主代理路由", "Host Proxy Routing") }
    var networkFrida: String { t("Frida Server", "Frida Server") }
    var networkFakeIPWarning: String {
        t(
            "宿主 Clash TUN 的 Fake-IP 会劫持容器内 UDP DNS，Clash 配置必须使用 IP 型 DoH。",
            "Host Clash TUN Fake-IP hijacks UDP DNS inside the AVD — always use IP-based DoH in Clash configs."
        )
    }
    var networkApplyNode: String { t("绑定并应用", "Bind & Apply") }
    var networkOpenClash: String { t("打开 Clash Party", "Open Clash Party") }
    var networkManualProxyTitle: String { t("手动输入自定义代理 (HTTP / SOCKS5)", "Manual Custom Proxy (HTTP / SOCKS5)") }
    var networkManualProxySubtitle: String {
        t("直连独立 HTTP 或 SOCKS5 代理并启用 Always-on VPN", "Bind a standalone HTTP or SOCKS5 proxy via Always-on VPN")
    }
    var networkManualProxyWarning: String {
        t(
            "⚠️ 不建议日常手动输入未知代理：请自行确认代理来源可信、出口 IP 纯净度与传输加密安全；密码仅写入本机 macOS Keychain，绝不存入 Git 或明文日志。",
            "⚠️ Manual entry of unknown proxies is not recommended for daily use: verify provider trust, IP cleanliness, and transport security. Passwords are stored strictly in macOS Keychain — never in Git or plaintext logs."
        )
    }
    var networkManualProxyApply: String { t("应用手动代理并验证出口 IP", "Apply Manual Proxy & Verify Egress IP") }
    var networkManualProxyParseURI: String { t("解析 URI", "Parse URI") }

    func networkProfileTitle(_ profile: NetworkThrottleProfile) -> String {
        switch profile {
        case .full: return t("Wi-Fi / 全速", "Wi-Fi / Full")
        case .lte: return t("5G / LTE", "5G / LTE")
        case .hsdpa: return t("4G / HSDPA", "4G / HSDPA")
        case .umts: return t("3G / UMTS", "3G / UMTS")
        case .edge: return t("2G / EDGE", "2G / EDGE")
        case .gprs: return t("慢速 / GPRS", "Slow / GPRS")
        }
    }

    func cityTitle(_ preset: CityGPSPreset) -> String {
        switch preset {
        case .seoul: return t("🇰🇷 首尔", "🇰🇷 Seoul")
        case .bristol: return t("🇬🇧 布里斯托", "🇬🇧 Bristol")
        case .austin: return t("🇺🇸 奥斯汀", "🇺🇸 Austin")
        case .tokyo: return t("🇯🇵 东京", "🇯🇵 Tokyo")
        case .singapore: return t("🇸🇬 新加坡", "🇸🇬 Singapore")
        case .london: return t("🇬🇧 伦敦", "🇬🇧 London")
        case .newYork: return t("🇺🇸 纽约", "🇺🇸 New York")
        }
    }

    // MARK: Toolkit & Logcat

    var toolkitTitle: String { t("开发者工具", "Developer Toolkit") }
    var toolkitSubtitle: String {
        t("剪贴板、APK、GPS、截图录制、Logcat 与 ADB", "Clipboard, APK, GPS, capture, Logcat, and ADB")
    }
    var toolkitClipboardSync: String { t("双向剪贴板同步", "Bidirectional Clipboard Sync") }
    var toolkitClipboardHint: String {
        t("支持中文 UTF-8 文本稳定粘贴。", "Reliable Chinese UTF-8 copy and paste.")
    }
    var toolkitDropAPK: String { t("拖入 APK / XAPK", "Drop APK / XAPK") }
    var toolkitDropAPKHint: String {
        t("直接拖放安装单包或 Split APK。", "Drag and drop single or split APK bundles to install.")
    }
    var toolkitInstallAPK: String { t("安装 APK", "Install APK") }
    var toolkitFileTransfer: String { t("文件互传", "File Transfer") }
    var toolkitScreenshot: String { t("截屏", "Screenshot") }
    var toolkitScreenRecord: String { t("录屏", "Screen Recording") }
    var toolkitVirtualGPS: String { t("虚拟 GPS", "Virtual GPS") }
    var toolkitMatchIPCity: String { t("匹配出口 IP 城市", "Match Egress IP City") }
    var toolkitBattery: String { t("电池模拟", "Battery Simulation") }
    var toolkitSensors: String { t("传感器", "Sensors") }
    var toolkitADBTerminal: String { t("ADB 终端", "ADB Terminal") }
    var toolkitAppManager: String { t("应用管理", "App Manager") }
    var toolkitSnapshots: String { t("快照", "Snapshots") }
    var toolkitCreateSnapshot: String { t("创建快照", "Create Snapshot") }
    var toolkitRestoreSnapshot: String { t("回滚快照", "Roll Back Snapshot") }
    var toolkitLogcatTitle: String { t("Logcat 实时日志", "Live Logcat") }
    var toolkitLogcatEmpty: String { t("暂无日志输出", "No log output yet") }
    var toolkitLogcatFilter: String { t("过滤标签或关键字…", "Filter tag or keyword…") }
    var toolkitLogcatClear: String { t("清空", "Clear") }
    var toolkitLogcatCopy: String { t("复制日志", "Copy Log") }
    var toolkitLogcatExport: String { t("导出日志", "Export Log") }
    var toolkitLogcatPause: String { t("暂停", "Pause") }
    var toolkitLogcatResume: String { t("继续", "Resume") }
    var toolkitLogcatLevel: String { t("级别", "Level") }
    var toolkitLogcatSearchEmpty: String { t("没有匹配的日志行", "No matching log lines") }

    // MARK: Creation Wizard

    var wizardTitle: String { t("按用途创建实例", "Create by Scenario") }
    var wizardSubtitle: String {
        t("四个预设覆盖日常、多账号、抓包与自动化", "Four presets for daily use, multi-account, capture, and automation")
    }
    var wizardChoosePreset: String { t("选择场景预设", "Choose a Preset") }
    var wizardPresetSubtitle: String {
        t("预设会自动填好 API、镜像、硬件与 Root/网络选项。", "Presets pre-fill API, image, hardware, root, and network options.")
    }
    var wizardHardwareTitle: String { t("硬件与显示", "Hardware & Display") }
    var wizardHardwareSubtitle: String { t("可基于预设微调每一项。", "Fine-tune every value after choosing a preset.") }
    var wizardIdentityTitle: String { t("设备身份", "Device Identity") }
    var wizardIdentitySubtitle: String {
        t("选择真实机型预设，或创建后再改机。", "Pick a real-device preset, or spoof identity after creation.")
    }
    var wizardRootNetworkTitle: String { t("Root 与网络", "Root & Network") }
    var wizardRootNetworkSubtitle: String {
        t("可选 Magisk Root、抓包 CA 与固定住宅 IP。", "Optionally add Magisk root, capture CA, and a fixed residential IP.")
    }
    var wizardReviewTitle: String { t("确认并创建", "Review & Create") }
    var wizardReviewSubtitle: String {
        t("创建过程会显示 SDK 下载与 AVD 构建进度。", "Provisioning streams SDK download and AVD build progress.")
    }
    var wizardName: String { t("实例名称", "Instance Name") }
    var wizardNamePlaceholder: String { t("例如 AVD_KR_Seoul", "e.g. AVD_KR_Seoul") }
    var wizardNameHint: String {
        t("仅允许字母、数字、下划线、点与连字符。", "Letters, digits, underscores, dots, and hyphens only.")
    }
    var wizardNameInvalid: String {
        t("名称无效，或与现有 AVD 重名。", "Name is invalid or already used by an existing AVD.")
    }
    var wizardScenario: String { t("场景", "Scenario") }
    var wizardAndroidVersion: String { t("Android 版本", "Android Version") }
    var wizardImageFlavor: String { t("镜像类型", "Image Flavor") }
    var wizardCPUCores: String { t("CPU 核心", "CPU Cores") }
    var wizardRAM: String { t("内存 (MB)", "Memory (MB)") }
    var wizardDisk: String { t("磁盘 (GB)", "Disk (GB)") }
    var wizardWidth: String { t("宽度", "Width") }
    var wizardHeight: String { t("高度", "Height") }
    var wizardDPI: String { t("DPI", "DPI") }
    var wizardFPS: String { t("FPS 上限", "FPS Cap") }
    var wizardGPU: String { t("GPU", "GPU") }
    var wizardDisableAnimations: String { t("关闭系统动画", "Disable System Animations") }
    var wizardDisableCameras: String { t("关闭虚拟摄像头", "Disable Virtual Cameras") }
    var wizardHeadless: String { t("无头启动", "Headless Launch") }
    var wizardRootWithMagisk: String { t("安装 Magisk Root", "Install Magisk Root") }
    var wizardBindNode: String { t("绑定 Clash 节点", "Bind Clash Node") }
    var wizardBindCity: String { t("匹配 GPS 城市", "Match GPS City") }
    var wizardPacketCapture: String { t("启用抓包与 CA 注入", "Enable Capture & CA Injection") }
    var wizardCreate: String { t("创建实例", "Create Instance") }
    var wizardCreating: String { t("正在创建…", "Creating…") }
    var wizardCreatingHint: String {
        t("正在下载镜像并构建 AVD，请保持窗口打开。", "Downloading the image and building the AVD — please keep this window open.")
    }
    var wizardBack: String { t("上一步", "Back") }
    var wizardNext: String { t("下一步", "Next") }
    var wizardClose: String { t("取消", "Cancel") }
    var wizardReviewSummary: String { t("配置摘要", "Configuration Summary") }
    var wizardEstimatedSize: String { t("预计磁盘占用", "Estimated Disk Usage") }
    var wizardDuplicateName: String { t("该名称已存在", "That name already exists") }
    var wizardProtectedName: String { t("受保护的 AVD 名称", "Protected AVD name") }

    func wizardStepTitle(_ step: NexusDroidWizardStep) -> String {
        switch step {
        case .preset: return wizardChoosePreset
        case .hardware: return wizardHardwareTitle
        case .identity: return wizardIdentityTitle
        case .rootNetwork: return wizardRootNetworkTitle
        case .review: return wizardReviewTitle
        }
    }

    func wizardStepSubtitle(_ step: NexusDroidWizardStep) -> String {
        switch step {
        case .preset: return wizardPresetSubtitle
        case .hardware: return wizardHardwareSubtitle
        case .identity: return wizardIdentitySubtitle
        case .rootNetwork: return wizardRootNetworkSubtitle
        case .review: return wizardReviewSubtitle
        }
    }

    func wizardStepCounter(_ step: NexusDroidWizardStep) -> String {
        t(
            "第 \(step.rawValue) / \(NexusDroidWizardStep.allCases.count) 步",
            "Step \(step.rawValue) of \(NexusDroidWizardStep.allCases.count)"
        )
    }

    func scenarioTitle(_ preset: ScenarioPreset) -> String {
        switch preset {
        case .lightweightGoogle: return t("轻量 Google / 多账号（推荐）", "Lightweight Google / Multi-Account")
        case .packetCapture: return t("抓包 / 逆向分析", "Packet Capture / Reverse Engineering")
        case .minimalAutomation: return t("极简自动化", "Minimal Automation")
        case .custom: return t("自定义高阶", "Custom Configuration")
        }
    }

    func scenarioSummary(_ preset: ScenarioPreset) -> String {
        switch preset {
        case .lightweightGoogle:
            return t(
                "Android 13 (Play Store) · 2 vCPU · 3 GB RAM · 720×1600@320dpi · 关闭动画与虚拟摄像头",
                "Android 13 (Play Store) · 2 vCPU · 3 GB RAM · 720×1600@320dpi · Animations & virtual cameras off"
            )
        case .packetCapture:
            return t(
                "Android 13 · Magisk + Zygisk + LSPosed · 系统 CA 注入 + 宿主代理 (10.0.2.2) + 可选 Frida",
                "Android 13 · Magisk + Zygisk + LSPosed · System CA injection + Host proxy (10.0.2.2) + optional Frida"
            )
        case .minimalAutomation:
            return t(
                "Android 13 · 2 vCPU · 2 GB RAM · 720×1280 · 支持无头运行与自动 ADB",
                "Android 13 · 2 vCPU · 2 GB RAM · 720×1280 · Headless-ready & auto-ADB"
            )
        case .custom:
            return t(
                "自由配置 Android 11–16、GMS/AOSP 镜像、CPU/内存/磁盘、分辨率、DPI 与 GPU 模式",
                "Full control over Android 11–16, GMS/AOSP flavor, CPU, RAM, disk, resolution, DPI, and GPU mode"
            )
        }
    }

    // MARK: Doctor & Settings

    var doctorTitle: String { t("环境诊断", "Environment Doctor") }
    var doctorSubtitle: String {
        t("检查 Android SDK、Java、ADB、模拟器与镜像。", "Check Android SDK, Java, ADB, emulator, and images.")
    }
    var doctorRun: String { t("运行诊断", "Run Diagnosis") }
    var doctorRunning: String { t("正在诊断…", "Running diagnosis…") }
    var doctorAllCriticalOK: String { t("所有关键项通过", "All critical checks passed") }
    var doctorIssuesFound: String { t("发现需要处理的问题", "Issues need attention") }
    var doctorSDK: String { t("Android SDK", "Android SDK") }
    var doctorJava: String { t("JAVA_HOME", "JAVA_HOME") }
    var doctorEmulator: String { t("模拟器", "Emulator") }
    var doctorADB: String { t("ADB", "ADB") }
    var doctorAVDs: String { t("AVD 列表", "AVD Inventory") }
    var doctorImages: String { t("已安装镜像", "Installed Images") }
    var doctorProtectedAVDs: String { t("受保护 AVD", "Protected AVDs") }
    var doctorFixHint: String { t("修复建议", "Suggested Fix") }
    var doctorCopyReport: String { t("复制诊断报告", "Copy Doctor Report") }
    var doctorNoImages: String { t("未检测到系统镜像", "No system images detected") }
    var doctorNotChecked: String { t("尚未运行诊断", "Diagnosis has not run yet") }
    var doctorOpenAndroidStudio: String { t("打开 Android Studio", "Open Android Studio") }
    var doctorOpenSDKFolder: String { t("打开 SDK 文件夹", "Reveal SDK Folder") }

    var settingsTitle: String { t("设置", "Settings") }
    var settingsSubtitle: String { t("外观、语言、默认预设与窗口行为", "Appearance, language, defaults, and window behavior") }
    var settingsAppearance: String { t("外观", "Appearance") }
    var settingsAppearanceSystem: String { t("跟随系统", "System") }
    var settingsAppearanceLight: String { t("浅色", "Light") }
    var settingsAppearanceDark: String { t("深色", "Dark") }
    var settingsLanguage: String { t("界面语言", "Interface Language") }
    var settingsLanguageHint: String {
        t("切换后立即生效，无需重启。", "Changes apply immediately without restarting.")
    }
    var settingsDefaultPreset: String { t("默认创建预设", "Default Creation Preset") }
    var settingsMenuBarExtra: String { t("菜单栏常驻入口", "Menu Bar Extra") }
    var settingsMenuBarExtraHint: String {
        t("在菜单栏保留快速启动与状态入口；主窗口仍在 Dock 中显示。", "Keep a quick-launch status item in the menu bar; the main window still appears in the Dock.")
    }
    var settingsLaunchAtLogin: String { t("登录时启动", "Launch at Login") }
    var settingsTelemetryInterval: String { t("遥测刷新间隔", "Telemetry Refresh Interval") }
    var settingsADBPath: String { t("自定义 ADB 路径", "Custom ADB Path") }
    var settingsSDKPath: String { t("Android SDK 路径", "Android SDK Path") }
    var settingsOpenConfigDir: String { t("打开配置目录", "Open Config Folder") }
    var settingsResetAll: String { t("恢复默认设置", "Reset All Settings") }
    var settingsVersion: String { t("版本", "Version") }
    var settingsBuild: String { t("构建", "Build") }
    var settingsAbout: String { t("关于", "About") }
    var settingsAboutBody: String {
        t(
            "Nexus Droid 是 Nexus 家族的原生 Android 工作站，基于 Google 官方 AVD 引擎。",
            "Nexus Droid is the Nexus family's native Android workstation, built on Google's official AVD engine."
        )
    }

    // MARK: Instance States / Core Enums

    func stateTitle(_ state: AVDState) -> String {
        switch state {
        case .stopped: return t("已停止", "Stopped")
        case .booting: return t("启动中", "Booting")
        case .running: return t("运行中", "Running")
        case .stopping: return t("正在停止", "Stopping")
        case .error: return t("异常", "Error")
        }
    }

    func gpuTitle(_ mode: GPUMode) -> String {
        switch mode {
        case .host: return t("宿主 Metal（推荐）", "Host Metal (Recommended)")
        case .auto: return t("自动", "Auto")
        case .swiftshaderIndirect: return t("SwiftShader（软件）", "SwiftShader (Software)")
        }
    }

    func imageTagTitle(_ tag: SystemImageTag) -> String {
        switch tag {
        case .googleApisPlaystore: return t("Google Play（GMS）", "Google Play (GMS)")
        case .googleApis: return t("Google APIs", "Google APIs")
        case .aospDefault: return t("AOSP 纯净版", "AOSP Pure")
        }
    }

    func errorTitle(_ error: NexusDroidError) -> String {
        switch error {
        case .protectedAVD: return t("受保护的 AVD", "Protected AVD")
        case .avdNotFound: return t("找不到 AVD", "AVD Not Found")
        case .avdAlreadyExists: return t("AVD 已存在", "AVD Already Exists")
        case .avdNotRunning: return t("AVD 未运行", "AVD Not Running")
        case .invalidAVDName: return t("AVD 名称无效", "Invalid AVD Name")
        case .pathTraversal: return t("路径越界拦截", "Path Containment Violation")
        case .baselineHashMismatch: return t("受保护资产完整性校验失败", "Protected Baseline Mismatch")
        case .confirmationRequired: return t("需要显式确认", "Confirmation Required")
        case .verificationFailed: return t("验收校验失败", "Verification Failed")
        case .sdkToolMissing: return t("缺少 SDK 工具", "SDK Tool Missing")
        case .processFailed: return t("命令执行失败", "Command Failed")
        case .processTimedOut: return t("命令超时", "Command Timed Out")
        case .invalidConfig: return t("配置无效", "Invalid Configuration")
        case .assetMissing: return t("缺少必需资源", "Missing Asset")
        case .sqliteFailure: return t("数据库操作失败", "Database Failure")
        case .proxyNodeNotFound: return t("找不到 Clash 节点", "Proxy Node Not Found")
        }
    }

    func provisioningStageTitle(_ stage: ProvisioningStage) -> String {
        switch stage {
        case .createAVD: return t("创建 AVD 与配置", "Create AVD")
        case .coldBoot: return t("冷启动并检测内存", "Cold Boot & RAM Check")
        case .rootAndShellSU: return t("隔离 Root 与 Shell SU", "Isolated Root & Shell SU")
        case .applyIdentity: return t("写入持久化设备身份", "Apply Device Identity")
        case .bindResidentialVPN: return t("绑定固定家宽 VPN", "Bind Residential VPN")
        case .alignGPS: return t("同步城市 GPS 定位", "Align City GPS")
        case .verifyClipboard: return t("校验双向 UTF-8 剪贴板", "Verify UTF-8 Clipboard")
        }
    }

    // MARK: Common Actions

    var actionCreate: String { t("创建", "Create") }
    var actionCancel: String { t("取消", "Cancel") }
    var actionSave: String { t("保存", "Save") }
    var actionDelete: String { t("删除", "Delete") }
    var actionRemove: String { t("移除", "Remove") }
    var actionClone: String { t("克隆", "Clone") }
    var actionStart: String { t("启动", "Start") }
    var actionStop: String { t("停止", "Stop") }
    var actionRestart: String { t("重启", "Restart") }
    var actionWipe: String { t("清除数据", "Wipe Data") }
    var actionOpen: String { t("打开", "Open") }
    var actionClose: String { t("关闭", "Close") }
    var actionRefresh: String { t("刷新", "Refresh") }
    var actionRetry: String { t("重试", "Retry") }
    var actionCopy: String { t("复制", "Copy") }
    var actionPaste: String { t("粘贴", "Paste") }
    var actionConfirm: String { t("确认", "Confirm") }
    var actionBrowse: String { t("浏览…", "Browse…") }
    var actionSearch: String { t("搜索", "Search") }
    var actionExport: String { t("导出", "Export") }
    var actionImport: String { t("导入", "Import") }
    var actionApply: String { t("应用", "Apply") }
    var actionReset: String { t("重置", "Reset") }
    var actionDone: String { t("完成", "Done") }
    var actionBack: String { t("返回", "Back") }
    var actionNext: String { t("下一步", "Next") }
    var actionContinue: String { t("继续", "Continue") }
    var actionRevealInFinder: String { t("在 Finder 中显示", "Reveal in Finder") }
    var actionLearnMore: String { t("了解更多", "Learn More") }

    var labelYes: String { t("是", "Yes") }
    var labelNo: String { t("否", "No") }
    var labelOK: String { t("好", "OK") }
    var labelUnknown: String { t("未知", "Unknown") }
    var labelLoading: String { t("加载中…", "Loading…") }
    var labelEnabled: String { t("已启用", "Enabled") }
    var labelDisabled: String { t("已停用", "Disabled") }
    var labelAvailable: String { t("可用", "Available") }
    var labelUnavailable: String { t("不可用", "Unavailable") }
    var labelWarning: String { t("警告", "Warning") }
    var labelError: String { t("错误", "Error") }
    var labelSuccess: String { t("成功", "Success") }
    var labelUnsavedChanges: String { t("有未保存的更改", "Unsaved changes") }
    var labelEmpty: String { t("暂无数据", "No data") }
    var labelNever: String { t("从未", "Never") }
    var labelRequired: String { t("必填", "Required") }
    var labelOptional: String { t("可选", "Optional") }
    var labelRecommended: String { t("推荐", "Recommended") }
    var labelExperimental: String { t("实验性", "Experimental") }

    func copies(_ count: Int) -> String {
        t("\(count) 份", "\(count) cop\(count == 1 ? "y" : "ies")")
    }
}

// MARK: - Static Convenience

extension L10n {
    /// Build strings for an explicit language (safe from background formatting code).
    nonisolated
    static func localizedStrings(for language: AppLanguage) -> DroidStrings {
        DroidStrings(language: language)
    }

    @MainActor
    static func tabTitle(_ tab: NexusDroidTab) -> String {
        strings.tabTitle(tab)
    }

    @MainActor
    static func tabSubtitle(_ tab: NexusDroidTab) -> String {
        strings.tabSubtitle(tab)
    }

    @MainActor
    static func stateTitle(_ state: AVDState) -> String {
        strings.stateTitle(state)
    }

    @MainActor
    static func scenarioTitle(_ preset: ScenarioPreset) -> String {
        strings.scenarioTitle(preset)
    }

    @MainActor
    static func scenarioSummary(_ preset: ScenarioPreset) -> String {
        strings.scenarioSummary(preset)
    }

    @MainActor
    static func wizardStepTitle(_ step: NexusDroidWizardStep) -> String {
        strings.wizardStepTitle(step)
    }
}
