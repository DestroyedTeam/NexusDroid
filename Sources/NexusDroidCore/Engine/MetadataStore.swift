import Foundation

public struct ProtectionPolicyStore: Codable, Equatable, Sendable {
    public var customProtected: [String]
    public var unlockedDefaults: [String]

    public init(customProtected: [String] = [], unlockedDefaults: [String] = []) {
        self.customProtected = customProtected
        self.unlockedDefaults = unlockedDefaults
    }
}

public final class MetadataStore: @unchecked Sendable {
    public let baseDirectory: URL
    private let instancesDir: URL
    private let runtimeDir: URL
    private let logsDir: URL
    private let protectionPolicyURL: URL
    private let lock = NSLock()
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(baseDirectory: URL = SDKLocator.detect().appSupportDir) {
        self.baseDirectory = baseDirectory
        self.instancesDir = baseDirectory.appendingPathComponent("instances", isDirectory: true)
        self.runtimeDir = baseDirectory.appendingPathComponent("runtime", isDirectory: true)
        self.logsDir = baseDirectory.appendingPathComponent("logs", isDirectory: true)
        self.protectionPolicyURL = baseDirectory.appendingPathComponent("protection-policy.json")

        self.encoder = JSONEncoder()
        self.encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        self.encoder.dateEncodingStrategy = .iso8601

        self.decoder = JSONDecoder()
        self.decoder.dateDecodingStrategy = .iso8601
    }

    public func ensureDirectories() throws {
        let fm = FileManager.default
        for dir in [baseDirectory, instancesDir, runtimeDir, logsDir] {
            if !fm.fileExists(atPath: dir.path) {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            }
        }
    }

    /// Validated & containment-checked metadata URL (F-P1-003).
    public func safeMetadataURL(for avdName: String) throws -> URL {
        try ProtectedAVDGuard.validateAVDName(avdName)
        let candidate = instancesDir.appendingPathComponent("\(avdName).json")
        return try ProtectedAVDGuard.verifyContainment(childURL: candidate, within: instancesDir)
    }

    public func metadataURL(for avdName: String) -> URL {
        (try? safeMetadataURL(for: avdName)) ?? instancesDir.appendingPathComponent("invalid.json")
    }

    public func runtimeDirectory(for avdName: String) throws -> URL {
        try ProtectedAVDGuard.validateAVDName(avdName)
        try ensureDirectories()
        let dir = try ProtectedAVDGuard.verifyContainment(
            childURL: runtimeDir.appendingPathComponent(avdName, isDirectory: true),
            within: runtimeDir
        )
        if !FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        return dir
    }

    public func logFileURL(for avdName: String) throws -> URL {
        try ProtectedAVDGuard.validateAVDName(avdName)
        try ensureDirectories()
        return try ProtectedAVDGuard.verifyContainment(
            childURL: logsDir.appendingPathComponent("\(avdName).log"),
            within: logsDir
        )
    }

    public func load(avdName: String) -> InstanceMetadata {
        lock.lock()
        defer { lock.unlock() }
        guard let url = try? safeMetadataURL(for: avdName),
              let data = try? Data(contentsOf: url),
              let decoded = try? decoder.decode(InstanceMetadata.self, from: data) else {
            return InstanceMetadata(avdName: avdName)
        }
        return decoded
    }

    public func save(_ metadata: InstanceMetadata) throws {
        lock.lock()
        defer { lock.unlock() }
        try ensureDirectories()
        let url = try safeMetadataURL(for: metadata.avdName)
        var copy = metadata
        copy.updatedAt = Date()
        let data = try encoder.encode(copy)
        try data.write(to: url, options: .atomic)
    }

    public func delete(avdName: String) {
        lock.lock()
        defer { lock.unlock() }
        guard let metaURL = try? safeMetadataURL(for: avdName),
              let rtDir = try? ProtectedAVDGuard.verifyContainment(
                childURL: runtimeDir.appendingPathComponent(avdName, isDirectory: true),
                within: runtimeDir
              ) else {
            return
        }
        try? FileManager.default.removeItem(at: metaURL)
        try? FileManager.default.removeItem(at: rtDir)
    }

    // MARK: - Protection Policy Persistence (RELEASE-P2-02)

    public func loadProtectionPolicy() -> ProtectionPolicyStore {
        lock.lock()
        defer { lock.unlock() }
        guard let data = try? Data(contentsOf: protectionPolicyURL),
              let decoded = try? decoder.decode(ProtectionPolicyStore.self, from: data) else {
            return ProtectionPolicyStore()
        }
        return decoded
    }

    public func saveProtectionPolicy(_ policy: ProtectionPolicyStore) throws {
        lock.lock()
        defer { lock.unlock() }
        try ensureDirectories()
        let data = try encoder.encode(policy)
        try data.write(to: protectionPolicyURL, options: .atomic)
    }

    public func isProtected(_ avdName: String) -> Bool {
        let policy = loadProtectionPolicy()
        return ProtectedAVDGuard.isProtected(
            avdName,
            customProtected: Set(policy.customProtected),
            unlockedNames: Set(policy.unlockedDefaults)
        )
    }

    public func setProtection(avdName: String, protected isProtected: Bool) throws {
        try ProtectedAVDGuard.validateAVDName(avdName)
        var policy = loadProtectionPolicy()
        var custom = Set(policy.customProtected)
        var unlocked = Set(policy.unlockedDefaults)
        if ProtectedAVDGuard.defaultProtectedNames.contains(avdName) {
            if isProtected { unlocked.remove(avdName) } else { unlocked.insert(avdName) }
        } else {
            if isProtected { custom.insert(avdName) } else { custom.remove(avdName) }
        }
        policy.customProtected = custom.sorted()
        policy.unlockedDefaults = unlocked.sorted()
        try saveProtectionPolicy(policy)
    }
}
