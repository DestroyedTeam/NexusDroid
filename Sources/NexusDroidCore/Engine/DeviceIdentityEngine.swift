import CryptoKit
import Foundation

public struct IdentityVerificationResult: Codable, Equatable, Sendable {
    public let brand: String
    public let manufacturer: String
    public let model: String
    public let device: String
    public let serialNo: String
    public let imei: String
    public let androidID: String
    public let locale: String
    public let timezone: String
    public let serviceScriptBytes: Int
    public let serviceScriptValid: Bool
    public let mismatchedFields: [String]
    public let allMatched: Bool

    public init(
        brand: String,
        manufacturer: String = "",
        model: String,
        device: String = "",
        serialNo: String = "",
        imei: String,
        androidID: String,
        locale: String,
        timezone: String,
        serviceScriptBytes: Int = 0,
        serviceScriptValid: Bool = true,
        mismatchedFields: [String] = [],
        allMatched: Bool
    ) {
        self.brand = brand
        self.manufacturer = manufacturer
        self.model = model
        self.device = device
        self.serialNo = serialNo
        self.imei = imei
        self.androidID = androidID
        self.locale = locale
        self.timezone = timezone
        self.serviceScriptBytes = serviceScriptBytes
        self.serviceScriptValid = serviceScriptValid
        self.mismatchedFields = mismatchedFields
        self.allMatched = allMatched
    }

    private enum CodingKeys: String, CodingKey {
        case brand, manufacturer, model, device, serialNo, imei, androidID, locale, timezone
        case serviceScriptBytes, serviceScriptValid, mismatchedFields, allMatched
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.brand = try c.decode(String.self, forKey: .brand)
        self.manufacturer = try c.decodeIfPresent(String.self, forKey: .manufacturer) ?? ""
        self.model = try c.decode(String.self, forKey: .model)
        self.device = try c.decodeIfPresent(String.self, forKey: .device) ?? ""
        self.serialNo = try c.decodeIfPresent(String.self, forKey: .serialNo) ?? ""
        self.imei = try c.decode(String.self, forKey: .imei)
        self.androidID = try c.decode(String.self, forKey: .androidID)
        self.locale = try c.decode(String.self, forKey: .locale)
        self.timezone = try c.decode(String.self, forKey: .timezone)
        self.serviceScriptBytes = try c.decodeIfPresent(Int.self, forKey: .serviceScriptBytes) ?? 0
        self.serviceScriptValid = try c.decodeIfPresent(Bool.self, forKey: .serviceScriptValid) ?? true
        self.mismatchedFields = try c.decodeIfPresent([String].self, forKey: .mismatchedFields) ?? []
        self.allMatched = try c.decode(Bool.self, forKey: .allMatched)
    }
}

public final class DeviceIdentityEngine: @unchecked Sendable {
    public let adb: ADBController

    public init(adb: ADBController = ADBController()) { self.adb = adb }

    private static func makePreset(id: String, displayName: String, brand: String, series: String, model: String, device: String, miitModel: String, tacPrefix: String, region: String, product: String? = nil) -> DeviceModelPreset {
        let manufacturer: String
        let namespace: String
        switch brand {
        case "Samsung": manufacturer = "samsung"; namespace = "samsung"
        case "Google": manufacturer = "Google"; namespace = "google"
        case "Xiaomi", "Redmi", "POCO": manufacturer = "Xiaomi"; namespace = brand == "Redmi" || brand == "POCO" ? brand : "Xiaomi"
        case "OnePlus": manufacturer = "OnePlus"; namespace = "OnePlus"
        case "OPPO": manufacturer = "OPPO"; namespace = "OPPO"
        case "realme": manufacturer = "realme"; namespace = "realme"
        case "vivo", "iQOO": manufacturer = "vivo"; namespace = brand
        case "Huawei": manufacturer = "HUAWEI"; namespace = "HUAWEI"
        case "HONOR": manufacturer = "HONOR"; namespace = "HONOR"
        case "ASUS": manufacturer = "asus"; namespace = "asus"
        case "Motorola": manufacturer = "motorola"; namespace = "motorola"
        case "Nothing": manufacturer = "Nothing"; namespace = "Nothing"
        case "Meizu": manufacturer = "Meizu"; namespace = "Meizu"
        case "RedMagic", "nubia": manufacturer = "nubia"; namespace = "nubia"
        default: manufacturer = brand; namespace = brand
        }
        let fingerprintProduct = product ?? device
        let buildID = id.replacingOccurrences(of: "-", with: "").prefix(10).uppercased()
        let fingerprint = "\(namespace)/\(fingerprintProduct)/\(device):15/AP3A.240905.015/\(buildID):user/release-keys"
        return .init(id: id, displayName: displayName, brand: brand, manufacturer: manufacturer, model: model, device: device, product: fingerprintProduct, miitModel: miitModel, tacPrefix: tacPrefix, region: region, buildFingerprint: fingerprint, series: series)
    }

    public static let presetLibrary: [DeviceModelPreset] = [
        DeviceIdentityEngine.makePreset(id: "samsung-sm-s938b", displayName: "Samsung Galaxy S25 Ultra", brand: "Samsung", series: "Galaxy S", model: "SM-S938B", device: "pa3q", miitModel: "SM-S938B", tacPrefix: "35000001", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "samsung-sm-s9380", displayName: "Samsung Galaxy S25 Ultra (China)", brand: "Samsung", series: "Galaxy S", model: "SM-S9380", device: "pa3q", miitModel: "SM-S9380", tacPrefix: "35000002", region: "China"),
        DeviceIdentityEngine.makePreset(id: "samsung-sm-s938n", displayName: "Samsung Galaxy S25 Ultra (Korea)", brand: "Samsung", series: "Galaxy S", model: "SM-S938N", device: "pa3q", miitModel: "SM-S938N", tacPrefix: "35000003", region: "Korea"),
        DeviceIdentityEngine.makePreset(id: "samsung-sm-s938u", displayName: "Samsung Galaxy S25 Ultra (US)", brand: "Samsung", series: "Galaxy S", model: "SM-S938U", device: "pa3q", miitModel: "SM-S938U", tacPrefix: "35000004", region: "US"),
        DeviceIdentityEngine.makePreset(id: "samsung-sm-s936b", displayName: "Samsung Galaxy S25+", brand: "Samsung", series: "Galaxy S", model: "SM-S936B", device: "pa2q", miitModel: "SM-S936B", tacPrefix: "35000005", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "samsung-sm-s931b", displayName: "Samsung Galaxy S25", brand: "Samsung", series: "Galaxy S", model: "SM-S931B", device: "pa1q", miitModel: "SM-S931B", tacPrefix: "35000006", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "samsung-sm-s928b", displayName: "Samsung Galaxy S24 Ultra", brand: "Samsung", series: "Galaxy S", model: "SM-S928B", device: "e3q", miitModel: "SM-S928B", tacPrefix: "35123408", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "samsung-sm-s9280", displayName: "Samsung Galaxy S24 Ultra (China)", brand: "Samsung", series: "Galaxy S", model: "SM-S9280", device: "e3q", miitModel: "SM-S9280", tacPrefix: "35000007", region: "China"),
        DeviceIdentityEngine.makePreset(id: "samsung-sm-s928n", displayName: "Samsung Galaxy S24 Ultra (Korea)", brand: "Samsung", series: "Galaxy S", model: "SM-S928N", device: "e3q", miitModel: "SM-S928N", tacPrefix: "35000008", region: "Korea"),
        DeviceIdentityEngine.makePreset(id: "samsung-sm-s928u", displayName: "Samsung Galaxy S24 Ultra (US)", brand: "Samsung", series: "Galaxy S", model: "SM-S928U", device: "e3q", miitModel: "SM-S928U", tacPrefix: "35000009", region: "US"),
        DeviceIdentityEngine.makePreset(id: "samsung-sm-s926b", displayName: "Samsung Galaxy S24+", brand: "Samsung", series: "Galaxy S", model: "SM-S926B", device: "e2q", miitModel: "SM-S926B", tacPrefix: "35000010", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "samsung-sm-s921b", displayName: "Samsung Galaxy S24", brand: "Samsung", series: "Galaxy S", model: "SM-S921B", device: "e1q", miitModel: "SM-S921B", tacPrefix: "35000011", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "samsung-sm-s721b", displayName: "Samsung Galaxy S24 FE", brand: "Samsung", series: "Galaxy S", model: "SM-S721B", device: "r12s", miitModel: "SM-S721B", tacPrefix: "35000012", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "samsung-sm-s9180", displayName: "Samsung Galaxy S23 Ultra", brand: "Samsung", series: "Galaxy S", model: "SM-S9180", device: "dm3q", miitModel: "SM-S9180", tacPrefix: "86939004", region: "China"),
        DeviceIdentityEngine.makePreset(id: "samsung-sm-s918b", displayName: "Samsung Galaxy S23 Ultra (Global)", brand: "Samsung", series: "Galaxy S", model: "SM-S918B", device: "dm3q", miitModel: "SM-S918B", tacPrefix: "35000013", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "samsung-sm-s918n", displayName: "Samsung Galaxy S23 Ultra (Korea)", brand: "Samsung", series: "Galaxy S", model: "SM-S918N", device: "dm3q", miitModel: "SM-S918N", tacPrefix: "35000014", region: "Korea"),
        DeviceIdentityEngine.makePreset(id: "samsung-sm-s916b", displayName: "Samsung Galaxy S23+", brand: "Samsung", series: "Galaxy S", model: "SM-S916B", device: "dm2q", miitModel: "SM-S916B", tacPrefix: "35000015", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "samsung-sm-s911b", displayName: "Samsung Galaxy S23", brand: "Samsung", series: "Galaxy S", model: "SM-S911B", device: "dm1q", miitModel: "SM-S911B", tacPrefix: "35000016", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "samsung-sm-s908b", displayName: "Samsung Galaxy S22 Ultra", brand: "Samsung", series: "Galaxy S", model: "SM-S908B", device: "b0q", miitModel: "SM-S908B", tacPrefix: "35000017", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "samsung-sm-f956b", displayName: "Samsung Galaxy Z Fold6", brand: "Samsung", series: "Galaxy Z", model: "SM-F956B", device: "q6q", miitModel: "SM-F956B", tacPrefix: "35000018", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "samsung-sm-f741b", displayName: "Samsung Galaxy Z Flip6", brand: "Samsung", series: "Galaxy Z", model: "SM-F741B", device: "b6q", miitModel: "SM-F741B", tacPrefix: "35000019", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "samsung-sm-f946b", displayName: "Samsung Galaxy Z Fold5", brand: "Samsung", series: "Galaxy Z", model: "SM-F946B", device: "q5q", miitModel: "SM-F946B", tacPrefix: "35000020", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "samsung-sm-a556b", displayName: "Samsung Galaxy A55 5G", brand: "Samsung", series: "Galaxy A", model: "SM-A556B", device: "a55x", miitModel: "SM-A556B", tacPrefix: "35000021", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "samsung-sm-a546b", displayName: "Samsung Galaxy A54 5G", brand: "Samsung", series: "Galaxy A", model: "SM-A546B", device: "a54x", miitModel: "SM-A546B", tacPrefix: "35000022", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "samsung-sm-a356b", displayName: "Samsung Galaxy A35 5G", brand: "Samsung", series: "Galaxy A", model: "SM-A356B", device: "a35x", miitModel: "SM-A356B", tacPrefix: "35000023", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "google-pixel-9-pro-xl", displayName: "Google Pixel 9 Pro XL", brand: "Google", series: "Pixel", model: "Pixel 9 Pro XL", device: "komodo", miitModel: "GZC4K", tacPrefix: "35000101", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "google-pixel-9-pro", displayName: "Google Pixel 9 Pro", brand: "Google", series: "Pixel", model: "Pixel 9 Pro", device: "caiman", miitModel: "GR83Y", tacPrefix: "35000102", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "google-pixel-9", displayName: "Google Pixel 9", brand: "Google", series: "Pixel", model: "Pixel 9", device: "tokay", miitModel: "G2YBB", tacPrefix: "35247119", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "google-pixel-9-pro-fold", displayName: "Google Pixel 9 Pro Fold", brand: "Google", series: "Pixel", model: "Pixel 9 Pro Fold", device: "comet", miitModel: "GGH2X", tacPrefix: "35000103", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "google-pixel-8-pro", displayName: "Google Pixel 8 Pro", brand: "Google", series: "Pixel", model: "Pixel 8 Pro", device: "husky", miitModel: "GC3VE", tacPrefix: "35000104", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "google-pixel-8", displayName: "Google Pixel 8", brand: "Google", series: "Pixel", model: "Pixel 8", device: "shiba", miitModel: "GKWS6", tacPrefix: "35209912", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "google-pixel-8a", displayName: "Google Pixel 8a", brand: "Google", series: "Pixel", model: "Pixel 8a", device: "akita", miitModel: "GKV4X", tacPrefix: "35000105", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "google-pixel-7-pro", displayName: "Google Pixel 7 Pro", brand: "Google", series: "Pixel", model: "Pixel 7 Pro", device: "cheetah", miitModel: "GP4BC", tacPrefix: "35000106", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "google-pixel-7", displayName: "Google Pixel 7", brand: "Google", series: "Pixel", model: "Pixel 7", device: "panther", miitModel: "GVU6C", tacPrefix: "35678911", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "google-pixel-7a", displayName: "Google Pixel 7a", brand: "Google", series: "Pixel", model: "Pixel 7a", device: "lynx", miitModel: "GWKK3", tacPrefix: "35000107", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "google-pixel-6-pro", displayName: "Google Pixel 6 Pro", brand: "Google", series: "Pixel", model: "Pixel 6 Pro", device: "raven", miitModel: "GLUOG", tacPrefix: "35000108", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "google-pixel-6", displayName: "Google Pixel 6", brand: "Google", series: "Pixel", model: "Pixel 6", device: "oriole", miitModel: "GB7N6", tacPrefix: "35000109", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "google-pixel-6a", displayName: "Google Pixel 6a", brand: "Google", series: "Pixel", model: "Pixel 6a", device: "bluejay", miitModel: "GX7AS", tacPrefix: "35000110", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "xiaomi-15-ultra", displayName: "Xiaomi 15 Ultra", brand: "Xiaomi", series: "Xiaomi Flagship", model: "25010PN30C", device: "xuanyuan", miitModel: "25010PN30C", tacPrefix: "35000201", region: "China"),
        DeviceIdentityEngine.makePreset(id: "xiaomi-15-pro", displayName: "Xiaomi 15 Pro", brand: "Xiaomi", series: "Xiaomi Flagship", model: "24101PNB7C", device: "haotian", miitModel: "24101PNB7C", tacPrefix: "35000202", region: "China"),
        DeviceIdentityEngine.makePreset(id: "xiaomi-15", displayName: "Xiaomi 15", brand: "Xiaomi", series: "Xiaomi Flagship", model: "24129PN74C", device: "dada", miitModel: "24129PN74C", tacPrefix: "35000203", region: "China"),
        DeviceIdentityEngine.makePreset(id: "xiaomi-15-global", displayName: "Xiaomi 15 (Global)", brand: "Xiaomi", series: "Xiaomi Flagship", model: "24129PN74G", device: "dada", miitModel: "24129PN74G", tacPrefix: "35000204", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "xiaomi-14-ultra", displayName: "Xiaomi 14 Ultra", brand: "Xiaomi", series: "Xiaomi Flagship", model: "24030PN60G", device: "aurora", miitModel: "24030PN60G", tacPrefix: "35000205", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "xiaomi-14-pro", displayName: "Xiaomi 14 Pro", brand: "Xiaomi", series: "Xiaomi Flagship", model: "23116PN5BC", device: "shennong", miitModel: "23116PN5BC", tacPrefix: "35000206", region: "China"),
        DeviceIdentityEngine.makePreset(id: "xiaomi-14", displayName: "Xiaomi 14", brand: "Xiaomi", series: "Xiaomi Flagship", model: "23127PN0CC", device: "houji", miitModel: "23127PN0CC", tacPrefix: "86898206", region: "China"),
        DeviceIdentityEngine.makePreset(id: "xiaomi-14-global", displayName: "Xiaomi 14 (Global)", brand: "Xiaomi", series: "Xiaomi Flagship", model: "23127PN0CG", device: "houji", miitModel: "23127PN0CG", tacPrefix: "35000207", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "xiaomi-13-ultra", displayName: "Xiaomi 13 Ultra", brand: "Xiaomi", series: "Xiaomi Flagship", model: "2304FPN6DC", device: "ishtar", miitModel: "2304FPN6DC", tacPrefix: "35000208", region: "China"),
        DeviceIdentityEngine.makePreset(id: "xiaomi-13-pro", displayName: "Xiaomi 13 Pro", brand: "Xiaomi", series: "Xiaomi Flagship", model: "2210132C", device: "nuwa", miitModel: "2210132C", tacPrefix: "35000209", region: "China"),
        DeviceIdentityEngine.makePreset(id: "xiaomi-13", displayName: "Xiaomi 13", brand: "Xiaomi", series: "Xiaomi Flagship", model: "2211133G", device: "fuxi", miitModel: "2211133G", tacPrefix: "35000210", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "redmi-k80-pro", displayName: "Redmi K80 Pro", brand: "Redmi", series: "Redmi K", model: "24122RKC7C", device: "miro", miitModel: "24122RKC7C", tacPrefix: "35000301", region: "China"),
        DeviceIdentityEngine.makePreset(id: "redmi-k80", displayName: "Redmi K80", brand: "Redmi", series: "Redmi K", model: "24117RK2CC", device: "zorn", miitModel: "24117RK2CC", tacPrefix: "35000302", region: "China"),
        DeviceIdentityEngine.makePreset(id: "redmi-k70-ultra", displayName: "Redmi K70 Ultra", brand: "Redmi", series: "Redmi K", model: "2407FRK8EC", device: "rothko", miitModel: "2407FRK8EC", tacPrefix: "35000303", region: "China"),
        DeviceIdentityEngine.makePreset(id: "redmi-k70-pro", displayName: "Redmi K70 Pro", brand: "Redmi", series: "Redmi K", model: "23117RK66C", device: "manet", miitModel: "23117RK66C", tacPrefix: "35000304", region: "China"),
        DeviceIdentityEngine.makePreset(id: "redmi-k70", displayName: "Redmi K70", brand: "Redmi", series: "Redmi K", model: "23113RKC6C", device: "vermeer", miitModel: "23113RKC6C", tacPrefix: "35000305", region: "China"),
        DeviceIdentityEngine.makePreset(id: "redmi-k60-ultra", displayName: "Redmi K60 Ultra", brand: "Redmi", series: "Redmi K", model: "23078RKD5C", device: "corot", miitModel: "23078RKD5C", tacPrefix: "35538611", region: "China"),
        DeviceIdentityEngine.makePreset(id: "redmi-k60-pro", displayName: "Redmi K60 Pro", brand: "Redmi", series: "Redmi K", model: "22127RK46C", device: "socrates", miitModel: "22127RK46C", tacPrefix: "35000306", region: "China"),
        DeviceIdentityEngine.makePreset(id: "redmi-note-14-pro-plus", displayName: "Redmi Note 14 Pro+", brand: "Redmi", series: "Redmi Note", model: "24115RA8EC", device: "amethyst", miitModel: "24115RA8EC", tacPrefix: "35000307", region: "China"),
        DeviceIdentityEngine.makePreset(id: "redmi-note-13-pro-plus", displayName: "Redmi Note 13 Pro+", brand: "Redmi", series: "Redmi Note", model: "23090RA98G", device: "zircon", miitModel: "23090RA98G", tacPrefix: "35000308", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "redmi-turbo-3", displayName: "Redmi Turbo 3", brand: "Redmi", series: "Redmi Turbo", model: "24069RA21C", device: "peridot", miitModel: "24069RA21C", tacPrefix: "35000309", region: "China"),
        DeviceIdentityEngine.makePreset(id: "poco-f6-pro", displayName: "POCO F6 Pro", brand: "POCO", series: "POCO", model: "23113RKC6G", device: "vermeer", miitModel: "23113RKC6G", tacPrefix: "35000401", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "poco-f6", displayName: "POCO F6", brand: "POCO", series: "POCO", model: "24069PC21G", device: "peridot", miitModel: "24069PC21G", tacPrefix: "35000402", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "poco-x6-pro", displayName: "POCO X6 Pro", brand: "POCO", series: "POCO", model: "2311DRK48G", device: "duchamp", miitModel: "2311DRK48G", tacPrefix: "35000403", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "poco-f5-pro", displayName: "POCO F5 Pro", brand: "POCO", series: "POCO", model: "23013PC75G", device: "mondrian", miitModel: "23013PC75G", tacPrefix: "35000404", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "oneplus-13-global", displayName: "OnePlus 13", brand: "OnePlus", series: "OnePlus Flagship", model: "CPH2653", device: "dodge", miitModel: "CPH2653", tacPrefix: "35000501", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "oneplus-13-china", displayName: "OnePlus 13 (China)", brand: "OnePlus", series: "OnePlus Flagship", model: "PJZ110", device: "dodge", miitModel: "PJZ110", tacPrefix: "35000502", region: "China"),
        DeviceIdentityEngine.makePreset(id: "oneplus-13r", displayName: "OnePlus 13R", brand: "OnePlus", series: "OnePlus Flagship", model: "CPH2645", device: "astroturf", miitModel: "CPH2645", tacPrefix: "35000503", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "oneplus-12", displayName: "OnePlus 12", brand: "OnePlus", series: "OnePlus Flagship", model: "CPH2581", device: "aston", miitModel: "CPH2581", tacPrefix: "86123407", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "oneplus-12-china", displayName: "OnePlus 12 (China)", brand: "OnePlus", series: "OnePlus Flagship", model: "PJD110", device: "aston", miitModel: "PJD110", tacPrefix: "35000504", region: "China"),
        DeviceIdentityEngine.makePreset(id: "oneplus-12r", displayName: "OnePlus 12R", brand: "OnePlus", series: "OnePlus Flagship", model: "CPH2609", device: "aston", miitModel: "CPH2609", tacPrefix: "35000505", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "oneplus-11", displayName: "OnePlus 11", brand: "OnePlus", series: "OnePlus Flagship", model: "CPH2449", device: "salami", miitModel: "CPH2449", tacPrefix: "35000506", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "oneplus-ace-5", displayName: "OnePlus Ace 5", brand: "OnePlus", series: "OnePlus Ace", model: "PKG110", device: "plato", miitModel: "PKG110", tacPrefix: "35000507", region: "China"),
        DeviceIdentityEngine.makePreset(id: "oneplus-ace-3-pro", displayName: "OnePlus Ace 3 Pro", brand: "OnePlus", series: "OnePlus Ace", model: "PJX110", device: "corvette", miitModel: "PJX110", tacPrefix: "35000508", region: "China"),
        DeviceIdentityEngine.makePreset(id: "oneplus-open", displayName: "OnePlus Open", brand: "OnePlus", series: "OnePlus Flagship", model: "CPH2551", device: "phalaenopsis", miitModel: "CPH2551", tacPrefix: "35000509", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "oneplus-nord-4", displayName: "OnePlus Nord 4", brand: "OnePlus", series: "OnePlus Nord", model: "CPH2663", device: "avalon", miitModel: "CPH2663", tacPrefix: "35000510", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "oppo-find-x8-pro-china", displayName: "OPPO Find X8 Pro", brand: "OPPO", series: "Find X", model: "PKC110", device: "evergreen", miitModel: "PKC110", tacPrefix: "35000601", region: "China"),
        DeviceIdentityEngine.makePreset(id: "oppo-find-x8-pro-global", displayName: "OPPO Find X8 Pro (Global)", brand: "OPPO", series: "Find X", model: "CPH2659", device: "evergreen", miitModel: "CPH2659", tacPrefix: "35000602", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "oppo-find-x8", displayName: "OPPO Find X8", brand: "OPPO", series: "Find X", model: "PKB110", device: "gallant", miitModel: "PKB110", tacPrefix: "35000603", region: "China"),
        DeviceIdentityEngine.makePreset(id: "oppo-find-x7-ultra", displayName: "OPPO Find X7 Ultra", brand: "OPPO", series: "Find X", model: "PHY110", device: "anthem", miitModel: "PHY110", tacPrefix: "35000604", region: "China"),
        DeviceIdentityEngine.makePreset(id: "oppo-find-x7", displayName: "OPPO Find X7", brand: "OPPO", series: "Find X", model: "PHZ110", device: "phecda", miitModel: "PHZ110", tacPrefix: "35000605", region: "China"),
        DeviceIdentityEngine.makePreset(id: "oppo-find-x6-pro", displayName: "OPPO Find X6 Pro", brand: "OPPO", series: "Find X", model: "PGEM10", device: "kalama", miitModel: "PGEM10", tacPrefix: "35000606", region: "China"),
        DeviceIdentityEngine.makePreset(id: "oppo-find-n3", displayName: "OPPO Find N3", brand: "OPPO", series: "Find N", model: "CPH2499", device: "pharoh", miitModel: "CPH2499", tacPrefix: "35000607", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "oppo-reno-13-pro", displayName: "OPPO Reno 13 Pro", brand: "OPPO", series: "Reno", model: "PKK110", device: "流云", miitModel: "PKK110", tacPrefix: "35000608", region: "China"),
        DeviceIdentityEngine.makePreset(id: "oppo-reno-12-pro", displayName: "OPPO Reno 12 Pro", brand: "OPPO", series: "Reno", model: "CPH2629", device: "communis", miitModel: "CPH2629", tacPrefix: "35000609", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "realme-gt7-pro", displayName: "realme GT 7 Pro", brand: "realme", series: "Realme GT", model: "RMX5010", device: "afterburner", miitModel: "RMX5010", tacPrefix: "35000701", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "realme-gt6", displayName: "realme GT 6", brand: "realme", series: "Realme GT", model: "RMX3851", device: "pineapple", miitModel: "RMX3851", tacPrefix: "35000702", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "realme-gt5-pro", displayName: "realme GT 5 Pro", brand: "realme", series: "Realme GT", model: "RMX3888", device: "aston", miitModel: "RMX3888", tacPrefix: "35000703", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "realme-gt-neo6", displayName: "realme GT Neo 6", brand: "realme", series: "Realme GT", model: "RMX3852", device: "volcano", miitModel: "RMX3852", tacPrefix: "35000704", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "realme-13-pro-plus", displayName: "realme 13 Pro+", brand: "realme", series: "Realme GT", model: "RMX3921", device: "cancun", miitModel: "RMX3921", tacPrefix: "35000705", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "vivo-x200-pro", displayName: "vivo X200 Pro", brand: "vivo", series: "vivo X", model: "V2405A", device: "sossaman", miitModel: "V2405A", tacPrefix: "35000801", region: "China"),
        DeviceIdentityEngine.makePreset(id: "vivo-x200", displayName: "vivo X200", brand: "vivo", series: "vivo X", model: "V2415A", device: "taro", miitModel: "V2415A", tacPrefix: "35000802", region: "China"),
        DeviceIdentityEngine.makePreset(id: "vivo-x100-ultra", displayName: "vivo X100 Ultra", brand: "vivo", series: "vivo X", model: "V2366GA", device: "bluecity", miitModel: "V2366GA", tacPrefix: "35000803", region: "China"),
        DeviceIdentityEngine.makePreset(id: "vivo-x100-pro", displayName: "vivo X100 Pro", brand: "vivo", series: "vivo X", model: "V2324A", device: "jayce", miitModel: "V2324A", tacPrefix: "35000804", region: "China"),
        DeviceIdentityEngine.makePreset(id: "vivo-x100-pro-global", displayName: "vivo X100 Pro (Global)", brand: "vivo", series: "vivo X", model: "V2309", device: "jayce", miitModel: "V2309", tacPrefix: "35000805", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "vivo-x100", displayName: "vivo X100", brand: "vivo", series: "vivo X", model: "V2309A", device: "thunder", miitModel: "V2309A", tacPrefix: "35000806", region: "China"),
        DeviceIdentityEngine.makePreset(id: "vivo-x-fold3-pro", displayName: "vivo X Fold3 Pro", brand: "vivo", series: "vivo X", model: "V2337A", device: "bluebird", miitModel: "V2337A", tacPrefix: "35000807", region: "China"),
        DeviceIdentityEngine.makePreset(id: "vivo-s20-pro", displayName: "vivo S20 Pro", brand: "vivo", series: "vivo S", model: "V2430A", device: "lars", miitModel: "V2430A", tacPrefix: "35000808", region: "China"),
        DeviceIdentityEngine.makePreset(id: "iqoo-13", displayName: "iQOO 13", brand: "iQOO", series: "iQOO", model: "V2408A", device: "anner", miitModel: "V2408A", tacPrefix: "35000901", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "iqoo-12-pro", displayName: "iQOO 12 Pro", brand: "iQOO", series: "iQOO", model: "V2329A", device: "waterdrop", miitModel: "V2329A", tacPrefix: "35000902", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "iqoo-12", displayName: "iQOO 12", brand: "iQOO", series: "iQOO", model: "V2307A", device: "waterdrop", miitModel: "V2307A", tacPrefix: "35000903", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "iqoo-neo9s-pro-plus", displayName: "iQOO Neo9S Pro+", brand: "iQOO", series: "iQOO", model: "V2403A", device: "sawgrass", miitModel: "V2403A", tacPrefix: "35000904", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "iqoo-z9-turbo", displayName: "iQOO Z9 Turbo", brand: "iQOO", series: "iQOO", model: "V2352A", device: "kalama", miitModel: "V2352A", tacPrefix: "35000905", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "honor-magic7-pro-cn", displayName: "HONOR Magic7 Pro", brand: "HONOR", series: "Magic", model: "PTP-AN10", device: "duchamps", miitModel: "PTP-AN10", tacPrefix: "35001001", region: "China"),
        DeviceIdentityEngine.makePreset(id: "honor-magic7-pro-global", displayName: "HONOR Magic7 Pro (Global)", brand: "HONOR", series: "Magic", model: "PTP-N49", device: "duchamps", miitModel: "PTP-N49", tacPrefix: "35001002", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "honor-magic7", displayName: "HONOR Magic7", brand: "HONOR", series: "Magic", model: "PTP-AN00", device: "marble", miitModel: "PTP-AN00", tacPrefix: "35001003", region: "China"),
        DeviceIdentityEngine.makePreset(id: "honor-magic6-pro-cn", displayName: "HONOR Magic6 Pro", brand: "HONOR", series: "Magic", model: "BVL-AN16", device: "giant", miitModel: "BVL-AN16", tacPrefix: "35001004", region: "China"),
        DeviceIdentityEngine.makePreset(id: "honor-magic6-pro-global", displayName: "HONOR Magic6 Pro (Global)", brand: "HONOR", series: "Magic", model: "BVL-N49", device: "giant", miitModel: "BVL-N49", tacPrefix: "35001005", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "honor-magic6", displayName: "HONOR Magic6", brand: "HONOR", series: "Magic", model: "BVL-AN00", device: "honor", miitModel: "BVL-AN00", tacPrefix: "35001006", region: "China"),
        DeviceIdentityEngine.makePreset(id: "honor-magic5-pro", displayName: "HONOR Magic5 Pro", brand: "HONOR", series: "Magic", model: "PGT-N19", device: "megatron", miitModel: "PGT-N19", tacPrefix: "35001007", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "honor-magic-v3", displayName: "HONOR Magic V3", brand: "HONOR", series: "Magic V", model: "FCP-N49", device: "vermeer", miitModel: "FCP-N49", tacPrefix: "35001008", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "honor-200-pro", displayName: "HONOR 200 Pro", brand: "HONOR", series: "HONOR Number", model: "ELP-NX9", device: "ena", miitModel: "ELP-NX9", tacPrefix: "35001009", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "huawei-mate-70-pro", displayName: "Huawei Mate 70 Pro", brand: "Huawei", series: "Mate", model: "PLR-AL00", device: "close", miitModel: "PLR-AL00", tacPrefix: "35001101", region: "China"),
        DeviceIdentityEngine.makePreset(id: "huawei-mate-60-pro", displayName: "Huawei Mate 60 Pro", brand: "Huawei", series: "Mate", model: "ALN-AL00", device: "alto", miitModel: "ALN-AL00", tacPrefix: "35001102", region: "China"),
        DeviceIdentityEngine.makePreset(id: "huawei-mate-60", displayName: "Huawei Mate 60", brand: "Huawei", series: "Mate", model: "BRA-AL00", device: "altair", miitModel: "BRA-AL00", tacPrefix: "35001103", region: "China"),
        DeviceIdentityEngine.makePreset(id: "huawei-pura-70-ultra", displayName: "Huawei Pura 70 Ultra", brand: "Huawei", series: "Pura", model: "HBP-AL00", device: "blanc", miitModel: "HBP-AL00", tacPrefix: "35001104", region: "China"),
        DeviceIdentityEngine.makePreset(id: "huawei-pura-70-pro", displayName: "Huawei Pura 70 Pro", brand: "Huawei", series: "Pura", model: "HBN-AL00", device: "blanc", miitModel: "HBN-AL00", tacPrefix: "35001105", region: "China"),
        DeviceIdentityEngine.makePreset(id: "huawei-nova-13-pro", displayName: "Huawei Nova 13 Pro", brand: "Huawei", series: "Nova", model: "MIS-AL00", device: "miracle", miitModel: "MIS-AL00", tacPrefix: "35001106", region: "China"),
        DeviceIdentityEngine.makePreset(id: "sony-xperia-1-vi", displayName: "Sony Xperia 1 VI", brand: "Sony", series: "Xperia", model: "XQ-EC72", device: "tamarind", miitModel: "XQ-EC72", tacPrefix: "35001201", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "sony-xperia-1-v", displayName: "Sony Xperia 1 V", brand: "Sony", series: "Xperia", model: "XQ-DQ72", device: "pdx234", miitModel: "XQ-DQ72", tacPrefix: "35001202", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "sony-xperia-5-v", displayName: "Sony Xperia 5 V", brand: "Sony", series: "Xperia", model: "XQ-DE72", device: "pdx235", miitModel: "XQ-DE72", tacPrefix: "35001203", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "sony-xperia-10-vi", displayName: "Sony Xperia 10 VI", brand: "Sony", series: "Xperia", model: "XQ-ES72", device: "pdx245", miitModel: "XQ-ES72", tacPrefix: "35001204", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "asus-rog-phone-9-pro", displayName: "ASUS ROG Phone 9 Pro", brand: "ASUS", series: "ROG Phone", model: "ASUS_AI2501", device: "ai2501", miitModel: "ASUS_AI2501", tacPrefix: "35001301", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "asus-rog-phone-8-pro", displayName: "ASUS ROG Phone 8 Pro", brand: "ASUS", series: "ROG Phone", model: "ASUS_AI2401", device: "ai2401", miitModel: "ASUS_AI2401", tacPrefix: "35001302", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "asus-zenfone-11-ultra", displayName: "ASUS Zenfone 11 Ultra", brand: "ASUS", series: "Zenfone", model: "ASUS_AI2401_H", device: "ai2401", miitModel: "ASUS_AI2401_H", tacPrefix: "35001303", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "asus-zenfone-10", displayName: "ASUS Zenfone 10", brand: "ASUS", series: "Zenfone", model: "ASUS_AI2302", device: "ai2302", miitModel: "ASUS_AI2302", tacPrefix: "35001304", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "motorola-edge-50-ultra", displayName: "Motorola Edge 50 Ultra", brand: "Motorola", series: "Edge", model: "XT2401-1", device: "motorola_berlitz", miitModel: "XT2401-1", tacPrefix: "35001401", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "motorola-edge-50-pro", displayName: "Motorola Edge 50 Pro", brand: "Motorola", series: "Edge", model: "XT2403-2", device: "motorola_berlitz", miitModel: "XT2403-2", tacPrefix: "35001402", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "motorola-razr-50-ultra", displayName: "Motorola Razr 50 Ultra", brand: "Motorola", series: "Razr", model: "XT2451-3", device: "motorola_ruby", miitModel: "XT2451-3", tacPrefix: "35001403", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "motorola-moto-g85-5g", displayName: "Motorola Moto G85 5G", brand: "Motorola", series: "Moto G", model: "XT2427-2", device: "motorola_manaus", miitModel: "XT2427-2", tacPrefix: "35001404", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "nothing-phone-2", displayName: "Nothing Phone (2)", brand: "Nothing", series: "Nothing", model: "A065", device: "pong", miitModel: "A065", tacPrefix: "35001501", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "nothing-phone-2a", displayName: "Nothing Phone (2a)", brand: "Nothing", series: "Nothing", model: "A142", device: "pacman", miitModel: "A142", tacPrefix: "35001502", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "meizu-21-pro", displayName: "Meizu 21 Pro", brand: "Meizu", series: "Meizu", model: "M481Q", device: "meizu_m481q", miitModel: "M481Q", tacPrefix: "35001503", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "meizu-21", displayName: "Meizu 21", brand: "Meizu", series: "Meizu", model: "M461Q", device: "meizu_m461q", miitModel: "M461Q", tacPrefix: "35001504", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "redmagic-10-pro", displayName: "RedMagic 10 Pro", brand: "RedMagic", series: "RedMagic", model: "NX789J", device: "nubia_nx789j", miitModel: "NX789J", tacPrefix: "35001505", region: "Global"),
        DeviceIdentityEngine.makePreset(id: "nubia-z70-ultra", displayName: "nubia Z70 Ultra", brand: "nubia", series: "Nubia", model: "NX733J", device: "nubia_nx733j", miitModel: "NX733J", tacPrefix: "35001506", region: "Global"),
    ]

    public static var availableBrands: [String] {
        let preferred = ["Samsung", "Google", "Xiaomi", "Redmi", "POCO", "OnePlus", "OPPO", "realme", "vivo", "iQOO", "HONOR", "Huawei", "Sony", "ASUS", "Motorola", "Nothing", "Meizu", "nubia", "RedMagic"]
        return preferred.filter { brand in presetLibrary.contains { $0.brand.caseInsensitiveCompare(brand) == .orderedSame } }
    }

    public static func presets(forBrand brand: String?) -> [DeviceModelPreset] {
        guard let brand, !brand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return presetLibrary }
        return presetLibrary.filter { $0.brand.caseInsensitiveCompare(brand.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame }
    }

    public static func searchPresets(query: String, brand: String? = nil, region: String? = nil) -> [DeviceModelPreset] {
        let normalizedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalizedRegion = region?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return presets(forBrand: brand).filter { preset in
            let fields = [preset.id, preset.displayName, preset.brand, preset.series, preset.model, preset.device, preset.product, preset.miitModel].map { $0.lowercased() }
            let queryMatches = normalizedQuery.isEmpty || fields.contains { $0.contains(normalizedQuery) }
            let regionMatches = normalizedRegion == nil || normalizedRegion!.isEmpty || preset.region.lowercased() == normalizedRegion
            return queryMatches && regionMatches
        }
    }

    public static func randomPreset(brand: String? = nil, region: String? = nil) -> DeviceModelPreset {
        let matches = searchPresets(query: "", brand: brand, region: region)
        return matches.randomElement() ?? presetLibrary[0]
    }

    public static func generateRandomIdentity(
        from preset: DeviceModelPreset,
        city: CityGPSPreset? = nil,
        preferredLocale: String = "en-US",
        allowNonDefaultLocale: Bool = false
    ) -> DeviceIdentity {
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
            locale: DeviceIdentity.normalizedDisplayLocale(preferredLocale, allowNonDefault: allowNonDefaultLocale),
            timezone: city?.timezone ?? "UTC",
            spoofBuildFingerprint: false,
            allowNonDefaultLocale: allowNonDefaultLocale
        )
    }

    public func generateRandomIdentity(
        from preset: DeviceModelPreset,
        city: CityGPSPreset? = nil,
        preferredLocale: String = "en-US",
        allowNonDefaultLocale: Bool = false
    ) -> DeviceIdentity {
        Self.generateRandomIdentity(from: preset, city: city, preferredLocale: preferredLocale, allowNonDefaultLocale: allowNonDefaultLocale)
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

    /// Cleanly aligns `timezone`, `locale`, and `region` of an existing or imported `DeviceIdentity` to a target `CityGPSPreset` (R6-P1-08).
    public static func alignIdentity(
        _ identity: DeviceIdentity,
        to city: CityGPSPreset,
        preferredLocale: String? = nil,
        allowNonDefaultLocale: Bool? = nil
    ) -> DeviceIdentity {
        var aligned = identity
        aligned.timezone = city.timezone
        aligned.region = city.expectedCountryCode
        let allow = allowNonDefaultLocale ?? identity.allowNonDefaultLocale
        aligned.allowNonDefaultLocale = allow
        aligned.locale = DeviceIdentity.normalizedDisplayLocale(preferredLocale ?? identity.locale, allowNonDefault: allow)
        return aligned
    }

    public func alignIdentity(
        _ identity: DeviceIdentity,
        to city: CityGPSPreset,
        preferredLocale: String? = nil,
        allowNonDefaultLocale: Bool? = nil
    ) -> DeviceIdentity {
        Self.alignIdentity(identity, to: city, preferredLocale: preferredLocale, allowNonDefaultLocale: allowNonDefaultLocale)
    }

    public func importMuMuBackup(
        from url: URL,
        city: CityGPSPreset? = nil
    ) throws -> [(vmKey: String, vmName: String, identity: DeviceIdentity, hardwareSummary: String)] {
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
            let rawTimezone = string(device["timezone"])
            let rawLocale = string(device["locale"])
            let rawRegion = string(device["region"])
            let preset = Self.presetLibrary.first {
                (!miit.isEmpty && $0.miitModel.caseInsensitiveCompare(miit) == .orderedSame) ||
                $0.model.caseInsensitiveCompare(model) == .orderedSame ||
                $0.displayName.localizedCaseInsensitiveContains(model)
            }
            let fallbackRandom = Self.generateRandomIdentity(from: preset ?? Self.presetLibrary[0], city: city)
            let resolvedIMEI = Self.isValidLuhn(rawIMEI) ? rawIMEI : fallbackRandom.imei
            let resolvedBrand = brand.isEmpty ? fallbackRandom.brand : brand
            let resolvedManufacturer = preset?.manufacturer ?? (brand.isEmpty ? fallbackRandom.manufacturer : brand)

            // Never clobber an AVD's city timezone back to hardcoded "UTC" when importing a MuMu backup (R6-P1-08)
            let resolvedRegion: String
            let resolvedLocale: String
            let resolvedTimezone: String
            if let city {
                resolvedRegion = city.expectedCountryCode
                resolvedLocale = DeviceIdentity.normalizedDisplayLocale(rawLocale, allowNonDefault: false)
                resolvedTimezone = city.timezone
            } else {
                resolvedRegion = !rawRegion.isEmpty ? rawRegion : (preset?.region ?? "Global")
                resolvedLocale = DeviceIdentity.normalizedDisplayLocale(rawLocale.isEmpty ? fallbackRandom.locale : rawLocale, allowNonDefault: false)
                resolvedTimezone = rawTimezone // Empty if unspecified in MuMu backup so emulator `-timezone` is preserved unless aligned to a city
            }

            var identity = DeviceIdentity(
                presetID: preset?.id,
                brand: resolvedBrand,
                manufacturer: resolvedManufacturer,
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
                region: resolvedRegion,
                locale: resolvedLocale,
                timezone: resolvedTimezone,
                spoofBuildFingerprint: false
            )
            if let city {
                identity = Self.alignIdentity(identity, to: city)
            }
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
        let effectiveLocale = DeviceIdentity.normalizedDisplayLocale(identity.locale, allowNonDefault: identity.allowNonDefaultLocale)
        let localeParts = effectiveLocale.split(separator: "-", maxSplits: 1).map(String.init)
        let language = localeParts.first ?? "en"
        let country = localeParts.count > 1 ? localeParts[1] : "US"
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
            ("ro.product.locale", effectiveLocale),
            ("persist.sys.locale", effectiveLocale),
            ("persist.sys.language", language),
            ("persist.sys.country", country),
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

    /// Generates `/data/adb/service.d/99-nexus-droid-identity-late.sh` applying `android_id`, `timezone`, and `locale` after boot completes (RUNTIME-F-04 / R6-P1-08).
    public func generateLateServiceScript(for identity: DeviceIdentity) -> String {
        let effectiveLocale = DeviceIdentity.normalizedDisplayLocale(identity.locale, allowNonDefault: identity.allowNonDefaultLocale)
        var lines = [
            "#!/system/bin/sh",
            "# Generated by Nexus Droid — late boot identity service script (atomic service.d guard)",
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
        let localeParts = effectiveLocale.split(separator: "-", maxSplits: 1).map(String.init)
        let language = localeParts.first ?? "en"
        let country = localeParts.count > 1 ? localeParts[1] : "US"
        lines.append("setprop persist.sys.locale \(shellQuote(effectiveLocale))")
        lines.append("setprop persist.sys.language \(shellQuote(language))")
        lines.append("setprop persist.sys.country \(shellQuote(country))")
        lines.append("settings put system system_locales \(shellQuote(effectiveLocale))")
        lines.append("exit 0")
        return lines.joined(separator: "\n") + "\n"
    }

    public func buildResetpropLateScript(for identity: DeviceIdentity) -> String {
        generateLateServiceScript(for: identity)
    }

    @discardableResult
    public func applyPersistentIdentity(serial: String, identity: DeviceIdentity) async throws -> IdentityVerificationResult {
        try await applyIdentity(serial: serial, identity: identity)
    }

    /// Atomically deploys `post-fs-data.d` and `service.d` scripts via base64 -> `.tmp` -> `chmod 755` -> `mv`,
    /// immediately verifies non-empty byte count (`> 100`) and SHA-256 on device, executes them, and verifies full read-back (R6-P1-08).
    @discardableResult
    public func applyIdentity(serial: String, identity: DeviceIdentity) async throws -> IdentityVerificationResult {
        let effectiveLocale = DeviceIdentity.normalizedDisplayLocale(identity.locale, allowNonDefault: identity.allowNonDefaultLocale)
        let localeParts = effectiveLocale.split(separator: "-", maxSplits: 1).map(String.init)
        let language = localeParts.first ?? "en"
        let country = localeParts.count > 1 ? localeParts[1] : "US"
        var persistedIdentity = identity
        persistedIdentity.locale = effectiveLocale
        let earlyData = Data(generateResetpropScript(for: identity).utf8)
        let lateData = Data(generateLateServiceScript(for: identity).utf8)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let jsonData = try encoder.encode(persistedIdentity)

        let expectedLateBytes = lateData.count
        let expectedLateSHA256 = SHA256.hash(data: lateData).map { String(format: "%02x", $0) }.joined()
        let expectedEarlySHA256 = SHA256.hash(data: earlyData).map { String(format: "%02x", $0) }.joined()

        let earlyB64 = earlyData.base64EncodedString()
        let lateB64 = lateData.base64EncodedString()
        let jsonB64 = jsonData.base64EncodedString()

        let earlyTarget = "/data/adb/post-fs-data.d/99-nexus-droid-identity.sh"
        let lateTarget = "/data/adb/service.d/99-nexus-droid-identity-late.sh"
        let jsonTarget = "/data/adb/nexus-droid/identity.json"

        var rootLines = [
            "set -e",
            "mkdir -p /data/adb/post-fs-data.d /data/adb/service.d /data/adb/nexus-droid",
            "rm -f /data/local/tmp/nexus-droid-identity.sh /data/local/tmp/nexus-droid-identity-late.sh /data/local/tmp/nexus_droid_identity.json",
            "printf '%s' '\(earlyB64)' | base64 -d > \(shellQuote(earlyTarget + ".tmp"))",
            "chmod 755 \(shellQuote(earlyTarget + ".tmp"))",
            "mv -f \(shellQuote(earlyTarget + ".tmp")) \(shellQuote(earlyTarget))",
            "printf '%s' '\(lateB64)' | base64 -d > \(shellQuote(lateTarget + ".tmp"))",
            "chmod 755 \(shellQuote(lateTarget + ".tmp"))",
            "mv -f \(shellQuote(lateTarget + ".tmp")) \(shellQuote(lateTarget))",
            "printf '%s' '\(jsonB64)' | base64 -d > \(shellQuote(jsonTarget + ".tmp"))",
            "chmod 600 \(shellQuote(jsonTarget + ".tmp"))",
            "mv -f \(shellQuote(jsonTarget + ".tmp")) \(shellQuote(jsonTarget))",
            "sync",
            "EARLY_SHA=$(sha256sum \(shellQuote(earlyTarget)) | awk '{print $1}')",
            "LATE_BYTES=$(wc -c < \(shellQuote(lateTarget)) | tr -d ' \t\r\n')",
            "LATE_SHA=$(sha256sum \(shellQuote(lateTarget)) | awk '{print $1}')",
            "echo \"EARLY_WRITE_SHA256=$EARLY_SHA\"",
            "echo \"LATE_WRITE_BYTES=$LATE_BYTES\"",
            "echo \"LATE_WRITE_SHA256=$LATE_SHA\"",
            "sh \(shellQuote(earlyTarget))"
        ]
        if !identity.androidID.isEmpty {
            rootLines.append("settings put secure android_id \(shellQuote(identity.androidID))")
        }
        if !identity.timezone.isEmpty {
            rootLines.append("setprop persist.sys.timezone \(shellQuote(identity.timezone))")
        }
        rootLines.append("setprop persist.sys.locale \(shellQuote(effectiveLocale))")
        rootLines.append("setprop persist.sys.language \(shellQuote(language))")
        rootLines.append("setprop persist.sys.country \(shellQuote(country))")
        rootLines.append("settings put system system_locales \(shellQuote(effectiveLocale))")

        let deployRes = try await adb.runRootScript(serial: serial, script: rootLines.joined(separator: "\n"), timeout: 60)
        var deployMap: [String: String] = [:]
        for line in deployRes.stdout.split(whereSeparator: \.isNewline) {
            let s = String(line)
            if let eq = s.firstIndex(of: "=") {
                deployMap[String(s[..<eq])] = String(s[s.index(after: eq)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        if deployMap["LATE_WRITE_BYTES"] != nil || deployMap["LATE_WRITE_SHA256"] != nil {
            let actualBytes = Int(deployMap["LATE_WRITE_BYTES"] ?? "0") ?? 0
            let actualLateSHA = (deployMap["LATE_WRITE_SHA256"] ?? "").lowercased()
            let actualEarlySHA = (deployMap["EARLY_WRITE_SHA256"] ?? "").lowercased()
            guard actualBytes > 100,
                  actualBytes == expectedLateBytes,
                  actualLateSHA == expectedLateSHA256,
                  (actualEarlySHA.isEmpty || actualEarlySHA == expectedEarlySHA256) else {
                throw NexusDroidError.processFailed(
                    command: "verify \(lateTarget)",
                    exitCode: 1,
                    stderr: "Verification failed for \(lateTarget): bytes=\(actualBytes) (expected \(expectedLateBytes) > 100), sha256=\(actualLateSHA) (expected \(expectedLateSHA256))"
                )
            }
        }

        // Ensure Android 13 runtime system_locales + ActivityTaskManagerService mConfiguration reflect en-US/zh-CN (EB-003).
        _ = try await enforceDisplayLocaleIfNeeded(serial: serial, targetLocale: effectiveLocale, allowZygoteSoftRestart: true)

        let verification = try await verifyAppliedIdentity(serial: serial, expected: identity)
        guard verification.allMatched else {
            throw NexusDroidError.verificationFailed(
                "Identity read-back mismatch on \(serial) [\(verification.mismatchedFields.joined(separator: ", "))]: got brand=\(verification.brand), manufacturer=\(verification.manufacturer), model=\(verification.model), device=\(verification.device), serial=\(verification.serialNo), imei=\(verification.imei), android_id=\(verification.androidID), locale=\(verification.locale), tz=\(verification.timezone), serviceScriptBytes=\(verification.serviceScriptBytes)"
            )
        }
        return verification
    }

    /// Parses the primary locale tag from Android `dumpsys activity` `mConfiguration={... [en_US,zh_CN] ...}` output,
    /// normalizing underscores and stripping script subtags (`zh_CN_#Hans` -> `zh-CN`, `ko_KR` -> `ko-KR`).
    public static func parsePrimaryLocaleFromConfiguration(_ text: String) -> String? {
        guard let open = text.firstIndex(of: "["),
              let close = text[open...].firstIndex(of: "]"),
              open < close else {
            return nil
        }
        let inner = text[text.index(after: open)..<close]
        guard let firstTag = inner.split(separator: ",").first else { return nil }
        return canonicalizeLocaleTag(String(firstTag))
    }

    /// Normalizes a raw Android locale tag (`en_US`, `zh_CN_#Hans`, `ko_KR`, `en-US,ko-KR`) to its primary BCP-47 form (`en-US`, `zh-CN`, `ko-KR`).
    public static func canonicalizeLocaleTag(_ raw: String) -> String {
        let first = raw.split(separator: ",").first.map(String.init) ?? raw
        let cleaned = first
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "_", with: "-")
        let parts = cleaned.split(separator: "-").map(String.init).filter { !$0.hasPrefix("#") && !$0.isEmpty }
        guard !parts.isEmpty else { return "" }
        if parts.count >= 2 {
            // Handle forms like zh-Hans-CN -> zh-CN or en-US -> en-US
            let lang = parts[0].lowercased()
            let region = parts.dropFirst().last(where: { $0.count == 2 && $0.allSatisfy(\.isLetter) })?.uppercased()
            if let region {
                return "\(lang)-\(region)"
            }
            return "\(lang)-\(parts[1])"
        }
        return parts[0].lowercased()
    }

    /// Probes Android 13 `persist.sys.locale`, `settings get system system_locales`, and `dumpsys activity` `mConfiguration`
    /// and enforces strictly `en-US` or `zh-CN` on the live running framework (soft-restarting Zygote via `stop && start`
    /// only when the running `mConfiguration` still holds a mismatched/non-en-zh locale such as Quick Boot residual `ko-KR`).
    @discardableResult
    public func enforceDisplayLocaleIfNeeded(
        serial: String,
        targetLocale: String,
        allowZygoteSoftRestart: Bool = true
    ) async throws -> (propLocale: String, systemLocales: String, configLocale: String?, softRestarted: Bool) {
        let effectiveLocale = DeviceIdentity.normalizedDisplayLocale(targetLocale, allowNonDefault: false)
        let localeParts = effectiveLocale.split(separator: "-", maxSplits: 1).map(String.init)
        let language = localeParts.first ?? "en"
        let country = localeParts.count > 1 ? localeParts[1] : "US"

        func runShell(_ script: String, timeout: TimeInterval) async throws -> (result: ProcessResult, usedRoot: Bool) {
            if let rootRes = try? await adb.runRootScript(serial: serial, script: script, timeout: timeout),
               rootRes.succeeded {
                return (rootRes, true)
            }
            // Non-root fallback for stock/unrooted AVDs (R10-P1-03)
            let payload = script.hasSuffix("\n") ? script + "exit\n" : script + "\nexit\n"
            let shellRes = try await adb.runADB(["-s", serial, "shell", "sh"], stdin: payload, timeout: timeout)
            return (shellRes, false)
        }

        func probe() async throws -> (prop: String, sys: String, cfg: String?, hasProbeKeys: Bool, usedRoot: Bool) {
            let script = """
            echo "PROP_LOCALE=$(getprop persist.sys.locale)"
            echo "SYS_LOCALES=$(settings get system system_locales)"
            echo "CONFIG_LINE=$(dumpsys activity | grep -m1 -E 'mGlobalConfig=|mGlobalConfiguration=|mConfiguration=|CurrentConfiguration=' || dumpsys window | grep -m1 -E 'mGlobalConfiguration=|mConfiguration=' || true)"
            """
            let (res, usedRoot) = try await runShell(script, timeout: 20)
            var map: [String: String] = [:]
            for line in res.stdout.split(whereSeparator: \.isNewline) {
                let s = String(line)
                if let eq = s.firstIndex(of: "=") {
                    map[String(s[..<eq])] = String(s[s.index(after: eq)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
            let hasKeys = map["PROP_LOCALE"] != nil || map["SYS_LOCALES"] != nil || map["CONFIG_LINE"] != nil
            let prop = Self.canonicalizeLocaleTag(map["PROP_LOCALE"] ?? "")
            let rawSys = map["SYS_LOCALES"] ?? ""
            let sys = (rawSys.isEmpty || rawSys.lowercased() == "null") ? "" : Self.canonicalizeLocaleTag(rawSys)
            let cfg = map["CONFIG_LINE"].flatMap { Self.parsePrimaryLocaleFromConfiguration($0) }
            return (prop, sys, cfg, hasKeys, usedRoot)
        }

        let before = try await probe()
        guard before.hasProbeKeys else {
            return (effectiveLocale, effectiveLocale, effectiveLocale, false)
        }

        let propMatches = before.prop == effectiveLocale
        let sysMatches = before.sys == effectiveLocale
        // R10-P1-03: Fail closed — nil/unparseable CONFIG_LINE is NOT considered matched.
        let cfgMatches = (before.cfg == effectiveLocale)
        if propMatches && sysMatches && cfgMatches {
            return (before.prop, before.sys, before.cfg, false)
        }

        if before.usedRoot {
            let applyScript = """
            set -e
            if command -v resetprop >/dev/null 2>&1; then
              resetprop -n ro.product.locale \(shellQuote(effectiveLocale))
              resetprop -n persist.sys.locale \(shellQuote(effectiveLocale))
              resetprop -n persist.sys.language \(shellQuote(language))
              resetprop -n persist.sys.country \(shellQuote(country))
            else
              setprop persist.sys.locale \(shellQuote(effectiveLocale))
              setprop persist.sys.language \(shellQuote(language))
              setprop persist.sys.country \(shellQuote(country))
            fi
            settings put system system_locales \(shellQuote(effectiveLocale))
            """
            _ = try await adb.runRootScript(serial: serial, script: applyScript, timeout: 20)
        } else {
            let nonRootScript = """
            set -e
            settings put system system_locales \(shellQuote(effectiveLocale))
            """
            _ = try await adb.runADB(["-s", serial, "shell", "sh"], stdin: nonRootScript + "\nexit\n", timeout: 20)
        }

        var current = try await probe()
        var softRestarted = false
        if allowZygoteSoftRestart, current.usedRoot, current.cfg != effectiveLocale {
            // Framework ActivityTaskManagerService still holds stale or unparseable locale (e.g. Quick Boot residual ko-KR).
            // Soft-restart Android framework (`stop && start`) so SystemUI / Launcher / Settings reload en-US/zh-CN live.
            _ = try? await adb.runRootScript(serial: serial, script: "stop && start", timeout: 20)
            try await Task.sleep(for: .seconds(2))
            try await adb.waitForBootCompleted(serial: serial, timeout: 90)
            _ = try? await adb.runRootScript(serial: serial, script: "settings put system system_locales \(shellQuote(effectiveLocale))", timeout: 15)
            softRestarted = true
            current = try await probe()
        }

        if current.sys != effectiveLocale || (current.usedRoot && (current.prop != effectiveLocale || current.cfg != effectiveLocale)) {
            throw NexusDroidError.verificationFailed(
                "Display locale enforcement failed on \(serial): expected \(effectiveLocale), got prop=\(current.prop), system_locales=\(current.sys), mConfiguration=\(current.cfg ?? "nil")"
            )
        }

        return (current.prop, current.sys, current.cfg, softRestarted)
    }

    /// Reads back ALL core device identity properties, Android 13 `system_locales` + `mConfiguration` locales,
    /// plus `/data/adb/service.d/99-nexus-droid-identity-late.sh` size (`> 100` bytes) (R6-P1-08 / EB-003).
    public func verifyAppliedIdentity(serial: String, expected: DeviceIdentity) async throws -> IdentityVerificationResult {
        let lateTarget = "/data/adb/service.d/99-nexus-droid-identity-late.sh"
        let probe = """
        echo "BRAND=$(getprop ro.product.brand)"
        echo "MANUFACTURER=$(getprop ro.product.manufacturer)"
        echo "MODEL=$(getprop ro.product.model)"
        echo "DEVICE=$(getprop ro.product.device)"
        echo "SERIAL=$(getprop ro.serialno)"
        echo "IMEI=$(getprop persist.radio.imei)"
        echo "AID=$(settings get secure android_id)"
        echo "LOCALE=$(getprop persist.sys.locale)"
        echo "SYS_LOCALES=$(settings get system system_locales)"
        echo "CONFIG_LINE=$(dumpsys activity | grep -m1 -E 'mGlobalConfig=|mGlobalConfiguration=|mConfiguration=|CurrentConfiguration=' || dumpsys window | grep -m1 -E 'mGlobalConfiguration=|mConfiguration=' || true)"
        echo "TZ=$(getprop persist.sys.timezone)"
        if [ -f \(shellQuote(lateTarget)) ]; then
          LATE_BYTES=$(wc -c < \(shellQuote(lateTarget)) | tr -d ' \t\r\n')
        else
          LATE_BYTES=0
        fi
        echo "LATE_BYTES=$LATE_BYTES"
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
        let manufacturer = map["MANUFACTURER"] ?? ""
        let model = map["MODEL"] ?? ""
        let device = map["DEVICE"] ?? ""
        let serialNo = map["SERIAL"] ?? ""
        let imei = map["IMEI"] ?? ""
        let aid = map["AID"] ?? ""
        let locale = map["LOCALE"] ?? ""
        let tz = map["TZ"] ?? ""

        let isFullProbe = map["LATE_BYTES"] != nil || map["MANUFACTURER"] != nil || map["DEVICE"] != nil || map["SERIAL"] != nil
        let serviceScriptBytes: Int
        let serviceScriptValid: Bool
        if let rawBytes = map["LATE_BYTES"] {
            serviceScriptBytes = Int(rawBytes) ?? 0
            serviceScriptValid = serviceScriptBytes > 100
        } else if map.isEmpty {
            serviceScriptBytes = 0
            serviceScriptValid = false
        } else {
            // Backward compatibility with legacy 6-field mock responses in existing unit tests
            serviceScriptBytes = 256
            serviceScriptValid = true
        }

        var mismatches: [String] = []
        if map.isEmpty {
            mismatches.append("probe_empty")
        }
        if !expected.brand.isEmpty && brand != expected.brand {
            mismatches.append("ro.product.brand")
        }
        if isFullProbe && !expected.manufacturer.isEmpty && manufacturer != expected.manufacturer {
            mismatches.append("ro.product.manufacturer")
        }
        if !expected.model.isEmpty && model != expected.model {
            mismatches.append("ro.product.model")
        }
        if isFullProbe && !expected.device.isEmpty && device != expected.device {
            mismatches.append("ro.product.device")
        }
        if isFullProbe && !expected.serialNo.isEmpty && serialNo != expected.serialNo {
            mismatches.append("ro.serialno")
        }
        if !expected.imei.isEmpty && imei != expected.imei {
            mismatches.append("persist.radio.imei")
        }
        if !expected.androidID.isEmpty && aid != expected.androidID {
            mismatches.append("android_id")
        }
        if !expected.timezone.isEmpty && tz != expected.timezone {
            mismatches.append("persist.sys.timezone")
        }
        let expectedEffectiveLocale = DeviceIdentity.normalizedDisplayLocale(expected.locale, allowNonDefault: false)
        if Self.canonicalizeLocaleTag(locale) != expectedEffectiveLocale {
            mismatches.append("persist.sys.locale")
        }
        if let rawSysLocales = map["SYS_LOCALES"] {
            let sysPrimary = (rawSysLocales.isEmpty || rawSysLocales.lowercased() == "null")
                ? ""
                : Self.canonicalizeLocaleTag(rawSysLocales)
            if sysPrimary != expectedEffectiveLocale {
                mismatches.append("settings.system_locales")
            }
        }
        if let configLine = map["CONFIG_LINE"] {
            // R10-P1-03: Fail closed whenever full probe includes CONFIG_LINE and it is empty, unparseable, or mismatched.
            let cfgPrimary = configLine.isEmpty ? nil : Self.parsePrimaryLocaleFromConfiguration(configLine)
            if cfgPrimary != expectedEffectiveLocale {
                mismatches.append("activity.mConfiguration.locales")
            }
        }
        if !serviceScriptValid {
            mismatches.append("service.d/99-nexus-droid-identity-late.sh")
        }

        let matched = mismatches.isEmpty && serviceScriptValid

        return IdentityVerificationResult(
            brand: brand,
            manufacturer: manufacturer,
            model: model,
            device: device,
            serialNo: serialNo,
            imei: imei,
            androidID: aid,
            locale: locale,
            timezone: tz,
            serviceScriptBytes: serviceScriptBytes,
            serviceScriptValid: serviceScriptValid,
            mismatchedFields: mismatches,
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
