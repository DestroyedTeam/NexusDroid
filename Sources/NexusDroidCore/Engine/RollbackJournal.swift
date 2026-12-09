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
    private let lock = NSLock()
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(baseDirectory: URL = SDKLocator.detect().appSupportDir) {
        self.journalsDirectory = baseDirectory.appendingPathComponent("journals", isDirectory: true)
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
        let url = journalsDirectory.appendingPathComponent("\(entry.id).json")
        let data = try encoder.encode(entry)
        try data.write(to: url, options: .atomic)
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
        return files
            .filter { $0.pathExtension == "json" }
            .compactMap { url in
                guard let data = try? Data(contentsOf: url) else { return nil }
                return try? decoder.decode(RollbackJournalEntry.self, from: data)
            }
            .sorted { $0.createdAt < $1.createdAt }
    }

    /// Restores any pending journal entry whose target file hash drifted from `expectedTargetSHA256`,
    /// verifies post-restore SHA-256 equality, and clears resolved journals.
    public func recoverPendingJournals() throws -> RollbackRecoveryReport {
        let entries = pendingEntries()
        var recovered: [String] = []
        var intact: [String] = []
        var failed: [String] = []
        let fm = FileManager.default

        for entry in entries {
            let targetURL = URL(fileURLWithPath: entry.targetPath)
            let backupURL = URL(fileURLWithPath: entry.backupPath)
            let currentHash = (try? ProtectedAVDGuard.sha256Hex(of: targetURL)) ?? ""

            if currentHash == entry.expectedTargetSHA256 {
                intact.append(entry.id)
                try? complete(id: entry.id)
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
                recovered.append(entry.id)
                try complete(id: entry.id)
            } catch {
                failed.append("\(entry.id): \(error.localizedDescription)")
            }
        }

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
}
