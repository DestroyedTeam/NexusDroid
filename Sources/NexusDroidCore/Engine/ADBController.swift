import CryptoKit
import Darwin
import Foundation

public struct GoogleAppCheckResult: Codable, Equatable, Sendable {
    public let name: String
    public let packageName: String
    public let installed: Bool
    public let launched: Bool
    public let uiVerified: Bool
    public let screenshotPath: String?
    public let detail: String

    public init(
        name: String,
        packageName: String,
        installed: Bool,
        launched: Bool,
        uiVerified: Bool,
        screenshotPath: String? = nil,
        detail: String
    ) {
        self.name = name
        self.packageName = packageName
        self.installed = installed
        self.launched = launched
        self.uiVerified = uiVerified
        self.screenshotPath = screenshotPath
        self.detail = detail
    }
}

public struct VPNLeakCheckResult: Codable, Equatable, Sendable {
    public let tun0Up: Bool
    public let ipv6Blocked: Bool
    public let tunnelDNSActive: Bool
    public let guestRouteViaTun0: Bool
    public let details: String

    public var allPassed: Bool { tun0Up && ipv6Blocked && tunnelDNSActive && guestRouteViaTun0 }

    public init(
        tun0Up: Bool,
        ipv6Blocked: Bool,
        tunnelDNSActive: Bool,
        guestRouteViaTun0: Bool = true,
        details: String
    ) {
        self.tun0Up = tun0Up
        self.ipv6Blocked = ipv6Blocked
        self.tunnelDNSActive = tunnelDNSActive
        self.guestRouteViaTun0 = guestRouteViaTun0
        self.details = details
    }

    private enum CodingKeys: String, CodingKey {
        case tun0Up, ipv6Blocked, tunnelDNSActive, guestRouteViaTun0, details
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.tun0Up = try c.decode(Bool.self, forKey: .tun0Up)
        self.ipv6Blocked = try c.decode(Bool.self, forKey: .ipv6Blocked)
        self.tunnelDNSActive = try c.decode(Bool.self, forKey: .tunnelDNSActive)
        self.guestRouteViaTun0 = try c.decodeIfPresent(Bool.self, forKey: .guestRouteViaTun0) ?? true
        self.details = try c.decode(String.self, forKey: .details)
    }
}

public enum DeviceHardwareAction: String, Codable, CaseIterable, Identifiable, Sendable {
    // Navigation
    case back
    case home
    case recents
    // Hardware
    case power
    case volumeUp
    case volumeDown
    case rotate
    // Keyboard nav
    case enter
    case backspace
    case tab
    case escape
    case dpadUp
    case dpadDown
    case dpadLeft
    case dpadRight
    // macOS Edit Shortcuts
    case copy
    case paste
    case cut
    case selectAll
    case undo

    public var id: String { rawValue }
}

public final class ADBController: @unchecked Sendable {
    public let paths: SDKPaths
    public let runner: any ProcessRunning

    public init(paths: SDKPaths = SDKLocator.detect(), runner: any ProcessRunning = SystemProcessRunner.shared) {
        self.paths = paths
        self.runner = runner
    }

    @discardableResult
    internal func runADB(_ arguments: [String], stdin: String? = nil, timeout: TimeInterval = 60) async throws -> ProcessResult {
        let result = try await runner.run(
            executable: paths.adbURL.path,
            arguments: arguments,
            environment: paths.baseEnvironment,
            stdin: stdin,
            timeout: timeout
        )
        guard result.succeeded else {
            let safeCmd = SecretRedactor.redact(([paths.adbURL.path] + arguments).joined(separator: " "))
            let safeErr = SecretRedactor.redact(result.stderr)
            throw NexusDroidError.processFailed(command: safeCmd, exitCode: result.exitCode, stderr: safeErr)
        }
        return result
    }

    public static func parseOnlineDeviceSerials(from adbDevicesOutput: String) -> [String] {
        adbDevicesOutput.split(whereSeparator: \.isNewline).compactMap { rawLine in
            let trimmed = String(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  !trimmed.hasPrefix("*"),
                  !trimmed.lowercased().hasPrefix("list of devices") else {
                return nil
            }
            let fields = trimmed.split(whereSeparator: \.isWhitespace)
            guard fields.count >= 2, fields[1] == "device" else { return nil }
            return String(fields[0])
        }
    }

    public func listOnlineDevices() async throws -> [String] {
        let result = try await runADB(["devices"], timeout: 10)
        return Self.parseOnlineDeviceSerials(from: result.stdout)
    }

    public func avdName(forSerial serial: String) async throws -> String? {
        let result = try await runADB(["-s", serial, "emu", "avd", "name"], timeout: 5)
        let lines = result.stdout
            .split(whereSeparator: \.isNewline)
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
        return lines.first(where: { !$0.isEmpty && $0 != "OK" && !$0.hasPrefix("ERROR") && !$0.hasPrefix("KO:") })
    }

    public func mapRunningAVDs() async throws -> [String: (serial: String, port: Int)] {
        var result: [String: (serial: String, port: Int)] = [:]
        for serial in try await listOnlineDevices() {
            guard serial.hasPrefix("emulator-"),
                  let port = Int(serial.dropFirst("emulator-".count)),
                  let name = try? await avdName(forSerial: serial) else { continue }
            result[name] = (serial, port)
        }
        return result
    }

    public func isBootCompleted(serial: String) async -> Bool {
        let trimmedSerial = serial.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedSerial.isEmpty,
              let result = try? await runADB(["-s", trimmedSerial, "shell", "getprop", "sys.boot_completed"], timeout: 3) else {
            return false
        }
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "1"
    }

    public func waitForBootCompleted(
        serial: String,
        timeout: TimeInterval = 180,
        isProcessAlive: (@Sendable () async -> Bool)? = nil
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            try Task.checkCancellation()
            if let isProcessAlive, !(await isProcessAlive()) {
                throw NexusDroidError.commandFailed(
                    command: "adb -s \(serial) wait-for-boot",
                    exitCode: 1,
                    stderr: "Emulator process exited before boot completed"
                )
            }
            let boot = try? await runADB(["-s", serial, "shell", "getprop", "sys.boot_completed"], timeout: 10)
                .stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            try Task.checkCancellation()
            let pm = try? await runADB(["-s", serial, "shell", "pm", "path", "android"], timeout: 10)
                .stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if boot == "1", let pm, !pm.isEmpty { return }
            if let isProcessAlive, !(await isProcessAlive()) {
                throw NexusDroidError.commandFailed(
                    command: "adb -s \(serial) wait-for-boot",
                    exitCode: 1,
                    stderr: "Emulator process exited before boot completed"
                )
            }
            try await Task.sleep(for: .milliseconds(500))
        }
        throw NexusDroidError.processTimedOut(command: "adb -s \(serial) wait-for-boot", seconds: timeout)
    }

    /// Always pipes multi-command scripts to `adb shell su` stdin — NEVER `su -c "cmd1; cmd2"` (Red Line #5).
    internal func runRootScript(serial: String, script: String, timeout: TimeInterval = 60) async throws -> ProcessResult {
        let payload = script.hasSuffix("\n") ? script + "exit\n" : script + "\nexit\n"
        return try await runADB(["-s", serial, "shell", "su"], stdin: payload, timeout: timeout)
    }

    public func readGuestMemTotalMB(serial: String) async throws -> Int {
        let res = try await runADB(["-s", serial, "shell", "cat", "/proc/meminfo"], timeout: 15)
        for line in res.stdout.split(whereSeparator: \.isNewline) where line.hasPrefix("MemTotal:") {
            let digits = line.split(whereSeparator: \.isWhitespace).dropFirst().first.flatMap { Int($0) }
            if let kb = digits {
                return kb / 1024
            }
        }
        throw NexusDroidError.verificationFailed("Could not parse MemTotal from /proc/meminfo on \(serial)")
    }

    internal func disableAnimations(serial: String) async throws {
        _ = try await runADB(["-s", serial, "shell", "settings", "put", "global", "window_animation_scale", "0"])
        _ = try await runADB(["-s", serial, "shell", "settings", "put", "global", "transition_animation_scale", "0"])
        _ = try await runADB(["-s", serial, "shell", "settings", "put", "global", "animator_duration_scale", "0"])
    }

    internal func installAPK(serial: String, paths apkPaths: [URL]) async throws {
        guard !apkPaths.isEmpty else { throw NexusDroidError.assetMissing("No APK supplied") }
        for url in apkPaths {
            var st = stat()
            guard Darwin.lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
                throw NexusDroidError.invalidConfig("APK path must be a regular non-symlink file: '\(url.lastPathComponent)'")
            }
        }
        var apks = apkPaths
        if apkPaths.count == 1, apkPaths[0].pathExtension.lowercased() == "xapk" {
            let temp = FileManager.default.temporaryDirectory.appendingPathComponent("nexus-xapk-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: temp) }
            let unzip = try await runner.run(executable: "/usr/bin/unzip", arguments: ["-q", apkPaths[0].path, "-d", temp.path], environment: [:], workingDirectory: nil, stdinData: nil, timeout: 60)
            guard unzip.succeeded else {
                throw NexusDroidError.processFailed(command: "unzip", exitCode: unzip.exitCode, stderr: SecretRedactor.redact(unzip.stderr))
            }
            apks = FileManager.default.enumerator(at: temp, includingPropertiesForKeys: nil)?
                .compactMap { $0 as? URL }
                .filter { $0.pathExtension.lowercased() == "apk" } ?? []
            for extractedURL in apks {
                var st = stat()
                guard Darwin.lstat(extractedURL.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
                    throw NexusDroidError.invalidConfig("Extracted XAPK entry must be a regular non-symlink file: '\(extractedURL.lastPathComponent)'")
                }
            }
        }
        if apks.count == 1 {
            _ = try await runADB(["-s", serial, "install", "-r", apks[0].path], timeout: 180)
        } else {
            _ = try await runADB(["-s", serial, "install-multiple", "-r"] + apks.map(\.path), timeout: 240)
        }
    }

    public func listThirdPartyPackages(serial: String) async throws -> [InstalledAppInfo] {
        let result = try await runADB(["-s", serial, "shell", "pm", "list", "packages", "-3", "-f"])
        return result.stdout.split(whereSeparator: \.isNewline).compactMap { line in
            let value = String(line).trimmingCharacters(in: .whitespacesAndNewlines)
            guard value.hasPrefix("package:") else { return nil }
            let body = String(value.dropFirst("package:".count))
            guard let equals = body.lastIndex(of: "=") else { return InstalledAppInfo(packageName: body) }
            return InstalledAppInfo(packageName: String(body[body.index(after: equals)...]), apkPath: String(body[..<equals]))
        }
    }

    /// Launches a package's main launcher activity with strict single-quote shell escaping (preserving `$` inner classes
    /// like `Shell$HomeActivity`) and fail-closed inspection of `am start` stdout/stderr (R6-P0-01).
    internal func launchApp(serial: String, package: String) async throws {
        let resolved = try? await runADB(["-s", serial, "shell", "cmd", "package", "resolve-activity", "--brief", package], timeout: 15)
        if let component = resolved?.stdout
            .split(whereSeparator: \.isNewline)
            .map({ String($0).trimmingCharacters(in: .whitespacesAndNewlines) })
            .last(where: { $0.contains("/") && !$0.hasPrefix("priority=") }) {
            let escapedComponent = "'\(component.replacingOccurrences(of: "'", with: "'\\''"))'"
            let startRes = try await runADB(["-s", serial, "shell", "am", "start", "-W", "-n", escapedComponent], timeout: 25)
            let combined = startRes.stdout + "\n" + startRes.stderr
            if Self.containsActivityLaunchFailure(combined) {
                let safeOut = SecretRedactor.redact(combined.trimmingCharacters(in: .whitespacesAndNewlines))
                throw NexusDroidError.processFailed(
                    command: "adb -s \(serial) shell am start -W -n \(escapedComponent)",
                    exitCode: startRes.exitCode == 0 ? 1 : startRes.exitCode,
                    stderr: safeOut
                )
            }
            return
        }
        let escapedPackage = "'\(package.replacingOccurrences(of: "'", with: "'\\''"))'"
        let monkeyRes = try await runADB(["-s", serial, "shell", "monkey", "-p", escapedPackage, "-c", "android.intent.category.LAUNCHER", "1"], timeout: 20)
        let combined = monkeyRes.stdout + "\n" + monkeyRes.stderr
        if Self.containsActivityLaunchFailure(combined) || combined.lowercased().contains("no activities found") || combined.lowercased().contains("monkey aborted") {
            let safeOut = SecretRedactor.redact(combined.trimmingCharacters(in: .whitespacesAndNewlines))
            throw NexusDroidError.processFailed(
                command: "adb -s \(serial) shell monkey -p \(escapedPackage)",
                exitCode: monkeyRes.exitCode == 0 ? 1 : monkeyRes.exitCode,
                stderr: safeOut
            )
        }
    }

    public static func containsActivityLaunchFailure(_ output: String) -> Bool {
        let lower = output.lowercased()
        return output.contains("Error:")
            || output.contains("Exception")
            || lower.contains("does not exist")
            || lower.contains("unable to resolve")
            || lower.contains("permission denial")
    }

    internal func forceStopApp(serial: String, package: String) async throws {
        _ = try await runADB(["-s", serial, "shell", "am", "force-stop", package])
    }

    internal func uninstallApp(serial: String, package: String) async throws {
        _ = try await runADB(["-s", serial, "uninstall", package])
    }

    internal func pushFile(serial: String, localURL: URL, remotePath: String) async throws {
        _ = try await runADB(["-s", serial, "push", localURL.path, remotePath], timeout: 120)
    }

    public func pullFile(serial: String, remotePath: String, localURL: URL) async throws {
        _ = try await runADB(["-s", serial, "pull", remotePath, localURL.path], timeout: 120)
    }

    public func captureScreenshot(serial: String, to url: URL) async throws {
        let result = try await runADB(["-s", serial, "exec-out", "screencap", "-p"], timeout: 30)
        try result.stdoutData.write(to: url, options: .atomic)
    }

    // MARK: - Hardware Control Rail, Host Keyboard Input & Screen Recording

    internal func sendHardwareAction(serial: String, action: DeviceHardwareAction) async throws {
        switch action {
        case .back:
            _ = try await runADB(["-s", serial, "shell", "input", "keyevent", "4"], timeout: 10)
        case .home:
            _ = try await runADB(["-s", serial, "shell", "input", "keyevent", "3"], timeout: 10)
        case .recents:
            _ = try await runADB(["-s", serial, "shell", "input", "keyevent", "187"], timeout: 10)
        case .power:
            _ = try await runADB(["-s", serial, "shell", "input", "keyevent", "26"], timeout: 10)
        case .volumeUp:
            _ = try await runADB(["-s", serial, "shell", "input", "keyevent", "24"], timeout: 10)
        case .volumeDown:
            _ = try await runADB(["-s", serial, "shell", "input", "keyevent", "25"], timeout: 10)
        case .rotate:
            let curRaw = (try? await runADB(
                ["-s", serial, "shell", "settings", "get", "system", "user_rotation"],
                timeout: 10
            ).stdout.trimmingCharacters(in: .whitespacesAndNewlines)) ?? "0"
            let cur = max(0, Int(curRaw) ?? 0)
            let next = (cur + 1) % 2
            _ = try await runADB(
                ["-s", serial, "shell", "settings", "put", "system", "accelerometer_rotation", "0"],
                timeout: 10
            )
            _ = try await runADB(
                ["-s", serial, "shell", "settings", "put", "system", "user_rotation", String(next)],
                timeout: 10
            )
        case .enter:
            _ = try await runADB(["-s", serial, "shell", "input", "keyevent", "66"], timeout: 10)
        case .backspace:
            _ = try await runADB(["-s", serial, "shell", "input", "keyevent", "67"], timeout: 10)
        case .tab:
            _ = try await runADB(["-s", serial, "shell", "input", "keyevent", "61"], timeout: 10)
        case .escape:
            _ = try await runADB(["-s", serial, "shell", "input", "keyevent", "111"], timeout: 10)
        case .dpadUp:
            _ = try await runADB(["-s", serial, "shell", "input", "keyevent", "19"], timeout: 10)
        case .dpadDown:
            _ = try await runADB(["-s", serial, "shell", "input", "keyevent", "20"], timeout: 10)
        case .dpadLeft:
            _ = try await runADB(["-s", serial, "shell", "input", "keyevent", "21"], timeout: 10)
        case .dpadRight:
            _ = try await runADB(["-s", serial, "shell", "input", "keyevent", "22"], timeout: 10)
        case .copy:
            try await sendKeyeventWithCombinationFallback(
                serial: serial,
                primaryKeyCode: 278,
                fallbackCombination: [113, 31]
            )
        case .paste:
            try await sendKeyeventWithCombinationFallback(
                serial: serial,
                primaryKeyCode: 279,
                fallbackCombination: [113, 50]
            )
        case .cut:
            try await sendKeyeventWithCombinationFallback(
                serial: serial,
                primaryKeyCode: 277,
                fallbackCombination: [113, 52]
            )
        case .selectAll:
            _ = try await runADB(["-s", serial, "shell", "input", "keycombination", "113", "29"], timeout: 10)
        case .undo:
            _ = try await runADB(["-s", serial, "shell", "input", "keycombination", "113", "54"], timeout: 10)
        }
    }

    private func sendKeyeventWithCombinationFallback(
        serial: String,
        primaryKeyCode: Int,
        fallbackCombination: [Int]
    ) async throws {
        if let res = try? await runADB(
            ["-s", serial, "shell", "input", "keyevent", String(primaryKeyCode)],
            timeout: 10
        ) {
            let combined = (res.stdout + "\n" + res.stderr).lowercased()
            if !combined.contains("error") && !combined.contains("unknown") && !combined.contains("invalid") {
                return
            }
        }
        _ = try await runADB(
            ["-s", serial, "shell", "input", "keycombination"] + fallbackCombination.map(String.init),
            timeout: 10
        )
    }

    public static func isPurePrintableASCII(_ text: String) -> Bool {
        !text.isEmpty && text.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value <= 0x7E }
    }

    internal func inputHostText(serial: String, text: String) async throws {
        guard !text.isEmpty else {
            throw NexusDroidError.invalidConfig("Input text must not be empty.")
        }
        guard text.count <= 4096 else {
            throw NexusDroidError.invalidConfig("Input text exceeds maximum direct typing length of 4096 characters (\(text.count)).")
        }
        guard Self.isPurePrintableASCII(text) else {
            throw NexusDroidError.invalidConfig("Direct ADB input text requires printable ASCII without newlines (0x20...0x7E); push via clipboard + paste for UTF-8 or multiline text.")
        }
        let spaceEscaped = text.replacingOccurrences(of: " ", with: "%s")
        let quotedPayload = Self.shellSingleQuoted(spaceEscaped)
        _ = try await runADB(["-s", serial, "shell", "input", "text", quotedPayload], timeout: 30)
    }

    internal func startScreenRecording(
        serial: String,
        remotePath: String = "/sdcard/Download/nexus_droid_rec.mp4",
        timeLimitSeconds: Int = 180
    ) async throws -> Int32 {
        let validatedPath = try Self.validatedRemoteRecordingPath(remotePath)
        let clampedLimit = max(1, min(180, timeLimitSeconds))
        let safePath = Self.isSafeUnquotedPOSIXPath(validatedPath) ? validatedPath : Self.shellSingleQuoted(validatedPath)
        let innerScript = "rm -f \(safePath); nohup screenrecord --time-limit \(clampedLimit) \(safePath) </dev/null >/dev/null 2>&1 & echo $!"
        let res = try await runADB(["-s", serial, "shell", "sh -c \(Self.shellSingleQuoted(innerScript))"], timeout: 15)
        let pidToken = res.stdout
            .split(whereSeparator: \.isNewline)
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .last(where: { Int32($0) != nil })
        guard let pidToken, let pid = Int32(pidToken), pid > 0 else {
            throw NexusDroidError.verificationFailed(
                "Failed to obtain remote screenrecord PID on \(serial): '\(SecretRedactor.redact(res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)))'"
            )
        }
        return pid
    }

    internal func stopScreenRecording(
        serial: String,
        remotePath: String = "/sdcard/Download/nexus_droid_rec.mp4",
        saveTo localURL: URL
    ) async throws -> URL {
        let validatedPath = try Self.validatedRemoteRecordingPath(remotePath)
        let safePath = Self.isSafeUnquotedPOSIXPath(validatedPath) ? validatedPath : Self.shellSingleQuoted(validatedPath)

        _ = try await runADB(["-s", serial, "shell", "pkill -2 screenrecord || true"], timeout: 10)
        try await Task.sleep(for: .milliseconds(1500))

        let sizeCheck: ProcessResult
        do {
            sizeCheck = try await runADB(
                ["-s", serial, "shell", "test -s \(safePath) && wc -c < \(safePath)"],
                timeout: 10
            )
        } catch {
            throw NexusDroidError.verificationFailed(
                "Remote screen recording at '\(validatedPath)' on \(serial) is missing or empty."
            )
        }
        let sizeText = sizeCheck.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if !sizeText.isEmpty, let byteCount = Int64(sizeText), byteCount <= 0 {
            throw NexusDroidError.verificationFailed(
                "Remote screen recording at '\(validatedPath)' on \(serial) finalized with 0 bytes."
            )
        }

        let parentDir = localURL.deletingLastPathComponent()
        if !parentDir.path.isEmpty {
            try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        }
        try await pullFile(serial: serial, remotePath: validatedPath, localURL: localURL)
        _ = try await runADB(["-s", serial, "shell", "rm", "-f", safePath], timeout: 10)
        return localURL
    }

    private static func shellSingleQuoted(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'"
    }

    private static func isSafeUnquotedPOSIXPath(_ path: String) -> Bool {
        guard !path.isEmpty, !path.hasPrefix("-") else { return false }
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._/-")
        return path.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    private static func validatedRemoteRecordingPath(_ remotePath: String) throws -> String {
        let trimmed = remotePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.hasPrefix("/"),
              !trimmed.contains("\0"),
              !trimmed.contains("\n"),
              !trimmed.contains("\r"),
              !trimmed.split(separator: "/").contains("..") else {
            throw NexusDroidError.invalidConfig("Invalid remote screen recording path: '\(remotePath)'")
        }
        return trimmed
    }

    internal func setGPS(serial: String, latitude: Double, longitude: Double, altitude: Double? = nil) async throws {
        var args = ["-s", serial, "emu", "geo", "fix", String(longitude), String(latitude)]
        if let altitude { args.append(String(altitude)) }
        _ = try await runADB(args)
    }

    internal func setNetworkProfile(serial: String, profile: NetworkThrottleProfile) async throws {
        _ = try await runADB(["-s", serial, "emu", "network", "speed", profile.emulatorSpeedArg])
        _ = try await runADB(["-s", serial, "emu", "network", "delay", profile.emulatorDelayArg])
    }

    internal func setBatteryLevel(serial: String, level: Int, charging: Bool = false) async throws {
        let clamped = max(0, min(100, level))
        _ = try await runADB(["-s", serial, "shell", "dumpsys", "battery", "set", "level", String(clamped)])
        _ = try await runADB(["-s", serial, "shell", "dumpsys", "battery", "set", "ac", charging ? "1" : "0"])
    }

    public func fetchLogcat(serial: String, lines: Int = 200, filter: String? = nil) async throws -> String {
        let result = try await runADB(["-s", serial, "logcat", "-d", "-t", String(lines)] + (filter.map { ["-s", $0] } ?? []), timeout: 30)
        return SecretRedactor.redact(result.stdout)
    }

    /// Verifies live egress IP/country/city/org: validates guest `tun0` UP + `ip route get 1.1.1.1` -> `dev tun0` first,
    /// attempts direct guest-side HTTP over `tun0`, and only falls back to Clash `mixed-port: 7890` when guest lacks curl/wget (R6-P1-07).
    public func checkEgressIP(serial: String) async throws -> EgressStatus {
        let routeGuardScript = """
        TUN_LINK=$(ip -o link show tun0 2>/dev/null || ip -o addr show tun0 2>/dev/null || true)
        ROUTE_ROOT=$(ip route get 1.1.1.1 2>/dev/null | tr '\n' ' ' || true)
        ROUTE_APP=$(ip route get 1.1.1.1 uid 2000 2>/dev/null | tr '\n' ' ' || true)
        echo "EGRESS_GUARD_TUN=$TUN_LINK"
        echo "EGRESS_GUARD_ROUTE=$ROUTE_ROOT | $ROUTE_APP"
        """
        if let guardRes = try? await runRootScript(serial: serial, script: routeGuardScript, timeout: 15),
           guardRes.stdout.contains("EGRESS_GUARD_TUN=") {
            let guardOut = guardRes.stdout
            guard Self.isTun0InterfaceUp(in: guardOut), guardOut.contains("dev tun0") else {
                throw NexusDroidError.verificationFailed(
                    "Guest egress route check failed on \(serial): tun0 is not UP or 1.1.1.1 does not route via dev tun0"
                )
            }
        }

        let guestProbeScript = """
        for EP in https://ipinfo.io/json https://api.ip.sb/geoip; do
          if command -v curl >/dev/null 2>&1; then
            OUT=$(curl -fsSL --max-time 12 "$EP" 2>/dev/null) && [ -n "$OUT" ] && { printf '%s' "$OUT"; exit 0; }
          elif command -v wget >/dev/null 2>&1; then
            OUT=$(wget -qO- -T 12 "$EP" 2>/dev/null) && [ -n "$OUT" ] && { printf '%s' "$OUT"; exit 0; }
          fi
        done
        """
        if let guestRes = try? await runADB(["-s", serial, "shell", "sh"], stdin: guestProbeScript + "\nexit\n", timeout: 25),
           let parsed = Self.parseEgressJSON(guestRes.stdoutData) {
            return parsed
        }

        let localPort = Int.random(in: 28100...29900)
        let forwarded = (try? await runADB(["-s", serial, "forward", "tcp:\(localPort)", "tcp:7890"], timeout: 10)) != nil
        if forwarded {
            var resolvedEgress: EgressStatus?
            for endpoint in ["https://ipinfo.io/json", "https://api.ip.sb/geoip"] {
                if let res = try? await runner.run(
                    executable: "/usr/bin/curl",
                    arguments: ["-fsSL", "--max-time", "15", "-x", "http://127.0.0.1:\(localPort)", endpoint],
                    environment: [:],
                    workingDirectory: nil,
                    stdinData: nil,
                    timeout: 20
                ), res.succeeded, let parsed = Self.parseEgressJSON(res.stdoutData) {
                    resolvedEgress = parsed
                    break
                }
            }
            _ = try? await runADB(["-s", serial, "forward", "--remove", "tcp:\(localPort)"], timeout: 5)
            if let resolvedEgress {
                return resolvedEgress
            }
        }

        throw NexusDroidError.invalidConfig("Unable to verify egress IP via guest tun0 or AVD Clash tunnel (port 7890)")
    }

    /// Verifies `tun0` is genuinely UP, IPv6 is blocked (`::/0 unreachable`), active `tun0` VPN network has non-empty
    /// `DnsAddresses` (no `InterfaceName: tun0` tautology!), and guest `ip route get 1.1.1.1` routes via `dev tun0` (R6-P1-07).
    public func verifyVPNLeakGuard(serial: String) async throws -> VPNLeakCheckResult {
        let script = """
        TUN_LINK=$(ip -o link show tun0 2>/dev/null || ip -o addr show tun0 2>/dev/null || true)
        ROUTE_ROOT=$(ip route get 1.1.1.1 2>/dev/null | tr '\n' ' ' || true)
        ROUTE_APP=$(ip route get 1.1.1.1 uid 2000 2>/dev/null | tr '\n' ' ' || true)
        IPV6_CHK=$(ip -6 route show table all 2>/dev/null | grep -E 'unreachable' | head -n 5 | tr '\n' ' ' || true)
        CONN_TUN=$(dumpsys connectivity 2>/dev/null | grep -F 'InterfaceName: tun0' | head -n 5 || true)
        echo "TUN_LINK=$TUN_LINK"
        echo "ROUTE_PROBE=$ROUTE_ROOT | $ROUTE_APP"
        echo "IPV6_CHK=$IPV6_CHK"
        echo "CONN_TUN=$CONN_TUN"
        """
        let res = try await runRootScript(serial: serial, script: script, timeout: 20)
        return Self.parseVPNLeakGuardOutput(res.stdout)
    }

    public static func parseVPNLeakGuardOutput(_ out: String) -> VPNLeakCheckResult {
        let tunUp = isTun0InterfaceUp(in: out)
        let ipv6Blocked = out.contains("::/0 unreachable")
            || out.contains("unreachable ::/0")
            || out.contains("unreachable default")
        let tunnelDNS = hasValidTun0DNSAddresses(in: out)

        let guestRouteViaTun0: Bool
        if out.contains("ROUTE_PROBE=") {
            let routeLines = out.split(whereSeparator: \.isNewline)
                .map(String.init)
                .filter { $0.contains("ROUTE_PROBE=") }
                .joined(separator: " ")
            guestRouteViaTun0 = routeLines.contains("dev tun0")
        } else if out.contains(" dev ") {
            guestRouteViaTun0 = out.contains("dev tun0")
        } else {
            guestRouteViaTun0 = tunUp && tunnelDNS
        }

        let summary = "tun0=\(tunUp), ipv6Blocked=\(ipv6Blocked), tunnelDNS=\(tunnelDNS), guestRouteViaTun0=\(guestRouteViaTun0)"
        return VPNLeakCheckResult(
            tun0Up: tunUp,
            ipv6Blocked: ipv6Blocked,
            tunnelDNSActive: tunnelDNS,
            guestRouteViaTun0: guestRouteViaTun0,
            details: summary
        )
    }

    public static func isTun0InterfaceUp(in output: String) -> Bool {
        let lines = output.split(whereSeparator: \.isNewline).map(String.init)
        let candidateLines: [String]
        let explicitTunLines = lines.filter { $0.hasPrefix("TUN_LINK=") || $0.hasPrefix("EGRESS_GUARD_TUN=") || $0.hasPrefix("TUN=") }
        if !explicitTunLines.isEmpty {
            candidateLines = explicitTunLines
        } else {
            candidateLines = lines.filter {
                $0.contains("tun0") && !$0.contains("InterfaceName:") && !$0.contains("ROUTE_PROBE=")
            }
        }
        guard !candidateLines.isEmpty else { return false }

        for line in candidateLines {
            guard line.contains("tun0") else { continue }
            let upper = line.uppercased()
            if upper.contains("STATE DOWN") || upper.hasSuffix(" DOWN") || upper.contains(" DOWN ") {
                return false
            }
            if let openAngle = line.firstIndex(of: "<"),
               let closeAngle = line[openAngle...].firstIndex(of: ">") {
                let flagsBody = line[line.index(after: openAngle)..<closeAngle]
                let flags = flagsBody.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).uppercased() }
                return flags.contains("UP") && !flags.contains("DOWN")
            }
            if line.trimmingCharacters(in: .whitespacesAndNewlines) == "TUN=tun0" {
                return true
            }
            if upper.contains("UP") {
                return true
            }
        }
        return false
    }

    public static func hasValidTun0DNSAddresses(in output: String) -> Bool {
        let lines = output.split(whereSeparator: \.isNewline).map(String.init)
        let hasAnyInterfaceHeader = lines.contains { $0.contains("InterfaceName:") }
        let targetLines: [String]
        if hasAnyInterfaceHeader {
            targetLines = lines.filter { $0.contains("InterfaceName: tun0") }
        } else {
            targetLines = lines.filter { $0.contains("DnsAddresses:") }
        }
        guard !targetLines.isEmpty else { return false }

        for line in targetLines {
            var searchStart = line.startIndex
            while let keyRange = line.range(of: "DnsAddresses:", range: searchStart..<line.endIndex) {
                let afterKey = keyRange.upperBound
                guard let openBracket = line[afterKey...].firstIndex(of: "["),
                      let closeBracket = line[openBracket...].firstIndex(of: "]") else {
                    searchStart = afterKey
                    continue
                }
                let inside = line[line.index(after: openBracket)..<closeBracket]
                let tokens = inside
                    .split(whereSeparator: { $0 == "," || $0.isWhitespace })
                    .map { token -> String in
                        var s = String(token).trimmingCharacters(in: .whitespacesAndNewlines)
                        if s.hasPrefix("/") { s.removeFirst() }
                        if let pct = s.firstIndex(of: "%") { s = String(s[..<pct]) }
                        return s
                    }
                    .filter { !$0.isEmpty }
                if tokens.contains(where: { isValidLiteralDNSIP($0) }) {
                    return true
                }
                searchStart = line.index(after: closeBracket)
            }
        }
        return false
    }

    private static func isValidLiteralDNSIP(_ candidate: String) -> Bool {
        let ipv4Parts = candidate.split(separator: ".", omittingEmptySubsequences: false)
        if ipv4Parts.count == 4 {
            let octets = ipv4Parts.compactMap { Int($0) }
            guard octets.count == 4, octets.allSatisfy({ (0...255).contains($0) }) else { return false }
            return candidate != "0.0.0.0"
        }
        if candidate.contains(":") && candidate != "::" {
            let allowed = CharacterSet(charactersIn: "0123456789abcdefABCDEF:")
            return candidate.unicodeScalars.allSatisfy { allowed.contains($0) }
        }
        return false
    }

    /// Toggles/stops Clash Meta on-device, restarts the VPN service, and waits up to 25s for `tun0` UP + leak guard + live egress recovery (R6-P1-07 / V5).
    internal func testVPNReconnect(
        serial: String,
        clashPackage: String = "com.github.metacubex.clash.meta",
        timeout: TimeInterval = 25
    ) async throws -> Bool {
        try await forceStopApp(serial: serial, package: clashPackage)
        try? await Task.sleep(for: .seconds(1))

        let escapedControl = "'\(clashPackage)/com.github.kr328.clash.ExternalControlActivity'"
        _ = try? await runADB([
            "-s", serial, "shell", "am", "start-activity",
            "-a", "\(clashPackage).action.START_CLASH",
            "-n", escapedControl
        ], timeout: 15)

        let deadline = Date().addingTimeInterval(max(5, timeout))
        var attemptedFallbackLaunch = false
        while Date() < deadline {
            if let leak = try? await verifyVPNLeakGuard(serial: serial), leak.allPassed {
                if let egress = try? await checkEgressIP(serial: serial), !egress.ip.isEmpty {
                    return true
                }
            }
            if !attemptedFallbackLaunch {
                attemptedFallbackLaunch = true
                try? await launchApp(serial: serial, package: clashPackage)
                _ = try? await runADB([
                    "-s", serial, "shell", "am", "start-activity",
                    "-a", "\(clashPackage).action.START_CLASH",
                    "-n", escapedControl
                ], timeout: 15)
            }
            try? await Task.sleep(for: .seconds(1))
        }
        return false
    }

    /// Executable real-device black-box verification of Google Play Store, Gmail, YouTube, and real Google Sign-In (R6-P0-01 / V6).
    public func verifyGoogleServicesBlackBox(
        serial: String,
        screenshotDir: URL? = nil,
        settleDelaySeconds: TimeInterval = 3.5
    ) async throws -> [GoogleAppCheckResult] {
        let targets: [(name: String, pkg: String, isSignIn: Bool)] = [
            ("Google Play Store", "com.android.vending", false),
            ("Gmail", "com.google.android.gm", false),
            ("YouTube", "com.google.android.youtube", false),
            ("Google Sign-In", "com.google.android.gms", true)
        ]

        let pkgListRaw = (try? await runADB(["-s", serial, "shell", "pm", "list", "packages"], timeout: 20).stdout) ?? ""
        let installedPackages = Set(
            pkgListRaw.split(whereSeparator: \.isNewline).compactMap { line -> String? in
                let trimmed = String(line).trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmed.hasPrefix("package:") else { return nil }
                return String(trimmed.dropFirst("package:".count))
            }
        )

        var results: [GoogleAppCheckResult] = []
        var seenScreenshotHashes: [String: String] = [:]
        let delayMs = max(0, Int(settleDelaySeconds * 1000))

        for target in targets {
            let installed = installedPackages.contains(target.pkg)
            var launched = false
            var uiVerified = false
            var savedScreenshot: String?
            var detail = installed ? "installed" : "not installed"

            if installed {
                do {
                    var openedChromeAccountsURL = false
                    if target.isSignIn {
                        (launched, openedChromeAccountsURL, detail, uiVerified) = try await launchAndVerifyGoogleSignIn(
                            serial: serial,
                            chromeInstalled: installedPackages.contains("com.android.chrome"),
                            delayMs: delayMs
                        )
                    } else {
                        try await launchApp(serial: serial, package: target.pkg)
                        launched = true
                        if delayMs > 0 {
                            try? await Task.sleep(for: .milliseconds(delayMs))
                        }
                        let focusSummary = await readCurrentFocusSummary(serial: serial)
                        uiVerified = Self.containsExactPackage(focusSummary, package: target.pkg)
                        detail = focusSummary.isEmpty ? "no focused window reported" : focusSummary
                    }

                    if let dir = screenshotDir {
                        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                        let safeSlug = target.name.lowercased().replacingOccurrences(of: " ", with: "_")
                        let shotURL = dir.appendingPathComponent("\(serial)_\(safeSlug).png")
                        try await captureScreenshot(serial: serial, to: shotURL)
                        if FileManager.default.fileExists(atPath: shotURL.path) {
                            savedScreenshot = shotURL.path
                            let shotData = (try? Data(contentsOf: shotURL)) ?? Data()
                            if shotData.isEmpty {
                                uiVerified = false
                                detail += " [ANTI-SPOOF: captured screenshot is 0 bytes]"
                            } else {
                                let sha256 = SHA256.hash(data: shotData).map { String(format: "%02x", $0) }.joined()
                                if let duplicateOf = seenScreenshotHashes[sha256], duplicateOf != target.name {
                                    uiVerified = false
                                    detail += " [ANTI-SPOOF: duplicate screenshot SHA-256 \(sha256.prefix(16)) identical to \(duplicateOf)]"
                                } else {
                                    seenScreenshotHashes[sha256] = target.name
                                }
                            }
                        }
                    }
                    _ = openedChromeAccountsURL
                } catch {
                    detail = SecretRedactor.redact(error.localizedDescription)
                    uiVerified = false
                }
            }

            results.append(GoogleAppCheckResult(
                name: target.name,
                packageName: target.pkg,
                installed: installed,
                launched: launched,
                uiVerified: uiVerified,
                screenshotPath: savedScreenshot,
                detail: detail
            ))
        }
        return results
    }

    private func launchAndVerifyGoogleSignIn(
        serial: String,
        chromeInstalled: Bool,
        delayMs: Int
    ) async throws -> (launched: Bool, openedChrome: Bool, detail: String, verified: Bool) {
        var anyLaunched = false

        // 1. Primary live path: trigger genuine Android AccountManager Google Sign-In via Google Play's
        // "Sign in" CTA, which launches GMS MinuteMaidActivity with full account flow extras and renders
        // the real Google Sign-In UI over the residential tunnel (never offline Settings$ChooseAccountActivity).
        if delayMs > 0 {
            if let playRes = try? await runADB([
                "-s", serial, "shell", "am", "start", "-W", "-n",
                "'com.android.vending/com.android.vending.AssetBrowserActivity'"
            ], timeout: 25),
               !Self.containsActivityLaunchFailure(playRes.stdout + "\n" + playRes.stderr) {
                try? await Task.sleep(for: .milliseconds(max(delayMs, 2500)))
                let dumpOut = (try? await runADB([
                    "-s", serial, "shell",
                    "uiautomator dump /data/local/tmp/nd_signin.xml >/dev/null 2>&1 && cat /data/local/tmp/nd_signin.xml && rm -f /data/local/tmp/nd_signin.xml"
                ], timeout: 15).stdout) ?? ""
                if let tap = Self.parseSignInButtonCenter(fromUIXML: dumpOut) {
                    _ = try? await runADB(["-s", serial, "shell", "input", "tap", String(tap.x), String(tap.y)], timeout: 10)
                    anyLaunched = true
                    var reachedMinuteMaid = false
                    for _ in 0..<12 {
                        try? await Task.sleep(for: .seconds(2))
                        let focus = await readCurrentFocusSummary(serial: serial)
                        if focus.contains("mCurrentFocus=") && focus.lowercased().contains("minutemaid") {
                            reachedMinuteMaid = true
                            break
                        }
                        if focus.lowercased().contains("erroractivity") {
                            break
                        }
                    }
                    if reachedMinuteMaid {
                        // Poll until "Checking info..." / "정보 확인 중..." settles into the real Google Sign-In page
                        for _ in 0..<8 {
                            try? await Task.sleep(for: .seconds(3))
                            let focus = await readCurrentFocusSummary(serial: serial)
                            if focus.lowercased().contains("erroractivity") {
                                break
                            }
                            let uiDump = (try? await runADB([
                                "-s", serial, "shell",
                                "uiautomator dump /data/local/tmp/nd_mm.xml >/dev/null 2>&1 && cat /data/local/tmp/nd_mm.xml && rm -f /data/local/tmp/nd_mm.xml"
                            ], timeout: 12).stdout) ?? ""
                            let lowerUI = uiDump.lowercased()
                            let stillChecking = lowerUI.contains("checking info") || uiDump.contains("정보 확인 중") || uiDump.contains("正在核对信息")
                            if !uiDump.isEmpty && !stillChecking {
                                break
                            }
                        }
                        let settledFocus = await readCurrentFocusSummary(serial: serial)
                        if settledFocus.contains("mCurrentFocus="),
                           Self.isValidGoogleSignInFocus(settledFocus, openedAccountsURLInChrome: false) {
                            return (true, false, settledFocus, true)
                        }
                    }
                }
            }
        }

        // 2. Direct GMS AddAccount / MinuteMaid candidates (requires visible mCurrentFocus in live runs)
        let gmsCandidates: [[String]] = [
            ["am", "start", "-W", "-n", "'com.google.android.gms/.auth.uiflows.minutemaid.MinuteMaidActivity'", "--es", "account_type", "com.google"],
            ["am", "start", "-W", "-n", "'com.google.android.gms/.auth.uiflows.addaccount.AccountIntroActivity'"],
            ["am", "start", "-W", "-a", "android.accounts.ADD_ACCOUNT", "-e", "accountType", "com.google"]
        ]

        for cmd in gmsCandidates {
            if let res = try? await runADB(["-s", serial, "shell"] + cmd, timeout: 25) {
                let combined = res.stdout + "\n" + res.stderr
                if !Self.containsActivityLaunchFailure(combined) {
                    anyLaunched = true
                    if delayMs > 0 { try? await Task.sleep(for: .milliseconds(delayMs)) }
                    let focus = await readCurrentFocusSummary(serial: serial)
                    let hasVisibleWindow = (delayMs == 0) || focus.contains("mCurrentFocus=")
                    if hasVisibleWindow && Self.isValidGoogleSignInFocus(focus, openedAccountsURLInChrome: false) {
                        return (true, false, focus, true)
                    }
                }
            }
        }

        // 3. Root launch fallback for unexported GMS MinuteMaid / AccountIntro activities on Android 13+
        let rootGMSLaunch = """
        am start -W -n 'com.google.android.gms/.auth.uiflows.minutemaid.MinuteMaidActivity' --es account_type com.google 2>&1 || \
        am start -W -n 'com.google.android.gms/.auth.uiflows.addaccount.AccountIntroActivity' 2>&1 || true
        """
        if let rootRes = try? await runRootScript(serial: serial, script: rootGMSLaunch, timeout: 25),
           !Self.containsActivityLaunchFailure(rootRes.stdout + "\n" + rootRes.stderr),
           !rootRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            anyLaunched = true
            if delayMs > 0 { try? await Task.sleep(for: .milliseconds(delayMs)) }
            let focus = await readCurrentFocusSummary(serial: serial)
            let hasVisibleWindow = (delayMs == 0) || focus.contains("mCurrentFocus=")
            if hasVisibleWindow && Self.isValidGoogleSignInFocus(focus, openedAccountsURLInChrome: false) {
                return (true, false, focus, true)
            }
        }

        // 4. Fallback: open real https://accounts.google.com/ in Chrome (NEVER offline Settings$ChooseAccountActivity)
        var openedChrome = false
        if chromeInstalled {
            if let chromeRes = try? await runADB([
                "-s", serial, "shell", "am", "start", "-W",
                "-a", "android.intent.action.VIEW",
                "-d", "'https://accounts.google.com/'",
                "com.android.chrome"
            ], timeout: 25) {
                let combined = chromeRes.stdout + "\n" + chromeRes.stderr
                if !Self.containsActivityLaunchFailure(combined) {
                    anyLaunched = true
                    openedChrome = true
                    if delayMs > 0 { try? await Task.sleep(for: .milliseconds(max(delayMs, 4000))) }
                }
            }
        }

        let finalFocus = await readCurrentFocusSummary(serial: serial)
        let verified = Self.isValidGoogleSignInFocus(finalFocus, openedAccountsURLInChrome: openedChrome)
        let detail = finalFocus.isEmpty ? "no focused Google Sign-In window" : finalFocus
        return (anyLaunched, openedChrome, detail, verified)
    }

    private static func parseSignInButtonCenter(fromUIXML xml: String) -> (x: Int, y: Int)? {
        let patterns = [
            #"text="(?:Sign in|로그인|登录|登入)"[^>]*bounds="\[(\d+),(\d+)\]\[(\d+),(\d+)\]""#,
            #"bounds="\[(\d+),(\d+)\]\[(\d+),(\d+)\]"[^>]*text="(?:Sign in|로그인|登录|登入)""#
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
               let match = regex.firstMatch(in: xml, range: NSRange(xml.startIndex..., in: xml)),
               match.numberOfRanges == 5,
               let r1 = Range(match.range(at: 1), in: xml),
               let r2 = Range(match.range(at: 2), in: xml),
               let r3 = Range(match.range(at: 3), in: xml),
               let r4 = Range(match.range(at: 4), in: xml),
               let x1 = Int(xml[r1]), let y1 = Int(xml[r2]),
               let x2 = Int(xml[r3]), let y2 = Int(xml[r4]) {
                return ((x1 + x2) / 2, (y1 + y2) / 2)
            }
        }
        return nil
    }

    private func readCurrentFocusSummary(serial: String) async -> String {
        var collected: [String] = []
        if let windowOut = try? await runADB(["-s", serial, "shell", "dumpsys", "window"], timeout: 15).stdout {
            for line in windowOut.split(whereSeparator: \.isNewline) {
                let trimmed = String(line).trimmingCharacters(in: .whitespacesAndNewlines)
                if (trimmed.contains("mCurrentFocus") || trimmed.contains("mFocusedApp")),
                   !trimmed.hasSuffix("=null"),
                   !trimmed.hasSuffix(" null") {
                    collected.append(trimmed)
                }
            }
        }
        if collected.isEmpty,
           let actOut = try? await runADB(["-s", serial, "shell", "dumpsys", "activity", "activities"], timeout: 15).stdout {
            for line in actOut.split(whereSeparator: \.isNewline) {
                let trimmed = String(line).trimmingCharacters(in: .whitespacesAndNewlines)
                if (trimmed.contains("topResumedActivity") || trimmed.contains("mResumedActivity")),
                   !trimmed.hasSuffix("=null"),
                   !trimmed.hasSuffix(" null") {
                    collected.append(trimmed)
                }
            }
        }
        return collected.joined(separator: " | ")
    }

    /// Boundary-safe package match so `com.google.android.gms` NEVER falsely matches `com.google.android.gm`!
    public static func containsExactPackage(_ focusText: String, package pkg: String) -> Bool {
        guard !focusText.isEmpty, !pkg.isEmpty else { return false }
        let escaped = NSRegularExpression.escapedPattern(for: pkg)
        let pattern = "(?<![A-Za-z0-9_.])\(escaped)(?=/|[\\s}\\]:]|$)"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return false }
        let range = NSRange(focusText.startIndex..., in: focusText)
        return regex.firstMatch(in: focusText, range: range) != nil
    }

    /// Strict Google Sign-In focus verifier: accepts GMS Auth/MinuteMaid/AccountIntro/Login/AddAccount or Chrome on
    /// `accounts.google.com`, and explicitly rejects `com.android.settings` / `ChooseAccountActivity` / `ErrorActivity` (R6-P0-01).
    public static func isValidGoogleSignInFocus(_ focusText: String, openedAccountsURLInChrome: Bool) -> Bool {
        guard !focusText.isEmpty else { return false }
        let lower = focusText.lowercased()
        if containsExactPackage(focusText, package: "com.android.settings")
            || lower.contains("chooseaccountactivity")
            || lower.contains("erroractivity") {
            return false
        }
        if containsExactPackage(focusText, package: "com.google.android.gms") {
            let authMarkers = ["auth", "minutemaid", "accountintro", "login", "addaccount"]
            if authMarkers.contains(where: { lower.contains($0) }) {
                return true
            }
        }
        if openedAccountsURLInChrome && containsExactPackage(focusText, package: "com.android.chrome") {
            return true
        }
        return false
    }

    public static func parseEgressJSON(_ data: Data) -> EgressStatus? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let ip = (object["ip"] as? String) ?? ""
        guard !ip.isEmpty else { return nil }
        let country = (object["country"] as? String) ?? (object["country_code"] as? String) ?? ""
        let city = (object["city"] as? String) ?? ""
        let org = (object["org"] as? String) ?? (object["organization"] as? String) ?? (object["isp"] as? String) ?? ""
        return EgressStatus(ip: ip, country: country, city: city, org: org)
    }
}
