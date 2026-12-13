import Darwin
import Foundation

public struct EmulatorGRPCStatus: Codable, Equatable, Sendable {
    public let booted: Bool
    public let heartbeat: Int64
    public let uptimeMs: Int64

    public init(booted: Bool, heartbeat: Int64, uptimeMs: Int64) {
        self.booted = booted
        self.heartbeat = heartbeat
        self.uptimeMs = uptimeMs
    }
}

/// Cross-process file-locked port allocator preventing console/gRPC port races (RELEASE-P3-01).
public final class PortAllocator: @unchecked Sendable {
    private let lockFileURL: URL

    public init(baseDirectory: URL = SDKLocator.detect().appSupportDir) {
        self.lockFileURL = baseDirectory.appendingPathComponent(".ports.lock")
    }

    public func allocateFreePorts(usedConsolePorts: Set<Int>) throws -> (consolePort: Int, grpcPort: Int) {
        let fm = FileManager.default
        let parent = lockFileURL.deletingLastPathComponent()
        if !fm.fileExists(atPath: parent.path) {
            try fm.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let fd = open(lockFileURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw NexusDroidError.commandFailed(command: "open \(lockFileURL.path)", exitCode: errno, stderr: String(cString: strerror(errno)))
        }
        guard flock(fd, LOCK_EX) == 0 else {
            let errorCode = errno
            close(fd)
            throw NexusDroidError.commandFailed(command: "flock", exitCode: errorCode, stderr: String(cString: strerror(errorCode)))
        }
        defer {
            _ = flock(fd, LOCK_UN)
            close(fd)
        }

        var busyConsole = usedConsolePorts
        var busyGRPC = Set<Int>()
        for dir in [
            fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/TemporaryItems/avd/running", isDirectory: true),
            URL(fileURLWithPath: "/tmp/android-\(NSUserName())/avd/running", isDirectory: true)
        ] {
            guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { continue }
            for file in files where file.lastPathComponent.hasPrefix("pid_") && file.lastPathComponent.hasSuffix(".ini") {
                guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
                for line in text.components(separatedBy: .newlines) {
                    if line.hasPrefix("port.serial="), let p = Int(line.dropFirst("port.serial=".count).trimmingCharacters(in: .whitespaces)) {
                        busyConsole.insert(p)
                    } else if line.hasPrefix("grpc.port="), let g = Int(line.dropFirst("grpc.port=".count).trimmingCharacters(in: .whitespaces)) {
                        busyGRPC.insert(g)
                    }
                }
            }
        }

        var consolePort = 5554
        while consolePort <= 5620 {
            let candidateGRPC = 8554 + (consolePort - 5554) / 2
            if !busyConsole.contains(consolePort) && !busyGRPC.contains(candidateGRPC) {
                return (consolePort, candidateGRPC)
            }
            consolePort += 2
        }
        throw NexusDroidError.invalidConfig("No free console/gRPC ports available in 5554..5620")
    }
}

public final class AVDManager: @unchecked Sendable {
    public let paths: SDKPaths
    public let adb: ADBController
    public let metadata: MetadataStore
    public let runner: any ProcessRunning
    public let identityEngine: DeviceIdentityEngine
    public let portAllocator: PortAllocator
    private let stateLock = NSLock()
    private var stoppingAVDs: Set<String> = []
    private var startingAVDs: Set<String> = []
    private var seenRunningPIDs: [String: Int32] = [:]
    private var allocatedSerials: [String: String] = [:]

    /// Returns the tracked console serial (`emulator-<port>`) for a booting or running AVD even before `adbd` is online.
    public func trackedSerial(for avdName: String) async -> String? {
        let (cachedSerial, isStarting): (String?, Bool) = stateLock.withLock {
            (allocatedSerials[avdName], startingAVDs.contains(avdName))
        }
        if let cachedSerial {
            if isStarting {
                return cachedSerial
            }
            if await currentHostTelemetry()[avdName] != nil {
                return cachedSerial
            }
            stateLock.withLock { _ = allocatedSerials.removeValue(forKey: avdName) }
            return nil
        }
        if let telemetry = await currentHostTelemetry()[avdName] {
            let fm = FileManager.default
            let myUID = getuid()
            for dir in [
                fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/TemporaryItems/avd/running", isDirectory: true),
                URL(fileURLWithPath: "/tmp/android-\(NSUserName())/avd/running", isDirectory: true)
            ] {
                let ini = dir.appendingPathComponent("pid_\(telemetry.pid).ini")
                var st = stat()
                guard lstat(ini.path, &st) == 0,
                      (st.st_mode & S_IFMT) == S_IFREG,
                      st.st_uid == myUID,
                      st.st_size > 0,
                      st.st_size <= 65_536,
                      let text = try? String(contentsOf: ini, encoding: .utf8) else {
                    continue
                }
                var port: Int?
                var iniAVDName: String?
                for line in text.components(separatedBy: .newlines) {
                    if let eq = line.firstIndex(of: "=") {
                        let k = String(line[..<eq]).trimmingCharacters(in: .whitespaces)
                        let v = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
                        if k == "port.serial", let p = Int(v), p >= 5554 {
                            port = p
                        } else if k == "avd.name" {
                            iniAVDName = v
                        }
                    }
                }
                if let iniAVDName, iniAVDName != avdName {
                    continue
                }
                if let port {
                    return "emulator-\(port)"
                }
            }
        }
        return nil
    }

    private func terminatePIDIfAlive(_ pid: Int32, avdName: String) async {
        let signalFn = processSignalHandler ?? { Darwin.kill($0, $1) }
        func isAlive(_ p: Int32) -> Bool {
            Darwin.kill(p, 0) == 0 || errno == EPERM
        }
        if isAlive(pid) {
            _ = signalFn(pid, SIGTERM)
            let deadline = Date().addingTimeInterval(min(3.0, stopSignalTimeoutSeconds))
            while Date() < deadline && isAlive(pid) {
                try? await Task.sleep(for: .milliseconds(100))
            }
            if isAlive(pid) {
                _ = signalFn(pid, SIGKILL)
                let killDeadline = Date().addingTimeInterval(1.5)
                while Date() < killDeadline && isAlive(pid) {
                    try? await Task.sleep(for: .milliseconds(100))
                }
            }
        }
        // Also terminate any reparented qemu-system-* child discovered via telemetry
        if let live = await currentHostTelemetry()[avdName], live.pid != pid {
            _ = signalFn(live.pid, SIGTERM)
            let deadline = Date().addingTimeInterval(2.0)
            while Date() < deadline, await currentHostTelemetry()[avdName] != nil {
                try? await Task.sleep(for: .milliseconds(100))
            }
            if let stillLive = await currentHostTelemetry()[avdName] {
                _ = signalFn(stillLive.pid, SIGKILL)
            }
        }
    }

    private func ensureEmulatorExitedBeforeFallback(avdName: String, launchedPID: Int32?) async -> Bool {
        func isConfirmedExited() async -> Bool {
            if let pid = launchedPID {
                if !(Darwin.kill(pid, 0) != 0 && errno == ESRCH) {
                    return false
                }
            }
            guard let telemetry = await checkedCurrentHostTelemetry() else {
                return false
            }
            return telemetry[avdName] == nil
        }

        let deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline {
            if await isConfirmedExited() {
                cleanupStalePIDFiles()
                return true
            }
            try? await Task.sleep(for: .milliseconds(150))
        }
        if await isConfirmedExited() {
            cleanupStalePIDFiles()
            return true
        }
        return false
    }

    /// Internal seams for deterministic lifecycle unit tests (default to real Darwin/ps probes in production).
    internal var liveTelemetryOverride: (@Sendable () async -> [String: HostProcessTelemetry])?
    internal var processSignalHandler: (@Sendable (Int32, Int32) -> Int32)?
    internal var stopGracefulTimeoutSeconds: TimeInterval = 15
    internal var stopSignalTimeoutSeconds: TimeInterval = 3
    internal var stopPollIntervalMilliseconds: UInt64 = 250
    internal var stoppingMarkerTTLSeconds: TimeInterval = 30

    public init(
        paths: SDKPaths = SDKLocator.detect(),
        metadata: MetadataStore? = nil,
        runner: any ProcessRunning = SystemProcessRunner.shared
    ) {
        self.paths = paths
        self.runner = runner
        self.metadata = metadata ?? MetadataStore(baseDirectory: paths.appSupportDir)
        self.adb = ADBController(paths: paths, runner: runner)
        self.identityEngine = DeviceIdentityEngine(adb: self.adb)
        self.portAllocator = PortAllocator(baseDirectory: paths.appSupportDir)
    }

    public func listInstances() async throws -> [AVDInstance] {
        let fm = FileManager.default
        let running = (try? await adb.mapRunningAVDs()) ?? [:]
        let isLiveHostCheck = liveTelemetryOverride != nil || (runner is SystemProcessRunner)
        let telemetry = isLiveHostCheck ? await currentHostTelemetry() : [:]
        guard let iniURLs = try? fm.contentsOfDirectory(at: paths.avdHome, includingPropertiesForKeys: nil)
            .filter({ $0.pathExtension == "ini" && $0.lastPathComponent != "repositories.cfg" }) else {
            return []
        }
        var instances: [AVDInstance] = []
        for iniURL in iniURLs {
            let name = iniURL.deletingPathExtension().lastPathComponent
            guard (try? ProtectedAVDGuard.validateAVDName(name)) != nil,
                  let avdDir = try? parseAndVerifyAVDDir(from: iniURL),
                  fm.fileExists(atPath: avdDir.path) else { continue }
            let configFileURL = avdDir.appendingPathComponent("config.ini")
            let config = (try? AVDConfigINI(url: configFileURL)) ?? AVDConfigINI()
            let runtime = running[name]
            let instanceMetadata = metadata.load(avdName: name)
            let rootStatus = await awaitRootStatus(avdDir: avdDir, config: config, metadata: instanceMetadata, runtime: runtime)
            let liveTelemetry = telemetry[name]
            let state: InstanceState
            if isStopping(name, livePID: liveTelemetry?.pid) {
                state = .stopping
            } else if isLiveHostCheck {
                if let runtime, let liveTelemetry {
                    let bootCompleted = (try? await adb.runADB(["-s", runtime.serial, "shell", "getprop", "sys.boot_completed"], timeout: 3))?
                        .stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "1"
                    if bootCompleted {
                        markSeenRunning(name, pid: liveTelemetry.pid)
                        state = .running
                    } else if wasSeenRunning(name, pid: liveTelemetry.pid) {
                        state = .stopping
                    } else {
                        state = .booting
                    }
                } else if let liveTelemetry {
                    // If this exact QEMU PID was already booted and adbd has now dropped,
                    // QEMU is flushing its Quick Boot snapshot on shutdown — NEVER regress to .booting.
                    state = wasSeenRunning(name, pid: liveTelemetry.pid) ? .stopping : .booting
                } else {
                    clearSeenRunning(name)
                    state = .stopped
                }
            } else {
                // Test and injected ProcessRunning implementations cannot observe host QEMU PIDs.
                state = runtime == nil ? .stopped : .running
            }
            if state == .stopped {
                stateLock.withLock { _ = allocatedSerials.removeValue(forKey: name) }
            }
            let lastErrorSummary = state == .stopped ? recentFatalLogSummary(for: name) : nil
            instances.append(AVDInstance(
                name: name,
                avdDirectoryPath: avdDir.path,
                iniPath: iniURL.path,
                isProtected: metadata.isProtected(name, avdHome: paths.avdHome),
                state: state,
                adbSerial: runtime?.serial,
                consolePort: runtime?.port,
                hardware: config.hardwareSpec,
                metadata: instanceMetadata,
                telemetry: telemetry[name],
                rootStatus: rootStatus,
                lastErrorSummary: lastErrorSummary
            ))
        }
        return instances.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public func createInstance(request: AVDCreationRequest) async throws -> AVDInstance {
        try ProtectedAVDGuard.validateAVDName(request.name)
        try request.hardware.validate()
        guard !metadata.isProtected(request.name, avdHome: paths.avdHome) else {
            throw NexusDroidError.protectedAVD(request.name)
        }
        let ini = try ProtectedAVDGuard.verifyContainment(
            childURL: paths.avdHome.appendingPathComponent("\(request.name).ini"),
            within: paths.avdHome
        )
        let dir = try ProtectedAVDGuard.verifyContainment(
            childURL: paths.avdHome.appendingPathComponent("\(request.name).avd", isDirectory: true),
            within: paths.avdHome
        )
        guard !FileManager.default.fileExists(atPath: ini.path),
              !FileManager.default.fileExists(atPath: dir.path) else {
            throw NexusDroidError.avdAlreadyExists(request.name)
        }
        guard SDKLocator.installedSystemImages(paths: paths).contains(where: { $0.packageID == request.hardware.sdkPackageID }) else {
            throw NexusDroidError.assetMissing(request.hardware.sdkPackageID)
        }
        try FileManager.default.createDirectory(at: paths.avdHome, withIntermediateDirectories: true)

        let baseArgs = ["create", "avd", "--name", request.name, "--package", request.hardware.sdkPackageID, "--device", "pixel_6", "--force"]
        var result = try await runner.run(executable: paths.avdManagerURL.path, arguments: baseArgs, environment: paths.baseEnvironment, workingDirectory: nil, stdinData: Data("no\n".utf8), timeout: 180)
        if !result.succeeded {
            result = try await runner.run(executable: paths.avdManagerURL.path, arguments: ["create", "avd", "--name", request.name, "--package", request.hardware.sdkPackageID, "--force"], environment: paths.baseEnvironment, workingDirectory: nil, stdinData: Data("no\n".utf8), timeout: 180)
        }
        guard result.succeeded else {
            throw NexusDroidError.processFailed(command: "avdmanager create avd", exitCode: result.exitCode, stderr: SecretRedactor.redact(result.stderr))
        }

        let identity = request.deviceIdentity ?? identityEngine.generateRandomIdentity(
            from: DeviceIdentityEngine.presetLibrary[0],
            city: request.boundCityPreset
        )
        let sidecar = InstanceMetadata(
            avdName: request.name,
            displayName: request.displayName,
            customBrandIcon: request.customBrandIcon,
            scenario: request.scenario,
            deviceIdentity: identity,
            boundProxyNode: request.boundProxyNode,
            fallbackProxyNode: request.fallbackProxyNode,
            boundCityPreset: request.boundCityPreset,
            packetCapture: request.packetCapture,
            rootEnabled: false,
            managedByNexusDroid: true
        )
        let configURL = dir.appendingPathComponent("config.ini")
        var config = ((try? AVDConfigINI(url: configURL)) ?? AVDConfigINI()).applying(request.hardware)
        config.displayName = sidecar.resolvedDisplayName
        try config.write(to: configURL)

        try metadata.save(sidecar)
        return try await listInstances().first { $0.name == request.name }
            ?? AVDInstance(name: request.name, avdDirectoryPath: dir.path, iniPath: ini.path, isProtected: false, hardware: request.hardware, metadata: sidecar)
    }

    public func updateHardware(avdName: String, hardware: HardwareSpec) throws {
        try ProtectedAVDGuard.validateAVDName(avdName)
        try hardware.validate()
        guard !metadata.isProtected(avdName, avdHome: paths.avdHome) else { throw NexusDroidError.protectedAVD(avdName) }
        let configURL = try configURL(for: avdName)
        let config = try AVDConfigINI(url: configURL).applying(hardware)
        try config.write(to: configURL)
    }

    /// Updates custom `displayName` / `customBrandIcon` for a non-protected AVD, syncs `avd.ini.displayname`
    /// in `config.ini` (reflected directly in the emulator window title), and pushes `device_name` /
    /// `bluetooth_name` into Android if currently running.
    public func updateDisplayBranding(
        avdName: String,
        displayName: String?,
        customBrandIcon: DeviceBrandIcon? = nil,
        clearCustomBrandIcon: Bool = false
    ) async throws -> AVDInstance {
        try ProtectedAVDGuard.validateAVDName(avdName)
        guard !metadata.isProtected(avdName, avdHome: paths.avdHome) else {
            throw NexusDroidError.protectedAVD(avdName)
        }
        var meta = metadata.load(avdName: avdName)
        meta.displayName = InstanceMetadata.sanitizedDisplayName(displayName)
        if clearCustomBrandIcon {
            meta.customBrandIcon = nil
        } else if let customBrandIcon {
            meta.customBrandIcon = customBrandIcon
        }
        try metadata.save(meta)

        let cfgURL = try configURL(for: avdName)
        var config = try AVDConfigINI(url: cfgURL)
        config.displayName = meta.resolvedDisplayName
        try config.write(to: cfgURL)

        if let running = (try? await adb.mapRunningAVDs())?[avdName] {
            await syncGuestDeviceName(serial: running.serial, displayName: meta.resolvedDisplayName)
        }

        return try await listInstances().first { $0.name == avdName }
            ?? AVDInstance(
                name: avdName,
                avdDirectoryPath: cfgURL.deletingLastPathComponent().path,
                iniPath: paths.avdHome.appendingPathComponent("\(avdName).ini").path,
                isProtected: false,
                hardware: config.hardwareSpec,
                metadata: meta
            )
    }

    /// Syncs Android system `global device_name` & `secure bluetooth_name` on a running emulator.
    public func syncGuestDeviceName(serial: String, displayName: String) async {
        guard let clean = InstanceMetadata.sanitizedDisplayName(displayName) else { return }
        let quoted = "'" + clean.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let script = """
        settings put global device_name \(quoted)
        settings put secure bluetooth_name \(quoted)
        exit
        """
        if let res = try? await adb.runADB(["-s", serial, "shell", "sh"], stdin: script + "\n", timeout: 10),
           res.succeeded {
            return
        }
        _ = try? await adb.runRootScript(serial: serial, script: "settings put global device_name \(quoted)\nsettings put secure bluetooth_name \(quoted)", timeout: 10)
    }

    public func cloneInstance(sourceName: String, newName: String) async throws -> AVDInstance {
        try ProtectedAVDGuard.validateAVDName(sourceName)
        try ProtectedAVDGuard.validateAVDName(newName)
        guard !metadata.isProtected(sourceName, avdHome: paths.avdHome) else { throw NexusDroidError.protectedAVD(sourceName) }
        guard !metadata.isProtected(newName, avdHome: paths.avdHome) else { throw NexusDroidError.protectedAVD(newName) }
        let sourceDir = try configURL(for: sourceName).deletingLastPathComponent()
        let newDir = try ProtectedAVDGuard.verifyContainment(
            childURL: paths.avdHome.appendingPathComponent("\(newName).avd", isDirectory: true),
            within: paths.avdHome
        )
        let newIni = try ProtectedAVDGuard.verifyContainment(
            childURL: paths.avdHome.appendingPathComponent("\(newName).ini"),
            within: paths.avdHome
        )
        guard !FileManager.default.fileExists(atPath: newDir.path),
              !FileManager.default.fileExists(atPath: newIni.path) else {
            throw NexusDroidError.avdAlreadyExists(newName)
        }
        try FileManager.default.copyItem(at: sourceDir, to: newDir)
        var config = try AVDConfigINI(url: newDir.appendingPathComponent("config.ini"))
        config["avd.ini.displayname"] = newName
        config["avd.name"] = newName
        config["avd.id"] = newName
        try config.write(to: newDir.appendingPathComponent("config.ini"))
        try "avd.ini.encoding=UTF-8\npath=\(newDir.path)\npath.rel=avd/\(newName).avd\ntarget=android-\(config.hardwareSpec.apiLevel)\n"
            .data(using: .utf8)!.write(to: newIni, options: .atomic)

        var sidecar = metadata.load(avdName: sourceName)
        sidecar.avdName = newName
        sidecar.managedByNexusDroid = true
        let preset = DeviceIdentityEngine.presetLibrary.first { $0.id == sidecar.deviceIdentity?.presetID } ?? DeviceIdentityEngine.presetLibrary[0]
        sidecar.deviceIdentity = identityEngine.generateRandomIdentity(from: preset, city: sidecar.boundCityPreset)
        try metadata.save(sidecar)

        return try await listInstances().first { $0.name == newName }
            ?? AVDInstance(name: newName, avdDirectoryPath: newDir.path, iniPath: newIni.path, isProtected: false, hardware: config.hardwareSpec, metadata: sidecar)
    }

    public func deleteInstance(avdName: String) async throws {
        try ProtectedAVDGuard.validateAVDName(avdName)
        guard !metadata.isProtected(avdName, avdHome: paths.avdHome) else { throw NexusDroidError.protectedAVD(avdName) }
        if let running = try await adb.mapRunningAVDs()[avdName] {
            _ = try? await adb.runADB(["-s", running.serial, "emu", "kill"])
            for _ in 0..<20 {
                if (try? await adb.mapRunningAVDs()[avdName]) == nil { break }
                try await Task.sleep(for: .milliseconds(250))
            }
        }
        let ini = try ProtectedAVDGuard.verifyContainment(
            childURL: paths.avdHome.appendingPathComponent("\(avdName).ini"),
            within: paths.avdHome
        )
        let dir = try ProtectedAVDGuard.verifyContainment(
            childURL: paths.avdHome.appendingPathComponent("\(avdName).avd", isDirectory: true),
            within: paths.avdHome
        )
        let fm = FileManager.default
        if fm.fileExists(atPath: ini.path) { try fm.removeItem(at: ini) }
        if fm.fileExists(atPath: dir.path) { try fm.removeItem(at: dir) }
        metadata.delete(avdName: avdName)
    }

    /// Builds exact Android Emulator CLI arguments enforcing RFC §3.2 launch flag contract (`UX-07`):
    /// - Under `.nativeMirroring` (`-no-window`) or `.hiddenQtMirroring` (`-qt-hide-window`), `-gpu auto` is
    ///   NEVER emitted (upgraded to `-gpu host` so Apple Silicon does not silently degrade to SwiftShader).
    /// - Explicit `swiftshader_indirect` hardware preferences are respected.
    public static func buildEmulatorLaunchArguments(
        avdName: String,
        port: Int,
        grpcPort: Int,
        hardware: HardwareSpec,
        displayMode: DisplayBackendMode,
        coldBoot: Bool = false,
        httpProxy: String? = nil,
        timezone: String? = nil,
        ramdiskPath: String? = nil
    ) -> [String] {
        let resolvedGPU: String = {
            switch displayMode {
            case .nativeMirroring, .hiddenQtMirroring:
                return (hardware.gpuMode == .auto) ? GPUMode.host.rawValue : hardware.gpuMode.rawValue
            case .classicQtWindow:
                return hardware.gpuMode.rawValue
            }
        }()
        var args = [
            "-avd", avdName,
            "-port", String(port),
            "-grpc", String(grpcPort),
            "-grpc-use-token",
            "-gpu", resolvedGPU,
            "-no-boot-anim",
            "-no-audio"
        ]
        switch displayMode {
        case .nativeMirroring:
            args.append("-no-window")
        case .hiddenQtMirroring:
            args.append("-qt-hide-window")
        case .classicQtWindow:
            // Classic Qt window mode explicitly requests a visible Qt emulator window and NEVER appends `-no-window`.
            break
        }
        if coldBoot { args.append("-no-snapshot-load") }
        if let httpProxy, !httpProxy.isEmpty { args += ["-http-proxy", httpProxy] }
        if let timezone, !timezone.isEmpty { args += ["-timezone", timezone] }
        if let ramdiskPath, !ramdiskPath.isEmpty { args += ["-ramdisk", ramdiskPath] }
        return args
    }

    /// Detects emulator log signatures indicating headless GPU or Quick Boot incompatibility that warrants
    /// a one-shot automatic hot-fallback from `-no-window -gpu host` to `-qt-hide-window -gpu host` (`RFC §3.2`).
    public static func shouldFallbackToHiddenQt(fromEmulatorLog logText: String) -> Bool {
        let lower = logText.lowercased()
        return lower.contains("cannot initialize host gpu in headless mode")
            || lower.contains("failed to initialize opengl")
            || lower.contains("unable to load quick boot snapshot")
            || lower.contains("snapshot load failed")
            || lower.contains("could not initialize opengles emulation")
    }

    public func startInstance(
        avdName: String,
        coldBoot: Bool = false,
        headless: Bool = false,
        httpProxy: String? = nil,
        waitForBoot: Bool = true,
        useIsolatedRamdisk: Bool = true,
        displayMode: DisplayBackendMode? = nil
    ) async throws -> AVDInstance {
        try ProtectedAVDGuard.validateAVDName(avdName)
        guard !metadata.isProtected(avdName, avdHome: paths.avdHome) else { throw NexusDroidError.protectedAVD(avdName) }
        cleanupStalePIDFiles()
        let configURL = try configURL(for: avdName)
        let hardware = try AVDConfigINI(url: configURL).hardwareSpec
        let instanceMetadata = metadata.load(avdName: avdName)

        let isLiveHostCheck = liveTelemetryOverride != nil || (runner is SystemProcessRunner)
        let liveTelemetry = isLiveHostCheck ? await currentHostTelemetry()[avdName] : nil
        if isStopping(avdName, livePID: liveTelemetry?.pid) {
            throw NexusDroidError.commandFailed(
                command: "start \(avdName)",
                exitCode: 16,
                stderr: "AVD '\(avdName)' is currently stopping; wait for shutdown to finish before starting"
            )
        }

        if let already = try await adb.mapRunningAVDs()[avdName] {
            return try await listInstances().first { $0.name == avdName }
                ?? AVDInstance(name: avdName, avdDirectoryPath: configURL.deletingLastPathComponent().path, iniPath: "", isProtected: metadata.isProtected(avdName, avdHome: paths.avdHome), state: .running, adbSerial: already.serial, consolePort: already.port, hardware: hardware, metadata: instanceMetadata)
        }

        if let liveTelemetry {
            throw NexusDroidError.commandFailed(
                command: "start \(avdName)",
                exitCode: 16,
                stderr: "AVD '\(avdName)' already has a live QEMU process (PID \(liveTelemetry.pid))"
            )
        }

        let claimedStart: Bool = stateLock.withLock {
            if startingAVDs.contains(avdName) || stoppingAVDs.contains(avdName) {
                return false
            }
            startingAVDs.insert(avdName)
            return true
        }
        guard claimedStart else {
            throw NexusDroidError.commandFailed(
                command: "start \(avdName)",
                exitCode: 16,
                stderr: "AVD '\(avdName)' already has a lifecycle transition in progress"
            )
        }
        defer { stateLock.withLock { _ = startingAVDs.remove(avdName) } }

        let resolvedDisplayMode: DisplayBackendMode = displayMode ?? ((headless || hardware.headless) ? .nativeMirroring : .classicQtWindow)
        let usedConsolePorts = Set((try await adb.mapRunningAVDs()).values.map(\.port))
        let (port, grpcPort) = try portAllocator.allocateFreePorts(usedConsolePorts: usedConsolePorts)

        // Strict per-instance + SHA-256 manifest-verified isolated ramdisk attachment (RUNTIME-F-07)
        var verifiedRamdiskPath: String? = nil
        if useIsolatedRamdisk, !metadata.isProtected(avdName, avdHome: paths.avdHome), instanceMetadata.rootEnabled {
            let rootEngine = MagiskRootEngine(paths: paths, adb: adb, runner: runner)
            if let verifiedRamdisk = rootEngine.verifiedCachedRamdiskURL(for: hardware) {
                verifiedRamdiskPath = verifiedRamdisk.path
            }
        }

        // Keep avd.ini.displayname in sync before launching QEMU so the emulator window title matches displayName.
        if !metadata.isProtected(avdName, avdHome: paths.avdHome),
           var preLaunchConfig = try? AVDConfigINI(url: configURL),
           preLaunchConfig.displayName != instanceMetadata.resolvedDisplayName {
            preLaunchConfig.displayName = instanceMetadata.resolvedDisplayName
            try? preLaunchConfig.write(to: configURL)
        }

        let serial = "emulator-\(port)"
        let log = try metadata.logFileURL(for: avdName)
        stateLock.withLock { allocatedSerials[avdName] = serial }
        var lastLaunchedPID: Int32?

        func launchAndOptionallyWait(mode: DisplayBackendMode) async throws {
            let args = Self.buildEmulatorLaunchArguments(
                avdName: avdName,
                port: port,
                grpcPort: grpcPort,
                hardware: hardware,
                displayMode: mode,
                coldBoot: coldBoot,
                httpProxy: httpProxy,
                timezone: instanceMetadata.boundCityPreset?.timezone,
                ramdiskPath: verifiedRamdiskPath
            )

            clearSeenRunning(avdName)
            lastLaunchedPID = nil
            var launchedPID: Int32?
            if let systemRunner = runner as? SystemProcessRunner {
                launchedPID = try systemRunner.launchDetached(executable: paths.emulatorURL.path, arguments: args, environment: paths.baseEnvironment, workingDirectory: paths.sdkRoot, logFileURL: log)
            } else {
                _ = try await runner.run(executable: paths.emulatorURL.path, arguments: args, environment: paths.baseEnvironment, workingDirectory: paths.sdkRoot, stdinData: nil, timeout: 10)
            }
            lastLaunchedPID = launchedPID

            if waitForBoot {
                let aliveProbe: (@Sendable () async -> Bool)?
                if let pid = launchedPID {
                    aliveProbe = { [weak self] in
                        if kill(pid, 0) == 0 || errno == EPERM {
                            return true
                        }
                        // On macOS, `emulator` wrapper spawns `qemu-system-*` and may exec/reparent; double-check telemetry.
                        if let self, await self.currentHostTelemetry()[avdName] != nil {
                            return true
                        }
                        return false
                    }
                } else if liveTelemetryOverride != nil {
                    aliveProbe = { [weak self] in
                        guard let self else { return false }
                        return await self.currentHostTelemetry()[avdName] != nil
                    }
                } else {
                    aliveProbe = nil
                }
                do {
                    try await adb.waitForBootCompleted(serial: serial, isProcessAlive: aliveProbe)
                } catch {
                    if let pid = launchedPID, !(error is CancellationError), !Task.isCancelled {
                        await terminatePIDIfAlive(pid, avdName: avdName)
                    }
                    throw error
                }
            }
        }

        do {
            try await launchAndOptionallyWait(mode: resolvedDisplayMode)
        } catch {
            // Automatic one-shot hot-fallback from `-no-window -gpu host` to `-qt-hide-window -gpu host`
            // if the headless emulator failed GPU init or Quick Boot snapshot loading (`RFC §3.2`).
            // Never retry on cancellation, and confirm the original emulator exited before relaunching on the same ports.
            let cancelled = (error is CancellationError) || Task.isCancelled
            if !cancelled,
               resolvedDisplayMode == .nativeMirroring,
               let logText = try? String(contentsOf: log, encoding: .utf8),
               Self.shouldFallbackToHiddenQt(fromEmulatorLog: logText),
               await ensureEmulatorExitedBeforeFallback(avdName: avdName, launchedPID: lastLaunchedPID) {
                do {
                    try await launchAndOptionallyWait(mode: .hiddenQtMirroring)
                } catch {
                    stateLock.withLock { _ = allocatedSerials.removeValue(forKey: avdName) }
                    throw error
                }
            } else {
                stateLock.withLock { _ = allocatedSerials.removeValue(forKey: avdName) }
                throw error
            }
        }

        if waitForBoot {
            if !metadata.isProtected(avdName, avdHome: paths.avdHome) {
                if hardware.disableAnimations {
                    try? await adb.disableAnimations(serial: serial)
                }
                // Quick Boot snapshot self-healing (EB-003 / R10-P1-03): verify display text language is strictly en-US or zh-CN
                // without disturbing timezone, GPS, or VPN node settings. Fail closed on locale verification error.
                let desiredLocale = DeviceIdentity.normalizedDisplayLocale(instanceMetadata.deviceIdentity?.locale, allowNonDefault: false)
                _ = try await identityEngine.enforceDisplayLocaleIfNeeded(
                    serial: serial,
                    targetLocale: desiredLocale,
                    allowZygoteSoftRestart: true
                )
                await syncGuestDeviceName(serial: serial, displayName: instanceMetadata.resolvedDisplayName)
                if var id = instanceMetadata.deviceIdentity,
                   id.locale != desiredLocale || id.allowNonDefaultLocale {
                    var updatedMeta = instanceMetadata
                    id.locale = desiredLocale
                    id.allowNonDefaultLocale = false
                    updatedMeta.deviceIdentity = id
                    try? metadata.save(updatedMeta)
                }
            }
        }
        return try await listInstances().first { $0.name == avdName }
            ?? AVDInstance(name: avdName, avdDirectoryPath: configURL.deletingLastPathComponent().path, iniPath: "", isProtected: metadata.isProtected(avdName, avdHome: paths.avdHome), state: .booting, adbSerial: serial, consolePort: port, hardware: hardware, metadata: instanceMetadata)
    }

    public func stopInstance(avdName: String) async throws {
        try ProtectedAVDGuard.validateAVDName(avdName)
        guard !metadata.isProtected(avdName, avdHome: paths.avdHome) else { throw NexusDroidError.protectedAVD(avdName) }

        let isLiveHostCheck = liveTelemetryOverride != nil || (runner is SystemProcessRunner)
        let running = (try? await adb.mapRunningAVDs())?[avdName]
        let initialTelemetry = isLiveHostCheck ? await currentHostTelemetry()[avdName] : nil
        guard running != nil || initialTelemetry != nil else {
            clearSeenRunning(avdName)
            throw NexusDroidError.avdNotRunning(avdName)
        }

        let targetPID = initialTelemetry?.pid
        let targetSerial = running?.serial

        setStopping(avdName, true, pid: targetPID)
        defer {
            stateLock.withLock { _ = allocatedSerials.removeValue(forKey: avdName) }
            setStopping(avdName, false)
            if let targetPID {
                clearSeenRunningIfMatches(avdName, pid: targetPID)
            } else {
                clearSeenRunning(avdName)
            }
        }

        // Pin exit/signal tracking strictly to the target QEMU PID generation (R10-P1-01)
        // so a stop call can NEVER signal or kill a newer replacement QEMU process.
        let isTargetStillAlive: () async -> Bool = {
            if isLiveHostCheck, let targetPID {
                return await self.currentHostTelemetry()[avdName]?.pid == targetPID
            }
            if let targetSerial {
                return ((try? await self.adb.mapRunningAVDs())?[avdName]?.serial) == targetSerial
            }
            let adbAlive = ((try? await self.adb.mapRunningAVDs())?[avdName]) != nil
            let qemuAlive = isLiveHostCheck ? (await self.currentHostTelemetry()[avdName] != nil) : false
            return adbAlive || qemuAlive
        }

        let waitForExit: (TimeInterval) async throws -> Bool = { timeout in
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if !(await isTargetStillAlive()) {
                    return true
                }
                try await Task.sleep(for: .milliseconds(self.stopPollIntervalMilliseconds))
            }
            return !(await isTargetStillAlive())
        }

        let commandLabel: String
        if let running {
            commandLabel = "adb -s \(running.serial) emu kill"
            _ = try? await adb.runADB(["-s", running.serial, "emu", "kill"])
        } else if let pid = targetPID {
            // Booting instance whose ADB daemon is not yet online: terminate pinned QEMU PID via SIGTERM.
            commandLabel = "kill -TERM \(pid)"
            _ = sendSignal(pid, SIGTERM)
        } else {
            commandLabel = "stop \(avdName)"
        }

        if try await waitForExit(stopGracefulTimeoutSeconds) {
            if isLiveHostCheck { cleanupStalePIDFiles() }
            return
        }

        // Graceful shutdown exceeded timeout: escalate to SIGTERM ONLY on the pinned targetPID.
        if let pid = targetPID, await currentHostTelemetry()[avdName]?.pid == pid {
            _ = sendSignal(pid, SIGTERM)
            if try await waitForExit(stopSignalTimeoutSeconds) {
                if isLiveHostCheck { cleanupStalePIDFiles() }
                return
            }
        }

        // Still alive after SIGTERM: force-terminate ONLY the pinned targetPID via SIGKILL.
        if let pid = targetPID, await currentHostTelemetry()[avdName]?.pid == pid {
            _ = sendSignal(pid, SIGKILL)
            if try await waitForExit(stopSignalTimeoutSeconds) {
                if isLiveHostCheck { cleanupStalePIDFiles() }
                return
            }
        }

        throw NexusDroidError.commandFailed(
            command: commandLabel,
            exitCode: 124,
            stderr: "emulator '\(avdName)' did not terminate within \(Int(stopGracefulTimeoutSeconds)) seconds"
        )
    }

    public func listSnapshots(avdName: String) async throws -> [SnapshotInfo] {
        try ProtectedAVDGuard.validateAVDName(avdName)
        let serial = try await runningSerial(avdName)
        let output = try await adb.runADB(["-s", serial, "emu", "avd", "snapshot", "list"])
        return Self.parseSnapshotListOutput(output.stdout)
    }

    /// Parses the whitespace-delimited table emitted by `adb emu avd snapshot list`.
    /// Kept pure so console output can be tested without a running emulator.
    public static func parseSnapshotListOutput(_ output: String) -> [SnapshotInfo] {
        output.split(whereSeparator: \.isNewline).compactMap { rawLine in
            let line = String(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { return nil }

            let lowercased = line.lowercased()
            guard line != "OK",
                  !lowercased.hasPrefix("list of snapshots"),
                  !lowercased.hasPrefix("no snapshots") else {
                return nil
            }

            let columns = line.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            guard !columns.isEmpty else { return nil }

            // Preserve the small one-token mock format used by older callers.
            if columns.count == 1 {
                return SnapshotInfo(tag: columns[0])
            }

            let firstColumnIsID = columns[0] == "--" || Int(columns[0]) != nil
            let isHeader = columns[0].uppercased().hasPrefix("ID")
                && lowercased.contains("tag")
                && lowercased.contains("vm size")
            guard firstColumnIsID, columns.count >= 2, !isHeader else { return nil }

            let createdAt = columns.count >= 5 ? "\(columns[3]) \(columns[4])" : ""
            return SnapshotInfo(
                tag: columns[1],
                sizeDescription: columns.count >= 3 ? columns[2] : "",
                createdAt: createdAt
            )
        }
    }

    public func saveSnapshot(avdName: String, tag: String) async throws {
        try ProtectedAVDGuard.validateAVDName(avdName)
        guard !metadata.isProtected(avdName, avdHome: paths.avdHome) else { throw NexusDroidError.protectedAVD(avdName) }
        _ = try await adb.runADB(["-s", try await runningSerial(avdName), "emu", "avd", "snapshot", "save", tag])
    }

    public func loadSnapshot(avdName: String, tag: String) async throws {
        try ProtectedAVDGuard.validateAVDName(avdName)
        guard !metadata.isProtected(avdName, avdHome: paths.avdHome) else { throw NexusDroidError.protectedAVD(avdName) }
        let serial = try await runningSerial(avdName)
        _ = try await adb.runADB(["-s", serial, "emu", "avd", "snapshot", "load", tag])
        // Wait briefly for adbd to reconnect cleanly after VM memory state restore (R7-P2)
        if runner is SystemProcessRunner {
            let deadline = Date().addingTimeInterval(15)
            while Date() < deadline {
                if let online = try? await adb.mapRunningAVDs()[avdName], !online.serial.isEmpty {
                    break
                }
                try? await Task.sleep(for: .milliseconds(400))
            }
        }
    }

    public func deleteSnapshot(avdName: String, tag: String) async throws {
        try ProtectedAVDGuard.validateAVDName(avdName)
        guard !metadata.isProtected(avdName, avdHome: paths.avdHome) else { throw NexusDroidError.protectedAVD(avdName) }
        _ = try await adb.runADB(["-s", try await runningSerial(avdName), "emu", "avd", "snapshot", "delete", tag])
    }

    public func installSystemImage(packageID: String) async throws {
        let result = try await runner.run(executable: paths.sdkManagerURL.path, arguments: [packageID], environment: paths.baseEnvironment, workingDirectory: nil, stdinData: Data("y\n".utf8), timeout: 900)
        guard result.succeeded else {
            throw NexusDroidError.processFailed(command: "sdkmanager \(packageID)", exitCode: result.exitCode, stderr: SecretRedactor.redact(result.stderr))
        }
    }

    /// Queries EmulatorController.getStatus via HTTP/2 gRPC loopback to read `booted`, `uptime`, and `heartbeat` (RUNTIME-F-08).
    public func checkGRPCHeartbeat(serial: String) async -> EmulatorGRPCStatus? {
        guard let endpoint = EmulatorGRPCClipCodec.discoverGRPCEndpoint(forSerial: serial) else { return nil }
        var args = [
            "--http2-prior-knowledge", "-sS", "-X", "POST",
            "http://127.0.0.1:\(endpoint.port)/android.emulation.control.EmulatorController/getStatus",
            "-H", "content-type: application/grpc",
            "-H", "te: trailers",
            "--data-binary", "@-"
        ]
        if let token = endpoint.token, !token.isEmpty {
            args += ["-H", "authorization: Bearer \(token)"]
        }
        guard let res = try? await runner.run(
            executable: "/usr/bin/curl",
            arguments: args,
            environment: [:],
            workingDirectory: nil,
            stdinData: EmulatorGRPCClipCodec.emptyGRPCFrame(),
            timeout: 8
        ), res.succeeded else { return nil }
        return Self.decodeEmulatorStatusFrame(res.stdoutData)
    }

    /// Decodes `EmulatorStatus` protobuf fields (uptime=2 varint, booted=3 varint, heartbeat=6 varint).
    public static func decodeEmulatorStatusFrame(_ frameData: Data) -> EmulatorGRPCStatus? {
        guard frameData.count >= 5 else { return nil }
        let len = (Int(frameData[1]) << 24) | (Int(frameData[2]) << 16) | (Int(frameData[3]) << 8) | Int(frameData[4])
        guard len >= 0, frameData.count >= 5 + len else { return nil }
        let payload = frameData.subdata(in: 5..<(5 + len))
        var idx = 0
        var booted = false
        var uptime: Int64 = 0
        var heartbeat: Int64 = 0
        while idx < payload.count {
            guard let (tag, afterTag) = EmulatorGRPCClipCodec.decodeVarint(payload, from: idx) else { break }
            idx = afterTag
            let field = tag >> 3
            let wire = tag & 0x07
            switch wire {
            case 0:
                guard let (val, afterVal) = EmulatorGRPCClipCodec.decodeVarint(payload, from: idx) else { return nil }
                idx = afterVal
                if field == 2 { uptime = Int64(bitPattern: val) }
                else if field == 3 { booted = (val != 0) }
                else if field == 6 { heartbeat = Int64(bitPattern: val) }
            case 2:
                guard let (l, start) = EmulatorGRPCClipCodec.decodeVarint(payload, from: idx) else { return nil }
                idx = start + Int(l)
            case 1:
                idx += 8
            case 5:
                idx += 4
            default:
                return nil
            }
        }
        return EmulatorGRPCStatus(booted: booted, heartbeat: heartbeat, uptimeMs: uptime)
    }

    public static func physicalFootprintMB(forPID pid: Int32) -> Double? {
        var rusage = rusage_info_v4()
        let rc = withUnsafeMutablePointer(to: &rusage) { ptr in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rebound in
                proc_pid_rusage(pid, RUSAGE_INFO_V4, rebound)
            }
        }
        guard rc == 0 else { return nil }
        return Double(rusage.ri_phys_footprint) / (1024.0 * 1024.0)
    }

    private func configURL(for name: String, mutating: Bool = true) throws -> URL {
        try ProtectedAVDGuard.validateAVDName(name)
        let ini = try ProtectedAVDGuard.verifyContainment(
            childURL: paths.avdHome.appendingPathComponent("\(name).ini"),
            within: paths.avdHome
        )
        let avdDir = try parseAndVerifyAVDDir(from: ini, mutating: mutating)
        let cfg = avdDir.appendingPathComponent("config.ini")
        guard FileManager.default.fileExists(atPath: cfg.path) else {
            throw NexusDroidError.avdNotFound(name)
        }
        return cfg
    }

    private func parseAndVerifyAVDDir(from ini: URL, mutating: Bool = false) throws -> URL {
        let requestedName = ini.deletingPathExtension().lastPathComponent
        try ProtectedAVDGuard.validateAVDName(requestedName)
        guard let text = try? String(contentsOf: ini, encoding: .utf8),
              let line = text.split(whereSeparator: \.isNewline).first(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("path=") }) else {
            throw NexusDroidError.avdNotFound(ini.deletingPathExtension().lastPathComponent)
        }
        let value = String(line.trimmingCharacters(in: .whitespaces).dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.hasPrefix("/") else { throw NexusDroidError.pathTraversal("AVD .ini path must be absolute: \(value)") }
        let candidate = URL(fileURLWithPath: value, isDirectory: true)
        let expected = paths.avdHome.appendingPathComponent("\(requestedName).avd", isDirectory: true)
        let resolvedCandidate = candidate.standardizedFileURL.resolvingSymlinksInPath()
        let resolvedExpected = expected.standardizedFileURL.resolvingSymlinksInPath()
        guard resolvedCandidate.path == resolvedExpected.path else {
            throw NexusDroidError.pathTraversal("AVD .ini path '\(resolvedCandidate.path)' does not match '\(resolvedExpected.path)'")
        }
        guard resolvedCandidate.lastPathComponent.hasSuffix(".avd") else {
            throw NexusDroidError.pathTraversal("Resolved AVD directory has invalid basename '\(resolvedCandidate.lastPathComponent)'")
        }
        let resolvedName = String(resolvedCandidate.lastPathComponent.dropLast(4))
        if mutating {
            if metadata.isProtected(requestedName, avdHome: paths.avdHome)
                || metadata.isProtected(resolvedName, avdHome: paths.avdHome) {
                throw NexusDroidError.protectedAVD(resolvedName)
            }
            // APFS case-insensitive & hardlink/fileResourceIdentifier protection check (R7-P0-02)
            let candidateID = try? resolvedCandidate.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
            for protectedName in metadata.allProtectedAVDNames(in: paths.avdHome) {
                if protectedName.lowercased() == resolvedName.lowercased()
                    || protectedName.lowercased() == requestedName.lowercased() {
                    throw NexusDroidError.protectedAVD(protectedName)
                }
                let protectedDir = paths.avdHome.appendingPathComponent("\(protectedName).avd", isDirectory: true)
                if let candidateID,
                   let protectedID = try? protectedDir.standardizedFileURL.resolvingSymlinksInPath()
                       .resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier,
                   candidateID.isEqual(protectedID) {
                    throw NexusDroidError.protectedAVD(protectedName)
                }
            }
        }
        return resolvedCandidate
    }

    private func awaitRootStatus(
        avdDir: URL,
        config: AVDConfigINI,
        metadata: InstanceMetadata,
        runtime: (serial: String, port: Int)?
    ) async -> RootStatus {
        let fm = FileManager.default
        let imageDir = paths.sdkRoot.appendingPathComponent(config.hardwareSpec.relativeSystemImageDir, isDirectory: true)
        let backupExists = [
            avdDir.appendingPathComponent("ramdisk.img.orig"),
            avdDir.appendingPathComponent("ramdisk-magisk.img"),
            imageDir.appendingPathComponent("ramdisk.img.orig")
        ].contains { fm.fileExists(atPath: $0.path) }
        var rooted = metadata.rootEnabled || backupExists
        var shellAutoGranted = false
        var zygiskEnabled = false
        var magiskVersion: String?
        if let runtime {
            do {
                let su = try await adb.runADB(["-s", runtime.serial, "shell", "su", "-c", "id"], timeout: 5)
                shellAutoGranted = su.succeeded && su.stdout.contains("uid=0")
                rooted = rooted || shellAutoGranted
            } catch {}
            do {
                let magisk = try await adb.runADB(["-s", runtime.serial, "shell", "getprop", "ro.magisk.version"], timeout: 5)
                let value = magisk.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                magiskVersion = value.isEmpty ? nil : value
                rooted = rooted || magiskVersion != nil
            } catch {}
            do {
                let zygisk = try await adb.runADB(["-s", runtime.serial, "shell", "getprop", "persist.sys.zygisk"], timeout: 5)
                let value = zygisk.stdout.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                zygiskEnabled = value == "1" || value == "true"
            } catch {}
        }
        return RootStatus(
            isRooted: rooted,
            magiskVersion: magiskVersion,
            zygiskEnabled: zygiskEnabled,
            shellAutoGranted: shellAutoGranted,
            ramdiskBackupExists: backupExists
        )
    }

    private func runningSerial(_ name: String) async throws -> String {
        guard let found = try await adb.mapRunningAVDs()[name] else { throw NexusDroidError.avdNotRunning(name) }
        return found.serial
    }

    /// Lightweight, kernel-verified running-emulator PID lookup for `nexus.paste.interop.v1` (R15-P1-03):
    /// 1) Verifies `proc_pidinfo` `pbi_uid == geteuid()` and `proc_pidpath` is `qemu-system*`/`emulator*`.
    /// 2) Reads `avd/running/pid_<pid>.ini` directly in O(1) (`< 5ms`) to bind `(avdName, port.serial)` without scanning all AVDs.
    /// 3) Falls back to `ps -p <pid> -o command=` (supporting `-avd`, `@<avdName>`, `<name>.avd/userdata*`) + case-insensitive APFS lookup.
    /// 4) Fails closed (`isProtected = true`) for any external running AVD without explicit `managedByNexusDroid == true`.
    public func resolveRunningTarget(forPID pid: Int32) async -> PasteInteropTarget? {
        guard pid > 0 else { return nil }

        // 1. Kernel UID verification (prevents spoofing / cross-user targeting)
        var bsdInfo = proc_bsdinfo()
        let bsdSize = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsdInfo, bsdSize) == bsdSize,
              bsdInfo.pbi_uid == geteuid() else {
            return nil
        }

        // 2. Kernel executable path verification (`qemu-system*` or `emulator*` only)
        var pathBuf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let pathLen = proc_pidpath(pid, &pathBuf, UInt32(pathBuf.count))
        guard pathLen > 0 else { return nil }
        let execPath = pathBuf.withUnsafeBufferPointer { buf -> String in
            guard let base = buf.baseAddress else { return "" }
            return String(cString: base)
        }
        let execBase = URL(fileURLWithPath: execPath).lastPathComponent.lowercased()
        guard execBase.hasPrefix("qemu-system") || execBase == "emulator" || execBase.hasPrefix("emulator-") else {
            return nil
        }

        // 3. O(1) fast-path: inspect `avd/running/pid_<pid>.ini` directly
        if let iniMatch = Self.readRunningPIDINI(forPID: pid) {
            let isProtected = metadata.isProtectedRunningAVD(iniMatch.avdName, avdHome: paths.avdHome)
            return PasteInteropTarget(
                avdName: iniMatch.avdName,
                serial: iniMatch.serial,
                pid: pid,
                isProtected: isProtected
            )
        }

        // 4. Fallback: parse `ps -p <pid> -o command=` supporting `-avd`, `@<avdName>`, and `*.avd/...`
        guard let psRes = try? await runner.run(
            executable: "/bin/ps",
            arguments: ["-p", String(pid), "-o", "command="],
            environment: [:],
            timeout: 1
        ), psRes.succeeded else {
            return nil
        }
        let command = psRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsedName = Self.parseAVDName(fromCommandLine: command),
              (try? ProtectedAVDGuard.validateAVDName(parsedName)) != nil else {
            return nil
        }
        guard let runningMap = try? await adb.mapRunningAVDs() else { return nil }
        let resolvedEntry: (name: String, serial: String)? = {
            if let exact = runningMap[parsedName] {
                return (parsedName, exact.serial)
            }
            let lower = parsedName.lowercased()
            if let ci = runningMap.first(where: { $0.key.lowercased() == lower }) {
                return (ci.key, ci.value.serial)
            }
            return nil
        }()
        guard let resolvedEntry else { return nil }
        let isProtected = metadata.isProtectedRunningAVD(resolvedEntry.name, avdHome: paths.avdHome)
        return PasteInteropTarget(
            avdName: resolvedEntry.name,
            serial: resolvedEntry.serial,
            pid: pid,
            isProtected: isProtected
        )
    }

    /// Resolves a running AVD by name for in-process native `MirroringNSWindow` `nexus.paste.interop.v1` routing (`UX-07` Phase 2).
    public func resolveRunningTarget(forAVDName avdName: String) async -> PasteInteropTarget? {
        guard (try? ProtectedAVDGuard.validateAVDName(avdName)) != nil else {
            return nil
        }
        let running = (try? await adb.mapRunningAVDs()) ?? [:]
        let matched: (name: String, serial: String)? = {
            if let exact = running[avdName] {
                return (avdName, exact.serial)
            }
            let lower = avdName.lowercased()
            if let key = running.keys.sorted().first(where: { $0.lowercased() == lower }),
               let runtime = running[key] {
                return (key, runtime.serial)
            }
            return nil
        }()
        guard let matched else { return nil }
        let telemetry = await currentHostTelemetry()
        let pid: Int32 = telemetry[matched.name]?.pid
            ?? telemetry.first(where: { $0.key.lowercased() == matched.name.lowercased() })?.value.pid
            ?? 0
        let isProtected = metadata.isProtectedRunningAVD(matched.name, avdHome: paths.avdHome)
            || metadata.isProtectedRunningAVD(avdName, avdHome: paths.avdHome)
        return PasteInteropTarget(
            avdName: matched.name,
            serial: matched.serial,
            pid: pid,
            isProtected: isProtected
        )
    }

    internal static func parseAVDName(fromCommandLine command: String) -> String? {
        let parts = command.split(separator: " ").map(String.init)
        for (idx, part) in parts.enumerated() {
            if part == "-avd", idx + 1 < parts.count {
                let candidate = parts[idx + 1]
                if !candidate.isEmpty { return candidate }
            }
            if part.hasPrefix("-avd=") {
                let candidate = String(part.dropFirst("-avd=".count))
                if !candidate.isEmpty { return candidate }
            }
            if part.hasPrefix("@"), part.count > 1, !part.contains("/") {
                return String(part.dropFirst())
            }
            // Support both `.../Foo.avd` and `.../Foo.avd/userdata-qemu.img`
            for seg in part.split(separator: "/") where seg.hasSuffix(".avd") {
                let stem = String(seg.dropLast(".avd".count))
                if !stem.isEmpty { return stem }
            }
        }
        return nil
    }

    internal static func readRunningPIDINI(forPID pid: Int32, searchDirs: [URL]? = nil) -> (avdName: String, serial: String)? {
        let fm = FileManager.default
        let dirs = searchDirs ?? [
            fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/TemporaryItems/avd/running", isDirectory: true),
            URL(fileURLWithPath: "/tmp/android-\(NSUserName())/avd/running", isDirectory: true)
        ]
        for dir in dirs {
            let file = dir.appendingPathComponent("pid_\(pid).ini")
            var st = stat()
            guard lstat(file.path, &st) == 0,
                  (st.st_mode & S_IFMT) == S_IFREG,
                  st.st_uid == geteuid(),
                  st.st_size > 0, st.st_size <= 65_536,
                  let text = try? String(contentsOf: file, encoding: .utf8) else {
                continue
            }
            var map: [String: String] = [:]
            for line in text.components(separatedBy: .newlines) {
                if let eq = line.firstIndex(of: "=") {
                    let k = String(line[..<eq]).trimmingCharacters(in: .whitespaces)
                    let v = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
                    map[k] = v
                }
            }
            guard let portStr = map["port.serial"], let port = Int(portStr), port > 0 else { continue }
            var avdName = map["avd.name"] ?? map["avd.id"]
            if (avdName == nil || avdName?.isEmpty == true), let dirVal = map["avd.dir"] {
                avdName = parseAVDName(fromCommandLine: dirVal)
            }
            if let avdName, !avdName.isEmpty, (try? ProtectedAVDGuard.validateAVDName(avdName)) != nil {
                return (avdName, "emulator-\(port)")
            }
        }
        return nil
    }

    private func checkedHostTelemetry() async -> [String: HostProcessTelemetry]? {
        guard let result = try? await runner.run(executable: "/bin/ps", arguments: ["-axo", "pid=,rss=,%cpu=,command="], environment: [:], timeout: 10),
              result.succeeded else {
            return nil
        }
        var answer: [String: HostProcessTelemetry] = [:]
        for line in result.stdout.split(whereSeparator: \.isNewline) {
            let text = String(line)
            let fields = text.split(maxSplits: 3, whereSeparator: \.isWhitespace)
            guard fields.count == 4, let pid = Int32(fields[0]), let rssKB = Double(fields[1]), let cpu = Double(fields[2]) else { continue }
            let command = String(fields[3])
            let lowerCmd = command.lowercased()
            guard lowerCmd.contains("qemu-system") || lowerCmd.contains("emulator") else { continue }
            let rssMB = rssKB / 1024.0
            var matchedName: String?
            let parts = command.split(separator: " ")
            for (idx, part) in parts.enumerated() {
                if part == "-avd", idx + 1 < parts.count {
                    matchedName = String(parts[idx + 1])
                    break
                }
                if part.hasSuffix(".avd") {
                    matchedName = part.replacingOccurrences(of: ".avd", with: "").split(separator: "/").last.map(String.init)
                    break
                }
            }
            if let name = matchedName, !name.isEmpty {
                if let existing = answer[name], existing.rssMB >= rssMB {
                    continue
                }
                let physMB = Self.physicalFootprintMB(forPID: pid) ?? rssMB
                answer[name] = HostProcessTelemetry(pid: pid, rssMB: rssMB, physFootprintMB: physMB, cpuPercent: cpu)
            }
        }
        return answer
    }

    private func hostTelemetry() async -> [String: HostProcessTelemetry] {
        await checkedHostTelemetry() ?? [:]
    }

    private func recentFatalLogSummary(for name: String) -> String? {
        let url = paths.appSupportDir.appendingPathComponent("logs", isDirectory: true).appendingPathComponent(name + ".log")
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: url.path),
              let modified = attrs[.modificationDate] as? Date,
              Date().timeIntervalSince(modified) <= 120,
              let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let fatal = text.split(whereSeparator: \.isNewline).map(String.init).last(where: { line in
            let lower = line.lowercased()
            return line.uppercased().contains("ERROR |")
                || lower.contains("segmentation fault")
                || lower.contains("abort")
                || lower.contains("kvm")
                || lower.contains("failed to initialize")
        })
        return fatal.map(SecretRedactor.redact)
    }

    private func cleanupStalePIDFiles() {
        let fm = FileManager.default
        let myUID = getuid()
        let dirs = [
            fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/TemporaryItems/avd/running", isDirectory: true),
            URL(fileURLWithPath: "/tmp/android-\(NSUserName())/avd/running", isDirectory: true)
        ]
        for dir in dirs {
            guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { continue }
            for file in files where file.lastPathComponent.hasPrefix("pid_") && file.pathExtension == "ini" {
                var st = stat()
                guard lstat(file.path, &st) == 0,
                      (st.st_mode & S_IFMT) == S_IFREG,
                      st.st_uid == myUID else {
                    continue
                }
                let stem = file.deletingPathExtension().lastPathComponent
                let rawPID = String(stem.dropFirst("pid_".count))
                guard let pid = Int32(rawPID), pid > 1, Darwin.kill(pid, 0) != 0 && errno == ESRCH else { continue }
                _ = Darwin.unlink(file.path)
            }
        }
    }

    private func checkedCurrentHostTelemetry() async -> [String: HostProcessTelemetry]? {
        if let override = liveTelemetryOverride {
            return await override()
        }
        return await checkedHostTelemetry()
    }

    private func currentHostTelemetry() async -> [String: HostProcessTelemetry] {
        await checkedCurrentHostTelemetry() ?? [:]
    }

    @discardableResult
    private func sendSignal(_ pid: Int32, _ sig: Int32) -> Int32 {
        if let handler = processSignalHandler {
            return handler(pid, sig)
        }
        return kill(pid, sig)
    }

    private var runtimeStateDir: URL {
        paths.appSupportDir.appendingPathComponent("state", isDirectory: true)
    }

    private func markerURL(prefix: String, avdName: String) -> URL {
        runtimeStateDir.appendingPathComponent("\(prefix)-\(avdName).pid")
    }

    private func writePIDMarker(prefix: String, avdName: String, pid: Int32?) {
        let fm = FileManager.default
        if !fm.fileExists(atPath: runtimeStateDir.path) {
            try? fm.createDirectory(at: runtimeStateDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let url = markerURL(prefix: prefix, avdName: avdName)
        let ts = Int(Date().timeIntervalSince1970)
        let content = "\(pid ?? 0):\(ts)"
        try? Data(content.utf8).write(to: url, options: .atomic)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func readPIDMarker(prefix: String, avdName: String) -> (exists: Bool, pid: Int32?, timestamp: TimeInterval?) {
        let url = markerURL(prefix: prefix, avdName: avdName)
        guard FileManager.default.fileExists(atPath: url.path) else { return (false, nil, nil) }
        let raw = (try? String(contentsOf: url, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let fileMTime = (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date)?.timeIntervalSince1970
        let parts = raw.split(separator: ":", maxSplits: 1).map(String.init)
        if parts.count == 2 {
            let parsedPID = Int32(parts[0]).flatMap { $0 > 0 ? $0 : nil }
            let parsedTS = TimeInterval(parts[1]) ?? fileMTime
            return (true, parsedPID, parsedTS)
        }
        let parsedPID = Int32(raw).flatMap { $0 > 0 ? $0 : nil }
        return (true, parsedPID, fileMTime)
    }

    private func removePIDMarker(prefix: String, avdName: String) {
        try? FileManager.default.removeItem(at: markerURL(prefix: prefix, avdName: avdName))
    }

    private func isStopping(_ name: String, livePID: Int32? = nil) -> Bool {
        let inMem = stateLock.withLock { stoppingAVDs.contains(name) }
        if inMem { return true }
        let marker = readPIDMarker(prefix: "stopping", avdName: name)
        guard marker.exists else { return false }
        let now = Date().timeIntervalSince1970
        if let markerPID = marker.pid, markerPID > 0 {
            if let livePID {
                if markerPID == livePID { return true }
                // A brand-new QEMU PID replaced an old crashed stop marker; clean stale marker.
                removePIDMarker(prefix: "stopping", avdName: name)
                return false
            }
            if liveTelemetryOverride == nil && kill(markerPID, 0) != 0 && errno == ESRCH {
                removePIDMarker(prefix: "stopping", avdName: name)
                return false
            }
            if let ts = marker.timestamp, (now - ts) > max(stoppingMarkerTTLSeconds * 4, 120) {
                removePIDMarker(prefix: "stopping", avdName: name)
                return false
            }
            return true
        }
        // PID-less stopping marker expires automatically after short TTL so a crashed process
        // can never permanently shadow future starts (R10-P2-01).
        if let ts = marker.timestamp, (now - ts) > stoppingMarkerTTLSeconds {
            removePIDMarker(prefix: "stopping", avdName: name)
            return false
        }
        if marker.timestamp == nil {
            removePIDMarker(prefix: "stopping", avdName: name)
            return false
        }
        return livePID != nil
    }

    private func setStopping(_ name: String, _ stopping: Bool, pid: Int32? = nil) {
        stateLock.withLock {
            if stopping { stoppingAVDs.insert(name) } else { stoppingAVDs.remove(name) }
        }
        if stopping {
            writePIDMarker(prefix: "stopping", avdName: name, pid: pid)
        } else {
            removePIDMarker(prefix: "stopping", avdName: name)
        }
    }

    private func markSeenRunning(_ name: String, pid: Int32) {
        stateLock.withLock { seenRunningPIDs[name] = pid }
        writePIDMarker(prefix: "running", avdName: name, pid: pid)
    }

    private func wasSeenRunning(_ name: String, pid: Int32) -> Bool {
        if stateLock.withLock({ seenRunningPIDs[name] == pid }) {
            return true
        }
        let marker = readPIDMarker(prefix: "running", avdName: name)
        return marker.exists && marker.pid == pid
    }

    private func clearSeenRunning(_ name: String) {
        stateLock.withLock { _ = seenRunningPIDs.removeValue(forKey: name) }
        removePIDMarker(prefix: "running", avdName: name)
    }

    private func clearSeenRunningIfMatches(_ name: String, pid: Int32) {
        let shouldClearMarker: Bool = stateLock.withLock {
            if seenRunningPIDs[name] == pid {
                seenRunningPIDs.removeValue(forKey: name)
                return true
            }
            return seenRunningPIDs[name] == nil
        }
        if shouldClearMarker {
            let marker = readPIDMarker(prefix: "running", avdName: name)
            if !marker.exists || marker.pid == nil || marker.pid == pid {
                removePIDMarker(prefix: "running", avdName: name)
            }
        }
    }
}
