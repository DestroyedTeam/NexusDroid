import CryptoKit
import Foundation

/// Persistent crash-recovery journal for SDK ramdisk patching and sensitive filesystem mutations (RELEASE-P1-02 / RUNTIME-F-07).
/// If Nexus Droid crashes or is SIGKILLed mid-patch, the next startup detects any open journal entry,
/// restores `targetPath` from `backupPath`, and hard-verifies SHA-256 equality.
public struct RollbackJournalEntry: Codable, Equatable, Sendable {
    public let id: String
    public let operation: String
    public let targetPath: String
    public let backupPath: String
    public let expectedTargetSHA256: String
    public let createdAt: Date

    public init(
        id: String = UUID().uuidString,
        operation: String,
        targetPath: String,
        backupPath: String,
        expectedTargetSHA256: String,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.operation = operation
        self.targetPath = targetPath
        self.backupPath = backupPath
        self.expectedTargetSHA256 = expectedTargetSHA256
        self.createdAt = createdAt
    }
}

public struct RollbackRecoveryReport: Codable, Equatable, Sendable {
    public let recoveredIDs: [String]
    public let verifiedIntactIDs: [String]
    public let failedEntries: [String]

    public init(recoveredIDs: [String] = [], verifiedIntactIDs: [String] = [], failedEntries: [String] = []) {
        self.recoveredIDs = recoveredIDs
        self.verifiedIntactIDs = verifiedIntactIDs
        self.failedEntries = failedEntries
    }

    public var succeeded: Bool { failedEntries.isEmpty }
}

public final class RollbackJournal: @unchecked Sendable {
    public let journalsDirectory: URL
    public let allowedRoots: [URL]
    public private(set) var unresolvedFailures: [String] = []
    public var hasUnresolvedFailures: Bool { !unresolvedFailures.isEmpty }
    private let lock = NSLock()
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(baseDirectory: URL = SDKLocator.detect().appSupportDir, allowedRoots: [URL]? = nil) {
        self.journalsDirectory = baseDirectory.appendingPathComponent("journals", isDirectory: true)
        self.allowedRoots = (allowedRoots ?? [baseDirectory, SDKLocator.detect().sdkRoot, SDKLocator.detect().avdHome]).map {
            $0.standardizedFileURL.resolvingSymlinksInPath()
        }
        self.encoder = JSONEncoder()
        self.encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        self.encoder.dateEncodingStrategy = .iso8601
        self.decoder = JSONDecoder()
        self.decoder.dateDecodingStrategy = .iso8601
    }

    public func begin(_ entry: RollbackJournalEntry) throws -> URL {
        lock.lock()
        defer { lock.unlock() }
        let fm = FileManager.default
        if !fm.fileExists(atPath: journalsDirectory.path) {
            try fm.createDirectory(at: journalsDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: journalsDirectory.path)
        let url = journalsDirectory.appendingPathComponent("\(entry.id).json")
        let data = try encoder.encode(entry)
        try data.write(to: url, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return url
    }

    public func complete(id: String) throws {
        lock.lock()
        defer { lock.unlock() }
        let url = journalsDirectory.appendingPathComponent("\(id).json")
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    public func pendingEntries() -> [RollbackJournalEntry] {
        lock.lock()
        defer { lock.unlock() }
        guard let files = try? FileManager.default.contentsOfDirectory(at: journalsDirectory, includingPropertiesForKeys: nil) else {
            return []
        }
        var entries: [RollbackJournalEntry] = []
        var failures: [String] = []
        for url in files where url.pathExtension == "json" {
            do {
                let data = try Data(contentsOf: url)
                entries.append(try decoder.decode(RollbackJournalEntry.self, from: data))
            } catch {
                failures.append("\(url.lastPathComponent): unreadable or corrupt journal")
            }
        }
        unresolvedFailures = failures
        return entries.sorted { $0.createdAt < $1.createdAt }
    }

    /// Restores any pending journal entry whose target file hash drifted from `expectedTargetSHA256`,
    /// verifies post-restore SHA-256 equality, and clears resolved journals.
    public func recoverPendingJournals() throws -> RollbackRecoveryReport {
        var recovered: [String] = []
        var intact: [String] = []
        var failed: [String] = []
        let fm = FileManager.default
        if !fm.fileExists(atPath: journalsDirectory.path) {
            try fm.createDirectory(at: journalsDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: journalsDirectory.path)
            unresolvedFailures = []
            return RollbackRecoveryReport()
        }
        let files = try fm.contentsOfDirectory(at: journalsDirectory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
        var entries: [RollbackJournalEntry] = []
        for url in files {
            do {
                let data = try Data(contentsOf: url)
                entries.append(try decoder.decode(RollbackJournalEntry.self, from: data))
            } catch {
                failed.append("\(url.lastPathComponent): unreadable or corrupt journal (\(error.localizedDescription))")
            }
        }
        entries.sort { $0.createdAt < $1.createdAt }

        func contained(_ url: URL) -> Bool {
            let resolved = url.standardizedFileURL.resolvingSymlinksInPath().path
            return allowedRoots.contains { root in
                let rootPath = root.path
                let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
                return resolved == rootPath || resolved.hasPrefix(prefix)
            }
        }

        for entry in entries {
            let targetURL = URL(fileURLWithPath: entry.targetPath)
            let backupURL = URL(fileURLWithPath: entry.backupPath)
            guard contained(targetURL), contained(backupURL) else {
                failed.append("\(entry.id): target or backup path escapes allowed roots")
                continue
            }
            let currentHash = (try? ProtectedAVDGuard.sha256Hex(of: targetURL)) ?? ""

            if currentHash == entry.expectedTargetSHA256 {
                do {
                    try complete(id: entry.id)
                    intact.append(entry.id)
                } catch {
                    failed.append("\(entry.id): could not clear verified journal (\(error.localizedDescription))")
                }
                continue
            }

            guard fm.fileExists(atPath: backupURL.path) else {
                failed.append("\(entry.id): backup missing at \(entry.backupPath)")
                continue
            }

            do {
                let backupHash = try ProtectedAVDGuard.sha256Hex(of: backupURL)
                guard backupHash == entry.expectedTargetSHA256 else {
                    failed.append("\(entry.id): backup hash \(backupHash) != expected \(entry.expectedTargetSHA256)")
                    continue
                }
                let staging = targetURL.deletingLastPathComponent().appendingPathComponent(".restore-\(UUID().uuidString)")
                try fm.copyItem(at: backupURL, to: staging)
                if fm.fileExists(atPath: targetURL.path) {
                    _ = try fm.replaceItemAt(targetURL, withItemAt: staging)
                } else {
                    try fm.moveItem(at: staging, to: targetURL)
                }
                let restoredHash = try ProtectedAVDGuard.sha256Hex(of: targetURL)
                guard restoredHash == entry.expectedTargetSHA256 else {
                    failed.append("\(entry.id): post-restore hash mismatch (\(restoredHash) != \(entry.expectedTargetSHA256))")
                    continue
                }
                try complete(id: entry.id)
                recovered.append(entry.id)
            } catch {
                failed.append("\(entry.id): \(error.localizedDescription)")
            }
        }

        unresolvedFailures = failed
        let report = RollbackRecoveryReport(recoveredIDs: recovered, verifiedIntactIDs: intact, failedEntries: failed)
        if !report.succeeded {
            throw NexusDroidError.baselineHashMismatch(
                path: journalsDirectory.path,
                expected: "0 failed rollback entries",
                actual: failed.joined(separator: "; ")
            )
        }
        return report
    }

    public func assertNoUnresolvedFailures() throws {
        guard hasUnresolvedFailures else { return }
        throw NexusDroidError.commandFailed(
            command: "rollback recovery",
            exitCode: 1,
            stderr: unresolvedFailures.joined(separator: "; ")
        )
    }
}
