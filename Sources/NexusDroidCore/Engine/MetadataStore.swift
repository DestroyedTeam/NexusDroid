import Foundation

public struct ProtectionPolicyStore: Codable, Equatable, Sendable {
    public var customProtected: [String]
    public var unlockedDefaults: [String]
    public var explicitlyUnlocked: [String]

    public init(customProtected: [String] = [], unlockedDefaults: [String] = [], explicitlyUnlocked: [String] = []) {
        self.customProtected = customProtected
        self.unlockedDefaults = unlockedDefaults
        self.explicitlyUnlocked = explicitlyUnlocked
    }

    private enum CodingKeys: String, CodingKey { case customProtected, unlockedDefaults, explicitlyUnlocked }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        customProtected = try c.decodeIfPresent([String].self, forKey: .customProtected) ?? []
        unlockedDefaults = try c.decodeIfPresent([String].self, forKey: .unlockedDefaults) ?? []
        explicitlyUnlocked = try c.decodeIfPresent([String].self, forKey: .explicitlyUnlocked) ?? []
    }
}

public final class MetadataStore: @unchecked Sendable {
    public let baseDirectory: URL
    private let instancesDir: URL
    private let runtimeDir: URL
    private let logsDir: URL
    private let protectionPolicyURL: URL
    private let protectionOverridesURL: URL
    private let avdHome: URL
    private let lock = NSLock()
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(baseDirectory: URL = SDKLocator.detect().appSupportDir, avdHome: URL = SDKLocator.detect().avdHome) {
        self.baseDirectory = baseDirectory
        self.avdHome = avdHome
        self.instancesDir = baseDirectory.appendingPathComponent("instances", isDirectory: true)
        self.runtimeDir = baseDirectory.appendingPathComponent("runtime", isDirectory: true)
        self.logsDir = baseDirectory.appendingPathComponent("logs", isDirectory: true)
        self.protectionPolicyURL = baseDirectory.appendingPathComponent("protection-policy.json")
        self.protectionOverridesURL = baseDirectory.appendingPathComponent("protection-overrides.json")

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
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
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
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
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
        for url in [protectionPolicyURL, protectionOverridesURL] {
            if let data = try? Data(contentsOf: url),
               let decoded = try? decoder.decode(ProtectionPolicyStore.self, from: data) {
                return decoded
            }
        }
        return ProtectionPolicyStore()
    }

    public func saveProtectionPolicy(_ policy: ProtectionPolicyStore) throws {
        lock.lock()
        defer { lock.unlock() }
        try ensureDirectories()
        let data = try encoder.encode(policy)
        try data.write(to: protectionPolicyURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: protectionPolicyURL.path)
        try data.write(to: protectionOverridesURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: protectionOverridesURL.path)
    }

    public func hasSidecarMetadata(for avdName: String) -> Bool {
        guard let url = try? safeMetadataURL(for: avdName) else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    public func isExplicitlyUnlocked(_ avdName: String) -> Bool {
        let key = avdName.lowercased()
        let policy = loadProtectionPolicy()
        return policy.unlockedDefaults.contains(where: { $0.lowercased() == key })
            || policy.explicitlyUnlocked.contains(where: { $0.lowercased() == key })
    }

    public func isProtected(_ avdName: String, avdHome: URL? = nil) -> Bool {
        let key = avdName.lowercased()
        let policy = loadProtectionPolicy()
        if policy.explicitlyUnlocked.contains(where: { $0.lowercased() == key })
            || policy.unlockedDefaults.contains(where: { $0.lowercased() == key }) {
            return false
        }
        if policy.customProtected.contains(where: { $0.lowercased() == key })
            || ProtectedAVDGuard.defaultProtectedNames.contains(where: { $0.lowercased() == key }) {
            return true
        }
        if hasSidecarMetadata(for: avdName) {
            return !load(avdName: avdName).managedByNexusDroid
        }
        let home = avdHome ?? self.avdHome
        let fm = FileManager.default
        if fm.fileExists(atPath: home.appendingPathComponent("\(avdName).ini").path)
            || fm.fileExists(atPath: home.appendingPathComponent("\(avdName).avd").path) {
            return true
        }
        // APFS case-insensitive check: if any existing .ini/.avd matches case-insensitively without sidecar, protect it!
        if let entries = try? fm.contentsOfDirectory(at: home, includingPropertiesForKeys: nil) {
            for entry in entries where entry.pathExtension.lowercased() == "ini" || entry.pathExtension.lowercased() == "avd" {
                let stem = entry.deletingPathExtension().lastPathComponent
                if stem.lowercased() == key {
                    return !hasSidecarMetadata(for: stem) || !load(avdName: stem).managedByNexusDroid
                }
            }
        }
        return false
    }

    /// Fail-closed protection check for an ALREADY-RUNNING AVD (e.g. interop / detached workers — R15-P1-03).
    /// Even if the AVD lives outside `paths.avdHome`, any running AVD lacking explicit `managedByNexusDroid == true`
    /// (and not explicitly unlocked) is treated as protected (`true`).
    public func isProtectedRunningAVD(_ avdName: String, avdHome: URL? = nil) -> Bool {
        if isExplicitlyUnlocked(avdName) {
            return false
        }
        if isProtected(avdName, avdHome: avdHome) {
            return true
        }
        if hasSidecarMetadata(for: avdName) {
            return !load(avdName: avdName).managedByNexusDroid
        }
        // Case-insensitive lookup in instancesDir for APFS
        let key = avdName.lowercased()
        if let entries = try? FileManager.default.contentsOfDirectory(at: instancesDir, includingPropertiesForKeys: nil) {
            for entry in entries where entry.pathExtension.lowercased() == "json" {
                let stem = entry.deletingPathExtension().lastPathComponent
                if stem.lowercased() == key {
                    return !load(avdName: stem).managedByNexusDroid
                }
            }
        }
        return true
    }

    public func allProtectedAVDNames(in avdHome: URL? = nil) -> Set<String> {
        let home = avdHome ?? self.avdHome
        var names = ProtectedAVDGuard.defaultProtectedNames
        if let files = try? FileManager.default.contentsOfDirectory(at: home, includingPropertiesForKeys: nil) {
            let discovered = files.compactMap { url -> String? in
                guard url.pathExtension.lowercased() == "ini" || url.pathExtension.lowercased() == "avd" else { return nil }
                return url.deletingPathExtension().lastPathComponent
            }
            names.formUnion(discovered.filter { isProtected($0, avdHome: home) })
        }
        let policy = loadProtectionPolicy()
        names.formUnion(policy.customProtected)
        let unlockedLower = Set((policy.explicitlyUnlocked + policy.unlockedDefaults).map { $0.lowercased() })
        return Set(names.filter { !unlockedLower.contains($0.lowercased()) })
    }

    public func setProtection(avdName: String, protected isProtected: Bool) throws {
        try ProtectedAVDGuard.validateAVDName(avdName)
        let key = avdName.lowercased()
        var policy = loadProtectionPolicy()
        var custom = Set(policy.customProtected)
        var unlocked = Set(policy.unlockedDefaults)
        var explicitlyUnlocked = Set(policy.explicitlyUnlocked)
        if ProtectedAVDGuard.defaultProtectedNames.contains(where: { $0.lowercased() == key }) {
            let canonical = ProtectedAVDGuard.defaultProtectedNames.first(where: { $0.lowercased() == key }) ?? avdName
            if isProtected {
                unlocked = Set(unlocked.filter { $0.lowercased() != key })
                explicitlyUnlocked = Set(explicitlyUnlocked.filter { $0.lowercased() != key })
            } else {
                unlocked.insert(canonical)
                explicitlyUnlocked.insert(canonical)
            }
        } else {
            if isProtected {
                custom.insert(avdName)
                explicitlyUnlocked.remove(avdName)
            } else {
                custom.remove(avdName)
                explicitlyUnlocked.insert(avdName)
            }
        }
        policy.customProtected = custom.sorted()
        policy.unlockedDefaults = unlocked.sorted()
        policy.explicitlyUnlocked = explicitlyUnlocked.sorted()
        try saveProtectionPolicy(policy)
    }
}
