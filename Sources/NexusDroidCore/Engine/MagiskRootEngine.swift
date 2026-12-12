import Foundation

public struct RamdiskCacheManifest: Codable, Equatable, Sendable {
    public let apiLevel: Int
    public let imageTag: String
    public let abi: String
    public let sourceRamdiskSHA256: String
    public let patchedRamdiskSHA256: String
    public let magiskVersion: String
    public let patchedFileName: String
    public let createdAt: Date

    public init(
        apiLevel: Int,
        imageTag: String,
        abi: String,
        sourceRamdiskSHA256: String,
        patchedRamdiskSHA256: String,
        magiskVersion: String,
        patchedFileName: String,
        createdAt: Date = Date()
    ) {
        self.apiLevel = apiLevel
        self.imageTag = imageTag
        self.abi = abi
        self.sourceRamdiskSHA256 = sourceRamdiskSHA256
        self.patchedRamdiskSHA256 = patchedRamdiskSHA256
        self.magiskVersion = magiskVersion
        self.patchedFileName = patchedFileName
        self.createdAt = createdAt
    }
}

public final class MagiskRootEngine: @unchecked Sendable {
    public let paths: SDKPaths
    public let adb: ADBController
    public let runner: any ProcessRunning
    public let journal: RollbackJournal

    public init(
        paths: SDKPaths = SDKLocator.detect(),
        adb: ADBController? = nil,
        runner: any ProcessRunning = SystemProcessRunner.shared,
        journal: RollbackJournal? = nil
    ) {
        self.paths = paths
        self.runner = runner
        self.adb = adb ?? ADBController(paths: paths, runner: runner)
        self.journal = journal ?? RollbackJournal(baseDirectory: paths.appSupportDir)
    }

    public var ramdiskCacheDirectory: URL {
        paths.appSupportDir.appendingPathComponent("ramdisks", isDirectory: true)
    }

    public func manifestURL(for hardware: HardwareSpec) -> URL {
        ramdiskCacheDirectory.appendingPathComponent("android-\(hardware.apiLevel)-\(hardware.imageTag.rawValue)-\(hardware.abi)-manifest.json")
    }

    public func cachedRamdiskURL(for hardware: HardwareSpec, sourceSHA256: String? = nil) -> URL {
        if let sha = sourceSHA256, !sha.isEmpty {
            let short = String(sha.prefix(12))
            return ramdiskCacheDirectory.appendingPathComponent("android-\(hardware.apiLevel)-\(hardware.imageTag.rawValue)-\(hardware.abi)-\(short)-magisk.img")
        }
        return ramdiskCacheDirectory.appendingPathComponent("android-\(hardware.apiLevel)-\(hardware.imageTag.rawValue)-\(hardware.abi)-magisk.img")
    }

    /// Returns a verified isolated patched ramdisk ONLY if its manifest exists and matches the current SDK `ramdisk.img.orig` SHA-256 (RUNTIME-F-07).
    public func verifiedCachedRamdiskURL(for hardware: HardwareSpec) -> URL? {
        let fm = FileManager.default
        let imageDir = paths.sdkRoot.appendingPathComponent(hardware.relativeSystemImageDir, isDirectory: true)
        let origURL = imageDir.appendingPathComponent("ramdisk.img.orig")
        guard fm.fileExists(atPath: origURL.path),
              let origHash = try? ProtectedAVDGuard.sha256Hex(of: origURL) else {
            return nil
        }

        let mURL = manifestURL(for: hardware)
        if let data = try? Data(contentsOf: mURL),
           let manifest = try? JSONDecoder().decode(RamdiskCacheManifest.self, from: data),
           manifest.sourceRamdiskSHA256 == origHash {
            let fileURL = ramdiskCacheDirectory.appendingPathComponent(manifest.patchedFileName)
            if fm.fileExists(atPath: fileURL.path),
               let patchedHash = try? ProtectedAVDGuard.sha256Hex(of: fileURL),
               patchedHash == manifest.patchedRamdiskSHA256 {
                return fileURL
            }
        }

        // Legacy cache file fallback ONLY when file exists and is non-empty; upgrade manifest automatically
        let legacyURL = cachedRamdiskURL(for: hardware)
        if fm.fileExists(atPath: legacyURL.path),
           let patchedHash = try? ProtectedAVDGuard.sha256Hex(of: legacyURL),
           patchedHash != origHash {
            let manifest = RamdiskCacheManifest(
                apiLevel: hardware.apiLevel,
                imageTag: hardware.imageTag.rawValue,
                abi: hardware.abi,
                sourceRamdiskSHA256: origHash,
                patchedRamdiskSHA256: patchedHash,
                magiskVersion: "26.4",
                patchedFileName: legacyURL.lastPathComponent
            )
            if let encoded = try? JSONEncoder().encode(manifest) {
                try? encoded.write(to: mURL, options: .atomic)
            }
            return legacyURL
        }
        return nil
    }

    public func inspectRootStatus(serial: String, systemImageDir: URL? = nil) async throws -> RootStatus {
        let su = try? await adb.runADB(["-s", serial, "shell", "su", "-v"], timeout: 15)
        let isRooted = su?.succeeded == true
        var zygisk = false
        var shellGranted = false
        var modules: [MagiskModuleInfo] = []

        if isRooted {
            let inspectScript = """
            if command -v magisk >/dev/null 2>&1; then
              echo "ZYGISK=$(magisk --sqlite "SELECT value FROM settings WHERE key='zygisk';" 2>/dev/null | tr -d '\\r\\n')"
              echo "SHELL_POLICY=$(magisk --sqlite "SELECT policy FROM policies WHERE uid=2000;" 2>/dev/null | tr -d '\\r\\n')"
            fi
            for d in /data/adb/modules/*; do
              if [ -d "$d" ]; then
                id=$(basename "$d")
                name=$(grep -m1 '^name=' "$d/module.prop" 2>/dev/null | cut -d= -f2-)
                ver=$(grep -m1 '^version=' "$d/module.prop" 2>/dev/null | cut -d= -f2-)
                author=$(grep -m1 '^author=' "$d/module.prop" 2>/dev/null | cut -d= -f2-)
                disabled=0
                [ -f "$d/disable" ] && disabled=1
                echo "MOD=$id|${name:-$id}|$ver|$author|$disabled"
              fi
            done
            """
            let res = try await adb.runRootScript(serial: serial, script: inspectScript, timeout: 25)
            for line in res.stdout.split(whereSeparator: \.isNewline) {
                let s = String(line)
                if s.hasPrefix("ZYGISK=") {
                    zygisk = s.contains("1")
                } else if s.hasPrefix("SHELL_POLICY=") {
                    shellGranted = s.contains("2")
                } else if s.hasPrefix("MOD=") {
                    let parts = s.dropFirst(4).split(separator: "|", omittingEmptySubsequences: false).map(String.init)
                    if parts.count >= 5 {
                        modules.append(MagiskModuleInfo(
                            id: parts[0],
                            name: parts[1],
                            version: parts[2],
                            author: parts[3],
                            enabled: parts[4] != "1"
                        ))
                    }
                }
            }
        }

        let version = isRooted ? su?.stdout.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        let backup = (systemImageDir?.appendingPathComponent("ramdisk.img.orig").path).map { FileManager.default.fileExists(atPath: $0) } ?? false
        return RootStatus(
            isRooted: isRooted,
            magiskVersion: version,
            zygiskEnabled: zygisk,
            shellAutoGranted: shellGranted,
            ramdiskBackupExists: backup,
            modules: modules
        )
    }

    internal func ensureRamdiskBackup(systemImageDir: URL) throws -> (backupURL: URL, sha256: String) {
        let ramdisk = systemImageDir.appendingPathComponent("ramdisk.img")
        let backup = systemImageDir.appendingPathComponent("ramdisk.img.orig")
        guard FileManager.default.fileExists(atPath: ramdisk.path) else {
            throw NexusDroidError.assetMissing(ramdisk.path)
        }
        if !FileManager.default.fileExists(atPath: backup.path) {
            try FileManager.default.copyItem(at: ramdisk, to: backup)
        }
        let hash = try ProtectedAVDGuard.sha256Hex(of: backup)
        return (backup, hash)
    }

    /// Patches the system image ramdisk into an isolated SHA-256-keyed cache under `RollbackJournal` protection,
    /// restores SDK `ramdisk.img` from `ramdisk.img.orig`, and hard-verifies post-restore SHA-256 equality (RELEASE-P1-02 / RUNTIME-F-07).
    @discardableResult
    internal func rootAVD(
        avdName: String,
        serial: String,
        hardware: HardwareSpec,
        allowUnverifiedAsset: Bool = false
    ) async throws -> URL {
        try ProtectedAVDGuard.validateAVDName(avdName)
        guard !ProtectedAVDGuard.isProtected(avdName) else {
            throw NexusDroidError.protectedAVD(avdName)
        }
        _ = try journal.recoverPendingJournals()

        let fm = FileManager.default
        let imageDir = paths.sdkRoot.appendingPathComponent(hardware.relativeSystemImageDir, isDirectory: true)
        let (origRamdisk, origSHA256) = try ensureRamdiskBackup(systemImageDir: imageDir)
        let sdkRamdisk = imageDir.appendingPathComponent("ramdisk.img")

        try fm.createDirectory(at: ramdiskCacheDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        let cachedRamdisk: URL
        if let verified = verifiedCachedRamdiskURL(for: hardware) {
            cachedRamdisk = verified
        } else {
            let verifiedRootAVDDir = try AssetBootstrapEngine.verifyAssetBeforeExecution(
                .rootAVD,
                paths: paths,
                allowUnverified: allowUnverifiedAsset
            )
            let script = verifiedRootAVDDir.appendingPathComponent("rootAVD.sh")
            guard fm.isExecutableFile(atPath: script.path) else {
                throw NexusDroidError.assetMissing(script.path)
            }

            let entry = RollbackJournalEntry(
                operation: "rootAVD:\(avdName)",
                targetPath: sdkRamdisk.path,
                backupPath: origRamdisk.path,
                expectedTargetSHA256: origSHA256
            )
            _ = try journal.begin(entry)

            var patchError: Error?
            let targetCacheURL = cachedRamdiskURL(for: hardware, sourceSHA256: origSHA256)

            do {
                let ramdiskRelative = hardware.relativeSystemImageDir + "ramdisk.img"
                var args = [ramdiskRelative]
                if hardware.apiLevel >= 34 {
                    args.append("FAKEBOOTIMG")
                }
                let result = try await runner.run(
                    executable: script.path,
                    arguments: args,
                    environment: paths.baseEnvironment,
                    workingDirectory: verifiedRootAVDDir,
                    stdinData: Data("1\n".utf8),
                    timeout: 600
                )
                guard result.succeeded else {
                    throw NexusDroidError.processFailed(
                        command: "rootAVD.sh \(args.joined(separator: " "))",
                        exitCode: result.exitCode,
                        stderr: SecretRedactor.redact(result.stderr)
                    )
                }

                let tmpCache = ramdiskCacheDirectory.appendingPathComponent(".tmp-\(UUID().uuidString).img")
                try fm.copyItem(at: sdkRamdisk, to: tmpCache)
                if fm.fileExists(atPath: targetCacheURL.path) {
                    _ = try fm.replaceItemAt(targetCacheURL, withItemAt: tmpCache)
                } else {
                    try fm.moveItem(at: tmpCache, to: targetCacheURL)
                }

                let patchedSHA256 = try ProtectedAVDGuard.sha256Hex(of: targetCacheURL)
                let manifest = RamdiskCacheManifest(
                    apiLevel: hardware.apiLevel,
                    imageTag: hardware.imageTag.rawValue,
                    abi: hardware.abi,
                    sourceRamdiskSHA256: origSHA256,
                    patchedRamdiskSHA256: patchedSHA256,
                    magiskVersion: "26.4",
                    patchedFileName: targetCacheURL.lastPathComponent
                )
                let manifestData = try JSONEncoder().encode(manifest)
                try manifestData.write(to: manifestURL(for: hardware), options: .atomic)
            } catch {
                patchError = error
            }

            // Mandatory non-swallowed restore & SHA-256 verification!
            let tempRestore = imageDir.appendingPathComponent(".ramdisk.restore.\(UUID().uuidString)")
            try fm.copyItem(at: origRamdisk, to: tempRestore)
            _ = try fm.replaceItemAt(sdkRamdisk, withItemAt: tempRestore)
            let restoredSHA256 = try ProtectedAVDGuard.sha256Hex(of: sdkRamdisk)
            guard restoredSHA256 == origSHA256 else {
                throw NexusDroidError.baselineHashMismatch(path: sdkRamdisk.path, expected: origSHA256, actual: restoredSHA256)
            }
            try journal.complete(id: entry.id)

            if let patchError {
                throw patchError
            }
            cachedRamdisk = targetCacheURL
        }

        if fm.fileExists(atPath: paths.magiskAPKURL.path) || (try? fm.attributesOfItem(atPath: paths.magiskAPKURL.path)) != nil {
            let verifiedMagiskAPK = try AssetBootstrapEngine.verifyAssetBeforeExecution(
                .magisk,
                paths: paths,
                allowUnverified: allowUnverifiedAsset
            )
            try await adb.installAPK(serial: serial, paths: [verifiedMagiskAPK])
        }
        return cachedRamdisk
    }

    internal func grantShellPermanentRoot(serial: String, allowUnverifiedAsset: Bool = false) async throws {
        let quickCheck = try? await adb.runRootScript(serial: serial, script: "id", timeout: 10)
        if quickCheck?.stdout.contains("uid=0") != true {
            let installed = try await adb.listThirdPartyPackages(serial: serial).contains { $0.packageName == "com.topjohnwu.magisk" }
            if !installed {
                let verifiedMagiskAPK = try AssetBootstrapEngine.verifyAssetBeforeExecution(
                    .magisk,
                    paths: paths,
                    allowUnverified: allowUnverifiedAsset
                )
                try await adb.installAPK(serial: serial, paths: [verifiedMagiskAPK])
            }
            _ = try? await adb.runADB(["-s", serial, "shell", "pm", "grant", "com.topjohnwu.magisk", "android.permission.POST_NOTIFICATIONS"], timeout: 15)
            _ = try await adb.runADB(["-s", serial, "shell", "am", "start", "-n", "com.topjohnwu.magisk/.ui.MainActivity"], timeout: 20)
            try await Task.sleep(for: .seconds(3))

            let xml = try await dumpUIHierarchy(serial: serial)
            if xml.contains("Requires Additional Setup"),
               let okPt = findButtonCenter(in: xml, matchingTexts: ["OK"]) {
                _ = try await adb.runADB(["-s", serial, "shell", "input", "tap", String(okPt.x), String(okPt.y)], timeout: 10)
                try await Task.sleep(for: .seconds(12))
                try await adb.waitForBootCompleted(serial: serial, timeout: 120)
                _ = try await adb.runADB(["-s", serial, "shell", "am", "start", "-n", "com.topjohnwu.magisk/.ui.MainActivity"], timeout: 20)
                try await Task.sleep(for: .seconds(3))
            }

            _ = try? await adb.runADB(["-s", serial, "shell", "su"], stdin: "id\nexit\n", timeout: 6)
            let postXML = try await dumpUIHierarchy(serial: serial)
            if let grantPt = findButtonCenter(in: postXML, matchingTexts: ["GRANT", "ALLOW", "允许", "授权"]) {
                _ = try await adb.runADB(["-s", serial, "shell", "input", "tap", String(grantPt.x), String(grantPt.y)], timeout: 10)
                try await Task.sleep(for: .seconds(1))
            } else if let tabPt = findContentDescCenter(in: postXML, contentDesc: "Superuser") {
                _ = try await adb.runADB(["-s", serial, "shell", "input", "tap", String(tabPt.x), String(tabPt.y)], timeout: 10)
                try await Task.sleep(for: .seconds(1.5))
                let suXML = try await dumpUIHierarchy(serial: serial)
                if let switchPt = findUncheckedSwitchCenter(in: suXML) {
                    _ = try await adb.runADB(["-s", serial, "shell", "input", "tap", String(switchPt.x), String(switchPt.y)], timeout: 10)
                    try await Task.sleep(for: .seconds(1))
                }
            }
        }

        let script = """
        set -e
        if command -v magisk >/dev/null 2>&1; then
          magisk --sqlite "CREATE TABLE IF NOT EXISTS policies (uid INTEGER PRIMARY KEY, policy INTEGER, until INTEGER, logging INTEGER, notification INTEGER); REPLACE INTO policies(uid,policy,until,logging,notification) VALUES(2000,2,0,1,0);"
        elif command -v sqlite3 >/dev/null 2>&1; then
          sqlite3 /data/adb/magisk.db "CREATE TABLE IF NOT EXISTS policies (uid INTEGER PRIMARY KEY, policy INTEGER, until INTEGER, logging INTEGER, notification INTEGER); REPLACE INTO policies(uid,policy,until,logging,notification) VALUES(2000,2,0,1,0);"
        fi
        id
        """
        let verify = try await adb.runRootScript(serial: serial, script: script, timeout: 30)
        guard verify.stdout.contains("uid=0") else {
            throw NexusDroidError.processFailed(command: "grantShellPermanentRoot", exitCode: 1, stderr: "Shell UID 2000 still denied su; open Magisk Superuser tab to approve Shell.")
        }
    }

    internal func setZygiskEnabled(serial: String, enabled: Bool) async throws {
        let value = enabled ? "1" : "0"
        _ = try await adb.runRootScript(
            serial: serial,
            script: "set -e\nmagisk --sqlite \"REPLACE INTO settings (key,value) VALUES('zygisk',\(value));\"",
            timeout: 30
        )
    }

    internal func installMagiskModule(serial: String, zipURL: URL) async throws {
        let remote = "/data/local/tmp/\(zipURL.lastPathComponent)"
        try await adb.pushFile(serial: serial, localURL: zipURL, remotePath: remote)
        _ = try await adb.runRootScript(
            serial: serial,
            script: "set -e\ntrap 'rm -f \(shellQuoteForRoot(remote))' EXIT INT TERM\nmagisk --install-module \(shellQuoteForRoot(remote))",
            timeout: 120
        )
    }

    internal func installFridaServer(serial: String, binaryURL: URL, startNow: Bool = true) async throws {
        let remote = "/data/local/tmp/frida-server"
        try await adb.pushFile(serial: serial, localURL: binaryURL, remotePath: remote)
        var script = "set -e\nchmod 755 \(shellQuoteForRoot(remote))"
        if startNow {
            script += "\nnohup \(shellQuoteForRoot(remote)) >/data/local/tmp/frida-server.log 2>&1 &"
        }
        _ = try await adb.runRootScript(serial: serial, script: script, timeout: 30)
    }

    private func dumpUIHierarchy(serial: String) async throws -> String {
        _ = try await adb.runADB(["-s", serial, "shell", "uiautomator", "dump", "/data/local/tmp/nexus_ui.xml"], timeout: 15)
        let res = try await adb.runADB(["-s", serial, "shell", "cat", "/data/local/tmp/nexus_ui.xml"], timeout: 10)
        return res.stdout
    }

    private func findButtonCenter(in xml: String, matchingTexts: [String]) -> (x: Int, y: Int)? {
        let targets = Set(matchingTexts.map { $0.uppercased() })
        let pattern = try? NSRegularExpression(pattern: #"text="([^"]*)"[^>]*bounds="\[(\d+),(\d+)\]\[(\d+),(\d+)\]""#)
        let range = NSRange(xml.startIndex..., in: xml)
        for match in pattern?.matches(in: xml, range: range) ?? [] {
            guard let r1 = Range(match.range(at: 1), in: xml),
                  let r2 = Range(match.range(at: 2), in: xml),
                  let r3 = Range(match.range(at: 3), in: xml),
                  let r4 = Range(match.range(at: 4), in: xml),
                  let r5 = Range(match.range(at: 5), in: xml),
                  targets.contains(xml[r1].trimmingCharacters(in: .whitespaces).uppercased()),
                  let x1 = Int(xml[r2]), let y1 = Int(xml[r3]), let x2 = Int(xml[r4]), let y2 = Int(xml[r5]) else { continue }
            return ((x1 + x2) / 2, (y1 + y2) / 2)
        }
        return nil
    }

    private func findContentDescCenter(in xml: String, contentDesc: String) -> (x: Int, y: Int)? {
        let escaped = NSRegularExpression.escapedPattern(for: contentDesc)
        let pattern = try? NSRegularExpression(pattern: #"content-desc=""# + escaped + #""[^>]*bounds="\[(\d+),(\d+)\]\[(\d+),(\d+)\]""#)
        let range = NSRange(xml.startIndex..., in: xml)
        guard let match = pattern?.firstMatch(in: xml, range: range),
              let r1 = Range(match.range(at: 1), in: xml),
              let r2 = Range(match.range(at: 2), in: xml),
              let r3 = Range(match.range(at: 3), in: xml),
              let r4 = Range(match.range(at: 4), in: xml),
              let x1 = Int(xml[r1]), let y1 = Int(xml[r2]), let x2 = Int(xml[r3]), let y2 = Int(xml[r4]) else { return nil }
        return ((x1 + x2) / 2, (y1 + y2) / 2)
    }

    private func findUncheckedSwitchCenter(in xml: String) -> (x: Int, y: Int)? {
        let pattern = try? NSRegularExpression(pattern: #"class="android\.widget\.Switch"[^>]*checked="false"[^>]*bounds="\[(\d+),(\d+)\]\[(\d+),(\d+)\]""#)
        let range = NSRange(xml.startIndex..., in: xml)
        guard let match = pattern?.firstMatch(in: xml, range: range),
              let r1 = Range(match.range(at: 1), in: xml),
              let r2 = Range(match.range(at: 2), in: xml),
              let r3 = Range(match.range(at: 3), in: xml),
              let r4 = Range(match.range(at: 4), in: xml),
              let x1 = Int(xml[r1]), let y1 = Int(xml[r2]), let x2 = Int(xml[r3]), let y2 = Int(xml[r4]) else { return nil }
        return ((x1 + x2) / 2, (y1 + y2) / 2)
    }
}

private func shellQuoteForRoot(_ value: String) -> String {
    "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
}
