import Darwin
import Foundation
import NexusDroidCore

// MARK: - Errors

enum CLIError: Error, LocalizedError {
    case usage(String)
    case failure(String)

    var errorDescription: String? {
        switch self {
        case .usage(let message): return message
        case .failure(let message): return message
        }
    }
}

// MARK: - Output

enum Output {
    static func json<T: Encodable>(_ value: T) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(value)
        FileHandle.standardOutput.write(data)
        print("")
    }

    static func error(_ message: String) {
        let redacted = SecretRedactor.redact(message)
        FileHandle.standardError.write(Data((redacted + "\n").utf8))
    }

    static func padded(_ value: String, _ width: Int) -> String {
        value.count >= width ? value : value + String(repeating: " ", count: width - value.count)
    }
}

// MARK: - Argument parsing

final class Args: @unchecked Sendable {
    var tokens: [String]

    init(tokens: [String]) {
        self.tokens = tokens
    }

    var isEmpty: Bool { tokens.isEmpty }

    func flag(_ names: String...) -> Bool {
        for name in names {
            if let index = tokens.firstIndex(of: name) {
                tokens.remove(at: index)
                return true
            }
        }
        return false
    }

    func option(_ names: [String]) -> String? {
        for name in names {
            if let index = tokens.firstIndex(where: { $0 == name || $0.hasPrefix(name + "=") }) {
                let token = tokens.remove(at: index)
                if let equals = token.firstIndex(of: "=") {
                    return String(token[token.index(after: equals)...])
                }
                guard index < tokens.count else { return "" }
                return tokens.remove(at: index)
            }
        }
        return nil
    }

    func option(_ names: String...) -> String? {
        option(names)
    }

    func next() -> String? {
        tokens.isEmpty ? nil : tokens.removeFirst()
    }

    func requireNext(_ label: String) throws -> String {
        guard let value = next(), !value.isEmpty else {
            throw CLIError.usage("Missing \(label).")
        }
        return value
    }

    /// Strictly rejects any unconsumed flags or unexpected tokens (RELEASE-P2-01).
    func ensureEmpty(_ context: String) throws {
        guard tokens.isEmpty else {
            let unexpected = tokens.joined(separator: " ")
            throw CLIError.usage("Unexpected argument(s) for '\(context)': \(unexpected)")
        }
    }

    /// Consumes remaining positional tokens while rejecting unexpected option-like tokens.
    func positionalRest(_ context: String) throws -> [String] {
        if let unknown = tokens.first(where: {
            $0.hasPrefix("--") || ($0.hasPrefix("-") && $0 != "-")
        }) {
            throw CLIError.usage("Unknown option '\(unknown)' for '\(context)'.")
        }
        defer { tokens.removeAll() }
        return tokens
    }
}

// MARK: - Codable payloads

struct ActionResult: Codable {
    var ok: Bool = true
    var action: String
    var avd: String?
    var message: String?
}

struct StopAllReport: Codable {
    struct Failure: Codable {
        var name: String
        var error: String
    }

    var ok: Bool = true
    var stopped: [String]
    var skippedProtected: [String]
    var failed: [Failure]
}

struct DeleteReport: Codable {
    var ok: Bool = true
    var avd: String
    var deleted: Bool
}

struct MuMuEntry: Codable {
    var vmKey: String
    var vmName: String
    var hardwareSummary: String
    var identity: DeviceIdentity
}

struct IMEIReport: Codable {
    var imei: String
    var valid: Bool
}

struct IdentityApplyReport: Codable {
    var ok: Bool = true
    var avd: String
    var identity: DeviceIdentity
}

struct RootOperationReport: Codable {
    var ok: Bool = true
    var avd: String
    var operations: [String]
    var ramdiskPath: String?
    var status: RootStatus?
}

struct ProxyNodeView: Codable {
    var name: String
    var type: String
    var hasDialerProxy: Bool
    var residential: Bool
    var groupA: Bool
    var groupB: Bool
}

struct ProxyBindReport: Codable {
    var ok: Bool = true
    var avd: String
    var node: String
    var fallback: String?
    var lockdown: Bool
    var alignedCity: String?
    var egress: EgressStatus?
}

struct PacketCaptureReport: Codable {
    var ok: Bool = true
    var avd: String
    var enabled: Bool
    var host: String?
    var port: Int?
}

struct CAInstallReport: Codable {
    var ok: Bool = true
    var avd: String
    var hash: String
    var label: String
}

struct GPSReport: Codable {
    var ok: Bool = true
    var avd: String
    var latitude: Double
    var longitude: Double
    var city: String?
}

struct NetworkReport: Codable {
    var ok: Bool = true
    var avd: String
    var profile: String
}

struct SnapshotActionReport: Codable {
    var ok: Bool = true
    var action: String
    var avd: String
    var tag: String
}

struct APKInstallReport: Codable {
    var ok: Bool = true
    var avd: String
    var installed: [String]
}

struct ScreenshotReport: Codable {
    var ok: Bool = true
    var avd: String
    var path: String
}

struct ClipboardReport: Codable {
    var avd: String
    var text: String
}

struct HardwareActionReport: Codable {
    var ok: Bool = true
    var action: String
    var avd: String
}

struct RecordingStartReport: Codable {
    var ok: Bool = true
    var avd: String
    var pid: Int32
}

struct RecordingStopReport: Codable {
    var ok: Bool = true
    var avd: String
    var path: String
}

struct ManualProxyBindReport: Codable {
    var ok: Bool = true
    var avd: String
    var scheme: String
    var host: String
    var port: Int
    var username: String?
    var city: String?
    var egress: EgressStatus
}

struct LogcatReport: Codable {
    var avd: String
    var lines: Int
    var filter: String?
    var output: String
}

struct TileReport: Codable {
    var ok: Bool = true
    var tiled: Int
    var accessibilityGranted: Bool
    var warning: String?
}

struct ProtectionReport: Codable {
    var ok: Bool = true
    var avd: String
    var protected: Bool
}

// MARK: - CLI

@MainActor
enum CLI {
    static let version = NexusDroidVersion.current

    static func run(_ args: Args, json: Bool) async throws -> Int32 {
        guard let command = args.next() else {
            printHelp()
            return 0
        }

        switch command {
        case "help", "--help", "-h":
            try args.ensureEmpty("help")
            printHelp()
            return 0
        case "--version", "-v", "version":
            try args.ensureEmpty("version")
            print("nexus-droid \(version)")
            return 0
        case "doctor":
            return try await doctor(args: args, json: json)
        case "list":
            return try await list(args: args, json: json)
        case "create":
            return try await create(args: args, json: json)
        case "rename":
            return try await rename(args: args, json: json)
        case "start":
            return try await start(args: args, json: json)
        case "stop":
            return try await stop(args: args, json: json)
        case "stop-all":
            return try await stopAll(args: args, json: json)
        case "clone":
            return try await clone(args: args, json: json)
        case "delete":
            return try await delete(args: args, json: json)
        case "key":
            return try await key(args: args, json: json)
        case "input-text":
            return try await inputText(args: args, json: json)
        case "record":
            return try await record(args: args, json: json)
        case "hardware", "keyboard":
            return try await hardware(args: args, json: json)
        case "identity":
            return try await identity(args: args, json: json)
        case "root":
            return try await root(args: args, json: json)
        case "proxy":
            return try await proxy(args: args, json: json)
        case "clipboard":
            return try await clipboard(args: args, json: json)
        case "gps":
            return try await gps(args: args, json: json)
        case "network":
            return try await network(args: args, json: json)
        case "snapshot":
            return try await snapshot(args: args, json: json)
        case "apk":
            return try await apk(args: args, json: json)
        case "screenshot":
            return try await screenshot(args: args, json: json)
        case "logcat":
            return try await logcat(args: args, json: json)
        case "tile":
            return try await tile(args: args, json: json)
        case "protect":
            return try await protect(args: args, json: json)
        case "verify":
            return try await verify(args: args, json: json)
        case "mcp":
            return try await mcp(args: args, json: json)
        default:
            throw CLIError.usage("Unknown command '\(command)'.")
        }
    }

    // MARK: Doctor

    private static func doctor(args: Args, json: Bool) async throws -> Int32 {
        try args.ensureEmpty("doctor")
        let service = NexusDroidService()
        let report = service.runDoctor()
        if json {
            try Output.json(report)
        } else {
            print("Nexus Droid Doctor")
            for check in report.checks {
                print("  \(check.ok ? "✓" : "✗") \(Output.padded(check.name, 18)) \(check.detail)")
            }
            print("")
            print("Installed system images (\(report.installedImages.count)):")
            if report.installedImages.isEmpty {
                print("  (none)")
            } else {
                for image in report.installedImages {
                    print("  \(image.isInstalled ? "✓" : "·") \(image.packageID)")
                }
            }
            print("")
            print("Protected AVDs: \(report.protectedAVDs.joined(separator: ", "))")
            print("")
            print("SDK ready: \(report.sdkReady ? "yes" : "no")")
            print("JBR detected: \(report.jbrDetected ? "yes" : "no")")
            print("Protected AVD states (\(report.protectedAVDStates.count)):")
            if report.protectedAVDStates.isEmpty {
                print("  (none)")
            } else {
                for state in report.protectedAVDStates {
                    print("  \(state.name) [\(state.protectionState)]")
                    print("    config.ini SHA-256: \(state.iniSHA256 ?? "missing")")
                    print("    config SHA-256: \(state.configSHA256 ?? "missing")")
                }
            }
            print("Overall: \(report.allCriticalOK ? "OK" : "ATTENTION NEEDED")")
        }
        return 0
    }

    // MARK: Listing

    private static func list(args: Args, json: Bool) async throws -> Int32 {
        try args.ensureEmpty("list")
        let service = NexusDroidService()
        let instances = try await service.listInstances()
        if json {
            try Output.json(instances)
            return 0
        }
        guard !instances.isEmpty else {
            print("No AVDs found.")
            return 0
        }
        print(
            Output.padded("NAME", 28)
                + Output.padded("STATE", 9)
                + Output.padded("SERIAL", 16)
                + Output.padded("API", 5)
                + Output.padded("RESOLUTION", 18)
                + Output.padded("RAM", 8)
                + "PROTECTED"
        )
        for instance in instances {
            print(
                Output.padded(instance.name, 28)
                    + Output.padded(instance.state.rawValue, 9)
                    + Output.padded(instance.adbSerial ?? "-", 16)
                    + Output.padded(String(instance.hardware.apiLevel), 5)
                    + Output.padded(instance.hardware.resolutionSummary, 18)
                    + Output.padded("\(instance.hardware.ramMB)MB", 8)
                    + (instance.isProtected ? "yes" : "no")
            )
        }
        return 0
    }

    // MARK: Creation

    private static func create(args: Args, json: Bool) async throws -> Int32 {
        if args.flag("--help") || args.flag("-h") {
            printHelp()
            return 0
        }
        let name = try args.requireNext("AVD name")
        let customDisplayName = args.option(["--display-name"])

        let scenario: ScenarioPreset
        if let raw = args.option(["--preset"]) {
            guard let parsed = ScenarioPreset(rawValue: raw) else {
                throw CLIError.usage(
                    "Unknown preset '\(raw)'. Choose from: \(ScenarioPreset.allCases.map(\.rawValue).joined(separator: ", "))."
                )
            }
            scenario = parsed
        } else {
            scenario = .lightweightGoogle
        }

        var hardware = scenario.defaultHardware
        if let value = try intOption(args, ["--api"], label: "API level") { hardware.apiLevel = value }
        if let value = try intOption(args, ["--cpu"], label: "CPU cores") { hardware.cpuCores = value }
        if let value = try intOption(args, ["--ram"], label: "RAM (MB)") { hardware.ramMB = value }
        if let value = try intOption(args, ["--width"], label: "screen width") { hardware.screenWidth = value }
        if let value = try intOption(args, ["--height"], label: "screen height") { hardware.screenHeight = value }
        if let value = try intOption(args, ["--dpi"], label: "DPI") { hardware.screenDPI = value }

        let devicePresetID = args.option(["--device-preset"])
        let muMuKey = args.option(["--import-mumu"])
        let proxyNode = args.option(["--proxy-node"])
        let cityRaw = args.option(["--city"])
        let provision = args.flag("--provision")
        let prebuiltClash = args.option(["--prebuilt-clash"]).map(expandPath)
        let noRoot = args.flag("--no-root")
        let rollbackOnFailure = args.flag("--rollback-on-failure")

        try args.ensureEmpty("create")

        if devicePresetID != nil, muMuKey != nil {
            throw CLIError.usage("Use either --device-preset or --import-mumu, not both.")
        }
        if !provision, prebuiltClash != nil || noRoot || rollbackOnFailure {
            throw CLIError.usage(
                "--prebuilt-clash, --no-root and --rollback-on-failure require --provision."
            )
        }

        let service = NexusDroidService()

        var identity: DeviceIdentity?
        if let muMuKey {
            let entries = try service.importMuMuBackup()
            guard let entry = entries.first(where: { $0.vmKey == muMuKey }) else {
                let available = entries.map(\.vmKey).joined(separator: ", ")
                throw CLIError.usage(
                    "MuMu VM key '\(muMuKey)' not found. Available: \(available.isEmpty ? "(none)" : available)."
                )
            }
            identity = entry.identity
        }
        if let devicePresetID {
            guard let preset = DeviceIdentityEngine.presetLibrary.first(where: {
                $0.id == devicePresetID || $0.model.caseInsensitiveCompare(devicePresetID) == .orderedSame
            }) else {
                let available = DeviceIdentityEngine.presetLibrary.map(\.id).joined(separator: ", ")
                throw CLIError.usage("Unknown device preset '\(devicePresetID)'. Available: \(available).")
            }
            identity = DeviceIdentityEngine.generateRandomIdentity(from: preset)
        }

        var city: CityGPSPreset?
        if let cityRaw { city = try parseCity(cityRaw) }

        if let proxyNode {
            if let nodes = try? service.listHostClashProxies(), !nodes.isEmpty,
               !nodes.contains(where: { $0.name == proxyNode }) {
                throw NexusDroidError.proxyNodeNotFound(proxyNode)
            }
        }

        let request = AVDCreationRequest(
            name: name,
            displayName: customDisplayName,
            scenario: scenario,
            hardware: hardware,
            deviceIdentity: identity,
            boundProxyNode: proxyNode,
            boundCityPreset: city
        )

        if provision {
            let options = ProvisioningOptions(
                enableRoot: !noRoot,
                prebuiltClashConfigPath: prebuiltClash?.path,
                rollbackOnFailure: rollbackOnFailure
            )
            let report = try await service.provisionInstance(request, options: options)
            if json {
                try Output.json(report)
            } else {
                printProvisioningReport(report)
            }
            return report.succeeded ? 0 : 1
        }

        let instance = try await service.createInstance(request)

        if json {
            try Output.json(instance)
        } else {
            print("Created AVD '\(instance.name)'")
            print("  Scenario: \(instance.metadata.scenario.rawValue)")
            print(
                "  Hardware: Android \(instance.hardware.apiLevel) · \(instance.hardware.cpuCores) vCPU · "
                    + "\(instance.hardware.ramMB) MB RAM · \(instance.hardware.resolutionSummary)"
            )
            if let identity = instance.metadata.deviceIdentity {
                print("  Identity: \(identity.displayTitle) (IMEI \(identity.imei))")
            }
            if let node = instance.metadata.boundProxyNode {
                print("  Proxy node: \(node)")
            }
            if let boundCity = instance.metadata.boundCityPreset {
                print("  City: \(boundCity.displayName)")
            }
        }
        return 0
    }

    // MARK: Lifecycle

    private static func start(args: Args, json: Bool) async throws -> Int32 {
        let name = try args.requireNext("AVD name")
        let cold = args.flag("--cold")
        let headless = args.flag("--headless")
        let proxy = args.option(["--proxy"])
        let noWait = args.flag("--no-wait")
        let noIsolatedRamdisk = args.flag("--no-isolated-ramdisk")
        try args.ensureEmpty("start")

        let service = NexusDroidService()
        let instance = try await service.startInstance(
            avdName: name,
            coldBoot: cold,
            headless: headless,
            httpProxy: proxy,
            waitForBoot: !noWait,
            useIsolatedRamdisk: !noIsolatedRamdisk
        )

        if json {
            try Output.json(instance)
        } else {
            print("Started '\(instance.name)' (\(instance.state.rawValue))")
            if let serial = instance.adbSerial {
                print("  Serial: \(serial)")
            }
        }
        return 0
    }

    private static func stop(args: Args, json: Bool) async throws -> Int32 {
        let name = try args.requireNext("AVD name")
        try args.ensureEmpty("stop")
        let service = NexusDroidService()
        try await service.stopInstance(avdName: name)
        if json {
            try Output.json(ActionResult(action: "stop", avd: name, message: "stopped"))
        } else {
            print("Stopped '\(name)'.")
        }
        return 0
    }

    private static func stopAll(args: Args, json: Bool) async throws -> Int32 {
        try args.ensureEmpty("stop-all")
        let service = NexusDroidService()
        let allRunning = try await service.listInstances().filter { $0.state == .running }
        let skippedProtected = allRunning.filter(\.isProtected).map(\.name)
        let running = allRunning.filter { !$0.isProtected }
        var stopped: [String] = []
        var failures: [StopAllReport.Failure] = []
        for instance in running {
            do {
                try await service.stopInstance(avdName: instance.name)
                stopped.append(instance.name)
            } catch {
                failures.append(.init(name: instance.name, error: SecretRedactor.redact(error.localizedDescription)))
            }
        }
        if json {
            try Output.json(StopAllReport(stopped: stopped, skippedProtected: skippedProtected, failed: failures))
        } else {
            for name in stopped { print("Stopped '\(name)'.") }
            for name in skippedProtected { print("Skipped protected '\(name)'.") }
            for failure in failures { Output.error("Failed to stop '\(failure.name)': \(failure.error)") }
            if stopped.isEmpty, skippedProtected.isEmpty, failures.isEmpty { print("No running AVDs.") }
        }
        return failures.isEmpty ? 0 : 1
    }

    private static func clone(args: Args, json: Bool) async throws -> Int32 {
        let source = try args.requireNext("source AVD name")
        let destination = try args.requireNext("destination AVD name")
        try args.ensureEmpty("clone")
        let service = NexusDroidService()
        let instance = try await service.cloneInstance(sourceName: source, newName: destination)
        if json {
            try Output.json(instance)
        } else {
            print("Cloned '\(source)' → '\(instance.name)'.")
        }
        return 0
    }

    private static func delete(args: Args, json: Bool) async throws -> Int32 {
        let name = try args.requireNext("AVD name")
        let confirmed = args.flag("--confirm-dangerous") || args.flag("--yes")

        try args.ensureEmpty("delete")

        guard !ProtectedAVDGuard.isProtected(name) else {
            throw NexusDroidError.protectedAVD(name)
        }
        guard confirmed else {
            throw NexusDroidError.confirmationRequired("delete \(name)")
        }

        let service = NexusDroidService()
        try await service.deleteInstance(avdName: name)
        if json {
            try Output.json(DeleteReport(avd: name, deleted: true))
        } else {
            print("Deleted '\(name)'.")
        }
        return 0
    }

    // MARK: UX Control Center

    private static func key(args: Args, json: Bool) async throws -> Int32 {
        let name = try args.requireNext("AVD name")
        let rawAction = try args.requireNext("hardware action")
        let aliases: [String: DeviceHardwareAction] = [
            "vol-up": .volumeUp,
            "vol-down": .volumeDown,
            "select-all": .selectAll,
            "dpad-up": .dpadUp,
            "dpad-down": .dpadDown,
            "dpad-left": .dpadLeft,
            "dpad-right": .dpadRight
        ]
        guard let action = aliases[rawAction] ?? DeviceHardwareAction(rawValue: rawAction) else {
            throw CLIError.usage(
                "Unknown hardware action '\(rawAction)'. Choose from: "
                    + DeviceHardwareAction.allCases.map(\.rawValue).joined(separator: ", ")
            )
        }
        try args.ensureEmpty("key")
        let service = NexusDroidService()
        try await service.sendHardwareAction(avdName: name, action: action)
        if json {
            try Output.json(HardwareActionReport(action: action.rawValue, avd: name))
        } else {
            print("Sent \(action.rawValue) to '\(name)'.")
        }
        return 0
    }

    private static func rename(args: Args, json: Bool) async throws -> Int32 {
        if args.flag("--help") || args.flag("-h") {
            printHelp()
            return 0
        }
        let name = try args.requireNext("AVD name")
        let newDisplayName = args.option(["--name", "--display-name"])
        let resetName = args.flag("--reset-name")
        let iconRaw = args.option(["--icon", "--brand-icon"])
        try args.ensureEmpty("rename")

        if newDisplayName == nil && !resetName && iconRaw == nil {
            throw CLIError.usage("Provide --name <displayName>, --reset-name, or --icon <brand|auto>.")
        }

        var customIcon: DeviceBrandIcon? = nil
        var clearIcon = false
        if let iconRaw {
            if iconRaw.lowercased() == "auto" || iconRaw.lowercased() == "default" {
                clearIcon = true
            } else if let parsed = DeviceBrandIcon(rawValue: iconRaw.lowercased()) {
                customIcon = parsed
            } else {
                let choices = DeviceBrandIcon.allCases.map(\.rawValue).joined(separator: ", ")
                throw CLIError.usage("Unknown brand icon '\(iconRaw)'. Choose 'auto' or one of: \(choices).")
            }
        }

        let service = NexusDroidService()
        let current = try await instance(service, named: name)
        let targetName: String? = resetName ? nil : (newDisplayName ?? current.metadata.displayName)
        let updated = try await service.updateDisplayBranding(
            avdName: name,
            displayName: targetName,
            customBrandIcon: customIcon,
            clearCustomBrandIcon: clearIcon
        )
        if json {
            try Output.json(updated)
        } else {
            print("Updated '\(updated.name)': displayName='\(updated.effectiveDisplayName)', brandIcon=\(updated.effectiveBrandIcon.displayName)")
        }
        return 0
    }

    private static func inputText(args: Args, json: Bool) async throws -> Int32 {
        let name = try args.requireNext("AVD name")
        let text = try args.requireNext("input text")
        try args.ensureEmpty("input-text")
        let service = NexusDroidService()
        try await service.inputHostText(avdName: name, text: text)
        if json {
            try Output.json(ActionResult(action: "input-text", avd: name, message: "\(text.count) characters"))
        } else {
            print("Input \(text.count) characters on '\(name)'.")
        }
        return 0
    }

    private static func record(args: Args, json: Bool) async throws -> Int32 {
        let subcommand = try args.requireNext("record subcommand (start|stop)")
        let name = try args.requireNext("AVD name")
        let service = NexusDroidService()
        switch subcommand {
        case "start":
            let limit = try intOption(args, ["--limit"], label: "recording time limit") ?? 180
            try args.ensureEmpty("record start")
            let pid = try await service.startScreenRecording(avdName: name, timeLimitSeconds: limit)
            if json {
                try Output.json(RecordingStartReport(avd: name, pid: pid))
            } else {
                print("Started screen recording on '\(name)' (pid \(pid)).")
            }
            return 0

        case "stop":
            let output = args.option(["--output"]) ?? "~/Movies/nexus_droid_rec.mp4"
            try args.ensureEmpty("record stop")
            let url = try await service.stopScreenRecording(avdName: name, saveTo: expandPath(output))
            if json {
                try Output.json(RecordingStopReport(avd: name, path: url.path))
            } else {
                print(url.path)
            }
            return 0

        default:
            throw CLIError.usage("Unknown record subcommand '\(subcommand)'. Choose from: start, stop.")
        }
    }

    private static func hardware(args: Args, json: Bool) async throws -> Int32 {
        let name = try args.requireNext("AVD name")
        let raw: String
        if let option = args.option(["--keyboard"]) {
            raw = option
        } else if args.tokens.first == "on" || args.tokens.first == "off" {
            raw = args.next() ?? ""
        } else {
            throw CLIError.usage("Provide --keyboard on|off (or keyboard <avd> on|off).")
        }
        guard let enabled = ["on": true, "off": false][raw.lowercased()] else {
            throw CLIError.usage("Keyboard state must be on or off.")
        }
        try args.ensureEmpty("hardware")
        let service = NexusDroidService()
        try service.enableHardwareKeyboard(avdName: name, enabled: enabled)
        if json {
            try Output.json(ActionResult(action: "hardware-keyboard", avd: name, message: enabled ? "on" : "off"))
        } else {
            print("Hardware keyboard \(enabled ? "enabled" : "disabled") for '\(name)'.")
        }
        return 0
    }

    // MARK: Identity

    private static func identity(args: Args, json: Bool) async throws -> Int32 {
        let subcommand = try args.requireNext("identity subcommand (presets|show|generate-imei|import-mumu|apply)")
        let service = NexusDroidService()

        switch subcommand {
        case "presets":
            let brand = args.option(["--brand"])
            let region = args.option(["--region"])
            let query = args.option(["--search", "--query"]) ?? ""
            try args.ensureEmpty("identity presets")
            let presets = DeviceIdentityEngine.searchPresets(query: query, brand: brand, region: region)
            if json {
                try Output.json(presets)
            } else {
                print("Device Model Presets (\(presets.count) matching / \(DeviceIdentityEngine.presetLibrary.count) total across \(DeviceIdentityEngine.availableBrands.count) brands)")
                for preset in presets {
                    print("  \(Output.padded(preset.id, 30)) \(Output.padded(preset.brand, 10)) \(Output.padded(preset.series, 14)) \(Output.padded(preset.model, 14)) \(Output.padded(preset.region, 8)) \(preset.displayName)")
                }
            }
            return 0

        case "show":
            let name = try args.requireNext("AVD name")
            try args.ensureEmpty("identity show")
            let instance = try await instance(service, named: name)
            guard let identity = instance.metadata.deviceIdentity else {
                throw CLIError.failure(
                    "No device identity stored for '\(name)'. Use 'nexus-droid identity apply \(name) --preset <id>'."
                )
            }
            if json {
                try Output.json(identity)
            } else {
                printIdentity(identity)
            }
            return 0

        case "generate-imei":
            let tac = args.option(["--tac"]) ?? "35678911"
            try args.ensureEmpty("identity generate-imei")
            let imei = DeviceIdentityEngine.generateValidIMEI(tacPrefix: tac)
            if json {
                try Output.json(IMEIReport(imei: imei, valid: DeviceIdentityEngine.isValidLuhn(imei)))
            } else {
                print(imei)
            }
            return 0

        case "import-mumu":
            let file = args.option(["--file"])
            let url = file.map(expandPath)
            try args.ensureEmpty("identity import-mumu")
            let entries = try service.importMuMuBackup(from: url)
            let payload = entries.map {
                MuMuEntry(vmKey: $0.vmKey, vmName: $0.vmName, hardwareSummary: $0.hardwareSummary, identity: $0.identity)
            }
            if json {
                try Output.json(payload)
            } else {
                guard !payload.isEmpty else {
                    print("No MuMu VMs found.")
                    return 0
                }
                for entry in payload {
                    print("\(entry.vmKey)  \(entry.vmName)")
                    print("  Hardware: \(entry.hardwareSummary)")
                    print("  Identity: \(entry.identity.displayTitle) · IMEI \(entry.identity.imei)")
                }
            }
            return 0

        case "apply":
            let name = try args.requireNext("AVD name")
            let presetID = args.option(["--preset"])
            let muMuKey = args.option(["--import-mumu"])
            let imei = args.option(["--imei"])
            let localeRaw = args.option(["--locale"])
            if let localeRaw {
                let norm = localeRaw.trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                    .replacingOccurrences(of: "_", with: "-")
                guard ["en", "en-us", "zh", "zh-cn", "zh-hans"].contains(norm) else {
                    throw CLIError.usage("Display text language is strictly limited to 'en-US' or 'zh-CN' (got '\(localeRaw)').")
                }
            }

            try args.ensureEmpty("identity apply")

            if presetID != nil, muMuKey != nil {
                throw CLIError.usage("Use either --preset or --import-mumu, not both.")
            }

            let existing = try await instance(service, named: name).metadata.deviceIdentity
            var resolved: DeviceIdentity?

            if let presetID {
                guard let preset = DeviceIdentityEngine.presetLibrary.first(where: {
                    $0.id == presetID || $0.model.caseInsensitiveCompare(presetID) == .orderedSame
                }) else {
                    throw CLIError.usage("Unknown device preset '\(presetID)'. Run 'nexus-droid identity presets' to list all \(DeviceIdentityEngine.presetLibrary.count) models across \(DeviceIdentityEngine.availableBrands.count) brands.")
                }
                resolved = DeviceIdentityEngine.generateRandomIdentity(from: preset)
            } else if let muMuKey {
                let entries = try service.importMuMuBackup()
                guard let entry = entries.first(where: { $0.vmKey == muMuKey }) else {
                    let available = entries.map(\.vmKey).joined(separator: ", ")
                    throw CLIError.usage(
                        "MuMu VM key '\(muMuKey)' not found. Available: \(available.isEmpty ? "(none)" : available)."
                    )
                }
                resolved = entry.identity
            } else {
                resolved = existing
            }

            if let imei {
                guard DeviceIdentityEngine.isValidLuhn(imei) else {
                    throw CLIError.usage("IMEI '\(imei)' failed the Luhn checksum.")
                }
                if resolved == nil {
                    resolved = DeviceIdentityEngine.generateRandomIdentity(from: DeviceIdentityEngine.presetLibrary[0])
                }
                resolved?.imei = imei
            }

            guard let final = resolved else {
                throw CLIError.usage(
                    "No identity to apply. Provide --preset <id>, --import-mumu <vmKey>, or --imei <imei>."
                )
            }

            var effective = final
            effective.allowNonDefaultLocale = false
            effective.locale = DeviceIdentity.normalizedDisplayLocale(
                localeRaw ?? effective.locale,
                allowNonDefault: false
            )

            try await service.applyIdentity(avdName: name, identity: effective)
            if json {
                try Output.json(IdentityApplyReport(avd: name, identity: effective))
            } else {
                print("Applied identity to '\(name)'.")
                printIdentity(effective)
            }
            return 0

        default:
            throw CLIError.usage("Unknown identity subcommand '\(subcommand)'.")
        }
    }

    // MARK: Root

    private static func root(args: Args, json: Bool) async throws -> Int32 {
        let name = try args.requireNext("AVD name")
        let grantShell = args.flag("--grant-shell")
        let inspect = args.flag("--inspect")
        let zygiskRaw = args.option(["--zygisk"])
        let module = args.option(["--install-module"])
        let frida = args.option(["--install-frida"])
        let confirmed = args.flag("--confirm-dangerous")

        var zygiskEnabled: Bool?
        if let zygiskRaw {
            switch zygiskRaw.lowercased() {
            case "on", "true", "1": zygiskEnabled = true
            case "off", "false", "0": zygiskEnabled = false
            default: throw CLIError.usage("--zygisk expects 'on' or 'off'.")
            }
        }

        try args.ensureEmpty("root")

        let hasExplicitAction = grantShell || zygiskEnabled != nil || module != nil || frida != nil
        let wantsRamdiskPatch = !hasExplicitAction && !inspect
        let mutatesDevice = wantsRamdiskPatch || hasExplicitAction
        if mutatesDevice && !confirmed {
            throw NexusDroidError.confirmationRequired("root \(name)")
        }

        let service = NexusDroidService()
        let instance = try await instance(service, named: name)

        var operations: [String] = []
        var ramdiskPath: String?

        if wantsRamdiskPatch {
            let url = try await service.rootInstance(avdName: name, hardware: instance.hardware)
            ramdiskPath = url.path
            operations.append("Patched ramdisk: \(url.path)")
        }
        if grantShell {
            try await service.grantShellPermanentRoot(avdName: name)
            operations.append("Granted permanent shell root.")
        }
        if let zygiskEnabled {
            try await service.setZygiskEnabled(avdName: name, enabled: zygiskEnabled)
            operations.append("Zygisk \(zygiskEnabled ? "enabled" : "disabled").")
        }
        if let module {
            let url = expandPath(module)
            try await service.installMagiskModule(avdName: name, zipURL: url)
            operations.append("Installed module: \(url.path)")
        }
        if let frida {
            let url = expandPath(frida)
            try await service.installFridaServer(avdName: name, binaryURL: url)
            operations.append("Installed Frida server: \(url.path)")
        }

        var status: RootStatus?
        if inspect {
            status = try await service.inspectRootStatus(avdName: name, hardware: instance.hardware)
        }

        if json {
            try Output.json(
                RootOperationReport(
                    avd: name,
                    operations: operations,
                    ramdiskPath: ramdiskPath,
                    status: status
                )
            )
        } else {
            for operation in operations { print(operation) }
            if let status { printRootStatus(status) }
        }
        return 0
    }

    // MARK: Proxy

    private static func proxy(args: Args, json: Bool) async throws -> Int32 {
        let subcommand = try args.requireNext("proxy subcommand (nodes|bind|bind-manual|verify-egress|capture-on|capture-off|install-ca)")
        let service = NexusDroidService()

        switch subcommand {
        case "nodes":
            let residentialOnly = args.flag("--residential-only")
            try args.ensureEmpty("proxy nodes")
            var nodes = try service.listHostClashProxies()
            if residentialOnly { nodes = nodes.filter(\.isResidentialCandidate) }
            let views = nodes.map {
                ProxyNodeView(
                    name: $0.name,
                    type: $0.type,
                    hasDialerProxy: $0.dialerProxy != nil,
                    residential: $0.isResidentialCandidate,
                    groupA: $0.isGroupARelay,
                    groupB: $0.isGroupBRelay
                )
            }
            if json {
                try Output.json(views)
            } else {
                guard !views.isEmpty else {
                    print("No proxy nodes found.")
                    return 0
                }
                print(Output.padded("NAME", 32) + Output.padded("TYPE", 12) + Output.padded("CHAIN", 10) + " FLAGS")
                for view in views {
                    var flags: [String] = []
                    if view.residential { flags.append("residential") }
                    if view.groupA { flags.append("group-a") }
                    if view.groupB { flags.append("group-b") }
                    print(
                        Output.padded(view.name, 32)
                            + Output.padded(view.type, 12)
                            + Output.padded(view.hasDialerProxy ? "chained" : "direct", 10)
                            + " "
                            + flags.joined(separator: ",")
                    )
                }
            }
            return 0

        case "bind":
            let name = try args.requireNext("AVD name")
            guard let node = args.option(["--node"]), !node.isEmpty else {
                throw CLIError.usage("Missing required --node <nodeName>.")
            }
            let fallback = args.option(["--fallback"])
            let prebuilt = args.option(["--prebuilt"]).map(expandPath)
            let lockdown = args.flag("--lockdown")
            let alignGPS = args.flag("--align-gps")
            try args.ensureEmpty("proxy bind")

            let egress = try await service.provisionVPN(
                avdName: name,
                boundNodeName: node,
                fallbackNodeName: fallback,
                prebuiltConfigURL: prebuilt,
                lockdown: lockdown
            )

            var alignedCity: String?
            if alignGPS {
                let nodes = (try? service.listHostClashProxies()) ?? []
                if let city = nodes.first(where: { $0.name == node })?.suggestedCityPreset {
                    try await service.setGPS(avdName: name, city: city)
                    alignedCity = city.rawValue
                }
            }

            if json {
                try Output.json(
                    ProxyBindReport(
                        avd: name,
                        node: node,
                        fallback: fallback,
                        lockdown: lockdown,
                        alignedCity: alignedCity,
                        egress: egress
                    )
                )
            } else {
                print("Bound '\(name)' to proxy node '\(node)'\(fallback.map { " (fallback: \($0))" } ?? "").")
                if let egress { print("Egress: \(egress.summary)") }
                if let alignedCity { print("Aligned GPS to \(alignedCity).") }
            }
            return 0

        case "bind-manual":
            let name = try args.requireNext("AVD name")
            let uri = args.option(["--uri"])
            let schemeRaw = args.option(["--scheme"])
            let host = args.option(["--host"])
            let portRaw = args.option(["--port"])
            let username = args.option(["--user"])
            let passwordEnv = args.option(["--password-env"])
            let cityRaw = args.option(["--city"])
            try args.ensureEmpty("proxy bind-manual")

            let config: ManualProxyConfig
            if let uri {
                guard schemeRaw == nil, host == nil, portRaw == nil, username == nil, passwordEnv == nil else {
                    throw CLIError.usage("Use --uri by itself, or use --scheme/--host/--port structured proxy options.")
                }
                config = try NexusDroidService.parseManualProxyURI(uri)
            } else {
                guard let schemeRaw,
                      let scheme = ManualProxyScheme(rawValue: schemeRaw.lowercased()),
                      let host, let portRaw, let port = Int(portRaw) else {
                    throw CLIError.usage("Provide --uri <socks5://...> or --scheme socks5|http --host <host> --port <port>.")
                }
                let password: String?
                if let passwordEnv {
                    guard !passwordEnv.isEmpty else { throw CLIError.usage("--password-env must name an environment variable.") }
                    password = ProcessInfo.processInfo.environment[passwordEnv]
                    guard password != nil else {
                        throw CLIError.usage("Environment variable '\(passwordEnv)' is not set.")
                    }
                } else {
                    password = nil
                }
                config = ManualProxyConfig(
                    scheme: scheme,
                    host: host,
                    port: port,
                    username: username,
                    password: password
                )
                try config.validated()
            }

            let city = try cityRaw.map(parseCity)
            let egress = try await service.provisionManualProxy(
                avdName: name,
                config: config,
                cityPreset: city,
                lockdown: true
            )
            if json {
                try Output.json(
                    ManualProxyBindReport(
                        avd: name,
                        scheme: config.scheme.rawValue,
                        host: config.host,
                        port: config.port,
                        username: config.username,
                        city: city?.rawValue,
                        egress: egress
                    )
                )
            } else {
                print("Bound '\(name)' to manual \(config.scheme.rawValue) proxy \(config.host):\(config.port).")
                if let city { print("Aligned GPS to \(city.rawValue).") }
                print("Egress: \(egress.summary)")
            }
            return 0

        case "verify-egress":
            let name = try args.requireNext("AVD name")
            try args.ensureEmpty("proxy verify-egress")
            let egress = try await service.checkEgressIP(avdName: name)
            if json {
                try Output.json(egress)
            } else {
                print("Egress: \(egress.summary)")
                if !egress.org.isEmpty { print("  Org: \(egress.org)") }
            }
            return 0

        case "capture-on":
            let name = try args.requireNext("AVD name")
            let host = args.option(["--host"]) ?? "10.0.2.2"
            let port = try intOption(args, ["--port"], label: "port") ?? 9090
            try args.ensureEmpty("proxy capture-on")
            try await service.enablePacketCapture(avdName: name, hostProxyHost: host, hostProxyPort: port)
            if json {
                try Output.json(PacketCaptureReport(avd: name, enabled: true, host: host, port: port))
            } else {
                print("Packet capture enabled for '\(name)' → \(host):\(port).")
            }
            return 0

        case "capture-off":
            let name = try args.requireNext("AVD name")
            try args.ensureEmpty("proxy capture-off")
            try await service.disablePacketCapture(avdName: name)
            if json {
                try Output.json(PacketCaptureReport(avd: name, enabled: false, host: nil, port: nil))
            } else {
                print("Packet capture disabled for '\(name)'.")
            }
            return 0

        case "install-ca":
            let name = try args.requireNext("AVD name")
            guard let cert = args.option(["--cert"]), !cert.isEmpty else {
                throw CLIError.usage("Missing required --cert <path>.")
            }
            let api = try intOption(args, ["--api"], label: "API level") ?? 33
            let confirmed = args.flag("--confirm-dangerous")
            try args.ensureEmpty("proxy install-ca")
            guard confirmed else {
                throw NexusDroidError.confirmationRequired("proxy install-ca \(name)")
            }
            let url = expandPath(cert)
            let hash = try await service.installSystemCACert(avdName: name, certURL: url, apiLevel: api)
            if json {
                try Output.json(CAInstallReport(avd: name, hash: hash, label: url.lastPathComponent))
            } else {
                print("Installed CA '\(url.lastPathComponent)' on '\(name)' (hash \(hash)).")
            }
            return 0

        default:
            throw CLIError.usage("Unknown proxy subcommand '\(subcommand)'.")
        }
    }

    // MARK: Clipboard

    private static func clipboard(args: Args, json: Bool) async throws -> Int32 {
        let subcommand = try args.requireNext("clipboard subcommand (push|pull)")
        let service = NexusDroidService()

        switch subcommand {
        case "push":
            let name = try args.requireNext("AVD name")
            let parts = try args.positionalRest("clipboard push")
            guard !parts.isEmpty else {
                throw CLIError.usage("Missing clipboard text (use '-' to read stdin).")
            }
            var text = parts.joined(separator: " ")
            if parts == ["-"] {
                text = readStdin().trimmingCharacters(in: .newlines)
            }
            try await service.pushClipboard(avdName: name, text: text)
            if json {
                try Output.json(ActionResult(action: "clipboard-push", avd: name, message: "\(text.count) characters"))
            } else {
                print("Pushed \(text.count) characters to '\(name)' clipboard.")
            }
            return 0

        case "pull":
            let name = try args.requireNext("AVD name")
            try args.ensureEmpty("clipboard pull")
            let text = try await service.pullClipboard(avdName: name)
            if json {
                try Output.json(ClipboardReport(avd: name, text: text))
            } else {
                print(text)
            }
            return 0

        default:
            throw CLIError.usage("Unknown clipboard subcommand '\(subcommand)'.")
        }
    }

    // MARK: GPS

    private static func gps(args: Args, json: Bool) async throws -> Int32 {
        let subcommand = try args.requireNext("gps subcommand (set)")
        guard subcommand == "set" else {
            throw CLIError.usage("Unknown gps subcommand '\(subcommand)'.")
        }
        let name = try args.requireNext("AVD name")
        let cityRaw = args.option(["--city"])
        let latitudeRaw = args.option(["--lat"])
        let longitudeRaw = args.option(["--lon"])
        try args.ensureEmpty("gps set")

        let service = NexusDroidService()

        if let cityRaw {
            guard latitudeRaw == nil, longitudeRaw == nil else {
                throw CLIError.usage("Use either --city or --lat/--lon, not both.")
            }
            let city = try parseCity(cityRaw)
            try await service.setGPS(avdName: name, city: city)
            if json {
                try Output.json(
                    GPSReport(
                        avd: name,
                        latitude: city.latitude,
                        longitude: city.longitude,
                        city: city.rawValue
                    )
                )
            } else {
                print("Set GPS for '\(name)' to \(city.displayName) (\(city.latitude), \(city.longitude)).")
            }
            return 0
        }

        guard let latitudeRaw, let longitudeRaw else {
            throw CLIError.usage("Provide --city <name> or both --lat <lat> and --lon <lon>.")
        }
        guard let latitude = Double(latitudeRaw), let longitude = Double(longitudeRaw) else {
            throw CLIError.usage("Invalid coordinates: --lat '\(latitudeRaw)' --lon '\(longitudeRaw)'.")
        }
        guard (-90...90).contains(latitude), (-180...180).contains(longitude) else {
            throw CLIError.usage("Coordinates out of range: latitude must be -90…90, longitude -180…180.")
        }
        try await service.setGPS(avdName: name, latitude: latitude, longitude: longitude)
        if json {
            try Output.json(GPSReport(avd: name, latitude: latitude, longitude: longitude, city: nil))
        } else {
            print("Set GPS for '\(name)' to \(latitude), \(longitude).")
        }
        return 0
    }

    // MARK: Network

    private static func network(args: Args, json: Bool) async throws -> Int32 {
        let subcommand = try args.requireNext("network subcommand (set)")
        guard subcommand == "set" else {
            throw CLIError.usage("Unknown network subcommand '\(subcommand)'.")
        }
        let name = try args.requireNext("AVD name")
        let raw = try args.requireNext("network profile (full|lte|hsdpa|umts|edge|gprs)")
        guard let profile = NetworkThrottleProfile(rawValue: raw.lowercased()) else {
            throw CLIError.usage(
                "Unknown network profile '\(raw)'. Choose from: \(NetworkThrottleProfile.allCases.map(\.rawValue).joined(separator: ", "))."
            )
        }
        try args.ensureEmpty("network set")
        let service = NexusDroidService()
        try await service.setNetworkProfile(avdName: name, profile: profile)
        if json {
            try Output.json(NetworkReport(avd: name, profile: profile.rawValue))
        } else {
            print("Set network profile for '\(name)' to \(profile.rawValue) (\(profile.displayName)).")
        }
        return 0
    }

    // MARK: Snapshots

    private static func snapshot(args: Args, json: Bool) async throws -> Int32 {
        let action = try args.requireNext("snapshot action (list|save|load|delete)")
        let name = try args.requireNext("AVD name")
        let service = NexusDroidService()

        switch action {
        case "list":
            try args.ensureEmpty("snapshot list")
            let snapshots = try await service.listSnapshots(avdName: name)
            if json {
                try Output.json(snapshots)
            } else {
                guard !snapshots.isEmpty else {
                    print("No snapshots for '\(name)'.")
                    return 0
                }
                for snapshot in snapshots {
                    print(snapshot.tag)
                }
            }
            return 0

        case "save", "load", "delete":
            let tag = try args.requireNext("snapshot tag")
            try args.ensureEmpty("snapshot \(action)")
            switch action {
            case "save": try await service.saveSnapshot(avdName: name, tag: tag)
            case "load": try await service.loadSnapshot(avdName: name, tag: tag)
            default: try await service.deleteSnapshot(avdName: name, tag: tag)
            }
            if json {
                try Output.json(SnapshotActionReport(action: action, avd: name, tag: tag))
            } else {
                print("Snapshot \(action) '\(tag)' on '\(name)'.")
            }
            return 0

        default:
            throw CLIError.usage("Unknown snapshot action '\(action)'.")
        }
    }

    // MARK: APK

    private static func apk(args: Args, json: Bool) async throws -> Int32 {
        let subcommand = try args.requireNext("apk subcommand (install|list)")
        let name = try args.requireNext("AVD name")
        let service = NexusDroidService()

        switch subcommand {
        case "install":
            let rawPaths = try args.positionalRest("apk install")
            guard !rawPaths.isEmpty else {
                throw CLIError.usage("Missing APK path(s).")
            }
            let urls = rawPaths.map(expandPath)
            for url in urls where !FileManager.default.fileExists(atPath: url.path) {
                throw NexusDroidError.assetMissing(url.path)
            }
            try await service.installAPK(avdName: name, paths: urls)
            if json {
                try Output.json(APKInstallReport(avd: name, installed: urls.map(\.path)))
            } else {
                print("Installed \(urls.count) APK(s) on '\(name)'.")
                for url in urls { print("  \(url.lastPathComponent)") }
            }
            return 0

        case "list":
            try args.ensureEmpty("apk list")
            let packages = try await service.listThirdPartyPackages(avdName: name)
            if json {
                try Output.json(packages)
            } else {
                guard !packages.isEmpty else {
                    print("No third-party packages on '\(name)'.")
                    return 0
                }
                for package in packages {
                    print(package.packageName)
                }
            }
            return 0

        default:
            throw CLIError.usage("Unknown apk subcommand '\(subcommand)'.")
        }
    }

    // MARK: Screenshot

    private static func screenshot(args: Args, json: Bool) async throws -> Int32 {
        let name = try args.requireNext("AVD name")
        guard let output = args.option(["-o", "--output"]), !output.isEmpty else {
            throw CLIError.usage("Missing required output path (-o <out.png>).")
        }
        try args.ensureEmpty("screenshot")
        let url = expandPath(output)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let service = NexusDroidService()
        try await service.captureScreenshot(avdName: name, to: url)
        if json {
            try Output.json(ScreenshotReport(avd: name, path: url.path))
        } else {
            print(url.path)
        }
        return 0
    }

    // MARK: Logcat

    private static func logcat(args: Args, json: Bool) async throws -> Int32 {
        let name = try args.requireNext("AVD name")
        let lines = try intOption(args, ["--lines"], label: "line count") ?? 200
        let filter = args.option(["--filter"])
        try args.ensureEmpty("logcat")
        let service = NexusDroidService()
        let output = try await service.fetchLogcat(avdName: name, lines: lines, filter: filter)
        if json {
            try Output.json(LogcatReport(avd: name, lines: lines, filter: filter, output: output))
        } else {
            print(output)
        }
        return 0
    }

    // MARK: Tile

    private static func tile(args: Args, json: Bool) async throws -> Int32 {
        let columns = try intOption(args, ["--columns"], label: "column count")
        try args.ensureEmpty("tile")
        let service = NexusDroidService()
        let report = service.tileWindowsWithReport(options: WindowTilingOptions(columns: columns))
        if json {
            try Output.json(
                TileReport(
                    tiled: report.tiledCount,
                    accessibilityGranted: report.accessibilityGranted,
                    warning: report.warning
                )
            )
        } else {
            if report.tiledCount == 0 {
                print("No running emulator windows found.")
            } else {
                print("Tiled \(report.tiledCount) emulator window(s).")
            }
            if !report.accessibilityGranted {
                Output.error(
                    "Accessibility permission is not granted. Enable Nexus Droid under "
                        + "System Settings → Privacy & Security → Accessibility to tile windows."
                )
            } else if let warning = report.warning {
                Output.error(warning)
            }
        }
        return 0
    }

    // MARK: Protection

    private static func protect(args: Args, json: Bool) async throws -> Int32 {
        let action = try args.requireNext("protect action (lock|unlock)")
        let name = try args.requireNext("AVD name")
        let confirmed = args.flag("--confirm-dangerous")
        try args.ensureEmpty("protect \(action)")

        let shouldProtect: Bool
        switch action {
        case "lock": shouldProtect = true
        case "unlock": shouldProtect = false
        default:
            throw CLIError.usage("Unknown protect action '\(action)'. Choose from: lock, unlock.")
        }

        if !shouldProtect && !confirmed {
            throw NexusDroidError.confirmationRequired("protect unlock \(name)")
        }

        let service = NexusDroidService()
        try service.setProtection(avdName: name, protected: shouldProtect)

        if json {
            try Output.json(ProtectionReport(avd: name, protected: shouldProtect))
        } else {
            print("\(shouldProtect ? "Locked" : "Unlocked") protection for '\(name)'.")
        }
        return 0
    }

    // MARK: End-to-End Verification

    private static func verify(args: Args, json: Bool) async throws -> Int32 {
        let name = try args.requireNext("AVD name")
        let expectedCountry = args.option(["--expected-country"])?.uppercased()
        let coldReboot = args.flag("--cold-reboot")
        let noGoogle = args.flag("--no-google")
        let testReconnect = args.flag("--test-reconnect")
        let screenshotsDir = args.option(["--screenshots-dir"])
        try args.ensureEmpty("verify")

        if let expectedCountry,
           expectedCountry.count != 2 || !expectedCountry.allSatisfy(\.isLetter) {
            throw CLIError.usage("--expected-country expects a two-letter ISO code (e.g. KR, GB).")
        }

        var screenshotURL: URL?
        if let screenshotsDir, !screenshotsDir.isEmpty {
            let url = expandPath(screenshotsDir)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            screenshotURL = url
        }

        let service = NexusDroidService()
        let report = try await service.verifyInstanceEndToEnd(
            avdName: name,
            expectedCountry: expectedCountry,
            coldRebootFirst: coldReboot,
            includeGoogleBlackBox: !noGoogle,
            screenshotDir: screenshotURL,
            testReconnect: testReconnect
        )

        if json {
            try Output.json(report)
        } else {
            printVerificationReport(report)
        }
        return report.allPassed ? 0 : 1
    }

    // MARK: MCP stdio server

    private static func mcp(args: Args, json: Bool) async throws -> Int32 {
        try args.ensureEmpty("mcp")
        let service = NexusDroidService()
        let handler = MCPServerHandler(service: service)
        while let line = readLine(strippingNewline: true) {
            guard !line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            guard let response = await handler.handleLine(line) else { continue }
            FileHandle.standardOutput.write(Data((response + "\n").utf8))
            fflush(stdout)
        }
        return 0
    }

    // MARK: - Helpers

    private static func instance(_ service: NexusDroidService, named name: String) async throws -> AVDInstance {
        guard let found = try await service.listInstances().first(where: { $0.name == name }) else {
            throw NexusDroidError.avdNotFound(name)
        }
        return found
    }

    private static func intOption(_ args: Args, _ names: [String], label: String) throws -> Int? {
        guard let raw = args.option(names) else { return nil }
        guard let value = Int(raw) else {
            throw CLIError.usage("Invalid \(label) '\(raw)' (expected an integer).")
        }
        return value
    }

    private static func expandPath(_ raw: String) -> URL {
        URL(fileURLWithPath: (raw as NSString).expandingTildeInPath)
    }

    private static func parseCity(_ raw: String) throws -> CityGPSPreset {
        let normalized = raw.lowercased()
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: " ", with: "")
        for city in CityGPSPreset.allCases {
            let candidate = city.rawValue.lowercased()
                .replacingOccurrences(of: "-", with: "")
                .replacingOccurrences(of: "_", with: "")
            if candidate == normalized { return city }
        }
        throw CLIError.usage(
            "Unknown city '\(raw)'. Choose from: \(CityGPSPreset.allCases.map(\.rawValue).joined(separator: ", "))."
        )
    }

    private static func readStdin() -> String {
        let data = FileHandle.standardInput.readDataToEndOfFile()
        return String(data: data, encoding: .utf8) ?? ""
    }

    private static func printIdentity(_ identity: DeviceIdentity) {
        print("Identity: \(identity.displayTitle)")
        if let presetID = identity.presetID { print("  Preset: \(presetID)") }
        print("  Brand/Manufacturer: \(identity.brand) / \(identity.manufacturer)")
        print("  Model: \(identity.model) · Device: \(identity.device) · Product: \(identity.product)")
        print("  IMEI: \(identity.imei)")
        if !identity.imsi.isEmpty { print("  IMSI: \(identity.imsi)") }
        if !identity.iccid.isEmpty { print("  ICCID: \(identity.iccid)") }
        if !identity.serialNo.isEmpty { print("  Serial: \(identity.serialNo)") }
        if !identity.androidID.isEmpty { print("  Android ID: \(identity.androidID)") }
        if !identity.wifiMAC.isEmpty { print("  Wi-Fi MAC: \(identity.wifiMAC)") }
        if !identity.bluetoothMAC.isEmpty { print("  Bluetooth MAC: \(identity.bluetoothMAC)") }
        if !identity.buildFingerprint.isEmpty { print("  Fingerprint: \(identity.buildFingerprint)") }
        print("  Region: \(identity.region) · Spoof fingerprint: \(identity.spoofBuildFingerprint)")
    }

    private static func printRootStatus(_ status: RootStatus) {
        print("Root status:")
        print("  Rooted: \(status.isRooted)")
        print("  Magisk: \(status.magiskVersion ?? "n/a")")
        print("  Zygisk: \(status.zygiskEnabled)")
        print("  Shell auto-grant: \(status.shellAutoGranted)")
        print("  Ramdisk backup: \(status.ramdiskBackupExists)")
        if !status.modules.isEmpty {
            print("  Modules:")
            for module in status.modules {
                print("    \(module.enabled ? "✓" : "·") \(module.id) \(module.version)")
            }
        }
    }

    private static func printProvisioningReport(_ report: ProvisioningReport) {
        print("Provisioned '\(report.avdName)'")
        for stage in report.stages {
            let duration = String(format: "%.1f", stage.durationSeconds)
            print(
                "  \(stage.succeeded ? "✓" : "✗") \(Output.padded(stage.stage.rawValue, 20)) "
                    + "\(stage.detail) (\(duration)s)"
            )
        }
        if let egress = report.egress {
            print("  Egress: \(egress.summary) · \(egress.org)")
        }
        print("  Protected baseline: \(report.baselineVerified ? "verified" : "MISMATCH")")
        print("Result: \(report.succeeded ? "SUCCESS" : "FAILED")")
    }

    private static func printVerificationReport(_ report: EndToEndVerificationReport) {
        let formatter = ISO8601DateFormatter()
        print("End-to-End Verification — \(report.avdName) (\(report.serial))")
        print("  Timestamp: \(formatter.string(from: report.timestamp))")
        print("  Protected baseline: \(report.protectedBaselineOK ? "✓ intact" : "✗ CHANGED")")
        if let guest = report.guestMemTotalMB {
            print("  Guest RAM: \(guest) MB / expected \(report.expectedRAMMB) MB \(report.ramCheckOK ? "✓" : "✗")")
        } else {
            print("  Guest RAM: unavailable / expected \(report.expectedRAMMB) MB ✗")
        }
        let heartbeatBefore = report.grpcHeartbeatBefore.map { String($0) } ?? "n/a"
        let heartbeatAfter = report.grpcHeartbeatAfter.map { String($0) } ?? "n/a"
        print("  gRPC heartbeat: \(heartbeatBefore) → \(heartbeatAfter) \(report.heartbeatOK ? "✓" : "✗")")
        let uptimeBefore = report.grpcUptimeBeforeMs.map { String($0) } ?? "n/a"
        let uptimeAfter = report.grpcUptimeAfterMs.map { String($0) } ?? "n/a"
        print("  gRPC uptime: \(uptimeBefore) ms → \(uptimeAfter) ms")
        print(
            "  Root: \(report.rootStatus.isRooted ? "✓ rooted" : "✗ not rooted") "
                + "(Magisk \(report.rootStatus.magiskVersion ?? "n/a"))"
        )
        if let identity = report.identityVerification {
            print(
                "  Identity: \(identity.brand) \(identity.model), IMEI \(identity.imei) "
                    + "\(identity.allMatched ? "✓" : "✗")"
            )
        } else {
            print("  Identity: (not checked)")
        }
        if let leak = report.vpnLeakCheck {
            print(
                "  VPN leak guard: tun0=\(leak.tun0Up) ipv6Blocked=\(leak.ipv6Blocked) "
                    + "tunnelDNSActive=\(leak.tunnelDNSActive) guestRouteViaTun0=\(leak.guestRouteViaTun0) \(leak.allPassed ? "✓" : "✗")"
            )
            if !leak.details.isEmpty { print("    \(leak.details)") }
        } else {
            print("  VPN leak guard: ✗ unavailable")
        }
        if let egress = report.egress {
            print("  Egress: \(egress.summary) · \(egress.org)")
        } else {
            print("  Egress: ✗ unavailable")
        }
        print(
            "  Country: expected \(report.expectedCountry ?? "any") "
                + "\(report.countryMatchOK ? "✓" : "✗")"
        )
        print(
            "  Clipboard: UTF-8 \(report.clipboardChineseOK ? "✓" : "✗") · "
                + "empty \(report.clipboardEmptyOK ? "✓" : "✗") · "
                + "long-64KB \(report.clipboardLongTextOK ? "✓" : "✗") · "
                + "reverse-Mac \(report.clipboardReverseMacOK ? "✓" : "✗") · "
                + "privacy \(report.clipboardPrivacyBlockedOK ? "✓" : "✗")"
        )
        print("  VPN reconnect: \(report.vpnReconnectOK.map { $0 ? "✓" : "✗" } ?? "not requested")")
        print("  Google black-box checks (\(report.googleChecks.count)):")
        if report.googleChecks.isEmpty {
            print("    (skipped)")
        } else {
            for check in report.googleChecks {
                let ok = check.installed && check.launched && check.uiVerified
                print("    \(ok ? "✓" : "✗") \(check.name) [\(check.packageName)] uiVerified=\(check.uiVerified) currentFocus=\(check.detail)")
                if let path = check.screenshotPath { print("      Screenshot: \(path)") }
            }
        }
        if let telemetry = report.hostTelemetry {
            print(
                "  Host telemetry: pid \(telemetry.pid) · "
                    + "\(String(format: "%.1f", telemetry.rssMB)) MB RSS · "
                    + "\(String(format: "%.1f", telemetry.cpuPercent))% CPU"
            )
        }
        print("Result: \(report.allPassed ? "PASS" : "FAIL")")
    }

    static func printHelp() {
        print(
            """
            nexus-droid \(version) — Companion CLI for Nexus Droid

            USAGE:
              nexus-droid <command> [options] [--json]

            GLOBAL:
              --json                 Emit machine-readable JSON on stdout
              -h, --help             Show this help
              -v, --version          Show version

            COMMANDS:
              doctor                 Check Android SDK tooling and system images
              list                   List AVD instances
              create <name>          Create an AVD
                  --preset <id>      lightweight-google | packet-capture | minimal-automation | custom
                  --api <n> --cpu <n> --ram <MB> --width <px> --height <px> --dpi <n>
                  --device-preset <id>   Spoof identity from the built-in device model library
                  --import-mumu <vmKey>  Import identity from a MuMu backup
                  --proxy-node <name>    Bind a Clash proxy node
                  --city <name>          Bind a GPS city preset
                  --provision            Run the staged provisioning pipeline after creation
                  --prebuilt-clash <path> Use a prebuilt Clash config (requires --provision)
                  --no-root              Skip Magisk root provisioning (requires --provision)
                  --rollback-on-failure  Delete the AVD if provisioning fails (requires --provision)

              start <name>           Boot an AVD
                  --cold --headless --proxy <host:port> --no-wait --no-isolated-ramdisk
              stop <name>            Stop an AVD
              stop-all               Stop every running AVD (protected AVDs are skipped)
              clone <src> <dst>      Clone an AVD
              rename <name>          Customize display name & brand icon (syncs config.ini + Android)
                  --name <label> | --reset-name   --icon <brand|auto>
              delete <name>          Delete an AVD (protected AVDs are always blocked)
                  --confirm-dangerous  Required explicit confirmation (--yes is an alias)

              key <name> <action>     Send a hardware/key action (aliases: vol-up, vol-down,
                                     select-all, dpad-up/down/left/right)
              input-text <name> <text>
              record start <name> [--limit <sec>]
              record stop <name> [--output <path>]
              hardware <name> --keyboard on|off
              keyboard <name> on|off  Alias for hardware keyboard control

              identity show <name>
              identity generate-imei [--tac <prefix>]
              identity import-mumu [--file <path>]
              identity apply <name> [--preset <id>] [--import-mumu <vmKey>] [--imei <imei>]
                  [--locale en-US|zh-CN]

              root <name>            Patch the AVD ramdisk with Magisk (default action)
                  --confirm-dangerous   Required for patching, --grant-shell, --zygisk,
                                        --install-module and --install-frida
                  --grant-shell --zygisk <on|off>
                  --install-module <zip> --install-frida <bin>
                  --inspect             Read-only status check (no confirmation required)

              proxy nodes [--residential-only]
              proxy bind <name> --node <nodeName> [--fallback <nodeName>]
                  [--prebuilt <yamlPath>] [--lockdown] [--align-gps]
              proxy bind-manual <name> (--uri <socks5://...> |
                  --scheme socks5|http --host <host> --port <port> [--user <u>]
                  [--password-env <ENV_VAR>]) [--city <city>]
              proxy verify-egress <name>
              proxy capture-on <name> [--host <ip>] [--port <n>]
              proxy capture-off <name>
              proxy install-ca <name> --cert <path> [--api <n>] --confirm-dangerous

              clipboard push <name> <text>   (use '-' to read stdin)
              clipboard pull <name>

              gps set <name> (--city <seoul|bristol|austin|tokyo|singapore|london|newYork>
                              | --lat <lat> --lon <lon>)
              network set <name> <full|lte|hsdpa|umts|edge|gprs>

              snapshot list <name>
              snapshot save <name> <tag>
              snapshot load <name> <tag>
              snapshot delete <name> <tag>

              apk install <name> <path...>
              apk list <name>

              screenshot <name> -o <out.png>
              logcat <name> [--lines <n>] [--filter <tag>]
              tile [--columns <n>]

              protect lock|unlock <name> [--confirm-dangerous]
                                     Lock/unlock the ProtectedAVDGuard baseline
              verify <name> [--expected-country KR|GB] [--cold-reboot] [--test-reconnect]
                  [--no-google] [--screenshots-dir <path>] [--json]
                                     Run the end-to-end real-device acceptance suite
              mcp                    Run the stdio JSON-RPC 2.0 MCP server

            EXAMPLES:
              nexus-droid create Pixel_Work --preset lightweight-google --city seoul
              nexus-droid start Pixel_Work --headless --no-wait
              nexus-droid proxy bind Pixel_Work --node 🇰🇷 Seoul-01 --align-gps
              nexus-droid screenshot Pixel_Work -o ~/Desktop/pixel.png
            """
        )
    }
}

// MARK: - Entry point

var cliArguments = Array(CommandLine.arguments.dropFirst())
var wantsJSON = false
while let jsonIndex = cliArguments.firstIndex(of: "--json") {
    wantsJSON = true
    cliArguments.remove(at: jsonIndex)
}

let parsedArgs = Args(tokens: cliArguments)
let exitCode: Int32
do {
    exitCode = try await CLI.run(parsedArgs, json: wantsJSON)
} catch let error as CLIError {
    switch error {
    case .usage(let message):
        Output.error(message)
        Output.error("Run 'nexus-droid --help' for usage.")
        exitCode = 2
    case .failure(let message):
        Output.error(message)
        exitCode = 1
    }
} catch {
    Output.error(error.localizedDescription)
    exitCode = 1
}
exit(exitCode)
