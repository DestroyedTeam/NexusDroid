import Foundation
import SQLite3
import XCTest
@testable import NexusDroidCore

final class NexusDroidCoreTests: XCTestCase {
    func testAVDConfigRoundTripAndPureRAM() throws {
        let ini = AVDConfigINI(contents: "unknown.key=keep\nhw.ramSize=3072M\nhw.cpu.ncore=2\nimage.sysdir.1=system-images/android-33/google_apis_playstore/arm64-v8a/\n")
        XCTAssertEqual(ini["hw.ramSize"], "3072")
        XCTAssertTrue(ini.serialized.contains("unknown.key=keep"))
        XCTAssertFalse(ini.serialized.contains("3072M"))
        let hardware = ini.hardwareSpec
        XCTAssertEqual(hardware.ramMB, 3072)
        XCTAssertEqual(ini.applying(HardwareSpec(ramMB: 4096)).values["hw.ramSize"], "4096")
    }

    func testProtectedAVDGuard() {
        XCTAssertTrue(ProtectedAVDGuard.isProtected("Pixel_9_API_36_Daily"))
        XCTAssertFalse(ProtectedAVDGuard.isProtected("AVD_KR_Seoul"))
        XCTAssertTrue(ProtectedAVDGuard.isProtected("custom", customProtected: ["custom"]))
    }

    func testIMEIAndICCIDLuhnAndRandomnessAcrossPresets() {
        let engine = DeviceIdentityEngine()
        for preset in DeviceIdentityEngine.presetLibrary {
            let id1 = engine.generateRandomIdentity(from: preset)
            let id2 = engine.generateRandomIdentity(from: preset)
            XCTAssertEqual(id1.imei.count, 15)
            XCTAssertTrue(DeviceIdentityEngine.isValidLuhn(id1.imei))
            XCTAssertTrue(id1.imei.hasPrefix(String(preset.tacPrefix.prefix(8))))
            XCTAssertNotEqual(id1.imei, id2.imei, "Random IMEIs must not collide")
            XCTAssertEqual(id1.iccid.count, 19)
            XCTAssertTrue(DeviceIdentityEngine.isValidLuhn(id1.iccid))
            XCTAssertEqual(id1.androidID.count, 16)
            XCTAssertEqual(preset.tacPrefix.count, 8)
            XCTAssertTrue(preset.tacPrefix.allSatisfy(\.isNumber))
        }
        XCTAssertFalse(DeviceIdentityEngine.isValidLuhn("123456789012345"))
    }

    func testPresetCatalogCoverageAndMetadata() {
        let presets = DeviceIdentityEngine.presetLibrary
        XCTAssertGreaterThanOrEqual(presets.count, 90)
        XCTAssertEqual(Set(presets.map(\.id)).count, presets.count)
        XCTAssertGreaterThanOrEqual(Set(presets.map(\.brand)).count, 12)
        XCTAssertTrue(presets.allSatisfy {
            !$0.brand.isEmpty && !$0.manufacturer.isEmpty && !$0.series.isEmpty
                && !$0.model.isEmpty && !$0.device.isEmpty && !$0.product.isEmpty
                && !$0.miitModel.isEmpty && !$0.region.isEmpty && !$0.buildFingerprint.isEmpty
        })
    }

    func testPresetBrandSearchAndRegionFiltering() {
        XCTAssertTrue(DeviceIdentityEngine.availableBrands.contains("Samsung"))
        XCTAssertGreaterThan(DeviceIdentityEngine.presets(forBrand: "samsung").count, 18)
        XCTAssertTrue(DeviceIdentityEngine.searchPresets(query: "S24 Ultra", brand: "Samsung").allSatisfy {
            $0.brand == "Samsung" && $0.displayName.localizedCaseInsensitiveContains("S24 Ultra")
        })
        XCTAssertTrue(DeviceIdentityEngine.searchPresets(query: "Pixel", region: "Global").allSatisfy {
            $0.region == "Global"
        })
        XCTAssertEqual(DeviceIdentityEngine.searchPresets(query: "not-a-real-device").count, 0)
    }

    func testDeviceModelPresetDecodesLegacyPayloadWithoutSeries() throws {
        let legacy = """
        {"id":"legacy","displayName":"Legacy Phone","brand":"Acme","manufacturer":"Acme","model":"A1","device":"a1","product":"a1","miitModel":"A1","tacPrefix":"35000000","region":"Global","buildFingerprint":"Acme/a1/a1:14/UP1A.1/legacy:user/release-keys"}
        """
        let preset = try JSONDecoder().decode(DeviceModelPreset.self, from: Data(legacy.utf8))
        XCTAssertEqual(preset.series, "")
        XCTAssertEqual(preset.id, "legacy")
    }

    func testSnapshotTableParserHandlesConsoleTableAndSimpleNames() {
        let output = """
        List of snapshots present on all disks:
        ID        TAG                 VM SIZE                DATE       VM CLOCK
        --        default_boot        123M 2026-12-09 14:37:12   00:05:12.345
        --        clean_v1             456M 2026-12-09 15:01:02   00:12:40.000
        OK
        """
        XCTAssertEqual(
            AVDManager.parseSnapshotListOutput(output),
            [
                SnapshotInfo(tag: "default_boot", sizeDescription: "123M", createdAt: "2026-12-09 14:37:12"),
                SnapshotInfo(tag: "clean_v1", sizeDescription: "456M", createdAt: "2026-12-09 15:01:02")
            ]
        )
        XCTAssertEqual(AVDManager.parseSnapshotListOutput("snap1\n"), [SnapshotInfo(tag: "snap1")])
    }

    func testMuMuBackupImport() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mumu-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let object: [String: Any] = [
            "vms": [
                "vm0": [
                    "vmName": "我的安卓",
                    "device": ["brand": "Redmi", "model": "K60 Ultra", "miit": "23078RKD5C", "imei": "355386113615557", "phoneNumber": ""],
                    "hardware": ["cpuCount": 2, "memoryMB": 4096, "resolution": "2560x1440", "dpi": 480]
                ],
                "vm1": [
                    "vmName": "我的安卓-1",
                    "device": ["brand": "Samsung", "model": "Galaxy S23 Ultra", "miit": "SM-S9180", "imei": "869390048427277", "phoneNumber": ""],
                    "hardware": ["cpuCount": 2, "memoryMB": 4096, "resolution": "1920x1080", "dpi": 360]
                ]
            ]
        ]
        try JSONSerialization.data(withJSONObject: object).write(to: url)
        let result = try DeviceIdentityEngine().importMuMuBackup(from: url)
        XCTAssertEqual(result.count, 2)
        XCTAssertEqual(result[0].vmKey, "vm0")
        XCTAssertEqual(result[0].identity.miitModel, "23078RKD5C")
        XCTAssertEqual(result[1].vmKey, "vm1")
        XCTAssertEqual(result[1].identity.miitModel, "SM-S9180")
        XCTAssertTrue(DeviceIdentityEngine.isValidLuhn(result[1].identity.imei))
    }

    func testResetpropScriptEscapesAndDoesNotSpoofFingerprintByDefault() {
        let identity = DeviceIdentity(
            presetID: nil,
            brand: "Acme'Brand",
            manufacturer: "Acme",
            model: "A\"Model",
            device: "device",
            product: "product",
            imei: "355386113615557",
            serialNo: "serial",
            androidID: "abcdef0123456789"
        )
        let script = DeviceIdentityEngine().generateResetpropScript(for: identity)
        XCTAssertTrue(script.contains("run_resetprop 'ro.product.brand' 'Acme'\\''Brand'"))
        XCTAssertTrue(script.contains("ro.serialno"))
        XCTAssertFalse(script.contains("ro.build.fingerprint"))
    }

    func testClashParserPreservesCredentialsAndGeneratesSafeFixedIPConfig() throws {
        let yaml = """
        proxies:
          - name: 🇰🇷 UR-KR-SKB-Seoul
            type: http
            server: kr-edge.example
            port: 7161
            tls: true
            sni: edge.example.com
            skip-cert-verify: false
            dialer-proxy: 🔗 家宽前置中转
          - alpn:
              - h2
              - http/1.1
            client-fingerprint: chrome
            name: '[AnyTLS]🇭🇰 HK 01ᴬ'
            password: demo-pass-value
            port: 49556
            server: relay-a.example
            skip-cert-verify: true
            sni: video.example.cn
            type: anytls
            udp: true
          - {name: '[AnyTLS]🇭🇰 HK 01ᴮ', type: anytls, server: relay-b.example, port: 49556, password: bad-b-relay}
        proxy-groups:
          - name: GLOBAL
        """
        let nodes = try ClashNetworkEngine.parseHostClashProxies(text: yaml)
        XCTAssertEqual(nodes.count, 3)
        XCTAssertTrue(nodes[0].isResidentialCandidate)
        XCTAssertEqual(nodes[1].alpn, ["h2", "http/1.1"])
        XCTAssertTrue(nodes[1].isGroupARelay)
        XCTAssertTrue(nodes[2].isGroupBRelay)

        let output = try ClashNetworkEngine().generateFixedIPConfigYAML(boundNodeName: "🇰🇷 UR-KR-SKB-Seoul", hostYAML: yaml)
        XCTAssertTrue(output.contains("mode: global"))
        XCTAssertTrue(output.contains("allow-lan: false"))
        XCTAssertTrue(output.contains("ipv6: false"))
        XCTAssertTrue(output.contains("https://223.5.5.5/dns-query"))
        XCTAssertTrue(output.contains("https://1.12.12.12/dns-query"))
        XCTAssertTrue(output.contains("[AnyTLS]🇭🇰 HK 01ᴬ"))
        XCTAssertTrue(output.contains("password: demo-pass-value"))
        XCTAssertTrue(output.contains("client-fingerprint: chrome"))
        XCTAssertTrue(output.contains("tls: true"))
        XCTAssertTrue(output.contains("udp: true"))
        XCTAssertFalse(output.contains("HK 01ᴮ"), "Flaky Group-B relays must be excluded")
        XCTAssertTrue(output.contains("dialer-proxy: 前置中转"))
        XCTAssertTrue(output.contains("MATCH,GLOBAL"))
    }

    func testCMFARoomSQLiteWALCheckpointAndParameterizedInjection() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cmfa-sql-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dbURL = tempDir.appendingPathComponent("profiles")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbURL.path, &db), SQLITE_OK)
        let ddl = """
        PRAGMA journal_mode=WAL;
        CREATE TABLE imported (
            uuid TEXT PRIMARY KEY, name TEXT NOT NULL, type TEXT NOT NULL, source TEXT NOT NULL,
            interval INTEGER NOT NULL, upload INTEGER NOT NULL, download INTEGER NOT NULL,
            total INTEGER NOT NULL, expire INTEGER NOT NULL, createdAt INTEGER NOT NULL
        );
        CREATE TABLE selections (
            uuid TEXT NOT NULL, proxy TEXT NOT NULL, selected TEXT NOT NULL,
            PRIMARY KEY(uuid, proxy)
        );
        """
        XCTAssertEqual(sqlite3_exec(db, ddl, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)

        // Inject node name containing single quote to verify parameterized SQL binding (SB-06)
        let trickyNode = "🇰🇷 UR-KR-SKB'Seoul"
        try ClashNetworkEngine.updateCMFAProfilesDatabase(
            at: dbURL,
            profileUUID: "11111111-2222-5333-8444-555555555555",
            profileName: "Nexus-AVD_KR_Seoul",
            boundNodeName: trickyNode
        )

        var checkDB: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbURL.path, &checkDB), SQLITE_OK)
        defer { sqlite3_close(checkDB) }

        var stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(checkDB, "PRAGMA journal_mode;", -1, &stmt, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
        let mode = String(cString: sqlite3_column_text(stmt, 0))
        sqlite3_finalize(stmt)
        XCTAssertEqual(mode.lowercased(), "delete", "Database must exit WAL mode after checkpoint")

        XCTAssertEqual(sqlite3_prepare_v2(checkDB, "SELECT selected FROM selections WHERE proxy='GLOBAL';", -1, &stmt, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
        let selected = String(cString: sqlite3_column_text(stmt, 0))
        sqlite3_finalize(stmt)
        XCTAssertEqual(selected, trickyNode)
    }

    func testClipboardPrivacyFilterBlocksSecrets() {
        XCTAssertTrue(ClipboardPrivacyFilter.isAllowed(types: ["public.utf8-plain-text"], text: "你好 Nexus Droid"))
        XCTAssertFalse(ClipboardPrivacyFilter.isAllowed(types: ["org.nspasteboard.ConcealedType", "public.utf8-plain-text"], text: "my-password"))
        XCTAssertFalse(ClipboardPrivacyFilter.isAllowed(types: ["org.nspasteboard.TransientType"], text: "otp-123456"))
        XCTAssertFalse(ClipboardPrivacyFilter.isAllowed(types: ["com.agilebits.onepassword"], text: "secret"))
        XCTAssertFalse(ClipboardPrivacyFilter.isAllowed(types: ["public.utf8-plain-text"], text: String(repeating: "A", count: 300_000)))
    }

    func testGRPCClipDataUTF8ChineseRoundTrip() {
        let samples = [
            "你好 Nexus Droid 🇰🇷🇬🇧 — 中文剪贴板同步测试 123!",
            String(repeating: "多字节中文测试", count: 40),
            ""
        ]
        for sample in samples {
            let frame = EmulatorGRPCClipCodec.encodeClipDataFrame(text: sample)
            let decoded = EmulatorGRPCClipCodec.decodeClipDataFrame(frame)
            XCTAssertEqual(decoded, sample)
        }
    }

    func testSecretRedactorMasksSensitiveTokens() {
        let raw = "password: superSecret123, uuid=abcd-1234, https://user:pass99@proxy.example.com:443"
        let redacted = SecretRedactor.redact(raw)
        XCTAssertFalse(redacted.contains("superSecret123"))
        XCTAssertFalse(redacted.contains("abcd-1234"))
        XCTAssertFalse(redacted.contains("pass99"))
        XCTAssertTrue(redacted.contains("<REDACTED>"))
    }

    func testScenarioPresetAndMetadataRoundTrip() throws {
        let hardware = ScenarioPreset.lightweightGoogle.defaultHardware
        XCTAssertEqual(hardware.apiLevel, 33)
        XCTAssertEqual(hardware.cpuCores, 2)
        XCTAssertEqual(hardware.ramMB, 3072)
        XCTAssertEqual(hardware.screenWidth, 720)
        XCTAssertEqual(hardware.screenHeight, 1600)
        XCTAssertEqual(hardware.screenDPI, 320)

        let base = FileManager.default.temporaryDirectory.appendingPathComponent("metadata-\(UUID().uuidString)")
        let store = MetadataStore(baseDirectory: base)
        defer { try? FileManager.default.removeItem(at: base) }
        let metadata = InstanceMetadata(avdName: "test", boundProxyNode: "🇰🇷 UR-KR-SKB-Seoul", notes: "safe")
        try store.save(metadata)
        let loaded = store.load(avdName: "test")
        XCTAssertEqual(loaded.boundProxyNode, metadata.boundProxyNode)
        let text = String(decoding: try Data(contentsOf: store.metadataURL(for: "test")), as: UTF8.self)
        XCTAssertFalse(text.localizedCaseInsensitiveContains("password"))
        XCTAssertFalse(text.localizedCaseInsensitiveContains("secret"))
    }
}
