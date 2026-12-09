import Foundation

public struct ProcessResult: Sendable, Equatable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String
    public let stdoutData: Data

    public init(exitCode: Int32, stdout: String, stderr: String, stdoutData: Data = Data()) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
        self.stdoutData = stdoutData
    }

    public var succeeded: Bool { exitCode == 0 }
}

public protocol ProcessRunning: Sendable {
    func run(
        executable: String,
        arguments: [String],
        environment: [String: String],
        workingDirectory: URL?,
        stdinData: Data?,
        timeout: TimeInterval
    ) async throws -> ProcessResult
}

public extension ProcessRunning {
    func run(
        executable: String,
        arguments: [String] = [],
        environment: [String: String] = [:],
        workingDirectory: URL? = nil,
        stdin: String? = nil,
        timeout: TimeInterval = 60
    ) async throws -> ProcessResult {
        try await run(
            executable: executable,
            arguments: arguments,
            environment: environment,
            workingDirectory: workingDirectory,
            stdinData: stdin?.data(using: .utf8),
            timeout: timeout
        )
    }
}

public final class SystemProcessRunner: ProcessRunning, @unchecked Sendable {
    public static let shared = SystemProcessRunner()

    public init() {}

    private static func safeCommand(_ executable: String, _ arguments: [String]) -> String {
        SecretRedactor.redact(([executable] + arguments).joined(separator: " "))
    }

    public func run(
        executable: String,
        arguments: [String] = [],
        environment: [String: String] = [:],
        workingDirectory: URL? = nil,
        stdinData: Data? = nil,
        timeout: TimeInterval = 60
    ) async throws -> ProcessResult {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: executable)
                process.arguments = arguments

                var env = ProcessInfo.processInfo.environment
                for (k, v) in environment {
                    env[k] = v
                }
                process.environment = env

                if let workingDirectory {
                    process.currentDirectoryURL = workingDirectory
                }

                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe

                let stdinPipe = Pipe()
                process.standardInput = stdinPipe

                final class DataBox: @unchecked Sendable {
                    private let lock = NSLock()
                    private var value = Data()
                    func set(_ data: Data) { lock.lock(); value = data; lock.unlock() }
                    func get() -> Data { lock.lock(); defer { lock.unlock() }; return value }
                }
                let outBox = DataBox()
                let errBox = DataBox()

                let readGroup = DispatchGroup()
                readGroup.enter()
                DispatchQueue.global(qos: .utility).async {
                    let data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                    outBox.set(data)
                    readGroup.leave()
                }

                readGroup.enter()
                DispatchQueue.global(qos: .utility).async {
                    let data = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                    errBox.set(data)
                    readGroup.leave()
                }

                do {
                    try process.run()
                } catch {
                    do { try stdinPipe.fileHandleForWriting.close() } catch {}
                    continuation.resume(throwing: NexusDroidError.commandFailed(
                        command: Self.safeCommand(executable, arguments),
                        exitCode: -1,
                        stderr: SecretRedactor.redact(error.localizedDescription)
                    ))
                    return
                }

                if let stdinData, !stdinData.isEmpty {
                    stdinPipe.fileHandleForWriting.write(stdinData)
                }
                do { try stdinPipe.fileHandleForWriting.close() } catch {}

                let sem = DispatchSemaphore(value: 0)
                process.terminationHandler = { _ in
                    sem.signal()
                }

                let waitResult = sem.wait(timeout: .now() + timeout)
                if waitResult == .timedOut {
                    process.terminate()
                    _ = sem.wait(timeout: .now() + 2)
                    if process.isRunning {
                        kill(process.processIdentifier, SIGKILL)
                    }
                    let cmdDesc = Self.safeCommand(executable, arguments)
                    continuation.resume(throwing: NexusDroidError.processTimedOut(command: cmdDesc, seconds: timeout))
                    return
                }

                readGroup.wait()
                let finalOut = outBox.get()
                let finalErr = errBox.get()

                let result = ProcessResult(
                    exitCode: process.terminationStatus,
                    stdout: String(decoding: finalOut, as: UTF8.self),
                    stderr: String(decoding: finalErr, as: UTF8.self),
                    stdoutData: finalOut
                )
                continuation.resume(returning: result)
            }
        }
    }

    /// Launches a detached background process (e.g., Android Emulator) and returns its PID immediately.
    @discardableResult
    public func launchDetached(
        executable: String,
        arguments: [String],
        environment: [String: String] = [:],
        workingDirectory: URL? = nil,
        logFileURL: URL? = nil
    ) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments

        var env = ProcessInfo.processInfo.environment
        for (k, v) in environment {
            env[k] = v
        }
        process.environment = env

        if let workingDirectory {
            process.currentDirectoryURL = workingDirectory
        }

        if let logFileURL {
            let fm = FileManager.default
            guard fm.createFile(atPath: logFileURL.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                throw NexusDroidError.commandFailed(command: Self.safeCommand(executable, arguments), exitCode: -1, stderr: "Unable to create process log")
            }
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: logFileURL.path)
            let handle = try FileHandle(forWritingTo: logFileURL)
            try handle.seekToEnd()
            let logPipe = Pipe()
            process.standardOutput = logPipe
            process.standardError = logPipe
            let lineBuffer = RedactingLineBuffer(handle: handle)
            logPipe.fileHandleForReading.readabilityHandler = { reader in
                let chunk = reader.availableData
                if chunk.isEmpty {
                    reader.readabilityHandler = nil
                    lineBuffer.finishAndClose()
                    return
                }
                lineBuffer.append(chunk)
            }
        } else {
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
        }
        process.standardInput = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            throw NexusDroidError.commandFailed(
                command: Self.safeCommand(executable, arguments),
                exitCode: -1,
                stderr: SecretRedactor.redact(error.localizedDescription)
            )
        }
        return process.processIdentifier
    }
}

/// Thread-safe line-buffered redactor for streaming detached process stdout/stderr pipes (R8-P1-05).
/// Prevents secrets split across arbitrary OS pipe read chunks from escaping `SecretRedactor.redact`.
private final class RedactingLineBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private let handle: FileHandle
    private var buffer = Data()
    private var closed = false
    private static let maxBufferedLineBytes = 64 * 1024

    init(handle: FileHandle) {
        self.handle = handle
    }

    func append(_ chunk: Data) {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        buffer.append(chunk)
        flushCompleteLinesLocked()
    }

    func finishAndClose() {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        flushCompleteLinesLocked()
        if !buffer.isEmpty {
            writeRedactedLocked(buffer)
            buffer.removeAll(keepingCapacity: false)
        }
        try? handle.close()
        closed = true
    }

    private func flushCompleteLinesLocked() {
        while let nl = buffer.firstIndex(of: 0x0A) {
            let lineEnd = buffer.index(after: nl)
            let lineData = buffer[..<lineEnd]
            writeRedactedLocked(lineData)
            buffer.removeSubrange(..<lineEnd)
        }
        if buffer.count >= Self.maxBufferedLineBytes {
            writeRedactedLocked(buffer)
            buffer.removeAll(keepingCapacity: true)
        }
    }

    private func writeRedactedLocked<D: DataProtocol>(_ data: D) {
        let text = String(decoding: data, as: UTF8.self)
        let redacted = SecretRedactor.redact(text)
        if let safeData = redacted.data(using: .utf8) {
            try? handle.write(contentsOf: safeData)
        }
    }
}
