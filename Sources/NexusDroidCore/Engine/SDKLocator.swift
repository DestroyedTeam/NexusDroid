import Foundation
import Synchronization

public struct SDKPaths: Sendable, Equatable {
    public let sdkRoot: URL
    public let avdHome: URL
    public let javaHome: URL?
    public let adbURL: URL
    public let emulatorURL: URL
    public let avdManagerURL: URL
    public let sdkManagerURL: URL
    public let hostClashConfigURL: URL
    public let stagingAssetsDir: URL
    public let mumuBackupURL: URL
    public let appSupportDir: URL

    public init(
        sdkRoot: URL,
        avdHome: URL,
        javaHome: URL?,
        hostClashConfigURL: URL,
        stagingAssetsDir: URL,
        mumuBackupURL: URL,
        appSupportDir: URL
    ) {
        self.sdkRoot = sdkRoot
        self.avdHome = avdHome
        self.javaHome = javaHome
        self.adbURL = sdkRoot.appendingPathComponent("platform-tools/adb")
        self.emulatorURL = sdkRoot.appendingPathComponent("emulator/emulator")
        self.avdManagerURL = sdkRoot.appendingPathComponent("cmdline-tools/latest/bin/avdmanager")
        self.sdkManagerURL = sdkRoot.appendingPathComponent("cmdline-tools/latest/bin/sdkmanager")
        self.hostClashConfigURL = hostClashConfigURL
        self.stagingAssetsDir = stagingAssetsDir
        self.mumuBackupURL = mumuBackupURL
        self.appSupportDir = appSupportDir
    }

    public var baseEnvironment: [String: String] {
        var env: [String: String] = [
            "ANDROID_HOME": sdkRoot.path,
            "ANDROID_SDK_ROOT": sdkRoot.path,
            "ANDROID_AVD_HOME": avdHome.path
        ]
        var pathParts = [
            sdkRoot.appendingPathComponent("platform-tools").path,
            sdkRoot.appendingPathComponent("emulator").path,
            sdkRoot.appendingPathComponent("cmdline-tools/latest/bin").path
        ]
        let resolvedJavaHome: URL? = {
            let fm = FileManager.default
            if let javaHome,
               fm.isExecutableFile(atPath: javaHome.appendingPathComponent("bin/java").path) {
                return javaHome
            }
            let managedBin = managedJRESymlinkURL.appendingPathComponent("bin/java").path
            if fm.isExecutableFile(atPath: managedBin) {
                return managedJRESymlinkURL
            }
            return nil
        }()
        if let resolvedJavaHome {
            env["JAVA_HOME"] = resolvedJavaHome.path
            pathParts.insert(resolvedJavaHome.appendingPathComponent("bin").path, at: 0)
        }
        if let existing = ProcessInfo.processInfo.environment["PATH"], !existing.isEmpty {
            pathParts.append(existing)
        } else {
            pathParts.append("/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin")
        }
        env["PATH"] = pathParts.joined(separator: ":")
        return env
    }

    public var cmfaAPKURL: URL {
        let appLocal = appSupportDir.appendingPathComponent("assets/cmfa.apk")
        if FileManager.default.fileExists(atPath: appLocal.path) { return appLocal }
        return stagingAssetsDir.appendingPathComponent("cmfa.apk")
    }

    public var magiskAPKURL: URL {
        let appLocal = appSupportDir.appendingPathComponent("assets/magisk.apk")
        if FileManager.default.fileExists(atPath: appLocal.path) { return appLocal }
        return stagingAssetsDir.appendingPathComponent("magisk.apk")
    }

    /// Root of the Nexus Droid managed private Java runtimes (`<appSupport>/runtime/jre`).
    public var managedJRERootURL: URL {
        appSupportDir.appendingPathComponent("runtime/jre", isDirectory: true)
    }

    /// `JAVA_HOME` of the currently-selected managed JRE (`<appSupport>/runtime/jre/current/Contents/Home`).
    public var managedJRESymlinkURL: URL {
        managedJRERootURL.appendingPathComponent("current/Contents/Home", isDirectory: true)
    }

    /// On-demand managed asset directory (`<appSupport>/assets`).
    public var assetsDirURL: URL {
        appSupportDir.appendingPathComponent("assets", isDirectory: true)
    }

    /// Local Unix Domain Socket for NemessixPaste / Nexus Paste interop (`<appSupport>/interop.sock`).
    public var interopSocketURL: URL {
        appSupportDir.appendingPathComponent("interop.sock")
    }

    /// SHA-256 verified embedded `scrcpy-server` JAR managed by `AssetBootstrapEngine` (`UX-07`).
    public var scrcpyServerURL: URL {
        assetsDirURL.appendingPathComponent("scrcpy-server-5.1.jar")
    }

    /// ADBKeyboard APK: managed `assets/adbkeyboard.apk` first; legacy `staging/ADBKeyboard.apk` only when the
    /// managed copy is absent and the staged copy exists.
    public var adbKeyboardAPKURL: URL {
        let appLocal = assetsDirURL.appendingPathComponent("adbkeyboard.apk")
        let fm = FileManager.default
        if fm.fileExists(atPath: appLocal.path) { return appLocal }
        let staged = stagingAssetsDir.appendingPathComponent("ADBKeyboard.apk")
        if fm.fileExists(atPath: staged.path) { return staged }
        return appLocal
    }

    public var rootAVDDirURL: URL {
        let appLocal = appSupportDir.appendingPathComponent("assets/rootAVD")
        if FileManager.default.fileExists(atPath: appLocal.appendingPathComponent("rootAVD.sh").path) {
            return appLocal
        }
        return stagingAssetsDir.appendingPathComponent("rootAVD")
    }

    /// Discovers host Clash Party config plus any staged/registered residential node YAML sources (RUNTIME-F-05).
    public var clashConfigSourceURLs: [URL] {
        let fm = FileManager.default
        var urls: [URL] = []
        if fm.fileExists(atPath: hostClashConfigURL.path) {
            urls.append(hostClashConfigURL)
        }
        let customSourcesDir = appSupportDir.appendingPathComponent("clash-sources", isDirectory: true)
        if let files = try? fm.contentsOfDirectory(at: customSourcesDir, includingPropertiesForKeys: nil) {
            for f in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
            where f.pathExtension.lowercased() == "yaml" || f.pathExtension.lowercased() == "yml" {
                urls.append(f)
            }
        }
        for sub in ["kr", "uk", "us"] {
            let staged = stagingAssetsDir.appendingPathComponent("\(sub)/config.yaml")
            if fm.fileExists(atPath: staged.path) {
                urls.append(staged)
            }
        }
        return urls
    }
}

public enum SDKLocator {
    /// Minimum Java feature release required by Android `cmdline-tools` (`sdkmanager` / `avdmanager`).
    public static let minimumJavaMajorVersion = 17

    /// Level-3 candidates: Android Studio bundled JetBrains Runtime.
    public static let androidStudioJBRPaths: [String] = [
        "/Applications/Android Studio.app/Contents/jbr/Contents/Home",
        "/Applications/Android Studio Preview.app/Contents/jbr/Contents/Home"
    ]

    /// Level-5 candidates: fixed well-known JVM install locations.
    public static let fallbackJVMPaths: [String] = [
        "/Library/Java/JavaVirtualMachines/temurin-21.jdk/Contents/Home",
        "/Library/Java/JavaVirtualMachines/zulu-21.jdk/Contents/Home",
        "/Library/Java/JavaVirtualMachines/temurin-17.jdk/Contents/Home",
        "/Library/Java/JavaVirtualMachines/zulu-17.jdk/Contents/Home",
        "/opt/homebrew/opt/openjdk@21/libexec/openjdk.jdk/Contents/Home",
        "/opt/homebrew/opt/openjdk@17/libexec/openjdk.jdk/Contents/Home"
    ]

    /// Environment switch that skips levels 3–5 (Android Studio JBR, `/usr/libexec/java_home`, fixed JVM paths)
    /// so bare-metal sandboxes cannot silently pick up a host Java runtime.
    public static let isolateSystemJavaEnvironmentKey = "NEXUS_DROID_ISOLATE_SYSTEM_JAVA"

    /// Environment override for the Nexus Droid application-support directory.
    public static let appSupportEnvironmentKey = "NEXUS_DROID_APP_SUPPORT"

    public static func detect(
        fileManager: FileManager = .default,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL? = nil
    ) -> SDKPaths {
        let env = environment
        let home: URL = {
            if let homeDirectory { return homeDirectory }
            if let envHome = nonEmptyPath(env["HOME"]) {
                return URL(fileURLWithPath: envHome, isDirectory: true).standardizedFileURL
            }
            return fileManager.homeDirectoryForCurrentUser
        }()

        let appSupport: URL = {
            if let val = nonEmptyPath(env[appSupportEnvironmentKey]) {
                return URL(fileURLWithPath: val, isDirectory: true).standardizedFileURL
            }
            return home.appendingPathComponent("Library/Application Support/NexusDroid", isDirectory: true)
        }()

        // An explicitly configured ANDROID_HOME / ANDROID_SDK_ROOT is always honored, even when the directory
        // does not exist yet, so a bare-metal bootstrap lands in exactly that location.
        let sdkRoot: URL = {
            for key in ["ANDROID_HOME", "ANDROID_SDK_ROOT"] {
                if let val = nonEmptyPath(env[key]) {
                    return URL(fileURLWithPath: val, isDirectory: true).standardizedFileURL
                }
            }
            return home.appendingPathComponent("Library/Android/sdk", isDirectory: true)
        }()

        let avdHome: URL = {
            if let val = env["ANDROID_AVD_HOME"], !val.isEmpty {
                return URL(fileURLWithPath: val, isDirectory: true)
            }
            return home.appendingPathComponent(".android/avd", isDirectory: true)
        }()

        let javaHome = detectJavaHome(appSupportDir: appSupport, environment: env, fileManager: fileManager)

        let hostClash = home.appendingPathComponent("Library/Application Support/mihomo-party/work/config.yaml")
        let stagingDir = home.appendingPathComponent("Documents/AndroidAVD/staging/avd33_setup", isDirectory: true)
        let mumuBackup = home.appendingPathComponent("Documents/MooPlayer/vm_profiles_backup.json")

        return SDKPaths(
            sdkRoot: sdkRoot,
            avdHome: avdHome,
            javaHome: javaHome,
            hostClashConfigURL: hostClash,
            stagingAssetsDir: stagingDir,
            mumuBackupURL: mumuBackup,
            appSupportDir: appSupport
        )
    }

    // MARK: - Java runtime detection (6-level deterministic chain)

    /// Production 6-level JRE detection. Every candidate must expose an executable `bin/java` whose
    /// `java -version` major release is `>= 17`:
    /// 1. `JAVA_HOME` · 2. managed `<appSupport>/runtime/jre/current/Contents/Home` · 3. Android Studio JBR ·
    /// 4. `/usr/libexec/java_home -v 17+` · 5. fixed JVM fallback paths · 6. `nil`.
    /// Levels 3–5 are skipped when `NEXUS_DROID_ISOLATE_SYSTEM_JAVA=1`.
    public static func detectJavaHome(
        appSupportDir: URL,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default
    ) -> URL? {
        detectJavaHome(
            appSupportDir: appSupportDir,
            environment: environment,
            fileManager: fileManager,
            versionProbe: { javaMajorVersion(at: $0) }
        )
    }

    /// Injectable variant for deterministic tests. `versionProbe` receives the candidate's `<home>/bin/java`
    /// executable URL and returns its major version (or `nil`). `systemJavaHomeProbe` replaces the
    /// `/usr/libexec/java_home -v 17+` lookup (level 4); the path lists replace levels 3 and 5.
    public static func detectJavaHome(
        appSupportDir: URL,
        environment: [String: String],
        fileManager: FileManager,
        versionProbe: (URL) -> Int?,
        systemJavaHomeProbe: (() -> URL?)? = nil,
        androidStudioCandidates: [String] = SDKLocator.androidStudioJBRPaths,
        fallbackCandidates: [String] = SDKLocator.fallbackJVMPaths
    ) -> URL? {
        func accept(_ home: URL) -> URL? {
            let javaBin = home.appendingPathComponent("bin/java")
            guard fileManager.isExecutableFile(atPath: javaBin.path) else { return nil }
            guard let major = versionProbe(javaBin), major >= minimumJavaMajorVersion else { return nil }
            return home
        }

        // 1. Explicit JAVA_HOME.
        if let val = nonEmptyPath(environment["JAVA_HOME"]),
           let hit = accept(URL(fileURLWithPath: val, isDirectory: true)) {
            return hit
        }

        // 2. Nexus Droid managed private runtime.
        let managed = appSupportDir.appendingPathComponent("runtime/jre/current/Contents/Home", isDirectory: true)
        if let hit = accept(managed) { return hit }

        if environment[isolateSystemJavaEnvironmentKey] == "1" { return nil }

        // 3. Android Studio bundled JBR.
        for path in androidStudioCandidates {
            if let hit = accept(URL(fileURLWithPath: path, isDirectory: true)) { return hit }
        }

        // 4. /usr/libexec/java_home -v 17+.
        let systemHome = systemJavaHomeProbe.map { $0() } ?? systemJavaHomeViaTool()
        if let systemHome, let hit = accept(systemHome) { return hit }

        // 5. Fixed JVM fallback paths.
        for path in fallbackCandidates {
            if let hit = accept(URL(fileURLWithPath: path, isDirectory: true)) { return hit }
        }

        // 6. Nothing usable.
        return nil
    }

    /// Parses `java -version` / `java --version` output into a feature-release number.
    /// `openjdk version "21.0.13.1"` → 21, `java version "17.0.9"` → 17, `1.8.0_392` → 8, `11.0.22` → 11.
    public static func parseJavaMajorVersion(_ output: String) -> Int? {
        var candidate: Substring?
        if let marker = output.range(of: "version \"") {
            let rest = output[marker.upperBound...]
            if let end = rest.firstIndex(of: "\"") {
                candidate = rest[..<end]
            }
        }
        if candidate == nil {
            candidate = output
                .split(whereSeparator: { $0.isWhitespace || $0 == "\"" })
                .first(where: { token in
                    guard let first = token.unicodeScalars.first else { return false }
                    return first.isASCII && CharacterSet.decimalDigits.contains(first)
                })
        }
        guard let raw = candidate else { return nil }
        let parts = raw.split(whereSeparator: { $0 == "." || $0 == "_" || $0 == "+" || $0 == "-" })
        guard let firstPart = parts.first, let first = asciiInt(firstPart) else { return nil }
        var major = first
        if first == 1, parts.count > 1, let second = asciiInt(parts[1]) {
            major = second
        }
        guard (1...999).contains(major) else { return nil }
        return major
    }

    /// Runs `<javaBin> -version` (cached per resolved binary path + mtime + size) and parses the major version.
    /// Returns `nil` when the binary is not executable, exits non-zero, times out, or prints no version.
    public static func javaMajorVersion(at javaBin: URL) -> Int? {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: javaBin.path) else { return nil }
        let resolved = javaBin.resolvingSymlinksInPath().path
        let attrs = try? fm.attributesOfItem(atPath: resolved)
        let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? -1
        let key = "\(resolved)|\(mtime)|\(size)"
        if let cached = javaVersionCache.withLock({ $0[key] }) {
            return cached.major
        }
        var env: [String: String] = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "C", "LC_ALL": "C"]
        if let home = ProcessInfo.processInfo.environment["HOME"] { env["HOME"] = home }
        var major: Int?
        if let result = try? SynchronousProcess.run(
            executable: javaBin.path,
            arguments: ["-version"],
            environment: env,
            timeout: 20
        ), !result.timedOut, result.exitCode == 0 {
            let text = (String(data: result.stderr, encoding: .utf8) ?? "")
                + "\n" + (String(data: result.stdout, encoding: .utf8) ?? "")
            major = parseJavaMajorVersion(text)
        }
        if let major {
            javaVersionCache.withLock { $0[key] = CachedJavaVersion(major: major) }
        } else {
            _ = javaVersionCache.withLock { $0.removeValue(forKey: key) }
        }
        return major
    }

    private struct CachedJavaVersion: Sendable {
        let major: Int?
    }

    private struct CachedSystemJavaHome: Sendable {
        let home: URL?
        let timestamp: Date
    }

    private static let javaVersionCache = Mutex<[String: CachedJavaVersion]>([:])
    private static let systemJavaHomeCache = Mutex<CachedSystemJavaHome?>(nil)

    /// Level-4 lookup via `/usr/libexec/java_home -v 17+` (cached for 5 minutes per process).
    static func systemJavaHomeViaTool() -> URL? {
        if let cached = systemJavaHomeCache.withLock({ $0 }), Date().timeIntervalSince(cached.timestamp) < 300 {
            return cached.home
        }
        let tool = "/usr/libexec/java_home"
        var home: URL?
        if FileManager.default.isExecutableFile(atPath: tool),
           let result = try? SynchronousProcess.run(
               executable: tool,
               arguments: ["-v", "\(minimumJavaMajorVersion)+"],
               environment: ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "C"],
               timeout: 10
           ), !result.timedOut, result.exitCode == 0 {
            let path = (String(data: result.stdout, encoding: .utf8) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if path.hasPrefix("/"), !path.contains("\n") {
                home = URL(fileURLWithPath: path, isDirectory: true)
            }
        }
        let snapshot = CachedSystemJavaHome(home: home, timestamp: Date())
        systemJavaHomeCache.withLock { $0 = snapshot }
        return home
    }

    private static func asciiInt(_ s: Substring) -> Int? {
        guard !s.isEmpty, s.count <= 4, s.unicodeScalars.allSatisfy({ $0.isASCII && CharacterSet.decimalDigits.contains($0) }) else {
            return nil
        }
        return Int(s)
    }

    static func nonEmptyPath(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return (trimmed as NSString).expandingTildeInPath
    }

    public static func installedSystemImages(paths: SDKPaths, fileManager: FileManager = .default) -> [SystemImageInfo] {
        let sysRoot = paths.sdkRoot.appendingPathComponent("system-images", isDirectory: true)
        guard let apiDirs = try? fileManager.contentsOfDirectory(at: sysRoot, includingPropertiesForKeys: nil) else {
            return []
        }
        var results: [SystemImageInfo] = []
        for apiURL in apiDirs where apiURL.lastPathComponent.hasPrefix("android-") {
            let apiStr = apiURL.lastPathComponent.replacingOccurrences(of: "android-", with: "")
            guard let apiLevel = Int(apiStr) else { continue }
            guard let tagDirs = try? fileManager.contentsOfDirectory(at: apiURL, includingPropertiesForKeys: nil) else { continue }
            for tagURL in tagDirs {
                let tag = tagURL.lastPathComponent
                guard !tag.hasPrefix(".") else { continue }
                guard let abiDirs = try? fileManager.contentsOfDirectory(at: tagURL, includingPropertiesForKeys: nil) else { continue }
                for abiURL in abiDirs {
                    let abi = abiURL.lastPathComponent
                    guard !abi.hasPrefix(".") else { continue }
                    let ramdisk = abiURL.appendingPathComponent("ramdisk.img")
                    guard fileManager.fileExists(atPath: ramdisk.path) else { continue }
                    let ramdiskOrig = abiURL.appendingPathComponent("ramdisk.img.orig")
                    results.append(SystemImageInfo(
                        packageID: "system-images;android-\(apiLevel);\(tag);\(abi)",
                        apiLevel: apiLevel,
                        tag: tag,
                        abi: abi,
                        isInstalled: true,
                        hasRamdiskBackup: fileManager.fileExists(atPath: ramdiskOrig.path)
                    ))
                }
            }
        }
        return results.sorted { ($0.apiLevel, $0.tag, $0.abi) < ($1.apiLevel, $1.tag, $1.abi) }
    }

    public static func runDoctor(paths: SDKPaths, fileManager: FileManager = .default) -> DoctorReport {
        var checks: [DoctorReport.CheckItem] = []

        func checkExec(_ name: String, _ url: URL) {
            let ok = fileManager.isExecutableFile(atPath: url.path)
            checks.append(.init(name: name, ok: ok, detail: ok ? url.path : "Missing: \(url.path)"))
        }

        checkExec("adb", paths.adbURL)
        checkExec("emulator", paths.emulatorURL)
        checkExec("avdmanager", paths.avdManagerURL)
        checkExec("sdkmanager", paths.sdkManagerURL)

        if let javaHome = paths.javaHome {
            checks.append(.init(name: "JAVA_HOME", ok: true, detail: javaHome.path))
        } else {
            checks.append(.init(
                name: "JAVA_HOME",
                ok: false,
                detail: "No Java 17+ runtime found (run 'nexus-droid bootstrap' or 'doctor --fix')"
            ))
        }

        let clashOK = fileManager.fileExists(atPath: paths.hostClashConfigURL.path)
        checks.append(.init(
            name: "Host Clash Party Config",
            ok: clashOK,
            detail: clashOK ? paths.hostClashConfigURL.path : "Optional: \(paths.hostClashConfigURL.path) not found"
        ))

        let rootAVDScript = paths.rootAVDDirURL.appendingPathComponent("rootAVD.sh")
        let rootAVDOK = fileManager.fileExists(atPath: rootAVDScript.path)
        checks.append(.init(
            name: "rootAVD",
            ok: rootAVDOK,
            detail: rootAVDOK ? rootAVDScript.path : "Optional: rootAVD.sh not staged"
        ))

        let cmfaOK = fileManager.fileExists(atPath: paths.cmfaAPKURL.path)
        checks.append(.init(
            name: "Clash Meta APK",
            ok: cmfaOK,
            detail: cmfaOK ? paths.cmfaAPKURL.path : "Optional: cmfa.apk not staged"
        ))

        let magiskOK = fileManager.fileExists(atPath: paths.magiskAPKURL.path)
        checks.append(.init(
            name: "Magisk APK",
            ok: magiskOK,
            detail: magiskOK ? paths.magiskAPKURL.path : "Optional: magisk.apk not staged"
        ))

        let adbKeyboardURL = paths.adbKeyboardAPKURL
        let adbKeyboardOK = fileManager.fileExists(atPath: adbKeyboardURL.path)
        checks.append(.init(
            name: "ADBKeyboard APK",
            ok: adbKeyboardOK,
            detail: adbKeyboardOK ? adbKeyboardURL.path : "Optional: adbkeyboard.apk not staged"
        ))

        let images = installedSystemImages(paths: paths, fileManager: fileManager)
        var protectedFound: [String] = []
        var protectedStates: [ProtectedAVDState] = []
        for name in ProtectedAVDGuard.defaultProtectedNames.sorted() {
            let ini = paths.avdHome.appendingPathComponent("\(name).ini")
            let cfg = paths.avdHome.appendingPathComponent("\(name).avd/config.ini")
            if fileManager.fileExists(atPath: ini.path) {
                protectedFound.append(name)
                protectedStates.append(ProtectedAVDState(
                    name: name,
                    protectionState: "externalProtected",
                    iniSHA256: try? ProtectedAVDGuard.sha256Hex(of: ini),
                    configSHA256: try? ProtectedAVDGuard.sha256Hex(of: cfg)
                ))
            }
        }

        let sdkReady = fileManager.isExecutableFile(atPath: paths.adbURL.path)
            && fileManager.isExecutableFile(atPath: paths.emulatorURL.path)
            && fileManager.isExecutableFile(atPath: paths.avdManagerURL.path)
            && fileManager.isExecutableFile(atPath: paths.sdkManagerURL.path)
        let jbrDetected = paths.javaHome != nil

        return DoctorReport(
            checks: checks,
            installedImages: images,
            protectedAVDs: protectedFound,
            sdkReady: sdkReady,
            jbrDetected: jbrDetected,
            protectedAVDStates: protectedStates
        )
    }
}

// MARK: - Synchronous bounded child process (internal)

/// Minimal blocking process runner used for short probes (`java -version`, `java_home`, `tar`, `ditto`, `xattr`).
/// Never inherits a TTY, enforces a hard timeout (SIGTERM → SIGKILL) and never raises SIGPIPE on stdin writes.
enum SynchronousProcess {
    struct Result: Sendable {
        let exitCode: Int32
        let stdout: Data
        let stderr: Data
        let timedOut: Bool

        var stdoutString: String { String(data: stdout, encoding: .utf8) ?? "" }
        var stderrString: String { String(data: stderr, encoding: .utf8) ?? "" }
    }

    private final class DataSink: Sendable {
        private let storage = Mutex(Data())
        func set(_ data: Data) { storage.withLock { $0 = data } }
        func get() -> Data { storage.withLock { $0 } }
    }

    static func run(
        executable: String,
        arguments: [String],
        environment: [String: String]? = nil,
        stdinData: Data? = nil,
        timeout: TimeInterval
    ) throws -> Result {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let environment { process.environment = environment }

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        let inPipe: Pipe? = stdinData == nil ? nil : Pipe()
        if let inPipe {
            process.standardInput = inPipe
        } else {
            process.standardInput = FileHandle.nullDevice
        }

        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }

        try process.run()

        let outHandle = outPipe.fileHandleForReading
        let errHandle = errPipe.fileHandleForReading
        let outSink = DataSink()
        let errSink = DataSink()
        let readers = DispatchGroup()
        readers.enter()
        DispatchQueue.global(qos: .utility).async {
            outSink.set(outHandle.readDataToEndOfFile())
            readers.leave()
        }
        readers.enter()
        DispatchQueue.global(qos: .utility).async {
            errSink.set(errHandle.readDataToEndOfFile())
            readers.leave()
        }

        if let inPipe, let stdinData {
            let writer = inPipe.fileHandleForWriting
            _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
            if !stdinData.isEmpty {
                try? writer.write(contentsOf: stdinData)
            }
            try? writer.close()
        }

        var timedOut = false
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            timedOut = true
            process.terminate()
            if exited.wait(timeout: .now() + 3) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                exited.wait()
            }
        }
        // Grandchildren may keep the pipes open; never block forever on them.
        _ = readers.wait(timeout: .now() + 5)

        return Result(
            exitCode: process.terminationStatus,
            stdout: outSink.get(),
            stderr: errSink.get(),
            timedOut: timedOut
        )
    }
}
