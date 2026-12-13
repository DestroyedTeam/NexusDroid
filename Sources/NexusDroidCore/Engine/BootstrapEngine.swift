import CryptoKit
import Darwin
import Foundation
import Synchronization
import SystemConfiguration

// MARK: - Phase / errors

/// Unified bootstrap finite-state-machine phases shared by GUI wizard and CLI (`bootstrap` / `doctor --fix`).
public enum BootstrapPhase: String, Codable, Sendable, CaseIterable {
    case auditing
    case needsBootstrap
    case planning
    case installingJRE
    case installingCmdlineTools
    case acceptingLicenses
    case installingSDKPackages
    case installingSystemImage
    case ready
    case cancelled
    case failed
}

public enum BootstrapError: LocalizedError, Sendable, Equatable {
    case invalidProxy(String)
    case invalidOption(String)
    case insecureURL(String)
    case disallowedHost(String)
    case invalidMetadata(String)
    case integrityMismatch(String)
    case unsafeArchive(String)
    case extractionFailed(String)
    case downloadFailed(String)
    case insufficientDiskSpace(requiredBytes: Int64, availableBytes: Int64)
    case toolMissing(String)
    case processFailed(command: String, exitCode: Int32, output: String)
    case processTimedOut(command: String, seconds: Int)
    case javaVerificationFailed(String)
    case alreadyRunning

    public var errorDescription: String? {
        let raw: String
        switch self {
        case .invalidProxy(let msg):
            raw = "Invalid proxy: \(msg)"
        case .invalidOption(let msg):
            raw = "Invalid bootstrap option: \(msg)"
        case .insecureURL(let msg):
            raw = "Refusing non-HTTPS URL: \(msg)"
        case .disallowedHost(let msg):
            raw = "Refusing download host outside the allow-list: \(msg)"
        case .invalidMetadata(let msg):
            raw = "Invalid upstream metadata: \(msg)"
        case .integrityMismatch(let msg):
            raw = "Integrity verification failed: \(msg)"
        case .unsafeArchive(let msg):
            raw = "Unsafe archive rejected: \(msg)"
        case .extractionFailed(let msg):
            raw = "Archive extraction failed: \(msg)"
        case .downloadFailed(let msg):
            raw = "Download failed: \(msg)"
        case .insufficientDiskSpace(let required, let available):
            let fmt = ByteCountFormatter()
            let availableText = available < 0 ? "unknown" : fmt.string(fromByteCount: available)
            raw = "Insufficient disk space: \(fmt.string(fromByteCount: required)) required, \(availableText) available."
        case .toolMissing(let msg):
            raw = "Required tool missing: \(msg)"
        case .processFailed(let command, let exitCode, let output):
            raw = "Command failed (exit \(exitCode)): \(command)\n\(output)"
        case .processTimedOut(let command, let seconds):
            raw = "Command timed out after \(seconds)s: \(command)"
        case .javaVerificationFailed(let msg):
            raw = "Java runtime verification failed: \(msg)"
        case .alreadyRunning:
            raw = "A bootstrap run is already in progress."
        }
        return SecretRedactor.redact(raw)
    }
}

// MARK: - Proxy

/// Validated outbound proxy used for downloads (`URLSession`) and `sdkmanager` (`--proxy*` / `JAVA_OPTS`).
/// `http` and `https` both denote an HTTP CONNECT proxy; `socks5` (alias `socks5h`) a SOCKS v5 proxy.
/// Credentials are intentionally unsupported (never forwarded or displayed).
public struct BootstrapProxyConfig: Codable, Equatable, Sendable {
    public let scheme: String
    public let host: String
    public let port: Int

    public static let supportedSchemes: Set<String> = ["http", "https", "socks5"]

    public init(scheme: String, host: String, port: Int) throws {
        if Self.containsControlCharacters(scheme) || Self.containsControlCharacters(host) {
            throw BootstrapError.invalidProxy("control characters are not allowed")
        }
        var normalizedScheme = scheme.lowercased()
        if normalizedScheme == "socks5h" { normalizedScheme = "socks5" }
        guard Self.supportedSchemes.contains(normalizedScheme) else {
            throw BootstrapError.invalidProxy("unsupported scheme '\(scheme)' (use http, https or socks5)")
        }
        guard (1...65535).contains(port) else {
            throw BootstrapError.invalidProxy("port \(port) is outside 1...65535")
        }
        self.scheme = normalizedScheme
        self.host = try Self.validatedHost(host)
        self.port = port
    }

    private enum CodingKeys: String, CodingKey {
        case scheme, host, port
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            scheme: container.decode(String.self, forKey: .scheme),
            host: container.decode(String.self, forKey: .host),
            port: container.decode(Int.self, forKey: .port)
        )
    }

    /// Parses `scheme://host:port` or bare `host:port` (defaults to `http`). Rejects CR/LF/control characters,
    /// whitespace, credentials, paths/query/fragment, missing or out-of-range ports and unsupported schemes.
    public static func parse(_ raw: String) throws -> BootstrapProxyConfig {
        guard !containsControlCharacters(raw) else {
            throw BootstrapError.invalidProxy("control characters (CR/LF/etc.) are not allowed")
        }
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { throw BootstrapError.invalidProxy("empty value") }
        guard !trimmed.contains(where: { $0.isWhitespace }) else {
            throw BootstrapError.invalidProxy("whitespace is not allowed")
        }
        let candidate = trimmed.contains("://") ? trimmed : "http://\(trimmed)"
        guard let components = URLComponents(string: candidate), let scheme = components.scheme else {
            throw BootstrapError.invalidProxy("unparseable proxy URL")
        }
        guard components.user == nil, components.password == nil else {
            throw BootstrapError.invalidProxy("credentials in proxy URLs are not supported")
        }
        guard components.query == nil, components.fragment == nil,
              components.path.isEmpty || components.path == "/" else {
            throw BootstrapError.invalidProxy("proxy URL must not contain a path, query or fragment")
        }
        guard let host = components.host, !host.isEmpty else {
            throw BootstrapError.invalidProxy("missing host")
        }
        guard let port = components.port else {
            throw BootstrapError.invalidProxy("missing or invalid port")
        }
        return try BootstrapProxyConfig(scheme: scheme, host: host, port: port)
    }

    /// Order: `HTTPS_PROXY`, `https_proxy`, `ALL_PROXY`, `all_proxy`, then macOS system proxies
    /// (`SCDynamicStoreCopyProxies`: HTTPS → HTTP → SOCKS). Invalid values are skipped.
    public static func detectFromEnvironmentOrSystem(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        includeSystemProxies: Bool = true
    ) -> BootstrapProxyConfig? {
        for key in ["HTTPS_PROXY", "https_proxy", "ALL_PROXY", "all_proxy"] {
            guard let value = environment[key], !value.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            if let config = try? parse(value) { return config }
        }
        guard includeSystemProxies,
              let settings = SCDynamicStoreCopyProxies(nil) as? [String: Any] else {
            return nil
        }
        return fromSystemProxySettings(settings)
    }

    /// Maps an `SCDynamicStoreCopyProxies`-shaped dictionary (HTTPS → HTTP → SOCKS) to a config.
    public static func fromSystemProxySettings(_ settings: [String: Any]) -> BootstrapProxyConfig? {
        func entry(_ enableKey: CFString, _ hostKey: CFString, _ portKey: CFString, scheme: String) -> BootstrapProxyConfig? {
            guard (settings[enableKey as String] as? NSNumber)?.intValue == 1,
                  let host = settings[hostKey as String] as? String,
                  let port = (settings[portKey as String] as? NSNumber)?.intValue else {
                return nil
            }
            return try? BootstrapProxyConfig(scheme: scheme, host: host, port: port)
        }
        return entry(kSCPropNetProxiesHTTPSEnable, kSCPropNetProxiesHTTPSProxy, kSCPropNetProxiesHTTPSPort, scheme: "http")
            ?? entry(kSCPropNetProxiesHTTPEnable, kSCPropNetProxiesHTTPProxy, kSCPropNetProxiesHTTPPort, scheme: "http")
            ?? entry(kSCPropNetProxiesSOCKSEnable, kSCPropNetProxiesSOCKSProxy, kSCPropNetProxiesSOCKSPort, scheme: "socks5")
    }

    /// `sdkmanager` proxy flags (HTTP/HTTPS proxies only; SOCKS goes through `javaOptsValue`).
    public var sdkManagerArguments: [String] {
        switch scheme {
        case "http", "https":
            return ["--proxy=http", "--proxy_host=\(host)", "--proxy_port=\(port)"]
        default:
            return []
        }
    }

    /// `JAVA_OPTS` value for SOCKS proxies; `nil` for HTTP/HTTPS.
    public var javaOptsValue: String? {
        guard scheme == "socks5" else { return nil }
        return "-DsocksProxyHost=\(host) -DsocksProxyPort=\(port)"
    }

    public var displayString: String {
        let hostPart = host.contains(":") ? "[\(host)]" : host
        return "\(scheme)://\(hostPart):\(port)"
    }

    /// `URLSessionConfiguration.connectionProxyDictionary` equivalent.
    var urlSessionProxyDictionary: [AnyHashable: Any] {
        switch scheme {
        case "socks5":
            return [
                kSCPropNetProxiesSOCKSEnable as String: 1,
                kSCPropNetProxiesSOCKSProxy as String: host,
                kSCPropNetProxiesSOCKSPort as String: port
            ]
        default:
            return [
                kSCPropNetProxiesHTTPEnable as String: 1,
                kSCPropNetProxiesHTTPProxy as String: host,
                kSCPropNetProxiesHTTPPort as String: port,
                kSCPropNetProxiesHTTPSEnable as String: 1,
                kSCPropNetProxiesHTTPSProxy as String: host,
                kSCPropNetProxiesHTTPSPort as String: port
            ]
        }
    }

    static func containsControlCharacters(_ value: String) -> Bool {
        value.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }

    private static func validatedHost(_ raw: String) throws -> String {
        var host = raw.lowercased()
        if host.hasPrefix("["), host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        guard !host.isEmpty, host.count <= 253 else {
            throw BootstrapError.invalidProxy("invalid host length")
        }
        guard !host.hasPrefix("-"), !host.hasPrefix(".") else {
            throw BootstrapError.invalidProxy("host must not start with '-' or '.'")
        }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789.-:")
        guard host.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            throw BootstrapError.invalidProxy("host contains unsupported characters")
        }
        return host
    }
}

// MARK: - Descriptors / options / plan / events

public struct JREPackageDescriptor: Codable, Equatable, Sendable {
    public let releaseName: String
    public let fileName: String
    public let downloadURL: String
    public let expectedSizeBytes: Int64
    public let expectedSHA256: String

    public init(releaseName: String, fileName: String, downloadURL: String, expectedSizeBytes: Int64, expectedSHA256: String) {
        self.releaseName = releaseName
        self.fileName = fileName
        self.downloadURL = downloadURL
        self.expectedSizeBytes = expectedSizeBytes
        self.expectedSHA256 = expectedSHA256
    }
}

public struct CmdlineToolsDescriptor: Codable, Equatable, Sendable {
    public let versionLabel: String
    public let downloadURL: String
    public let expectedSizeBytes: Int64
    public let expectedSHA1: String?
    public let expectedSHA256: String?

    public init(versionLabel: String, downloadURL: String, expectedSizeBytes: Int64, expectedSHA1: String?, expectedSHA256: String?) {
        self.versionLabel = versionLabel
        self.downloadURL = downloadURL
        self.expectedSizeBytes = expectedSizeBytes
        self.expectedSHA1 = expectedSHA1
        self.expectedSHA256 = expectedSHA256
    }
}

public struct BootstrapOptions: Codable, Equatable, Sendable {
    public static let defaultSystemImagePackage = "system-images;android-33;google_apis_playstore;arm64-v8a"
    public static let defaultMinimumFreeBytesForImage: Int64 = 8 * 1024 * 1024 * 1024

    public var sdkRootOverride: String?
    public var includeSystemImage: Bool
    public var systemImagePackage: String
    public var proxyURL: String?
    /// Optional HTTPS mirror base for the cmdline-tools archive; the official checksum is still enforced.
    public var mirrorBaseURL: String?
    public var minimumFreeBytesForImage: Int64
    /// Never overwrites existing valid components unless `true`.
    public var forceReinstall: Bool

    public init(
        sdkRootOverride: String? = nil,
        includeSystemImage: Bool = true,
        systemImagePackage: String = BootstrapOptions.defaultSystemImagePackage,
        proxyURL: String? = nil,
        mirrorBaseURL: String? = nil,
        minimumFreeBytesForImage: Int64 = BootstrapOptions.defaultMinimumFreeBytesForImage,
        forceReinstall: Bool = false
    ) {
        self.sdkRootOverride = sdkRootOverride
        self.includeSystemImage = includeSystemImage
        self.systemImagePackage = systemImagePackage
        self.proxyURL = proxyURL
        self.mirrorBaseURL = mirrorBaseURL
        self.minimumFreeBytesForImage = minimumFreeBytesForImage
        self.forceReinstall = forceReinstall
    }

    private enum CodingKeys: String, CodingKey {
        case sdkRootOverride, includeSystemImage, systemImagePackage, proxyURL, mirrorBaseURL
        case minimumFreeBytesForImage, forceReinstall
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            sdkRootOverride: try c.decodeIfPresent(String.self, forKey: .sdkRootOverride),
            includeSystemImage: try c.decodeIfPresent(Bool.self, forKey: .includeSystemImage) ?? true,
            systemImagePackage: try c.decodeIfPresent(String.self, forKey: .systemImagePackage)
                ?? BootstrapOptions.defaultSystemImagePackage,
            proxyURL: try c.decodeIfPresent(String.self, forKey: .proxyURL),
            mirrorBaseURL: try c.decodeIfPresent(String.self, forKey: .mirrorBaseURL),
            minimumFreeBytesForImage: try c.decodeIfPresent(Int64.self, forKey: .minimumFreeBytesForImage)
                ?? BootstrapOptions.defaultMinimumFreeBytesForImage,
            forceReinstall: try c.decodeIfPresent(Bool.self, forKey: .forceReinstall) ?? false
        )
    }
}

public struct BootstrapPlanItem: Codable, Equatable, Sendable, Identifiable {
    public static let actionReuse = "reuse"
    public static let actionInstall = "install"
    public static let actionSkip = "skip"

    public let id: String
    public let title: String
    /// `"reuse"`, `"install"` or `"skip"`.
    public let action: String
    public let estimatedMB: Int
    public let detail: String

    public init(id: String, title: String, action: String, estimatedMB: Int, detail: String) {
        self.id = id
        self.title = title
        self.action = action
        self.estimatedMB = estimatedMB
        self.detail = detail
    }
}

public struct BootstrapPlan: Codable, Equatable, Sendable {
    public let items: [BootstrapPlanItem]
    public let needsBootstrap: Bool
    public let missingRequiredCount: Int
    /// `-1` when the volume capacity could not be determined.
    public let availableDiskBytes: Int64
    public let minimumRequiredDiskBytes: Int64
    public let diskSpaceSufficient: Bool
    public let sdkRoot: String
    public let javaHome: String?
    public let detectedProxy: String?
    public let totalEstimatedDownloadMB: Int

    public init(
        items: [BootstrapPlanItem],
        needsBootstrap: Bool,
        missingRequiredCount: Int,
        availableDiskBytes: Int64,
        minimumRequiredDiskBytes: Int64,
        diskSpaceSufficient: Bool,
        sdkRoot: String,
        javaHome: String?,
        detectedProxy: String?,
        totalEstimatedDownloadMB: Int
    ) {
        self.items = items
        self.needsBootstrap = needsBootstrap
        self.missingRequiredCount = missingRequiredCount
        self.availableDiskBytes = availableDiskBytes
        self.minimumRequiredDiskBytes = minimumRequiredDiskBytes
        self.diskSpaceSufficient = diskSpaceSufficient
        self.sdkRoot = sdkRoot
        self.javaHome = javaHome
        self.detectedProxy = detectedProxy
        self.totalEstimatedDownloadMB = totalEstimatedDownloadMB
    }

    public func item(_ id: String) -> BootstrapPlanItem? {
        items.first { $0.id == id }
    }
}

public struct BootstrapProgressEvent: Codable, Equatable, Sendable {
    public let phase: BootstrapPhase
    /// 1-based step (1 JRE, 2 cmdline-tools, 3 licenses, 4 SDK packages, 5 system image, 6 verify); 0 = audit.
    public let stepIndex: Int
    public let totalSteps: Int
    /// Overall progress across all steps, `0.0...1.0`.
    public let fraction: Double
    public let message: String
    public let bytesDownloaded: Int64?
    public let bytesTotal: Int64?

    public init(
        phase: BootstrapPhase,
        stepIndex: Int,
        totalSteps: Int,
        fraction: Double,
        message: String,
        bytesDownloaded: Int64? = nil,
        bytesTotal: Int64? = nil
    ) {
        self.phase = phase
        self.stepIndex = stepIndex
        self.totalSteps = totalSteps
        self.fraction = fraction
        self.message = message
        self.bytesDownloaded = bytesDownloaded
        self.bytesTotal = bytesTotal
    }
}

public struct BootstrapResult: Codable, Equatable, Sendable {
    public let finalPhase: BootstrapPhase
    public let installedComponents: [String]
    public let reusedComponents: [String]
    public let sdkRoot: String
    public let javaHome: String?
    public let doctorReport: DoctorReport
    public let errorMessage: String?

    public init(
        finalPhase: BootstrapPhase,
        installedComponents: [String],
        reusedComponents: [String],
        sdkRoot: String,
        javaHome: String?,
        doctorReport: DoctorReport,
        errorMessage: String?
    ) {
        self.finalPhase = finalPhase
        self.installedComponents = installedComponents
        self.reusedComponents = reusedComponents
        self.sdkRoot = sdkRoot
        self.javaHome = javaHome
        self.doctorReport = doctorReport
        self.errorMessage = errorMessage
    }
}

// MARK: - Catalog

public enum BootstrapCatalog {
    /// Verified pinned Temurin 21 macOS aarch64 JRE (fallback when the Adoptium API is unreachable).
    public static let pinnedTemurin21JRE = JREPackageDescriptor(
        releaseName: "jdk-21.0.13.1+2",
        fileName: "OpenJDK21U-jre_aarch64_mac_hotspot_21.0.13.1_2.tar.gz",
        downloadURL: "https://github.com/adoptium/temurin21-binaries/releases/download/jdk-21.0.13.1%2B2/OpenJDK21U-jre_aarch64_mac_hotspot_21.0.13.1_2.tar.gz",
        expectedSizeBytes: 47_946_379,
        expectedSHA256: "848feb1906c7de79de4f8391636042193fbd46eff86e26299506c4656f62c260"
    )

    /// Verified pinned Google cmdline-tools macOS arm64 archive (fallback when `repository2-3.xml` is unreachable).
    public static let pinnedCmdlineToolsArm64 = CmdlineToolsDescriptor(
        versionLabel: "17093898",
        downloadURL: "https://dl.google.com/android/repository/commandlinetools-mac_arm64-17093898_latest.zip",
        expectedSizeBytes: 148_818_148,
        expectedSHA1: "5b48dd166df0f8c1fd468a2420f1b763df069a9c",
        expectedSHA256: "ad8b5eb52d4c3138caa7cc23533d6ac2fb2768276c4c2ccf903965e89a39bb9a"
    )

    public static let adoptiumJREMetadataURL = URL(
        string: "https://api.adoptium.net/v3/assets/latest/21/hotspot?os=mac&architecture=aarch64&image_type=jre"
    )!
    public static let googleRepositoryURL = URL(string: "https://dl.google.com/android/repository/repository2-3.xml")!
    public static let googleRepositoryBaseURL = URL(string: "https://dl.google.com/android/repository/")!

    public static let allowedJREHosts: Set<String> = [
        "github.com",
        "objects.githubusercontent.com",
        "release-assets.githubusercontent.com",
        "adoptium.net",
        "api.adoptium.net"
    ]
    public static let allowedAdoptiumMetadataHosts: Set<String> = ["api.adoptium.net"]
    public static let allowedGoogleHosts: Set<String> = ["dl.google.com"]

    public static let coreSDKPackages = ["platform-tools", "emulator"]

    public static let estimatedJREMB = 46
    public static let estimatedCmdlineToolsMB = 142
    public static let estimatedPlatformToolsMB = 12
    public static let estimatedEmulatorMB = 180
    public static let estimatedSystemImageMB = 1450
}

// MARK: - Pure helpers

public enum BootstrapEngineHelpers {
    /// Requires `https`, a host inside `allowedHosts` (case-insensitive) and no embedded credentials.
    public static func validateHTTPSURL(_ url: URL, allowedHosts: Set<String>) throws {
        try validateHTTPSURL(url, allowedHostsOrAny: allowedHosts)
    }

    /// `allowedHostsOrAny == nil` accepts any host (still HTTPS-only, no credentials).
    static func validateHTTPSURL(_ url: URL, allowedHostsOrAny: Set<String>?) throws {
        // R12-P1-03: Check embedded userinfo BEFORE scheme and never interpolate raw URLs into errors.
        let safeDisplay = SecretRedactor.sanitizeURLForDisplay(url)
        if url.user != nil || url.password != nil {
            throw BootstrapError.insecureURL("credentials are not allowed in download URLs (\(safeDisplay))")
        }
        if let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
           comps.user != nil || comps.password != nil {
            throw BootstrapError.insecureURL("credentials are not allowed in download URLs (\(safeDisplay))")
        }
        guard url.scheme?.lowercased() == "https" else {
            throw BootstrapError.insecureURL(safeDisplay)
        }
        guard let host = url.host?.lowercased(), !host.isEmpty else {
            throw BootstrapError.insecureURL("missing host in \(safeDisplay)")
        }
        if let allowedHostsOrAny {
            let normalized = Set(allowedHostsOrAny.map { $0.lowercased() })
            guard normalized.contains(host) else {
                throw BootstrapError.disallowedHost(host)
            }
        }
    }

    // MARK: Adoptium

    private struct AdoptiumAsset: Decodable {
        struct Binary: Decodable {
            struct Package: Decodable {
                let checksum: String?
                let link: String?
                let name: String?
                let size: Int64?
            }
            let os: String?
            let architecture: String?
            let imageType: String?
            let package: Package?

            enum CodingKeys: String, CodingKey {
                case os, architecture, package
                case imageType = "image_type"
            }
        }
        let binary: Binary?
        let releaseName: String?

        enum CodingKeys: String, CodingKey {
            case binary
            case releaseName = "release_name"
        }
    }

    /// Parses Adoptium API v3 `assets/latest/21/hotspot` JSON (array or single object) into a validated descriptor.
    public static func parseAdoptiumJREMetadata(_ data: Data) throws -> JREPackageDescriptor {
        let decoder = JSONDecoder()
        let assets: [AdoptiumAsset]
        if let array = try? decoder.decode([AdoptiumAsset].self, from: data) {
            assets = array
        } else if let single = try? decoder.decode(AdoptiumAsset.self, from: data) {
            assets = [single]
        } else {
            throw BootstrapError.invalidMetadata("Adoptium response is not valid asset JSON")
        }
        var firstError: Error?
        for asset in assets {
            do {
                return try validateAdoptiumAsset(asset)
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        throw firstError ?? BootstrapError.invalidMetadata("Adoptium response contains no assets")
    }

    private static func validateAdoptiumAsset(_ asset: AdoptiumAsset) throws -> JREPackageDescriptor {
        guard let binary = asset.binary, let pkg = binary.package else {
            throw BootstrapError.invalidMetadata("asset has no binary.package")
        }
        if let os = binary.os, os.lowercased() != "mac" {
            throw BootstrapError.invalidMetadata("unexpected os '\(os)'")
        }
        if let arch = binary.architecture, arch.lowercased() != "aarch64" {
            throw BootstrapError.invalidMetadata("unexpected architecture '\(arch)'")
        }
        if let imageType = binary.imageType, imageType.lowercased() != "jre" {
            throw BootstrapError.invalidMetadata("unexpected image_type '\(imageType)'")
        }
        guard let link = pkg.link, let url = URL(string: link) else {
            throw BootstrapError.invalidMetadata("missing binary.package.link")
        }
        try validateHTTPSURL(url, allowedHosts: BootstrapCatalog.allowedJREHosts)
        guard let checksum = pkg.checksum?.lowercased(), isHex(checksum, length: 64) else {
            throw BootstrapError.invalidMetadata("binary.package.checksum is not a 64-hex SHA-256")
        }
        guard let size = pkg.size, size > 0 else {
            throw BootstrapError.invalidMetadata("binary.package.size must be > 0")
        }
        let fileName = pkg.name ?? url.lastPathComponent
        guard isSafePathComponent(fileName), fileName.hasSuffix(".tar.gz") else {
            throw BootstrapError.invalidMetadata("unsafe or unexpected package name '\(fileName)'")
        }
        guard let releaseName = asset.releaseName, isSafePathComponent(releaseName) else {
            throw BootstrapError.invalidMetadata("missing or unsafe release_name")
        }
        return JREPackageDescriptor(
            releaseName: releaseName,
            fileName: fileName,
            downloadURL: url.absoluteString,
            expectedSizeBytes: size,
            expectedSHA256: checksum
        )
    }

    // MARK: Google repository2-3.xml

    /// Strictly matches `<remotePackage path="cmdline-tools;latest">` (stable `channel-0` or no channel) with an
    /// `<archive>` whose `<host-os>` is `macosx` and `<host-arch>` is `aarch64`; validates `dl.google.com` URL,
    /// size and SHA-1 (and SHA-256 when present).
    public static func parseGoogleRepositoryCmdlineTools(_ xmlData: Data) throws -> CmdlineToolsDescriptor {
        let delegate = GoogleRepositoryCmdlineToolsParser()
        let parser = XMLParser(data: xmlData)
        parser.shouldResolveExternalEntities = false
        parser.shouldProcessNamespaces = false
        parser.delegate = delegate
        guard parser.parse() else {
            let reason = parser.parserError?.localizedDescription ?? "unknown XML error"
            throw BootstrapError.invalidMetadata("repository XML parse failed: \(reason)")
        }

        let stablePackages = delegate.packages.filter { $0.channel == nil || $0.channel == "channel-0" }
        guard !stablePackages.isEmpty else {
            throw BootstrapError.invalidMetadata("no stable cmdline-tools;latest package in repository XML")
        }
        var firstError: Error?
        for package in stablePackages {
            for archive in package.archives
            where archive.hostOS?.lowercased() == "macosx" && archive.hostArch?.lowercased() == "aarch64" {
                do {
                    return try validateCmdlineArchive(archive, package: package)
                } catch {
                    if firstError == nil { firstError = error }
                }
            }
        }
        throw firstError ?? BootstrapError.invalidMetadata(
            "no macosx/aarch64 archive for cmdline-tools;latest in repository XML"
        )
    }

    private static func validateCmdlineArchive(
        _ archive: GoogleRepositoryCmdlineToolsParser.ArchiveCandidate,
        package: GoogleRepositoryCmdlineToolsParser.PackageCandidate
    ) throws -> CmdlineToolsDescriptor {
        guard let rawURL = archive.url, !rawURL.isEmpty else {
            throw BootstrapError.invalidMetadata("archive has no <url>")
        }
        let url: URL
        if rawURL.contains("://") {
            guard let absolute = URL(string: rawURL) else {
                throw BootstrapError.invalidMetadata("invalid archive URL")
            }
            url = absolute
        } else {
            guard isSafePathComponent(rawURL) else {
                throw BootstrapError.invalidMetadata("unsafe archive file name '\(rawURL)'")
            }
            url = BootstrapCatalog.googleRepositoryBaseURL.appendingPathComponent(rawURL)
        }
        try validateHTTPSURL(url, allowedHosts: BootstrapCatalog.allowedGoogleHosts)
        guard url.lastPathComponent.lowercased().hasSuffix(".zip") else {
            throw BootstrapError.invalidMetadata("archive is not a .zip")
        }
        guard let size = archive.size, size > 0 else {
            throw BootstrapError.invalidMetadata("archive size must be > 0")
        }
        let sha1 = archive.checksums["sha1"]
        let sha256 = archive.checksums["sha256"] ?? archive.checksums["sha-256"]
        if let sha1, !isHex(sha1, length: 40) {
            throw BootstrapError.invalidMetadata("archive sha1 checksum is malformed")
        }
        if let sha256, !isHex(sha256, length: 64) {
            throw BootstrapError.invalidMetadata("archive sha256 checksum is malformed")
        }
        guard sha1 != nil || sha256 != nil else {
            throw BootstrapError.invalidMetadata("archive has no checksum")
        }
        return CmdlineToolsDescriptor(
            versionLabel: cmdlineVersionLabel(fileName: url.lastPathComponent, package: package),
            downloadURL: url.absoluteString,
            expectedSizeBytes: size,
            expectedSHA1: sha1,
            expectedSHA256: sha256
        )
    }

    private static func cmdlineVersionLabel(
        fileName: String,
        package: GoogleRepositoryCmdlineToolsParser.PackageCandidate
    ) -> String {
        // commandlinetools-mac_arm64-17093898_latest.zip → 17093898
        let parts = fileName.split(separator: "-")
        if let last = parts.last {
            let build = last.split(separator: "_").first.map(String.init) ?? ""
            if !build.isEmpty, build.allSatisfy({ $0.isASCII && $0.isNumber }) {
                return build
            }
        }
        if let major = package.revisionMajor {
            return [major, package.revisionMinor].compactMap { $0 }.joined(separator: ".")
        }
        return "latest"
    }

    // MARK: sdkmanager progress

    /// Parses `sdkmanager` progress lines such as `[=======     ] 42% Downloading…` → `0.42` (clamped `0...1`).
    /// Returns the last percentage on the line, or `nil` when none is present.
    public static func parseSDKManagerProgress(_ line: String) -> Double? {
        let scalars = Array(line.unicodeScalars)
        var result: Double?
        for (index, scalar) in scalars.enumerated() where scalar == "%" {
            var cursor = index - 1
            while cursor >= 0, scalars[cursor] == " " { cursor -= 1 }
            let end = cursor
            while cursor >= 0, (scalars[cursor].isASCII && CharacterSet.decimalDigits.contains(scalars[cursor]))
                || scalars[cursor] == "." {
                cursor -= 1
            }
            guard end > cursor else { continue }
            var numberText = String.UnicodeScalarView()
            numberText.append(contentsOf: scalars[(cursor + 1)...end])
            if let value = Double(String(numberText)), value.isFinite {
                result = min(max(value / 100.0, 0.0), 1.0)
            }
        }
        return result
    }

    // MARK: Hashing / integrity

    /// Streaming (1 MiB chunks) lowercase SHA-256 hex digest.
    public static func sha256Hex(of fileURL: URL) throws -> String {
        var hasher = SHA256()
        try streamFile(fileURL) { hasher.update(data: $0) }
        return hexString(hasher.finalize())
    }

    /// Streaming (1 MiB chunks) lowercase SHA-1 hex digest (legacy Google repository checksum).
    public static func sha1Hex(of fileURL: URL) throws -> String {
        var hasher = Insecure.SHA1()
        try streamFile(fileURL) { hasher.update(data: $0) }
        return hexString(hasher.finalize())
    }

    /// Fail-closed integrity verification. Every provided expectation must match; at least one checksum
    /// (SHA-256 or SHA-1) is mandatory. On ANY failure `fileURL` is deleted before throwing.
    public static func verifyFileIntegrity(
        at fileURL: URL,
        expectedSize: Int64?,
        expectedSHA256: String?,
        expectedSHA1: String?
    ) throws {
        let fm = FileManager.default
        func fail(_ message: String) -> BootstrapError {
            try? fm.removeItem(at: fileURL)
            return .integrityMismatch("\(fileURL.lastPathComponent): \(message)")
        }
        let sha256 = normalizedChecksum(expectedSHA256)
        let sha1 = normalizedChecksum(expectedSHA1)
        guard sha256 != nil || sha1 != nil else {
            throw fail("no checksum expectation provided; refusing unverified file")
        }
        if let sha256, !isHex(sha256, length: 64) { throw fail("malformed expected SHA-256") }
        if let sha1, !isHex(sha1, length: 40) { throw fail("malformed expected SHA-1") }

        guard let attrs = try? fm.attributesOfItem(atPath: fileURL.path),
              (attrs[.type] as? FileAttributeType) == .typeRegular else {
            throw fail("file is missing or not a regular file")
        }
        let actualSize = (attrs[.size] as? NSNumber)?.int64Value ?? -1
        if let expectedSize {
            guard expectedSize > 0, actualSize == expectedSize else {
                throw fail("size mismatch (expected \(expectedSize), actual \(actualSize))")
            }
        }
        do {
            if let sha256 {
                let actual = try sha256Hex(of: fileURL)
                guard actual == sha256 else {
                    throw fail("SHA-256 mismatch (expected \(sha256), actual \(actual))")
                }
            }
            if let sha1 {
                let actual = try sha1Hex(of: fileURL)
                guard actual == sha1 else {
                    throw fail("SHA-1 mismatch (expected \(sha1), actual \(actual))")
                }
            }
        } catch let error as BootstrapError {
            throw error
        } catch {
            throw fail("hashing failed: \(error.localizedDescription)")
        }
    }

    // MARK: Archive extraction

    /// Rejects absolute entries and any `..` path component.
    public static func validateArchiveEntryPath(_ entry: String) throws {
        if entry.hasPrefix("/") {
            throw BootstrapError.unsafeArchive("absolute path entry '\(entry)'")
        }
        let components = entry.split(separator: "/", omittingEmptySubsequences: true)
        if components.contains(where: { $0 == ".." }) {
            throw BootstrapError.unsafeArchive("path traversal entry '\(entry)'")
        }
    }

    /// Lists entries via `/usr/bin/tar -tvzf` and `-tzf` (rejecting hardlinks, devices, FIFOs, absolute / `..` entries),
    /// extracts with `--no-same-owner --no-same-permissions` into `destinationDir` (created `0700` if missing),
    /// and verifies iterative `lstat` symlink containment (including multi-hop relative and dangling symlinks).
    public static func extractTarballSafely(archiveURL: URL, destinationDir: URL) throws {
        let verbose = try runTool("/usr/bin/tar", ["-tvzf", archiveURL.path], timeout: 300)
        for rawLine in verbose.stdoutString.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard let modeChar = line.first else { continue }
            guard modeChar == "-" || modeChar == "d" || modeChar == "l" else {
                throw BootstrapError.unsafeArchive("tar archive contains forbidden entry type '\(modeChar)'")
            }
        }
        let listing = try runTool("/usr/bin/tar", ["-tzf", archiveURL.path], timeout: 300)
        let entries = listing.stdoutString.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        guard !entries.isEmpty else { throw BootstrapError.unsafeArchive("archive is empty") }
        for entry in entries { try validateArchiveEntryPath(entry) }

        try createPrivateDirectory(destinationDir)
        do {
            _ = try runTool(
                "/usr/bin/tar",
                ["--no-same-owner", "--no-same-permissions", "-xzf", archiveURL.path, "-C", destinationDir.path],
                timeout: 1200
            )
            try verifyNoEscapingSymlinks(root: destinationDir)
        } catch {
            try? FileManager.default.removeItem(at: destinationDir)
            throw error
        }
    }

    /// Inspects zip entries via `/usr/bin/bsdtar -tvf` & `-tf` (hard-rejecting symlinks, hardlinks, devices, FIFOs,
    /// and absolute/`..` entries), extracts via `/usr/bin/bsdtar -xf --no-same-owner --no-same-permissions`
    /// (avoiding `ditto -x -k` symlink write-through — R12-P1-01), then runs iterative `lstat` containment check.
    public static func extractZipSafely(archiveURL: URL, destinationDir: URL) throws {
        let bsdtar = "/usr/bin/bsdtar"
        let verbose = try runTool(bsdtar, ["-tvf", archiveURL.path], timeout: 300)
        for rawLine in verbose.stdoutString.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard let modeChar = line.first else { continue }
            guard modeChar == "-" || modeChar == "d" else {
                throw BootstrapError.unsafeArchive("zip archive contains forbidden entry type '\(modeChar)'")
            }
        }
        let listing = try runTool(bsdtar, ["-tf", archiveURL.path], timeout: 300)
        let entries = listing.stdoutString.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        guard !entries.isEmpty else { throw BootstrapError.unsafeArchive("archive is empty") }
        for entry in entries { try validateArchiveEntryPath(entry) }

        try createPrivateDirectory(destinationDir)
        do {
            _ = try runTool(
                bsdtar,
                ["--no-same-owner", "--no-same-permissions", "-xf", archiveURL.path, "-C", destinationDir.path],
                timeout: 1200
            )
            try verifyNoEscapingSymlinks(root: destinationDir)
        } catch {
            try? FileManager.default.removeItem(at: destinationDir)
            throw error
        }
    }

    // MARK: Internal utilities

    static func isHex(_ value: String, length: Int) -> Bool {
        let hex = CharacterSet(charactersIn: "0123456789abcdef")
        return value.unicodeScalars.count == length && value.unicodeScalars.allSatisfy { hex.contains($0) }
    }

    /// Safe single path component: `[A-Za-z0-9._+-]`, ≤ 255 chars, not starting with `.` or `-`.
    static func isSafePathComponent(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= 255, value != ".", value != ".." else { return false }
        guard let first = value.first, first != ".", first != "-" else { return false }
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._+-")
        return value.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    static func normalizedChecksum(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.isEmpty ? nil : trimmed
    }

    static func createPrivateDirectory(_ url: URL) throws {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: url.path, isDirectory: &isDir) {
            guard isDir.boolValue else {
                throw BootstrapError.extractionFailed("\(url.path) exists and is not a directory")
            }
            return
        }
        try fm.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    @discardableResult
    static func runTool(
        _ executable: String,
        _ arguments: [String],
        timeout: TimeInterval
    ) throws -> SynchronousProcess.Result {
        guard FileManager.default.isExecutableFile(atPath: executable) else {
            throw BootstrapError.toolMissing(executable)
        }
        let result = try SynchronousProcess.run(
            executable: executable,
            arguments: arguments,
            environment: ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "C", "LC_ALL": "C"],
            timeout: timeout
        )
        let command = ([executable] + arguments).joined(separator: " ")
        if result.timedOut {
            throw BootstrapError.processTimedOut(command: command, seconds: Int(timeout))
        }
        guard result.exitCode == 0 else {
            throw BootstrapError.processFailed(
                command: command,
                exitCode: result.exitCode,
                output: String(result.stderrString.suffix(4096))
            )
        }
        return result
    }

    /// Removes `com.apple.quarantine` recursively ONLY under `url` (non-fatal: the attribute may be absent).
    static func removeQuarantine(at url: URL) {
        _ = try? SynchronousProcess.run(
            executable: "/usr/bin/xattr",
            arguments: ["-dr", "com.apple.quarantine", url.path],
            environment: ["PATH": "/usr/bin:/bin", "LANG": "C"],
            timeout: 120
        )
    }

    private static func realPOSIXPath(_ url: URL) -> String {
        if let ptr = realpath(url.path, nil) {
            defer { free(ptr) }
            return String(cString: ptr)
        }
        return url.resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// Iteratively resolves every symlink hop using `lstat` + `destinationOfSymbolicLink` (max 40 hops, cycle detection)
    /// so multi-hop relative symlinks and dangling symlinks cannot escape `root` (R12-P1-01).
    static func verifyNoEscapingSymlinks(root: URL) throws {
        let fm = FileManager.default
        let canonicalRoot = realPOSIXPath(root)
        let rootPrefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : (canonicalRoot + "/")

        func isContained(_ path: String) -> Bool {
            path == canonicalRoot || path.hasPrefix(rootPrefix)
        }

        func verifySymlinkChain(startingAt symlinkPath: String) throws {
            var currentPath = symlinkPath
            var visited: Set<String> = []
            for _ in 0..<40 {
                var st = stat()
                if lstat(currentPath, &st) != 0 {
                    // Dangling target: lexical standardized path must still remain within canonicalRoot.
                    let normalized = URL(fileURLWithPath: currentPath).standardizedFileURL.path
                    guard isContained(normalized) else {
                        throw BootstrapError.unsafeArchive("dangling symlink '\(symlinkPath)' escapes extraction root")
                    }
                    return
                }
                let fileType = st.st_mode & S_IFMT
                if fileType == S_IFLNK {
                    guard visited.insert(currentPath).inserted else {
                        throw BootstrapError.unsafeArchive("symlink cycle detected at '\(currentPath)'")
                    }
                    let target = try fm.destinationOfSymbolicLink(atPath: currentPath)
                    if target.hasPrefix("/") {
                        throw BootstrapError.unsafeArchive("absolute symlink '\(currentPath)' → '\(target)'")
                    }
                    let parent = URL(fileURLWithPath: currentPath).deletingLastPathComponent()
                    let nextPath = parent.appendingPathComponent(target).standardizedFileURL.path
                    guard isContained(nextPath) else {
                        throw BootstrapError.unsafeArchive("symlink '\(symlinkPath)' escapes extraction root via '\(target)'")
                    }
                    currentPath = nextPath
                    continue
                }
                let resolved = realPOSIXPath(URL(fileURLWithPath: currentPath))
                guard isContained(resolved) else {
                    throw BootstrapError.unsafeArchive("symlink '\(symlinkPath)' resolves outside extraction root")
                }
                return
            }
            throw BootstrapError.unsafeArchive("symlink chain exceeded max depth at '\(symlinkPath)'")
        }

        var stack: [URL] = [URL(fileURLWithPath: canonicalRoot, isDirectory: true)]
        while let dir = stack.popLast() {
            let children = try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: [])
            for child in children {
                let path = child.path
                var st = stat()
                guard lstat(path, &st) == 0 else {
                    throw BootstrapError.unsafeArchive("failed to lstat '\(path)'")
                }
                let fileType = st.st_mode & S_IFMT
                if fileType == S_IFLNK {
                    try verifySymlinkChain(startingAt: path)
                } else if fileType == S_IFDIR {
                    guard isContained(path) else {
                        throw BootstrapError.unsafeArchive("directory '\(path)' outside extraction root")
                    }
                    stack.append(child)
                } else if fileType == S_IFREG {
                    guard isContained(path) else {
                        throw BootstrapError.unsafeArchive("file '\(path)' outside extraction root")
                    }
                } else {
                    throw BootstrapError.unsafeArchive("forbidden special file at '\(path)'")
                }
            }
        }
    }

    private static func streamFile(_ url: URL, _ body: (Data) -> Void) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        while true {
            let chunk = try autoreleasepool { try handle.read(upToCount: 1 << 20) }
            guard let chunk, !chunk.isEmpty else { break }
            body(chunk)
        }
    }

    private static func hexString<D: Sequence>(_ digest: D) -> String where D.Element == UInt8 {
        let table = Array("0123456789abcdef".utf8)
        var bytes: [UInt8] = []
        for byte in digest {
            bytes.append(table[Int(byte >> 4)])
            bytes.append(table[Int(byte & 0x0F)])
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}

// MARK: - XML delegate (internal)

final class GoogleRepositoryCmdlineToolsParser: NSObject, XMLParserDelegate {
    struct ArchiveCandidate {
        var size: Int64?
        var checksums: [String: String] = [:]
        var url: String?
        var hostOS: String?
        var hostArch: String?
    }

    struct PackageCandidate {
        var channel: String?
        var archives: [ArchiveCandidate] = []
        var revisionMajor: String?
        var revisionMinor: String?
    }

    private(set) var packages: [PackageCandidate] = []
    private var currentPackage: PackageCandidate?
    private var currentArchive: ArchiveCandidate?
    private var inComplete = false
    private var pendingChecksumType: String?
    private var elementStack: [String] = []
    private var text = ""

    private static func localName(_ name: String) -> String {
        if let idx = name.lastIndex(of: ":") { return String(name[name.index(after: idx)...]) }
        return name
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let name = Self.localName(elementName)
        elementStack.append(name)
        text = ""
        switch name {
        case "remotePackage":
            currentPackage = attributeDict["path"] == "cmdline-tools;latest" ? PackageCandidate() : nil
        case "channelRef":
            if currentPackage != nil, currentArchive == nil {
                currentPackage?.channel = attributeDict["ref"]
            }
        case "archive":
            if currentPackage != nil { currentArchive = ArchiveCandidate() }
        case "complete":
            if currentArchive != nil { inComplete = true }
        case "checksum":
            pendingChecksumType = (attributeDict["type"] ?? "sha1").lowercased()
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        text += string
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let name = Self.localName(elementName)
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let parent = elementStack.count >= 2 ? elementStack[elementStack.count - 2] : nil
        let grandparent = elementStack.count >= 3 ? elementStack[elementStack.count - 3] : nil

        switch name {
        case "remotePackage":
            if let pkg = currentPackage { packages.append(pkg) }
            currentPackage = nil
            currentArchive = nil
            inComplete = false
        case "archive":
            if let archive = currentArchive, currentPackage != nil {
                currentPackage?.archives.append(archive)
            }
            currentArchive = nil
            inComplete = false
        case "complete":
            inComplete = false
        case "size":
            if inComplete { currentArchive?.size = Int64(value) }
        case "checksum":
            if inComplete, let type = pendingChecksumType {
                currentArchive?.checksums[type] = value.lowercased()
            }
            pendingChecksumType = nil
        case "url":
            if inComplete { currentArchive?.url = value }
        case "host-os":
            if currentArchive != nil { currentArchive?.hostOS = value }
        case "host-arch":
            if currentArchive != nil { currentArchive?.hostArch = value }
        case "major":
            if parent == "revision", grandparent == "remotePackage", currentPackage != nil {
                currentPackage?.revisionMajor = value
            }
        case "minor":
            if parent == "revision", grandparent == "remotePackage", currentPackage != nil {
                currentPackage?.revisionMinor = value
            }
        default:
            break
        }
        if !elementStack.isEmpty { elementStack.removeLast() }
        text = ""
    }
}

// MARK: - Concurrency primitives (internal)

/// Thread-safe control block for a streaming child process (cancellation + timeout → SIGTERM, then SIGKILL).
final class ChildProcessControl: Sendable {
    private enum RunState: Sendable {
        case idle
        case running(pid_t)
        case exited
    }

    private struct State: Sendable {
        var run: RunState = .idle
        var cancelled = false
        var timedOut = false
        var idleTimedOut = false
    }

    private let state = Mutex(State())

    var isCancelled: Bool { state.withLock { $0.cancelled } }
    var didTimeOut: Bool { state.withLock { $0.timedOut } }
    var didIdleTimeOut: Bool { state.withLock { $0.idleTimedOut } }
    var shouldStop: Bool { state.withLock { $0.cancelled || $0.timedOut } }

    /// Records the running pid; returns `false` if a stop was requested before launch completed.
    func markRunning(_ pid: pid_t) -> Bool {
        state.withLock { s in
            s.run = .running(pid)
            return !(s.cancelled || s.timedOut)
        }
    }

    func markExited() {
        state.withLock { $0.run = .exited }
    }

    func stop(timedOut: Bool = false, idle: Bool = false) {
        let pid: pid_t? = state.withLock { s in
            if timedOut {
                if !s.timedOut { s.idleTimedOut = idle }
                s.timedOut = true
            } else {
                s.cancelled = true
            }
            if case .running(let p) = s.run { return p }
            return nil
        }
        guard let pid, pid > 0 else { return }
        _ = kill(-pid, SIGTERM)
        _ = kill(pid, SIGTERM)
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5) { [self] in
            let stillRunning: Bool = state.withLock { s in
                if case .running(let p) = s.run, p == pid { return true }
                return false
            }
            if stillRunning {
                _ = kill(-pid, SIGKILL)
                _ = kill(pid, SIGKILL)
            }
        }
    }
}

/// Validates every HTTP redirect hop against HTTPS + host allowlist + no-userinfo (R12-P1-02).
final class BootstrapRedirectGuardDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let allowedHosts: Set<String>?
    private let lock = NSLock()
    private var recordedError: Error?

    init(allowedHosts: Set<String>?) {
        self.allowedHosts = allowedHosts
        super.init()
    }

    var redirectError: Error? {
        lock.lock()
        defer { lock.unlock() }
        return recordedError
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let redirectURL = request.url else {
            lock.lock()
            if recordedError == nil {
                recordedError = BootstrapError.insecureURL("redirect missing target URL")
            }
            lock.unlock()
            completionHandler(nil)
            return
        }
        do {
            try BootstrapEngineHelpers.validateHTTPSURL(redirectURL, allowedHostsOrAny: allowedHosts)
            completionHandler(request)
        } catch {
            lock.lock()
            if recordedError == nil {
                recordedError = error
            }
            lock.unlock()
            completionHandler(nil)
        }
    }
}

struct StreamingProcessOutcome: Sendable {
    let exitCode: Int32
    let outputTail: String
    let cancelled: Bool
    let timedOut: Bool
    let idleTimedOut: Bool
}

final class BootstrapEventSequence: Sendable {
    private let counter = Atomic<Int>(0)
    func next() -> Int { counter.add(1, ordering: .relaxed).newValue }
}

final class BootstrapProgressThrottle: Sendable {
    private struct State: Sendable {
        var lastFraction: Double = -1
        var lastTime: UInt64 = 0
    }

    private let state = Mutex(State())

    func shouldEmit(fraction: Double) -> Bool {
        let now = DispatchTime.now().uptimeNanoseconds
        return state.withLock { s in
            if fraction - s.lastFraction >= 0.005 || now &- s.lastTime >= 250_000_000 {
                s.lastFraction = fraction
                s.lastTime = now
                return true
            }
            return false
        }
    }
}

// MARK: - Network & process plumbing (internal, nonisolated)

enum BootstrapIO {
    static func makeSession(
        proxy: BootstrapProxyConfig?,
        allowedHosts: Set<String>? = nil
    ) -> (session: URLSession, redirectGuard: BootstrapRedirectGuardDelegate) {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 6 * 60 * 60
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.waitsForConnectivity = false
        if let proxy {
            config.connectionProxyDictionary = proxy.urlSessionProxyDictionary
        }
        let redirectGuard = BootstrapRedirectGuardDelegate(allowedHosts: allowedHosts)
        let session = URLSession(configuration: config, delegate: redirectGuard, delegateQueue: nil)
        return (session, redirectGuard)
    }

    static func fetchData(
        from url: URL,
        allowedHosts: Set<String>,
        maxBytes: Int,
        proxy: BootstrapProxyConfig?
    ) async throws -> Data {
        try BootstrapEngineHelpers.validateHTTPSURL(url, allowedHosts: allowedHosts)
        let (session, redirectGuard) = makeSession(proxy: proxy, allowedHosts: allowedHosts)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        do {
            // R12-P1-02: Stream response incrementally enforcing maxBytes to prevent OOM.
            let (bytes, response) = try await session.bytes(for: request)
            if let redirectErr = redirectGuard.redirectError { throw redirectErr }
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                throw BootstrapError.downloadFailed("HTTP \((response as? HTTPURLResponse)?.statusCode ?? -1) from \(url.host ?? "?")")
            }
            if let finalURL = http.url {
                try BootstrapEngineHelpers.validateHTTPSURL(finalURL, allowedHosts: allowedHosts)
            }
            if http.expectedContentLength > Int64(maxBytes) {
                throw BootstrapError.downloadFailed("metadata from \(url.host ?? "?") exceeds \(maxBytes) bytes")
            }
            var data = Data()
            if http.expectedContentLength > 0 {
                data.reserveCapacity(min(Int(http.expectedContentLength), maxBytes))
            }
            for try await byte in bytes {
                data.append(byte)
                if data.count > maxBytes {
                    throw BootstrapError.downloadFailed("metadata from \(url.host ?? "?") exceeds \(maxBytes) bytes")
                }
                if data.count % 65_536 == 0 {
                    try Task.checkCancellation()
                }
            }
            return data
        } catch {
            if let redirectErr = redirectGuard.redirectError { throw redirectErr }
            if Task.isCancelled { throw CancellationError() }
            if let urlError = error as? URLError, urlError.code == .cancelled { throw CancellationError() }
            if error is BootstrapError || error is CancellationError { throw error }
            throw BootstrapError.downloadFailed("\(url.host ?? "?"): \(SecretRedactor.redact(error.localizedDescription))")
        }
    }

    /// Streams `url` into `destination` (0600) with per-hop redirect validation, cancellation checks, size guard and progress callbacks.
    /// `allowedHosts == nil` accepts any HTTPS host (mirror mode; checksum still enforced by caller).
    static func download(
        from url: URL,
        to destination: URL,
        allowedHosts: Set<String>?,
        expectedSize: Int64?,
        proxy: BootstrapProxyConfig?,
        onProgress: @escaping @Sendable (Int64, Int64?) -> Void
    ) async throws {
        try BootstrapEngineHelpers.validateHTTPSURL(url, allowedHostsOrAny: allowedHosts)
        let fm = FileManager.default
        let (session, redirectGuard) = makeSession(proxy: proxy, allowedHosts: allowedHosts)
        defer { session.invalidateAndCancel() }
        do {
            let (bytes, response) = try await session.bytes(for: URLRequest(url: url))
            if let redirectErr = redirectGuard.redirectError { throw redirectErr }
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                throw BootstrapError.downloadFailed(
                    "HTTP \((response as? HTTPURLResponse)?.statusCode ?? -1) from \(url.host ?? "?")"
                )
            }
            if let finalURL = http.url {
                try BootstrapEngineHelpers.validateHTTPSURL(finalURL, allowedHostsOrAny: allowedHosts)
            }
            let contentLength = http.expectedContentLength
            if let expectedSize, contentLength > 0, contentLength != expectedSize {
                throw BootstrapError.integrityMismatch(
                    "\(url.lastPathComponent): Content-Length \(contentLength) ≠ expected \(expectedSize)"
                )
            }
            let total: Int64? = expectedSize ?? (contentLength > 0 ? contentLength : nil)

            try? fm.removeItem(at: destination)
            guard fm.createFile(atPath: destination.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                throw BootstrapError.downloadFailed("cannot create \(destination.lastPathComponent)")
            }
            let handle = try FileHandle(forWritingTo: destination)
            defer { try? handle.close() }

            let chunkSize = 1 << 20
            var buffer = Data()
            buffer.reserveCapacity(chunkSize)
            var written: Int64 = 0
            onProgress(0, total)
            for try await byte in bytes {
                buffer.append(byte)
                if buffer.count >= chunkSize {
                    try Task.checkCancellation()
                    try handle.write(contentsOf: buffer)
                    written += Int64(buffer.count)
                    buffer.removeAll(keepingCapacity: true)
                    if let expectedSize, written > expectedSize {
                        throw BootstrapError.integrityMismatch(
                            "\(url.lastPathComponent): received more than the expected \(expectedSize) bytes"
                        )
                    }
                    onProgress(written, total)
                }
            }
            try Task.checkCancellation()
            if !buffer.isEmpty {
                try handle.write(contentsOf: buffer)
                written += Int64(buffer.count)
            }
            try handle.synchronize()
            onProgress(written, total)
        } catch {
            try? fm.removeItem(at: destination)
            if let redirectErr = redirectGuard.redirectError { throw redirectErr }
            if Task.isCancelled { throw CancellationError() }
            if let urlError = error as? URLError, urlError.code == .cancelled { throw CancellationError() }
            if error is BootstrapError || error is CancellationError { throw error }
            throw BootstrapError.downloadFailed("\(url.host ?? "?"): \(SecretRedactor.redact(error.localizedDescription))")
        }
    }

    /// Runs a child process, merging stdout/stderr into line callbacks (split on `\n` and `\r`).
    /// Task cancellation → process-group SIGTERM (→ SIGKILL after 5s); finite total timeout & optional idle stall watchdog
    /// behave identically and cancel all timers upon completion (R12-P1-04).
    static func runStreaming(
        executable: URL,
        arguments: [String],
        environment: [String: String],
        stdinData: Data?,
        timeout: TimeInterval?,
        idleTimeout: TimeInterval? = nil,
        onLine: @escaping @Sendable (String) -> Void
    ) async throws -> StreamingProcessOutcome {
        let control = ChildProcessControl()
        let timeoutTask: Task<Void, Never>? = timeout.map { limit in
            Task {
                try? await Task.sleep(for: .seconds(limit))
                guard !Task.isCancelled else { return }
                control.stop(timedOut: true)
            }
        }
        defer { timeoutTask?.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<StreamingProcessOutcome, Error>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        let result = try runStreamingBlocking(
                            executable: executable,
                            arguments: arguments,
                            environment: environment,
                            stdinData: stdinData,
                            idleTimeout: idleTimeout,
                            control: control,
                            onLine: onLine
                        )
                        timeoutTask?.cancel()
                        continuation.resume(returning: result)
                    } catch {
                        timeoutTask?.cancel()
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            timeoutTask?.cancel()
            control.stop()
        }
    }

    private static func runStreamingBlocking(
        executable: URL,
        arguments: [String],
        environment: [String: String],
        stdinData: Data?,
        idleTimeout: TimeInterval?,
        control: ChildProcessControl,
        onLine: @Sendable (String) -> Void
    ) throws -> StreamingProcessOutcome {
        if control.shouldStop {
            return StreamingProcessOutcome(
                exitCode: -1,
                outputTail: "",
                cancelled: control.isCancelled,
                timedOut: control.didTimeOut,
                idleTimedOut: control.didIdleTimeOut
            )
        }

        // R13-P2-02: Use posix_spawn + POSIX_SPAWN_SETPGROUP so the child atomically becomes its own
        // process-group leader (pgid == childPID) BEFORE exec; kill(-childPID, ...) then reliably terminates
        // grandchildren (e.g. JVM spawned by sdkmanager) without macOS post-exec setpgid EACCES.
        let outputPipe = Pipe()
        let inputPipe: Pipe? = stdinData == nil ? nil : Pipe()

        let outReadFD = outputPipe.fileHandleForReading.fileDescriptor
        let outWriteFD = outputPipe.fileHandleForWriting.fileDescriptor
        _ = fcntl(outReadFD, F_SETFD, FD_CLOEXEC)
        _ = fcntl(outWriteFD, F_SETFD, FD_CLOEXEC)
        if let inputPipe {
            _ = fcntl(inputPipe.fileHandleForReading.fileDescriptor, F_SETFD, FD_CLOEXEC)
            _ = fcntl(inputPipe.fileHandleForWriting.fileDescriptor, F_SETFD, FD_CLOEXEC)
        }

        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        if let inputPipe {
            posix_spawn_file_actions_adddup2(&fileActions, inputPipe.fileHandleForReading.fileDescriptor, STDIN_FILENO)
        } else {
            posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        }
        posix_spawn_file_actions_adddup2(&fileActions, outWriteFD, STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, outWriteFD, STDERR_FILENO)

        var spawnAttr: posix_spawnattr_t?
        posix_spawnattr_init(&spawnAttr)
        defer { posix_spawnattr_destroy(&spawnAttr) }
        posix_spawnattr_setflags(&spawnAttr, Int16(POSIX_SPAWN_SETPGROUP))
        posix_spawnattr_setpgroup(&spawnAttr, 0)

        var cArgs: [UnsafeMutablePointer<CChar>?] = ([executable.path] + arguments).map { strdup($0) }
        cArgs.append(nil)
        defer { for ptr in cArgs { free(ptr) } }

        var cEnv: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") }
        cEnv.append(nil)
        defer { for ptr in cEnv { free(ptr) } }

        var childPID: pid_t = 0
        let spawnRC = posix_spawn(&childPID, executable.path, &fileActions, &spawnAttr, &cArgs, &cEnv)
        try? outputPipe.fileHandleForWriting.close()
        try? inputPipe?.fileHandleForReading.close()
        guard spawnRC == 0, childPID > 0 else {
            try? outputPipe.fileHandleForReading.close()
            try? inputPipe?.fileHandleForWriting.close()
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(spawnRC),
                userInfo: [NSLocalizedDescriptionKey: "posix_spawn failed for \(executable.lastPathComponent): \(String(cString: strerror(spawnRC)))"]
            )
        }

        if !control.markRunning(childPID) {
            control.stop(timedOut: control.didTimeOut, idle: control.didIdleTimeOut)
        }

        if let inputPipe, let stdinData {
            let writer = inputPipe.fileHandleForWriting
            _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
            if !stdinData.isEmpty { try? writer.write(contentsOf: stdinData) }
            try? writer.close()
        }

        let lastActivityNs = Atomic<UInt64>(DispatchTime.now().uptimeNanoseconds)
        let watchdogStop = Atomic<Bool>(false)
        if let idleTimeout, idleTimeout > 0 {
            let limitNs = UInt64(idleTimeout * 1_000_000_000)
            DispatchQueue.global(qos: .utility).async {
                while !watchdogStop.load(ordering: .relaxed) {
                    Thread.sleep(forTimeInterval: 1.0)
                    if watchdogStop.load(ordering: .relaxed) { break }
                    let now = DispatchTime.now().uptimeNanoseconds
                    let last = lastActivityNs.load(ordering: .relaxed)
                    if now >= last, (now - last) >= limitNs {
                        control.stop(timedOut: true, idle: true)
                        break
                    }
                }
            }
        }
        defer { watchdogStop.store(true, ordering: .relaxed) }

        func decodeExitCode(_ status: Int32) -> Int32 {
            let sig = status & 0x7F
            if sig == 0 {
                return (status >> 8) & 0xFF
            }
            if sig != 0x7F {
                return 128 + sig
            }
            return -1
        }

        var childExited = false
        var childExitStatus: Int32 = 0
        func pollChildExited() -> Bool {
            if childExited { return true }
            var st: Int32 = 0
            let wp = waitpid(childPID, &st, WNOHANG)
            if wp == childPID {
                childExited = true
                childExitStatus = st
                return true
            }
            if wp < 0 && errno == ECHILD {
                childExited = true
                return true
            }
            return false
        }

        let reader = outputPipe.fileHandleForReading
        var pending = Data()
        var tail = Data()
        func flushLines(final: Bool) {
            while let idx = pending.firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) {
                let lineData = pending[pending.startIndex..<idx]
                pending = Data(pending[pending.index(after: idx)...])
                let line = String(decoding: lineData, as: UTF8.self)
                if !line.isEmpty { onLine(line) }
            }
            if final || pending.count > 65_536 {
                if !pending.isEmpty { onLine(String(decoding: pending, as: UTF8.self)) }
                pending.removeAll()
            }
        }
        // Drain pipe with poll + non-buffering POSIX read() so line callbacks & idle watchdog fire immediately
        // on every chunk (FileHandle.read(upToCount:) blocks until full buffer or EOF!) and lingering grandchildren
        // holding FDs after exit cannot deadlock.
        let fd = reader.fileDescriptor
        var readBuf = [UInt8](repeating: 0, count: 65_536)
        while true {
            if control.shouldStop { break }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let pollRC = poll(&pfd, 1, 250)
            if pollRC > 0 {
                let n = readBuf.withUnsafeMutableBytes { rawBuf -> ssize_t in
                    guard let base = rawBuf.baseAddress else { return -1 }
                    return Darwin.read(fd, base, rawBuf.count)
                }
                if n < 0 {
                    if errno == EINTR { continue }
                    break
                }
                if n == 0 { break }
                let chunk = Data(readBuf[0..<n])
                lastActivityNs.store(DispatchTime.now().uptimeNanoseconds, ordering: .relaxed)
                tail.append(chunk)
                if tail.count > 32_768 { tail = Data(tail.suffix(16_384)) }
                pending.append(chunk)
                flushLines(final: false)
            } else if pollRC == 0 {
                if control.shouldStop || pollChildExited() {
                    break
                }
            } else {
                if errno == EINTR { continue }
                break
            }
        }
        flushLines(final: true)
        try? reader.close()

        // Ensure process group cleanup & reap BEFORE releasing childPID so PGID cannot be recycled.
        if control.shouldStop {
            _ = kill(-childPID, SIGTERM)
            if !childExited {
                _ = kill(childPID, SIGTERM)
            }
            let deadline = Date().addingTimeInterval(2.0)
            while Date() < deadline {
                let leaderDone = pollChildExited()
                let groupAlive = (kill(-childPID, 0) == 0 || errno == EPERM)
                if leaderDone && !groupAlive { break }
                Thread.sleep(forTimeInterval: 0.05)
            }
            if !childExited || kill(-childPID, 0) == 0 || errno == EPERM {
                _ = kill(-childPID, SIGKILL)
                if !childExited {
                    _ = kill(childPID, SIGKILL)
                }
            }
        }

        if !childExited {
            let waitDeadline = Date().addingTimeInterval(10.0)
            while Date() < waitDeadline {
                if pollChildExited() { break }
                Thread.sleep(forTimeInterval: 0.05)
            }
            if !childExited {
                _ = kill(-childPID, SIGKILL)
                _ = kill(childPID, SIGKILL)
                var st: Int32 = 0
                while true {
                    let wp = waitpid(childPID, &st, 0)
                    if wp == childPID {
                        childExited = true
                        childExitStatus = st
                        break
                    }
                    if wp < 0 && errno == EINTR { continue }
                    break
                }
            }
        }
        control.markExited()

        return StreamingProcessOutcome(
            exitCode: childExited ? decodeExitCode(childExitStatus) : -1,
            outputTail: String(decoding: tail, as: UTF8.self),
            cancelled: control.isCancelled,
            timedOut: control.didTimeOut,
            idleTimedOut: control.didIdleTimeOut
        )
    }
}

// MARK: - Coordinator actor

public typealias BootstrapProgressHandler = @Sendable (BootstrapProgressEvent) -> Void

/// Shared GUI/CLI bootstrap coordinator: audits the host, plans missing components and installs a private
/// Temurin 21 JRE, Google cmdline-tools, licenses, `platform-tools`, `emulator` and an optional system image.
public actor BootstrapCoordinatorActor {
    public nonisolated let paths: SDKPaths
    public nonisolated let environment: [String: String]

    public private(set) var currentPhase: BootstrapPhase = .auditing
    public private(set) var lastEvent: BootstrapProgressEvent?

    public static let totalSteps = 6

    private var activeTask: Task<BootstrapResult, Error>?
    private var lastAppliedSequence = 0
    private var runInstalled: [String] = []
    private var runReused: [String] = []
    private nonisolated let sequence = BootstrapEventSequence()

    public init(paths: SDKPaths, environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.paths = paths
        self.environment = environment
    }

    public var isRunning: Bool { activeTask != nil }

    // MARK: Audit & plan

    public func auditAndPlan(options: BootstrapOptions = .init()) -> BootstrapPlan {
        let idle = activeTask == nil
        if idle { currentPhase = .auditing }
        let plan = computePlan(options: options)
        if idle { currentPhase = plan.needsBootstrap ? .needsBootstrap : .ready }
        return plan
    }

    /// Target `SDKPaths` for `options` (honors `sdkRootOverride`, re-runs `SDKLocator.detectJavaHome`).
    public func resolveTargetPaths(options: BootstrapOptions = .init()) -> SDKPaths {
        targetPaths(sdkRoot: Self.normalizedSDKRoot(options.sdkRootOverride) ?? paths.sdkRoot, javaHome: nil)
    }

    private func targetPaths(sdkRoot: URL, javaHome: URL?) -> SDKPaths {
        let detectedJava = javaHome ?? SDKLocator.detectJavaHome(
            appSupportDir: paths.appSupportDir,
            environment: environment
        )
        return SDKPaths(
            sdkRoot: sdkRoot,
            avdHome: paths.avdHome,
            javaHome: detectedJava,
            hostClashConfigURL: paths.hostClashConfigURL,
            stagingAssetsDir: paths.stagingAssetsDir,
            mumuBackupURL: paths.mumuBackupURL,
            appSupportDir: paths.appSupportDir
        )
    }

    private func computePlan(options: BootstrapOptions) -> BootstrapPlan {
        let target = resolveTargetPaths(options: options)
        let fm = FileManager.default
        let force = options.forceReinstall
        let mib: Int64 = 1024 * 1024

        let javaPresent = target.javaHome != nil
        let cmdlinePresent = fm.isExecutableFile(atPath: target.sdkManagerURL.path)
            && fm.isExecutableFile(atPath: target.avdManagerURL.path)
        let platformToolsPresent = fm.isExecutableFile(atPath: target.adbURL.path)
        let emulatorPresent = fm.isExecutableFile(atPath: target.emulatorURL.path)
        let imagePresent = Self.isSystemImageInstalled(options.systemImagePackage, sdkRoot: target.sdkRoot)

        func item(_ id: String, _ title: String, present: Bool, mb: Int, presentDetail: String, installDetail: String) -> BootstrapPlanItem {
            let install = !present || force
            return BootstrapPlanItem(
                id: id,
                title: title,
                action: install ? BootstrapPlanItem.actionInstall : BootstrapPlanItem.actionReuse,
                estimatedMB: install ? mb : 0,
                detail: install ? installDetail : presentDetail
            )
        }

        var items: [BootstrapPlanItem] = [
            item(
                "jre",
                "Java 17+ runtime (Temurin 21 JRE)",
                present: javaPresent,
                mb: BootstrapCatalog.estimatedJREMB,
                presentDetail: target.javaHome?.path ?? "",
                installDetail: "Install \(BootstrapCatalog.pinnedTemurin21JRE.releaseName) (aarch64) → \(target.managedJRERootURL.path)"
            ),
            item(
                "cmdline-tools",
                "Android SDK Command-line Tools",
                present: cmdlinePresent,
                mb: BootstrapCatalog.estimatedCmdlineToolsMB,
                presentDetail: target.sdkManagerURL.path,
                installDetail: "Install cmdline-tools → \(target.sdkRoot.appendingPathComponent("cmdline-tools/latest").path)"
            ),
            item(
                "platform-tools",
                "Android SDK Platform-Tools (adb)",
                present: platformToolsPresent,
                mb: BootstrapCatalog.estimatedPlatformToolsMB,
                presentDetail: target.adbURL.path,
                installDetail: "sdkmanager platform-tools"
            ),
            item(
                "emulator",
                "Android Emulator",
                present: emulatorPresent,
                mb: BootstrapCatalog.estimatedEmulatorMB,
                presentDetail: target.emulatorURL.path,
                installDetail: "sdkmanager emulator"
            )
        ]
        if options.includeSystemImage {
            items.append(item(
                "system-image",
                "System image \(options.systemImagePackage)",
                present: imagePresent,
                mb: BootstrapCatalog.estimatedSystemImageMB,
                presentDetail: Self.systemImageDirectory(options.systemImagePackage, sdkRoot: target.sdkRoot)?.path ?? "",
                installDetail: "sdkmanager \(options.systemImagePackage)"
            ))
        } else {
            items.append(BootstrapPlanItem(
                id: "system-image",
                title: "System image \(options.systemImagePackage)",
                action: BootstrapPlanItem.actionSkip,
                estimatedMB: 0,
                detail: "Skipped by option"
            ))
        }

        let needsBootstrap = items.contains { $0.action == BootstrapPlanItem.actionInstall }
        let missingRequired = [javaPresent, cmdlinePresent, platformToolsPresent, emulatorPresent].filter { !$0 }.count
        let totalMB = items.filter { $0.action == BootstrapPlanItem.actionInstall }.reduce(0) { $0 + $1.estimatedMB }
        let imageNeeded = items.contains { $0.id == "system-image" && $0.action == BootstrapPlanItem.actionInstall }

        let minimumRequired: Int64
        if imageNeeded {
            minimumRequired = max(options.minimumFreeBytesForImage, Int64(totalMB) * mib * 2)
        } else if needsBootstrap {
            minimumRequired = Int64(totalMB) * mib * 3
        } else {
            minimumRequired = 0
        }
        let available = Self.availableDiskBytes(near: target.sdkRoot)
        let sufficient = minimumRequired == 0 || (available >= 0 && available >= minimumRequired)

        let proxy = try? resolveProxy(options: options)

        return BootstrapPlan(
            items: items,
            needsBootstrap: needsBootstrap,
            missingRequiredCount: missingRequired,
            availableDiskBytes: available,
            minimumRequiredDiskBytes: minimumRequired,
            diskSpaceSufficient: sufficient,
            sdkRoot: target.sdkRoot.path,
            javaHome: target.javaHome?.path,
            detectedProxy: proxy?.displayString,
            totalEstimatedDownloadMB: totalMB
        )
    }

    // MARK: Run

    public func cancel() {
        activeTask?.cancel()
    }

    public func runBootstrap(
        options: BootstrapOptions = .init(),
        onProgress: BootstrapProgressHandler? = nil
    ) async throws -> BootstrapResult {
        guard activeTask == nil else { throw BootstrapError.alreadyRunning }
        let task = Task { try await self.performBootstrap(options: options, onProgress: onProgress) }
        activeTask = task
        defer { activeTask = nil }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// Non-throwing variant: failures map to `finalPhase` `.failed` / `.cancelled` with `errorMessage` and a fresh
    /// `DoctorReport` of the target paths.
    public func runBootstrapCapturingResult(
        options: BootstrapOptions = .init(),
        onProgress: BootstrapProgressHandler? = nil
    ) async -> BootstrapResult {
        do {
            return try await runBootstrap(options: options, onProgress: onProgress)
        } catch {
            let cancelled = error is CancellationError
            let isAlreadyRunning = (error as? BootstrapError) == .alreadyRunning
            let target = resolveTargetPaths(options: options)
            return BootstrapResult(
                finalPhase: cancelled ? .cancelled : .failed,
                installedComponents: isAlreadyRunning ? [] : runInstalled,
                reusedComponents: isAlreadyRunning ? [] : runReused,
                sdkRoot: target.sdkRoot.path,
                javaHome: target.javaHome?.path,
                doctorReport: SDKLocator.runDoctor(paths: target),
                errorMessage: cancelled ? "Bootstrap cancelled" : SecretRedactor.redact(error.localizedDescription)
            )
        }
    }

    private func performBootstrap(
        options: BootstrapOptions,
        onProgress: BootstrapProgressHandler?
    ) async throws -> BootstrapResult {
        let fm = FileManager.default
        let total = Self.totalSteps
        runInstalled = []
        runReused = []

        do {
            emit(.auditing, step: 0, stepFraction: 0, "Auditing Java runtime and Android SDK…", onProgress)
            try validate(options: options)
            let proxy = try resolveProxy(options: options)
            let plan = computePlan(options: options)
            emit(.planning, step: 0, stepFraction: 0, plan.needsBootstrap
                 ? "Planning \(plan.totalEstimatedDownloadMB) MB of downloads…"
                 : "All components present; verifying…", onProgress)

            let sdkRoot = URL(fileURLWithPath: plan.sdkRoot, isDirectory: true)
            var javaHome = plan.javaHome.map { URL(fileURLWithPath: $0, isDirectory: true) }

            if plan.needsBootstrap {
                // Fail closed BEFORE downloading anything.
                if !plan.diskSpaceSufficient {
                    throw BootstrapError.insufficientDiskSpace(
                        requiredBytes: plan.minimumRequiredDiskBytes,
                        availableBytes: plan.availableDiskBytes
                    )
                }

                let tmpRoot = paths.appSupportDir.appendingPathComponent("tmp", isDirectory: true)
                try BootstrapEngineHelpers.createPrivateDirectory(tmpRoot)
                let tempDir = tmpRoot.appendingPathComponent("bootstrap-\(UUID().uuidString)", isDirectory: true)
                try fm.createDirectory(at: tempDir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                defer { try? fm.removeItem(at: tempDir) }

                // Step 1 — JRE
                if plan.item("jre")?.action == BootstrapPlanItem.actionInstall {
                    emit(.installingJRE, step: 1, stepFraction: 0, "Installing private Temurin 21 JRE…", onProgress)
                    javaHome = try await installJRE(tempDir: tempDir, proxy: proxy, options: options, onProgress: onProgress)
                    runInstalled.append("jre")
                } else {
                    runReused.append("jre")
                }
                guard let resolvedJava = javaHome else {
                    throw BootstrapError.javaVerificationFailed("no Java 17+ runtime available after JRE step")
                }
                try Task.checkCancellation()

                // Step 2 — cmdline-tools
                if plan.item("cmdline-tools")?.action == BootstrapPlanItem.actionInstall {
                    emit(.installingCmdlineTools, step: 2, stepFraction: 0, "Installing Android cmdline-tools…", onProgress)
                    try await installCmdlineTools(sdkRoot: sdkRoot, tempDir: tempDir, proxy: proxy, options: options, onProgress: onProgress)
                    runInstalled.append("cmdline-tools")
                } else {
                    runReused.append("cmdline-tools")
                }
                try Task.checkCancellation()

                let corePackages = BootstrapCatalog.coreSDKPackages.filter {
                    plan.item($0)?.action == BootstrapPlanItem.actionInstall
                }
                let imageNeeded = plan.item("system-image")?.action == BootstrapPlanItem.actionInstall

                // Step 3 — licenses
                if !corePackages.isEmpty || imageNeeded {
                    emit(.acceptingLicenses, step: 3, stepFraction: 0, "Accepting Android SDK licenses…", onProgress)
                    try await acceptLicenses(sdkRoot: sdkRoot, javaHome: resolvedJava, proxy: proxy)
                }
                try Task.checkCancellation()

                // Step 4 — platform-tools / emulator
                for pkg in BootstrapCatalog.coreSDKPackages where !corePackages.contains(pkg) {
                    runReused.append(pkg)
                }
                if !corePackages.isEmpty {
                    emit(.installingSDKPackages, step: 4, stepFraction: 0, "Installing \(corePackages.joined(separator: ", "))…", onProgress)
                    try await installSDKPackages(
                        corePackages,
                        phase: .installingSDKPackages,
                        step: 4,
                        sdkRoot: sdkRoot,
                        javaHome: resolvedJava,
                        proxy: proxy,
                        onProgress: onProgress
                    )
                    let probe = targetPaths(sdkRoot: sdkRoot, javaHome: resolvedJava)
                    if corePackages.contains("platform-tools"), !fm.isExecutableFile(atPath: probe.adbURL.path) {
                        throw BootstrapError.toolMissing("adb not found after installing platform-tools")
                    }
                    if corePackages.contains("emulator"), !fm.isExecutableFile(atPath: probe.emulatorURL.path) {
                        throw BootstrapError.toolMissing("emulator not found after installing emulator")
                    }
                    runInstalled.append(contentsOf: corePackages)
                }
                try Task.checkCancellation()

                // Step 5 — system image
                if imageNeeded {
                    emit(.installingSystemImage, step: 5, stepFraction: 0, "Installing \(options.systemImagePackage)…", onProgress)
                    try await installSDKPackages(
                        [options.systemImagePackage],
                        phase: .installingSystemImage,
                        step: 5,
                        sdkRoot: sdkRoot,
                        javaHome: resolvedJava,
                        proxy: proxy,
                        onProgress: onProgress
                    )
                    guard Self.isSystemImageInstalled(options.systemImagePackage, sdkRoot: sdkRoot) else {
                        throw BootstrapError.toolMissing("system image \(options.systemImagePackage) not found after install")
                    }
                    runInstalled.append("system-image")
                } else if plan.item("system-image")?.action == BootstrapPlanItem.actionReuse {
                    runReused.append("system-image")
                }
            } else {
                runReused = plan.items.filter { $0.action == BootstrapPlanItem.actionReuse }.map(\.id)
            }

            // Step 6 — re-detect & doctor
            let finalPaths = targetPaths(sdkRoot: sdkRoot, javaHome: javaHome)
            let report = SDKLocator.runDoctor(paths: finalPaths)
            emit(.ready, step: total, stepFraction: 1, "Environment ready", onProgress)
            return BootstrapResult(
                finalPhase: .ready,
                installedComponents: runInstalled,
                reusedComponents: runReused,
                sdkRoot: finalPaths.sdkRoot.path,
                javaHome: finalPaths.javaHome?.path,
                doctorReport: report,
                errorMessage: nil
            )
        } catch {
            let step = lastEvent?.stepIndex ?? 0
            if error is CancellationError || Task.isCancelled {
                emit(.cancelled, step: step, stepFraction: 0, "Bootstrap cancelled; temporary files removed", onProgress)
                throw CancellationError()
            }
            emit(.failed, step: step, stepFraction: 0, SecretRedactor.redact(error.localizedDescription), onProgress)
            throw error
        }
    }

    // MARK: Step 1 — JRE

    private func installJRE(
        tempDir: URL,
        proxy: BootstrapProxyConfig?,
        options: BootstrapOptions,
        onProgress: BootstrapProgressHandler?
    ) async throws -> URL {
        let fm = FileManager.default
        var descriptor = BootstrapCatalog.pinnedTemurin21JRE
        do {
            let data = try await BootstrapIO.fetchData(
                from: BootstrapCatalog.adoptiumJREMetadataURL,
                allowedHosts: BootstrapCatalog.allowedAdoptiumMetadataHosts,
                maxBytes: 4 * 1024 * 1024,
                proxy: proxy
            )
            descriptor = try BootstrapEngineHelpers.parseAdoptiumJREMetadata(data)
        } catch {
            if Task.isCancelled { throw CancellationError() }
            descriptor = BootstrapCatalog.pinnedTemurin21JRE
        }
        guard let downloadURL = URL(string: descriptor.downloadURL) else {
            throw BootstrapError.invalidMetadata("invalid JRE download URL")
        }
        try BootstrapEngineHelpers.validateHTTPSURL(downloadURL, allowedHosts: BootstrapCatalog.allowedJREHosts)
        guard BootstrapEngineHelpers.isSafePathComponent(descriptor.releaseName) else {
            throw BootstrapError.invalidMetadata("unsafe JRE release name")
        }

        let partial = tempDir.appendingPathComponent("jre.tar.gz.partial")
        let archive = tempDir.appendingPathComponent("jre.tar.gz")
        try await BootstrapIO.download(
            from: downloadURL,
            to: partial,
            allowedHosts: BootstrapCatalog.allowedJREHosts,
            expectedSize: descriptor.expectedSizeBytes,
            proxy: proxy,
            onProgress: downloadProgressHandler(phase: .installingJRE, step: 1, label: descriptor.fileName, onProgress: onProgress)
        )
        try BootstrapEngineHelpers.verifyFileIntegrity(
            at: partial,
            expectedSize: descriptor.expectedSizeBytes,
            expectedSHA256: descriptor.expectedSHA256,
            expectedSHA1: nil
        )
        try fm.moveItem(at: partial, to: archive)
        try Task.checkCancellation()

        emit(.installingJRE, step: 1, stepFraction: 0.8, "Extracting \(descriptor.releaseName)…", onProgress)
        let unpack = tempDir.appendingPathComponent("jre-unpack", isDirectory: true)
        try await Task.detached(priority: .utility) {
            try BootstrapEngineHelpers.extractTarballSafely(archiveURL: archive, destinationDir: unpack)
        }.value

        let tops = try fm.contentsOfDirectory(at: unpack, includingPropertiesForKeys: nil)
            .filter { !$0.lastPathComponent.hasPrefix(".") }
            .filter { fm.isExecutableFile(atPath: $0.appendingPathComponent("Contents/Home/bin/java").path) }
        guard tops.count == 1, let top = tops.first else {
            throw BootstrapError.extractionFailed("expected exactly one <top>/Contents/Home/bin/java in JRE archive")
        }

        let runtimeRoot = paths.managedJRERootURL
        try fm.createDirectory(at: runtimeRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        let target = runtimeRoot.appendingPathComponent(descriptor.releaseName, isDirectory: true)

        // P2-01: Stage onto same volume, clear quarantine & verify before atomic swap with UUID backup rollback.
        let stagingOnVol = runtimeRoot.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: stagingOnVol) }
        try fm.moveItem(at: top, to: stagingOnVol)
        BootstrapEngineHelpers.removeQuarantine(at: stagingOnVol)
        guard let stagedMajor = SDKLocator.javaMajorVersion(at: stagingOnVol.appendingPathComponent("Contents/Home/bin/java")),
              stagedMajor >= SDKLocator.minimumJavaMajorVersion else {
            throw BootstrapError.javaVerificationFailed("extracted JRE did not report Java 17+")
        }

        var needsMove = true
        var backupOnVol: URL? = nil
        if fm.fileExists(atPath: target.path) {
            let existingJava = target.appendingPathComponent("Contents/Home/bin/java")
            let existingValid = (SDKLocator.javaMajorVersion(at: existingJava) ?? 0) >= SDKLocator.minimumJavaMajorVersion
            if existingValid && !options.forceReinstall {
                needsMove = false
            } else {
                let backup = runtimeRoot.appendingPathComponent(".backup-\(UUID().uuidString)", isDirectory: true)
                try fm.moveItem(at: target, to: backup)
                backupOnVol = backup
            }
        }
        do {
            if needsMove {
                try fm.moveItem(at: stagingOnVol, to: target)
            }
            try Self.swapCurrentSymlink(runtimeRoot: runtimeRoot, releaseName: descriptor.releaseName)
            let home = paths.managedJRESymlinkURL
            guard let major = SDKLocator.javaMajorVersion(at: home.appendingPathComponent("bin/java")),
                  major >= SDKLocator.minimumJavaMajorVersion else {
                throw BootstrapError.javaVerificationFailed("managed JRE at \(home.path) did not report Java 17+")
            }
            if let backupOnVol {
                try? fm.removeItem(at: backupOnVol)
            }
            emit(.installingJRE, step: 1, stepFraction: 1, "Java \(major) runtime ready", onProgress)
            return home
        } catch {
            if let backupOnVol {
                try? fm.removeItem(at: target)
                try? fm.moveItem(at: backupOnVol, to: target)
            }
            throw error
        }
    }

    static func swapCurrentSymlink(runtimeRoot: URL, releaseName: String) throws {
        let fm = FileManager.default
        let current = runtimeRoot.appendingPathComponent("current")
        let tmpLink = runtimeRoot.appendingPathComponent(".current-\(UUID().uuidString)")
        try fm.createSymbolicLink(atPath: tmpLink.path, withDestinationPath: releaseName)
        if let attrs = try? fm.attributesOfItem(atPath: current.path),
           (attrs[.type] as? FileAttributeType) == .typeDirectory {
            let stamp = Int(Date().timeIntervalSince1970)
            try fm.moveItem(at: current, to: runtimeRoot.appendingPathComponent("current.replaced-\(stamp)"))
        }
        guard rename(tmpLink.path, current.path) == 0 else {
            let code = errno
            try? fm.removeItem(at: tmpLink)
            throw BootstrapError.extractionFailed("atomic swap of runtime/jre/current failed (errno \(code))")
        }
    }

    // MARK: Step 2 — cmdline-tools

    private func installCmdlineTools(
        sdkRoot: URL,
        tempDir: URL,
        proxy: BootstrapProxyConfig?,
        options: BootstrapOptions,
        onProgress: BootstrapProgressHandler?
    ) async throws {
        let fm = FileManager.default
        let pinned = BootstrapCatalog.pinnedCmdlineToolsArm64
        var descriptor = pinned
        do {
            let data = try await BootstrapIO.fetchData(
                from: BootstrapCatalog.googleRepositoryURL,
                allowedHosts: BootstrapCatalog.allowedGoogleHosts,
                maxBytes: 64 * 1024 * 1024,
                proxy: proxy
            )
            descriptor = try BootstrapEngineHelpers.parseGoogleRepositoryCmdlineTools(data)
        } catch {
            if Task.isCancelled { throw CancellationError() }
            descriptor = pinned
        }
        guard let officialURL = URL(string: descriptor.downloadURL) else {
            throw BootstrapError.invalidMetadata("invalid cmdline-tools URL")
        }
        try BootstrapEngineHelpers.validateHTTPSURL(officialURL, allowedHosts: BootstrapCatalog.allowedGoogleHosts)

        // Same archive as the pinned baseline → also enforce the pinned SHA-256 (belt and braces).
        var expectedSHA256 = descriptor.expectedSHA256
        if expectedSHA256 == nil, officialURL.lastPathComponent == URL(string: pinned.downloadURL)?.lastPathComponent {
            expectedSHA256 = pinned.expectedSHA256
        }

        var downloadURL = officialURL
        var allowedHosts: Set<String>? = BootstrapCatalog.allowedGoogleHosts
        if let mirrorRaw = options.mirrorBaseURL?.trimmingCharacters(in: .whitespacesAndNewlines), !mirrorRaw.isEmpty {
            // R12-P1-07: Refuse untrusted custom mirrors when only weak SHA-1 (no SHA-256) is available.
            guard expectedSHA256 != nil else {
                throw BootstrapError.integrityMismatch(
                    "Refusing custom mirror for cmdline-tools without a pinned SHA-256 digest (SHA-1 only is insufficient for untrusted mirrors)."
                )
            }
            let base = try Self.validatedMirrorBase(mirrorRaw)
            downloadURL = base.appendingPathComponent(officialURL.lastPathComponent)
            allowedHosts = nil
        }

        let partial = tempDir.appendingPathComponent("cmdline-tools.zip.partial")
        let archive = tempDir.appendingPathComponent("cmdline-tools.zip")
        try await BootstrapIO.download(
            from: downloadURL,
            to: partial,
            allowedHosts: allowedHosts,
            expectedSize: descriptor.expectedSizeBytes,
            proxy: proxy,
            onProgress: downloadProgressHandler(
                phase: .installingCmdlineTools,
                step: 2,
                label: officialURL.lastPathComponent,
                onProgress: onProgress
            )
        )
        try BootstrapEngineHelpers.verifyFileIntegrity(
            at: partial,
            expectedSize: descriptor.expectedSizeBytes,
            expectedSHA256: expectedSHA256,
            expectedSHA1: descriptor.expectedSHA1
        )
        try fm.moveItem(at: partial, to: archive)
        try Task.checkCancellation()

        emit(.installingCmdlineTools, step: 2, stepFraction: 0.8, "Extracting cmdline-tools \(descriptor.versionLabel)…", onProgress)
        let unpack = tempDir.appendingPathComponent("cmdline-unpack", isDirectory: true)
        try await Task.detached(priority: .utility) {
            try BootstrapEngineHelpers.extractZipSafely(archiveURL: archive, destinationDir: unpack)
        }.value
        let staged = unpack.appendingPathComponent("cmdline-tools", isDirectory: true)
        let stagedSDKManager = staged.appendingPathComponent("bin/sdkmanager")
        let stagedAVDManager = staged.appendingPathComponent("bin/avdmanager")
        guard fm.fileExists(atPath: stagedSDKManager.path), fm.fileExists(atPath: stagedAVDManager.path) else {
            throw BootstrapError.extractionFailed("cmdline-tools/bin/sdkmanager or avdmanager missing from archive")
        }
        Self.ensureExecutableBits(in: staged.appendingPathComponent("bin", isDirectory: true))

        let parent = sdkRoot.appendingPathComponent("cmdline-tools", isDirectory: true)
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let latest = parent.appendingPathComponent("latest", isDirectory: true)

        // P2-01: Stage on target volume, strip quarantine & validate BEFORE atomic swap + UUID backup rollback.
        let staging = parent.appendingPathComponent(".nexus-staging-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: staging) }
        try fm.moveItem(at: staged, to: staging)
        BootstrapEngineHelpers.removeQuarantine(at: staging)
        guard fm.isExecutableFile(atPath: staging.appendingPathComponent("bin/sdkmanager").path),
              fm.isExecutableFile(atPath: staging.appendingPathComponent("bin/avdmanager").path) else {
            throw BootstrapError.toolMissing("sdkmanager or avdmanager not executable in staged cmdline-tools")
        }

        var backup: URL? = nil
        if fm.fileExists(atPath: latest.path) || (try? fm.destinationOfSymbolicLink(atPath: latest.path)) != nil {
            let valid = fm.isExecutableFile(atPath: latest.appendingPathComponent("bin/sdkmanager").path)
                && fm.isExecutableFile(atPath: latest.appendingPathComponent("bin/avdmanager").path)
            if valid && !options.forceReinstall {
                return
            }
            let backupURL = parent.appendingPathComponent(".latest.backup-\(UUID().uuidString)", isDirectory: true)
            try fm.moveItem(at: latest, to: backupURL)
            backup = backupURL
        }
        do {
            guard rename(staging.path, latest.path) == 0 else {
                throw BootstrapError.extractionFailed("atomic move into \(latest.path) failed (errno \(errno))")
            }
            guard fm.isExecutableFile(atPath: latest.appendingPathComponent("bin/sdkmanager").path),
                  fm.isExecutableFile(atPath: latest.appendingPathComponent("bin/avdmanager").path) else {
                throw BootstrapError.toolMissing("sdkmanager or avdmanager not executable after install")
            }
            if let backup {
                try? fm.removeItem(at: backup)
            }
        } catch {
            if let backup {
                try? fm.removeItem(at: latest)
                try? fm.moveItem(at: backup, to: latest)
            }
            throw error
        }
        emit(.installingCmdlineTools, step: 2, stepFraction: 1, "cmdline-tools \(descriptor.versionLabel) ready", onProgress)
    }

    static func validatedMirrorBase(_ raw: String) throws -> URL {
        guard !BootstrapProxyConfig.containsControlCharacters(raw), !raw.contains(where: { $0.isWhitespace }) else {
            throw BootstrapError.invalidOption("mirror URL contains whitespace or control characters")
        }
        guard let components = URLComponents(string: raw), let url = components.url else {
            throw BootstrapError.invalidOption("mirror URL is not parseable")
        }
        guard components.query == nil, components.fragment == nil else {
            throw BootstrapError.invalidOption("mirror URL must not contain query or fragment")
        }
        try BootstrapEngineHelpers.validateHTTPSURL(url, allowedHostsOrAny: nil)
        return url
    }

    static func ensureExecutableBits(in binDir: URL) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: binDir, includingPropertiesForKeys: nil) else { return }
        for file in files where !fm.isExecutableFile(atPath: file.path) {
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }
    }

    // MARK: Steps 3–5 — sdkmanager

    private func sdkManagerEnvironment(javaHome: URL, sdkRoot: URL, proxy: BootstrapProxyConfig?) -> [String: String] {
        var env = environment
        env["JAVA_HOME"] = javaHome.path
        env["SKIP_JDK_VERSION_CHECK"] = "1"
        env["ANDROID_HOME"] = sdkRoot.path
        env["ANDROID_SDK_ROOT"] = sdkRoot.path
        let existingPath = env["PATH"].flatMap { $0.isEmpty ? nil : $0 } ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        env["PATH"] = javaHome.appendingPathComponent("bin").path + ":" + existingPath
        if let socks = proxy?.javaOptsValue {
            let existing = env["JAVA_OPTS"].flatMap { $0.isEmpty ? nil : $0 }
            env["JAVA_OPTS"] = [existing, socks].compactMap { $0 }.joined(separator: " ")
        }
        return env
    }

    private func sdkManagerCommand(sdkRoot: URL) throws -> URL {
        let url = sdkRoot.appendingPathComponent("cmdline-tools/latest/bin/sdkmanager")
        guard FileManager.default.isExecutableFile(atPath: url.path) else {
            throw BootstrapError.toolMissing(url.path)
        }
        return url
    }

    private func acceptLicenses(sdkRoot: URL, javaHome: URL, proxy: BootstrapProxyConfig?) async throws {
        let sdkmanager = try sdkManagerCommand(sdkRoot: sdkRoot)
        let arguments = ["--sdk_root=\(sdkRoot.path)"] + (proxy?.sdkManagerArguments ?? []) + ["--licenses"]
        let timeout: TimeInterval = 900
        let outcome = try await BootstrapIO.runStreaming(
            executable: sdkmanager,
            arguments: arguments,
            environment: sdkManagerEnvironment(javaHome: javaHome, sdkRoot: sdkRoot, proxy: proxy),
            stdinData: Data(String(repeating: "y\n", count: 64).utf8),
            timeout: timeout,
            onLine: { _ in }
        )
        let command = ([sdkmanager.path] + arguments).joined(separator: " ")
        if outcome.cancelled { throw CancellationError() }
        if outcome.timedOut { throw BootstrapError.processTimedOut(command: command, seconds: Int(timeout)) }
        // P2-02: Never mask a non-zero exit code behind a pre-existing license file.
        // Note: newer Google cmdline-tools (e.g. 17093898+) exit 0 with "The --licenses option is no longer needed."
        // without creating licenses/android-sdk-license, so exitCode == 0 is the authoritative success signal.
        guard outcome.exitCode == 0 else {
            throw BootstrapError.processFailed(
                command: command,
                exitCode: outcome.exitCode,
                output: SecretRedactor.redact(String(outcome.outputTail.suffix(4096)))
            )
        }
    }

    private func installSDKPackages(
        _ packages: [String],
        phase: BootstrapPhase,
        step: Int,
        sdkRoot: URL,
        javaHome: URL,
        proxy: BootstrapProxyConfig?,
        onProgress: BootstrapProgressHandler?
    ) async throws {
        let sdkmanager = try sdkManagerCommand(sdkRoot: sdkRoot)
        let arguments = ["--sdk_root=\(sdkRoot.path)"] + (proxy?.sdkManagerArguments ?? []) + packages
        let throttle = BootstrapProgressThrottle()
        let label = packages.joined(separator: ", ")
        let totalTimeout: TimeInterval = (phase == .installingSystemImage) ? 1800 : 600
        let idleTimeout: TimeInterval = 180
        let outcome = try await BootstrapIO.runStreaming(
            executable: sdkmanager,
            arguments: arguments,
            environment: sdkManagerEnvironment(javaHome: javaHome, sdkRoot: sdkRoot, proxy: proxy),
            stdinData: Data(String(repeating: "y\n", count: 32).utf8),
            timeout: totalTimeout,
            idleTimeout: idleTimeout,
            onLine: { [self] line in
                guard let stepFraction = BootstrapEngineHelpers.parseSDKManagerProgress(line) else { return }
                let overall = Self.overallFraction(step: step, stepFraction: stepFraction)
                guard throttle.shouldEmit(fraction: overall) else { return }
                let percent = Int((stepFraction * 100).rounded())
                emitDetached(
                    BootstrapProgressEvent(
                        phase: phase,
                        stepIndex: step,
                        totalSteps: Self.totalSteps,
                        fraction: overall,
                        message: "sdkmanager \(label): \(percent)%"
                    ),
                    onProgress
                )
            }
        )
        let command = ([sdkmanager.path] + arguments).joined(separator: " ")
        if outcome.cancelled { throw CancellationError() }
        if outcome.timedOut {
            let reportedSeconds = Int(outcome.idleTimedOut ? idleTimeout : totalTimeout)
            throw BootstrapError.processTimedOut(command: command, seconds: reportedSeconds)
        }
        guard outcome.exitCode == 0 else {
            throw BootstrapError.processFailed(
                command: command,
                exitCode: outcome.exitCode,
                output: SecretRedactor.redact(String(outcome.outputTail.suffix(4096)))
            )
        }
        emit(phase, step: step, stepFraction: 1, "\(label) installed", onProgress)
    }

    // MARK: Validation / resolution

    /// Validates all bootstrap options up front (reused by CLI `--plan-only` / GUI before any network or disk I/O — R12-P1-05).
    public static func validate(options: BootstrapOptions) throws {
        if let raw = options.sdkRootOverride, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard !BootstrapProxyConfig.containsControlCharacters(raw) else {
                throw BootstrapError.invalidOption("sdkRootOverride contains control characters")
            }
            let expanded = (raw.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath
            guard expanded.hasPrefix("/") else {
                throw BootstrapError.invalidOption("sdkRootOverride must be an absolute path")
            }
        }
        if options.includeSystemImage, Self.systemImageDirectory(options.systemImagePackage, sdkRoot: URL(fileURLWithPath: "/")) == nil {
            throw BootstrapError.invalidOption("invalid system image package '\(options.systemImagePackage)'")
        }
        if let proxyRaw = options.proxyURL?.trimmingCharacters(in: .whitespacesAndNewlines), !proxyRaw.isEmpty {
            _ = try BootstrapProxyConfig.parse(proxyRaw)
        }
        if let mirror = options.mirrorBaseURL?.trimmingCharacters(in: .whitespacesAndNewlines), !mirror.isEmpty {
            _ = try Self.validatedMirrorBase(mirror)
        }
        guard options.minimumFreeBytesForImage >= 0 else {
            throw BootstrapError.invalidOption("minimumFreeBytesForImage must be >= 0")
        }
    }

    private func validate(options: BootstrapOptions) throws {
        try Self.validate(options: options)
    }

    /// Explicit `options.proxyURL` (throws when invalid) → environment / macOS system proxy → `nil`.
    private func resolveProxy(options: BootstrapOptions) throws -> BootstrapProxyConfig? {
        if let raw = options.proxyURL, !raw.trimmingCharacters(in: .whitespaces).isEmpty {
            return try BootstrapProxyConfig.parse(raw)
        }
        return BootstrapProxyConfig.detectFromEnvironmentOrSystem(environment: environment)
    }

    static func normalizedSDKRoot(_ raw: String?) -> URL? {
        guard let path = SDKLocator.nonEmptyPath(raw) else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
    }

    /// `system-images;android-33;google_apis_playstore;arm64-v8a` → `<sdkRoot>/system-images/android-33/...`,
    /// or `nil` when the package id is malformed.
    static func systemImageDirectory(_ package: String, sdkRoot: URL) -> URL? {
        let parts = package.split(separator: ";", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 4, parts[0] == "system-images", parts[1].hasPrefix("android-") else { return nil }
        guard parts.allSatisfy({ BootstrapEngineHelpers.isSafePathComponent($0) }) else { return nil }
        return parts.reduce(sdkRoot) { $0.appendingPathComponent($1, isDirectory: true) }
    }

    static func isSystemImageInstalled(_ package: String, sdkRoot: URL) -> Bool {
        guard let dir = systemImageDirectory(package, sdkRoot: sdkRoot) else { return false }
        let fm = FileManager.default
        return fm.fileExists(atPath: dir.appendingPathComponent("ramdisk.img").path)
            || fm.fileExists(atPath: dir.appendingPathComponent("system.img").path)
    }

    static func availableDiskBytes(near url: URL) -> Int64 {
        let fm = FileManager.default
        var probe = url.standardizedFileURL
        while !fm.fileExists(atPath: probe.path), probe.path != "/" {
            probe = probe.deletingLastPathComponent()
        }
        guard let values = try? probe.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey
        ]) else {
            return -1
        }
        if let important = values.volumeAvailableCapacityForImportantUsage, important > 0 {
            return important
        }
        if let plain = values.volumeAvailableCapacity {
            return Int64(plain)
        }
        return -1
    }

    // MARK: Progress

    static func overallFraction(step: Int, stepFraction: Double) -> Double {
        guard step > 0 else { return 0 }
        let clampedStep = min(step, totalSteps)
        let clampedFraction = min(max(stepFraction, 0), 1)
        return min(max((Double(clampedStep - 1) + clampedFraction) / Double(totalSteps), 0), 1)
    }

    private func emit(
        _ phase: BootstrapPhase,
        step: Int,
        stepFraction: Double,
        _ message: String,
        _ onProgress: BootstrapProgressHandler?
    ) {
        let event = BootstrapProgressEvent(
            phase: phase,
            stepIndex: step,
            totalSteps: Self.totalSteps,
            fraction: phase == .ready ? 1 : Self.overallFraction(step: step, stepFraction: stepFraction),
            message: message
        )
        apply(event, sequence: sequence.next())
        onProgress?(event)
    }

    private func apply(_ event: BootstrapProgressEvent, sequence seq: Int) {
        guard seq > lastAppliedSequence else { return }
        lastAppliedSequence = seq
        lastEvent = event
        currentPhase = event.phase
    }

    /// Emits from non-isolated contexts (download / child-process threads) while keeping `lastEvent` monotonic.
    private nonisolated func emitDetached(_ event: BootstrapProgressEvent, _ onProgress: BootstrapProgressHandler?) {
        let seq = sequence.next()
        onProgress?(event)
        Task { await self.apply(event, sequence: seq) }
    }

    private nonisolated func downloadProgressHandler(
        phase: BootstrapPhase,
        step: Int,
        label: String,
        onProgress: BootstrapProgressHandler?
    ) -> @Sendable (Int64, Int64?) -> Void {
        let throttle = BootstrapProgressThrottle()
        return { [self] written, total in
            let stepFraction: Double
            if let total, total > 0 {
                stepFraction = 0.8 * min(Double(written) / Double(total), 1)
            } else {
                stepFraction = 0
            }
            let overall = Self.overallFraction(step: step, stepFraction: stepFraction)
            let complete = total.map { written >= $0 } ?? false
            guard complete || throttle.shouldEmit(fraction: overall) else { return }
            let mb = Double(written) / 1_048_576
            let message: String
            if let total, total > 0 {
                message = String(format: "Downloading %@ (%.1f / %.1f MB)", label, mb, Double(total) / 1_048_576)
            } else {
                message = String(format: "Downloading %@ (%.1f MB)", label, mb)
            }
            emitDetached(
                BootstrapProgressEvent(
                    phase: phase,
                    stepIndex: step,
                    totalSteps: Self.totalSteps,
                    fraction: overall,
                    message: message,
                    bytesDownloaded: written,
                    bytesTotal: total
                ),
                onProgress
            )
        }
    }
}
