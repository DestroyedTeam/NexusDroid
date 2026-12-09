import Foundation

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
        if let javaHome {
            env["JAVA_HOME"] = javaHome.path
            pathParts.insert(javaHome.appendingPathComponent("bin").path, at: 0)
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
    public static func detect(fileManager: FileManager = .default) -> SDKPaths {
        let home = fileManager.homeDirectoryForCurrentUser
        let env = ProcessInfo.processInfo.environment

        let sdkRoot: URL = {
            for key in ["ANDROID_HOME", "ANDROID_SDK_ROOT"] {
                if let val = env[key], !val.isEmpty, fileManager.fileExists(atPath: val) {
                    return URL(fileURLWithPath: val, isDirectory: true)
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

        let javaHome: URL? = {
            var candidates: [String] = []
            if let val = env["JAVA_HOME"], !val.isEmpty {
                candidates.append(val)
            }
            candidates.append(contentsOf: [
                "/Applications/Android Studio.app/Contents/jbr/Contents/Home",
                "/Applications/Android Studio Preview.app/Contents/jbr/Contents/Home",
                "/Library/Java/JavaVirtualMachines/zulu-17.jdk/Contents/Home",
                "/Library/Java/JavaVirtualMachines/temurin-17.jdk/Contents/Home"
            ])
            for path in candidates {
                let javaBin = (path as NSString).appendingPathComponent("bin/java")
                if fileManager.isExecutableFile(atPath: javaBin) {
                    return URL(fileURLWithPath: path, isDirectory: true)
                }
            }
            return nil
        }()

        let hostClash = home.appendingPathComponent("Library/Application Support/mihomo-party/work/config.yaml")
        let stagingDir = home.appendingPathComponent("Documents/AndroidAVD/staging/avd33_setup", isDirectory: true)
        let mumuBackup = home.appendingPathComponent("Documents/MooPlayer/vm_profiles_backup.json")
        let appSupport = home.appendingPathComponent("Library/Application Support/NexusDroid", isDirectory: true)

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
            checks.append(.init(name: "JAVA_HOME", ok: false, detail: "No JDK/JBR found (install Android Studio JBR)"))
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
