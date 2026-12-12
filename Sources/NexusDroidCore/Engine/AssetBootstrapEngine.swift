import CryptoKit
import Foundation

// MARK: - Managed Asset Models & Built-In SHA-256 Allowlist

public enum ManagedAssetID: String, Codable, CaseIterable, Identifiable, Sendable {
    case magisk = "magisk"
    case rootAVD = "rootAVD"
    case cmfa = "cmfa"
    case adbkeyboard = "adbkeyboard"

    public var id: String { rawValue }
}

public struct BuiltInAssetSpec: Codable, Equatable, Sendable, Identifiable {
    public let id: ManagedAssetID
    public let displayName: String
    public let version: String
    public let primaryURL: String
    public let mirrorURLs: [String]
    public let allowedHosts: [String]
    public let expectedSHA256: String
    public let expectedSizeBytes: Int64
    public let licenseName: String
    public let relativeInstallPath: String
    public let isTarGzArchive: Bool
    public let requiredArchiveEntries: [String]

    public init(
        id: ManagedAssetID,
        displayName: String,
        version: String,
        primaryURL: String,
        mirrorURLs: [String] = [],
        allowedHosts: [String],
        expectedSHA256: String,
        expectedSizeBytes: Int64,
        licenseName: String,
        relativeInstallPath: String,
        isTarGzArchive: Bool = false,
        requiredArchiveEntries: [String] = []
    ) {
        self.id = id
        self.displayName = displayName
        self.version = version
        self.primaryURL = primaryURL
        self.mirrorURLs = mirrorURLs
        self.allowedHosts = allowedHosts
        self.expectedSHA256 = expectedSHA256.lowercased()
        self.expectedSizeBytes = expectedSizeBytes
        self.licenseName = licenseName
        self.relativeInstallPath = relativeInstallPath
        self.isTarGzArchive = isTarGzArchive
        self.requiredArchiveEntries = requiredArchiveEntries
    }
}

public enum BuiltInAssetCatalog {
    private static let magiskSpec = BuiltInAssetSpec(
        id: .magisk,
        displayName: "Magisk APK",
        version: "v28.1",
        primaryURL: "https://github.com/topjohnwu/Magisk/releases/download/v28.1/Magisk-v28.1.apk",
        mirrorURLs: [],
        allowedHosts: [
            "github.com",
            "objects.githubusercontent.com",
            "release-assets.githubusercontent.com"
        ],
        expectedSHA256: "8bfd3346b3da5814f82eff6f1b1b5fedd0ad585f39a25709b23eb54aac45691d",
        expectedSizeBytes: 11_716_982,
        licenseName: "GPL-3.0",
        relativeInstallPath: "magisk.apk",
        isTarGzArchive: false,
        requiredArchiveEntries: []
    )

    private static let rootAVDSpec = BuiltInAssetSpec(
        id: .rootAVD,
        displayName: "rootAVD",
        version: "c8638d0e",
        primaryURL: "https://github.com/newbit1/rootAVD/archive/c8638d0ee386017d9f1a0ed5247bb6f0749bbcff.tar.gz",
        mirrorURLs: [],
        allowedHosts: [
            "github.com",
            "codeload.github.com",
            "objects.githubusercontent.com"
        ],
        expectedSHA256: "3ba137082cfde7902cd672733932d95e86f403a4f99357b63975d14534f3c799",
        expectedSizeBytes: 9_985_661,
        licenseName: "Apache-2.0",
        relativeInstallPath: "rootAVD",
        isTarGzArchive: true,
        requiredArchiveEntries: ["rootAVD.sh"]
    )

    private static let cmfaSpec = BuiltInAssetSpec(
        id: .cmfa,
        displayName: "Clash Meta for Android",
        version: "v2.11.37",
        primaryURL: "https://github.com/MetaCubeX/ClashMetaForAndroid/releases/download/v2.11.37/cmfa-2.11.37-meta-arm64-v8a-release.apk",
        mirrorURLs: [],
        allowedHosts: [
            "github.com",
            "objects.githubusercontent.com",
            "release-assets.githubusercontent.com"
        ],
        expectedSHA256: "84be4f17a166a966828f1674a5e9a063211e855c6d066d660c72fc7489b053a4",
        expectedSizeBytes: 47_672_833,
        licenseName: "GPL-3.0",
        relativeInstallPath: "cmfa.apk",
        isTarGzArchive: false,
        requiredArchiveEntries: []
    )

    private static let adbKeyboardSpec = BuiltInAssetSpec(
        id: .adbkeyboard,
        displayName: "ADBKeyboard APK",
        version: "d7b27288",
        primaryURL: "https://raw.githubusercontent.com/senzhk/ADBKeyBoard/d7b27288bc8c1c8348a79ea6896bd7352c30a9fc/ADBKeyboard.apk",
        mirrorURLs: [],
        allowedHosts: [
            "raw.githubusercontent.com",
            "github.com",
            "objects.githubusercontent.com"
        ],
        expectedSHA256: "e698adea5633135a067b038f9a0cf41baa4de09888713a81593fb2b9682cdc59",
        expectedSizeBytes: 17_374,
        licenseName: "GPL-2.0",
        relativeInstallPath: "adbkeyboard.apk",
        isTarGzArchive: false,
        requiredArchiveEntries: []
    )

    public static let all: [BuiltInAssetSpec] = [
        magiskSpec,
        rootAVDSpec,
        cmfaSpec,
        adbKeyboardSpec
    ]

    public static func spec(for id: ManagedAssetID) -> BuiltInAssetSpec {
        switch id {
        case .magisk:
            return magiskSpec
        case .rootAVD:
            return rootAVDSpec
        case .cmfa:
            return cmfaSpec
        case .adbkeyboard:
            return adbKeyboardSpec
        }
    }
}

// MARK: - Manifest Lock & Status Models

public struct AssetLockEntry: Codable, Equatable, Sendable {
    public let id: ManagedAssetID
    public let version: String
    public let sourceURL: String
    public let sha256: String
    public let sizeBytes: Int64
    public let verifiedAtISO8601: String
    public let unverifiedLocalImport: Bool

    public init(
        id: ManagedAssetID,
        version: String,
        sourceURL: String,
        sha256: String,
        sizeBytes: Int64,
        verifiedAtISO8601: String,
        unverifiedLocalImport: Bool = false
    ) {
        self.id = id
        self.version = version
        self.sourceURL = sourceURL
        self.sha256 = sha256.lowercased()
        self.sizeBytes = sizeBytes
        self.verifiedAtISO8601 = verifiedAtISO8601
        self.unverifiedLocalImport = unverifiedLocalImport
    }
}

public struct AssetManifestLock: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var entries: [String: AssetLockEntry]

    public init(schemaVersion: Int = 1, entries: [String: AssetLockEntry] = [:]) {
        self.schemaVersion = schemaVersion
        self.entries = entries
    }
}

public struct ManagedAssetStatus: Codable, Equatable, Sendable, Identifiable {
    public let id: ManagedAssetID
    public let displayName: String
    public let version: String
    public let installed: Bool
    public let source: String
    public let localPath: String?
    public let verifiedSHA256: String?
    public let checksumValid: Bool
    public let expectedSHA256: String
    public let expectedSizeBytes: Int64
    public let licenseName: String
    public let verifiedAtISO8601: String?

    public init(
        id: ManagedAssetID,
        displayName: String,
        version: String,
        installed: Bool,
        source: String,
        localPath: String?,
        verifiedSHA256: String?,
        checksumValid: Bool,
        expectedSHA256: String,
        expectedSizeBytes: Int64,
        licenseName: String,
        verifiedAtISO8601: String?
    ) {
        self.id = id
        self.displayName = displayName
        self.version = version
        self.installed = installed
        self.source = source
        self.localPath = localPath
        self.verifiedSHA256 = verifiedSHA256
        self.checksumValid = checksumValid
        self.expectedSHA256 = expectedSHA256
        self.expectedSizeBytes = expectedSizeBytes
        self.licenseName = licenseName
        self.verifiedAtISO8601 = verifiedAtISO8601
    }
}

// MARK: - Pure Testable Validation & Extraction Helpers

public enum AssetVerificationHelpers {
    private static let streamChunkSizeBytes = 1024 * 1024 // 1 MiB

    /// Computes lowercase SHA-256 hex digest streaming 1 MiB chunks via `CryptoKit.SHA256`.
    public static func sha256Hex(of fileURL: URL) throws -> String {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: fileURL.path, isDirectory: &isDir) else {
            throw NexusDroidError.assetMissing(fileURL.path)
        }
        guard !isDir.boolValue else {
            throw NexusDroidError.verificationFailed("Cannot compute SHA-256 of directory '\(fileURL.path)'.")
        }

        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }

        var hasher = SHA256()
        while true {
            let chunk: Data = try autoreleasepool {
                try handle.read(upToCount: streamChunkSizeBytes) ?? Data()
            }
            if chunk.isEmpty {
                break
            }
            hasher.update(data: chunk)
        }

        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Validates that `url` strictly uses `https`, carries no embedded user/password credentials,
    /// and belongs to `allowedHosts` unless `allowAnyHTTPSMirror` is explicitly enabled.
    public static func validateDownloadURL(
        _ url: URL,
        allowedHosts: Set<String>?,
        allowAnyHTTPSMirror: Bool = false
    ) throws {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw NexusDroidError.verificationFailed("Malformed download URL '\(url.absoluteString)'.")
        }
        guard let scheme = components.scheme?.lowercased(), scheme == "https" else {
            throw NexusDroidError.verificationFailed(
                "Insecure or unsupported scheme in '\(url.absoluteString)'; HTTPS is strictly required."
            )
        }
        if components.user != nil || components.password != nil {
            throw NexusDroidError.verificationFailed(
                "Download URL '\(url.absoluteString)' must not embed userinfo credentials."
            )
        }
        guard let host = components.host?.lowercased(), !host.isEmpty else {
            throw NexusDroidError.verificationFailed("Download URL '\(url.absoluteString)' is missing a host.")
        }

        if !allowAnyHTTPSMirror {
            let normalizedAllowed = Set((allowedHosts ?? []).map { $0.lowercased() })
            guard !normalizedAllowed.isEmpty, normalizedAllowed.contains(host) else {
                throw NexusDroidError.verificationFailed(
                    "Download host '\(host)' is not in the allowlisted HTTPS hosts: \(normalizedAllowed.sorted().joined(separator: ", "))."
                )
            }
        }
    }

    /// Verifies `fileURL` against `expectedHex`; deletes `fileURL` immediately on mismatch before throwing `NexusDroidError.commandFailed`.
    public static func verifySHA256(of fileURL: URL, expectedHex: String) throws -> String {
        let normalizedExpected = expectedHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let actualHex = try sha256Hex(of: fileURL)
        guard actualHex == normalizedExpected else {
            try? FileManager.default.removeItem(at: fileURL)
            throw NexusDroidError.commandFailed(
                command: "sha256-verify \(fileURL.lastPathComponent)",
                exitCode: 1,
                stderr: "SHA-256 checksum mismatch for '\(fileURL.lastPathComponent)': expected \(normalizedExpected), got \(actualHex)"
            )
        }
        return actualHex
    }

    /// Rejects empty archives/paths, leading `/` or `\`, `..` path traversal segments, or NUL bytes.
    public static func validateTarballEntries(_ entries: [String]) throws {
        guard !entries.isEmpty else {
            throw NexusDroidError.pathTraversal("Tarball contains no entries.")
        }

        for entry in entries {
            if entry.utf8.contains(0) {
                throw NexusDroidError.pathTraversal("Tarball entry contains NUL byte.")
            }
            if entry.isEmpty || entry.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw NexusDroidError.pathTraversal("Tarball contains an empty entry path.")
            }
            if entry.hasPrefix("/") || entry.hasPrefix("\\") {
                throw NexusDroidError.pathTraversal("Tarball entry '\(entry)' uses an absolute path.")
            }
            let segments = entry.split(whereSeparator: { $0 == "/" || $0 == "\\" }).map(String.init)
            if segments.isEmpty {
                throw NexusDroidError.pathTraversal("Tarball entry '\(entry)' resolves to empty segments.")
            }
            if segments.contains("..") {
                throw NexusDroidError.pathTraversal("Tarball entry '\(entry)' contains '..' path traversal segment.")
            }
        }
    }

    /// Lists archive entries via `/usr/bin/tar -tzf`, validates every entry against traversal attacks,
    /// extracts via `/usr/bin/tar -xzf`, verifies symlink containment inside `destinationDir`,
    /// and returns the single top-level directory if the archive has a single root folder (e.g. `rootAVD-<commit>/`).
    public static func extractTarGzSafely(archiveURL: URL, destinationDir: URL) throws -> URL {
        let fm = FileManager.default
        guard fm.fileExists(atPath: archiveURL.path) else {
            throw NexusDroidError.assetMissing(archiveURL.path)
        }
        if !fm.fileExists(atPath: destinationDir.path) {
            try fm.createDirectory(
                at: destinationDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }

        let listResult = try runTarProcess(arguments: ["-tzf", archiveURL.path])
        guard listResult.exitCode == 0 else {
            throw NexusDroidError.commandFailed(
                command: "/usr/bin/tar -tzf \(archiveURL.lastPathComponent)",
                exitCode: listResult.exitCode,
                stderr: SecretRedactor.redact(listResult.stderr)
            )
        }

        var rawList = listResult.stdout
        if rawList.hasSuffix("\r\n") {
            rawList.removeLast(2)
        } else if rawList.hasSuffix("\n") {
            rawList.removeLast()
        }
        let entries: [String] = rawList.isEmpty
            ? []
            : rawList.components(separatedBy: "\n").map { line in
                line.hasSuffix("\r") ? String(line.dropLast()) : line
            }

        try validateTarballEntries(entries)

        let extractResult = try runTarProcess(arguments: ["-xzf", archiveURL.path, "-C", destinationDir.path])
        guard extractResult.exitCode == 0 else {
            try? fm.removeItem(at: destinationDir)
            throw NexusDroidError.commandFailed(
                command: "/usr/bin/tar -xzf \(archiveURL.lastPathComponent)",
                exitCode: extractResult.exitCode,
                stderr: SecretRedactor.redact(extractResult.stderr)
            )
        }

        do {
            try verifyExtractedTreeContainment(in: destinationDir)
        } catch {
            try? fm.removeItem(at: destinationDir)
            throw error
        }

        let topLevelItems = try fm.contentsOfDirectory(
            at: destinationDir,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: []
        ).filter { $0.lastPathComponent != ".DS_Store" }

        if topLevelItems.count == 1, let singleItem = topLevelItems.first {
            let values = try singleItem.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            if values.isDirectory == true && values.isSymbolicLink != true {
                return singleItem
            }
        }
        return destinationDir
    }

    // MARK: Private Tar Helpers

    private static func verifyExtractedTreeContainment(in rootDir: URL) throws {
        guard let enumerator = FileManager.default.enumerator(
            at: rootDir,
            includingPropertiesForKeys: [.isSymbolicLinkKey],
            options: []
        ) else {
            return
        }
        for case let itemURL as URL in enumerator {
            _ = try ProtectedAVDGuard.verifyContainment(childURL: itemURL, within: rootDir)
        }
    }

    private static func runTarProcess(arguments: [String]) throws -> (exitCode: Int32, stdout: String, stderr: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        process.arguments = arguments

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.standardInput = FileHandle.nullDevice

        final class PipeBuffer: @unchecked Sendable {
            private let lock = NSLock()
            private var data = Data()
            func set(_ value: Data) {
                lock.lock()
                data = value
                lock.unlock()
            }
            func get() -> Data {
                lock.lock()
                defer { lock.unlock() }
                return data
            }
        }

        let outBuf = PipeBuffer()
        let errBuf = PipeBuffer()
        let group = DispatchGroup()

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            outBuf.set(stdoutPipe.fileHandleForReading.readDataToEndOfFile())
            group.leave()
        }

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            errBuf.set(stderrPipe.fileHandleForReading.readDataToEndOfFile())
            group.leave()
        }

        do {
            try process.run()
        } catch {
            try? stdoutPipe.fileHandleForWriting.close()
            try? stderrPipe.fileHandleForWriting.close()
            group.wait()
            throw NexusDroidError.commandFailed(
                command: "/usr/bin/tar \(arguments.joined(separator: " "))",
                exitCode: -1,
                stderr: SecretRedactor.redact(error.localizedDescription)
            )
        }

        process.waitUntilExit()
        group.wait()

        return (
            exitCode: process.terminationStatus,
            stdout: String(decoding: outBuf.get(), as: UTF8.self),
            stderr: String(decoding: errBuf.get(), as: UTF8.self)
        )
    }
}

// MARK: - AssetBootstrapEngine

public actor AssetBootstrapEngine {
    public nonisolated let paths: SDKPaths
    public nonisolated let assetsDir: URL
    public nonisolated let lockFileURL: URL
    private let sessionConfiguration: URLSessionConfiguration

    public init(paths: SDKPaths) {
        self.init(paths: paths, sessionConfiguration: .ephemeral)
    }

    public init(paths: SDKPaths, sessionConfiguration: URLSessionConfiguration) {
        self.paths = paths
        self.assetsDir = paths.appSupportDir.appendingPathComponent("assets", isDirectory: true)
        self.lockFileURL = self.assetsDir.appendingPathComponent("manifest.lock.json")
        self.sessionConfiguration = sessionConfiguration
    }

    public func listStatuses() -> [ManagedAssetStatus] {
        let manifest = loadManifestLock()
        return BuiltInAssetCatalog.all.map { spec in
            evaluateStatus(for: spec, manifest: manifest)
        }
    }

    public func verifyAll() -> [ManagedAssetStatus] {
        let manifest = loadManifestLock()
        return BuiltInAssetCatalog.all.map { spec in
            evaluateStatus(for: spec, manifest: manifest)
        }
    }

    public func fetchAsset(
        _ id: ManagedAssetID,
        customMirrorPrefix: String? = nil,
        onProgress: (@Sendable (Double, Int64, Int64) -> Void)? = nil
    ) async throws -> ManagedAssetStatus {
        try Task.checkCancellation()
        let spec = BuiltInAssetCatalog.spec(for: id)
        let fm = FileManager.default

        try ensureManagedDirectories()
        let tempDir = try createPrivateTempDir()
        defer { try? fm.removeItem(at: tempDir) }

        let candidates = try buildDownloadCandidates(for: spec, customMirrorPrefix: customMirrorPrefix)
        let allowedHosts = Set(spec.allowedHosts)

        var downloadedURL: URL?
        var winningSourceURL: String?
        var lastTransportError: Error?

        for (index, candidate) in candidates.enumerated() {
            try Task.checkCancellation()
            let partURL = tempDir.appendingPathComponent("download-\(index).part")
            do {
                try await streamDownload(
                    from: candidate.url,
                    allowedHosts: allowedHosts,
                    allowAnyHTTPSMirror: candidate.allowAnyHTTPSMirror,
                    to: partURL,
                    expectedSizeBytes: spec.expectedSizeBytes,
                    assetID: spec.id,
                    onProgress: onProgress
                )
                downloadedURL = partURL
                winningSourceURL = candidate.url.absoluteString
                break
            } catch is CancellationError {
                try? fm.removeItem(at: partURL)
                throw CancellationError()
            } catch {
                try? fm.removeItem(at: partURL)
                if Task.isCancelled {
                    throw CancellationError()
                }
                lastTransportError = error
                if index + 1 < candidates.count {
                    continue
                }
                throw error
            }
        }

        guard let finalDownloadURL = downloadedURL, let sourceURLString = winningSourceURL else {
            throw lastTransportError ?? NexusDroidError.commandFailed(
                command: "fetch-asset \(id.rawValue)",
                exitCode: -1,
                stderr: "No download candidates succeeded for asset '\(id.rawValue)'."
            )
        }

        try Task.checkCancellation()
        let verifiedSHA256 = try AssetVerificationHelpers.verifySHA256(
            of: finalDownloadURL,
            expectedHex: spec.expectedSHA256
        )

        return try installVerifiedOrImportedAsset(
            spec: spec,
            sourceFileURL: finalDownloadURL,
            sha256: verifiedSHA256,
            sourceURLString: sourceURLString,
            unverifiedLocalImport: false,
            tempDir: tempDir
        )
    }

    public func fetchAssets(
        _ ids: [ManagedAssetID],
        customMirrorPrefix: String? = nil,
        onProgress: (@Sendable (ManagedAssetID, Double, Int64, Int64) -> Void)? = nil
    ) async throws -> [ManagedAssetStatus] {
        var results: [ManagedAssetStatus] = []
        results.reserveCapacity(ids.count)
        for id in ids {
            try Task.checkCancellation()
            let perAssetProgress: (@Sendable (Double, Int64, Int64) -> Void)?
            if let onProgress {
                perAssetProgress = { @Sendable (fraction: Double, received: Int64, total: Int64) in
                    onProgress(id, fraction, received, total)
                }
            } else {
                perAssetProgress = nil
            }
            let status = try await fetchAsset(
                id,
                customMirrorPrefix: customMirrorPrefix,
                onProgress: perAssetProgress
            )
            results.append(status)
        }
        return results
    }

    public func importLocalAsset(
        _ id: ManagedAssetID,
        from sourceURL: URL,
        allowUnverifiedChecksum: Bool = false
    ) throws -> ManagedAssetStatus {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: sourceURL.path, isDirectory: &isDir), !isDir.boolValue else {
            throw NexusDroidError.assetMissing(sourceURL.path)
        }

        let spec = BuiltInAssetCatalog.spec(for: id)
        let actualSHA256 = try AssetVerificationHelpers.sha256Hex(of: sourceURL)
        let matchesExpected = (actualSHA256 == spec.expectedSHA256.lowercased())

        if !matchesExpected && !allowUnverifiedChecksum {
            throw NexusDroidError.commandFailed(
                command: "import-asset \(id.rawValue)",
                exitCode: 1,
                stderr: "SHA-256 checksum mismatch for '\(sourceURL.lastPathComponent)': expected \(spec.expectedSHA256), got \(actualSHA256)"
            )
        }

        try ensureManagedDirectories()
        let tempDir = try createPrivateTempDir()
        defer { try? fm.removeItem(at: tempDir) }

        return try installVerifiedOrImportedAsset(
            spec: spec,
            sourceFileURL: sourceURL,
            sha256: actualSHA256,
            sourceURLString: sourceURL.standardizedFileURL.absoluteString,
            unverifiedLocalImport: !matchesExpected,
            tempDir: tempDir
        )
    }

    public func removeAsset(_ id: ManagedAssetID) throws {
        let fm = FileManager.default
        let spec = BuiltInAssetCatalog.spec(for: id)

        if fm.fileExists(atPath: assetsDir.path) {
            let safeTarget = try verifiedNonSymlinkAssetURL(
                relativePath: spec.relativeInstallPath,
                isDirectory: spec.isTarGzArchive
            )
            if fm.fileExists(atPath: safeTarget.path) {
                try fm.removeItem(at: safeTarget)
            }
        }

        if fm.fileExists(atPath: lockFileURL.path) {
            var manifest = loadManifestLock()
            if manifest.entries.removeValue(forKey: id.rawValue) != nil {
                try saveManifestLock(manifest)
            }
        }
    }

    // MARK: - Private Status, Installation & Lock Helpers

    private struct DownloadCandidate: Sendable {
        let url: URL
        let allowAnyHTTPSMirror: Bool
    }

    private func evaluateStatus(for spec: BuiltInAssetSpec, manifest: AssetManifestLock) -> ManagedAssetStatus {
        let fm = FileManager.default
        let lockEntry = manifest.entries[spec.id.rawValue]
        let managedURL = assetsDir.appendingPathComponent(spec.relativeInstallPath)

        if spec.isTarGzArchive {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: managedURL.path, isDirectory: &isDir), isDir.boolValue {
                let allRequiredPresent = spec.requiredArchiveEntries.allSatisfy { rel in
                    fm.fileExists(atPath: managedURL.appendingPathComponent(rel).path)
                }
                if allRequiredPresent {
                    let lockSHA = lockEntry?.sha256.lowercased()
                    let isChecksumValid = (lockSHA == spec.expectedSHA256.lowercased())
                        && !(lockEntry?.unverifiedLocalImport ?? true)
                    return ManagedAssetStatus(
                        id: spec.id,
                        displayName: spec.displayName,
                        version: spec.version,
                        installed: true,
                        source: "managed",
                        localPath: managedURL.path,
                        verifiedSHA256: lockSHA,
                        checksumValid: isChecksumValid,
                        expectedSHA256: spec.expectedSHA256,
                        expectedSizeBytes: spec.expectedSizeBytes,
                        licenseName: spec.licenseName,
                        verifiedAtISO8601: lockEntry?.verifiedAtISO8601
                    )
                }
            }
        } else {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: managedURL.path, isDirectory: &isDir), !isDir.boolValue {
                let actualSHA = try? AssetVerificationHelpers.sha256Hex(of: managedURL)
                let isChecksumValid = (actualSHA?.lowercased() == spec.expectedSHA256.lowercased())
                return ManagedAssetStatus(
                    id: spec.id,
                    displayName: spec.displayName,
                    version: spec.version,
                    installed: true,
                    source: "managed",
                    localPath: managedURL.path,
                    verifiedSHA256: actualSHA,
                    checksumValid: isChecksumValid,
                    expectedSHA256: spec.expectedSHA256,
                    expectedSizeBytes: spec.expectedSizeBytes,
                    licenseName: spec.licenseName,
                    verifiedAtISO8601: lockEntry?.verifiedAtISO8601
                )
            }
        }

        if let fallbackURL = resolveReadOnlyStagingFallbackURL(for: spec.id) {
            let fallbackSHA: String?
            let fallbackValid: Bool
            if spec.isTarGzArchive {
                fallbackSHA = nil
                fallbackValid = false
            } else {
                fallbackSHA = try? AssetVerificationHelpers.sha256Hex(of: fallbackURL)
                fallbackValid = (fallbackSHA?.lowercased() == spec.expectedSHA256.lowercased())
            }
            return ManagedAssetStatus(
                id: spec.id,
                displayName: spec.displayName,
                version: spec.version,
                installed: true,
                source: "stagingFallback",
                localPath: fallbackURL.path,
                verifiedSHA256: fallbackSHA,
                checksumValid: fallbackValid,
                expectedSHA256: spec.expectedSHA256,
                expectedSizeBytes: spec.expectedSizeBytes,
                licenseName: spec.licenseName,
                verifiedAtISO8601: nil
            )
        }

        return ManagedAssetStatus(
            id: spec.id,
            displayName: spec.displayName,
            version: spec.version,
            installed: false,
            source: "missing",
            localPath: nil,
            verifiedSHA256: nil,
            checksumValid: false,
            expectedSHA256: spec.expectedSHA256,
            expectedSizeBytes: spec.expectedSizeBytes,
            licenseName: spec.licenseName,
            verifiedAtISO8601: nil
        )
    }

    /// Strictly read-only fallback probe into `paths.stagingAssetsDir` (never mutates staging).
    private func resolveReadOnlyStagingFallbackURL(for id: ManagedAssetID) -> URL? {
        let fm = FileManager.default
        switch id {
        case .magisk:
            let url = paths.stagingAssetsDir.appendingPathComponent("magisk.apk")
            var isDir: ObjCBool = false
            return (fm.fileExists(atPath: url.path, isDirectory: &isDir) && !isDir.boolValue) ? url : nil
        case .rootAVD:
            let dir = paths.stagingAssetsDir.appendingPathComponent("rootAVD", isDirectory: true)
            let script = dir.appendingPathComponent("rootAVD.sh")
            return fm.fileExists(atPath: script.path) ? dir : nil
        case .cmfa:
            let url = paths.stagingAssetsDir.appendingPathComponent("cmfa.apk")
            var isDir: ObjCBool = false
            return (fm.fileExists(atPath: url.path, isDirectory: &isDir) && !isDir.boolValue) ? url : nil
        case .adbkeyboard:
            for candidateName in ["ADBKeyboard.apk", "adbkeyboard.apk"] {
                let url = paths.stagingAssetsDir.appendingPathComponent(candidateName)
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue {
                    return url
                }
            }
            return nil
        }
    }

    private func ensureManagedDirectories() throws {
        let fm = FileManager.default
        let tmpRoot = paths.appSupportDir.appendingPathComponent("tmp", isDirectory: true)
        for dir in [paths.appSupportDir, assetsDir, tmpRoot] {
            if !fm.fileExists(atPath: dir.path) {
                try fm.createDirectory(
                    at: dir,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            }
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        }
    }

    private func createPrivateTempDir() throws -> URL {
        let fm = FileManager.default
        let tmpRoot = paths.appSupportDir.appendingPathComponent("tmp", isDirectory: true)
        let tempDir = tmpRoot.appendingPathComponent("asset-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(
            at: tempDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tempDir.path)
        return tempDir
    }

    private func buildDownloadCandidates(
        for spec: BuiltInAssetSpec,
        customMirrorPrefix: String?
    ) throws -> [DownloadCandidate] {
        let allowedHosts = Set(spec.allowedHosts)
        guard let primaryURL = URL(string: spec.primaryURL) else {
            throw NexusDroidError.invalidConfig("Invalid built-in primary URL '\(spec.primaryURL)'.")
        }
        try AssetVerificationHelpers.validateDownloadURL(
            primaryURL,
            allowedHosts: allowedHosts,
            allowAnyHTTPSMirror: false
        )

        var candidates: [DownloadCandidate] = []

        if let rawPrefix = customMirrorPrefix?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawPrefix.isEmpty {
            guard let prefixURL = URL(string: rawPrefix) else {
                throw NexusDroidError.verificationFailed("Malformed custom mirror prefix '\(rawPrefix)'.")
            }
            try AssetVerificationHelpers.validateDownloadURL(
                prefixURL,
                allowedHosts: nil,
                allowAnyHTTPSMirror: true
            )
            let normalizedPrefix = rawPrefix.hasSuffix("/") ? rawPrefix : (rawPrefix + "/")
            let combined = normalizedPrefix + spec.primaryURL
            guard let mirroredURL = URL(string: combined) else {
                throw NexusDroidError.verificationFailed("Unable to build mirror download URL from '\(rawPrefix)'.")
            }
            try AssetVerificationHelpers.validateDownloadURL(
                mirroredURL,
                allowedHosts: nil,
                allowAnyHTTPSMirror: true
            )
            candidates.append(DownloadCandidate(url: mirroredURL, allowAnyHTTPSMirror: true))
        }

        for mirrorString in spec.mirrorURLs {
            guard let mirrorURL = URL(string: mirrorString) else { continue }
            try AssetVerificationHelpers.validateDownloadURL(
                mirrorURL,
                allowedHosts: allowedHosts,
                allowAnyHTTPSMirror: false
            )
            candidates.append(DownloadCandidate(url: mirrorURL, allowAnyHTTPSMirror: false))
        }

        candidates.append(DownloadCandidate(url: primaryURL, allowAnyHTTPSMirror: false))
        return candidates
    }

    private func installVerifiedOrImportedAsset(
        spec: BuiltInAssetSpec,
        sourceFileURL: URL,
        sha256: String,
        sourceURLString: String,
        unverifiedLocalImport: Bool,
        tempDir: URL
    ) throws -> ManagedAssetStatus {
        let fm = FileManager.default
        let sourceSizeBytes = (try? fm.attributesOfItem(atPath: sourceFileURL.path)[.size] as? NSNumber)?.int64Value
            ?? spec.expectedSizeBytes

        let targetURL = try verifiedNonSymlinkAssetURL(
            relativePath: spec.relativeInstallPath,
            isDirectory: spec.isTarGzArchive
        )

        if spec.isTarGzArchive {
            let unpackContainer = tempDir.appendingPathComponent("unpack-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(
                at: unpackContainer,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let unpackedRoot = try AssetVerificationHelpers.extractTarGzSafely(
                archiveURL: sourceFileURL,
                destinationDir: unpackContainer
            )

            for requiredEntry in spec.requiredArchiveEntries {
                let entryURL = try ProtectedAVDGuard.verifyContainment(
                    childURL: unpackedRoot.appendingPathComponent(requiredEntry),
                    within: unpackedRoot
                )
                guard fm.fileExists(atPath: entryURL.path) else {
                    throw NexusDroidError.verificationFailed(
                        "Archive for '\(spec.id.rawValue)' is missing required entry '\(requiredEntry)'."
                    )
                }
            }

            if spec.id == .rootAVD {
                let rootAVDScript = unpackedRoot.appendingPathComponent("rootAVD.sh")
                if fm.fileExists(atPath: rootAVDScript.path) {
                    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: rootAVDScript.path)
                }
                let existingMagisk = assetsDir.appendingPathComponent("magisk.apk")
                var isMagiskDir: ObjCBool = false
                if fm.fileExists(atPath: existingMagisk.path, isDirectory: &isMagiskDir), !isMagiskDir.boolValue {
                    let magiskZipDest = unpackedRoot.appendingPathComponent("Magisk.zip")
                    if fm.fileExists(atPath: magiskZipDest.path) {
                        try fm.removeItem(at: magiskZipDest)
                    }
                    try fm.copyItem(at: existingMagisk, to: magiskZipDest)
                    try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: magiskZipDest.path)
                }
            }

            try replaceItemAtomically(at: targetURL, with: unpackedRoot)
        } else {
            let stagedFile = tempDir.appendingPathComponent("staged-\(UUID().uuidString)-\(targetURL.lastPathComponent)")
            try fm.copyItem(at: sourceFileURL, to: stagedFile)
            try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: stagedFile.path)
            try replaceItemAtomically(at: targetURL, with: stagedFile)

            if spec.id == .magisk {
                let rootAVDDir = assetsDir.appendingPathComponent("rootAVD", isDirectory: true)
                var isRootDir: ObjCBool = false
                if fm.fileExists(atPath: rootAVDDir.path, isDirectory: &isRootDir), isRootDir.boolValue {
                    let safeRootDir = try ProtectedAVDGuard.verifyContainment(childURL: rootAVDDir, within: assetsDir)
                    let stagedMagiskZip = tempDir.appendingPathComponent("staged-Magisk-\(UUID().uuidString).zip")
                    try fm.copyItem(at: targetURL, to: stagedMagiskZip)
                    try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: stagedMagiskZip.path)
                    let magiskZipTarget = try ProtectedAVDGuard.verifyContainment(
                        childURL: safeRootDir.appendingPathComponent("Magisk.zip"),
                        within: safeRootDir
                    )
                    try replaceItemAtomically(at: magiskZipTarget, with: stagedMagiskZip)
                }
            }
        }

        var manifest = loadManifestLock()
        let lockEntry = AssetLockEntry(
            id: spec.id,
            version: spec.version,
            sourceURL: sourceURLString,
            sha256: sha256,
            sizeBytes: sourceSizeBytes,
            verifiedAtISO8601: Self.nowISO8601(),
            unverifiedLocalImport: unverifiedLocalImport
        )
        manifest.schemaVersion = 1
        manifest.entries[spec.id.rawValue] = lockEntry
        try saveManifestLock(manifest)

        return evaluateStatus(for: spec, manifest: manifest)
    }

    private func verifiedNonSymlinkAssetURL(relativePath: String, isDirectory: Bool) throws -> URL {
        let candidate = assetsDir.appendingPathComponent(relativePath, isDirectory: isDirectory)
        if let attrs = try? FileManager.default.attributesOfItem(atPath: candidate.path),
           (attrs[.type] as? FileAttributeType) == .typeSymbolicLink {
            throw NexusDroidError.pathTraversal("Refusing to operate on symbolic link at '\(candidate.path)'.")
        }
        return try ProtectedAVDGuard.verifyContainment(childURL: candidate, within: assetsDir)
    }

    private func replaceItemAtomically(at targetURL: URL, with stagedURL: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: targetURL.path) {
            _ = try fm.replaceItemAt(targetURL, withItemAt: stagedURL)
        } else {
            try fm.moveItem(at: stagedURL, to: targetURL)
        }
    }

    private func loadManifestLock() -> AssetManifestLock {
        guard FileManager.default.fileExists(atPath: lockFileURL.path),
              let data = try? Data(contentsOf: lockFileURL),
              let decoded = try? JSONDecoder().decode(AssetManifestLock.self, from: data) else {
            return AssetManifestLock(schemaVersion: 1, entries: [:])
        }
        return decoded
    }

    private func saveManifestLock(_ manifest: AssetManifestLock) throws {
        try ensureManagedDirectories()
        let safeLockURL = try verifiedNonSymlinkAssetURL(relativePath: "manifest.lock.json", isDirectory: false)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(manifest)

        let fm = FileManager.default
        let tempLockURL = assetsDir.appendingPathComponent(".manifest.lock.\(UUID().uuidString).tmp")
        defer { try? fm.removeItem(at: tempLockURL) }

        guard fm.createFile(atPath: tempLockURL.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw NexusDroidError.commandFailed(
                command: "write manifest.lock.json",
                exitCode: -1,
                stderr: "Unable to create temporary lock file in assets directory."
            )
        }
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tempLockURL.path)
        let handle = try FileHandle(forWritingTo: tempLockURL)
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }

        try replaceItemAtomically(at: safeLockURL, with: tempLockURL)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: safeLockURL.path)
    }

    private static func nowISO8601() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: Date())
    }

    // MARK: - Streaming URLSession Download with Redirect Validation & Cancellation

    private func streamDownload(
        from url: URL,
        allowedHosts: Set<String>,
        allowAnyHTTPSMirror: Bool,
        to destinationURL: URL,
        expectedSizeBytes: Int64,
        assetID: ManagedAssetID,
        onProgress: (@Sendable (Double, Int64, Int64) -> Void)?
    ) async throws {
        try AssetVerificationHelpers.validateDownloadURL(
            url,
            allowedHosts: allowedHosts,
            allowAnyHTTPSMirror: allowAnyHTTPSMirror
        )

        let fm = FileManager.default
        if fm.fileExists(atPath: destinationURL.path) {
            try fm.removeItem(at: destinationURL)
        }
        guard fm.createFile(atPath: destinationURL.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw NexusDroidError.commandFailed(
                command: "create-temp \(destinationURL.lastPathComponent)",
                exitCode: -1,
                stderr: "Failed to create temporary download file."
            )
        }
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destinationURL.path)
        let fileHandle = try FileHandle(forWritingTo: destinationURL)

        let config = (sessionConfiguration.copy() as? URLSessionConfiguration) ?? .ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 300
        request.setValue("NexusDroid/\(NexusDroidVersion.current)", forHTTPHeaderField: "User-Agent")

        let delegate = StreamingAssetDownloadDelegate(
            fileHandle: fileHandle,
            allowedHosts: allowedHosts,
            allowAnyHTTPSMirror: allowAnyHTTPSMirror,
            fallbackExpectedBytes: expectedSizeBytes,
            assetID: assetID,
            onProgress: onProgress
        )
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        let task = session.dataTask(with: request)

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                delegate.installContinuation(continuation, session: session, task: task)
                if Task.isCancelled {
                    delegate.cancelDueToTaskCancellation()
                } else {
                    task.resume()
                }
            }
        } onCancel: {
            delegate.cancelDueToTaskCancellation()
        }
    }
}

private final class StreamingAssetDownloadDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private static let maxAllowedDownloadBytes: Int64 = 512 * 1024 * 1024 // 512 MiB DoS cap

    private let lock = NSLock()
    private let fileHandle: FileHandle
    private let allowedHosts: Set<String>
    private let allowAnyHTTPSMirror: Bool
    private let fallbackExpectedBytes: Int64
    private let assetID: ManagedAssetID
    private let onProgress: (@Sendable (Double, Int64, Int64) -> Void)?

    private var continuation: CheckedContinuation<Void, Error>?
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var totalExpectedBytes: Int64
    private var receivedBytes: Int64 = 0
    private var interceptError: Error?
    private var taskCancelled = false
    private var handleClosed = false
    private var completed = false

    init(
        fileHandle: FileHandle,
        allowedHosts: Set<String>,
        allowAnyHTTPSMirror: Bool,
        fallbackExpectedBytes: Int64,
        assetID: ManagedAssetID,
        onProgress: (@Sendable (Double, Int64, Int64) -> Void)?
    ) {
        self.fileHandle = fileHandle
        self.allowedHosts = allowedHosts
        self.allowAnyHTTPSMirror = allowAnyHTTPSMirror
        self.fallbackExpectedBytes = fallbackExpectedBytes
        self.totalExpectedBytes = fallbackExpectedBytes
        self.assetID = assetID
        self.onProgress = onProgress
        super.init()
    }

    func installContinuation(
        _ continuation: CheckedContinuation<Void, Error>,
        session: URLSession,
        task: URLSessionDataTask
    ) {
        lock.lock()
        self.continuation = continuation
        self.session = session
        self.task = task
        lock.unlock()
    }

    func cancelDueToTaskCancellation() {
        var taskToCancel: URLSessionDataTask?
        lock.lock()
        taskCancelled = true
        if interceptError == nil {
            interceptError = CancellationError()
        }
        taskToCancel = task
        lock.unlock()
        taskToCancel?.cancel()
        finishIfNeeded(with: CancellationError())
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let redirectURL = request.url else {
            recordFailureAndCancel(
                NexusDroidError.verificationFailed("HTTP redirect missing target URL for '\(assetID.rawValue)'."),
                task: task
            )
            completionHandler(nil)
            return
        }
        do {
            try AssetVerificationHelpers.validateDownloadURL(
                redirectURL,
                allowedHosts: allowedHosts,
                allowAnyHTTPSMirror: allowAnyHTTPSMirror
            )
            completionHandler(request)
        } catch {
            recordFailureAndCancel(error, task: task)
            completionHandler(nil)
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        lock.lock()
        let isCancelled = taskCancelled
        lock.unlock()
        if isCancelled {
            completionHandler(.cancel)
            return
        }

        guard let http = response as? HTTPURLResponse else {
            recordFailureAndCancel(
                NexusDroidError.verificationFailed("Non-HTTP response while downloading '\(assetID.rawValue)'."),
                task: dataTask
            )
            completionHandler(.cancel)
            return
        }

        guard (200..<300).contains(http.statusCode) else {
            let urlDesc = response.url?.absoluteString ?? assetID.rawValue
            recordFailureAndCancel(
                NexusDroidError.commandFailed(
                    command: "GET \(SecretRedactor.redact(urlDesc))",
                    exitCode: Int32(http.statusCode),
                    stderr: "HTTP \(http.statusCode) while downloading asset '\(assetID.rawValue)'."
                ),
                task: dataTask
            )
            completionHandler(.cancel)
            return
        }

        let contentLength = response.expectedContentLength
        let resolvedTotal = contentLength > 0 ? contentLength : fallbackExpectedBytes
        lock.lock()
        totalExpectedBytes = resolvedTotal
        lock.unlock()

        onProgress?(0.0, 0, resolvedTotal)
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !data.isEmpty else { return }

        var progressSnapshot: (Double, Int64, Int64)?
        var writeError: Error?

        lock.lock()
        if taskCancelled || completed || interceptError != nil {
            lock.unlock()
            return
        }

        let nextBytes = receivedBytes + Int64(data.count)
        if nextBytes > Self.maxAllowedDownloadBytes {
            let limitErr = NexusDroidError.verificationFailed(
                "Download for '\(assetID.rawValue)' exceeded safety limit (\(Self.maxAllowedDownloadBytes) bytes)."
            )
            interceptError = limitErr
            lock.unlock()
            dataTask.cancel()
            return
        }

        do {
            try fileHandle.write(contentsOf: data)
            receivedBytes = nextBytes
            let denom = totalExpectedBytes
            let fraction = denom > 0 ? min(1.0, max(0.0, Double(nextBytes) / Double(denom))) : 0.0
            progressSnapshot = (fraction, nextBytes, denom)
        } catch {
            interceptError = error
            writeError = error
        }
        lock.unlock()

        if writeError != nil {
            dataTask.cancel()
            return
        }
        if let (fraction, received, total) = progressSnapshot {
            onProgress?(fraction, received, total)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        var finalProgress: (Int64, Int64)?
        var chosenError: Error?

        lock.lock()
        if !handleClosed {
            if error == nil && interceptError == nil && !taskCancelled {
                do {
                    try fileHandle.synchronize()
                } catch {
                    interceptError = error
                }
            }
            try? fileHandle.close()
            handleClosed = true
        }

        if taskCancelled {
            chosenError = CancellationError()
        } else if let interceptError {
            chosenError = interceptError
        } else if let error {
            if (error as? URLError)?.code == .cancelled {
                chosenError = CancellationError()
            } else {
                let urlDesc = task.originalRequest?.url?.absoluteString ?? assetID.rawValue
                chosenError = NexusDroidError.commandFailed(
                    command: "GET \(SecretRedactor.redact(urlDesc))",
                    exitCode: -1,
                    stderr: SecretRedactor.redact(error.localizedDescription)
                )
            }
        } else {
            let total = totalExpectedBytes > 0 ? max(totalExpectedBytes, receivedBytes) : receivedBytes
            finalProgress = (receivedBytes, total)
        }
        lock.unlock()

        if let (received, total) = finalProgress {
            onProgress?(1.0, received, total)
        }

        finishIfNeeded(with: chosenError)
    }

    private func recordFailureAndCancel(_ error: Error, task: URLSessionTask) {
        lock.lock()
        if interceptError == nil {
            interceptError = error
        }
        lock.unlock()
        task.cancel()
    }

    private func finishIfNeeded(with error: Error?) {
        var cont: CheckedContinuation<Void, Error>?
        var sess: URLSession?

        lock.lock()
        if !completed, let existingCont = continuation {
            completed = true
            cont = existingCont
            continuation = nil
            sess = session
            session = nil
            if !handleClosed {
                try? fileHandle.close()
                handleClosed = true
            }
        }
        lock.unlock()

        if error != nil {
            sess?.invalidateAndCancel()
        } else {
            sess?.finishTasksAndInvalidate()
        }
        if let cont {
            if let error {
                cont.resume(throwing: error)
            } else {
                cont.resume(returning: ())
            }
        }
    }
}
