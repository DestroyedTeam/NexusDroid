import CoreGraphics
import CryptoKit
import Foundation

// MARK: - Single Source of Version Truth (RELEASE-P2-01)

public enum NexusDroidVersion {
    public static let current = "0.2.2"
    public static let build = "1"
}

// MARK: - Protected AVD Guard, Name Validation, Path Containment & SHA-256 Baseline

public struct ProtectedAVDState: Codable, Equatable, Sendable {
    public let name: String
    public let protectionState: String
    public let iniSHA256: String?
    public let configSHA256: String?

    public init(name: String, protectionState: String, iniSHA256: String? = nil, configSHA256: String? = nil) {
        self.name = name
        self.protectionState = protectionState
        self.iniSHA256 = iniSHA256
        self.configSHA256 = configSHA256
    }
}

public struct ProtectedBaselineSnapshot: Codable, Equatable, Sendable {
    public let capturedAt: Date
    public let fileHashes: [String: String]
    public let existence: [String: Bool]
    public let backupBytes: [String: Data]

    public init(
        capturedAt: Date = Date(),
        fileHashes: [String: String],
        existence: [String: Bool] = [:],
        backupBytes: [String: Data] = [:]
    ) {
        self.capturedAt = capturedAt
        self.fileHashes = fileHashes
        self.existence = existence
        self.backupBytes = backupBytes
    }

    private enum CodingKeys: String, CodingKey { case capturedAt, fileHashes, existence, backupBytes }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        capturedAt = try c.decodeIfPresent(Date.self, forKey: .capturedAt) ?? Date()
        fileHashes = try c.decodeIfPresent([String: String].self, forKey: .fileHashes) ?? [:]
        existence = try c.decodeIfPresent([String: Bool].self, forKey: .existence)
            ?? Dictionary(uniqueKeysWithValues: fileHashes.keys.map { ($0, true) })
        backupBytes = try c.decodeIfPresent([String: Data].self, forKey: .backupBytes) ?? [:]
    }
}

public typealias ProtectedAssetBaseline = ProtectedBaselineSnapshot

public enum ProtectedAVDGuard {
    /// Default protected AVD names that Nexus Droid must NEVER modify, root, or delete.
    public static let defaultProtectedNames: Set<String> = [
        "Pixel_9_API_36_Daily"
    ]

    public static func isProtected(
        _ avdName: String,
        customProtected: Set<String> = [],
        unlockedNames: Set<String> = []
    ) -> Bool {
        let key = avdName.lowercased()
        if unlockedNames.contains(where: { $0.lowercased() == key }) {
            return false
        }
        return defaultProtectedNames.contains(where: { $0.lowercased() == key })
            || customProtected.contains(where: { $0.lowercased() == key })
    }

    /// Enforces strict AVD name validation (`^[A-Za-z0-9._-]{1,64}$`, blocking `.`, `..`, path separators).
    public static func validateAVDName(_ avdName: String) throws {
        guard !avdName.isEmpty,
              avdName.count <= 64,
              avdName != ".",
              avdName != "..",
              !avdName.contains(".."),
              !avdName.contains("/"),
              !avdName.contains("\\"),
              avdName.range(of: "^[A-Za-z0-9._-]+$", options: .regularExpression) != nil else {
            throw NexusDroidError.invalidAVDName(avdName)
        }
    }

    /// Verifies `childURL` resolves strictly inside `parentURL` (preventing symlink / `..` traversal — F-P1-003).
    public static func verifyContainment(childURL: URL, within parentURL: URL) throws -> URL {
        let resolvedParent = parentURL.standardizedFileURL.resolvingSymlinksInPath().path
        let resolvedChild = childURL.standardizedFileURL.resolvingSymlinksInPath().path
        let prefix = resolvedParent.hasSuffix("/") ? resolvedParent : resolvedParent + "/"
        guard resolvedChild == resolvedParent || resolvedChild.hasPrefix(prefix) else {
            throw NexusDroidError.pathTraversal("Path '\(resolvedChild)' escapes allowed directory '\(resolvedParent)'")
        }
        return URL(fileURLWithPath: resolvedChild)
    }

    public static func sha256Hex(of url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public static func captureProtectedBaseline(paths: SDKPaths, protectedNames: Set<String> = defaultProtectedNames) -> ProtectedBaselineSnapshot {
        var hashes: [String: String] = [:]
        var existence: [String: Bool] = [:]
        var backups: [String: Data] = [:]
        let fm = FileManager.default
        var names = protectedNames
        names.formUnion(MetadataStore(baseDirectory: paths.appSupportDir, avdHome: paths.avdHome).allProtectedAVDNames(in: paths.avdHome))
        func track(_ url: URL) {
            let exists = fm.fileExists(atPath: url.path)
            existence[url.path] = exists
            guard exists, let data = try? Data(contentsOf: url) else { return }
            backups[url.path] = data
            hashes[url.path] = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
        for name in names.sorted() {
            track(paths.avdHome.appendingPathComponent("\(name).ini"))
            track(paths.avdHome.appendingPathComponent("\(name).avd/config.ini"))
        }
        for img in SDKLocator.installedSystemImages(paths: paths) {
            let dir = paths.sdkRoot.appendingPathComponent("system-images/android-\(img.apiLevel)/\(img.tag)/\(img.abi)", isDirectory: true)
            track(dir.appendingPathComponent("ramdisk.img.orig"))
        }
        return ProtectedBaselineSnapshot(fileHashes: hashes, existence: existence, backupBytes: backups)
    }

    public static func verifyProtectedBaseline(_ baseline: ProtectedBaselineSnapshot) throws {
        var mismatch: (path: String, expected: String, actual: String)?
        var restoreFailures: [String] = []
        let trackedPaths = Set(baseline.existence.keys).union(baseline.fileHashes.keys)
        let fm = FileManager.default
        func restore(_ url: URL, existed: Bool, bytes: Data?) throws {
            if !existed {
                if fm.fileExists(atPath: url.path) { try fm.removeItem(at: url) }
                return
            }
            guard let bytes else { throw NexusDroidError.verificationFailed("No captured backup bytes for \(url.path)") }
            let staging = url.deletingLastPathComponent().appendingPathComponent(".baseline-restore-\(UUID().uuidString)")
            try bytes.write(to: staging, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: staging.path)
            if fm.fileExists(atPath: url.path) {
                _ = try fm.replaceItemAt(url, withItemAt: staging)
            } else {
                try fm.moveItem(at: staging, to: url)
            }
        }
        for path in trackedPaths.sorted() {
            let url = URL(fileURLWithPath: path)
            let expectedExists = baseline.existence[path] ?? (baseline.fileHashes[path] != nil)
            let actualExists = fm.fileExists(atPath: path)
            let expected = baseline.fileHashes[path] ?? "<MISSING>"
            let actual = actualExists ? ((try? sha256Hex(of: url)) ?? "<UNREADABLE>") : "<MISSING>"
            guard expectedExists == actualExists && (!expectedExists || actual == expected) else {
                mismatch = mismatch ?? (path, expected, actual)
                do {
                    try restore(url, existed: expectedExists, bytes: baseline.backupBytes[path])
                } catch {
                    restoreFailures.append("\(path): \(error.localizedDescription)")
                }
                continue
            }
        }
        if let mismatch {
            let actual = restoreFailures.isEmpty ? mismatch.actual : "\(mismatch.actual); restore failed: \(restoreFailures.joined(separator: "; "))"
            throw NexusDroidError.baselineHashMismatch(path: mismatch.path, expected: mismatch.expected, actual: actual)
        }
    }
}

// MARK: - Display Backend Mode (`UX-07` Native iPhone Mirroring Window Architecture)

/// Controls how the Android Emulator backend renders and exposes display output (`RFC-V0.2.2-MIRRORING-WINDOW`).
public enum DisplayBackendMode: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Default preferred mode: headless QEMU (`-no-window -gpu host`, zero Qt/WebEngine, zero Dock icon)
    /// rendered inside Nexus Droid's native AppKit `NSWindow` via VideoToolbox + scrcpy-server.
    case nativeMirroring = "native_mirroring"
    /// Automatic hot-fallback mode (`-qt-hide-window -gpu host`) when a legacy system image/snapshot
    /// cannot initialize host GPU under `-no-window`.
    case hiddenQtMirroring = "hidden_qt_mirroring"
    /// Explicit debug fallback launching Google's classic external Qt emulator window.
    case classicQtWindow = "classic_qt_window"

    public var id: String { rawValue }
}

public enum MirroringCloseBehavior: String, Codable, CaseIterable, Identifiable, Sendable {
    case hideKeepRunning
    case stopInstance

    public var id: String { rawValue }
}

public enum FlagSecurePreviewPolicy: String, Codable, CaseIterable, Identifiable, Sendable {
    case bannerPrompt
    case autoFallback
    case stayBlank

    public var id: String { rawValue }
}

public struct MirroringPreferences: Codable, Equatable, Sendable {
    public var displayBackend: DisplayBackendMode
    public var closeBehavior: MirroringCloseBehavior
    public var flagSecurePolicy: FlagSecurePreviewPolicy
    public var maxFPS: Int {
        didSet {
            let clamped = Self.clampFPS(maxFPS)
            if maxFPS != clamped {
                maxFPS = clamped
            }
        }
    }
    public var enableAudio: Bool
    public var throttleWhenOccluded: Bool
    public var showRightQuickRail: Bool

    public init(
        displayBackend: DisplayBackendMode = .nativeMirroring,
        closeBehavior: MirroringCloseBehavior = .hideKeepRunning,
        flagSecurePolicy: FlagSecurePreviewPolicy = .bannerPrompt,
        maxFPS: Int = 60,
        enableAudio: Bool = true,
        throttleWhenOccluded: Bool = true,
        showRightQuickRail: Bool = false
    ) {
        self.displayBackend = displayBackend
        self.closeBehavior = closeBehavior
        self.flagSecurePolicy = flagSecurePolicy
        self.maxFPS = Self.clampFPS(maxFPS)
        self.enableAudio = enableAudio
        self.throttleWhenOccluded = throttleWhenOccluded
        self.showRightQuickRail = showRightQuickRail
    }

    private static func clampFPS(_ fps: Int) -> Int {
        min(max(fps, 15), 120)
    }

    private enum CodingKeys: String, CodingKey {
        case displayBackend
        case closeBehavior
        case flagSecurePolicy
        case maxFPS
        case enableAudio
        case throttleWhenOccluded
        case showRightQuickRail
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            displayBackend: try c.decodeIfPresent(DisplayBackendMode.self, forKey: .displayBackend) ?? .nativeMirroring,
            closeBehavior: try c.decodeIfPresent(MirroringCloseBehavior.self, forKey: .closeBehavior) ?? .hideKeepRunning,
            flagSecurePolicy: try c.decodeIfPresent(FlagSecurePreviewPolicy.self, forKey: .flagSecurePolicy) ?? .bannerPrompt,
            maxFPS: try c.decodeIfPresent(Int.self, forKey: .maxFPS) ?? 60,
            enableAudio: try c.decodeIfPresent(Bool.self, forKey: .enableAudio) ?? true,
            throttleWhenOccluded: try c.decodeIfPresent(Bool.self, forKey: .throttleWhenOccluded) ?? true,
            showRightQuickRail: try c.decodeIfPresent(Bool.self, forKey: .showRightQuickRail) ?? false
        )
    }
}

public struct HoverRevealStateMachine: Equatable, Sendable {
    public static let topShellHeight: CGFloat = 38
    public static let phoneTopTriggerHeight: CGFloat = 28
    public static let immediateEdgeHeight: CGFloat = 10
    public static let topTriggerHeight: CGFloat = 36
    public static let exitHysteresisHeight: CGFloat = 46
    public static let hoverIntentDelayMs: Int = 120
    public static let exitDelayMs: Int = 1600

    public private(set) var isVisible: Bool
    public var isRevealLocked: Bool

    public enum Action: Equatable, Sendable {
        case none
        case showImmediately
        case scheduleShow(delayMs: Int)
        case cancelPendingShow
        case scheduleHide(delayMs: Int)
        case cancelPendingHide
        case hideImmediately
    }

    public init(isVisible: Bool = false, isRevealLocked: Bool = false) {
        self.isVisible = isVisible
        self.isRevealLocked = isRevealLocked
    }

    public mutating func handlePointerMoved(distanceFromTop: CGFloat, insideBounds: Bool) -> Action {
        guard insideBounds, distanceFromTop.isFinite else {
            return handlePointerExited()
        }
        // Negative values (-topShellHeight...0) represent pointer hover inside the upward-extending shell above the phone.
        if distanceFromTop <= Self.immediateEdgeHeight {
            if !isVisible {
                isVisible = true
                return .showImmediately
            } else {
                return .cancelPendingHide
            }
        }
        if distanceFromTop <= Self.topTriggerHeight {
            if !isVisible {
                return .scheduleShow(delayMs: Self.hoverIntentDelayMs)
            } else {
                return .cancelPendingHide
            }
        }
        if distanceFromTop > Self.exitHysteresisHeight {
            if isRevealLocked {
                return .cancelPendingHide
            }
            if isVisible {
                return .scheduleHide(delayMs: Self.exitDelayMs)
            } else {
                return .cancelPendingShow
            }
        }
        // Buffer zone (36 < distanceFromTop <= 46): hysteresis prevents flicker.
        if !isVisible {
            return .cancelPendingShow
        } else {
            return .cancelPendingHide
        }
    }

    public mutating func handlePointerExited() -> Action {
        if isRevealLocked {
            return .none
        }
        if isVisible {
            return .scheduleHide(delayMs: Self.exitDelayMs)
        } else {
            return .cancelPendingShow
        }
    }

    public mutating func handleLockChanged(_ locked: Bool) -> Action {
        isRevealLocked = locked
        if locked {
            if !isVisible {
                isVisible = true
                return .showImmediately
            } else {
                return .cancelPendingHide
            }
        }
        return .none
    }

    public mutating func commitScheduledShow() -> Bool {
        if !isVisible {
            isVisible = true
            return true
        }
        return false
    }

    public mutating func commitScheduledHide() -> Bool {
        if !isRevealLocked && isVisible {
            isVisible = false
            return true
        }
        return false
    }
}

// MARK: - Scenario Presets

public enum ScenarioPreset: String, Codable, CaseIterable, Identifiable, Sendable {
    case lightweightGoogle = "lightweight-google"
    case packetCapture = "packet-capture"
    case minimalAutomation = "minimal-automation"
    case custom = "custom"

    public var id: String { rawValue }

    public var displayNameEN: String {
        switch self {
        case .lightweightGoogle: return "Lightweight Google / Multi-Account"
        case .packetCapture: return "Packet Capture / Reverse Engineering"
        case .minimalAutomation: return "Minimal Automation"
        case .custom: return "Custom Configuration"
        }
    }

    public var displayNameZH: String {
        switch self {
        case .lightweightGoogle: return "轻量 Google / 多账号（推荐）"
        case .packetCapture: return "抓包 / 逆向分析"
        case .minimalAutomation: return "极简自动化"
        case .custom: return "自定义高阶"
        }
    }

    public var summaryZH: String {
        switch self {
        case .lightweightGoogle:
            return "Android 13 (Play Store) · 2 vCPU · 3 GB RAM · 720×1600@320dpi · 关闭动画与虚拟摄像头"
        case .packetCapture:
            return "Android 13 · Magisk + Zygisk + LSPosed · 系统 CA 注入 + 宿主机代理 (10.0.2.2) + 可选 Frida"
        case .minimalAutomation:
            return "Android 13 · 2 vCPU · 2 GB RAM · 720×1280 · 支持无头运行与自动 ADB"
        case .custom:
            return "自由配置 Android 11–16、GMS/AOSP 镜像、CPU/内存/磁盘、分辨率、DPI 与 GPU 模式"
        }
    }

    public var summaryEN: String {
        switch self {
        case .lightweightGoogle:
            return "Android 13 (Play Store) · 2 vCPU · 3 GB RAM · 720×1600@320dpi · Animations & virtual cameras off"
        case .packetCapture:
            return "Android 13 · Magisk + Zygisk + LSPosed · System CA injection + Host proxy (10.0.2.2) + Optional Frida"
        case .minimalAutomation:
            return "Android 13 · 2 vCPU · 2 GB RAM · 720×1280 · Headless-ready & auto-ADB"
        case .custom:
            return "Full control over Android 11–16, GMS/AOSP flavor, CPU, RAM, disk, resolution, DPI, and GPU mode"
        }
    }

    public var defaultHardware: HardwareSpec {
        switch self {
        case .lightweightGoogle:
            return HardwareSpec(
                apiLevel: 33,
                imageTag: .googleApisPlaystore,
                abi: "arm64-v8a",
                cpuCores: 2,
                ramMB: 3072,
                diskSizeGB: 12,
                screenWidth: 720,
                screenHeight: 1600,
                screenDPI: 320,
                fpsCap: 60,
                gpuMode: .host,
                disableAnimations: true,
                disableCameras: true,
                headless: false
            )
        case .packetCapture:
            return HardwareSpec(
                apiLevel: 33,
                imageTag: .googleApisPlaystore,
                abi: "arm64-v8a",
                cpuCores: 2,
                ramMB: 3072,
                diskSizeGB: 16,
                screenWidth: 720,
                screenHeight: 1600,
                screenDPI: 320,
                fpsCap: 60,
                gpuMode: .host,
                disableAnimations: true,
                disableCameras: true,
                headless: false
            )
        case .minimalAutomation:
            return HardwareSpec(
                apiLevel: 33,
                imageTag: .googleApisPlaystore,
                abi: "arm64-v8a",
                cpuCores: 2,
                ramMB: 2048,
                diskSizeGB: 8,
                screenWidth: 720,
                screenHeight: 1280,
                screenDPI: 320,
                fpsCap: 30,
                gpuMode: .host,
                disableAnimations: true,
                disableCameras: true,
                headless: true
            )
        case .custom:
            return HardwareSpec(
                apiLevel: 33,
                imageTag: .googleApisPlaystore,
                abi: "arm64-v8a",
                cpuCores: 4,
                ramMB: 4096,
                diskSizeGB: 16,
                screenWidth: 1080,
                screenHeight: 2400,
                screenDPI: 420,
                fpsCap: 60,
                gpuMode: .host,
                disableAnimations: false,
                disableCameras: false,
                headless: false
            )
        }
    }
}

public enum SystemImageTag: String, Codable, CaseIterable, Identifiable, Sendable {
    case googleApisPlaystore = "google_apis_playstore"
    case googleApis = "google_apis"
    case aospDefault = "default"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .googleApisPlaystore: return "Google Play (GMS)"
        case .googleApis: return "Google APIs"
        case .aospDefault: return "AOSP Pure"
        }
    }

    public var playStoreEnabled: Bool {
        self == .googleApisPlaystore
    }
}

public enum GPUMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case host = "host"
    case auto = "auto"
    case swiftshaderIndirect = "swiftshader_indirect"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .host: return "Host Metal (Recommended)"
        case .auto: return "Auto"
        case .swiftshaderIndirect: return "SwiftShader (Software)"
        }
    }
}

public struct HardwareSpec: Codable, Equatable, Sendable {
    public var apiLevel: Int
    public var imageTag: SystemImageTag
    public var abi: String
    public var cpuCores: Int
    /// Pure integer megabytes (e.g. 3072). NEVER serialized with trailing "M" in config.ini!
    public var ramMB: Int
    public var diskSizeGB: Int
    public var screenWidth: Int
    public var screenHeight: Int
    public var screenDPI: Int
    public var fpsCap: Int
    public var gpuMode: GPUMode
    public var disableAnimations: Bool
    public var disableCameras: Bool
    public var headless: Bool
    public var hardwareKeyboard: Bool

    public init(
        apiLevel: Int = 33,
        imageTag: SystemImageTag = .googleApisPlaystore,
        abi: String = "arm64-v8a",
        cpuCores: Int = 2,
        ramMB: Int = 3072,
        diskSizeGB: Int = 12,
        screenWidth: Int = 720,
        screenHeight: Int = 1600,
        screenDPI: Int = 320,
        fpsCap: Int = 60,
        gpuMode: GPUMode = .host,
        disableAnimations: Bool = true,
        disableCameras: Bool = true,
        headless: Bool = false,
        hardwareKeyboard: Bool = true
    ) {
        self.apiLevel = apiLevel
        self.imageTag = imageTag
        self.abi = abi
        self.cpuCores = cpuCores
        self.ramMB = ramMB
        self.diskSizeGB = diskSizeGB
        self.screenWidth = screenWidth
        self.screenHeight = screenHeight
        self.screenDPI = screenDPI
        self.fpsCap = fpsCap
        self.gpuMode = gpuMode
        self.disableAnimations = disableAnimations
        self.disableCameras = disableCameras
        self.headless = headless
        self.hardwareKeyboard = hardwareKeyboard
    }

    private enum CodingKeys: String, CodingKey {
        case apiLevel, imageTag, abi, cpuCores, ramMB, diskSizeGB, screenWidth, screenHeight, screenDPI, fpsCap
        case gpuMode, disableAnimations, disableCameras, headless, hardwareKeyboard
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            apiLevel: try c.decodeIfPresent(Int.self, forKey: .apiLevel) ?? 33,
            imageTag: try c.decodeIfPresent(SystemImageTag.self, forKey: .imageTag) ?? .googleApisPlaystore,
            abi: try c.decodeIfPresent(String.self, forKey: .abi) ?? "arm64-v8a",
            cpuCores: try c.decodeIfPresent(Int.self, forKey: .cpuCores) ?? 2,
            ramMB: try c.decodeIfPresent(Int.self, forKey: .ramMB) ?? 3072,
            diskSizeGB: try c.decodeIfPresent(Int.self, forKey: .diskSizeGB) ?? 12,
            screenWidth: try c.decodeIfPresent(Int.self, forKey: .screenWidth) ?? 720,
            screenHeight: try c.decodeIfPresent(Int.self, forKey: .screenHeight) ?? 1600,
            screenDPI: try c.decodeIfPresent(Int.self, forKey: .screenDPI) ?? 320,
            fpsCap: try c.decodeIfPresent(Int.self, forKey: .fpsCap) ?? 60,
            gpuMode: try c.decodeIfPresent(GPUMode.self, forKey: .gpuMode) ?? .host,
            disableAnimations: try c.decodeIfPresent(Bool.self, forKey: .disableAnimations) ?? true,
            disableCameras: try c.decodeIfPresent(Bool.self, forKey: .disableCameras) ?? true,
            headless: try c.decodeIfPresent(Bool.self, forKey: .headless) ?? false,
            hardwareKeyboard: try c.decodeIfPresent(Bool.self, forKey: .hardwareKeyboard) ?? true
        )
    }

    public var sdkPackageID: String {
        "system-images;android-\(apiLevel);\(imageTag.rawValue);\(abi)"
    }

    public var relativeSystemImageDir: String {
        "system-images/android-\(apiLevel)/\(imageTag.rawValue)/\(abi)/"
    }

    public var resolutionSummary: String {
        "\(screenWidth)×\(screenHeight) @ \(screenDPI)dpi"
    }

    /// Strict resource bounds validation (F-P2-004).
    public func validate() throws {
        guard (30...36).contains(apiLevel) else {
            throw NexusDroidError.invalidConfig("Unsupported Android API level \(apiLevel) (allowed: 30–36)")
        }
        guard (1...8).contains(cpuCores) else {
            throw NexusDroidError.invalidConfig("CPU cores \(cpuCores) out of range (allowed: 1–8)")
        }
        guard (1024...16384).contains(ramMB) else {
            throw NexusDroidError.invalidConfig("RAM \(ramMB) MB out of range (allowed: 1024–16384)")
        }
        guard (4...64).contains(diskSizeGB) else {
            throw NexusDroidError.invalidConfig("Disk size \(diskSizeGB) GB out of range (allowed: 4–64)")
        }
        guard (320...3840).contains(screenWidth), (480...4320).contains(screenHeight) else {
            throw NexusDroidError.invalidConfig("Resolution \(screenWidth)×\(screenHeight) out of supported range")
        }
        guard (120...640).contains(screenDPI) else {
            throw NexusDroidError.invalidConfig("DPI \(screenDPI) out of range (allowed: 120–640)")
        }
        guard (15...120).contains(fpsCap) else {
            throw NexusDroidError.invalidConfig("FPS cap \(fpsCap) out of range (allowed: 15–120)")
        }
    }
}

// MARK: - Device Identity & Spoofing

public enum PreferredDisplayLocale: String, Codable, CaseIterable, Identifiable, Sendable {
    case englishUS = "en-US"
    case chineseCN = "zh-CN"

    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .englishUS: return "English (United States)"
        case .chineseCN: return "简体中文（中国）"
        }
    }
}

public struct DeviceIdentity: Codable, Equatable, Sendable {
    public var presetID: String?
    public var brand: String
    public var manufacturer: String
    public var model: String
    public var device: String
    public var product: String
    public var miitModel: String
    public var imei: String
    public var imsi: String
    public var iccid: String
    public var phoneNumber: String
    public var serialNo: String
    public var androidID: String
    public var wifiMAC: String
    public var bluetoothMAC: String
    public var buildFingerprint: String
    public var region: String
    public var locale: String
    public var timezone: String
    public var allowNonDefaultLocale: Bool
    /// Optional: keep false by default on Play Store images unless user explicitly opts in
    public var spoofBuildFingerprint: Bool

    public init(
        presetID: String? = nil,
        brand: String,
        manufacturer: String,
        model: String,
        device: String,
        product: String,
        miitModel: String = "",
        imei: String,
        imsi: String = "",
        iccid: String = "",
        phoneNumber: String = "",
        serialNo: String = "",
        androidID: String = "",
        wifiMAC: String = "",
        bluetoothMAC: String = "",
        buildFingerprint: String = "",
        region: String = "Global",
        locale: String = "en-US",
        timezone: String = "UTC",
        spoofBuildFingerprint: Bool = false,
        allowNonDefaultLocale: Bool = false
    ) {
        self.presetID = presetID
        self.brand = brand
        self.manufacturer = manufacturer
        self.model = model
        self.device = device
        self.product = product
        self.miitModel = miitModel
        self.imei = imei
        self.imsi = imsi
        self.iccid = iccid
        self.phoneNumber = phoneNumber
        self.serialNo = serialNo
        self.androidID = androidID
        self.wifiMAC = wifiMAC
        self.bluetoothMAC = bluetoothMAC
        self.buildFingerprint = buildFingerprint
        self.region = region
        self.locale = locale
        self.timezone = timezone
        self.spoofBuildFingerprint = spoofBuildFingerprint
        self.allowNonDefaultLocale = allowNonDefaultLocale
    }

    private enum CodingKeys: String, CodingKey {
        case presetID, brand, manufacturer, model, device, product, miitModel
        case imei, imsi, iccid, phoneNumber, serialNo, androidID, wifiMAC, bluetoothMAC
        case buildFingerprint, region, locale, timezone, spoofBuildFingerprint, allowNonDefaultLocale
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.presetID = try c.decodeIfPresent(String.self, forKey: .presetID)
        self.brand = try c.decode(String.self, forKey: .brand)
        self.manufacturer = try c.decode(String.self, forKey: .manufacturer)
        self.model = try c.decode(String.self, forKey: .model)
        self.device = try c.decode(String.self, forKey: .device)
        self.product = try c.decode(String.self, forKey: .product)
        self.miitModel = try c.decodeIfPresent(String.self, forKey: .miitModel) ?? ""
        self.imei = try c.decode(String.self, forKey: .imei)
        self.imsi = try c.decodeIfPresent(String.self, forKey: .imsi) ?? ""
        self.iccid = try c.decodeIfPresent(String.self, forKey: .iccid) ?? ""
        self.phoneNumber = try c.decodeIfPresent(String.self, forKey: .phoneNumber) ?? ""
        self.serialNo = try c.decodeIfPresent(String.self, forKey: .serialNo) ?? ""
        self.androidID = try c.decodeIfPresent(String.self, forKey: .androidID) ?? ""
        self.wifiMAC = try c.decodeIfPresent(String.self, forKey: .wifiMAC) ?? ""
        self.bluetoothMAC = try c.decodeIfPresent(String.self, forKey: .bluetoothMAC) ?? ""
        self.buildFingerprint = try c.decodeIfPresent(String.self, forKey: .buildFingerprint) ?? ""
        self.region = try c.decodeIfPresent(String.self, forKey: .region) ?? "Global"
        self.locale = try c.decodeIfPresent(String.self, forKey: .locale) ?? "en-US"
        self.timezone = try c.decodeIfPresent(String.self, forKey: .timezone) ?? "UTC"
        self.spoofBuildFingerprint = try c.decodeIfPresent(Bool.self, forKey: .spoofBuildFingerprint) ?? false
        self.allowNonDefaultLocale = try c.decodeIfPresent(Bool.self, forKey: .allowNonDefaultLocale) ?? false
    }

    /// Strictly restricts Android display text language to English (`en-US`) or Simplified Chinese (`zh-CN`) (EB-003).
    /// Timezone, GPS, IP exit, and regional settings remain free to follow the bound city/node.
    public static func normalizedDisplayLocale(_ raw: String?, allowNonDefault: Bool = false) -> String {
        _ = allowNonDefault
        let value = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "-")
        if value == "zh" || value.hasPrefix("zh-") {
            return "zh-CN"
        }
        return "en-US"
    }

    public var displayTitle: String {
        if miitModel.isEmpty {
            return "\(brand) \(model)"
        }
        return "\(brand) \(model) (\(miitModel))"
    }
}

public struct DeviceModelPreset: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public let displayName: String
    public let brand: String
    public let manufacturer: String
    public let series: String
    public let model: String
    public let device: String
    public let product: String
    public let miitModel: String
    public let tacPrefix: String
    public let region: String
    public let buildFingerprint: String

    public init(
        id: String,
        displayName: String,
        brand: String,
        manufacturer: String,
        model: String,
        device: String,
        product: String,
        miitModel: String,
        tacPrefix: String,
        region: String,
        buildFingerprint: String,
        series: String = ""
    ) {
        self.id = id
        self.displayName = displayName
        self.brand = brand
        self.manufacturer = manufacturer
        self.series = series
        self.model = model
        self.device = device
        self.product = product
        self.miitModel = miitModel
        self.tacPrefix = tacPrefix
        self.region = region
        self.buildFingerprint = buildFingerprint
    }

    private enum CodingKeys: String, CodingKey {
        case id, displayName, brand, manufacturer, series, model, device, product, miitModel
        case tacPrefix, region, buildFingerprint
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.displayName = try container.decode(String.self, forKey: .displayName)
        self.brand = try container.decode(String.self, forKey: .brand)
        self.manufacturer = try container.decode(String.self, forKey: .manufacturer)
        self.series = try container.decodeIfPresent(String.self, forKey: .series) ?? ""
        self.model = try container.decode(String.self, forKey: .model)
        self.device = try container.decode(String.self, forKey: .device)
        self.product = try container.decode(String.self, forKey: .product)
        self.miitModel = try container.decode(String.self, forKey: .miitModel)
        self.tacPrefix = try container.decode(String.self, forKey: .tacPrefix)
        self.region = try container.decode(String.self, forKey: .region)
        self.buildFingerprint = try container.decode(String.self, forKey: .buildFingerprint)
    }
}

// MARK: - Network, Residential IP & Capture

public struct ClashProxyNode: Codable, Identifiable, Equatable, Sendable {
    public var id: String { name }
    public let name: String
    public let type: String
    public let server: String
    public let port: Int
    public let dialerProxy: String?
    public let isResidentialCandidate: Bool
    public let isGroupARelay: Bool
    public let isGroupBRelay: Bool
    public let rawFields: [String: String]
    public let alpn: [String]

    public init(
        name: String,
        type: String,
        server: String,
        port: Int,
        dialerProxy: String? = nil,
        isResidentialCandidate: Bool = false,
        isGroupARelay: Bool = false,
        isGroupBRelay: Bool = false,
        rawFields: [String: String] = [:],
        alpn: [String] = []
    ) {
        self.name = name
        self.type = type
        self.server = server
        self.port = port
        self.dialerProxy = dialerProxy
        self.isResidentialCandidate = isResidentialCandidate
        self.isGroupARelay = isGroupARelay
        self.isGroupBRelay = isGroupBRelay
        self.rawFields = rawFields
        self.alpn = alpn
    }

    public var suggestedCityPreset: CityGPSPreset? {
        let lower = name.lowercased()
        if lower.contains("seoul") || lower.contains("kr") || name.contains("🇰🇷") {
            return .seoul
        }
        if lower.contains("bristol") || lower.contains("uk") || lower.contains("london") || name.contains("🇬🇧") {
            return .bristol
        }
        if lower.contains("austin") || lower.contains("us") || name.contains("🇺🇸") {
            return .austin
        }
        if lower.contains("tokyo") || lower.contains("jp") || name.contains("🇯🇵") {
            return .tokyo
        }
        if lower.contains("singapore") || lower.contains("sg") || name.contains("🇸🇬") {
            return .singapore
        }
        return nil
    }
}

public enum ManualProxyScheme: String, Codable, CaseIterable, Identifiable, Sendable {
    case socks5
    case http

    public var id: String { rawValue }
}

/// Credentials are intentionally not Codable: passwords belong in macOS Keychain, never instance metadata.
public struct ManualProxyConfig: Equatable, Sendable {
    public var scheme: ManualProxyScheme
    public var host: String
    public var port: Int
    public var username: String?
    public var password: String?
    public var label: String?

    public init(
        scheme: ManualProxyScheme = .socks5,
        host: String,
        port: Int,
        username: String? = nil,
        password: String? = nil,
        label: String? = nil
    ) {
        self.scheme = scheme
        self.host = host
        self.port = port
        self.username = username
        self.password = password
        self.label = label
    }

    public var displayName: String {
        let name = label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? scheme.rawValue.uppercased() + " " + host + ":" + String(port) : name
    }

    public func validated() throws {
        let isControlScalar: (UnicodeScalar) -> Bool = { scalar in
            scalar.value < 0x20 || scalar.value == 0x7F || scalar.value == 0x85 || scalar.value == 0x2028 || scalar.value == 0x2029
        }
        guard !host.isEmpty,
              !host.unicodeScalars.contains(where: { $0.properties.isWhitespace || isControlScalar($0) }) else {
            throw NexusDroidError.invalidConfig("Manual proxy host must be non-empty and contain no whitespace, newlines, or control characters")
        }
        guard (1...65535).contains(port) else {
            throw NexusDroidError.invalidConfig("Manual proxy port must be between 1 and 65535")
        }
        for (fieldName, value) in [("username", username), ("password", password), ("label", label)] {
            if let value, value.unicodeScalars.contains(where: isControlScalar) {
                throw NexusDroidError.invalidConfig("Manual proxy \(fieldName) must not contain newlines or control characters")
            }
        }
    }
}

public struct ManualProxySummary: Codable, Equatable, Sendable {
    public let scheme: ManualProxyScheme
    public let host: String
    public let port: Int
    public let hasAuth: Bool
    public let username: String?
    public let updatedAt: Date

    public init(scheme: ManualProxyScheme, host: String, port: Int, hasAuth: Bool, username: String? = nil, updatedAt: Date = Date()) {
        self.scheme = scheme
        self.host = host
        self.port = port
        self.hasAuth = hasAuth
        self.username = username
        self.updatedAt = updatedAt
    }
}

public enum CityGPSPreset: String, Codable, CaseIterable, Identifiable, Sendable {
    case seoul
    case bristol
    case austin
    case tokyo
    case singapore
    case london
    case newYork

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .seoul: return "🇰🇷 Seoul"
        case .bristol: return "🇬🇧 Bristol"
        case .austin: return "🇺🇸 Austin"
        case .tokyo: return "🇯🇵 Tokyo"
        case .singapore: return "🇸🇬 Singapore"
        case .london: return "🇬🇧 London"
        case .newYork: return "🇺🇸 New York"
        }
    }

    public var latitude: Double {
        switch self {
        case .seoul: return 37.5665
        case .bristol: return 51.4545
        case .austin: return 30.2672
        case .tokyo: return 35.6762
        case .singapore: return 1.3521
        case .london: return 51.5074
        case .newYork: return 40.7128
        }
    }

    public var longitude: Double {
        switch self {
        case .seoul: return 126.9780
        case .bristol: return -2.5879
        case .austin: return -97.7431
        case .tokyo: return 139.6503
        case .singapore: return 103.8198
        case .london: return -0.1278
        case .newYork: return -74.0060
        }
    }

    public var timezone: String {
        switch self {
        case .seoul: return "Asia/Seoul"
        case .bristol, .london: return "Europe/London"
        case .austin: return "America/Chicago"
        case .tokyo: return "Asia/Tokyo"
        case .singapore: return "Asia/Singapore"
        case .newYork: return "America/New_York"
        }
    }

    public var expectedCountryCode: String {
        switch self {
        case .seoul: return "KR"
        case .bristol, .london: return "GB"
        case .austin, .newYork: return "US"
        case .tokyo: return "JP"
        case .singapore: return "SG"
        }
    }

    /// Display text language defaults strictly to `en-US` across all cities (EB-003);
    /// timezone, GPS, and expected country code still follow the bound city.
    public var defaultLocale: String {
        "en-US"
    }
}

public struct EgressStatus: Codable, Equatable, Sendable {
    public let ip: String
    public let country: String
    public let city: String
    public let org: String
    public let checkedAt: Date

    public init(ip: String, country: String, city: String = "", org: String = "", checkedAt: Date = Date()) {
        self.ip = ip
        self.country = country
        self.city = city
        self.org = org
        self.checkedAt = checkedAt
    }

    public var summary: String {
        let place = [city, country].filter { !$0.isEmpty }.joined(separator: ", ")
        return place.isEmpty ? ip : "\(ip) (\(place))"
    }
}

public struct PacketCaptureConfig: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var hostProxyHost: String
    public var hostProxyPort: Int
    public var installedCAHash: String?
    public var installedCALabel: String?

    public init(
        enabled: Bool = false,
        hostProxyHost: String = "10.0.2.2",
        hostProxyPort: Int = 9090,
        installedCAHash: String? = nil,
        installedCALabel: String? = nil
    ) {
        self.enabled = enabled
        self.hostProxyHost = hostProxyHost
        self.hostProxyPort = hostProxyPort
        self.installedCAHash = installedCAHash
        self.installedCALabel = installedCALabel
    }
}

public enum NetworkThrottleProfile: String, Codable, CaseIterable, Identifiable, Sendable {
    case full
    case lte
    case hsdpa
    case umts
    case edge
    case gprs

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .full: return "Wi-Fi / Full"
        case .lte: return "5G / LTE"
        case .hsdpa: return "4G / HSDPA"
        case .umts: return "3G / UMTS"
        case .edge: return "2G / EDGE"
        case .gprs: return "Slow / GPRS"
        }
    }

    public var emulatorSpeedArg: String { rawValue }
    public var emulatorDelayArg: String {
        switch self {
        case .full: return "none"
        case .lte: return "none"
        case .hsdpa: return "umts"
        case .umts: return "umts"
        case .edge: return "edge"
        case .gprs: return "gprs"
        }
    }
}

// MARK: - Root & Module Ecosystem

public struct MagiskModuleInfo: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let version: String
    public let author: String
    public let enabled: Bool

    public init(id: String, name: String, version: String = "", author: String = "", enabled: Bool = true) {
        self.id = id
        self.name = name
        self.version = version
        self.author = author
        self.enabled = enabled
    }
}

public enum RecommendedModuleKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case magisk
    case zygisk
    case lsposed
    case systemCA
    case playIntegrityFix
    case shamiko
    case fridaServer

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .magisk: return "Magisk (rootAVD)"
        case .zygisk: return "Zygisk Runtime"
        case .lsposed: return "LSPosed (Zygisk)"
        case .systemCA: return "System CA Injector"
        case .playIntegrityFix: return "PlayIntegrityFix"
        case .shamiko: return "Shamiko (Zygisk Hide)"
        case .fridaServer: return "Frida Server (arm64)"
        }
    }

    public var subtitle: String {
        switch self {
        case .magisk: return "Ramdisk patch with auto ramdisk.img.orig backup & permanent Shell su"
        case .zygisk: return "Enable Zygisk inside Magisk settings database"
        case .lsposed: return "Java-layer Xposed hooks for IMEI / SSL pinning / reverse engineering"
        case .systemCA: return "Inject proxy CA into /system/etc/security/cacerts (Android 13) or Conscrypt (14+)"
        case .playIntegrityFix: return "Improve Play Integrity / GMS compatibility on rooted AVDs"
        case .shamiko: return "Hide root from sensitive banking / social apps via DenyList"
        case .fridaServer: return "Dynamic instrumentation daemon on port 27042"
        }
    }
}

public struct RootStatus: Codable, Equatable, Sendable {
    public var isRooted: Bool
    public var magiskVersion: String?
    public var zygiskEnabled: Bool
    public var shellAutoGranted: Bool
    public var ramdiskBackupExists: Bool
    public var modules: [MagiskModuleInfo]

    public init(
        isRooted: Bool = false,
        magiskVersion: String? = nil,
        zygiskEnabled: Bool = false,
        shellAutoGranted: Bool = false,
        ramdiskBackupExists: Bool = false,
        modules: [MagiskModuleInfo] = []
    ) {
        self.isRooted = isRooted
        self.magiskVersion = magiskVersion
        self.zygiskEnabled = zygiskEnabled
        self.shellAutoGranted = shellAutoGranted
        self.ramdiskBackupExists = ramdiskBackupExists
        self.modules = modules
    }
}

// MARK: - Instance Runtime & Metadata

public enum InstanceState: String, Codable, Equatable, Sendable {
    case stopped
    case booting
    case running
    case stopping
    case error
}

public typealias AVDState = InstanceState

public struct HostProcessTelemetry: Codable, Equatable, Sendable {
    public let pid: Int32
    public let rssMB: Double
    public let physFootprintMB: Double
    public let cpuPercent: Double
    public let guestMemTotalMB: Int?
    public let grpcHeartbeat: Int64?

    public init(
        pid: Int32,
        rssMB: Double,
        physFootprintMB: Double? = nil,
        cpuPercent: Double,
        guestMemTotalMB: Int? = nil,
        grpcHeartbeat: Int64? = nil
    ) {
        self.pid = pid
        self.rssMB = rssMB
        self.physFootprintMB = physFootprintMB ?? rssMB
        self.cpuPercent = cpuPercent
        self.guestMemTotalMB = guestMemTotalMB
        self.grpcHeartbeat = grpcHeartbeat
    }
}

public struct SnapshotInfo: Codable, Identifiable, Equatable, Sendable {
    public var id: String { tag }
    public let tag: String
    public let sizeDescription: String
    public let createdAt: String

    public init(tag: String, sizeDescription: String = "", createdAt: String = "") {
        self.tag = tag
        self.sizeDescription = sizeDescription
        self.createdAt = createdAt
    }
}

public struct InstalledAppInfo: Codable, Identifiable, Equatable, Sendable {
    public var id: String { packageName }
    public let packageName: String
    public let apkPath: String

    public init(packageName: String, apkPath: String = "") {
        self.packageName = packageName
        self.apkPath = apkPath
    }
}

public struct SystemImageInfo: Codable, Identifiable, Equatable, Sendable {
    public var id: String { packageID }
    public let packageID: String
    public let apiLevel: Int
    public let tag: String
    public let abi: String
    public let isInstalled: Bool
    public let hasRamdiskBackup: Bool

    public init(
        packageID: String,
        apiLevel: Int,
        tag: String,
        abi: String,
        isInstalled: Bool,
        hasRamdiskBackup: Bool = false
    ) {
        self.packageID = packageID
        self.apiLevel = apiLevel
        self.tag = tag
        self.abi = abi
        self.isInstalled = isInstalled
        self.hasRamdiskBackup = hasRamdiskBackup
    }
}

// MARK: - Brand Icons & Display Naming

/// Recognizable default brand badges covering all 19 built-in device brands plus generic Android fallback.
public enum DeviceBrandIcon: String, Codable, CaseIterable, Identifiable, Sendable {
    case samsung
    case google
    case xiaomi
    case redmi
    case poco
    case oneplus
    case oppo
    case realme
    case vivo
    case iqoo
    case honor
    case huawei
    case sony
    case asus
    case motorola
    case nothing
    case meizu
    case nubia
    case redmagic
    case generic

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .samsung: return "Samsung"
        case .google: return "Google"
        case .xiaomi: return "Xiaomi"
        case .redmi: return "Redmi"
        case .poco: return "POCO"
        case .oneplus: return "OnePlus"
        case .oppo: return "OPPO"
        case .realme: return "realme"
        case .vivo: return "vivo"
        case .iqoo: return "iQOO"
        case .honor: return "HONOR"
        case .huawei: return "Huawei"
        case .sony: return "Sony"
        case .asus: return "ASUS"
        case .motorola: return "Motorola"
        case .nothing: return "Nothing"
        case .meizu: return "Meizu"
        case .nubia: return "nubia"
        case .redmagic: return "RedMagic"
        case .generic: return "Android"
        }
    }

    public var monogram: String {
        switch self {
        case .samsung: return "S"
        case .google: return "G"
        case .xiaomi: return "mi"
        case .redmi: return "R"
        case .poco: return "PO"
        case .oneplus: return "1+"
        case .oppo: return "OP"
        case .realme: return "rm"
        case .vivo: return "vi"
        case .iqoo: return "iQ"
        case .honor: return "HN"
        case .huawei: return "HW"
        case .sony: return "SN"
        case .asus: return "AS"
        case .motorola: return "M"
        case .nothing: return "N·"
        case .meizu: return "MZ"
        case .nubia: return "nb"
        case .redmagic: return "RM"
        case .generic: return "AD"
        }
    }

    public var accentHex: String {
        switch self {
        case .samsung: return "#1428A0"
        case .google: return "#4285F4"
        case .xiaomi: return "#FF6900"
        case .redmi: return "#E53935"
        case .poco: return "#FFD400"
        case .oneplus: return "#EB0028"
        case .oppo: return "#1EA85B"
        case .realme: return "#FFC915"
        case .vivo: return "#415FFF"
        case .iqoo: return "#FF9F0A"
        case .honor: return "#00A6E8"
        case .huawei: return "#CF0A2C"
        case .sony: return "#1E293B"
        case .asus: return "#00539B"
        case .motorola: return "#5C92FA"
        case .nothing: return "#D71921"
        case .meizu: return "#008CFF"
        case .nubia: return "#D92B2B"
        case .redmagic: return "#FF2A55"
        case .generic: return "#0EA5E9"
        }
    }

    public var foregroundHex: String {
        switch self {
        case .poco, .realme: return "#111827"
        default: return "#FFFFFF"
        }
    }

    /// Resolves the best matching brand icon from brand/presetID/model/avdName.
    public static func resolve(
        brand: String? = nil,
        presetID: String? = nil,
        model: String? = nil,
        avdName: String? = nil
    ) -> DeviceBrandIcon {
        let candidates = [brand, presetID, model, avdName]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        for text in candidates {
            if text.contains("redmagic") || text.contains("red magic") { return .redmagic }
            if text.contains("redmi") { return .redmi }
            if text.contains("poco") { return .poco }
            if text.contains("xiaomi") || text == "mi" { return .xiaomi }
            if text.contains("samsung") || text.contains("galaxy") { return .samsung }
            if text.contains("google") || text.contains("pixel") { return .google }
            if text.contains("oneplus") || text.contains("one plus") { return .oneplus }
            if text.contains("oppo") { return .oppo }
            if text.contains("realme") { return .realme }
            if text.contains("iqoo") { return .iqoo }
            if text.contains("vivo") { return .vivo }
            if text.contains("honor") { return .honor }
            if text.contains("huawei") { return .huawei }
            if text.contains("sony") || text.contains("xperia") { return .sony }
            if text.contains("asus") || text.contains("rog") || text.contains("zenfone") { return .asus }
            if text.contains("motorola") || text.contains("moto") { return .motorola }
            if text.contains("nothing") { return .nothing }
            if text.contains("meizu") { return .meizu }
            if text.contains("nubia") { return .nubia }
        }
        return .generic
    }
}

/// Persisted sidecar metadata per AVD in ~/Library/Application Support/NexusDroid/instances/<name>.json.
/// NEVER stores Clash credentials/passwords — only node names & non-secret preferences!
public struct InstanceMetadata: Codable, Equatable, Sendable {
    public var avdName: String
    public var displayName: String?
    public var customBrandIcon: DeviceBrandIcon?
    public var scenario: ScenarioPreset
    public var deviceIdentity: DeviceIdentity?
    public var boundProxyNode: String?
    public var fallbackProxyNode: String?
    public var boundCityPreset: CityGPSPreset?
    public var packetCapture: PacketCaptureConfig
    public var clipboardSyncEnabled: Bool
    public var networkProfile: NetworkThrottleProfile
    public var rootEnabled: Bool
    public var managedByNexusDroid: Bool
    public var notes: String
    public var createdAt: Date
    public var updatedAt: Date
    public var manualProxySummary: ManualProxySummary?

    public init(
        avdName: String,
        displayName: String? = nil,
        customBrandIcon: DeviceBrandIcon? = nil,
        scenario: ScenarioPreset = .lightweightGoogle,
        deviceIdentity: DeviceIdentity? = nil,
        boundProxyNode: String? = nil,
        fallbackProxyNode: String? = nil,
        boundCityPreset: CityGPSPreset? = nil,
        packetCapture: PacketCaptureConfig = PacketCaptureConfig(),
        clipboardSyncEnabled: Bool = true,
        networkProfile: NetworkThrottleProfile = .full,
        rootEnabled: Bool = false,
        managedByNexusDroid: Bool = false,
        notes: String = "",
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        manualProxySummary: ManualProxySummary? = nil
    ) {
        self.avdName = avdName
        self.displayName = Self.sanitizedDisplayName(displayName)
        self.customBrandIcon = customBrandIcon
        self.scenario = scenario
        self.deviceIdentity = deviceIdentity
        self.boundProxyNode = boundProxyNode
        self.fallbackProxyNode = fallbackProxyNode
        self.boundCityPreset = boundCityPreset
        self.packetCapture = packetCapture
        self.clipboardSyncEnabled = clipboardSyncEnabled
        self.networkProfile = networkProfile
        self.rootEnabled = rootEnabled
        self.managedByNexusDroid = managedByNexusDroid
        self.notes = notes
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.manualProxySummary = manualProxySummary
    }

    public static func sanitizedDisplayName(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let cleaned = raw
            .unicodeScalars
            .filter { $0.value >= 0x20 && $0.value != 0x7F && $0.value != 0x85 && $0.value != 0x2028 && $0.value != 0x2029 }
            .map(String.init)
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        return String(cleaned.prefix(64))
    }

    /// Resolves the user-facing display name:
    /// custom `displayName` -> model default (`Brand Model`) -> fallback `avdName`.
    public var resolvedDisplayName: String {
        if let custom = Self.sanitizedDisplayName(displayName) {
            return custom
        }
        if let id = deviceIdentity {
            let brand = id.brand.trimmingCharacters(in: .whitespacesAndNewlines)
            let model = id.model.trimmingCharacters(in: .whitespacesAndNewlines)
            if !brand.isEmpty && !model.isEmpty {
                return model.lowercased().hasPrefix(brand.lowercased()) ? model : "\(brand) \(model)"
            }
            if !model.isEmpty { return model }
            if !brand.isEmpty { return brand }
        }
        return avdName
    }

    /// Resolves the brand icon: optional custom override -> brand inferred from device identity or AVD name.
    public var resolvedBrandIcon: DeviceBrandIcon {
        if let customBrandIcon {
            return customBrandIcon
        }
        return DeviceBrandIcon.resolve(
            brand: deviceIdentity?.brand,
            presetID: deviceIdentity?.presetID,
            model: deviceIdentity?.model,
            avdName: avdName
        )
    }

    private enum CodingKeys: String, CodingKey {
        case avdName, displayName, customBrandIcon, scenario, deviceIdentity, boundProxyNode, fallbackProxyNode, boundCityPreset
        case packetCapture, clipboardSyncEnabled, networkProfile, rootEnabled, managedByNexusDroid, notes, createdAt, updatedAt, manualProxySummary
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.avdName = try c.decode(String.self, forKey: .avdName)
        self.displayName = Self.sanitizedDisplayName(try c.decodeIfPresent(String.self, forKey: .displayName))
        self.customBrandIcon = try c.decodeIfPresent(DeviceBrandIcon.self, forKey: .customBrandIcon)
        self.scenario = try c.decodeIfPresent(ScenarioPreset.self, forKey: .scenario) ?? .lightweightGoogle
        self.deviceIdentity = try c.decodeIfPresent(DeviceIdentity.self, forKey: .deviceIdentity)
        self.boundProxyNode = try c.decodeIfPresent(String.self, forKey: .boundProxyNode)
        self.fallbackProxyNode = try c.decodeIfPresent(String.self, forKey: .fallbackProxyNode)
        self.boundCityPreset = try c.decodeIfPresent(CityGPSPreset.self, forKey: .boundCityPreset)
        self.packetCapture = try c.decodeIfPresent(PacketCaptureConfig.self, forKey: .packetCapture) ?? PacketCaptureConfig()
        self.clipboardSyncEnabled = try c.decodeIfPresent(Bool.self, forKey: .clipboardSyncEnabled) ?? true
        self.networkProfile = try c.decodeIfPresent(NetworkThrottleProfile.self, forKey: .networkProfile) ?? .full
        self.rootEnabled = try c.decodeIfPresent(Bool.self, forKey: .rootEnabled) ?? false
        self.managedByNexusDroid = try c.decodeIfPresent(Bool.self, forKey: .managedByNexusDroid) ?? true
        self.notes = try c.decodeIfPresent(String.self, forKey: .notes) ?? ""
        self.createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        self.updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
        self.manualProxySummary = try c.decodeIfPresent(ManualProxySummary.self, forKey: .manualProxySummary)
    }
}

public struct AVDInstance: Codable, Identifiable, Equatable, Sendable {
    public var id: String { name }
    public let name: String
    public let avdDirectoryPath: String
    public let iniPath: String
    public let isProtected: Bool
    public var state: InstanceState
    public var adbSerial: String?
    public var consolePort: Int?
    public var hardware: HardwareSpec
    public var metadata: InstanceMetadata
    public var telemetry: HostProcessTelemetry?
    public var rootStatus: RootStatus
    public var egress: EgressStatus?
    public var lastErrorSummary: String?

    public var effectiveDisplayName: String {
        metadata.resolvedDisplayName
    }

    public var effectiveBrandIcon: DeviceBrandIcon {
        metadata.resolvedBrandIcon
    }

    public init(
        name: String,
        avdDirectoryPath: String,
        iniPath: String,
        isProtected: Bool,
        state: InstanceState = .stopped,
        adbSerial: String? = nil,
        consolePort: Int? = nil,
        hardware: HardwareSpec,
        metadata: InstanceMetadata,
        telemetry: HostProcessTelemetry? = nil,
        rootStatus: RootStatus = RootStatus(),
        egress: EgressStatus? = nil,
        lastErrorSummary: String? = nil
    ) {
        self.name = name
        self.avdDirectoryPath = avdDirectoryPath
        self.iniPath = iniPath
        self.isProtected = isProtected
        self.state = state
        self.adbSerial = adbSerial
        self.consolePort = consolePort
        self.hardware = hardware
        self.metadata = metadata
        self.telemetry = telemetry
        self.rootStatus = rootStatus
        self.egress = egress
        self.lastErrorSummary = lastErrorSummary
    }
}

// MARK: - Creation Request & Doctor Report

public struct AVDCreationRequest: Codable, Equatable, Sendable {
    public var name: String
    public var displayName: String?
    public var customBrandIcon: DeviceBrandIcon?
    public var scenario: ScenarioPreset
    public var hardware: HardwareSpec
    public var deviceIdentity: DeviceIdentity?
    public var boundProxyNode: String?
    public var fallbackProxyNode: String?
    public var boundCityPreset: CityGPSPreset?
    public var packetCapture: PacketCaptureConfig

    public init(
        name: String,
        displayName: String? = nil,
        customBrandIcon: DeviceBrandIcon? = nil,
        scenario: ScenarioPreset = .lightweightGoogle,
        hardware: HardwareSpec? = nil,
        deviceIdentity: DeviceIdentity? = nil,
        boundProxyNode: String? = nil,
        fallbackProxyNode: String? = nil,
        boundCityPreset: CityGPSPreset? = nil,
        packetCapture: PacketCaptureConfig = PacketCaptureConfig()
    ) {
        self.name = name
        self.displayName = InstanceMetadata.sanitizedDisplayName(displayName)
        self.customBrandIcon = customBrandIcon
        self.scenario = scenario
        self.hardware = hardware ?? scenario.defaultHardware
        self.deviceIdentity = deviceIdentity
        self.boundProxyNode = boundProxyNode
        self.fallbackProxyNode = fallbackProxyNode
        self.boundCityPreset = boundCityPreset
        self.packetCapture = packetCapture
    }
}

public struct DoctorReport: Codable, Equatable, Sendable {
    public struct CheckItem: Codable, Identifiable, Equatable, Sendable {
        public var id: String { name }
        public let name: String
        public let ok: Bool
        public let detail: String
        public init(name: String, ok: Bool, detail: String) {
            self.name = name
            self.ok = ok
            self.detail = detail
        }
    }

    public let checks: [CheckItem]
    public let installedImages: [SystemImageInfo]
    public let protectedAVDs: [String]
    public let sdkReady: Bool
    public let jbrDetected: Bool
    public let protectedAVDStates: [ProtectedAVDState]
    public var allCriticalOK: Bool { sdkReady && jbrDetected && checks.allSatisfy(\.ok) }

    public init(
        checks: [CheckItem],
        installedImages: [SystemImageInfo],
        protectedAVDs: [String],
        sdkReady: Bool = true,
        jbrDetected: Bool = true,
        protectedAVDStates: [ProtectedAVDState] = []
    ) {
        self.checks = checks
        self.installedImages = installedImages
        self.protectedAVDs = protectedAVDs
        self.sdkReady = sdkReady
        self.jbrDetected = jbrDetected
        self.protectedAVDStates = protectedAVDStates
    }
}

// MARK: - Errors

public enum NexusDroidError: LocalizedError, Sendable {
    case protectedAVD(String)
    case avdNotFound(String)
    case avdAlreadyExists(String)
    case avdNotRunning(String)
    case invalidAVDName(String)
    case pathTraversal(String)
    case baselineHashMismatch(path: String, expected: String, actual: String)
    case confirmationRequired(String)
    case verificationFailed(String)
    case sdkToolMissing(String)
    case processFailed(command: String, exitCode: Int32, stderr: String)
    case processTimedOut(command: String, seconds: TimeInterval)
    case invalidConfig(String)
    case assetMissing(String)
    case sqliteFailure(String)
    case proxyNodeNotFound(String)

    public var errorDescription: String? {
        switch self {
        case .protectedAVD(let name):
            return "Refusing destructive or mutating operation on protected AVD '\(name)'."
        case .avdNotFound(let name):
            return "AVD '\(name)' was not found."
        case .avdAlreadyExists(let name):
            return "AVD '\(name)' already exists."
        case .avdNotRunning(let name):
            return "AVD '\(name)' is not currently running."
        case .invalidAVDName(let name):
            return "Invalid AVD name '\(name)'. Use 1–64 letters, digits, underscores, dots, or hyphens without path separators."
        case .pathTraversal(let msg):
            return "Path containment violation: \(msg)"
        case .baselineHashMismatch(let path, let expected, let actual):
            return "Protected asset integrity mismatch for '\(path)': expected SHA-256 \(expected), got \(actual)"
        case .confirmationRequired(let op):
            return "Explicit confirmation required for dangerous operation: \(op) (pass --confirm-dangerous)"
        case .verificationFailed(let detail):
            return "Verification failed: \(detail)"
        case .sdkToolMissing(let tool):
            return "Android SDK tool missing: \(tool)"
        case .processFailed(let cmd, let code, let stderr):
            let trimmed = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return "Command failed (exit \(code)): \(cmd)\(trimmed.isEmpty ? "" : " — \(trimmed)")"
        case .processTimedOut(let cmd, let seconds):
            return "Command timed out after \(Int(seconds))s: \(cmd)"
        case .invalidConfig(let msg):
            return "Invalid configuration: \(msg)"
        case .assetMissing(let path):
            return "Required asset missing: \(path)"
        case .sqliteFailure(let msg):
            return "SQLite operation failed: \(msg)"
        case .proxyNodeNotFound(let name):
            return "Clash proxy node '\(name)' was not found in host or staged config."
        }
    }

    public static func commandFailed(command: String, exitCode: Int32, stderr: String) -> NexusDroidError {
        .processFailed(command: command, exitCode: exitCode, stderr: stderr)
    }
}
