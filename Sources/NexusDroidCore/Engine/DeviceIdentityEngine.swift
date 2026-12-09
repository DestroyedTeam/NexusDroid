import Foundation

public struct IdentityVerificationResult: Codable, Equatable, Sendable {
    public let brand: String
    public let model: String
    public let imei: String
    public let androidID: String
    public let locale: String
    public let timezone: String
    public let allMatched: Bool

    public init(brand: String, model: String, imei: String, androidID: String, locale: String, timezone: String, allMatched: Bool) {
        self.brand = brand
        self.model = model
        self.imei = imei
        self.androidID = androidID
        self.locale = locale
        self.timezone = timezone
        self.allMatched = allMatched
    }
}

public final class DeviceIdentityEngine: @unchecked Sendable {
    public let adb: ADBController

    public init(adb: ADBController = ADBController()) { self.adb = adb }

    public static let presetLibrary: [DeviceModelPreset] = [
        .init(id: "samsung-sm-s9180", displayName: "Samsung Galaxy S23 Ultra", brand: "samsung", manufacturer: "samsung", model: "SM-S9180", device: "dm3q", product: "dm3qzh", miitModel: "SM-S9180", tacPrefix: "86939004", region: "China", buildFingerprint: "samsung/dm3qzh/dm3q:14/UP1A.231005.007/S9180ZCS4CXA1:user/release-keys"),
        .init(id: "samsung-sm-s928b", displayName: "Samsung Galaxy S24 Ultra", brand: "samsung", manufacturer: "samsung", model: "SM-S928B", device: "e3q", product: "e3qxxx", miitModel: "SM-S928B", tacPrefix: "35123408", region: "Global", buildFingerprint: "samsung/e3qxxx/e3q:14/UP1A.231005.007/S928BXXU1AXC1:user/release-keys"),
        .init(id: "google-pixel-7", displayName: "Google Pixel 7", brand: "google", manufacturer: "Google", model: "Pixel 7", device: "panther", product: "panther", miitModel: "GVU6C", tacPrefix: "35678911", region: "Global", buildFingerprint: "google/panther/panther:14/AP2A.240305.019/11515881:user/release-keys"),
        .init(id: "google-pixel-8", displayName: "Google Pixel 8", brand: "google", manufacturer: "Google", model: "Pixel 8", device: "shiba", product: "shiba", miitModel: "GKWS6", tacPrefix: "35209912", region: "Global", buildFingerprint: "google/shiba/shiba:14/AP2A.240405.003/11500890:user/release-keys"),
        .init(id: "google-pixel-9", displayName: "Google Pixel 9", brand: "google", manufacturer: "Google", model: "Pixel 9", device: "komodo", product: "komodo", miitModel: "G2YBB", tacPrefix: "35247119", region: "Global", buildFingerprint: "google/komodo/komodo:15/AP3A.240905.015/12296114:user/release-keys"),
        .init(id: "redmi-k60-ultra", displayName: "Redmi K60 Ultra", brand: "Redmi", manufacturer: "Xiaomi", model: "23078RKD5C", device: "corot", product: "corot", miitModel: "23078RKD5C", tacPrefix: "35538611", region: "China", buildFingerprint: "Redmi/corot/corot:14/UKQ1.230804.001/V816.0.5.0.UMNCNXM:user/release-keys"),
        .init(id: "xiaomi-14", displayName: "Xiaomi 14", brand: "Xiaomi", manufacturer: "Xiaomi", model: "23127PN0CC", device: "houji", product: "houji", miitModel: "23127PN0CC", tacPrefix: "86898206", region: "China", buildFingerprint: "Xiaomi/houji/houji:14/UKQ1.231003.002/V816.0.8.0.UNCCNXM:user/release-keys"),
        .init(id: "oneplus-12", displayName: "OnePlus 12", brand: "OnePlus", manufacturer: "OnePlus", model: "CPH2581", device: "aston", product: "aston", miitModel: "CPH2581", tacPrefix: "86123407", region: "Global", buildFingerprint: "OnePlus/aston/aston:14/UKQ1.230924.001/R.1:user/release-keys")
    ]

    public static func generateRandomIdentity(from preset: DeviceModelPreset, city: CityGPSPreset? = nil) -> DeviceIdentity {
        let serialAlphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        let serial = String((0..<12).map { _ in serialAlphabet[Int.random(in: 0..<serialAlphabet.count)] })
        let hexAlphabet = Array("0123456789abcdef")
        let androidID = String((0..<16).map { _ in hexAlphabet[Int.random(in: 0..<hexAlphabet.count)] })
        return DeviceIdentity(
            presetID: preset.id,
            brand: preset.brand,
            manufacturer: preset.manufacturer,
            model: preset.model,
            device: preset.device,
            product: preset.product,
            miitModel: preset.miitModel,
            imei: Self.generateValidIMEI(tacPrefix: preset.tacPrefix),
            imsi: "460" + (0..<12).map { _ in String(Int.random(in: 0...9)) }.joined(),
            iccid: Self.generateICCID(),
            phoneNumber: "+1\(Int.random(in: 2_000_000_000...9_999_999_999))",
            serialNo: serial,
            androidID: androidID,
            wifiMAC: Self.randomMAC(),
            bluetoothMAC: Self.randomMAC(),
            buildFingerprint: preset.buildFingerprint,
            region: city?.expectedCountryCode ?? preset.region,
            locale: city?.defaultLocale ?? "en-US",
            timezone: city?.timezone ?? "UTC",
            spoofBuildFingerprint: false
        )
    }

    public func generateRandomIdentity(from preset: DeviceModelPreset, city: CityGPSPreset? = nil) -> DeviceIdentity {
        Self.generateRandomIdentity(from: preset, city: city)
    }

    public static func generateValidIMEI(tacPrefix: String = "35678911") -> String {
        let digitsOnly = tacPrefix.filter(\.isNumber)
        let tac = String((digitsOnly.isEmpty ? "35678911" : digitsOnly).prefix(8))
        let randomCount = max(0, 14 - tac.count)
        let serialPart = (0..<randomCount).map { _ in String(Int.random(in: 0...9)) }.joined()
        let body = String((tac + serialPart).prefix(14))
        return body + String(luhnCheckDigit(for: body))
    }

    public static func isValidLuhn(_ digits: String) -> Bool {
        let chars = Array(digits)
        guard chars.count >= 2, chars.allSatisfy(\.isNumber) else { return false }
        let sum = chars.reversed().enumerated().reduce(0) { total, item in
            let (index, character) = item
            var digit = Int(String(character))!
            if index % 2 == 1 {
                digit *= 2
                if digit > 9 { digit -= 9 }
            }
            return total + digit
        }
        return sum % 10 == 0
    }

    public static func generateICCID() -> String {
        let body = "89" + (0..<16).map { _ in String(Int.random(in: 0...9)) }.joined()
        return body + String(luhnCheckDigit(for: body))
    }

    public func importMuMuBackup(from url: URL) throws -> [(vmKey: String, vmName: String, identity: DeviceIdentity, hardwareSummary: String)] {
        let data = try Data(contentsOf: url)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let vms = root["vms"] as? [String: Any] else {
            return []
        }
        return vms.keys.sorted().compactMap { key in
            guard let vm = vms[key] as? [String: Any],
                  let device = vm["device"] as? [String: Any] else {
                return nil
            }
            let brand = string(device["brand"])
            let model = string(device["model"])
            let miit = string(device["miit"])
            let rawIMEI = string(device["imei"])
            let preset = Self.presetLibrary.first {
                (!miit.isEmpty && $0.miitModel.caseInsensitiveCompare(miit) == .orderedSame) ||
                $0.model.caseInsensitiveCompare(model) == .orderedSame ||
                $0.displayName.localizedCaseInsensitiveContains(model)
            }
            let fallbackRandom = Self.generateRandomIdentity(from: preset ?? Self.presetLibrary[0])
            let resolvedIMEI = Self.isValidLuhn(rawIMEI) ? rawIMEI : fallbackRandom.imei
            let identity = DeviceIdentity(
                presetID: preset?.id,
                brand: brand.isEmpty ? fallbackRandom.brand : brand,
                manufacturer: brand.isEmpty ? fallbackRandom.manufacturer : brand,
                model: model.isEmpty ? fallbackRandom.model : model,
                device: preset?.device ?? fallbackRandom.device,
                product: preset?.product ?? fallbackRandom.product,
                miitModel: miit.isEmpty ? fallbackRandom.miitModel : miit,
                imei: resolvedIMEI,
                imsi: fallbackRandom.imsi,
                iccid: fallbackRandom.iccid,
                phoneNumber: string(device["phoneNumber"]),
                serialNo: fallbackRandom.serialNo,
                androidID: fallbackRandom.androidID,
                wifiMAC: fallbackRandom.wifiMAC,
                bluetoothMAC: fallbackRandom.bluetoothMAC,
                buildFingerprint: preset?.buildFingerprint ?? fallbackRandom.buildFingerprint,
                region: preset?.region ?? "Global",
                locale: fallbackRandom.locale,
                timezone: fallbackRandom.timezone,
                spoofBuildFingerprint: false
            )
            let vmName = string(vm["vmName"]).isEmpty ? (string(vm["name"]).isEmpty ? key : string(vm["name"])) : string(vm["vmName"])
            var summary = "\(identity.brand) \(identity.model)"
            if let hw = vm["hardware"] as? [String: Any] {
                let cpu = string(hw["cpuCount"])
                let ram = string(hw["memoryMB"])
                let res = string(hw["resolution"])
                let dpi = string(hw["dpi"])
                if !cpu.isEmpty || !ram.isEmpty {
                    summary = "\(cpu) vCPU · \(ram) MB · \(res) @ \(dpi)dpi"
                }
            }
            return (key, vmName, identity, summary)
        }
    }

    /// Generates `post-fs-data.d` script that FAILS HARD (exit 1) if neither `resetprop` nor `magisk` is available (RUNTIME-F-04).
    public func generateResetpropScript(for identity: DeviceIdentity) -> String {
        var lines = [
            "#!/system/bin/sh",
            "# Generated by Nexus Droid — persistent device identity resetprop script",
            "set -e",
            "if command -v resetprop >/dev/null 2>&1; then",
            "  run_resetprop() { resetprop -n \"$1\" \"$2\"; }",
            "elif command -v magisk >/dev/null 2>&1; then",
            "  run_resetprop() { magisk resetprop -n \"$1\" \"$2\"; }",
            "else",
            "  echo 'ERROR: neither resetprop nor magisk found' >&2",
            "  exit 1",
            "fi",
            ""
        ]
        let properties: [(String, String)] = [
            ("ro.product.brand", identity.brand),
            ("ro.product.manufacturer", identity.manufacturer),
            ("ro.product.model", identity.model),
            ("ro.product.device", identity.device),
            ("ro.product.name", identity.product),
            ("ro.product.vendor.brand", identity.brand),
            ("ro.product.vendor.manufacturer", identity.manufacturer),
            ("ro.product.vendor.model", identity.model),
            ("ro.product.system.brand", identity.brand),
            ("ro.product.system.model", identity.model),
            ("ro.serialno", identity.serialNo),
            ("ro.boot.serialno", identity.serialNo),
            ("persist.sys.serialno", identity.serialNo),
            ("persist.radio.imei", identity.imei),
            ("persist.radio.meid", identity.imei),
            ("persist.radio.iccid", identity.iccid),
            ("persist.nexus.miit_model", identity.miitModel),
            ("persist.sys.locale", identity.locale),
            ("persist.sys.timezone", identity.timezone)
        ]
        for (key, value) in properties where !value.isEmpty {
            lines.append("run_resetprop \(shellQuote(key)) \(shellQuote(value))")
        }
        if identity.spoofBuildFingerprint, !identity.buildFingerprint.isEmpty {
            lines.append("run_resetprop \(shellQuote("ro.build.fingerprint")) \(shellQuote(identity.buildFingerprint))")
        }
        lines.append("exit 0")
        return lines.joined(separator: "\n") + "\n"
    }

    /// Generates `/data/adb/service.d/99-nexus-droid-identity-late.sh` applying `android_id` after boot completes (RUNTIME-F-04).
    public func generateLateServiceScript(for identity: DeviceIdentity) -> String {
        var lines = [
            "#!/system/bin/sh",
            "# Generated by Nexus Droid — late boot identity service script",
            "i=0",
            "while [ \"$(getprop sys.boot_completed)\" != \"1\" ] && [ $i -lt 60 ]; do",
            "  sleep 1",
            "  i=$((i+1))",
            "done"
        ]
        if !identity.androidID.isEmpty {
            lines.append("settings put secure android_id \(shellQuote(identity.androidID))")
        }
        if !identity.timezone.isEmpty {
            lines.append("setprop persist.sys.timezone \(shellQuote(identity.timezone))")
        }
        lines.append("exit 0")
        return lines.joined(separator: "\n") + "\n"
    }

    /// Deploys both `post-fs-data.d` and `service.d` scripts, runs them immediately, and verifies live read-back (RUNTIME-F-04).
    @discardableResult
    public func applyIdentity(serial: String, identity: DeviceIdentity) async throws -> IdentityVerificationResult {
        let tempDir = try createPrivateTempDir(prefix: "nexus-identity")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let earlyFile = tempDir.appendingPathComponent("99-nexus-droid-identity.sh")
        let lateFile = tempDir.appendingPathComponent("99-nexus-droid-identity-late.sh")
        let jsonFile = tempDir.appendingPathComponent("identity.json")

        try Data(generateResetpropScript(for: identity).utf8).write(to: earlyFile, options: .atomic)
        try Data(generateLateServiceScript(for: identity).utf8).write(to: lateFile, options: .atomic)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(identity).write(to: jsonFile, options: .atomic)

        try await adb.pushFile(serial: serial, localURL: earlyFile, remotePath: "/data/local/tmp/nexus-droid-identity.sh")
        try await adb.pushFile(serial: serial, localURL: lateFile, remotePath: "/data/local/tmp/nexus-droid-identity-late.sh")
        try await adb.pushFile(serial: serial, localURL: jsonFile, remotePath: "/data/local/tmp/nexus_droid_identity.json")

        let earlyTarget = "/data/adb/post-fs-data.d/99-nexus-droid-identity.sh"
        let lateTarget = "/data/adb/service.d/99-nexus-droid-identity-late.sh"
        let rootLines = [
            "set -e",
            "trap 'rm -f /data/local/tmp/nexus-droid-identity.sh /data/local/tmp/nexus-droid-identity-late.sh /data/local/tmp/nexus_droid_identity.json' EXIT INT TERM",
            "mkdir -p /data/adb/post-fs-data.d /data/adb/service.d /data/adb/nexus-droid",
            "cp /data/local/tmp/nexus-droid-identity.sh \(shellQuote(earlyTarget))",
            "chmod 755 \(shellQuote(earlyTarget))",
            "cp /data/local/tmp/nexus-droid-identity-late.sh \(shellQuote(lateTarget))",
            "chmod 755 \(shellQuote(lateTarget))",
            "cp /data/local/tmp/nexus_droid_identity.json /data/adb/nexus-droid/identity.json",
            "chmod 600 /data/adb/nexus-droid/identity.json",
            "sh \(shellQuote(earlyTarget))",
            identity.androidID.isEmpty ? "true" : "settings put secure android_id \(shellQuote(identity.androidID))"
        ]
        _ = try await adb.runRootScript(serial: serial, script: rootLines.joined(separator: "\n"), timeout: 60)

        let verification = try await verifyAppliedIdentity(serial: serial, expected: identity)
        guard verification.allMatched else {
            throw NexusDroidError.verificationFailed(
                "Identity read-back mismatch on \(serial): got brand=\(verification.brand), model=\(verification.model), imei=\(verification.imei), android_id=\(verification.androidID)"
            )
        }
        return verification
    }

    public func verifyAppliedIdentity(serial: String, expected: DeviceIdentity) async throws -> IdentityVerificationResult {
        let probe = """
        echo "BRAND=$(getprop ro.product.brand)"
        echo "MODEL=$(getprop ro.product.model)"
        echo "IMEI=$(getprop persist.radio.imei)"
        echo "AID=$(settings get secure android_id)"
        echo "LOCALE=$(getprop persist.sys.locale)"
        echo "TZ=$(getprop persist.sys.timezone)"
        """
        let res = try await adb.runRootScript(serial: serial, script: probe, timeout: 20)
        var map: [String: String] = [:]
        for line in res.stdout.split(whereSeparator: \.isNewline) {
            let s = String(line)
            if let eq = s.firstIndex(of: "=") {
                map[String(s[..<eq])] = String(s[s.index(after: eq)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        let brand = map["BRAND"] ?? ""
        let model = map["MODEL"] ?? ""
        let imei = map["IMEI"] ?? ""
        let aid = map["AID"] ?? ""
        let locale = map["LOCALE"] ?? ""
        let tz = map["TZ"] ?? ""

        let matched = (expected.brand.isEmpty || brand == expected.brand)
            && (expected.model.isEmpty || model == expected.model)
            && (expected.imei.isEmpty || imei == expected.imei)
            && (expected.androidID.isEmpty || aid == expected.androidID)

        return IdentityVerificationResult(
            brand: brand,
            model: model,
            imei: imei,
            androidID: aid,
            locale: locale,
            timezone: tz,
            allMatched: matched
        )
    }

    private static func luhnCheckDigit(for body: String) -> Int {
        let sum = body.reversed().enumerated().reduce(0) { total, item in
            var digit = Int(String(item.element))!
            if item.offset % 2 == 0 {
                digit *= 2
                if digit > 9 { digit -= 9 }
            }
            return total + digit
        }
        return (10 - (sum % 10)) % 10
    }

    private static func randomMAC() -> String {
        var bytes = (0..<6).map { _ in UInt8.random(in: 0...255) }
        bytes[0] = (bytes[0] | 0x02) & 0xfe
        return bytes.map { String(format: "%02x", $0) }.joined(separator: ":")
    }

    private func string(_ value: Any?) -> String {
        if let string = value as? String { return string }
        if let value { return String(describing: value) }
        return ""
    }
}

private func createPrivateTempDir(prefix: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    return dir
}

private func shellQuote(_ value: String) -> String {
    "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
}
