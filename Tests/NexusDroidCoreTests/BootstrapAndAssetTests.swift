import CryptoKit
import Darwin
import Foundation
import Synchronization
import XCTest
@testable import NexusDroidCore

final class BootstrapAndAssetTests: XCTestCase {

    // MARK: - Isolated Sandbox Helpers

    private struct TestSandbox {
        let root: URL
        let home: URL
        let paths: SDKPaths
        let isolatedEnvironment: [String: String]
    }

    private func makeSandbox() throws -> TestSandbox {
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent("nexus-bootstrap-asset-tests-\(UUID().uuidString)", isDirectory: true)
        let home = root.appendingPathComponent("home", isDirectory: true)
        let sdkRoot = root.appendingPathComponent("sdk", isDirectory: true)
        let avdHome = root.appendingPathComponent("avd", isDirectory: true)
        let appSupport = root.appendingPathComponent("app-support", isDirectory: true)
        let staging = root.appendingPathComponent("staging", isDirectory: true)

        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        try fm.createDirectory(at: avdHome, withIntermediateDirectories: true)
        try fm.createDirectory(at: appSupport, withIntermediateDirectories: true)

        let paths = SDKPaths(
            sdkRoot: sdkRoot,
            avdHome: avdHome,
            javaHome: nil,
            hostClashConfigURL: root.appendingPathComponent("clash/config.yaml"),
            stagingAssetsDir: staging,
            mumuBackupURL: root.appendingPathComponent("mumu/backup.json"),
            appSupportDir: appSupport
        )

        let env: [String: String] = [
            "ANDROID_HOME": sdkRoot.path,
            "ANDROID_SDK_ROOT": sdkRoot.path,
            "ANDROID_AVD_HOME": avdHome.path,
            SDKLocator.appSupportEnvironmentKey: appSupport.path,
            SDKLocator.isolateSystemJavaEnvironmentKey: "1"
        ]

        return TestSandbox(root: root, home: home, paths: paths, isolatedEnvironment: env)
    }

    @discardableResult
    private func createExecutableScript(at url: URL, body: String = "#!/bin/sh\nexit 0\n") throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(body.utf8).write(to: url, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    @discardableResult
    private func createFakeJavaHome(at homeURL: URL, versionString: String = "21.0.13.1") throws -> URL {
        let javaBin = homeURL.appendingPathComponent("bin/java")
        let script = """
        #!/bin/sh
        echo 'openjdk version "\(versionString)" 2026-10-20 LTS' >&2
        exit 0
        """
        try createExecutableScript(at: javaBin, body: script)
        return homeURL
    }

    private func runLocalTool(_ executable: String, _ arguments: [String], stdinData: Data? = nil) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        if let stdinData {
            let inPipe = Pipe()
            process.standardInput = inPipe
            try process.run()
            try inPipe.fileHandleForWriting.write(contentsOf: stdinData)
            try inPipe.fileHandleForWriting.close()
        } else {
            process.standardInput = FileHandle.nullDevice
            try process.run()
        }

        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            let errText = String(decoding: errData, as: UTF8.self)
            XCTFail("\(executable) \(arguments.joined(separator: " ")) failed (\(process.terminationStatus)): \(errText)")
            throw NSError(domain: "BootstrapAndAssetTests", code: Int(process.terminationStatus))
        }
        return outData
    }

    /// Builds a minimal POSIX ustar `.tar.gz` in memory + `/usr/bin/gzip` so arbitrary entry names
    /// (such as `../escape.txt`) can be tested without touching any parent filesystem path.
    private func makeCraftedSingleFileTarGz(entryName: String, payload: Data, outputURL: URL) throws {
        var header = [UInt8](repeating: 0, count: 512)
        func writeField(_ text: String, offset: Int, width: Int) {
            let bytes = Array(text.utf8.prefix(width))
            for (idx, b) in bytes.enumerated() {
                header[offset + idx] = b
            }
        }

        writeField(entryName, offset: 0, width: 100)
        writeField("0000644\0", offset: 100, width: 8)
        writeField("0000000\0", offset: 108, width: 8)
        writeField("0000000\0", offset: 116, width: 8)
        writeField(String(format: "%011o\0", payload.count), offset: 124, width: 12)
        writeField("00000000000\0", offset: 136, width: 12)
        for i in 148..<156 { header[i] = 0x20 }
        header[156] = UInt8(ascii: "0")
        writeField("ustar\0", offset: 257, width: 6)
        writeField("00", offset: 263, width: 2)

        let checksum = header.reduce(0) { $0 + Int($1) }
        writeField(String(format: "%06o\0 ", checksum), offset: 148, width: 8)

        var tarBytes = Data(header)
        tarBytes.append(payload)
        let remainder = payload.count % 512
        if remainder != 0 {
            tarBytes.append(Data(repeating: 0, count: 512 - remainder))
        }
        tarBytes.append(Data(repeating: 0, count: 1024))

        let gzBytes = try runLocalTool("/usr/bin/gzip", ["-c"], stdinData: tarBytes)
        try gzBytes.write(to: outputURL, options: .atomic)
    }

    // MARK: - 1. 6-Level JRE Detection & Version Parsing (SDKLocator)

    func testParseJavaMajorVersionVariants() {
        XCTAssertEqual(
            SDKLocator.parseJavaMajorVersion(
                """
                openjdk version "21.0.13.1" 2026-10-20 LTS
                OpenJDK Runtime Environment Temurin-21.0.13.1+2 (build 21.0.13.1+2-LTS)
                """
            ),
            21
        )
        XCTAssertEqual(SDKLocator.parseJavaMajorVersion("openjdk version \"21.0.13.1\""), 21)
        XCTAssertEqual(SDKLocator.parseJavaMajorVersion("java version \"17.0.9\" 2023-10-17 LTS"), 17)
        XCTAssertEqual(SDKLocator.parseJavaMajorVersion("java version \"1.8.0_392\""), 8)
        XCTAssertEqual(SDKLocator.parseJavaMajorVersion("\"11.0.22\""), 11)
        XCTAssertEqual(SDKLocator.parseJavaMajorVersion("openjdk 11.0.22 2024-01-16"), 11)

        XCTAssertNil(SDKLocator.parseJavaMajorVersion(""))
        XCTAssertNil(SDKLocator.parseJavaMajorVersion("not a valid java runtime output"))
        XCTAssertNil(SDKLocator.parseJavaMajorVersion("java version \"abc.def\""))
    }

    func testSixLevelJavaDetectionPriorityAndIsolation() throws {
        let sandbox = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox.root) }
        let fm = FileManager.default

        let level1Home = try createFakeJavaHome(at: sandbox.root.appendingPathComponent("jvms/env-java", isDirectory: true))
        let level2Managed = try createFakeJavaHome(
            at: sandbox.paths.appSupportDir.appendingPathComponent("runtime/jre/current/Contents/Home", isDirectory: true)
        )
        let level3Studio = try createFakeJavaHome(at: sandbox.root.appendingPathComponent("jvms/studio-jbr", isDirectory: true))
        let level4SysTool = try createFakeJavaHome(at: sandbox.root.appendingPathComponent("jvms/libexec-java", isDirectory: true))
        let level5Fallback = try createFakeJavaHome(at: sandbox.root.appendingPathComponent("jvms/fallback-temurin", isDirectory: true))

        var versionsByResolvedBin: [String: Int] = [
            level1Home.appendingPathComponent("bin/java").resolvingSymlinksInPath().path: 21,
            level2Managed.appendingPathComponent("bin/java").resolvingSymlinksInPath().path: 21,
            level3Studio.appendingPathComponent("bin/java").resolvingSymlinksInPath().path: 21,
            level4SysTool.appendingPathComponent("bin/java").resolvingSymlinksInPath().path: 17,
            level5Fallback.appendingPathComponent("bin/java").resolvingSymlinksInPath().path: 17
        ]

        func detect(
            env: [String: String],
            systemJava: URL? = level4SysTool
        ) -> URL? {
            SDKLocator.detectJavaHome(
                appSupportDir: sandbox.paths.appSupportDir,
                environment: env,
                fileManager: fm,
                versionProbe: { bin in
                    versionsByResolvedBin[bin.resolvingSymlinksInPath().path]
                },
                systemJavaHomeProbe: { systemJava },
                androidStudioCandidates: [level3Studio.path],
                fallbackCandidates: [level5Fallback.path]
            )
        }

        // Level 1 (JAVA_HOME >= 17) beats Level 2 managed JRE.
        XCTAssertEqual(
            detect(env: ["JAVA_HOME": level1Home.path])?.standardizedFileURL.path,
            level1Home.standardizedFileURL.path
        )

        // Level 1 reporting Java 8 or Java 11 is skipped and falls through to Level 2 (managed JRE).
        for legacyMajor in [8, 11] {
            versionsByResolvedBin[level1Home.appendingPathComponent("bin/java").resolvingSymlinksInPath().path] = legacyMajor
            XCTAssertEqual(
                detect(env: ["JAVA_HOME": level1Home.path])?.standardizedFileURL.path,
                level2Managed.standardizedFileURL.path,
                "JAVA_HOME reporting Java \(legacyMajor) must fall through to managed JRE"
            )
        }

        // Level 2 (managed JRE) beats Level 3 (Android Studio JBR).
        XCTAssertEqual(
            detect(env: [:])?.standardizedFileURL.path,
            level2Managed.standardizedFileURL.path
        )

        // Remove Level 2 -> Level 3 (Android Studio JBR) beats Level 4 (/usr/libexec/java_home) & Level 5.
        try fm.removeItem(at: level2Managed)
        XCTAssertEqual(
            detect(env: [:])?.standardizedFileURL.path,
            level3Studio.standardizedFileURL.path
        )

        // NEXUS_DROID_ISOLATE_SYSTEM_JAVA=1 masks Levels 3, 4, and 5 when Levels 1–2 are absent.
        XCTAssertNil(
            detect(env: [SDKLocator.isolateSystemJavaEnvironmentKey: "1"])
        )

        // Remove Level 3 -> Level 4 (/usr/libexec/java_home) beats Level 5 (fixed fallback paths).
        try fm.removeItem(at: level3Studio)
        XCTAssertEqual(
            detect(env: [:])?.standardizedFileURL.path,
            level4SysTool.standardizedFileURL.path
        )

        // When Level 4 returns nil -> Level 5 (fixed fallback paths) is selected.
        XCTAssertEqual(
            detect(env: [:], systemJava: nil)?.standardizedFileURL.path,
            level5Fallback.standardizedFileURL.path
        )

        // Remove Level 5 -> Level 6 returns nil.
        try fm.removeItem(at: level5Fallback)
        XCTAssertNil(detect(env: [:], systemJava: nil))
    }

    func testAndroidHomeNonExistentHonoredAppSupportOverrideAndDynamicBaseEnvironment() throws {
        let sandbox = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox.root) }
        let fm = FileManager.default

        // Seed a default-looking ~/Library/Android/sdk inside fake home to prove ANDROID_HOME still wins
        // even when ANDROID_HOME points to a directory that does NOT exist yet.
        let defaultHomeSDK = sandbox.home.appendingPathComponent("Library/Android/sdk", isDirectory: true)
        try fm.createDirectory(at: defaultHomeSDK, withIntermediateDirectories: true)

        let nonExistentCustomSDK = sandbox.root.appendingPathComponent("brand-new-sdk-target", isDirectory: true)
        let customAppSupport = sandbox.root.appendingPathComponent("custom-nexus-support", isDirectory: true)
        XCTAssertFalse(fm.fileExists(atPath: nonExistentCustomSDK.path))

        let detected = SDKLocator.detect(
            fileManager: fm,
            environment: [
                "ANDROID_HOME": nonExistentCustomSDK.path,
                SDKLocator.appSupportEnvironmentKey: customAppSupport.path,
                SDKLocator.isolateSystemJavaEnvironmentKey: "1"
            ],
            homeDirectory: sandbox.home
        )

        XCTAssertEqual(detected.sdkRoot.standardizedFileURL.path, nonExistentCustomSDK.standardizedFileURL.path)
        XCTAssertNotEqual(detected.sdkRoot.standardizedFileURL.path, defaultHomeSDK.standardizedFileURL.path)
        XCTAssertEqual(detected.appSupportDir.standardizedFileURL.path, customAppSupport.standardizedFileURL.path)
        XCTAssertNil(detected.javaHome)
        XCTAssertNil(detected.baseEnvironment["JAVA_HOME"])

        // Materialize managed JRE after SDKPaths init (while detected.javaHome is still nil).
        _ = try createFakeJavaHome(at: detected.managedJRESymlinkURL)
        let dynamicEnv = detected.baseEnvironment
        XCTAssertNil(detected.javaHome)
        XCTAssertEqual(dynamicEnv["JAVA_HOME"], detected.managedJRESymlinkURL.path)
        XCTAssertTrue(
            (dynamicEnv["PATH"] ?? "").hasPrefix(detected.managedJRESymlinkURL.appendingPathComponent("bin").path + ":")
        )
    }

    // MARK: - 2. Adoptium Metadata & Google repository2-3.xml Parsing (BootstrapEngineHelpers)

    func testParseAdoptiumJREMetadataValidAndRejections() throws {
        let validSHA = "848feb1906c7de79de4f8391636042193fbd46eff86e26299506c4656f62c260"
        let validLink = "https://github.com/adoptium/temurin21-binaries/releases/download/jdk-21.0.13.1%2B2/OpenJDK21U-jre_aarch64_mac_hotspot_21.0.13.1_2.tar.gz"
        let validJSON = """
        [
          {
            "release_name": "jdk-21.0.13.1+2",
            "binary": {
              "os": "mac",
              "architecture": "aarch64",
              "image_type": "jre",
              "package": {
                "name": "OpenJDK21U-jre_aarch64_mac_hotspot_21.0.13.1_2.tar.gz",
                "link": "\(validLink)",
                "size": 47946379,
                "checksum": "\(validSHA.uppercased())"
              }
            }
          }
        ]
        """
        let descriptor = try BootstrapEngineHelpers.parseAdoptiumJREMetadata(Data(validJSON.utf8))
        XCTAssertEqual(descriptor.releaseName, "jdk-21.0.13.1+2")
        XCTAssertEqual(descriptor.fileName, "OpenJDK21U-jre_aarch64_mac_hotspot_21.0.13.1_2.tar.gz")
        XCTAssertEqual(descriptor.downloadURL, validLink)
        XCTAssertEqual(descriptor.expectedSizeBytes, 47_946_379)
        XCTAssertEqual(descriptor.expectedSHA256, validSHA)

        // Reject http:// download link
        let httpJSON = validJSON.replacingOccurrences(of: "https://github.com", with: "http://github.com")
        XCTAssertThrowsError(try BootstrapEngineHelpers.parseAdoptiumJREMetadata(Data(httpJSON.utf8))) { err in
            guard case BootstrapError.insecureURL = err else {
                return XCTFail("Expected insecureURL, got \(err)")
            }
        }

        // Reject non-allowlisted host
        let evilHostJSON = validJSON.replacingOccurrences(of: "https://github.com", with: "https://evil.example.com")
        XCTAssertThrowsError(try BootstrapEngineHelpers.parseAdoptiumJREMetadata(Data(evilHostJSON.utf8))) { err in
            guard case BootstrapError.disallowedHost = err else {
                return XCTFail("Expected disallowedHost, got \(err)")
            }
        }

        // Reject malformed / non-64-hex SHA-256
        for badChecksum in ["short1234", String(repeating: "z", count: 64), String(validSHA.dropLast())] {
            let badSHAJSON = validJSON.replacingOccurrences(of: validSHA.uppercased(), with: badChecksum)
            XCTAssertThrowsError(try BootstrapEngineHelpers.parseAdoptiumJREMetadata(Data(badSHAJSON.utf8))) { err in
                guard case BootstrapError.invalidMetadata = err else {
                    return XCTFail("Expected invalidMetadata for checksum '\(badChecksum)', got \(err)")
                }
            }
        }
    }

    func testParseGoogleRepositoryCmdlineToolsSelectsOnlyMacOSArm64() throws {
        let arm64SHA1 = "5b48dd166df0f8c1fd468a2420f1b763df069a9c"
        let arm64SHA256 = "ad8b5eb52d4c3138caa7cc23533d6ac2fb2768276c4c2ccf903965e89a39bb9a"
        let otherSHA1 = "1111111111111111111111111111111111111111"

        let multiArchiveXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <sdk:sdk-repository xmlns:sdk="http://schemas.android.com/sdk/android/repo/repository2/03">
          <remotePackage path="cmdline-tools;latest">
            <revision><major>19</major><minor>0</minor></revision>
            <channelRef ref="channel-0"/>
            <archives>
              <archive>
                <complete>
                  <size>150000001</size>
                  <checksum type="sha1">\(otherSHA1)</checksum>
                  <url>commandlinetools-linux-17093898_latest.zip</url>
                </complete>
                <host-os>linux</host-os>
                <host-arch>x86_64</host-arch>
              </archive>
              <archive>
                <complete>
                  <size>150000002</size>
                  <checksum type="sha1">\(otherSHA1)</checksum>
                  <url>commandlinetools-win-17093898_latest.zip</url>
                </complete>
                <host-os>windows</host-os>
                <host-arch>x86_64</host-arch>
              </archive>
              <archive>
                <complete>
                  <size>150000003</size>
                  <checksum type="sha1">\(otherSHA1)</checksum>
                  <url>commandlinetools-mac-17093898_latest.zip</url>
                </complete>
                <host-os>macosx</host-os>
                <host-arch>x86_64</host-arch>
              </archive>
              <archive>
                <complete>
                  <size>148818148</size>
                  <checksum type="sha1">\(arm64SHA1)</checksum>
                  <checksum type="sha-256">\(arm64SHA256)</checksum>
                  <url>commandlinetools-mac_arm64-17093898_latest.zip</url>
                </complete>
                <host-os>macosx</host-os>
                <host-arch>aarch64</host-arch>
              </archive>
            </archives>
          </remotePackage>
        </sdk:sdk-repository>
        """

        let parsed = try BootstrapEngineHelpers.parseGoogleRepositoryCmdlineTools(Data(multiArchiveXML.utf8))
        XCTAssertEqual(
            parsed.downloadURL,
            "https://dl.google.com/android/repository/commandlinetools-mac_arm64-17093898_latest.zip"
        )
        XCTAssertEqual(parsed.versionLabel, "17093898")
        XCTAssertEqual(parsed.expectedSizeBytes, 148_818_148)
        XCTAssertEqual(parsed.expectedSHA1, arm64SHA1)
        XCTAssertEqual(parsed.expectedSHA256, arm64SHA256)

        // XML containing only linux and macosx x86_64 must fail closed.
        let noArm64XML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <sdk:sdk-repository xmlns:sdk="http://schemas.android.com/sdk/android/repo/repository2/03">
          <remotePackage path="cmdline-tools;latest">
            <channelRef ref="channel-0"/>
            <archives>
              <archive>
                <complete>
                  <size>150000001</size>
                  <checksum type="sha1">\(otherSHA1)</checksum>
                  <url>commandlinetools-linux-17093898_latest.zip</url>
                </complete>
                <host-os>linux</host-os>
                <host-arch>aarch64</host-arch>
              </archive>
              <archive>
                <complete>
                  <size>150000003</size>
                  <checksum type="sha1">\(otherSHA1)</checksum>
                  <url>commandlinetools-mac-17093898_latest.zip</url>
                </complete>
                <host-os>macosx</host-os>
                <host-arch>x86_64</host-arch>
              </archive>
            </archives>
          </remotePackage>
        </sdk:sdk-repository>
        """
        XCTAssertThrowsError(try BootstrapEngineHelpers.parseGoogleRepositoryCmdlineTools(Data(noArm64XML.utf8))) { err in
            guard case BootstrapError.invalidMetadata = err else {
                return XCTFail("Expected invalidMetadata when macosx/aarch64 is absent, got \(err)")
            }
        }
    }

    func testParseSDKManagerProgressAndBootstrapProxyConfig() throws {
        let p42 = try XCTUnwrap(BootstrapEngineHelpers.parseSDKManagerProgress("[===   ] 42%"))
        XCTAssertEqual(p42, 0.42, accuracy: 1e-9)
        let p100 = try XCTUnwrap(BootstrapEngineHelpers.parseSDKManagerProgress("[=======] 100%"))
        XCTAssertEqual(p100, 1.0, accuracy: 1e-9)
        let p0 = try XCTUnwrap(BootstrapEngineHelpers.parseSDKManagerProgress("[ ] 0%"))
        XCTAssertEqual(p0, 0.0, accuracy: 1e-9)

        XCTAssertNil(BootstrapEngineHelpers.parseSDKManagerProgress(""))
        XCTAssertNil(BootstrapEngineHelpers.parseSDKManagerProgress("Loading package information..."))
        XCTAssertNil(BootstrapEngineHelpers.parseSDKManagerProgress("Progress: %"))

        let httpProxy = try BootstrapProxyConfig.parse("http://127.0.0.1:7890")
        XCTAssertEqual(httpProxy.scheme, "http")
        XCTAssertEqual(httpProxy.host, "127.0.0.1")
        XCTAssertEqual(httpProxy.port, 7890)
        XCTAssertEqual(httpProxy.sdkManagerArguments, ["--proxy=http", "--proxy_host=127.0.0.1", "--proxy_port=7890"])
        XCTAssertNil(httpProxy.javaOptsValue)

        let httpsProxy = try BootstrapProxyConfig.parse("https://proxy.corp.example:8443")
        XCTAssertEqual(httpsProxy.scheme, "https")
        XCTAssertEqual(httpsProxy.sdkManagerArguments, ["--proxy=http", "--proxy_host=proxy.corp.example", "--proxy_port=8443"])
        XCTAssertNil(httpsProxy.javaOptsValue)

        let socksProxy = try BootstrapProxyConfig.parse("socks5://127.0.0.1:1080")
        XCTAssertEqual(socksProxy.scheme, "socks5")
        XCTAssertTrue(socksProxy.sdkManagerArguments.isEmpty)
        XCTAssertEqual(socksProxy.javaOptsValue, "-DsocksProxyHost=127.0.0.1 -DsocksProxyPort=1080")

        let invalidProxies = [
            "http://127.0.0.1:7890\r\n-Dmalicious=1",
            "http://127.0.0.1\n:7890",
            "http://127.0.0.1:7890\u{0000}",
            "http://127.0.0.1:0",
            "http://127.0.0.1:65536",
            "http://127.0.0.1:notaport",
            "http://127.0.0.1",
            "ftp://127.0.0.1:21",
            "http://user:pass@127.0.0.1:7890"
        ]
        for bad in invalidProxies {
            XCTAssertThrowsError(try BootstrapProxyConfig.parse(bad), "Expected proxy rejection for '\(bad)'") { err in
                guard case BootstrapError.invalidProxy = err else {
                    return XCTFail("Expected invalidProxy for '\(bad)', got \(err)")
                }
            }
        }
    }

    // MARK: - 3. Integrity Verification, Tampered Auto-Delete & Archive Traversal Guards

    func testVerifyFileIntegrityAndAutoDeleteOnFailure() throws {
        let sandbox = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox.root) }
        let fm = FileManager.default

        let payload = Data("nexus-droid-verified-payload-v1".utf8)
        let validSHA256 = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        let validSHA1 = Insecure.SHA1.hash(data: payload).map { String(format: "%02x", $0) }.joined()

        func writeCandidate(_ name: String, data: Data = payload) throws -> URL {
            let url = sandbox.root.appendingPathComponent(name)
            try data.write(to: url, options: .atomic)
            return url
        }

        // 1. Valid SHA-256 passes and keeps file.
        let sha256File = try writeCandidate("valid-sha256.bin")
        XCTAssertNoThrow(
            try BootstrapEngineHelpers.verifyFileIntegrity(
                at: sha256File,
                expectedSize: Int64(payload.count),
                expectedSHA256: validSHA256,
                expectedSHA1: nil
            )
        )
        XCTAssertTrue(fm.fileExists(atPath: sha256File.path))

        // 2. Valid SHA-1 passes and keeps file.
        let sha1File = try writeCandidate("valid-sha1.bin")
        XCTAssertNoThrow(
            try BootstrapEngineHelpers.verifyFileIntegrity(
                at: sha1File,
                expectedSize: Int64(payload.count),
                expectedSHA256: nil,
                expectedSHA1: validSHA1
            )
        )
        XCTAssertTrue(fm.fileExists(atPath: sha1File.path))

        // 3. Tampered SHA-256 throws AND deletes the tampered file.
        let tamperedHashFile = try writeCandidate("tampered-sha256.bin", data: Data("corrupted-bytes-here!!------123".utf8))
        XCTAssertThrowsError(
            try BootstrapEngineHelpers.verifyFileIntegrity(
                at: tamperedHashFile,
                expectedSize: nil,
                expectedSHA256: validSHA256,
                expectedSHA1: nil
            )
        ) { err in
            guard case BootstrapError.integrityMismatch = err else {
                return XCTFail("Expected integrityMismatch, got \(err)")
            }
        }
        XCTAssertFalse(fm.fileExists(atPath: tamperedHashFile.path), "Tampered SHA-256 file must be auto-deleted")

        // 4. Tampered size throws AND deletes the file.
        let tamperedSizeFile = try writeCandidate("tampered-size.bin")
        XCTAssertThrowsError(
            try BootstrapEngineHelpers.verifyFileIntegrity(
                at: tamperedSizeFile,
                expectedSize: Int64(payload.count + 99),
                expectedSHA256: validSHA256,
                expectedSHA1: nil
            )
        ) { err in
            guard case BootstrapError.integrityMismatch = err else {
                return XCTFail("Expected integrityMismatch, got \(err)")
            }
        }
        XCTAssertFalse(fm.fileExists(atPath: tamperedSizeFile.path), "Size-mismatched file must be auto-deleted")

        // 5. Neither SHA-256 nor SHA-1 fails closed AND deletes the file.
        let unverifiedFile = try writeCandidate("no-checksum.bin")
        XCTAssertThrowsError(
            try BootstrapEngineHelpers.verifyFileIntegrity(
                at: unverifiedFile,
                expectedSize: Int64(payload.count),
                expectedSHA256: nil,
                expectedSHA1: nil
            )
        ) { err in
            guard case BootstrapError.integrityMismatch = err else {
                return XCTFail("Expected integrityMismatch, got \(err)")
            }
        }
        XCTAssertFalse(fm.fileExists(atPath: unverifiedFile.path), "Unverified file must be auto-deleted")
    }

    func testArchiveEntryValidatorsAndSafeTarExtraction() throws {
        let sandbox = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox.root) }
        let fm = FileManager.default

        // Path validation guards
        for badPath in ["../escape", "/etc/passwd", "foo/../../bar"] {
            XCTAssertThrowsError(try BootstrapEngineHelpers.validateArchiveEntryPath(badPath)) { err in
                guard case BootstrapError.unsafeArchive = err else {
                    return XCTFail("Expected unsafeArchive for '\(badPath)', got \(err)")
                }
            }
            XCTAssertThrowsError(try AssetVerificationHelpers.validateTarballEntries([badPath])) { err in
                guard case NexusDroidError.pathTraversal = err else {
                    return XCTFail("Expected pathTraversal for '\(badPath)', got \(err)")
                }
            }
        }
        XCTAssertThrowsError(try AssetVerificationHelpers.validateTarballEntries(["dir/nul\u{0000}byte.txt"])) { err in
            guard case NexusDroidError.pathTraversal = err else {
                return XCTFail("Expected pathTraversal for NUL byte entry, got \(err)")
            }
        }
        XCTAssertThrowsError(try AssetVerificationHelpers.validateTarballEntries([]))

        XCTAssertNoThrow(try BootstrapEngineHelpers.validateArchiveEntryPath("jdk-21.0.13.1+2-jre/Contents/Home/bin/java"))
        XCTAssertNoThrow(try AssetVerificationHelpers.validateTarballEntries([
            "rootAVD-c8638d0e/",
            "rootAVD-c8638d0e/rootAVD.sh"
        ]))

        // 1. Real clean .tar.gz with single top-level folder
        let cleanSrc = sandbox.root.appendingPathComponent("tar-clean-src", isDirectory: true)
        let topFolder = cleanSrc.appendingPathComponent("sample-pkg", isDirectory: true)
        try fm.createDirectory(at: topFolder.appendingPathComponent("bin", isDirectory: true), withIntermediateDirectories: true)
        try Data("hello-tar".utf8).write(to: topFolder.appendingPathComponent("README.txt"))
        try Data("#!/bin/sh\necho ok\n".utf8).write(to: topFolder.appendingPathComponent("bin/run.sh"))

        let cleanArchive = sandbox.root.appendingPathComponent("clean.tar.gz")
        _ = try runLocalTool("/usr/bin/tar", ["-czf", cleanArchive.path, "-C", cleanSrc.path, "sample-pkg"])

        let bootstrapExtractDest = sandbox.root.appendingPathComponent("extract-bootstrap-clean", isDirectory: true)
        try BootstrapEngineHelpers.extractTarballSafely(archiveURL: cleanArchive, destinationDir: bootstrapExtractDest)
        XCTAssertEqual(
            try String(contentsOf: bootstrapExtractDest.appendingPathComponent("sample-pkg/README.txt"), encoding: .utf8),
            "hello-tar"
        )

        let assetExtractDest = sandbox.root.appendingPathComponent("extract-asset-clean", isDirectory: true)
        let singleRoot = try AssetVerificationHelpers.extractTarGzSafely(
            archiveURL: cleanArchive,
            destinationDir: assetExtractDest
        )
        XCTAssertEqual(singleRoot.lastPathComponent, "sample-pkg")
        XCTAssertEqual(
            try String(contentsOf: singleRoot.appendingPathComponent("README.txt"), encoding: .utf8),
            "hello-tar"
        )

        // 2. Crafted .tar.gz containing "../escape.txt" traversal entry fails closed before extraction
        let dotDotArchive = sandbox.root.appendingPathComponent("traversal-dotdot.tar.gz")
        try makeCraftedSingleFileTarGz(
            entryName: "../escape.txt",
            payload: Data("pwned".utf8),
            outputURL: dotDotArchive
        )

        let dotDotBootstrapDest = sandbox.root.appendingPathComponent("sub/bootstrap-dotdot-dest", isDirectory: true)
        XCTAssertThrowsError(
            try BootstrapEngineHelpers.extractTarballSafely(archiveURL: dotDotArchive, destinationDir: dotDotBootstrapDest)
        )
        XCTAssertFalse(fm.fileExists(atPath: sandbox.root.appendingPathComponent("sub/escape.txt").path))

        let dotDotAssetDest = sandbox.root.appendingPathComponent("sub/asset-dotdot-dest", isDirectory: true)
        XCTAssertThrowsError(
            try AssetVerificationHelpers.extractTarGzSafely(archiveURL: dotDotArchive, destinationDir: dotDotAssetDest)
        )
        XCTAssertFalse(fm.fileExists(atPath: sandbox.root.appendingPathComponent("sub/escape.txt").path))

        // 3. Crafted .tar.gz containing an external escaping symlink fails closed and cleans up destinationDir
        let symlinkSrc = sandbox.root.appendingPathComponent("tar-symlink-src", isDirectory: true)
        let evilRoot = symlinkSrc.appendingPathComponent("evil-pkg", isDirectory: true)
        try fm.createDirectory(at: evilRoot, withIntermediateDirectories: true)
        try fm.createSymbolicLink(
            atPath: evilRoot.appendingPathComponent("escape_link").path,
            withDestinationPath: "../../../outside-target"
        )
        let symlinkArchive = sandbox.root.appendingPathComponent("evil-symlink.tar.gz")
        _ = try runLocalTool("/usr/bin/tar", ["-czf", symlinkArchive.path, "-C", symlinkSrc.path, "evil-pkg"])

        let symlinkBootstrapDest = sandbox.root.appendingPathComponent("extract-bootstrap-symlink", isDirectory: true)
        XCTAssertThrowsError(
            try BootstrapEngineHelpers.extractTarballSafely(archiveURL: symlinkArchive, destinationDir: symlinkBootstrapDest)
        ) { err in
            guard case BootstrapError.unsafeArchive = err else {
                return XCTFail("Expected unsafeArchive on escaping symlink, got \(err)")
            }
        }
        XCTAssertFalse(fm.fileExists(atPath: symlinkBootstrapDest.path))

        let symlinkAssetDest = sandbox.root.appendingPathComponent("extract-asset-symlink", isDirectory: true)
        XCTAssertThrowsError(
            try AssetVerificationHelpers.extractTarGzSafely(archiveURL: symlinkArchive, destinationDir: symlinkAssetDest)
        ) { err in
            guard case NexusDroidError.pathTraversal = err else {
                return XCTFail("Expected pathTraversal on escaping symlink, got \(err)")
            }
        }
        XCTAssertFalse(fm.fileExists(atPath: symlinkAssetDest.path))
    }

    // MARK: - 4. Bootstrap Audit/Plan & Disk-Space Pre-Flight (BootstrapCoordinatorActor)

    func testBootstrapAuditPlanEmptySkipReuseAndDiskSpaceFailureGate() async throws {
        let sandbox = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox.root) }
        let fm = FileManager.default

        let coordinator = BootstrapCoordinatorActor(
            paths: sandbox.paths,
            environment: sandbox.isolatedEnvironment
        )

        // 1. Empty isolated sandbox with includeSystemImage: true
        let emptyPlan = await coordinator.auditAndPlan(options: .init(includeSystemImage: true))
        XCTAssertTrue(emptyPlan.needsBootstrap)
        XCTAssertEqual(emptyPlan.missingRequiredCount, 4)
        XCTAssertEqual(emptyPlan.item("jre")?.action, "install")
        XCTAssertEqual(emptyPlan.item("cmdline-tools")?.action, "install")
        XCTAssertEqual(emptyPlan.item("platform-tools")?.action, "install")
        XCTAssertEqual(emptyPlan.item("emulator")?.action, "install")
        XCTAssertEqual(emptyPlan.item("system-image")?.action, "install")

        // 2. includeSystemImage: false marks system-image as "skip"
        let skipImagePlan = await coordinator.auditAndPlan(options: .init(includeSystemImage: false))
        XCTAssertTrue(skipImagePlan.needsBootstrap)
        XCTAssertEqual(skipImagePlan.missingRequiredCount, 4)
        XCTAssertEqual(skipImagePlan.item("system-image")?.action, "skip")
        XCTAssertEqual(skipImagePlan.item("system-image")?.estimatedMB, 0)

        // 3. Disk-space pre-flight failure gate fails closed BEFORE downloading and leaves zero temp dirs
        let impossibleDiskOptions = BootstrapOptions(
            includeSystemImage: true,
            minimumFreeBytesForImage: Int64.max / 2
        )
        let insufficientPlan = await coordinator.auditAndPlan(options: impossibleDiskOptions)
        XCTAssertFalse(insufficientPlan.diskSpaceSufficient)

        do {
            _ = try await coordinator.runBootstrap(options: impossibleDiskOptions)
            XCTFail("Expected insufficientDiskSpace failure before any download")
        } catch let error as BootstrapError {
            guard case .insufficientDiskSpace = error else {
                return XCTFail("Expected BootstrapError.insufficientDiskSpace, got \(error)")
            }
        }

        let tmpRoot = sandbox.paths.appSupportDir.appendingPathComponent("tmp", isDirectory: true)
        let leftoverTmpEntries = (try? fm.contentsOfDirectory(atPath: tmpRoot.path)) ?? []
        XCTAssertTrue(leftoverTmpEntries.isEmpty, "Failed pre-flight must leave zero temp directories in appSupportDir/tmp/")

        // 4. Populate fake executable binaries + valid fake Java 21 + installed android-33 ramdisk.img -> 100% reuse
        _ = try createFakeJavaHome(at: sandbox.paths.managedJRESymlinkURL, versionString: "21.0.13.1")
        try createExecutableScript(at: sandbox.paths.sdkManagerURL)
        try createExecutableScript(at: sandbox.paths.avdManagerURL)
        try createExecutableScript(at: sandbox.paths.adbURL)
        try createExecutableScript(at: sandbox.paths.emulatorURL)

        let sysImageDir = sandbox.paths.sdkRoot
            .appendingPathComponent("system-images/android-33/google_apis_playstore/arm64-v8a", isDirectory: true)
        try fm.createDirectory(at: sysImageDir, withIntermediateDirectories: true)
        try Data("fake-ramdisk-img".utf8).write(to: sysImageDir.appendingPathComponent("ramdisk.img"))

        let reusePlan = await coordinator.auditAndPlan(options: .init(includeSystemImage: true))
        XCTAssertFalse(reusePlan.needsBootstrap)
        XCTAssertEqual(reusePlan.missingRequiredCount, 0)
        XCTAssertEqual(reusePlan.totalEstimatedDownloadMB, 0)
        for componentID in ["jre", "cmdline-tools", "platform-tools", "emulator", "system-image"] {
            XCTAssertEqual(
                reusePlan.item(componentID)?.action,
                "reuse",
                "Component '\(componentID)' must be marked reuse when present"
            )
        }

        let reuseResult = try await coordinator.runBootstrap(options: .init(includeSystemImage: true))
        XCTAssertEqual(reuseResult.finalPhase, .ready)
        XCTAssertTrue(reuseResult.installedComponents.isEmpty)
        XCTAssertEqual(
            Set(reuseResult.reusedComponents),
            Set(["jre", "cmdline-tools", "platform-tools", "emulator", "system-image"])
        )
        XCTAssertTrue(reuseResult.doctorReport.sdkReady)
        XCTAssertTrue(reuseResult.doctorReport.jbrDetected)
    }

    // MARK: - 5. AssetBootstrapEngine (Catalog, Lockfile, Staging Fallback, Local Import & Remove)

    func testBuiltInAssetCatalogAndVerificationHelpers() throws {
        let sandbox = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox.root) }
        let fm = FileManager.default

        XCTAssertEqual(BuiltInAssetCatalog.all.count, 5)
        XCTAssertEqual(
            Set(BuiltInAssetCatalog.all.map(\.id)),
            Set([.magisk, .rootAVD, .cmfa, .adbkeyboard, .scrcpyServer])
        )

        let lowerHexChars = CharacterSet(charactersIn: "0123456789abcdef")
        for spec in BuiltInAssetCatalog.all {
            XCTAssertTrue(spec.primaryURL.hasPrefix("https://"), "\(spec.id.rawValue) primaryURL must use https://")
            XCTAssertEqual(spec.expectedSHA256.count, 64, "\(spec.id.rawValue) SHA-256 must be 64 hex chars")
            XCTAssertTrue(
                spec.expectedSHA256.unicodeScalars.allSatisfy { lowerHexChars.contains($0) },
                "\(spec.id.rawValue) SHA-256 must be lowercase hex"
            )
            XCTAssertGreaterThan(spec.expectedSizeBytes, 0, "\(spec.id.rawValue) expectedSizeBytes must be > 0")
            let url = try XCTUnwrap(URL(string: spec.primaryURL))
            XCTAssertNoThrow(
                try AssetVerificationHelpers.validateDownloadURL(
                    url,
                    allowedHosts: Set(spec.allowedHosts),
                    allowAnyHTTPSMirror: false
                )
            )
        }

        // AssetVerificationHelpers.validateDownloadURL checks
        XCTAssertThrowsError(
            try AssetVerificationHelpers.validateDownloadURL(
                try XCTUnwrap(URL(string: "http://github.com/topjohnwu/Magisk/releases/download/v28.1/Magisk.apk")),
                allowedHosts: ["github.com"],
                allowAnyHTTPSMirror: true
            )
        )
        XCTAssertThrowsError(
            try AssetVerificationHelpers.validateDownloadURL(
                try XCTUnwrap(URL(string: "https://mirror.untrusted.example/Magisk.apk")),
                allowedHosts: ["github.com"],
                allowAnyHTTPSMirror: false
            )
        )
        XCTAssertNoThrow(
            try AssetVerificationHelpers.validateDownloadURL(
                try XCTUnwrap(URL(string: "https://mirror.trusted-override.example/Magisk.apk")),
                allowedHosts: ["github.com"],
                allowAnyHTTPSMirror: true
            )
        )

        // AssetVerificationHelpers.verifySHA256 pass & tampered auto-delete
        let data = Data("verified-asset-bytes".utf8)
        let expectedHex = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()

        let okFile = sandbox.root.appendingPathComponent("ok-asset.apk")
        try data.write(to: okFile, options: .atomic)
        XCTAssertEqual(try AssetVerificationHelpers.verifySHA256(of: okFile, expectedHex: expectedHex), expectedHex)
        XCTAssertTrue(fm.fileExists(atPath: okFile.path))

        let tamperedFile = sandbox.root.appendingPathComponent("tampered-asset.apk")
        try Data("tampered-asset-bytes".utf8).write(to: tamperedFile, options: .atomic)
        XCTAssertThrowsError(try AssetVerificationHelpers.verifySHA256(of: tamperedFile, expectedHex: expectedHex))
        XCTAssertFalse(fm.fileExists(atPath: tamperedFile.path), "Tampered download must be deleted by verifySHA256")
    }

    func testAssetBootstrapStatusesStagingFallbackLocalImportVerifyAndRemove() async throws {
        let sandbox = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox.root) }
        let fm = FileManager.default

        let engine = AssetBootstrapEngine(paths: sandbox.paths)

        // 1. Empty sandbox -> all 5 assets report "missing"
        let initialStatuses = await engine.listStatuses()
        XCTAssertEqual(initialStatuses.count, 5)
        for status in initialStatuses {
            XCTAssertFalse(status.installed)
            XCTAssertEqual(status.source, "missing")
            XCTAssertNil(status.localPath)
        }

        // 2. Populate stagingAssetsDir only -> reports "stagingFallback" and removeAsset NEVER touches staging files
        let stagingDir = sandbox.paths.stagingAssetsDir
        let stagedMagisk = stagingDir.appendingPathComponent("magisk.apk")
        let stagedCMFA = stagingDir.appendingPathComponent("cmfa.apk")
        let stagedADBKeyboard = stagingDir.appendingPathComponent("ADBKeyboard.apk")
        let stagedRootAVDScript = stagingDir.appendingPathComponent("rootAVD/rootAVD.sh")
        let stagedScrcpyJar = stagingDir.appendingPathComponent("scrcpy-server-5.1.jar")

        try fm.createDirectory(at: stagedRootAVDScript.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("staged-magisk".utf8).write(to: stagedMagisk)
        try Data("staged-cmfa".utf8).write(to: stagedCMFA)
        try Data("staged-adbkeyboard".utf8).write(to: stagedADBKeyboard)
        try Data("#!/bin/sh\necho staged\n".utf8).write(to: stagedRootAVDScript)
        try Data("staged-scrcpy-jar".utf8).write(to: stagedScrcpyJar)

        let fallbackStatuses = await engine.listStatuses()
        for status in fallbackStatuses {
            XCTAssertTrue(status.installed)
            XCTAssertEqual(status.source, "stagingFallback")
        }

        for id in ManagedAssetID.allCases {
            try await engine.removeAsset(id)
        }
        XCTAssertTrue(fm.fileExists(atPath: stagedMagisk.path))
        XCTAssertTrue(fm.fileExists(atPath: stagedCMFA.path))
        XCTAssertTrue(fm.fileExists(atPath: stagedADBKeyboard.path))
        XCTAssertTrue(fm.fileExists(atPath: stagedRootAVDScript.path))
        XCTAssertTrue(fm.fileExists(atPath: stagedScrcpyJar.path))

        // 3. importLocalAsset: rejects mismatched SHA-256 when allowUnverifiedChecksum == false
        let localSourceAPK = sandbox.root.appendingPathComponent("custom-local-adbkeyboard.apk")
        let localBytes = Data("custom-local-adbkeyboard-payload".utf8)
        let localSHA = SHA256.hash(data: localBytes).map { String(format: "%02x", $0) }.joined()
        try localBytes.write(to: localSourceAPK, options: .atomic)

        do {
            _ = try await engine.importLocalAsset(.adbkeyboard, from: localSourceAPK, allowUnverifiedChecksum: false)
            XCTFail("Expected importLocalAsset to reject mismatched SHA-256 when allowUnverifiedChecksum == false")
        } catch {}
        XCTAssertFalse(fm.fileExists(atPath: engine.assetsDir.appendingPathComponent("adbkeyboard.apk").path))

        // 4. importLocalAsset: succeeds when allowUnverifiedChecksum == true and writes manifest.lock.json with 0600
        let importedStatus = try await engine.importLocalAsset(
            .adbkeyboard,
            from: localSourceAPK,
            allowUnverifiedChecksum: true
        )
        let managedAPKURL = engine.assetsDir.appendingPathComponent("adbkeyboard.apk")
        XCTAssertTrue(importedStatus.installed)
        XCTAssertEqual(importedStatus.source, "managed")
        XCTAssertEqual(importedStatus.localPath, managedAPKURL.path)
        XCTAssertEqual(importedStatus.verifiedSHA256, localSHA)
        XCTAssertFalse(importedStatus.checksumValid)

        XCTAssertTrue(fm.fileExists(atPath: engine.lockFileURL.path))
        let lockAttrs = try fm.attributesOfItem(atPath: engine.lockFileURL.path)
        let lockPerms = (lockAttrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        XCTAssertEqual(lockPerms & 0o777, 0o600, "manifest.lock.json must be written with 0600 permissions")

        let decodedLock = try JSONDecoder().decode(AssetManifestLock.self, from: Data(contentsOf: engine.lockFileURL))
        let lockEntry = try XCTUnwrap(decodedLock.entries[ManagedAssetID.adbkeyboard.rawValue])
        XCTAssertTrue(lockEntry.unverifiedLocalImport)
        XCTAssertEqual(lockEntry.sha256, localSHA)

        // 5. verifyAll() detects tampered managed file bytes (digest diverges from recorded lockfile & catalog)
        let tamperedBytes = Data("tampered-after-install-payload".utf8)
        let tamperedSHA = SHA256.hash(data: tamperedBytes).map { String(format: "%02x", $0) }.joined()
        try tamperedBytes.write(to: managedAPKURL, options: .atomic)

        let verifiedStatuses = await engine.verifyAll()
        let verifiedADB = try XCTUnwrap(verifiedStatuses.first { $0.id == .adbkeyboard })
        XCTAssertEqual(verifiedADB.source, "managed")
        XCTAssertFalse(verifiedADB.checksumValid)
        XCTAssertEqual(verifiedADB.verifiedSHA256, tamperedSHA)
        XCTAssertNotEqual(verifiedADB.verifiedSHA256, lockEntry.sha256)

        // 6. removeAsset() removes ONLY the managed copy + lock entry, leaving source & staging fallback intact
        try await engine.removeAsset(.adbkeyboard)
        XCTAssertFalse(fm.fileExists(atPath: managedAPKURL.path))
        XCTAssertTrue(fm.fileExists(atPath: localSourceAPK.path))
        XCTAssertTrue(fm.fileExists(atPath: stagedADBKeyboard.path))

        let lockAfterRemove = try JSONDecoder().decode(AssetManifestLock.self, from: Data(contentsOf: engine.lockFileURL))
        XCTAssertNil(lockAfterRemove.entries[ManagedAssetID.adbkeyboard.rawValue])

        let postRemoveStatuses = await engine.listStatuses()
        let postRemoveADB = try XCTUnwrap(postRemoveStatuses.first { $0.id == .adbkeyboard })
        XCTAssertEqual(postRemoveADB.source, "stagingFallback")
    }

    // MARK: - R12 Security & Reliability Regression Tests

    func testR12P001RootAVDOnDiskTamperDetectionAndMagiskZipHygiene() async throws {
        let sandbox = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox.root) }
        let fm = FileManager.default
        let engine = AssetBootstrapEngine(paths: sandbox.paths)

        // Build a clean rootAVD tarball and import it with allowUnverifiedChecksum, then rewrite lock to simulate verified upstream SHA-256
        let srcTree = sandbox.root.appendingPathComponent("rootavd-src/rootAVD-c8638d0e", isDirectory: true)
        try fm.createDirectory(at: srcTree, withIntermediateDirectories: true)
        try Data("#!/bin/sh\necho ok\n".utf8).write(to: srcTree.appendingPathComponent("rootAVD.sh"))
        try Data("helper-data".utf8).write(to: srcTree.appendingPathComponent("helper.txt"))
        let tarURL = sandbox.root.appendingPathComponent("rootavd.tar.gz")
        try runHostTool("/usr/bin/tar", ["-czf", tarURL.path, "-C", srcTree.deletingLastPathComponent().path, "rootAVD-c8638d0e"])

        let imported = try await engine.importLocalAsset(.rootAVD, from: tarURL, allowUnverifiedChecksum: true)
        XCTAssertTrue(imported.unverifiedLocalImport)
        XCTAssertFalse(imported.checksumValid)

        // Execution gate MUST fail closed on unverified local import by default
        XCTAssertThrowsError(try AssetBootstrapEngine.verifyAssetBeforeExecution(.rootAVD, paths: sandbox.paths))

        // Patch lockfile to mark entry verified with expected catalog archive SHA-256 while keeping real extractedFileSHA256s
        let rootSpec = BuiltInAssetCatalog.spec(for: .rootAVD)
        var lock = try JSONDecoder().decode(AssetManifestLock.self, from: Data(contentsOf: engine.lockFileURL))
        let existingEntry = try XCTUnwrap(lock.entries[ManagedAssetID.rootAVD.rawValue])
        let fileManifest = try XCTUnwrap(existingEntry.extractedFileSHA256s)
        XCTAssertNotNil(fileManifest["rootAVD.sh"])
        XCTAssertNotNil(fileManifest["helper.txt"])
        lock.entries[ManagedAssetID.rootAVD.rawValue] = AssetLockEntry(
            id: .rootAVD,
            version: rootSpec.version,
            sourceURL: rootSpec.primaryURL,
            sha256: rootSpec.expectedSHA256,
            sizeBytes: rootSpec.expectedSizeBytes,
            verifiedAtISO8601: existingEntry.verifiedAtISO8601,
            unverifiedLocalImport: false,
            extractedFileSHA256s: fileManifest
        )
        let enc = JSONEncoder()
        try enc.encode(lock).write(to: engine.lockFileURL, options: .atomic)

        // Untouched verified rootAVD passes verifyAll & verifyAssetBeforeExecution
        let okStatuses = await engine.verifyAll()
        let okRoot = try XCTUnwrap(okStatuses.first { $0.id == .rootAVD })
        XCTAssertTrue(okRoot.checksumValid)
        _ = try AssetBootstrapEngine.verifyAssetBeforeExecution(.rootAVD, paths: sandbox.paths)

        // Unverified magisk import MUST NOT overwrite assets/rootAVD/Magisk.zip
        let fakeMagisk = sandbox.root.appendingPathComponent("fake-magisk.apk")
        try Data("unverified-magisk".utf8).write(to: fakeMagisk)
        _ = try await engine.importLocalAsset(.magisk, from: fakeMagisk, allowUnverifiedChecksum: true)
        let syncedMagiskZip = engine.assetsDir.appendingPathComponent("rootAVD/Magisk.zip")
        XCTAssertFalse(fm.fileExists(atPath: syncedMagiskZip.path), "Unverified magisk must never be copied to rootAVD/Magisk.zip")

        // Place a dummy Magisk.zip manually and confirm removeAsset(.magisk) cleans it
        try Data("dummy-zip".utf8).write(to: syncedMagiskZip)
        XCTAssertThrowsError(try AssetBootstrapEngine.verifyAssetBeforeExecution(.rootAVD, paths: sandbox.paths))
        try await engine.removeAsset(.magisk)
        XCTAssertFalse(fm.fileExists(atPath: syncedMagiskZip.path), "removeAsset(.magisk) must remove rootAVD/Magisk.zip")

        // Inject an unexpected file into rootAVD -> verifyAll & execution gate must FAIL
        let injected = engine.assetsDir.appendingPathComponent("rootAVD/injected.sh")
        try Data("evil".utf8).write(to: injected)
        let injectedStatuses = await engine.verifyAll()
        let injectedRoot = try XCTUnwrap(injectedStatuses.first { $0.id == .rootAVD })
        XCTAssertFalse(injectedRoot.checksumValid)
        XCTAssertThrowsError(try AssetBootstrapEngine.verifyAssetBeforeExecution(.rootAVD, paths: sandbox.paths))
        try fm.removeItem(at: injected)

        // Tamper rootAVD.sh on disk -> verifyAll & execution gate must FAIL
        let scriptURL = engine.assetsDir.appendingPathComponent("rootAVD/rootAVD.sh")
        try Data("#!/bin/sh\necho PWNED\n".utf8).write(to: scriptURL)
        let tamperedStatuses = await engine.verifyAll()
        let tamperedRoot = try XCTUnwrap(tamperedStatuses.first { $0.id == .rootAVD })
        XCTAssertFalse(tamperedRoot.checksumValid)
        XCTAssertThrowsError(try AssetBootstrapEngine.verifyAssetBeforeExecution(.rootAVD, paths: sandbox.paths))
    }

    func testR12P101ZipSymlinkWriteThroughAndMultiHopDanglingSymlinkRejection() throws {
        let sandbox = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox.root) }
        let fm = FileManager.default

        // 1. Zip containing a symlink MUST be rejected by extractZipSafely (bsdtar -tvf check)
        let zipSrc = sandbox.root.appendingPathComponent("zip-src", isDirectory: true)
        try fm.createDirectory(at: zipSrc, withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: zipSrc.appendingPathComponent("escape").path, withDestinationPath: "/tmp")
        let evilZip = sandbox.root.appendingPathComponent("evil-symlink.zip")
        try runHostTool("/usr/bin/zip", ["-q", "--symlinks", "-r", evilZip.path, "escape"], workingDirectory: zipSrc)

        let zipDest = sandbox.root.appendingPathComponent("zip-dest", isDirectory: true)
        XCTAssertThrowsError(try BootstrapEngineHelpers.extractZipSafely(archiveURL: evilZip, destinationDir: zipDest)) { error in
            guard case BootstrapError.unsafeArchive = error else {
                XCTFail("Expected unsafeArchive error, got \(error)")
                return
            }
        }

        // 2. Multi-hop relative symlink escape (a/hop1 -> .. ; a/hop2 -> hop1/../../outside)
        let multiHopRoot = sandbox.root.appendingPathComponent("multihop", isDirectory: true)
        let subDir = multiHopRoot.appendingPathComponent("sub", isDirectory: true)
        try fm.createDirectory(at: subDir, withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: subDir.appendingPathComponent("hop1").path, withDestinationPath: "..")
        try fm.createSymbolicLink(atPath: subDir.appendingPathComponent("hop2").path, withDestinationPath: "hop1/../../escaped-target")

        XCTAssertThrowsError(try BootstrapEngineHelpers.verifyNoEscapingSymlinks(root: multiHopRoot))
        XCTAssertThrowsError(try AssetVerificationHelpers.verifyExtractedTreeContainment(in: multiHopRoot))

        // 3. Dangling symlink pointing outside extraction root
        let danglingRoot = sandbox.root.appendingPathComponent("dangling", isDirectory: true)
        try fm.createDirectory(at: danglingRoot, withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: danglingRoot.appendingPathComponent("dangling-escape").path, withDestinationPath: "../../does-not-exist-anywhere")

        XCTAssertThrowsError(try BootstrapEngineHelpers.verifyNoEscapingSymlinks(root: danglingRoot))
        XCTAssertThrowsError(try AssetVerificationHelpers.verifyExtractedTreeContainment(in: danglingRoot))
    }

    func testR12P102RedirectHopGuardRejectsDowngradeAndDisallowedHost() throws {
        let guardDelegate = BootstrapRedirectGuardDelegate(allowedHosts: BootstrapCatalog.allowedGoogleHosts)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let dummyTask = session.dataTask(with: URL(string: "https://dl.google.com/android/repository/repository2-3.xml")!)
        let dummyResp = HTTPURLResponse(
            url: URL(string: "https://dl.google.com/android/repository/repository2-3.xml")!,
            statusCode: 302,
            httpVersion: nil,
            headerFields: nil
        )!

        // Disallowed host redirect must be blocked
        var allowedRequest: URLRequest? = URLRequest(url: URL(string: "https://evil.example.com/payload.zip")!)
        guardDelegate.urlSession(session, task: dummyTask, willPerformHTTPRedirection: dummyResp, newRequest: allowedRequest!) { req in
            allowedRequest = req
        }
        XCTAssertNil(allowedRequest)
        XCTAssertNotNil(guardDelegate.redirectError)

        // HTTP downgrade redirect must be blocked
        let httpGuard = BootstrapRedirectGuardDelegate(allowedHosts: BootstrapCatalog.allowedGoogleHosts)
        var httpReq: URLRequest? = URLRequest(url: URL(string: "http://dl.google.com/payload.zip")!)
        httpGuard.urlSession(session, task: dummyTask, willPerformHTTPRedirection: dummyResp, newRequest: httpReq!) { req in
            httpReq = req
        }
        XCTAssertNil(httpReq)
        XCTAssertNotNil(httpGuard.redirectError)

        // Allowlisted HTTPS redirect must pass
        let okGuard = BootstrapRedirectGuardDelegate(allowedHosts: BootstrapCatalog.allowedJREHosts)
        var okReq: URLRequest? = URLRequest(url: URL(string: "https://objects.githubusercontent.com/jre.tar.gz")!)
        okGuard.urlSession(session, task: dummyTask, willPerformHTTPRedirection: dummyResp, newRequest: okReq!) { req in
            okReq = req
        }
        XCTAssertNotNil(okReq)
        XCTAssertNil(okGuard.redirectError)
    }

    func testR12P103SingleTokenURLRedactionAndNoCredentialLeakInValidationErrors() {
        let singleToken = "https://ghp_supersecret123456@github.com/org/repo.git?token=abc"
        let redactedSingle = SecretRedactor.redact(singleToken)
        XCTAssertFalse(redactedSingle.contains("ghp_supersecret123456"), redactedSingle)
        XCTAssertFalse(redactedSingle.contains("abc"), redactedSingle)
        XCTAssertTrue(redactedSingle.contains("https://<REDACTED>@github.com"), redactedSingle)

        let userPass = "http://alice:topsecretpass@proxy.internal:8080/path"
        let redactedPair = SecretRedactor.redact(userPass)
        XCTAssertFalse(redactedPair.contains("topsecretpass"), redactedPair)
        XCTAssertTrue(redactedPair.contains("http://<REDACTED>:<REDACTED>@proxy.internal:8080"), redactedPair)

        // Validation errors MUST NOT leak raw userinfo or query tokens even on non-HTTPS URLs
        let credURL = URL(string: "http://my_secret_token@evil.example.com/file.zip?sig=secret_sig")!
        XCTAssertThrowsError(try BootstrapEngineHelpers.validateHTTPSURL(credURL, allowedHosts: ["dl.google.com"])) { error in
            let msg = error.localizedDescription
            XCTAssertFalse(msg.contains("my_secret_token"), msg)
            XCTAssertFalse(msg.contains("secret_sig"), msg)
        }
        XCTAssertThrowsError(try AssetVerificationHelpers.validateDownloadURL(credURL, allowedHosts: ["github.com"])) { error in
            let msg = error.localizedDescription
            XCTAssertFalse(msg.contains("my_secret_token"), msg)
            XCTAssertFalse(msg.contains("secret_sig"), msg)
        }
    }

    func testR12P105AndP203AvdManagerPlanCheckOptionValidationAndCorruptLockBackup() async throws {
        let sandbox = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox.root) }
        let fm = FileManager.default

        // 1. cmdline-tools with sdkmanager but missing avdmanager MUST plan "install"
        let sdkMgr = sandbox.paths.sdkManagerURL
        try fm.createDirectory(at: sdkMgr.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: sdkMgr)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: sdkMgr.path)

        let coordinator = BootstrapCoordinatorActor(paths: sandbox.paths, environment: sandbox.isolatedEnvironment)
        let plan = await coordinator.auditAndPlan(options: BootstrapOptions(includeSystemImage: false))
        XCTAssertEqual(plan.item("cmdline-tools")?.action, BootstrapPlanItem.actionInstall)

        // 2. BootstrapCoordinatorActor.validate rejects non-HTTPS mirror, credentialed mirror, bad proxy
        var badMirror = BootstrapOptions(includeSystemImage: false)
        badMirror.mirrorBaseURL = "http://insecure.example.com/mirror"
        XCTAssertThrowsError(try BootstrapCoordinatorActor.validate(options: badMirror))

        var credMirror = BootstrapOptions(includeSystemImage: false)
        credMirror.mirrorBaseURL = "https://secret_tok@mirror.example.com/repo"
        XCTAssertThrowsError(try BootstrapCoordinatorActor.validate(options: credMirror)) { err in
            XCTAssertFalse(err.localizedDescription.contains("secret_tok"))
        }

        var badProxy = BootstrapOptions(includeSystemImage: false)
        badProxy.proxyURL = "ftp://127.0.0.1:21"
        XCTAssertThrowsError(try BootstrapCoordinatorActor.validate(options: badProxy))

        // 3. Corrupted manifest.lock.json is backed up to manifest.lock.json.corrupt-* instead of silently wiped
        let engine = AssetBootstrapEngine(paths: sandbox.paths)
        try fm.createDirectory(at: engine.assetsDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try Data("{corrupt-json".utf8).write(to: engine.lockFileURL)

        let dummyAPK = sandbox.root.appendingPathComponent("dummy.apk")
        try Data("dummy-apk".utf8).write(to: dummyAPK)
        do {
            _ = try await engine.importLocalAsset(.adbkeyboard, from: dummyAPK, allowUnverifiedChecksum: true)
            XCTFail("Expected corrupt lockfile to throw and back up")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Corrupted manifest.lock.json"))
        }
        let dirItems = try fm.contentsOfDirectory(atPath: engine.assetsDir.path)
        XCTAssertTrue(dirItems.contains { $0.hasPrefix("manifest.lock.json.corrupt-") }, "Expected corrupt lockfile backup: \(dirItems)")

        // 4. Symlinked assetsDir MUST be rejected fail-closed
        let symSandbox = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: symSandbox.root) }
        try fm.createDirectory(at: symSandbox.paths.appSupportDir, withIntermediateDirectories: true)
        let outsideDir = symSandbox.root.appendingPathComponent("outside", isDirectory: true)
        try fm.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: symSandbox.paths.assetsDirURL.path, withDestinationPath: outsideDir.path)
        let symEngine = AssetBootstrapEngine(paths: symSandbox.paths)
        do {
            _ = try await symEngine.importLocalAsset(.adbkeyboard, from: dummyAPK, allowUnverifiedChecksum: true)
            XCTFail("Expected symlinked assetsDir to fail closed")
        } catch {}
    }

    func testR12P104CompositeBootstrapCancellationCoversAssetPhase() async throws {
        let sandbox = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox.root) }

        // Populate all 4 SDK components so SDK phase finishes immediately and composite task enters asset phase
        let javaBin = sandbox.paths.managedJRESymlinkURL.appendingPathComponent("bin/java")
        try createExecutableScript(at: javaBin, body: "#!/bin/sh\necho 'openjdk version \"21.0.13.1\"' >&2\nexit 0\n")
        try createExecutableScript(at: sandbox.paths.sdkManagerURL)
        try createExecutableScript(at: sandbox.paths.avdManagerURL)
        try createExecutableScript(at: sandbox.paths.adbURL)
        try createExecutableScript(at: sandbox.paths.emulatorURL)

        // R13-P2-05: Bind a real local blocking TCP listener on 127.0.0.1:0 that accepts and holds
        // the proxy connection open without replying so cancelBootstrap() genuinely cancels the live in-flight request.
        let listenFD = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(listenFD, 0, "Failed to create test TCP socket")
        var reuse: Int32 = 1
        setsockopt(listenFD, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bindRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(bindRC, 0, "bind failed")
        XCTAssertEqual(Darwin.listen(listenFD, 4), 0, "listen failed")

        var boundAddr = sockaddr_in()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let sockNameRC = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(listenFD, $0, &boundLen)
            }
        }
        XCTAssertEqual(sockNameRC, 0)
        let port = Int(UInt16(bigEndian: boundAddr.sin_port))
        XCTAssertGreaterThan(port, 0)

        let connectedSem = DispatchSemaphore(value: 0)
        let acceptedFDs = Mutex<[Int32]>([])
        let acceptQueue = DispatchQueue(label: "test.blocking.proxy.accept")
        acceptQueue.async {
            while true {
                let clientFD = Darwin.accept(listenFD, nil, nil)
                if clientFD < 0 { break }
                acceptedFDs.withLock { $0.append(clientFD) }
                connectedSem.signal()
            }
        }
        defer {
            Darwin.shutdown(listenFD, SHUT_RDWR)
            Darwin.close(listenFD)
            acceptQueue.sync {}
            acceptedFDs.withLock { fds in
                for fd in fds { Darwin.close(fd) }
                fds.removeAll()
            }
        }

        let service = NexusDroidService(paths: sandbox.paths)
        var opts = BootstrapOptions(includeSystemImage: false)
        opts.proxyURL = "http://127.0.0.1:\(port)"

        let runTask = Task {
            try await service.runBootstrap(options: opts, assetIDs: [.adbkeyboard])
        }

        // Wait until URLSession actually connects to our blocking proxy listener before cancelling
        let gotConnection = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: connectedSem.wait(timeout: .now() + 10) == .success)
            }
        }
        XCTAssertTrue(gotConnection, "Expected asset download to connect to local blocking proxy listener")

        await service.cancelBootstrap()
        do {
            _ = try await runTask.value
            XCTFail("Expected composite bootstrap cancellation to throw CancellationError or URLError.cancelled")
        } catch is CancellationError {
            // Expected explicit Swift cancellation
        } catch let urlError as URLError where urlError.code == .cancelled {
            // Expected URLSession cancellation
        } catch {
            XCTFail("Expected CancellationError or URLError.cancelled, got: \(error)")
        }
        let stillRunning = await service.bootstrapCoordinator.isRunning
        XCTAssertFalse(stillRunning)
    }

    func testR13P101MagiskAPKInstallGateBlocksTamperedAndUnverified() async throws {
        final class SpyRunner: ProcessRunning, Sendable {
            private let calls = Mutex<[[String]]>([])
            func run(
                executable: String,
                arguments: [String],
                environment: [String: String],
                workingDirectory: URL?,
                stdinData: Data?,
                timeout: TimeInterval
            ) async throws -> ProcessResult {
                calls.withLock { $0.append([executable] + arguments) }
                let joined = arguments.joined(separator: " ")
                if joined.contains("shell su") {
                    return ProcessResult(exitCode: 1, stdout: "", stderr: "not rooted")
                }
                if joined.contains("pm list packages") {
                    return ProcessResult(exitCode: 0, stdout: "", stderr: "")
                }
                return ProcessResult(exitCode: 0, stdout: "", stderr: "")
            }
            var installCallCount: Int {
                calls.withLock { $0.filter { $0.contains("install") }.count }
            }
        }

        let sandbox = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox.root) }
        let fm = FileManager.default
        let hardware = HardwareSpec()

        // Create minimal system image + pre-verified cached patched ramdisk so rootAVD proceeds straight to magisk.apk install
        let imageDir = sandbox.paths.sdkRoot.appendingPathComponent(hardware.relativeSystemImageDir, isDirectory: true)
        try fm.createDirectory(at: imageDir, withIntermediateDirectories: true)
        let origData = Data("pristine-ramdisk-bytes".utf8)
        let ramdiskURL = imageDir.appendingPathComponent("ramdisk.img")
        let origURL = imageDir.appendingPathComponent("ramdisk.img.orig")
        try origData.write(to: ramdiskURL)
        try origData.write(to: origURL)
        let origSHA = try ProtectedAVDGuard.sha256Hex(of: origURL)

        let runner = SpyRunner()
        let adb = ADBController(paths: sandbox.paths, runner: runner)
        let magiskEngine = MagiskRootEngine(paths: sandbox.paths, adb: adb, runner: runner)
        try fm.createDirectory(at: magiskEngine.ramdiskCacheDirectory, withIntermediateDirectories: true)
        let cachedURL = magiskEngine.cachedRamdiskURL(for: hardware, sourceSHA256: origSHA)
        let patchedData = Data("patched-ramdisk-bytes".utf8)
        try patchedData.write(to: cachedURL)
        let patchedSHA = try ProtectedAVDGuard.sha256Hex(of: cachedURL)
        let manifest = RamdiskCacheManifest(
            apiLevel: hardware.apiLevel,
            imageTag: hardware.imageTag.rawValue,
            abi: hardware.abi,
            sourceRamdiskSHA256: origSHA,
            patchedRamdiskSHA256: patchedSHA,
            magiskVersion: "28.1",
            patchedFileName: cachedURL.lastPathComponent
        )
        try JSONEncoder().encode(manifest).write(to: magiskEngine.manifestURL(for: hardware))

        // Import an unverified / tampered magisk.apk into managed assets
        let fakeMagisk = sandbox.root.appendingPathComponent("tampered-magisk.apk")
        try Data("not-real-magisk-apk".utf8).write(to: fakeMagisk)
        let assetEngine = AssetBootstrapEngine(paths: sandbox.paths)
        _ = try await assetEngine.importLocalAsset(.magisk, from: fakeMagisk, allowUnverifiedChecksum: true)

        // 1) rootAVD must refuse unverified/tampered magisk.apk BEFORE calling adb install
        do {
            _ = try await magiskEngine.rootAVD(avdName: "test_avd", serial: "emulator-5554", hardware: hardware)
            XCTFail("Expected rootAVD to reject unverified/tampered magisk.apk")
        } catch let error as NexusDroidError {
            if case .verificationFailed = error {
                // expected
            } else {
                XCTFail("Expected verificationFailed, got: \(error)")
            }
        }
        XCTAssertEqual(runner.installCallCount, 0, "adb install must NEVER be called for tampered/unverified magisk.apk")

        // 2) grantShellPermanentRoot must ALSO refuse unverified/tampered magisk.apk BEFORE calling adb install
        do {
            try await magiskEngine.grantShellPermanentRoot(serial: "emulator-5554")
            XCTFail("Expected grantShellPermanentRoot to reject unverified/tampered magisk.apk")
        } catch let error as NexusDroidError {
            if case .verificationFailed = error {
                // expected
            } else {
                XCTFail("Expected verificationFailed, got: \(error)")
            }
        }
        XCTAssertEqual(runner.installCallCount, 0, "grantShellPermanentRoot must NEVER invoke adb install for unverified magisk.apk")
    }

    func testR13P102CLINegativeCoordinatesAndDoctorFixValidation() throws {
        let sandbox = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox.root) }

        // Locate built `nexus-droid` CLI adjacent to the test bundle
        let bundleURL = Bundle(for: BootstrapAndAssetTests.self).bundleURL
        let cliURL = bundleURL.deletingLastPathComponent().appendingPathComponent("nexus-droid")
        guard FileManager.default.isExecutableFile(atPath: cliURL.path) else {
            XCTFail("Expected nexus-droid executable at \(cliURL.path)")
            return
        }

        func runCLI(_ args: [String]) throws -> (status: Int32, stdout: String, stderr: String) {
            let p = Process()
            p.executableURL = cliURL
            p.arguments = args
            p.environment = sandbox.isolatedEnvironment
            let outPipe = Pipe()
            let errPipe = Pipe()
            p.standardOutput = outPipe
            p.standardError = errPipe
            try p.run()
            p.waitUntilExit()
            let out = String(decoding: outPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            let err = String(decoding: errPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            return (p.terminationStatus, out, err)
        }

        // 1) Negative latitude & longitude must NOT trigger exit 2 usage error
        let gpsRes = try runCLI(["gps", "set", "Pixel_NoSuchAVD", "--lat", "-33.8688", "--lon", "-122.4194"])
        XCTAssertNotEqual(gpsRes.status, 2, "Negative coordinates must be accepted by Args.option; stderr: \(gpsRes.stderr)")
        XCTAssertFalse(gpsRes.stderr.contains("Unexpected argument"), "stderr: \(gpsRes.stderr)")
        XCTAssertFalse(gpsRes.stderr.contains("Invalid coordinates"), "stderr: \(gpsRes.stderr)")

        // 2) Dangling flag swallowing another flag must still exit 2
        let swallowRes = try runCLI(["bootstrap", "--sdk-root", "--plan-only"])
        XCTAssertEqual(swallowRes.status, 2, "Expected exit 2 for --sdk-root --plan-only; stderr: \(swallowRes.stderr)")

        // 3) doctor --fix must validate options BEFORE early-return-0 (even when all required SDK tools exist)
        let javaBin = sandbox.paths.managedJRESymlinkURL.appendingPathComponent("bin/java")
        try createExecutableScript(at: javaBin, body: "#!/bin/sh\necho 'openjdk version \"21.0.13.1\"' >&2\nexit 0\n")
        try createExecutableScript(at: sandbox.paths.sdkManagerURL)
        try createExecutableScript(at: sandbox.paths.avdManagerURL)
        try createExecutableScript(at: sandbox.paths.adbURL)
        try createExecutableScript(at: sandbox.paths.emulatorURL)

        let badRootRes = try runCLI(["doctor", "--fix", "--sdk-root", "relative/bad/path"])
        XCTAssertEqual(badRootRes.status, 2, "Expected exit 2 for relative --sdk-root in doctor --fix; stderr: \(badRootRes.stderr)")

        let badProxyRes = try runCLI(["doctor", "--fix", "--proxy", "http://bad:99999"])
        XCTAssertEqual(badProxyRes.status, 1, "Expected non-zero error for invalid proxy in doctor --fix; stderr: \(badProxyRes.stderr)")
    }

    func testR13P201ImportRejectsSymlinkAndP204RemoveMagiskChecksSymlinks() async throws {
        let sandbox = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox.root) }
        let fm = FileManager.default
        let engine = AssetBootstrapEngine(paths: sandbox.paths)

        // R13-P2-01: Symlink sourceURL must be rejected (never copied as symlink or followed)
        let realFile = sandbox.root.appendingPathComponent("real-adbkeyboard.apk")
        try Data("apk-payload".utf8).write(to: realFile)
        let symlinkFile = sandbox.root.appendingPathComponent("link-adbkeyboard.apk")
        try fm.createSymbolicLink(atPath: symlinkFile.path, withDestinationPath: realFile.path)

        do {
            _ = try await engine.importLocalAsset(.adbkeyboard, from: symlinkFile, allowUnverifiedChecksum: true)
            XCTFail("Expected importLocalAsset to reject symlink sourceURL")
        } catch {}

        // R13-P2-04: removeAsset(.magisk) must fail closed when assets/rootAVD is a symlink
        try fm.createDirectory(at: engine.assetsDir, withIntermediateDirectories: true)
        let outsideDir = sandbox.root.appendingPathComponent("outside-rootavd", isDirectory: true)
        try fm.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        let rootAVDLink = engine.assetsDir.appendingPathComponent("rootAVD")
        try fm.createSymbolicLink(atPath: rootAVDLink.path, withDestinationPath: outsideDir.path)

        do {
            try await engine.removeAsset(.magisk)
            XCTFail("Expected removeAsset(.magisk) to throw when assets/rootAVD is a symlink")
        } catch {}

        // Replace assets/rootAVD with a real dir containing a symlinked Magisk.zip -> removeAsset(.magisk) must throw (not swallow)
        try fm.removeItem(at: rootAVDLink)
        try fm.createDirectory(at: rootAVDLink, withIntermediateDirectories: true)
        let syncedZipLink = rootAVDLink.appendingPathComponent("Magisk.zip")
        try fm.createSymbolicLink(atPath: syncedZipLink.path, withDestinationPath: realFile.path)

        do {
            try await engine.removeAsset(.magisk)
            XCTFail("Expected removeAsset(.magisk) to throw when assets/rootAVD/Magisk.zip is a symlink")
        } catch {}
        XCTAssertTrue(fm.fileExists(atPath: realFile.path), "Target outside assetsDir must never be touched")
    }

    func testR13P202PosixSpawnProcessGroupKillsGrandchildAndIdleTimeoutFlag() async throws {
        let sandbox = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox.root) }

        // 1) Process-group termination: parent shell spawns a sleeping grandchild and prints its PID
        let scriptURL = sandbox.root.appendingPathComponent("spawn-grandchild.sh")
        try createExecutableScript(
            at: scriptURL,
            body: """
            #!/bin/sh
            /bin/sleep 30 &
            echo "GRANDCHILD_PID=$!"
            wait
            """
        )

        final class PIDBox: @unchecked Sendable {
            private let lock = NSLock()
            var pid: pid_t = 0
            let sem = DispatchSemaphore(value: 0)
            func record(_ p: pid_t) {
                lock.lock()
                let first = (pid == 0)
                if first { pid = p }
                lock.unlock()
                if first { sem.signal() }
            }
            func load() -> pid_t {
                lock.lock()
                defer { lock.unlock() }
                return pid
            }
        }
        let pidBox = PIDBox()
        let runTask = Task {
            try await BootstrapIO.runStreaming(
                executable: scriptURL,
                arguments: [],
                environment: sandbox.isolatedEnvironment,
                stdinData: nil,
                timeout: 30,
                idleTimeout: nil,
                onLine: { line in
                    if line.hasPrefix("GRANDCHILD_PID="),
                       let parsed = pid_t(line.dropFirst("GRANDCHILD_PID=".count)) {
                        pidBox.record(parsed)
                    }
                }
            )
        }

        let gotPID = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: pidBox.sem.wait(timeout: .now() + 5) == .success)
            }
        }
        XCTAssertTrue(gotPID, "Expected script to print grandchild PID")
        let grandchildPID = pidBox.load()
        XCTAssertGreaterThan(grandchildPID, 0)

        runTask.cancel()
        let outcome = try await runTask.value
        XCTAssertTrue(outcome.cancelled)

        // Wait briefly for OS reaping, then verify grandchild process is completely dead (ESRCH)
        var grandchildDead = false
        for _ in 0..<20 {
            if kill(grandchildPID, 0) != 0 && errno == ESRCH {
                grandchildDead = true
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        if !grandchildDead {
            _ = kill(grandchildPID, SIGKILL)
        }
        XCTAssertTrue(grandchildDead, "Expected posix_spawn process group kill(-pid) to terminate grandchild PID \(grandchildPID)")

        // 2) R13-P3-02: Idle stall timeout sets idleTimedOut = true distinctly from totalTimeout
        let stallScript = sandbox.root.appendingPathComponent("stall.sh")
        try createExecutableScript(at: stallScript, body: "#!/bin/sh\n/bin/sleep 20\n")
        let idleOutcome = try await BootstrapIO.runStreaming(
            executable: stallScript,
            arguments: [],
            environment: sandbox.isolatedEnvironment,
            stdinData: nil,
            timeout: 30,
            idleTimeout: 1.0,
            onLine: { _ in }
        )
        XCTAssertTrue(idleOutcome.timedOut)
        XCTAssertTrue(idleOutcome.idleTimedOut)
    }

    func testR13P301SecretRedactorEmptyUserURLCredentials() {
        let emptyUser = SecretRedactor.redact("Proxy failed at https://:secretpass@host.example.com:8443/path")
        XCTAssertFalse(emptyUser.contains("secretpass"), "Redacted output leaked password: \(emptyUser)")
        XCTAssertTrue(emptyUser.contains("https://<REDACTED>:<REDACTED>@host.example.com:8443/path"), "Got: \(emptyUser)")

        let emptyPass = SecretRedactor.redact("Mirror https://alice:@host.example.com/file.zip")
        XCTAssertFalse(emptyPass.contains("alice"), "Redacted output leaked username: \(emptyPass)")
        XCTAssertTrue(emptyPass.contains("https://<REDACTED>:<REDACTED>@host.example.com/file.zip"), "Got: \(emptyPass)")

        let normalURL = "https://example.com:8080/a@b/file"
        XCTAssertEqual(SecretRedactor.redact(normalURL), normalURL)
    }

    private func runHostTool(_ executable: String, _ arguments: [String], workingDirectory: URL? = nil) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let workingDirectory {
            process.currentDirectoryURL = workingDirectory
        }
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "\(executable) failed")
    }
}
