import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import Synchronization

// MARK: - Wire Protocol Models (`nexus.paste.interop.v1`)

public enum PasteInteropKind: String, Codable, Sendable, Equatable, CaseIterable {
    case text
    case image
    case files
    case composite
}

public enum PasteInteropAPKPolicy: String, Codable, Sendable, Equatable, CaseIterable {
    case ask
    case pushOnly = "push_only"
    case autoInstall = "auto_install"

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch raw {
        case "ask":
            self = .ask
        case "push_only", "never":
            self = .pushOnly
        case "auto_install", "install":
            self = .autoInstall
        default:
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported apkInstallPolicy '\(raw)'"
            )
        }
    }
}

/// Wire-level request matching NemessixPaste `c516fb09:NexusDroidInterop.kt` (`schema: "nexus.paste.interop.v1"`).
public struct PasteInteropRequest: Codable, Equatable, Sendable {
    public static let expectedSchema = "nexus.paste.interop.v1"
    public static let maxRequestIDBytes = 128

    public let schema: String
    public let requestId: String
    public let sourceApp: String
    public let targetPid: Int64
    public let explicitUserTrigger: Bool
    public let kind: PasteInteropKind
    public let text: String?
    public let filePaths: [String]
    public let apkInstallPolicy: PasteInteropAPKPolicy
    public let clearGuestClipboardAfterSec: Int

    public init(
        schema: String = PasteInteropRequest.expectedSchema,
        requestId: String,
        sourceApp: String = "dev.nexus.paste",
        targetPid: Int64,
        explicitUserTrigger: Bool,
        kind: PasteInteropKind,
        text: String? = nil,
        filePaths: [String] = [],
        apkInstallPolicy: PasteInteropAPKPolicy = .ask,
        clearGuestClipboardAfterSec: Int = 0
    ) {
        self.schema = schema
        self.requestId = requestId
        self.sourceApp = sourceApp
        self.targetPid = targetPid
        self.explicitUserTrigger = explicitUserTrigger
        self.kind = kind
        self.text = text
        self.filePaths = filePaths
        self.apkInstallPolicy = apkInstallPolicy
        self.clearGuestClipboardAfterSec = clearGuestClipboardAfterSec
    }

    private enum CodingKeys: String, CodingKey {
        case schema
        case requestId
        case sourceApp
        case targetPid
        case explicitUserTrigger
        case kind
        case text
        case filePaths
        case apkInstallPolicy
        case clearGuestClipboardAfterSec
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.schema = try container.decode(String.self, forKey: .schema)
        self.requestId = try container.decode(String.self, forKey: .requestId)
        self.sourceApp = try container.decode(String.self, forKey: .sourceApp)
        self.targetPid = try container.decode(Int64.self, forKey: .targetPid)
        self.explicitUserTrigger = try container.decode(Bool.self, forKey: .explicitUserTrigger)
        self.kind = try container.decode(PasteInteropKind.self, forKey: .kind)
        self.text = try container.decodeIfPresent(String.self, forKey: .text)
        self.filePaths = try container.decodeIfPresent([String].self, forKey: .filePaths) ?? []
        self.apkInstallPolicy = try container.decodeIfPresent(PasteInteropAPKPolicy.self, forKey: .apkInstallPolicy) ?? .ask
        self.clearGuestClipboardAfterSec = try container.decodeIfPresent(Int.self, forKey: .clearGuestClipboardAfterSec) ?? 0
    }
}

/// Wire-level single-line JSON response (`<= 64 KiB` guaranteed).
public struct PasteInteropResponse: Codable, Equatable, Sendable {
    public static let maxResponseBytes = 64 * 1024

    public let status: String
    public let queued: Bool?
    public let requestId: String?
    public let avdName: String?
    public let deliveredPaths: [String]?
    public let apkPendingPaths: [String]?
    public let reason: String?

    public var isDelivered: Bool { status == "delivered" }

    public init(
        status: String,
        queued: Bool? = nil,
        requestId: String? = nil,
        avdName: String? = nil,
        deliveredPaths: [String]? = nil,
        apkPendingPaths: [String]? = nil,
        reason: String? = nil
    ) {
        self.status = status
        self.queued = queued
        self.requestId = requestId
        self.avdName = avdName
        self.deliveredPaths = deliveredPaths
        self.apkPendingPaths = apkPendingPaths
        self.reason = reason.map(SecretRedactor.redact)
    }

    public static func delivered(
        requestId: String,
        avdName: String,
        queued: Bool? = nil,
        deliveredPaths: [String]? = nil,
        apkPendingPaths: [String]? = nil
    ) -> PasteInteropResponse {
        PasteInteropResponse(
            status: "delivered",
            queued: queued,
            requestId: requestId,
            avdName: avdName,
            deliveredPaths: (deliveredPaths?.isEmpty == false) ? deliveredPaths : nil,
            apkPendingPaths: (apkPendingPaths?.isEmpty == false) ? apkPendingPaths : nil,
            reason: nil
        )
    }

    public static func fallback(
        requestId: String? = nil,
        avdName: String? = nil,
        reason: String
    ) -> PasteInteropResponse {
        PasteInteropResponse(
            status: "fallback",
            queued: nil,
            requestId: requestId,
            avdName: avdName,
            deliveredPaths: nil,
            apkPendingPaths: nil,
            reason: SecretRedactor.redact(reason)
        )
    }

    /// Encodes as compact single-line UTF-8 JSON + `\n`, strictly bounded to `<= 64 KiB`.
    public func encodedLineData() -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        if var data = try? encoder.encode(self) {
            data.append(0x0A)
            if data.count <= Self.maxResponseBytes {
                return data
            }
        }
        let compact = PasteInteropResponse(
            status: status,
            queued: queued,
            requestId: requestId.map { String($0.prefix(128)) },
            avdName: avdName.map { String($0.prefix(128)) },
            deliveredPaths: nil,
            apkPendingPaths: nil,
            reason: reason.map { String($0.prefix(512)) }
        )
        if var data = try? encoder.encode(compact) {
            data.append(0x0A)
            if data.count <= Self.maxResponseBytes {
                return data
            }
        }
        let minimal = (status == "delivered") ? "{\"status\":\"delivered\"}\n" : "{\"status\":\"fallback\"}\n"
        return Data(minimal.utf8)
    }
}

public struct PasteInteropTarget: Equatable, Sendable {
    public let avdName: String
    public let serial: String
    public let pid: Int32
    public let isProtected: Bool

    public init(avdName: String, serial: String, pid: Int32, isProtected: Bool) {
        self.avdName = avdName
        self.serial = serial
        self.pid = pid
        self.isProtected = isProtected
    }
}

public struct PasteInteropNotification: Equatable, Sendable {
    public enum Level: String, Sendable {
        case info
        case success
        case warning
        case error
    }

    public let level: Level
    public let requestId: String
    public let avdName: String
    public let message: String
    public let deliveredPaths: [String]
    public let apkPendingPaths: [String]

    public init(
        level: Level,
        requestId: String,
        avdName: String,
        message: String,
        deliveredPaths: [String] = [],
        apkPendingPaths: [String] = []
    ) {
        self.level = level
        self.requestId = requestId
        self.avdName = avdName
        self.message = SecretRedactor.redact(message)
        self.deliveredPaths = deliveredPaths
        self.apkPendingPaths = apkPendingPaths
    }
}

/// Validated file transfer unit ready for synchronous or queued background ADB push.
public struct ValidatedInteropFile: Codable, Equatable, Sendable {
    public enum Category: String, Codable, Sendable {
        case image
        case apk
        case genericFile
    }

    public let localPath: String
    public let stagedPath: String?
    public let remoteDirectory: String
    public let remoteFileName: String
    public let remotePath: String
    public let sizeBytes: Int64
    public let category: Category
    public let isStandaloneAPK: Bool

    /// Path actually pushed/installed: prefers the FD-staged `0600` copy in our private `0700` staging directory (R15-P1-04).
    public var effectiveTransferPath: String {
        stagedPath ?? localPath
    }

    public init(
        localPath: String,
        stagedPath: String? = nil,
        remoteDirectory: String,
        remoteFileName: String,
        remotePath: String,
        sizeBytes: Int64,
        category: Category,
        isStandaloneAPK: Bool = false
    ) {
        self.localPath = localPath
        self.stagedPath = stagedPath
        self.remoteDirectory = remoteDirectory
        self.remoteFileName = remoteFileName
        self.remotePath = remotePath
        self.sizeBytes = sizeBytes
        self.category = category
        self.isStandaloneAPK = isStandaloneAPK
    }
}

/// Serializable background job used by both the in-process async queue and the CLI detached worker
/// (supports large `.zip` / batch pushes, composite text+files, and hash-verified delayed guest clipboard clearing).
public struct PasteInteropBackgroundJob: Codable, Equatable, Sendable {
    public let requestId: String
    public let avdName: String
    public let serial: String
    public let text: String?
    public let explicitUserTrigger: Bool
    public let files: [ValidatedInteropFile]
    public let autoInstallAPKs: Bool
    public let clearGuestClipboardAfterSec: Int
    public let expectedClearTextSHA256: String?

    public init(
        requestId: String,
        avdName: String,
        serial: String,
        text: String? = nil,
        explicitUserTrigger: Bool = true,
        files: [ValidatedInteropFile],
        autoInstallAPKs: Bool,
        clearGuestClipboardAfterSec: Int = 0,
        expectedClearTextSHA256: String? = nil
    ) {
        self.requestId = requestId
        self.avdName = avdName
        self.serial = serial
        self.text = text
        self.explicitUserTrigger = explicitUserTrigger
        self.files = files
        self.autoInstallAPKs = autoInstallAPKs
        self.clearGuestClipboardAfterSec = clearGuestClipboardAfterSec
        self.expectedClearTextSHA256 = expectedClearTextSHA256
    }
}

// MARK: - Shortcut Event Matcher (Pure Core Filter Shared With MacShortcutBridge)

/// Pure macOS shortcut classifier ensuring `Cmd+C/V/X/A/Z` are matched ONLY with pure Command modifier
/// and NemessixPaste fallback `Ctrl+V` (`.maskControl`) is strictly passed through untouched.
public enum MacShortcutMatcher {
    public enum MatchedShortcut: String, Sendable, Equatable {
        case copy
        case paste
        case cut
        case selectAll
        case undo

        public var action: DeviceHardwareAction {
            switch self {
            case .copy: return .copy
            case .paste: return .paste
            case .cut: return .cut
            case .selectAll: return .selectAll
            case .undo: return .undo
            }
        }
    }

    public static let keyCodeA: Int64 = 0
    public static let keyCodeZ: Int64 = 6
    public static let keyCodeX: Int64 = 7
    public static let keyCodeC: Int64 = 8
    public static let keyCodeV: Int64 = 9

    /// Returns a matched shortcut ONLY for `.keyDown` with exact `.maskCommand` (zero Shift/Control/Option)
    /// and keycodes C/V/X/A/Z. Returns `nil` for `Ctrl+V`, `Cmd+Shift+V`, `Cmd+Q`, etc.
    public static func match(
        type: CGEventType,
        flags: CGEventFlags,
        keyCode: Int64
    ) -> MatchedShortcut? {
        guard type == .keyDown else { return nil }
        let relevantModifiers: CGEventFlags = [.maskCommand, .maskShift, .maskControl, .maskAlternate]
        let activeModifiers = flags.intersection(relevantModifiers)
        guard activeModifiers == .maskCommand else { return nil }
        switch keyCode {
        case keyCodeC: return .copy
        case keyCodeV: return .paste
        case keyCodeX: return .cut
        case keyCodeA: return .selectAll
        case keyCodeZ: return .undo
        default: return nil
        }
    }
}

// MARK: - Security & File Validators

public enum PasteInteropValidator {
    public static let maxFrameBytes = 2 * 1024 * 1024 // 2 MiB UDS/stdin JSON read cap
    public static let maxSingleFileBytes: Int64 = 512 * 1024 * 1024 // 512 MiB per file
    public static let maxBatchTotalBytes: Int64 = 1024 * 1024 * 1024 // 1 GiB total batch
    public static let maxFileCount = 64
    public static let defaultSyncSizeThresholdBytes: Int64 = 8 * 1024 * 1024 // 8 MiB
    public static let defaultSyncFileCountThreshold = 4
    public static let picturesRemoteDir = "/sdcard/Pictures/NexusPaste"
    public static let downloadsRemoteDir = "/sdcard/Download/NexusPaste"
    public static let allowedRemoteDirectories: Set<String> = [picturesRemoteDir, downloadsRemoteDir]

    private static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "webp", "gif", "heic", "heif", "bmp", "tif", "tiff"
    ]
    private static let packageExtensions: Set<String> = [
        "apk", "xapk", "apkm"
    ]

    public static func containsControlCharacters(_ value: String) -> Bool {
        value.unicodeScalars.contains {
            $0.value < 0x20
                || $0.value == 0x7F
                || $0.properties.generalCategory == .control
        }
    }

    public static func sha256Hex(of text: String) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Sanitizes an arbitrary filename for safe Android `/sdcard/...` destination without path traversal,
    /// `#`/`%` URI truncation, Unicode bidi/control spoofing, shell metacharacters, or collision overwrites (R15-P1-05).
    public static func sanitizeRemoteFileName(
        _ rawPathOrName: String,
        requestId: String,
        index: Int
    ) -> String {
        let base = (rawPathOrName as NSString).lastPathComponent
        let nsBase = base as NSString
        let rawExt = nsBase.pathExtension
        let rawStem = rawExt.isEmpty ? base : nsBase.deletingPathExtension

        func cleanComponent(_ input: String, maxUTF8Bytes: Int) -> String {
            var out = ""
            var byteCount = 0
            out.reserveCapacity(min(input.utf8.count, maxUTF8Bytes))
            for scalar in input.unicodeScalars {
                // Reject ASCII & Unicode control/format/bidi characters (e.g. RLO U+202E, ZWSP U+200B)
                if scalar.value < 0x20
                    || scalar.value == 0x7F
                    || scalar.properties.generalCategory == .control
                    || scalar.properties.generalCategory == .format {
                    continue
                }
                let mapped: Character
                switch scalar {
                case "/", "\\", ":", "*", "?", "\"", "'", "`", "$", ";", "|", "&", "<", ">", "(", ")", "{", "}", "[", "]", "#", "%":
                    mapped = "_"
                default:
                    mapped = Character(scalar)
                }
                let charBytes = String(mapped).utf8.count
                if byteCount + charBytes > maxUTF8Bytes { break }
                out.append(mapped)
                byteCount += charBytes
            }
            while out.contains("..") {
                out = out.replacingOccurrences(of: "..", with: "_")
            }
            out = out.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
            return out
        }

        // R16-P2-03: Clamp stem by UTF-8 byte length (<= 160B) so 64+ CJK filenames never hit APFS 255B ENAMETOOLONG
        let cleanedStem = cleanComponent(rawStem, maxUTF8Bytes: 160)
        let safeStem = cleanedStem.isEmpty ? "file" : cleanedStem

        let safeExt: String = {
            let cleaned = rawExt.unicodeScalars.filter {
                CharacterSet.alphanumerics.contains($0)
            }
            let str = String(String.UnicodeScalarView(cleaned)).lowercased()
            return String(str.prefix(16))
        }()

        let reqToken: String = {
            let cleaned = requestId.unicodeScalars.filter {
                CharacterSet.alphanumerics.contains($0)
            }
            let str = String(String.UnicodeScalarView(cleaned))
            return str.isEmpty ? "req" : String(str.prefix(8))
        }()

        if safeExt.isEmpty {
            return "\(reqToken)_\(index)_\(safeStem)"
        }
        return "\(reqToken)_\(index)_\(safeStem).\(safeExt)"
    }

    /// Builds an RFC 3986 percent-encoded `file://` URI suitable for Android `am broadcast MEDIA_SCANNER_SCAN_FILE` (R15-P1-05).
    public static func mediaScannerFileURI(forRemotePath remotePath: String) -> String {
        URL(fileURLWithPath: remotePath).absoluteString
    }

    /// Validates input file paths strictly with `lstat` + `O_RDONLY | O_NOFOLLOW` + `fstat(S_IFREG)`.
    /// When `stagingDirectory` is supplied (production path — R15-P1-04), copies raw bytes directly from
    /// the ALREADY-OPEN `O_NOFOLLOW` FD (`fcopyfile` with chunked `read/write` fallback) into a private
    /// `0600` file inside the `0700` staging directory to completely eliminate path TOCTOU and source deletion races.
    public static func validateSourceFiles(
        _ rawPaths: [String],
        requestId: String,
        kind: PasteInteropKind,
        stagingDirectory: URL? = nil,
        maxSingleFileBytes: Int64 = PasteInteropValidator.maxSingleFileBytes,
        maxBatchTotalBytes: Int64 = PasteInteropValidator.maxBatchTotalBytes,
        maxFileCount: Int = PasteInteropValidator.maxFileCount
    ) throws -> (files: [ValidatedInteropFile], totalBytes: Int64) {
        guard rawPaths.count <= maxFileCount else {
            throw NexusDroidError.invalidConfig("File batch exceeds maximum count (\(maxFileCount))")
        }

        let canonicalStagingDir: URL? = try stagingDirectory.map {
            try InteropBridgeServer.prepareSecureParentDirectory($0)
        }

        var validated: [ValidatedInteropFile] = []
        validated.reserveCapacity(rawPaths.count)
        var totalBytes: Int64 = 0

        func cleanupCreatedStagedFiles() {
            for item in validated {
                if let staged = item.stagedPath {
                    _ = Darwin.unlink(staged)
                }
            }
        }

        do {
            for (idx, rawPath) in rawPaths.enumerated() {
                guard !rawPath.isEmpty,
                      rawPath.hasPrefix("/"),
                      !rawPath.contains("\0"),
                      !containsControlCharacters(rawPath) else {
                    throw NexusDroidError.invalidConfig("Invalid or non-absolute file path at index \(idx)")
                }

                let components = rawPath.split(separator: "/", omittingEmptySubsequences: true)
                if components.contains("..") {
                    throw NexusDroidError.invalidConfig("Path traversal component '..' is forbidden")
                }

                var lst = stat()
                guard lstat(rawPath, &lst) == 0 else {
                    let err = errno
                    throw NexusDroidError.invalidConfig("Source file unreadable (\(String(cString: strerror(err))))")
                }
                if (lst.st_mode & S_IFMT) == S_IFLNK {
                    throw NexusDroidError.verificationFailed("Refusing symlinked source file")
                }

                let fd = Darwin.open(rawPath, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
                guard fd >= 0 else {
                    let err = errno
                    if err == ELOOP {
                        throw NexusDroidError.verificationFailed("Refusing symlinked source file")
                    }
                    throw NexusDroidError.invalidConfig("Cannot open source file (\(String(cString: strerror(err))))")
                }
                defer { _ = Darwin.close(fd) }

                var fst = stat()
                guard fstat(fd, &fst) == 0 else {
                    throw NexusDroidError.invalidConfig("Failed to stat source file")
                }
                guard (fst.st_mode & S_IFMT) == S_IFREG else {
                    throw NexusDroidError.verificationFailed("Source path is not a regular file (blocked directory/FIFO/device)")
                }

                let size = Int64(fst.st_size)
                guard size >= 0, size <= maxSingleFileBytes else {
                    throw NexusDroidError.invalidConfig("Source file exceeds maximum allowed size (\(maxSingleFileBytes) bytes)")
                }
                totalBytes += size
                guard totalBytes <= maxBatchTotalBytes else {
                    throw NexusDroidError.invalidConfig("Total batch size exceeds maximum allowed size (\(maxBatchTotalBytes) bytes)")
                }

                let ext = (rawPath as NSString).pathExtension.lowercased()
                let category: ValidatedInteropFile.Category
                let remoteDir: String
                let isStandaloneAPK: Bool
                if packageExtensions.contains(ext) {
                    category = .apk
                    remoteDir = downloadsRemoteDir
                    isStandaloneAPK = (ext == "apk")
                } else if kind == .image || imageExtensions.contains(ext) {
                    category = .image
                    remoteDir = picturesRemoteDir
                    isStandaloneAPK = false
                } else {
                    category = .genericFile
                    remoteDir = downloadsRemoteDir
                    isStandaloneAPK = false
                }

                let safeName = sanitizeRemoteFileName(rawPath, requestId: requestId, index: idx)
                let remotePath = "\(remoteDir)/\(safeName)"

                var stagedPath: String? = nil
                if let canonicalStagingDir {
                    // R16-P2-03: Compact ASCII staging name (<= 60B) preserving safe extension (e.g. .apk for adb install)
                    let safeStageExt = String(ext.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }).prefix(16)
                    let stageName = safeStageExt.isEmpty
                        ? "stage-\(UUID().uuidString)"
                        : "stage-\(UUID().uuidString).\(safeStageExt)"
                    let stageURL = canonicalStagingDir.appendingPathComponent(stageName)
                    try copyOpenRegularFD(fd, toNewPrivateFile: stageURL, maxBytes: maxSingleFileBytes)
                    stagedPath = stageURL.path
                }

                validated.append(
                    ValidatedInteropFile(
                        localPath: rawPath,
                        stagedPath: stagedPath,
                        remoteDirectory: remoteDir,
                        remoteFileName: safeName,
                        remotePath: remotePath,
                        sizeBytes: size,
                        category: category,
                        isStandaloneAPK: isStandaloneAPK
                    )
                )
            }
        } catch {
            cleanupCreatedStagedFiles()
            throw error
        }

        return (validated, totalBytes)
    }

    /// Re-verifies a `ValidatedInteropFile` right before ADB push/install (V2 / R15-P1-01 defense-in-depth).
    public static func verifyTransferFileForExecution(
        _ file: ValidatedInteropFile,
        stagingDirectory: URL?,
        maxSingleFileBytes: Int64 = PasteInteropValidator.maxSingleFileBytes
    ) throws {
        guard allowedRemoteDirectories.contains(file.remoteDirectory) else {
            throw NexusDroidError.verificationFailed("Disallowed remote directory '\(file.remoteDirectory)'")
        }
        guard !file.remoteFileName.isEmpty,
              !file.remoteFileName.contains("/"),
              !file.remoteFileName.contains(".."),
              !containsControlCharacters(file.remoteFileName),
              file.remotePath == "\(file.remoteDirectory)/\(file.remoteFileName)" else {
            throw NexusDroidError.verificationFailed("Invalid remote file path '\(file.remotePath)'")
        }

        let transferPath = file.effectiveTransferPath
        guard transferPath.hasPrefix("/"),
              !transferPath.contains("\0"),
              !containsControlCharacters(transferPath),
              !transferPath.split(separator: "/", omittingEmptySubsequences: true).contains("..") else {
            throw NexusDroidError.verificationFailed("Invalid local transfer path")
        }

        if let staged = file.stagedPath, let stagingDir = stagingDirectory {
            let canonicalStage = try InteropBridgeServer.prepareSecureParentDirectory(stagingDir)
            let parent = URL(fileURLWithPath: staged).deletingLastPathComponent()
            let canonicalParent: String = {
                guard let ptr = Darwin.realpath(parent.path, nil) else { return parent.standardizedFileURL.path }
                defer { free(ptr) }
                return String(cString: ptr)
            }()
            guard canonicalParent == canonicalStage.path else {
                throw NexusDroidError.verificationFailed("Staged transfer file escaped staging directory")
            }
        }

        let fd = Darwin.open(transferPath, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else {
            let err = errno
            throw NexusDroidError.verificationFailed("Transfer file unreadable or symlinked (\(String(cString: strerror(err))))")
        }
        defer { _ = Darwin.close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              Int64(st.st_size) >= 0,
              Int64(st.st_size) <= maxSingleFileBytes else {
            throw NexusDroidError.verificationFailed("Transfer file failed regular-file/size verification")
        }
    }

    private static func copyOpenRegularFD(_ srcFD: Int32, toNewPrivateFile dstURL: URL, maxBytes: Int64) throws {
        // Clear O_NONBLOCK on open regular FD before copying
        let currentFlags = fcntl(srcFD, F_GETFL)
        if currentFlags >= 0 && (currentFlags & O_NONBLOCK) != 0 {
            _ = fcntl(srcFD, F_SETFL, currentFlags & ~O_NONBLOCK)
        }
        let dstFD = Darwin.open(dstURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard dstFD >= 0 else {
            let err = errno
            throw NexusDroidError.commandFailed(
                command: "interop.stage-open",
                exitCode: err,
                stderr: String(cString: strerror(err))
            )
        }
        var succeeded = false
        defer {
            _ = Darwin.close(dstFD)
            if !succeeded {
                _ = Darwin.unlink(dstURL.path)
            }
        }

        // Fast kernel FD-to-FD copy (no path re-resolution -> zero TOCTOU)
        if fcopyfile(srcFD, dstFD, nil, copyfile_flags_t(COPYFILE_DATA)) == 0 {
            var dstSt = stat()
            guard fstat(dstFD, &dstSt) == 0, Int64(dstSt.st_size) <= maxBytes else {
                throw NexusDroidError.invalidConfig("Staged file exceeded size limit")
            }
            succeeded = true
            return
        }

        // Portable chunked FD fallback — R16-P2-02: strictly verify rewind & truncate on dstFD before fallback copy
        guard lseek(srcFD, 0, SEEK_SET) == 0,
              lseek(dstFD, 0, SEEK_SET) == 0,
              ftruncate(dstFD, 0) == 0 else {
            let err = errno
            throw NexusDroidError.commandFailed(
                command: "interop.stage-rewind",
                exitCode: err,
                stderr: String(cString: strerror(err))
            )
        }
        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        var copied: Int64 = 0
        while true {
            let n = buffer.withUnsafeMutableBytes { raw -> ssize_t in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.read(srcFD, base, raw.count)
            }
            if n < 0 {
                if errno == EINTR { continue }
                let err = errno
                throw NexusDroidError.commandFailed(command: "interop.stage-read", exitCode: err, stderr: String(cString: strerror(err)))
            }
            if n == 0 { break }
            copied += Int64(n)
            guard copied <= maxBytes else {
                throw NexusDroidError.invalidConfig("Staged file exceeded size limit")
            }
            var offset = 0
            while offset < n {
                let w = buffer.withUnsafeBytes { raw -> ssize_t in
                    guard let base = raw.baseAddress else { return -1 }
                    return Darwin.write(dstFD, base.advanced(by: offset), n - offset)
                }
                if w < 0 {
                    if errno == EINTR { continue }
                    let err = errno
                    throw NexusDroidError.commandFailed(command: "interop.stage-write", exitCode: err, stderr: String(cString: strerror(err)))
                }
                offset += w
            }
        }
        succeeded = true
    }

    public static func singleQuoteShellEscape(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'"
    }
}

// MARK: - Paste Interop Delivery Engine

/// Delivers `nexus.paste.interop.v1` requests into a running managed Android Emulator.
public final class PasteInteropEngine: @unchecked Sendable {
    public typealias TargetResolver = @Sendable (Int64) async -> PasteInteropTarget?
    public typealias JobVerifier = @Sendable (PasteInteropBackgroundJob) async throws -> Void
    public typealias NotificationHandler = @Sendable (PasteInteropNotification) -> Void

    public let adb: ADBController
    public let clipboard: ClipboardSyncEngine
    public let stagingDirectory: URL?
    public let syncSizeThresholdBytes: Int64
    public let syncFileCountThreshold: Int
    public let maxSingleFileBytes: Int64
    public let maxBatchTotalBytes: Int64
    public let maxFileCount: Int

    private let resolveTarget: TargetResolver
    private let jobVerifier: JobVerifier?
    private let notificationLock = Mutex<NotificationHandler?>(nil)
    private let activeTasks = Mutex<[UUID: Task<Void, Never>]>([:])
    private let clearTasksBySerial = Mutex<[String: Task<Void, Never>]>([:])
    private let recentRequests = Mutex<[String: (response: PasteInteropResponse, recordedAt: Date)]>([:])
    private let inFlightRequests = Mutex<[String: (token: UUID, task: Task<DeliveryOutcome, Never>)]>([:])
    private static let dedupTTLSeconds: TimeInterval = 60
    private static let dedupMaxEntries = 256

    public init(
        adb: ADBController,
        clipboard: ClipboardSyncEngine,
        stagingDirectory: URL? = nil,
        syncSizeThresholdBytes: Int64 = PasteInteropValidator.defaultSyncSizeThresholdBytes,
        syncFileCountThreshold: Int = PasteInteropValidator.defaultSyncFileCountThreshold,
        maxSingleFileBytes: Int64 = PasteInteropValidator.maxSingleFileBytes,
        maxBatchTotalBytes: Int64 = PasteInteropValidator.maxBatchTotalBytes,
        maxFileCount: Int = PasteInteropValidator.maxFileCount,
        targetResolver: @escaping TargetResolver,
        jobVerifier: JobVerifier? = nil
    ) {
        self.adb = adb
        self.clipboard = clipboard
        self.stagingDirectory = stagingDirectory
        self.syncSizeThresholdBytes = syncSizeThresholdBytes
        self.syncFileCountThreshold = syncFileCountThreshold
        self.maxSingleFileBytes = maxSingleFileBytes
        self.maxBatchTotalBytes = maxBatchTotalBytes
        self.maxFileCount = maxFileCount
        self.resolveTarget = targetResolver
        self.jobVerifier = jobVerifier
    }

    public func setNotificationHandler(_ handler: NotificationHandler?) {
        notificationLock.withLock { $0 = handler }
    }

    private func emitNotification(_ notification: PasteInteropNotification) {
        let handler = notificationLock.withLock { $0 }
        handler?(notification)
    }

    public func cancelAllBackgroundTransfers() {
        let tasks = activeTasks.withLock { dict -> [Task<Void, Never>] in
            let all = Array(dict.values)
            dict.removeAll()
            return all
        }
        for t in tasks { t.cancel() }

        let clearTasks = clearTasksBySerial.withLock { dict -> [Task<Void, Never>] in
            let all = Array(dict.values)
            dict.removeAll()
            return all
        }
        for t in clearTasks { t.cancel() }
    }

    public var pendingBackgroundTaskCount: Int {
        activeTasks.withLock { $0.count }
    }

    public struct DeliveryOutcome: Sendable {
        public let response: PasteInteropResponse
        public let detachedJob: PasteInteropBackgroundJob?

        public init(response: PasteInteropResponse, detachedJob: PasteInteropBackgroundJob? = nil) {
            self.response = response
            self.detachedJob = detachedJob
        }
    }

    /// Delivers a `PasteInteropRequest`, deduplicating both completed and concurrent in-flight `requestId`s (R15-P2-07).
    public func deliver(
        _ request: PasteInteropRequest,
        allowInProcessAsyncQueue: Bool = true,
        returnDetachedJobForLargeTransfer: Bool = false
    ) async -> DeliveryOutcome {
        // 1. Schema & requestId sanity
        guard request.schema == PasteInteropRequest.expectedSchema else {
            return DeliveryOutcome(response: .fallback(
                requestId: String(request.requestId.prefix(PasteInteropRequest.maxRequestIDBytes)),
                reason: "Unsupported interop schema '\(request.schema)'"
            ))
        }
        let trimmedReqID = request.requestId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedReqID.isEmpty,
              request.requestId.utf8.count <= PasteInteropRequest.maxRequestIDBytes,
              !PasteInteropValidator.containsControlCharacters(request.requestId) else {
            return DeliveryOutcome(response: .fallback(reason: "Missing or invalid requestId (must be 1..128 bytes without control chars)"))
        }
        guard request.targetPid > 0, request.targetPid <= Int64(Int32.max) else {
            return DeliveryOutcome(response: .fallback(
                requestId: request.requestId,
                reason: "Invalid targetPid \(request.targetPid)"
            ))
        }

        // Deduplicate completed recent requestId
        if let cached = lookupRecentDeliveredResponse(for: request.requestId) {
            return DeliveryOutcome(response: cached)
        }

        // R16-P2-01: Atomically look up or create & insert in-flight task under a SINGLE lock acquisition
        let (ownerToken, task): (UUID?, Task<DeliveryOutcome, Never>) = inFlightRequests.withLock { dict in
            if let existing = dict[request.requestId] {
                return (nil, existing.task)
            }
            let token = UUID()
            let newTask = Task<DeliveryOutcome, Never> {
                await self.deliverCore(
                    request,
                    allowInProcessAsyncQueue: allowInProcessAsyncQueue,
                    returnDetachedJobForLargeTransfer: returnDetachedJobForLargeTransfer
                )
            }
            dict[request.requestId] = (token, newTask)
            return (token, newTask)
        }

        let outcome = await task.value
        if let ownerToken {
            inFlightRequests.withLock { dict in
                if dict[request.requestId]?.token == ownerToken {
                    dict.removeValue(forKey: request.requestId)
                }
            }
            return outcome
        }
        return DeliveryOutcome(response: outcome.response, detachedJob: nil)
    }

    private func deliverCore(
        _ request: PasteInteropRequest,
        allowInProcessAsyncQueue: Bool,
        returnDetachedJobForLargeTransfer: Bool
    ) async -> DeliveryOutcome {
        // 2. Resolve targetPid -> running managed/discovered emulator
        guard let target = await resolveTarget(request.targetPid) else {
            return DeliveryOutcome(response: .fallback(
                requestId: request.requestId,
                reason: "targetPid \(request.targetPid) does not match a running emulator"
            ))
        }

        // 3. Protected AVD Iron Rule (e.g. Pixel_9_API_36_Daily / externalProtected):
        //    Plain-text clipboard ONLY; strictly refuse ALL adb push disk writes & APK installs.
        if target.isProtected {
            if request.kind != .text || !request.filePaths.isEmpty {
                return DeliveryOutcome(response: .fallback(
                    requestId: request.requestId,
                    avdName: target.avdName,
                    reason: "Protected AVD '\(target.avdName)' forbids file push and APK installation"
                ))
            }
        }

        // 4. Validate text payload (privacy gate)
        let hasText = (request.text != nil && !(request.text?.isEmpty ?? true))
        let hasFiles = !request.filePaths.isEmpty

        switch request.kind {
        case .text:
            guard hasText else {
                return DeliveryOutcome(response: .fallback(
                    requestId: request.requestId,
                    avdName: target.avdName,
                    reason: "Empty text payload for kind=text"
                ))
            }
            if hasFiles {
                return DeliveryOutcome(response: .fallback(
                    requestId: request.requestId,
                    avdName: target.avdName,
                    reason: "Unexpected filePaths for kind=text"
                ))
            }
        case .image, .files:
            guard hasFiles else {
                return DeliveryOutcome(response: .fallback(
                    requestId: request.requestId,
                    avdName: target.avdName,
                    reason: "Empty filePaths for kind=\(request.kind.rawValue)"
                ))
            }
        case .composite:
            guard hasText || hasFiles else {
                return DeliveryOutcome(response: .fallback(
                    requestId: request.requestId,
                    avdName: target.avdName,
                    reason: "Empty composite payload"
                ))
            }
        }

        if let text = request.text, !text.isEmpty {
            if !request.explicitUserTrigger || target.isProtected {
                guard ClipboardPrivacyFilter.isAllowed(
                    types: ["public.utf8-plain-text"],
                    text: text,
                    allowEmpty: false,
                    backgroundSync: false
                ) else {
                    return DeliveryOutcome(response: .fallback(
                        requestId: request.requestId,
                        avdName: target.avdName,
                        reason: "Clipboard text blocked by privacy or size filter"
                    ))
                }
            } else if text.utf8.count > ClipboardPrivacyFilter.maxPayloadBytes {
                return DeliveryOutcome(response: .fallback(
                    requestId: request.requestId,
                    avdName: target.avdName,
                    reason: "Text payload exceeds 256 KiB clipboard limit"
                ))
            }
        }

        // 5. Validate & FD-stage all source files BEFORE any side effects or returning queued ACK (R15-P1-04)
        let validatedFiles: [ValidatedInteropFile]
        let totalBytes: Int64
        if hasFiles {
            do {
                let res = try PasteInteropValidator.validateSourceFiles(
                    request.filePaths,
                    requestId: request.requestId,
                    kind: request.kind,
                    stagingDirectory: stagingDirectory,
                    maxSingleFileBytes: maxSingleFileBytes,
                    maxBatchTotalBytes: maxBatchTotalBytes,
                    maxFileCount: maxFileCount
                )
                validatedFiles = res.files
                totalBytes = res.totalBytes
            } catch {
                return DeliveryOutcome(response: .fallback(
                    requestId: request.requestId,
                    avdName: target.avdName,
                    reason: error.localizedDescription
                ))
            }
        } else {
            validatedFiles = []
            totalBytes = 0
        }

        // 6. Enforce APK install policy
        let hasPackageFiles = validatedFiles.contains { $0.category == .apk }
        let hasInstallableAPKs = validatedFiles.contains { $0.isStandaloneAPK }
        let shouldAutoInstallAPKs = hasInstallableAPKs && request.apkInstallPolicy == .autoInstall
        if hasPackageFiles && request.apkInstallPolicy == .autoInstall && (target.isProtected || !request.explicitUserTrigger) {
            Self.cleanupStagedFiles(validatedFiles, stagingDirectory: stagingDirectory)
            return DeliveryOutcome(response: .fallback(
                requestId: request.requestId,
                avdName: target.avdName,
                reason: "APK auto_install requires explicit user trigger on a non-protected AVD"
            ))
        }

        let expectedClearHash: String? = (hasText && request.clearGuestClipboardAfterSec > 0)
            ? request.text.map(PasteInteropValidator.sha256Hex(of:))
            : nil

        // 7. Large `.zip` / multi-file / composite / APK auto-install -> queue COMPLETE validated transaction BEFORE any ADB I/O
        //    so UDS (< 8s) and CLI (< 5s) ALWAYS return `{"status":"delivered","queued":true}` in < 500ms! (R15-P2-03)
        let plannedPaths = validatedFiles.map(\.remotePath)
        let plannedPendingAPKs: [String] = validatedFiles.compactMap { file in
            guard file.category == .apk else { return nil }
            if shouldAutoInstallAPKs && file.isStandaloneAPK { return nil }
            return file.remotePath
        }
        let isLargeTransfer = !validatedFiles.isEmpty
            && ((totalBytes > syncSizeThresholdBytes)
                || (validatedFiles.count > syncFileCountThreshold)
                || shouldAutoInstallAPKs)

        if isLargeTransfer {
            let job = PasteInteropBackgroundJob(
                requestId: request.requestId,
                avdName: target.avdName,
                serial: target.serial,
                text: hasText ? request.text : nil,
                explicitUserTrigger: request.explicitUserTrigger,
                files: validatedFiles,
                autoInstallAPKs: shouldAutoInstallAPKs,
                clearGuestClipboardAfterSec: request.clearGuestClipboardAfterSec,
                expectedClearTextSHA256: expectedClearHash
            )
            let queuedResp = PasteInteropResponse.delivered(
                requestId: request.requestId,
                avdName: target.avdName,
                queued: true,
                deliveredPaths: plannedPaths,
                apkPendingPaths: plannedPendingAPKs
            )
            if returnDetachedJobForLargeTransfer {
                recordDeliveredResponse(queuedResp, for: request.requestId)
                return DeliveryOutcome(response: queuedResp, detachedJob: job)
            }
            if allowInProcessAsyncQueue {
                enqueueBackgroundJob(job)
                recordDeliveredResponse(queuedResp, for: request.requestId)
                emitNotification(PasteInteropNotification(
                    level: .info,
                    requestId: request.requestId,
                    avdName: target.avdName,
                    message: "Queued \(validatedFiles.count) file(s) (\(ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file))) for \(target.avdName)...",
                    deliveredPaths: plannedPaths,
                    apkPendingPaths: plannedPendingAPKs
                ))
                return DeliveryOutcome(response: queuedResp)
            }
        }

        // 8. Synchronous text delivery (small/text-only path)
        var deferredClearJob: PasteInteropBackgroundJob? = nil
        if let text = request.text, !text.isEmpty {
            do {
                let scheduleInProcessClear = (request.clearGuestClipboardAfterSec > 0) && !returnDetachedJobForLargeTransfer
                try await deliverText(
                    serial: target.serial,
                    text: text,
                    explicitUserTrigger: request.explicitUserTrigger,
                    clearAfterSec: scheduleInProcessClear ? request.clearGuestClipboardAfterSec : 0
                )
                if request.clearGuestClipboardAfterSec > 0 && returnDetachedJobForLargeTransfer {
                    deferredClearJob = PasteInteropBackgroundJob(
                        requestId: request.requestId,
                        avdName: target.avdName,
                        serial: target.serial,
                        text: nil,
                        explicitUserTrigger: true,
                        files: [],
                        autoInstallAPKs: false,
                        clearGuestClipboardAfterSec: request.clearGuestClipboardAfterSec,
                        expectedClearTextSHA256: expectedClearHash
                    )
                }
            } catch {
                Self.cleanupStagedFiles(validatedFiles, stagingDirectory: stagingDirectory)
                return DeliveryOutcome(response: .fallback(
                    requestId: request.requestId,
                    avdName: target.avdName,
                    reason: "Text delivery failed: \(error.localizedDescription)"
                ))
            }
        }

        if validatedFiles.isEmpty {
            let resp = PasteInteropResponse.delivered(
                requestId: request.requestId,
                avdName: target.avdName
            )
            recordDeliveredResponse(resp, for: request.requestId)
            return DeliveryOutcome(response: resp, detachedJob: deferredClearJob)
        }

        // 9. Synchronous small file / image delivery (< 1s typical)
        do {
            let (pushedPaths, pendingAPKs) = try await executeFileTransferJob(
                PasteInteropBackgroundJob(
                    requestId: request.requestId,
                    avdName: target.avdName,
                    serial: target.serial,
                    text: nil,
                    explicitUserTrigger: request.explicitUserTrigger,
                    files: validatedFiles,
                    autoInstallAPKs: shouldAutoInstallAPKs,
                    clearGuestClipboardAfterSec: 0,
                    expectedClearTextSHA256: nil
                ),
                performClearSynchronously: false
            )
            if !pendingAPKs.isEmpty {
                emitNotification(PasteInteropNotification(
                    level: .warning,
                    requestId: request.requestId,
                    avdName: target.avdName,
                    message: "Pushed \(pendingAPKs.count) package(s) to \(target.avdName) (not auto-installed per apkInstallPolicy='\(request.apkInstallPolicy.rawValue)').",
                    deliveredPaths: pushedPaths,
                    apkPendingPaths: pendingAPKs
                ))
            }
            let resp = PasteInteropResponse.delivered(
                requestId: request.requestId,
                avdName: target.avdName,
                deliveredPaths: pushedPaths,
                apkPendingPaths: pendingAPKs
            )
            recordDeliveredResponse(resp, for: request.requestId)
            return DeliveryOutcome(response: resp, detachedJob: deferredClearJob)
        } catch {
            // R15-P2-03: If composite text was already written before file push failed, preserve deferredClearJob so guest clipboard still clears!
            return DeliveryOutcome(
                response: .fallback(
                    requestId: request.requestId,
                    avdName: target.avdName,
                    reason: "File push failed: \(error.localizedDescription)"
                ),
                detachedJob: deferredClearJob
            )
        }
    }

    /// Executes a validated file-transfer / composite / delayed-clear job with full V2 re-verification (R15-P1-01/04/05).
    @discardableResult
    public func executeFileTransferJob(
        _ job: PasteInteropBackgroundJob,
        performClearSynchronously: Bool = true
    ) async throws -> (deliveredPaths: [String], apkPendingPaths: [String]) {
        defer { Self.cleanupStagedFiles(job.files, stagingDirectory: stagingDirectory) }

        // V2 / R15-P1-01 / R16-P2-04: Unconditionally invoke jobVerifier (validates AVD name, live serial,
        // non-protected gate for files/APKs, and privacy filter for protected text) BEFORE touching Android!
        if let jobVerifier {
            try await jobVerifier(job)
        }
        if !job.files.isEmpty || job.autoInstallAPKs {
            for file in job.files {
                try PasteInteropValidator.verifyTransferFileForExecution(
                    file,
                    stagingDirectory: stagingDirectory,
                    maxSingleFileBytes: maxSingleFileBytes
                )
            }
        }

        let clearHash = job.expectedClearTextSHA256 ?? job.text.map(PasteInteropValidator.sha256Hex(of:))

        if let text = job.text, !text.isEmpty {
            try await deliverText(
                serial: job.serial,
                text: text,
                explicitUserTrigger: job.explicitUserTrigger,
                clearAfterSec: 0
            )
        }

        let uniqueDirs = Array(Set(job.files.map(\.remoteDirectory))).sorted()
        let mkdirCmd = uniqueDirs.map { "mkdir -p \(PasteInteropValidator.singleQuoteShellEscape($0))" }.joined(separator: " && ")
        if !mkdirCmd.isEmpty {
            _ = try await adb.runADB(["-s", job.serial, "shell", mkdirCmd], timeout: 15)
        }

        var deliveredPaths: [String] = []
        var apkPendingPaths: [String] = []
        var standaloneAPKURLsToInstall: [URL] = []

        for file in job.files {
            try Task.checkCancellation()
            let transferURL = URL(fileURLWithPath: file.effectiveTransferPath)
            try await adb.pushFile(serial: job.serial, localURL: transferURL, remotePath: file.remotePath)
            // R15-P1-05: RFC 3986 percent-encoded file:// URI for MediaScanner
            let scanURI = PasteInteropValidator.singleQuoteShellEscape(
                PasteInteropValidator.mediaScannerFileURI(forRemotePath: file.remotePath)
            )
            _ = try? await adb.runADB(
                ["-s", job.serial, "shell", "am broadcast -a android.intent.action.MEDIA_SCANNER_SCAN_FILE -d \(scanURI)"],
                timeout: 15
            )
            deliveredPaths.append(file.remotePath)
            if file.category == .apk {
                if job.autoInstallAPKs && file.isStandaloneAPK {
                    standaloneAPKURLsToInstall.append(transferURL)
                } else {
                    apkPendingPaths.append(file.remotePath)
                }
            }
        }

        // R15-P2-07: Install multiple standalone APKs individually (not as split APK install-multiple)
        for apkURL in standaloneAPKURLsToInstall {
            try Task.checkCancellation()
            try await adb.installAPK(serial: job.serial, paths: [apkURL])
        }

        if job.clearGuestClipboardAfterSec > 0 {
            let delaySeconds = min(max(job.clearGuestClipboardAfterSec, 1), 300)
            if performClearSynchronously {
                try? await Task.sleep(for: .seconds(delaySeconds))
                if !Task.isCancelled {
                    await clearGuestClipboardIfUnchanged(serial: job.serial, expectedSHA256: clearHash)
                }
            } else {
                scheduleInProcessClipboardClear(
                    serial: job.serial,
                    delaySeconds: delaySeconds,
                    expectedSHA256: clearHash
                )
            }
        }

        return (deliveredPaths, apkPendingPaths)
    }

    public static func cleanupStagedFiles(_ files: [ValidatedInteropFile], stagingDirectory: URL?) {
        guard let stagingDirectory else { return }
        let canonicalStage: String = {
            guard let ptr = Darwin.realpath(stagingDirectory.path, nil) else { return stagingDirectory.standardizedFileURL.path }
            defer { free(ptr) }
            return String(cString: ptr)
        }()
        for file in files {
            guard let staged = file.stagedPath else { continue }
            let parent = URL(fileURLWithPath: staged).deletingLastPathComponent()
            let canonicalParent: String = {
                guard let ptr = Darwin.realpath(parent.path, nil) else { return parent.standardizedFileURL.path }
                defer { free(ptr) }
                return String(cString: ptr)
            }()
            if canonicalParent == canonicalStage {
                _ = Darwin.unlink(staged)
            }
        }
    }

    private func lookupRecentDeliveredResponse(for requestId: String) -> PasteInteropResponse? {
        let now = Date()
        return recentRequests.withLock { cache in
            cache = cache.filter { now.timeIntervalSince($0.value.recordedAt) <= Self.dedupTTLSeconds }
            return cache[requestId]?.response
        }
    }

    private func recordDeliveredResponse(_ response: PasteInteropResponse, for requestId: String) {
        guard response.isDelivered else { return }
        let now = Date()
        recentRequests.withLock { cache in
            if cache.count >= Self.dedupMaxEntries {
                cache = cache.filter { now.timeIntervalSince($0.value.recordedAt) <= Self.dedupTTLSeconds }
                if cache.count >= Self.dedupMaxEntries, let oldest = cache.min(by: { $0.value.recordedAt < $1.value.recordedAt })?.key {
                    cache.removeValue(forKey: oldest)
                }
            }
            cache[requestId] = (response, now)
        }
    }

    /// Clears guest clipboard ONLY if its current content SHA-256 still matches the text we delivered (R15-P2-05).
    private func clearGuestClipboardIfUnchanged(serial: String, expectedSHA256: String?) async {
        if let expectedSHA256 {
            guard let current = await clipboard.peekAndroidClipboardRaw(serial: serial),
                  PasteInteropValidator.sha256Hex(of: current) == expectedSHA256 else {
                return
            }
        }
        try? await clipboard.writeTextForInterop(serial: serial, text: "", bypassPrivacyFilter: true)
    }

    private func scheduleInProcessClipboardClear(serial: String, delaySeconds: Int, expectedSHA256: String?) {
        // R15-P2-05: Cancel any previous clear timer for the same serial before scheduling a new one
        let previous = clearTasksBySerial.withLock { $0.removeValue(forKey: serial) }
        previous?.cancel()

        let task = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delaySeconds))
            guard !Task.isCancelled, let self else { return }
            await self.clearGuestClipboardIfUnchanged(serial: serial, expectedSHA256: expectedSHA256)
        }
        clearTasksBySerial.withLock { $0[serial] = task }
    }

    private func deliverText(
        serial: String,
        text: String,
        explicitUserTrigger: Bool,
        clearAfterSec: Int
    ) async throws {
        // Cancel any stale clear timer on this serial immediately when new text arrives
        let previous = clearTasksBySerial.withLock { $0.removeValue(forKey: serial) }
        previous?.cancel()

        try await clipboard.writeTextForInterop(serial: serial, text: text, bypassPrivacyFilter: explicitUserTrigger)
        if explicitUserTrigger {
            try await adb.sendHardwareAction(serial: serial, action: .paste)
        }
        if clearAfterSec > 0 {
            let hash = PasteInteropValidator.sha256Hex(of: text)
            scheduleInProcessClipboardClear(
                serial: serial,
                delaySeconds: min(max(clearAfterSec, 1), 300),
                expectedSHA256: hash
            )
        }
    }

    private func enqueueBackgroundJob(_ job: PasteInteropBackgroundJob) {
        let taskID = UUID()
        let stagingDir = self.stagingDirectory
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            defer {
                self?.activeTasks.withLock { _ = $0.removeValue(forKey: taskID) }
            }
            guard let self else {
                // R16-P1-01: Ensure staged copies are unlinked even if PasteInteropEngine deallocated before task started
                Self.cleanupStagedFiles(job.files, stagingDirectory: stagingDir)
                return
            }
            do {
                let (pushed, pendingAPKs) = try await self.executeFileTransferJob(job, performClearSynchronously: false)
                let msg: String
                if !pendingAPKs.isEmpty {
                    msg = "Delivered \(pushed.count) file(s) to \(job.avdName) (\(pendingAPKs.count) package(s) pending confirmation)."
                } else {
                    msg = "Delivered \(pushed.count) file(s) to \(job.avdName): \(pushed.first ?? "")"
                }
                self.emitNotification(PasteInteropNotification(
                    level: pendingAPKs.isEmpty ? .success : .warning,
                    requestId: job.requestId,
                    avdName: job.avdName,
                    message: msg,
                    deliveredPaths: pushed,
                    apkPendingPaths: pendingAPKs
                ))
            } catch {
                self.emitNotification(PasteInteropNotification(
                    level: .error,
                    requestId: job.requestId,
                    avdName: job.avdName,
                    message: "Queued delivery to \(job.avdName) failed: \(error.localizedDescription)"
                ))
            }
        }
        activeTasks.withLock { $0[taskID] = task }
    }
}

// MARK: - Unix Domain Socket Server (`~/Library/Application Support/NexusDroid/interop.sock`)

/// Same-UID, `0600`, AF_UNIX-only local bridge server for `nexus.paste.interop.v1`.
/// Never binds TCP. Enforces `0700` non-symlink parent directory, `lstat(S_IFSOCK)` stale-socket guard,
/// race-free private staging bind+chmod+rename, `getpeereid == geteuid()`, dedicated I/O queue (never blocking
/// Swift Concurrency cooperative threads), 2 MiB frame cap, and monotonic 2s total read deadline (R15-P2-06).
public final class InteropBridgeServer: @unchecked Sendable {
    public typealias RequestHandler = @Sendable (PasteInteropRequest) async -> PasteInteropResponse
    public typealias PeerUIDProvider = @Sendable (Int32) -> uid_t?

    public let socketURL: URL
    public let maxFrameBytes: Int
    public let readTimeoutSeconds: Int
    public let maxConcurrentConnections: Int

    private let handler: RequestHandler
    private let peerUIDProvider: PeerUIDProvider

    private struct ServerState: Sendable {
        var listenFD: Int32 = -1
        var boundDev: dev_t = 0
        var boundIno: ino_t = 0
        var running = false
    }

    private let state = Mutex(ServerState())
    private let acceptQueue = DispatchQueue(label: "dev.nexus.droid.interop.accept", qos: .userInitiated)
    private let ioQueue = DispatchQueue(label: "dev.nexus.droid.interop.io", qos: .userInitiated, attributes: .concurrent)
    private let connectionSemaphore: DispatchSemaphore

    public init(
        socketURL: URL,
        maxFrameBytes: Int = PasteInteropValidator.maxFrameBytes,
        readTimeoutSeconds: Int = 2,
        maxConcurrentConnections: Int = 16,
        peerUIDProvider: PeerUIDProvider? = nil,
        handler: @escaping RequestHandler
    ) {
        self.socketURL = socketURL.standardizedFileURL
        self.maxFrameBytes = maxFrameBytes
        self.readTimeoutSeconds = max(1, readTimeoutSeconds)
        self.maxConcurrentConnections = max(1, maxConcurrentConnections)
        self.connectionSemaphore = DispatchSemaphore(value: max(1, maxConcurrentConnections))
        self.peerUIDProvider = peerUIDProvider ?? { fd in
            var euid: uid_t = 0
            var egid: gid_t = 0
            guard Darwin.getpeereid(fd, &euid, &egid) == 0 else { return nil }
            return euid
        }
        self.handler = handler
    }

    public var isRunning: Bool {
        state.withLock { $0.running }
    }

    deinit {
        stop()
    }

    /// Validates parent directory & stale socket, binds atomically with `0600` permissions, and starts the accept loop.
    public func start() throws {
        if isRunning { return }

        let parentDir = socketURL.deletingLastPathComponent()
        let canonicalParent = try Self.prepareSecureParentDirectory(parentDir)
        let finalSocketURL = canonicalParent.appendingPathComponent(socketURL.lastPathComponent)
        let finalSocketPath = finalSocketURL.path

        var existingSt = stat()
        if lstat(finalSocketPath, &existingSt) == 0 {
            guard (existingSt.st_mode & S_IFMT) == S_IFSOCK else {
                throw NexusDroidError.verificationFailed(
                    "Refusing to overwrite non-socket path at '\(finalSocketPath)'"
                )
            }
            guard existingSt.st_uid == geteuid() else {
                throw NexusDroidError.verificationFailed(
                    "Refusing to remove socket owned by another UID at '\(finalSocketPath)'"
                )
            }
        }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            let err = errno
            throw NexusDroidError.commandFailed(
                command: "interop.socket",
                exitCode: err,
                stderr: String(cString: strerror(err))
            )
        }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)

        let shortID = String(UUID().uuidString.prefix(8))
        let stagingDir = canonicalParent.appendingPathComponent(".i-\(shortID)", isDirectory: true)
        let stagedSocketPath = stagingDir.appendingPathComponent("s").path

        let maxSunPathLen = MemoryLayout.size(ofValue: sockaddr_un().sun_path) - 1
        guard finalSocketPath.utf8.count <= maxSunPathLen else {
            _ = Darwin.close(fd)
            throw NexusDroidError.invalidConfig("Interop socket path exceeds macOS sun_path limit (\(maxSunPathLen) bytes)")
        }

        do {
            if stagedSocketPath.utf8.count <= maxSunPathLen {
                guard Darwin.mkdir(stagingDir.path, 0o700) == 0 else {
                    let err = errno
                    throw NexusDroidError.commandFailed(
                        command: "interop.mkdir",
                        exitCode: err,
                        stderr: String(cString: strerror(err))
                    )
                }
                defer { _ = Darwin.rmdir(stagingDir.path) }

                try Self.bindUnixSocket(fd: fd, path: stagedSocketPath)
                guard Darwin.chmod(stagedSocketPath, 0o600) == 0 else {
                    let err = errno
                    _ = Darwin.unlink(stagedSocketPath)
                    throw NexusDroidError.commandFailed(
                        command: "interop.chmod",
                        exitCode: err,
                        stderr: String(cString: strerror(err))
                    )
                }
                var stagedSt = stat()
                guard lstat(stagedSocketPath, &stagedSt) == 0,
                      (stagedSt.st_mode & S_IFMT) == S_IFSOCK,
                      (stagedSt.st_mode & 0o777) == 0o600 else {
                    _ = Darwin.unlink(stagedSocketPath)
                    throw NexusDroidError.verificationFailed("Failed to verify 0600 socket permissions before publish")
                }
                guard Darwin.listen(fd, Int32(maxConcurrentConnections)) == 0 else {
                    let err = errno
                    _ = Darwin.unlink(stagedSocketPath)
                    throw NexusDroidError.commandFailed(
                        command: "interop.listen",
                        exitCode: err,
                        stderr: String(cString: strerror(err))
                    )
                }
                var targetCheck = stat()
                if lstat(finalSocketPath, &targetCheck) == 0 {
                    guard (targetCheck.st_mode & S_IFMT) == S_IFSOCK, targetCheck.st_uid == geteuid() else {
                        _ = Darwin.unlink(stagedSocketPath)
                        throw NexusDroidError.verificationFailed("Target path changed to non-socket before publish")
                    }
                }
                guard Darwin.rename(stagedSocketPath, finalSocketPath) == 0 else {
                    let err = errno
                    _ = Darwin.unlink(stagedSocketPath)
                    throw NexusDroidError.commandFailed(
                        command: "interop.rename",
                        exitCode: err,
                        stderr: String(cString: strerror(err))
                    )
                }
            } else {
                if lstat(finalSocketPath, &existingSt) == 0 {
                    guard (existingSt.st_mode & S_IFMT) == S_IFSOCK, existingSt.st_uid == geteuid() else {
                        throw NexusDroidError.verificationFailed("Refusing to unlink non-socket '\(finalSocketPath)'")
                    }
                    _ = Darwin.unlink(finalSocketPath)
                }
                try Self.bindUnixSocket(fd: fd, path: finalSocketPath)
                guard Darwin.chmod(finalSocketPath, 0o600) == 0 else {
                    let err = errno
                    _ = Darwin.unlink(finalSocketPath)
                    throw NexusDroidError.commandFailed(
                        command: "interop.chmod",
                        exitCode: err,
                        stderr: String(cString: strerror(err))
                    )
                }
                guard Darwin.listen(fd, Int32(maxConcurrentConnections)) == 0 else {
                    let err = errno
                    _ = Darwin.unlink(finalSocketPath)
                    throw NexusDroidError.commandFailed(
                        command: "interop.listen",
                        exitCode: err,
                        stderr: String(cString: strerror(err))
                    )
                }
            }
        } catch {
            _ = Darwin.close(fd)
            throw error
        }

        var publishedSt = stat()
        guard lstat(finalSocketPath, &publishedSt) == 0,
              (publishedSt.st_mode & S_IFMT) == S_IFSOCK,
              (publishedSt.st_mode & 0o777) == 0o600 else {
            _ = Darwin.close(fd)
            throw NexusDroidError.verificationFailed("Published interop socket failed 0600 S_IFSOCK post-check")
        }

        state.withLock { s in
            s.listenFD = fd
            s.boundDev = publishedSt.st_dev
            s.boundIno = publishedSt.st_ino
            s.running = true
        }

        acceptQueue.async { [weak self] in
            self?.runAcceptLoop(listenFD: fd)
        }
    }

    public func stop() {
        let snapshot: ServerState = state.withLock { s in
            let prev = s
            s.running = false
            s.listenFD = -1
            return prev
        }
        guard snapshot.listenFD >= 0 else { return }
        _ = Darwin.shutdown(snapshot.listenFD, SHUT_RDWR)
        _ = Darwin.close(snapshot.listenFD)

        if let parentCanonical = try? Self.canonicalDirectoryURL(socketURL.deletingLastPathComponent()) {
            let finalPath = parentCanonical.appendingPathComponent(socketURL.lastPathComponent).path
            var st = stat()
            if lstat(finalPath, &st) == 0,
               (st.st_mode & S_IFMT) == S_IFSOCK,
               st.st_dev == snapshot.boundDev,
               st.st_ino == snapshot.boundIno {
                _ = Darwin.unlink(finalPath)
            }
        }
    }

    // MARK: - Accept & Client Handling

    private func runAcceptLoop(listenFD: Int32) {
        while isRunning {
            let clientFD = Darwin.accept(listenFD, nil, nil)
            if clientFD < 0 {
                let err = errno
                if err == EINTR { continue }
                if !isRunning || err == EBADF || err == EINVAL { break }
                Thread.sleep(forTimeInterval: 0.02)
                continue
            }
            _ = fcntl(clientFD, F_SETFD, FD_CLOEXEC)
            // R15-P2-04: Always suppress SIGPIPE immediately on accepted FD (covering busy-rejection writeAll too!)
            var noSigPipe: Int32 = 1
            _ = setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

            guard let peerUID = peerUIDProvider(clientFD), peerUID == geteuid() else {
                _ = Darwin.close(clientFD)
                continue
            }

            guard connectionSemaphore.wait(timeout: .now()) == .success else {
                let busyResp = PasteInteropResponse.fallback(reason: "Interop server busy").encodedLineData()
                Self.writeAll(fd: clientFD, data: busyResp)
                _ = Darwin.shutdown(clientFD, SHUT_WR)
                _ = Darwin.close(clientFD)
                continue
            }

            let sem = connectionSemaphore
            let handler = self.handler
            let maxBytes = self.maxFrameBytes
            let timeoutSec = self.readTimeoutSeconds
            let ioQ = self.ioQueue
            // R15-P2-06: Run blocking POSIX socket read/write on dedicated DispatchQueue (NOT Swift Concurrency pool)
            ioQ.async {
                var sndTimeout = timeval(tv_sec: 5, tv_usec: 0)
                _ = setsockopt(clientFD, SOL_SOCKET, SO_SNDTIMEO, &sndTimeout, socklen_t(MemoryLayout<timeval>.size))

                let readResult = Self.readSingleLineFrame(fd: clientFD, maxBytes: maxBytes, totalTimeoutSeconds: timeoutSec)
                Task.detached(priority: .userInitiated) {
                    let response: PasteInteropResponse
                    switch readResult {
                    case .frame(let data):
                        do {
                            let request = try JSONDecoder().decode(PasteInteropRequest.self, from: data)
                            response = await handler(request)
                        } catch {
                            response = .fallback(reason: "Malformed JSON request: \(error.localizedDescription)")
                        }
                    case .tooLarge:
                        response = .fallback(reason: "Request frame exceeds \(maxBytes) bytes limit")
                    case .timedOut:
                        response = .fallback(reason: "Request read timed out")
                    case .empty:
                        response = .fallback(reason: "Empty request frame")
                    case .ioError(let code):
                        response = .fallback(reason: "Socket read error (\(code))")
                    }

                    let payload = response.encodedLineData()
                    ioQ.async {
                        Self.writeAll(fd: clientFD, data: payload)
                        _ = Darwin.shutdown(clientFD, SHUT_WR)
                        _ = Darwin.close(clientFD)
                        sem.signal()
                    }
                }
            }
        }
    }

    private enum FrameReadResult: Sendable {
        case frame(Data)
        case tooLarge
        case timedOut
        case empty
        case ioError(Int32)
    }

    /// Reads one newline-delimited (or SHUT_WR-terminated) frame using `poll()` + a strict monotonic total deadline
    /// so slow-drip clients cannot extend the timeout indefinitely (R15-P2-06).
    private static func readSingleLineFrame(fd: Int32, maxBytes: Int, totalTimeoutSeconds: Int) -> FrameReadResult {
        let deadlineNs = DispatchTime.now().uptimeNanoseconds + UInt64(max(1, totalTimeoutSeconds)) * 1_000_000_000
        var collected = Data()
        var buf = [UInt8](repeating: 0, count: 16_384)
        while true {
            let nowNs = DispatchTime.now().uptimeNanoseconds
            guard nowNs < deadlineNs else { return .timedOut }
            let remainingMs = Int32(min(Int64(Int32.max), Int64((deadlineNs - nowNs) / 1_000_000) + 1))

            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let pollRC = Darwin.poll(&pfd, 1, remainingMs)
            if pollRC == 0 {
                return .timedOut
            }
            if pollRC < 0 {
                let err = errno
                if err == EINTR { continue }
                return .ioError(err)
            }

            let n = buf.withUnsafeMutableBytes { raw -> ssize_t in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.read(fd, base, raw.count)
            }
            if n < 0 {
                let err = errno
                if err == EINTR { continue }
                if err == EAGAIN || err == EWOULDBLOCK { continue }
                return .ioError(err)
            }
            if n == 0 { break }
            if let newlineIdx = buf[0..<n].firstIndex(of: 0x0A) {
                if collected.count + newlineIdx > maxBytes {
                    return .tooLarge
                }
                collected.append(contentsOf: buf[0..<newlineIdx])
                break
            }
            if collected.count + n > maxBytes {
                return .tooLarge
            }
            collected.append(contentsOf: buf[0..<n])
        }
        if collected.last == 0x0D {
            collected.removeLast()
        }
        guard !collected.isEmpty else { return .empty }
        return .frame(collected)
    }

    private static func writeAll(fd: Int32, data: Data) {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    return
                }
                if n == 0 { return }
                written += n
            }
        }
    }

    private static func bindUnixSocket(fd: Int32, path: String) throws {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: addr.sun_path)
        guard bytes.count < capacity else {
            throw NexusDroidError.invalidConfig("Unix socket path exceeds \(capacity - 1) bytes")
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.initializeMemory(as: UInt8.self, repeating: 0)
            for (i, b) in bytes.enumerated() {
                raw[i] = b
            }
        }
        let addrLen = socklen_t(MemoryLayout.offset(of: \sockaddr_un.sun_path)! + bytes.count + 1)
        addr.sun_len = UInt8(min(Int(addrLen), 255))
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, addrLen)
            }
        }
        guard rc == 0 else {
            let err = errno
            throw NexusDroidError.commandFailed(
                command: "interop.bind",
                exitCode: err,
                stderr: String(cString: strerror(err))
            )
        }
    }

    /// Validates that `parentDir` exists (creating with `0700` if absent), is NOT a symlink,
    /// is owned by `geteuid()`, and has strict `0700` permissions.
    public static func prepareSecureParentDirectory(_ parentDir: URL) throws -> URL {
        let fm = FileManager.default
        var st = stat()
        if lstat(parentDir.path, &st) != 0 {
            if errno == ENOENT {
                try fm.createDirectory(
                    at: parentDir,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            } else {
                let err = errno
                throw NexusDroidError.commandFailed(
                    command: "interop.lstat-parent",
                    exitCode: err,
                    stderr: String(cString: strerror(err))
                )
            }
            guard lstat(parentDir.path, &st) == 0 else {
                throw NexusDroidError.verificationFailed("Parent directory disappeared after creation")
            }
        }

        guard (st.st_mode & S_IFMT) != S_IFLNK else {
            throw NexusDroidError.verificationFailed(
                "Refusing symlinked interop parent directory '\(parentDir.path)'"
            )
        }
        guard (st.st_mode & S_IFMT) == S_IFDIR else {
            throw NexusDroidError.verificationFailed(
                "Interop parent path '\(parentDir.path)' is not a directory"
            )
        }
        guard st.st_uid == geteuid() else {
            throw NexusDroidError.verificationFailed(
                "Interop parent directory '\(parentDir.path)' is not owned by current user"
            )
        }
        if (st.st_mode & 0o077) != 0 {
            guard Darwin.chmod(parentDir.path, 0o700) == 0 else {
                let err = errno
                throw NexusDroidError.commandFailed(
                    command: "interop.chmod-parent",
                    exitCode: err,
                    stderr: String(cString: strerror(err))
                )
            }
            guard lstat(parentDir.path, &st) == 0,
                  (st.st_mode & S_IFMT) == S_IFDIR,
                  (st.st_mode & 0o077) == 0 else {
                throw NexusDroidError.verificationFailed(
                    "Interop parent directory '\(parentDir.path)' failed 0700 permission verification"
                )
            }
        }
        return try canonicalDirectoryURL(parentDir)
    }

    private static func canonicalDirectoryURL(_ dir: URL) throws -> URL {
        guard let resolved = Darwin.realpath(dir.path, nil) else {
            return dir.standardizedFileURL
        }
        defer { free(resolved) }
        return URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
    }
}

// MARK: - Lightweight Same-UID UDS Client (Used by CLI & Tests)

public enum PasteInteropUDSClient {
    public enum SendResult: Equatable, Sendable {
        /// Pre-submission unavailability (`ENOENT` / `ECONNREFUSED` before any bytes were sent): safe for CLI direct fallback.
        case unavailable
        /// Server replied with a single-line JSON payload (`<= 64 KiB`).
        case response(Data)
        /// Connection succeeded and bytes were submitted (or peer closed/timed out/exceeded 64 KiB): MUST NOT duplicate-execute!
        case ambiguous(String)
    }

    public static func sendDetailed(
        requestLineData: Data,
        to socketURL: URL,
        connectTimeoutMs: Int = 500,
        readTimeoutMs: Int = 8_000
    ) throws -> SendResult {
        let parentDir = socketURL.deletingLastPathComponent()
        var parentSt = stat()
        guard lstat(parentDir.path, &parentSt) == 0 else { return .unavailable }
        guard (parentSt.st_mode & S_IFMT) == S_IFDIR,
              parentSt.st_uid == geteuid(),
              (parentSt.st_mode & 0o077) == 0 else {
            throw NexusDroidError.verificationFailed("Insecure interop parent directory")
        }

        var sockSt = stat()
        guard lstat(socketURL.path, &sockSt) == 0 else {
            if errno == ENOENT { return .unavailable }
            throw NexusDroidError.commandFailed(command: "interop.client.lstat", exitCode: errno, stderr: String(cString: strerror(errno)))
        }
        guard (sockSt.st_mode & S_IFMT) == S_IFSOCK,
              sockSt.st_uid == geteuid(),
              (sockSt.st_mode & 0o077) == 0 else {
            throw NexusDroidError.verificationFailed("Interop socket failed 0600 S_IFSOCK / UID verification")
        }

        let canonicalParent: String = {
            guard let ptr = Darwin.realpath(parentDir.path, nil) else { return parentDir.path }
            defer { free(ptr) }
            return String(cString: ptr)
        }()
        let connectPath = (canonicalParent as NSString).appendingPathComponent(socketURL.lastPathComponent)

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return .unavailable }
        defer { _ = Darwin.close(fd) }

        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        // R15-P2-07: Exact millisecond-to-timeval conversion (500ms -> 0s + 500_000us, never 1.5s)
        let clampedConnectMs = max(50, connectTimeoutMs)
        var sndTV = timeval(
            tv_sec: clampedConnectMs / 1000,
            tv_usec: __darwin_suseconds_t((clampedConnectMs % 1000) * 1000)
        )
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &sndTV, socklen_t(MemoryLayout<timeval>.size))

        let clampedReadMs = max(100, readTimeoutMs)
        var rcvTV = timeval(
            tv_sec: clampedReadMs / 1000,
            tv_usec: __darwin_suseconds_t((clampedReadMs % 1000) * 1000)
        )
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &rcvTV, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(connectPath.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { return .unavailable }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.initializeMemory(as: UInt8.self, repeating: 0)
            for (i, b) in bytes.enumerated() { raw[i] = b }
        }
        let addrLen = socklen_t(MemoryLayout.offset(of: \sockaddr_un.sun_path)! + bytes.count + 1)
        addr.sun_len = UInt8(min(Int(addrLen), 255))

        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, addrLen)
            }
        }
        if rc != 0 {
            let err = errno
            if err == ENOENT || err == ECONNREFUSED { return .unavailable }
            throw NexusDroidError.commandFailed(command: "interop.client.connect", exitCode: err, stderr: String(cString: strerror(err)))
        }

        var peerUID: uid_t = 0
        var peerGID: gid_t = 0
        guard Darwin.getpeereid(fd, &peerUID, &peerGID) == 0, peerUID == geteuid() else {
            throw NexusDroidError.verificationFailed("Interop server peer UID mismatch")
        }

        var payload = requestLineData
        if payload.last != 0x0A { payload.append(0x0A) }
        var writeFailed = false
        payload.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { writeFailed = true; return }
            var sent = 0
            while sent < raw.count {
                let n = Darwin.write(fd, base.advanced(by: sent), raw.count - sent)
                if n < 0 {
                    if errno == EINTR { continue }
                    writeFailed = true
                    return
                }
                if n == 0 { writeFailed = true; return }
                sent += n
            }
        }
        if writeFailed {
            return .ambiguous("Interop UDS write interrupted after connect")
        }
        _ = Darwin.shutdown(fd, SHUT_WR)

        var response = Data()
        var buf = [UInt8](repeating: 0, count: 8192)
        while true {
            let n = buf.withUnsafeMutableBytes { raw -> ssize_t in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.read(fd, base, raw.count)
            }
            if n < 0 {
                if errno == EINTR { continue }
                return .ambiguous("Interop UDS read failed after submission (\(errno))")
            }
            if n == 0 { break }
            if let nlIdx = buf[0..<n].firstIndex(of: 0x0A) {
                if response.count + nlIdx + 1 > PasteInteropResponse.maxResponseBytes {
                    return .ambiguous("Interop UDS response exceeded 64 KiB limit")
                }
                response.append(contentsOf: buf[0...nlIdx])
                break
            }
            if response.count + n > PasteInteropResponse.maxResponseBytes {
                return .ambiguous("Interop UDS response exceeded 64 KiB limit")
            }
            response.append(contentsOf: buf[0..<n])
        }
        guard !response.isEmpty else {
            return .ambiguous("Interop UDS closed without response after submission")
        }
        return .response(response)
    }

    public static func send(
        requestLineData: Data,
        to socketURL: URL,
        connectTimeoutMs: Int = 500,
        readTimeoutMs: Int = 8_000
    ) throws -> Data? {
        switch try sendDetailed(
            requestLineData: requestLineData,
            to: socketURL,
            connectTimeoutMs: connectTimeoutMs,
            readTimeoutMs: readTimeoutMs
        ) {
        case .response(let data): return data
        case .unavailable, .ambiguous: return nil
        }
    }
}
