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
    private static let ndjsonLock = NSLock()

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

    /// One compact JSON object per line (`{"data":...,"event":"..."}`) for streaming consumers.
    static func ndjson<T: Encodable>(event: String, data: T) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        guard var bytes = try? encoder.encode(NDJSONEnvelope(event: event, data: data)) else { return }
        bytes.append(0x0A)
        ndjsonLock.lock()
        defer { ndjsonLock.unlock() }
        FileHandle.standardOutput.write(bytes)
        fflush(stdout)
    }

    static func humanBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    static func assetProgress(id: ManagedAssetID, fraction: Double, received: Int64, total: Int64, throttle: ProgressThrottle) {
        let percent = Int((max(0, min(1, fraction)) * 100).rounded())
        guard throttle.shouldEmit("\(id.rawValue)|\(percent / 5)") else { return }
        var line = "[assets] \(id.rawValue): \(percent)%"
        if total > 0 { line += " (\(humanBytes(received)) / \(humanBytes(total)))" }
        FileHandle.standardError.write(Data((line + "\n").utf8))
    }

    /// Streams one bootstrap progress event: NDJSON on stdout (`--json`) or a
    /// `[step/total] (pct%) phase: message` line on stderr. Secrets are redacted either way.
    static func bootstrapProgress(_ event: BootstrapProgressEvent, json: Bool, throttle: ProgressThrottle) {
        let safe = BootstrapProgressEvent(
            phase: event.phase,
            stepIndex: event.stepIndex,
            totalSteps: event.totalSteps,
            fraction: event.fraction,
            message: SecretRedactor.redact(event.message),
            bytesDownloaded: event.bytesDownloaded,
            bytesTotal: event.bytesTotal
        )
        let percent = Int((max(0, min(1, safe.fraction)) * 100).rounded())
        guard throttle.shouldEmit("\(safe.phase.rawValue)|\(safe.stepIndex)|\(percent)|\(safe.message)") else { return }
        if json {
            ndjson(event: "progress", data: safe)
            return
        }
        var line = "[\(safe.stepIndex)/\(safe.totalSteps)] (\(percent)%) \(safe.phase.rawValue): \(safe.message)"
        if let done = safe.bytesDownloaded, let total = safe.bytesTotal, total > 0 {
            line += " (\(humanBytes(done)) / \(humanBytes(total)))"
        }
        FileHandle.standardError.write(Data((line + "\n").utf8))
    }
}

struct NDJSONEnvelope<T: Encodable>: Encodable {
    let event: String
    let data: T
}

/// De-duplicates high-frequency progress callbacks (safe to call from any thread).
final class ProgressThrottle: @unchecked Sendable {
    private let lock = NSLock()
    private var lastKey: String?

    func shouldEmit(_ key: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if lastKey == key { return false }
        lastKey = key
        return true
    }
}

/// Counts SIGINT deliveries without racing the main-queue signal handler.
private final class ManagedInterruptCount: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return value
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
                    let value = String(token[token.index(after: equals)...])
                    return value.isEmpty ? "" : value
                }
                guard index < tokens.count else { return "" }
                let value = tokens[index]
                if value.hasPrefix("-"), !(Double(value)?.isFinite ?? false) { return "" }
                tokens.remove(at: index)
                return value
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

struct BootstrapErrorPayload: Codable {
    var ok: Bool = false
    var message: String
}

struct AssetRemoveReport: Codable {
    var ok: Bool = true
    var id: String
    var removed: Bool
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
        case "bootstrap":
            return try await bootstrap(args: args, json: json)
        case "assets":
            return try await assets(args: args, json: json)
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
        case "interop-deliver":
            return try await interopDeliver(args: args)
        case "mcp":
            return try await mcp(args: args, json: json)
        default:
            throw CLIError.usage("Unknown command '\(command)'.")
        }
    }

    // MARK: Doctor

    private static func doctor(args: Args, json: Bool) async throws -> Int32 {
        if args.flag("--help", "-h") {
            print(doctorHelpText)
            return 0
        }
        if args.flag("--fix") {
            return try await doctorFix(args: args, json: json)
        }
        try args.ensureEmpty("doctor")
        let service = NexusDroidService()
        let report = service.runDoctor()
        if json {
            try Output.json(report)
        } else {
            printDoctorReport(report)
        }
        return 0
    }

    private static func printDoctorReport(_ report: DoctorReport) {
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

    private static let doctorHelpText = """
        nexus-droid doctor — Check (and optionally repair) the Android SDK + Java toolchain

        USAGE:
          nexus-droid doctor [--json]
          nexus-droid doctor --fix [--skip-image] [--image <pkg>] [--proxy <url>] [--sdk-root <dir>] [--yes] [--json]

        OPTIONS:
          --fix                 Install only the missing required components (Java 17+ runtime,
                                cmdline-tools, platform-tools, emulator). Nothing is downloaded when
                                everything is already ready.
          --skip-image          Never install a system image (default for --fix)
          --image <pkg>         Also install this system image package
          --proxy <url>         http://, https:// or socks5:// proxy for downloads
          --sdk-root <dir>      Target Android SDK root
          --yes                 Non-interactive confirmation (required when stdin is not a TTY)
          -h, --help            Show this help
        """

    private static func doctorFix(args: Args, json: Bool) async throws -> Int32 {
        let skipImage = args.flag("--skip-image")
        let image = try stringOption(args, ["--image"], label: "--image")
        let proxy = try stringOption(args, ["--proxy"], label: "--proxy")
        let sdkRoot = try stringOption(args, ["--sdk-root"], label: "--sdk-root")
        let yes = args.flag("--yes")
        try args.ensureEmpty("doctor --fix")
        if skipImage, image != nil {
            throw CLIError.usage("Use either --skip-image or --image <pkg>, not both.")
        }

        var options = BootstrapOptions()
        options.sdkRootOverride = sdkRoot
        options.proxyURL = proxy
        options.includeSystemImage = (image != nil)
        if let image { options.systemImagePackage = image }
        try BootstrapCoordinatorActor.validate(options: options)

        let service = NexusDroidService()
        let plan = await service.auditBootstrap(options: options)
        if plan.missingRequiredCount == 0, image == nil {
            let report = SDKLocator.runDoctor(paths: service.effectivePaths(sdkRootOverride: sdkRoot))
            if json {
                try Output.json(report)
            } else {
                print("All required SDK & Java components are already ready.")
            }
            return 0
        }

        let needsDownload = plan.items.contains { $0.action == BootstrapPlanItem.actionInstall }
        if needsDownload {
            try confirmBootstrap(plan: plan, yes: yes, json: json, context: "doctor --fix")
        }

        let throttle = ProgressThrottle()
        let result = try await runBootstrapStreaming(
            service: service,
            options: options,
            assetIDs: [],
            assetMirror: nil,
            json: json,
            streamProgress: !json,
            throttle: throttle
        )
        if json {
            try Output.json(result.doctorReport)
        } else {
            printDoctorReport(result.doctorReport)
        }
        return result.finalPhase == .ready ? 0 : 1
    }

    // MARK: Bootstrap

    private static let bootstrapHelpText = """
        nexus-droid bootstrap — Provision a private Java runtime, Android SDK tooling and optional assets
        (no Android Studio required)

        USAGE:
          nexus-droid bootstrap [options] [--json]

        OPTIONS:
          --skip-image          Do not install a system image
          --image <pkg>         System image package (default \(BootstrapOptions.defaultSystemImagePackage))
          --proxy <url>         http://, https:// or socks5:// proxy for downloads
          --mirror <https-url>  HTTPS mirror for cmdline-tools downloads
                                (pinned SHA-256 checksums are still enforced)
          --asset-mirror <https-url>
                                Optional separate HTTPS mirror for managed asset downloads
          --sdk-root <dir>      Target Android SDK root
          --assets <list>       all | none | comma-separated ids: magisk, rootAVD, cmfa, adbkeyboard
                                (default none)
          --plan-only, --dry-run
                                Audit and print the plan without downloading anything
          --force               Reinstall components even when they already look valid
          --yes                 Non-interactive confirmation (required when stdin is not a TTY)
          -h, --help            Show this help

        OUTPUT:
          text   [step/total] (pct%) phase: message progress on stderr + a summary table on stdout
          --json one {"event":"progress","data":...} object per line, then {"event":"result","data":...}
                 (with --plan-only: the pretty-printed plan object)

        EXIT CODES:
          0 bootstrap finished in the 'ready' phase (or plan printed)   1 failed/cancelled   2 usage error
        """

    private static func bootstrap(args: Args, json: Bool) async throws -> Int32 {
        let helpLong = args.flag("--help")
        let helpShort = args.flag("-h")
        if helpLong || helpShort {
            print(bootstrapHelpText)
            return 0
        }
        let skipImage = args.flag("--skip-image")
        let image = try stringOption(args, ["--image"], label: "--image")
        let proxy = try stringOption(args, ["--proxy"], label: "--proxy")
        let mirror = try stringOption(args, ["--mirror"], label: "--mirror")
        let assetMirror = try stringOption(args, ["--asset-mirror"], label: "--asset-mirror")
        let sdkRoot = try stringOption(args, ["--sdk-root"], label: "--sdk-root")
        let assetsRaw = try stringOption(args, ["--assets"], label: "--assets")
        let planOnlyFlag = args.flag("--plan-only")
        let dryRunFlag = args.flag("--dry-run")
        let planOnly = planOnlyFlag || dryRunFlag
        let force = args.flag("--force")
        let yes = args.flag("--yes")
        try args.ensureEmpty("bootstrap")
        if skipImage, image != nil {
            throw CLIError.usage("Use either --skip-image or --image <pkg>, not both.")
        }
        let assetIDs = try parseAssetIDs(assetsRaw, allowNone: true)

        var options = BootstrapOptions()
        options.sdkRootOverride = sdkRoot
        options.includeSystemImage = !skipImage
        if let image { options.systemImagePackage = image }
        options.proxyURL = proxy
        options.mirrorBaseURL = mirror
        options.forceReinstall = force
        try BootstrapCoordinatorActor.validate(options: options)
        if let assetMirror {
            let trimmed = assetMirror.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                guard let url = URL(string: trimmed) else {
                    throw CLIError.usage("Invalid --asset-mirror URL.")
                }
                try AssetVerificationHelpers.validateDownloadURL(url, allowedHosts: nil, allowAnyHTTPSMirror: true)
            }
        }

        let service = NexusDroidService()
        let plan = await service.auditBootstrap(options: options)

        if planOnly {
            if json {
                try Output.json(plan)
            } else {
                print(planSummary(plan))
                if !assetIDs.isEmpty {
                    print("  Managed assets to fetch: \(assetIDs.map(\.rawValue).joined(separator: ", "))")
                }
            }
            return 0
        }

        let needsDownload = !assetIDs.isEmpty
            || plan.items.contains { $0.action == BootstrapPlanItem.actionInstall }
        if needsDownload {
            try confirmBootstrap(plan: plan, yes: yes, json: json, context: "bootstrap", assetIDs: assetIDs)
        }

        let throttle = ProgressThrottle()
        let result = try await runBootstrapStreaming(
            service: service,
            options: options,
            assetIDs: assetIDs,
            assetMirror: assetMirror,
            json: json,
            streamProgress: true,
            throttle: throttle
        )
        if json {
            Output.ndjson(event: "result", data: result)
        } else {
            printBootstrapSummary(result)
        }
        return result.finalPhase == .ready ? 0 : 1
    }

    /// Runs the service bootstrap with live progress and Ctrl-C → graceful cancellation.
    private static func runBootstrapStreaming(
        service: NexusDroidService,
        options: BootstrapOptions,
        assetIDs: [ManagedAssetID],
        assetMirror: String?,
        json: Bool,
        streamProgress: Bool,
        throttle: ProgressThrottle
    ) async throws -> BootstrapResult {
        signal(SIGINT, SIG_IGN)
        let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        let interruptCount = ManagedInterruptCount()
        interrupt.setEventHandler {
            let count = interruptCount.next()
            guard count == 1 else {
                Darwin.exit(130)
            }
            Output.error("Interrupt received — cancelling bootstrap…")
            Task { await service.cancelBootstrap() }
        }
        interrupt.resume()
        defer {
            interrupt.cancel()
            signal(SIGINT, SIG_DFL)
        }

        var handler: BootstrapProgressHandler?
        if streamProgress {
            handler = { @Sendable event in
                Output.bootstrapProgress(event, json: json, throttle: throttle)
            }
        }
        do {
            return try await service.runBootstrap(
                options: options,
                assetIDs: assetIDs,
                customAssetMirrorPrefix: assetMirror,
                onProgress: handler
            )
        } catch {
            let message = error is CancellationError ? "Bootstrap cancelled." : error.localizedDescription
            let safe = SecretRedactor.redact(message)
            if json {
                Output.ndjson(event: "error", data: BootstrapErrorPayload(message: safe))
            }
            throw CLIError.failure(safe)
        }
    }

    private static func planSummary(_ plan: BootstrapPlan) -> String {
        var lines: [String] = ["Nexus Droid Bootstrap Plan"]
        lines.append("  SDK root:   \(plan.sdkRoot)")
        lines.append("  Java home:  \(plan.javaHome ?? "(none — a private Temurin JRE will be installed)")")
        if let proxy = plan.detectedProxy {
            lines.append("  Proxy:      \(SecretRedactor.redact(proxy))")
        }
        lines.append(
            "  Disk:       \(Output.humanBytes(plan.availableDiskBytes)) available, "
                + "\(plan.minimumRequiredDiskBytes > 0 ? Output.humanBytes(plan.minimumRequiredDiskBytes) : "no minimum") required "
                + "(\(plan.diskSpaceSufficient ? "sufficient" : "INSUFFICIENT"))"
        )
        lines.append("  Items:")
        for item in plan.items {
            let marker: String
            switch item.action {
            case BootstrapPlanItem.actionInstall: marker = "↓ install"
            case BootstrapPlanItem.actionReuse: marker = "✓ reuse  "
            default: marker = "· skip   "
            }
            let size = item.estimatedMB > 0 ? " ~\(item.estimatedMB) MB" : ""
            lines.append("    \(marker) \(Output.padded(item.id, 18)) \(item.title)\(size)")
        }
        lines.append("  Missing required components: \(plan.missingRequiredCount)")
        lines.append("  Estimated download: ~\(plan.totalEstimatedDownloadMB) MB")
        return lines.joined(separator: "\n")
    }

    /// Shows the plan and asks for confirmation on a TTY; scripts must pass `--yes`.
    private static func confirmBootstrap(
        plan: BootstrapPlan,
        yes: Bool,
        json: Bool,
        context: String,
        assetIDs: [ManagedAssetID] = []
    ) throws {
        if yes {
            if !json {
                Output.error(planSummary(plan))
            }
            return
        }
        guard isatty(STDIN_FILENO) != 0 else {
            throw CLIError.usage(
                "'nexus-droid \(context)' downloads software and needs confirmation: re-run with --yes "
                    + "(or preview with --plan-only)."
            )
        }
        var summary = planSummary(plan)
        if !assetIDs.isEmpty {
            summary += "\n  Managed assets to fetch: \(assetIDs.map(\.rawValue).joined(separator: ", "))"
        }
        FileHandle.standardError.write(Data((summary + "\nProceed? [y/N] ").utf8))
        let answer = readLine(strippingNewline: true)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard answer == "y" || answer == "yes" else {
            throw CLIError.failure("Aborted by user.")
        }
    }

    private static func printBootstrapSummary(_ result: BootstrapResult) {
        print("")
        print("Bootstrap result: \(result.finalPhase.rawValue)")
        print("  \(Output.padded("sdkReady", 22)) \(result.doctorReport.sdkReady ? "yes" : "no")")
        print("  \(Output.padded("jbrDetected", 22)) \(result.doctorReport.jbrDetected ? "yes" : "no")")
        print("  \(Output.padded("installedComponents", 22)) \(result.installedComponents.isEmpty ? "(none)" : result.installedComponents.joined(separator: ", "))")
        print("  \(Output.padded("reusedComponents", 22)) \(result.reusedComponents.isEmpty ? "(none)" : result.reusedComponents.joined(separator: ", "))")
        print("  \(Output.padded("sdkRoot", 22)) \(result.sdkRoot)")
        print("  \(Output.padded("javaHome", 22)) \(result.javaHome ?? "(none)")")
        if let message = result.errorMessage {
            print("  \(Output.padded("error", 22)) \(SecretRedactor.redact(message))")
        }
    }

    // MARK: Managed assets

    private static let assetsHelpText = """
        nexus-droid assets — Manage SHA-256 pinned helper assets (Magisk, rootAVD, CMFA, ADBKeyboard)

        USAGE:
          nexus-droid assets list [--json]
          nexus-droid assets fetch <id|all|id1,id2> [--mirror <https-url>] [--json]
          nexus-droid assets verify [--json]
          nexus-droid assets import <id> <file-path> [--allow-unverified] [--json]
          nexus-droid assets remove <id> [--json]

        IDS:
          magisk  rootAVD  cmfa  adbkeyboard

        NOTES:
          list      Show id, version, installed, source, checksumValid, size and local path
          fetch     Download and SHA-256 verify the asset(s) into the managed assets directory
          verify    Re-hash every installed asset; exit 0 only if all are valid, otherwise 1
          import    Install a local offline file (rejected on checksum mismatch unless --allow-unverified)
          remove    Delete a managed asset (the legacy staging directory is never touched)
          -h, --help  Show this help
        """

    private static func assets(args: Args, json: Bool) async throws -> Int32 {
        if args.flag("--help", "-h") {
            print(assetsHelpText)
            return 0
        }
        guard let subcommand = args.next() else {
            throw CLIError.usage("Missing assets subcommand. Choose from: list, fetch, verify, import, remove.")
        }
        let service = NexusDroidService()
        switch subcommand {
        case "list":
            try args.ensureEmpty("assets list")
            let statuses = await service.listManagedAssets()
            try emitAssetStatuses(statuses, json: json)
            return 0

        case "verify":
            try args.ensureEmpty("assets verify")
            let statuses = await service.verifyManagedAssets()
            try emitAssetStatuses(statuses, json: json)
            let managedInstalled = statuses.filter { $0.installed && $0.source == "managed" }
            let allManagedValid = managedInstalled.allSatisfy(\.checksumValid)
            if !json {
                let legacyMismatches = statuses.filter { $0.installed && $0.source == "stagingFallback" && !$0.checksumValid }
                if !legacyMismatches.isEmpty {
                    let ids = legacyMismatches.map(\.id.rawValue).joined(separator: ", ")
                    print("Note: legacy staging fallback assets (\(ids)) differ from pinned upstream SHA-256; run 'nexus-droid assets fetch \(ids)' to install verified managed copies.")
                }
                if !allManagedValid {
                    Output.error("One or more installed managed assets failed SHA-256 verification.")
                }
            }
            return allManagedValid ? 0 : 1

        case "fetch":
            let mirror = try stringOption(args, ["--mirror"], label: "--mirror")
            let target = try args.requireNext("asset id (or 'all')")
            try args.ensureEmpty("assets fetch")
            let ids = try parseAssetIDs(target, allowNone: false)
            let throttle = ProgressThrottle()
            var progress: (@Sendable (ManagedAssetID, Double, Int64, Int64) -> Void)?
            if !json {
                progress = { @Sendable id, fraction, received, total in
                    Output.assetProgress(id: id, fraction: fraction, received: received, total: total, throttle: throttle)
                }
            }
            let statuses = try await service.fetchManagedAssets(
                ids,
                customMirrorPrefix: mirror,
                onProgress: progress
            )
            try emitAssetStatuses(statuses, json: json)
            return statuses.allSatisfy(\.checksumValid) ? 0 : 1

        case "import":
            let allowUnverified = args.flag("--allow-unverified")
            let rawID = try args.requireNext("asset id")
            let file = try args.requireNext("file path")
            try args.ensureEmpty("assets import")
            guard let id = ManagedAssetID.allCases.first(where: { $0.rawValue.lowercased() == rawID.lowercased() }) else {
                throw CLIError.usage("Unknown asset '\(rawID)'. Choose from: \(assetIDList).")
            }
            let status = try await service.importManagedAsset(
                id,
                from: expandPath(file),
                allowUnverifiedChecksum: allowUnverified
            )
            if json {
                try Output.json(status)
            } else {
                print("Imported \(status.id.rawValue) → \(status.localPath ?? "(unknown)")")
                print("  checksumValid: \(status.checksumValid ? "yes" : "NO (unverified local import)")")
            }
            return 0

        case "remove":
            let rawID = try args.requireNext("asset id")
            try args.ensureEmpty("assets remove")
            guard let id = ManagedAssetID.allCases.first(where: { $0.rawValue.lowercased() == rawID.lowercased() }) else {
                throw CLIError.usage("Unknown asset '\(rawID)'. Choose from: \(assetIDList).")
            }
            try await service.removeManagedAsset(id)
            if json {
                try Output.json(AssetRemoveReport(id: id.rawValue, removed: true))
            } else {
                print("Removed managed asset \(id.rawValue).")
            }
            return 0

        default:
            throw CLIError.usage(
                "Unknown assets subcommand '\(subcommand)'. Choose from: list, fetch, verify, import, remove."
            )
        }
    }

    private static var assetIDList: String {
        ManagedAssetID.allCases.map(\.rawValue).joined(separator: ", ")
    }

    private static func emitAssetStatuses(_ statuses: [ManagedAssetStatus], json: Bool) throws {
        if json {
            try Output.json(statuses)
            return
        }
        print(
            [
                Output.padded("ID", 12), Output.padded("VERSION", 12), Output.padded("INSTALLED", 10),
                Output.padded("SOURCE", 16), Output.padded("CHECKSUM", 9), Output.padded("SIZE", 10), "PATH"
            ].joined(separator: " ")
        )
        for status in statuses {
            let checksum = status.installed ? (status.checksumValid ? "valid" : "INVALID") : "-"
            print(
                [
                    Output.padded(status.id.rawValue, 12),
                    Output.padded(status.version, 12),
                    Output.padded(status.installed ? "yes" : "no", 10),
                    Output.padded(status.source, 16),
                    Output.padded(checksum, 9),
                    Output.padded(Output.humanBytes(status.expectedSizeBytes), 10),
                    status.localPath ?? "-"
                ].joined(separator: " ")
            )
        }
    }

    /// `all`, `none` (when allowed), a single id, or a comma-separated id list (case-insensitive, de-duplicated).
    private static func parseAssetIDs(_ raw: String?, allowNone: Bool) throws -> [ManagedAssetID] {
        guard let raw else { return [] }
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        switch normalized.lowercased() {
        case "all":
            return ManagedAssetID.allCases
        case "none", "":
            guard allowNone else {
                throw CLIError.usage("Provide an asset id, a comma-separated list, or 'all' (ids: \(assetIDList)).")
            }
            return []
        default:
            var result: [ManagedAssetID] = []
            for part in normalized.split(separator: ",", omittingEmptySubsequences: false) {
                let token = part.trimmingCharacters(in: .whitespaces).lowercased()
                guard !token.isEmpty else {
                    throw CLIError.usage(
                        "Empty asset id in '\(raw)'. Provide 'all', 'none', or a comma-separated list without empty entries."
                    )
                }
                guard let id = ManagedAssetID.allCases.first(where: { $0.rawValue.lowercased() == token }) else {
                    throw CLIError.usage("Unknown asset '\(part)'. Choose from: \(assetIDList), all.")
                }
                if !result.contains(id) { result.append(id) }
            }
            guard !result.isEmpty else {
                throw CLIError.usage("Provide an asset id, a comma-separated list, or 'all' (ids: \(assetIDList)).")
            }
            return result
        }
    }

    /// Reads a required-value string option, rejecting a dangling flag with an empty value.
    private static func stringOption(_ args: Args, _ names: [String], label: String) throws -> String? {
        guard let value = args.option(names) else { return nil }
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CLIError.usage("Option \(label) requires a non-empty value and cannot consume another flag.")
        }
        return value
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

    // MARK: Paste Interop (`FR-17` CLI Fallback & Detached Large-File Worker)

    private static func interopDeliver(args: Args) async throws -> Int32 {
        if let jobPath = try stringOption(args, ["--run-job"], label: "--run-job") {
            try args.ensureEmpty("interop-deliver --run-job")
            return try await runDetachedInteropJob(at: URL(fileURLWithPath: jobPath))
        }

        let pidRaw = try stringOption(args, ["--pid"], label: "--pid")
        let stdinJSON = args.flag("--stdin-json")
        let noUDSForward = args.flag("--no-uds-forward")
        try args.ensureEmpty("interop-deliver")

        guard stdinJSON else {
            throw CLIError.usage("Missing required --stdin-json flag for 'interop-deliver'.")
        }

        var expectedPID: Int64? = nil
        if let pidRaw {
            guard let parsed = Int64(pidRaw), parsed > 0 else {
                throw CLIError.usage("Invalid --pid '\(pidRaw)'; expected positive integer PID.")
            }
            expectedPID = parsed
        }

        // Bounded stdin read (<= 2 MiB, 2s monotonic total deadline via poll() — R15-P2-03)
        let maxBytes = PasteInteropValidator.maxFrameBytes
        let readDeadlineNs = DispatchTime.now().uptimeNanoseconds + 2_000_000_000
        var input = Data()
        var buf = [UInt8](repeating: 0, count: 16_384)
        while true {
            let nowNs = DispatchTime.now().uptimeNanoseconds
            guard nowNs < readDeadlineNs else {
                writeInteropResponse(.fallback(reason: "Stdin JSON read timed out"))
                return 0
            }
            let remainingMs = Int32(min(Int64(Int32.max), Int64((readDeadlineNs - nowNs) / 1_000_000) + 1))
            var pfd = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
            let pollRC = Darwin.poll(&pfd, 1, remainingMs)
            if pollRC == 0 {
                writeInteropResponse(.fallback(reason: "Stdin JSON read timed out"))
                return 0
            }
            if pollRC < 0 {
                if errno == EINTR { continue }
                break
            }
            let n = buf.withUnsafeMutableBytes { raw -> ssize_t in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.read(STDIN_FILENO, base, raw.count)
            }
            if n < 0 {
                if errno == EINTR { continue }
                break
            }
            if n == 0 { break }
            if input.count + n > maxBytes {
                writeInteropResponse(.fallback(reason: "Request frame exceeds \(maxBytes) bytes limit"))
                return 0
            }
            input.append(contentsOf: buf[0..<n])
        }

        // Trim trailing newlines/whitespace for JSON decode
        while let last = input.last, last == 0x0A || last == 0x0D || last == 0x20 || last == 0x09 {
            input.removeLast()
        }
        guard !input.isEmpty else {
            writeInteropResponse(.fallback(reason: "Empty stdin JSON payload"))
            return 0
        }

        let request: PasteInteropRequest
        do {
            request = try JSONDecoder().decode(PasteInteropRequest.self, from: input)
        } catch {
            writeInteropResponse(.fallback(reason: "Malformed JSON request: \(error.localizedDescription)"))
            return 0
        }

        if let expectedPID, request.targetPid != expectedPID {
            writeInteropResponse(.fallback(
                requestId: request.requestId,
                reason: "CLI --pid \(expectedPID) does not match payload targetPid \(request.targetPid)"
            ))
            return 0
        }

        let service = NexusDroidService()

        // Fast-path: if the host app's UDS bridge is running, re-encode compact single-line JSON (R15-P2-01)
        // so multi-line / pretty-printed stdin payloads are never truncated at line 1!
        // Only fall through to direct CLI execution on confirmed pre-submission `.unavailable` (`ENOENT`/`ECONNREFUSED`)
        // so post-submission read timeout/close NEVER duplicates delivery!
        if !noUDSForward {
            do {
                let compactEncoder = JSONEncoder()
                compactEncoder.outputFormatting = [.withoutEscapingSlashes]
                let compactLine = try compactEncoder.encode(request)
                let sendResult = try PasteInteropUDSClient.sendDetailed(
                    requestLineData: compactLine,
                    to: service.paths.interopSocketURL,
                    connectTimeoutMs: 500,
                    readTimeoutMs: 4_500
                )
                switch sendResult {
                case .response(var line):
                    if line.last != 0x0A { line.append(0x0A) }
                    FileHandle.standardOutput.write(line)
                    fflush(stdout)
                    return 0
                case .ambiguous(let reason):
                    writeInteropResponse(.fallback(requestId: request.requestId, reason: reason))
                    return 0
                case .unavailable:
                    break
                }
            } catch {
                writeInteropResponse(.fallback(
                    requestId: request.requestId,
                    reason: "Interop UDS verification failed: \(error.localizedDescription)"
                ))
                return 0
            }
        }

        // Direct CLI fallback execution (synchronously for text/small files; detached worker for large `.zip` batches & delayed clear)
        let outcome = await service.pasteInterop.deliver(
            request,
            allowInProcessAsyncQueue: false,
            returnDetachedJobForLargeTransfer: true
        )

        if let job = outcome.detachedJob {
            do {
                try spawnDetachedInteropWorker(job: job, appSupportDir: service.paths.appSupportDir)
            } catch {
                // R16-P1-01: Clean up FD-staged temp files whenever detached worker spawn fails so disk never leaks
                PasteInteropEngine.cleanupStagedFiles(job.files, stagingDirectory: service.pasteInterop.stagingDirectory)
                // R15-P2-03: If sync delivery ALREADY succeeded (queued != true) and only delayed-clear spawn failed,
                // keep `delivered` (log warning to stderr) so NemessixPaste does NOT double-paste via Ctrl+V!
                if outcome.response.isDelivered && outcome.response.queued != true {
                    Output.error("Warning: failed to schedule delayed guest clipboard clear: \(error.localizedDescription)")
                } else if outcome.response.queued == true {
                    writeInteropResponse(.fallback(
                        requestId: request.requestId,
                        avdName: job.avdName,
                        reason: "Failed to queue detached interop worker: \(error.localizedDescription)"
                    ))
                    return 0
                }
            }
        }

        writeInteropResponse(outcome.response)
        return 0
    }

    private static func writeInteropResponse(_ response: PasteInteropResponse) {
        FileHandle.standardOutput.write(response.encodedLineData())
        fflush(stdout)
    }

    private static func spawnDetachedInteropWorker(job: PasteInteropBackgroundJob, appSupportDir: URL) throws {
        // R15-P1-01: Validate tmpDir via InteropBridgeServer.prepareSecureParentDirectory (0700, non-symlink, same UID)
        let tmpDir = try InteropBridgeServer.prepareSecureParentDirectory(
            appSupportDir.appendingPathComponent("tmp", isDirectory: true)
        )

        let jobURL = tmpDir.appendingPathComponent("interop-job-\(UUID().uuidString).json")
        let data = try JSONEncoder().encode(job)
        let fd = Darwin.open(jobURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw CLIError.failure("Cannot create interop job file (\(String(cString: strerror(errno))))")
        }
        do {
            try data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var written = 0
                while written < raw.count {
                    let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                    if n < 0 {
                        if errno == EINTR { continue }
                        throw CLIError.failure("Failed writing interop job file (\(String(cString: strerror(errno))))")
                    }
                    written += n
                }
            }
            _ = Darwin.close(fd)
        } catch {
            _ = Darwin.close(fd)
            _ = Darwin.unlink(jobURL.path)
            throw error
        }

        let execPath: String = {
            if let path = Bundle.main.executablePath, !path.isEmpty { return path }
            let arg0 = CommandLine.arguments[0]
            if let resolved = Darwin.realpath(arg0, nil) {
                defer { free(resolved) }
                return String(cString: resolved)
            }
            return arg0
        }()

        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&fileActions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addopen(&fileActions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)

        var spawnAttr: posix_spawnattr_t?
        posix_spawnattr_init(&spawnAttr)
        defer { posix_spawnattr_destroy(&spawnAttr) }
        posix_spawnattr_setflags(&spawnAttr, Int16(POSIX_SPAWN_SETPGROUP))
        posix_spawnattr_setpgroup(&spawnAttr, 0)

        var cArgs: [UnsafeMutablePointer<CChar>?] = [
            strdup(execPath),
            strdup("interop-deliver"),
            strdup("--run-job"),
            strdup(jobURL.path),
            nil
        ]
        defer { for p in cArgs { free(p) } }

        let env = ProcessInfo.processInfo.environment
        var cEnv: [UnsafeMutablePointer<CChar>?] = env.map { strdup("\($0.key)=\($0.value)") }
        cEnv.append(nil)
        defer { for p in cEnv { free(p) } }

        var workerPID: pid_t = 0
        let rc = posix_spawn(&workerPID, execPath, &fileActions, &spawnAttr, &cArgs, &cEnv)
        guard rc == 0, workerPID > 0 else {
            _ = Darwin.unlink(jobURL.path)
            throw CLIError.failure("posix_spawn failed (\(String(cString: strerror(rc))))")
        }
    }

    private static func runDetachedInteropJob(at jobURL: URL) async throws -> Int32 {
        // R15-P1-01: NEVER register unconditional defer { unlink } before validation!
        // 1) Strictly confine jobURL to canonical <appSupport>/tmp/interop-job-*.json
        let service = NexusDroidService()
        let canonicalTmpDir = try InteropBridgeServer.prepareSecureParentDirectory(
            service.paths.appSupportDir.appendingPathComponent("tmp", isDirectory: true)
        )
        let fileName = jobURL.lastPathComponent
        guard fileName.hasPrefix("interop-job-"),
              fileName.hasSuffix(".json"),
              !fileName.contains("/"),
              !fileName.contains(".."),
              !PasteInteropValidator.containsControlCharacters(fileName) else {
            throw CLIError.failure("Refusing interop job file outside allowed naming pattern.")
        }
        let parentDir = jobURL.deletingLastPathComponent()
        let canonicalParent: String = {
            guard let ptr = Darwin.realpath(parentDir.path, nil) else { return parentDir.standardizedFileURL.path }
            defer { free(ptr) }
            return String(cString: ptr)
        }()
        guard canonicalParent == canonicalTmpDir.path else {
            throw CLIError.failure("Refusing interop job file outside canonical appSupport/tmp directory.")
        }
        let verifiedJobPath = canonicalTmpDir.appendingPathComponent(fileName).path

        // 2) Open via O_NOFOLLOW and verify fstat(fd) (closes lstat->read TOCTOU; never deletes rejected files!)
        let fd = Darwin.open(verifiedJobPath, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else {
            throw CLIError.failure("Refusing missing or symlinked interop job file.")
        }
        var st = stat()
        guard fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == geteuid(),
              (st.st_mode & 0o077) == 0,
              st.st_size > 0,
              Int(st.st_size) <= PasteInteropValidator.maxFrameBytes else {
            _ = Darwin.close(fd)
            throw CLIError.failure("Refusing insecure, oversized, or non-regular interop job file.")
        }

        // Bounded read directly from verified FD
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 16_384)
        while true {
            let n = buf.withUnsafeMutableBytes { raw -> ssize_t in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.read(fd, base, raw.count)
            }
            if n < 0 {
                if errno == EINTR { continue }
                _ = Darwin.close(fd)
                throw CLIError.failure("Failed reading interop job file.")
            }
            if n == 0 { break }
            if data.count + n > PasteInteropValidator.maxFrameBytes {
                _ = Darwin.close(fd)
                throw CLIError.failure("Interop job file exceeded maximum size.")
            }
            data.append(contentsOf: buf[0..<n])
        }
        _ = Darwin.close(fd)

        let job = try JSONDecoder().decode(PasteInteropBackgroundJob.self, from: data)

        // 3) Only AFTER full confinement + fstat + decode pass: unlink immediately BEFORE running transfer
        //    so rejected files are untouched AND a crash during long transfer leaves no plaintext job file behind!
        _ = Darwin.unlink(verifiedJobPath)

        _ = try await service.pasteInterop.executeFileTransferJob(job)
        return 0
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
                  --fix [--skip-image] [--image <pkg>] [--proxy <url>] [--sdk-root <dir>] [--yes]
                                     Install only missing required Java/SDK components
              bootstrap              Provision a private Java runtime + Android SDK (no Android Studio)
                  --skip-image --image <pkg> --proxy <url> --mirror <https-url> --sdk-root <dir>
                  --assets all|none|<id1,id2> --plan-only|--dry-run --force --yes
              assets <subcommand>    Manage SHA-256 pinned helper assets (magisk, rootAVD, cmfa, adbkeyboard)
                  list | fetch <id|all> [--mirror <url>] | verify | import <id> <file> [--allow-unverified]
                  | remove <id>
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
              interop-deliver --pid <emuPid> --stdin-json
                                     Deliver a nexus.paste.interop.v1 payload to a running emulator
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
} catch let error as BootstrapError {
    if case .invalidOption = error {
        Output.error(error.localizedDescription)
        Output.error("Run 'nexus-droid --help' for usage.")
        exitCode = 2
    } else {
        Output.error(error.localizedDescription)
        exitCode = 1
    }
} catch {
    Output.error(error.localizedDescription)
    exitCode = 1
}
exit(exitCode)
