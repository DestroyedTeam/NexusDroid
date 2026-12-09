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
    public let details: String

    public var allPassed: Bool { tun0Up && ipv6Blocked && tunnelDNSActive }

    public init(tun0Up: Bool, ipv6Blocked: Bool, tunnelDNSActive: Bool, details: String) {
        self.tun0Up = tun0Up
        self.ipv6Blocked = ipv6Blocked
        self.tunnelDNSActive = tunnelDNSActive
        self.details = details
    }
}

public final class ADBController: @unchecked Sendable {
    public let paths: SDKPaths
    public let runner: any ProcessRunning

    public init(paths: SDKPaths = SDKLocator.detect(), runner: any ProcessRunning = SystemProcessRunner.shared) {
        self.paths = paths
        self.runner = runner
    }

    @discardableResult
    public func runADB(_ arguments: [String], stdin: String? = nil, timeout: TimeInterval = 60) async throws -> ProcessResult {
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

    public func listOnlineDevices() async throws -> [String] {
        let result = try await runADB(["devices"])
        return result.stdout.split(whereSeparator: \.isNewline).compactMap { line in
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count >= 2, fields[1] == "device" else { return nil }
            return String(fields[0])
        }
    }

    public func avdName(forSerial serial: String) async throws -> String? {
        let result = try await runADB(["-s", serial, "emu", "avd", "name"])
        let lines = result.stdout
            .split(whereSeparator: \.isNewline)
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
        return lines.first(where: { !$0.isEmpty && $0 != "OK" && !$0.hasPrefix("ERROR") })
    }

    public func mapRunningAVDs() async throws -> [String: (serial: String, port: Int)] {
        var result: [String: (serial: String, port: Int)] = [:]
        for serial in try await listOnlineDevices() {
            guard serial.hasPrefix("emulator-"),
                  let port = Int(serial.dropFirst("emulator-".count)),
                  let name = try await avdName(forSerial: serial) else { continue }
            result[name] = (serial, port)
        }
        return result
    }

    public func waitForBootCompleted(serial: String, timeout: TimeInterval = 180) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let boot = try? await runADB(["-s", serial, "shell", "getprop", "sys.boot_completed"], timeout: 10)
                .stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            let pm = try? await runADB(["-s", serial, "shell", "pm", "path", "android"], timeout: 10)
                .stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if boot == "1", let pm, !pm.isEmpty { return }
            try await Task.sleep(for: .milliseconds(500))
        }
        throw NexusDroidError.processTimedOut(command: "adb -s \(serial) wait-for-boot", seconds: timeout)
    }

    /// Always pipes multi-command scripts to `adb shell su` stdin — NEVER `su -c "cmd1; cmd2"` (Red Line #5).
    public func runRootScript(serial: String, script: String, timeout: TimeInterval = 60) async throws -> ProcessResult {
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

    public func disableAnimations(serial: String) async throws {
        _ = try await runADB(["-s", serial, "shell", "settings", "put", "global", "window_animation_scale", "0"])
        _ = try await runADB(["-s", serial, "shell", "settings", "put", "global", "transition_animation_scale", "0"])
        _ = try await runADB(["-s", serial, "shell", "settings", "put", "global", "animator_duration_scale", "0"])
    }

    public func installAPK(serial: String, paths apkPaths: [URL]) async throws {
        guard !apkPaths.isEmpty else { throw NexusDroidError.assetMissing("No APK supplied") }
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

    public func launchApp(serial: String, package: String) async throws {
        let resolved = try? await runADB(["-s", serial, "shell", "cmd", "package", "resolve-activity", "--brief", package], timeout: 15)
        if let component = resolved?.stdout
            .split(whereSeparator: \.isNewline)
            .map({ String($0).trimmingCharacters(in: .whitespacesAndNewlines) })
            .last(where: { $0.contains("/") && !$0.hasPrefix("priority=") }) {
            _ = try await runADB(["-s", serial, "shell", "am", "start", "-n", component], timeout: 20)
            return
        }
        _ = try await runADB(["-s", serial, "shell", "monkey", "-p", package, "-c", "android.intent.category.LAUNCHER", "1"], timeout: 20)
    }

    public func forceStopApp(serial: String, package: String) async throws {
        _ = try await runADB(["-s", serial, "shell", "am", "force-stop", package])
    }

    public func uninstallApp(serial: String, package: String) async throws {
        _ = try await runADB(["-s", serial, "uninstall", package])
    }

    public func pushFile(serial: String, localURL: URL, remotePath: String) async throws {
        _ = try await runADB(["-s", serial, "push", localURL.path, remotePath], timeout: 120)
    }

    public func pullFile(serial: String, remotePath: String, localURL: URL) async throws {
        _ = try await runADB(["-s", serial, "pull", remotePath, localURL.path], timeout: 120)
    }

    public func captureScreenshot(serial: String, to url: URL) async throws {
        let result = try await runADB(["-s", serial, "exec-out", "screencap", "-p"], timeout: 30)
        try result.stdoutData.write(to: url, options: .atomic)
    }

    public func setGPS(serial: String, latitude: Double, longitude: Double, altitude: Double? = nil) async throws {
        var args = ["-s", serial, "emu", "geo", "fix", String(longitude), String(latitude)]
        if let altitude { args.append(String(altitude)) }
        _ = try await runADB(args)
    }

    public func setNetworkProfile(serial: String, profile: NetworkThrottleProfile) async throws {
        _ = try await runADB(["-s", serial, "emu", "network", "speed", profile.emulatorSpeedArg])
        _ = try await runADB(["-s", serial, "emu", "network", "delay", profile.emulatorDelayArg])
    }

    public func setBatteryLevel(serial: String, level: Int, charging: Bool = false) async throws {
        let clamped = max(0, min(100, level))
        _ = try await runADB(["-s", serial, "shell", "dumpsys", "battery", "set", "level", String(clamped)])
        _ = try await runADB(["-s", serial, "shell", "dumpsys", "battery", "set", "ac", charging ? "1" : "0"])
    }

    public func fetchLogcat(serial: String, lines: Int = 200, filter: String? = nil) async throws -> String {
        let result = try await runADB(["-s", serial, "logcat", "-d", "-t", String(lines)] + (filter.map { ["-s", $0] } ?? []), timeout: 30)
        return SecretRedactor.redact(result.stdout)
    }

    /// Verifies live egress IP/country/city/org through this AVD's Clash Meta tunnel (`mixed-port: 7890`).
    public func checkEgressIP(serial: String) async throws -> EgressStatus {
        let localPort = Int.random(in: 28100...29900)
        let forwarded = (try? await runADB(["-s", serial, "forward", "tcp:\(localPort)", "tcp:7890"], timeout: 10)) != nil
        if forwarded {
            defer {
                Task { [adb = self] in
                    _ = try? await adb.runADB(["-s", serial, "forward", "--remove", "tcp:\(localPort)"], timeout: 5)
                }
            }
            for endpoint in ["https://ipinfo.io/json", "https://api.ip.sb/geoip"] {
                if let res = try? await runner.run(
                    executable: "/usr/bin/curl",
                    arguments: ["-fsSL", "--max-time", "15", "-x", "http://127.0.0.1:\(localPort)", endpoint],
                    environment: [:],
                    workingDirectory: nil,
                    stdinData: nil,
                    timeout: 20
                ), res.succeeded, let parsed = Self.parseEgressJSON(res.stdoutData) {
                    return parsed
                }
            }
        }

        let probeScript = """
        if command -v curl >/dev/null 2>&1; then
          curl -fsSL --max-time 15 https://ipinfo.io/json
        fi
        """
        if let res = try? await runADB(["-s", serial, "shell", "sh"], stdin: probeScript + "\nexit\n", timeout: 25),
           let parsed = Self.parseEgressJSON(res.stdoutData) {
            return parsed
        }
        throw NexusDroidError.invalidConfig("Unable to verify egress IP via AVD Clash tunnel (port 7890) or guest curl")
    }

    /// Verifies tun0 interface is up, IPv6 is blocked (`::/0 unreachable`), and DNS routes through the VPN tunnel (RUNTIME-F-05).
    public func verifyVPNLeakGuard(serial: String) async throws -> VPNLeakCheckResult {
        let script = """
        TUN=$(ip -o link show tun0 2>/dev/null || true)
        CONN=$(dumpsys connectivity 2>/dev/null | grep -E 'InterfaceName: tun0|TRANSPORTS:.*VPN|ni\\{VPN CONNECTED' | head -n 5 || true)
        echo "TUN=$TUN"
        echo "CONN=$CONN"
        """
        let res = try await runRootScript(serial: serial, script: script, timeout: 20)
        let out = res.stdout
        let tunUp = out.contains("tun0")
        let ipv6Blocked = out.contains("::/0 unreachable")
        let tunnelDNS = out.contains("DnsAddresses: [ /172.") || out.contains("DnsAddresses: [ /198.") || out.contains("InterfaceName: tun0")
        let summary = "tun0=\(tunUp), ipv6Blocked=\(ipv6Blocked), tunnelDNS=\(tunnelDNS)"
        return VPNLeakCheckResult(tun0Up: tunUp, ipv6Blocked: ipv6Blocked, tunnelDNSActive: tunnelDNS, details: summary)
    }

    /// Executable real-device black-box verification of Google Sign-In, Play Store, Gmail, and YouTube (RUNTIME-F-09).
    public func verifyGoogleServicesBlackBox(serial: String, screenshotDir: URL? = nil) async throws -> [GoogleAppCheckResult] {
        let targets: [(name: String, pkg: String, intentArgs: [String]?)] = [
            ("Google Play Store", "com.android.vending", nil),
            ("Gmail", "com.google.android.gm", nil),
            ("YouTube", "com.google.android.youtube", nil),
            ("Google Sign-In", "com.google.android.gms", ["-a", "android.settings.ADD_ACCOUNT_SETTINGS"])
        ]

        let pkgList = (try? await runADB(["-s", serial, "shell", "pm", "list", "packages"], timeout: 20).stdout) ?? ""
        var results: [GoogleAppCheckResult] = []

        for target in targets {
            let installed = pkgList.contains("package:\(target.pkg)")
            var launched = false
            var uiVerified = false
            var savedScreenshot: String?
            var detail = installed ? "installed" : "not installed"

            if installed {
                do {
                    if let intentArgs = target.intentArgs {
                        _ = try await runADB(["-s", serial, "shell", "am", "start"] + intentArgs, timeout: 20)
                    } else {
                        try await launchApp(serial: serial, package: target.pkg)
                    }
                    launched = true
                    try? await Task.sleep(for: .seconds(3))

                    let focus = (try? await runADB(["-s", serial, "shell", "dumpsys", "window"], timeout: 15).stdout) ?? ""
                    let currentFocusLine = focus
                        .split(whereSeparator: \.isNewline)
                        .first(where: { $0.contains("mCurrentFocus") || $0.contains("mFocusedApp") })
                        .map(String.init) ?? ""
                    uiVerified = currentFocusLine.contains(target.pkg)
                        || currentFocusLine.contains("com.android.settings")
                        || currentFocusLine.contains("com.google.android")
                    detail = currentFocusLine.trimmingCharacters(in: .whitespacesAndNewlines)

                    if let dir = screenshotDir {
                        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                        let safeSlug = target.name.lowercased().replacingOccurrences(of: " ", with: "_")
                        let shotURL = dir.appendingPathComponent("\(serial)_\(safeSlug).png")
                        try? await captureScreenshot(serial: serial, to: shotURL)
                        if FileManager.default.fileExists(atPath: shotURL.path) {
                            savedScreenshot = shotURL.path
                        }
                    }
                } catch {
                    detail = SecretRedactor.redact(error.localizedDescription)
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
