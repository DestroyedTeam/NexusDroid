import Foundation

/// Small, lossless editor for Android Emulator `config.ini` files.
/// Unknown keys are retained and serialization is deterministic.
public struct AVDConfigINI: Sendable, Equatable {
    public private(set) var values: [String: String]

    public init(values: [String: String] = [:]) {
        self.values = values
        normalizeRAM()
    }

    public init(contents: String) {
        var parsed: [String: String] = [:]
        for line in contents.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#"), !trimmed.hasPrefix(";") else { continue }
            guard let separator = trimmed.firstIndex(of: "=") else { continue }
            let key = String(trimmed[..<separator]).trimmingCharacters(in: .whitespaces)
            let value = String(trimmed[trimmed.index(after: separator)...]).trimmingCharacters(in: .whitespaces)
            if !key.isEmpty { parsed[key] = value }
        }
        self.values = parsed
        normalizeRAM()
    }

    public init(_ contents: String) { self.init(contents: contents) }

    public init(data: Data) {
        self.init(contents: String(decoding: data, as: UTF8.self))
    }

    public init(url: URL) throws {
        self.init(data: try Data(contentsOf: url))
    }

    public static func parse(_ contents: String) -> AVDConfigINI { AVDConfigINI(contents: contents) }

    public subscript(key: String) -> String? {
        get { values[key] }
        set {
            if let newValue { values[key] = newValue } else { values.removeValue(forKey: key) }
            normalizeRAM()
        }
    }

    public var serialized: String {
        values.keys.sorted().map { "\($0)=\(values[$0] ?? "")" }.joined(separator: "\n") + "\n"
    }

    public func serialize() -> String { serialized }

    public var hardware: HardwareSpec { hardwareSpec }

    public var displayName: String? {
        get { InstanceMetadata.sanitizedDisplayName(values["avd.ini.displayname"]) }
        set {
            if let clean = InstanceMetadata.sanitizedDisplayName(newValue) {
                values["avd.ini.displayname"] = clean
            } else {
                values.removeValue(forKey: "avd.ini.displayname")
            }
        }
    }

    public mutating func apply(_ hardware: HardwareSpec) { self = applying(hardware) }

    public func data() -> Data { Data(serialized.utf8) }

    public func write(to url: URL) throws {
        try data().write(to: url, options: .atomic)
    }

    public func applying(_ hardware: HardwareSpec) -> AVDConfigINI {
        var result = self
        result.values["hw.cpu.ncore"] = String(hardware.cpuCores)
        result.values["hw.ramSize"] = String(hardware.ramMB)
        result.values["disk.dataPartition.size"] = "\(hardware.diskSizeGB)G"
        result.values["hw.lcd.width"] = String(hardware.screenWidth)
        result.values["hw.lcd.height"] = String(hardware.screenHeight)
        result.values["hw.lcd.density"] = String(hardware.screenDPI)
        result.values["hw.lcd.vsync"] = String(hardware.fpsCap)
        result.values["hw.gpu.enabled"] = "yes"
        result.values["hw.gpu.mode"] = hardware.gpuMode.rawValue
        result.values["hw.camera.back"] = hardware.disableCameras ? "none" : "emulated"
        result.values["hw.camera.front"] = hardware.disableCameras ? "none" : "emulated"
        result.values["hw.keyboard"] = hardware.hardwareKeyboard ? "yes" : "no"
        result.values["hw.keyboard.charmap"] = "qwerty2"
        result.values["hw.keyboard.lid"] = hardware.hardwareKeyboard ? "no" : "yes"
        result.values["hw.dPad"] = hardware.hardwareKeyboard ? "yes" : "no"
        result.values["PlayStore.enabled"] = hardware.imageTag.playStoreEnabled ? "yes" : "no"
        result.values["tag.id"] = hardware.imageTag.rawValue
        result.values["tag.display"] = hardware.imageTag.displayName
        result.values["abi.type"] = hardware.abi
        result.values["hw.cpu.arch"] = hardware.abi == "arm64-v8a" ? "arm64" : hardware.abi
        result.values["showDeviceFrame"] = "no"
        result.values["fastboot.forceFastBoot"] = "yes"
        result.values["image.sysdir.1"] = "system-images/android-\(hardware.apiLevel)/\(hardware.imageTag.rawValue)/\(hardware.abi)/"
        result.normalizeRAM()
        return result
    }

    public var hardwareSpec: HardwareSpec {
        let imagePath = values["image.sysdir.1"] ?? ""
        let pathParts = imagePath.split(separator: "/").map(String.init)
        let api = pathParts.first(where: { $0.hasPrefix("android-") }).flatMap { Int($0.dropFirst("android-".count)) } ?? 33
        let tagValue = pathParts.count >= 3 ? pathParts[pathParts.count - 2] : (values["tag.id"] ?? "google_apis_playstore")
        let tag = SystemImageTag(rawValue: tagValue) ?? (values["PlayStore.enabled"] == "yes" ? .googleApisPlaystore : .googleApis)
        let abi = values["abi.type"] ?? (values["hw.cpu.arch"] == "arm64" ? "arm64-v8a" : "x86_64")
        return HardwareSpec(
            apiLevel: api,
            imageTag: tag,
            abi: abi,
            cpuCores: int("hw.cpu.ncore", default: 2),
            ramMB: int("hw.ramSize", default: 3072),
            diskSizeGB: sizeGB(values["disk.dataPartition.size"] ?? "12G"),
            screenWidth: int("hw.lcd.width", default: 720),
            screenHeight: int("hw.lcd.height", default: 1600),
            screenDPI: int("hw.lcd.density", default: 320),
            fpsCap: int("hw.lcd.vsync", default: 60),
            gpuMode: GPUMode(rawValue: values["hw.gpu.mode"] ?? "host") ?? .host,
            disableAnimations: true,
            disableCameras: (values["hw.camera.back"] ?? "none") == "none" && (values["hw.camera.front"] ?? "none") == "none",
            headless: false,
            hardwareKeyboard: (values["hw.keyboard"] ?? "yes").lowercased() != "no"
        )
    }

    public mutating func normalizeRAM() {
        guard let value = values["hw.ramSize"] else { return }
        let cleaned = value.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            .replacingOccurrences(of: "MB", with: "")
            .replacingOccurrences(of: "M", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let number = Int(cleaned) { values["hw.ramSize"] = String(number) }
    }

    private func int(_ key: String, default fallback: Int) -> Int {
        Int(values[key] ?? "") ?? fallback
    }

    private func sizeGB(_ value: String) -> Int {
        let cleaned = value.uppercased().trimmingCharacters(in: .whitespaces)
        if cleaned.hasSuffix("G") { return Int(cleaned.dropLast()) ?? 12 }
        if cleaned.hasSuffix("M") { return max(1, (Int(cleaned.dropLast()) ?? 12288) / 1024) }
        return Int(cleaned) ?? 12
    }
}
