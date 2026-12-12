import Foundation
import SQLite3
import Security

public enum ProxyCredentialKeychain {
    public static let service = "dev.nexus.droid.manual-proxy"

    public static func save(password: String, avdName: String) throws {
        let account = avdName as CFString
        let serviceValue = service as CFString
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: serviceValue,
            kSecAttrAccount: account
        ]
        SecItemDelete(query as CFDictionary)
        var item = query
        item[kSecValueData] = Data(password.utf8)
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw NexusDroidError.invalidConfig("Unable to store manual proxy credential in Keychain (status " + String(status) + ")")
        }
    }

    public static func load(avdName: String) throws -> String? {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service as CFString,
            kSecAttrAccount: avdName as CFString,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else {
            throw NexusDroidError.invalidConfig("Unable to read manual proxy credential from Keychain (status " + String(status) + ")")
        }
        guard let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public static func delete(avdName: String) throws {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service as CFString,
            kSecAttrAccount: avdName as CFString
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw NexusDroidError.invalidConfig("Unable to delete manual proxy credential from Keychain (status " + String(status) + ")")
        }
    }
}

public final class ClashNetworkEngine: @unchecked Sendable {
    public let paths: SDKPaths
    public let adb: ADBController
    public let runner: any ProcessRunning

    public init(paths: SDKPaths = SDKLocator.detect(), adb: ADBController? = nil, runner: any ProcessRunning = SystemProcessRunner.shared) {
        self.paths = paths
        self.runner = runner
        self.adb = adb ?? ADBController(paths: paths, runner: runner)
    }

    public static func buildManualProxyNode(from config: ManualProxyConfig) throws -> ClashProxyNode {
        try config.validated()
        let validated = config
        let name = validated.displayName
        var fields: [String: String] = [
            "name": name,
            "type": validated.scheme.rawValue,
            "server": validated.host,
            "port": String(validated.port),
            "skip-cert-verify": "false"
        ]
        if let username = validated.username, !username.isEmpty { fields["username"] = username }
        if let password = validated.password, !password.isEmpty { fields["password"] = password }
        if validated.scheme == .socks5 { fields["udp"] = "true" }
        return ClashProxyNode(
            name: name,
            type: validated.scheme.rawValue,
            server: validated.host,
            port: validated.port,
            rawFields: fields
        )
    }

    @discardableResult
    internal func provisionManualProxyVPN(serial: String, avdName: String? = nil, config: ManualProxyConfig, lockdown: Bool = true) async throws -> EgressStatus {
        do {
            try config.validated()
            let validated = config
            let node = try Self.buildManualProxyNode(from: validated)
            let credentialAccount = (avdName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                ? avdName!.trimmingCharacters(in: .whitespacesAndNewlines)
                : serial
            if let password = validated.password, !password.isEmpty {
                try ProxyCredentialKeychain.save(password: password, avdName: credentialAccount)
            } else {
                try ProxyCredentialKeychain.delete(avdName: credentialAccount)
            }

            let yaml = try generateFixedIPConfigYAML(boundNodeName: node.name, nodes: [node])
            try Self.validateFixedIPConfigYAML(yaml, expectedBoundNode: node.name)
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("nexus-manual-proxy-" + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: tempDir) }
            let configURL = tempDir.appendingPathComponent("config.yaml")
            try Data(yaml.utf8).write(to: configURL, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configURL.path)

            let safeAVDName = ("manual-proxy-" + serial).replacingOccurrences(of: "[^A-Za-z0-9._-]", with: "-", options: .regularExpression)
            guard let egress = try await provisionClashMetaVPN(
                serial: serial,
                avdName: safeAVDName,
                boundNodeName: node.name,
                prebuiltConfigURL: configURL,
                lockdown: lockdown,
                verifyEgress: true
            ) else {
                throw NexusDroidError.verificationFailed("Manual proxy VPN did not return live egress status")
            }
            return egress
        } catch {
            throw NexusDroidError.verificationFailed(SecretRedactor.redact(error.localizedDescription))
        }
    }

    public func parseHostClashProxies(from url: URL) throws -> [ClashProxyNode] {
        try Self.parseHostClashProxies(text: String(decoding: Data(contentsOf: url), as: UTF8.self))
    }

    /// Discovers proxies across host Clash Party config AND registered staged residential configs (RUNTIME-F-05).
    /// Deduplicates by node name while preserving residential candidates even when Clash Party refreshes subscriptions.
    public func discoverAllClashProxies(explicitURL: URL? = nil) throws -> [ClashProxyNode] {
        if let explicitURL {
            return try parseHostClashProxies(from: explicitURL)
        }
        var seen = Set<String>()
        var merged: [ClashProxyNode] = []
        for sourceURL in paths.clashConfigSourceURLs {
            guard let nodes = try? parseHostClashProxies(from: sourceURL) else { continue }
            for node in nodes where !seen.contains(node.name) {
                seen.insert(node.name)
                merged.append(node)
            }
        }
        return merged
    }

    public static func parseHostClashProxies(text: String) throws -> [ClashProxyNode] {
        var nodes: [[String: String]] = []
        var current: [String: String] = [:]
        var currentALPN: [String] = []
        var inProxies = false
        var inALPN = false

        func finish() {
            if !current.isEmpty {
                if !currentALPN.isEmpty {
                    current["alpn"] = currentALPN.joined(separator: "\u{1f}")
                }
                nodes.append(current)
            }
            current = [:]
            currentALPN = []
        }

        for raw in text.components(separatedBy: .newlines) {
            let noComment = stripComment(raw)
            let trimmed = noComment.trimmingCharacters(in: .whitespaces)
            if trimmed == "proxies:" {
                inProxies = true
                continue
            }
            if !inProxies || trimmed.isEmpty { continue }

            let indent = raw.prefix { $0 == " " || $0 == "\t" }.count
            if indent == 0 && !trimmed.hasPrefix("-") {
                finish()
                break
            }

            if inALPN && trimmed.hasPrefix("-") && !trimmed.contains("{") && indent >= 4 {
                currentALPN.append(unquote(trimmed.dropFirst().trimmingCharacters(in: .whitespaces)))
                continue
            }

            if trimmed.hasPrefix("-") && indent <= 2 {
                let content = trimmed.dropFirst().trimmingCharacters(in: .whitespaces)
                inALPN = false
                if content.hasPrefix("{") {
                    finish()
                    current = parseFlowMap(String(content))
                    if let inlineAlpn = current["alpn"], inlineAlpn.hasPrefix("[") {
                        currentALPN = parseInlineList(inlineAlpn)
                        current.removeValue(forKey: "alpn")
                    }
                    continue
                }
                finish()
                if content == "alpn:" {
                    inALPN = true
                } else if let (key, value) = splitYAMLKeyValue(String(content)) {
                    if key == "alpn" {
                        if value.isEmpty { inALPN = true } else { currentALPN = parseInlineList(value) }
                    } else {
                        current[key] = unquote(value)
                    }
                }
                continue
            }

            if trimmed == "alpn:" {
                inALPN = true
                continue
            }
            if let (key, value) = splitYAMLKeyValue(trimmed) {
                if key == "alpn" {
                    if value.isEmpty {
                        inALPN = true
                    } else {
                        currentALPN = parseInlineList(value)
                        inALPN = false
                    }
                } else {
                    current[key] = unquote(value)
                    inALPN = false
                }
            }
        }
        finish()

        return nodes.compactMap { dictionary in
            guard let name = dictionary["name"],
                  let type = dictionary["type"],
                  let server = dictionary["server"],
                  let port = Int(dictionary["port"] ?? "") else {
                return nil
            }
            let residential = name.contains("UR-") || dictionary["dialer-proxy"] != nil
            return ClashProxyNode(
                name: name,
                type: type,
                server: server,
                port: port,
                dialerProxy: dictionary["dialer-proxy"],
                isResidentialCandidate: residential,
                isGroupARelay: name.contains("ᴬ") && !name.contains("ᴮ"),
                isGroupBRelay: name.contains("ᴮ"),
                rawFields: dictionary,
                alpn: (dictionary["alpn"] ?? "").split(separator: "\u{1f}").map(String.init)
            )
        }
    }

    /// Enforces mandatory Clash security & anti-leak invariants on BOTH generated and prebuilt configs (RUNTIME-F-10 / R6-P1-03 / Red Line #4).
    /// Strips full-line and inline YAML comments outside quotes before inspecting top-level keys, `dns:`, `proxies:`, and `rules:`.
    public static func validateFixedIPConfigYAML(_ yaml: String, expectedBoundNode: String? = nil) throws {
        var topLevelScalars: [String: String] = [:]
        var seenTopLevelKeys = Set<String>()
        let uniqueGuardedTopKeys: Set<String> = ["mode", "allow-lan", "ipv6", "dns", "proxies", "rules"]

        var currentSection: String?
        var dnsSubKey: String?
        var dnsSubKeyIndent = 0
        var dnsEnableValue: String?
        var dnsEnhancedMode: String?
        var seenDNSEnhancedMode = false
        var proxyServerNameservers: [String] = []
        var activeRules: [String] = []

        for rawLine in yaml.components(separatedBy: .newlines) {
            let stripped = stripComment(rawLine)
            let trimmed = stripped.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed == "---" || trimmed == "..." {
                continue
            }

            let indent = stripped.prefix { $0 == " " || $0 == "\t" }.count
            if indent == 0 && !trimmed.hasPrefix("-") {
                guard let (key, rawVal) = splitYAMLKeyValue(trimmed) else { continue }
                let normKey = key.lowercased()
                if uniqueGuardedTopKeys.contains(normKey) {
                    if seenTopLevelKeys.contains(normKey) {
                        throw NexusDroidError.invalidConfig("Duplicate top-level key '\(normKey)' in Clash config")
                    }
                    seenTopLevelKeys.insert(normKey)
                    let trimmedVal = rawVal.trimmingCharacters(in: .whitespaces)
                    if trimmedVal.hasPrefix("|") || trimmedVal.hasPrefix(">") {
                        throw NexusDroidError.invalidConfig("Block scalar ('\(trimmedVal)') is forbidden on guarded Clash key '\(normKey)'")
                    }
                }
                currentSection = normKey
                dnsSubKey = nil
                dnsSubKeyIndent = 0
                if !rawVal.isEmpty {
                    topLevelScalars[normKey] = unquote(rawVal)
                    if normKey == "rules", rawVal.hasPrefix("[") {
                        activeRules.append(contentsOf: parseInlineList(rawVal))
                    }
                }
                continue
            }

            switch currentSection {
            case "dns":
                if trimmed.hasPrefix("-") {
                    if dnsSubKey == "proxy-server-nameserver", indent > dnsSubKeyIndent {
                        let item = unquote(trimmed.dropFirst().trimmingCharacters(in: .whitespaces))
                        if !item.isEmpty { proxyServerNameservers.append(item) }
                    }
                } else if let (subKeyRaw, subValRaw) = splitYAMLKeyValue(trimmed) {
                    let subKey = subKeyRaw.lowercased()
                    if dnsSubKey != nil && indent <= dnsSubKeyIndent {
                        dnsSubKey = nil
                    }
                    if subKey == "enable" {
                        dnsEnableValue = unquote(subValRaw).lowercased()
                    } else if subKey == "enhanced-mode" {
                        if seenDNSEnhancedMode {
                            throw NexusDroidError.invalidConfig("Duplicate dns.enhanced-mode key in Clash config")
                        }
                        seenDNSEnhancedMode = true
                        dnsEnhancedMode = unquote(subValRaw).lowercased()
                    } else if subKey == "proxy-server-nameserver" {
                        dnsSubKey = "proxy-server-nameserver"
                        dnsSubKeyIndent = indent
                        if !subValRaw.isEmpty {
                            if subValRaw.hasPrefix("[") {
                                proxyServerNameservers.append(contentsOf: parseInlineList(subValRaw))
                            } else {
                                proxyServerNameservers.append(unquote(subValRaw))
                            }
                        }
                    } else if dnsSubKey == nil || indent <= dnsSubKeyIndent {
                        dnsSubKey = subKey
                        dnsSubKeyIndent = indent
                    }
                }

            case "rules":
                if trimmed.hasPrefix("-") {
                    let item = unquote(trimmed.dropFirst().trimmingCharacters(in: .whitespaces))
                    if !item.isEmpty { activeRules.append(item) }
                }

            default:
                break
            }
        }

        guard topLevelScalars["ipv6"]?.lowercased() == "false" else {
            throw NexusDroidError.invalidConfig("Clash config must explicitly disable IPv6 (`ipv6: false`) to prevent IPv6 bypass leaks")
        }
        guard topLevelScalars["allow-lan"]?.lowercased() == "false" else {
            throw NexusDroidError.invalidConfig("Clash config must set `allow-lan: false` (SB-02)")
        }
        guard topLevelScalars["mode"]?.lowercased() == "global" else {
            throw NexusDroidError.invalidConfig("Clash fixed-IP config must set `mode: global`")
        }
        guard seenTopLevelKeys.contains("dns"), dnsEnableValue != "false" else {
            throw NexusDroidError.invalidConfig("Clash config must define an active `dns:` section")
        }
        if dnsEnhancedMode == "fake-ip" {
            throw NexusDroidError.invalidConfig("Clash config `dns.enhanced-mode` must NOT be `fake-ip`")
        }
        guard proxyServerNameservers.contains(where: {
            $0 == "https://223.5.5.5/dns-query" || $0 == "https://1.12.12.12/dns-query"
        }) else {
            throw NexusDroidError.invalidConfig("Clash config must use IP-based DoH in `proxy-server-nameserver` to bypass host Clash Party fake-IP DNS hijacking")
        }

        guard seenTopLevelKeys.contains("rules") else {
            throw NexusDroidError.invalidConfig("Clash config must define a top-level `rules:` section with `MATCH,GLOBAL`")
        }
        let normalizedMatchTargets: [String] = activeRules.compactMap { rule in
            let parts = rule.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count >= 2, parts[0].uppercased() == "MATCH" else { return nil }
            return parts[1]
        }
        guard let firstMatchTarget = normalizedMatchTargets.first, firstMatchTarget == "GLOBAL" else {
            throw NexusDroidError.invalidConfig("Clash config `rules:` must contain active non-comment `MATCH,GLOBAL` as its catch-all rule")
        }

        guard seenTopLevelKeys.contains("proxies") else {
            throw NexusDroidError.invalidConfig("Clash config must define a top-level `proxies:` section")
        }
        let parsedProxies = try Self.parseHostClashProxies(text: yaml)
        guard !parsedProxies.isEmpty else {
            throw NexusDroidError.invalidConfig("Clash config `proxies:` section contains no valid non-comment proxy definitions")
        }
        if let expectedRaw = expectedBoundNode {
            let expected = expectedRaw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !expected.isEmpty else {
                throw NexusDroidError.invalidConfig("Clash config expectedBoundNode must be non-empty")
            }
            guard parsedProxies.contains(where: { $0.name == expected }) else {
                throw NexusDroidError.proxyNodeNotFound(expected)
            }
        }
    }

    public func generateFixedIPConfigYAML(boundNodeName: String, fallbackNodeName: String? = nil, fromHostConfigURL url: URL) throws -> String {
        try generateFixedIPConfigYAML(boundNodeName: boundNodeName, fallbackNodeName: fallbackNodeName, hostYAML: String(decoding: Data(contentsOf: url), as: UTF8.self))
    }

    public func generateFixedIPConfigYAML(boundNodeName: String, fallbackNodeName: String? = nil, nodes: [ClashProxyNode]) throws -> String {
        guard let bound = nodes.first(where: { $0.name == boundNodeName }) else {
            throw NexusDroidError.proxyNodeNotFound(boundNodeName)
        }
        let fallback = fallbackNodeName.flatMap { name in nodes.first(where: { $0.name == name }) }
        let relays = nodes.filter { $0.isGroupARelay && !$0.isGroupBRelay }

        var globalTargets = [bound]
        if let fallback, fallback.name != bound.name {
            globalTargets.append(fallback)
        }

        let needsTransitGroup = globalTargets.contains { $0.dialerProxy != nil } && !relays.isEmpty

        var allIncluded = globalTargets
        if needsTransitGroup {
            for relay in relays where !allIncluded.contains(where: { $0.name == relay.name }) {
                allIncluded.append(relay)
            }
        }

        var output = [
            "mixed-port: 7890",
            "allow-lan: false",
            "mode: global",
            "log-level: info",
            "ipv6: false",
            "unified-delay: true",
            "tcp-concurrent: true",
            "dns:",
            "  enable: true",
            "  listen: 0.0.0.0:1053",
            "  enhanced-mode: redir-host",
            "  default-nameserver:",
            "    - 223.5.5.5",
            "    - 119.29.29.29",
            "  proxy-server-nameserver:",
            "    - https://223.5.5.5/dns-query",
            "    - https://1.12.12.12/dns-query",
            "  nameserver:",
            "    - https://1.1.1.1/dns-query",
            "    - https://8.8.8.8/dns-query",
            "proxies:"
        ]

        for node in allIncluded {
            let isTarget = globalTargets.contains(where: { $0.name == node.name })
            let overrideDialer: String? = (isTarget && needsTransitGroup && node.dialerProxy != nil) ? "前置中转" : nil
            output.append(contentsOf: serialize(node, overrideDialer: overrideDialer))
        }

        output.append("proxy-groups:")
        output.append("  - name: GLOBAL")
        output.append("    type: select")
        output.append("    proxies:")
        for target in globalTargets {
            output.append("      - \(yamlScalar(target.name))")
        }

        if needsTransitGroup {
            output.append("  - name: 前置中转")
            output.append("    type: url-test")
            output.append("    proxies:")
            for relay in relays {
                output.append("      - \(yamlScalar(relay.name))")
            }
            output.append("    url: https://www.gstatic.com/generate_204")
            output.append("    interval: 300")
            output.append("    tolerance: 80")
        }

        // Route via GLOBAL so `selections(GLOBAL -> boundNode)` and `fallbackNodeName` are honored (RUNTIME-F-10)
        output.append("rules:")
        output.append("  - MATCH,GLOBAL")
        let yaml = output.joined(separator: "\n") + "\n"
        try Self.validateFixedIPConfigYAML(yaml, expectedBoundNode: boundNodeName)
        return yaml
    }

    public func generateFixedIPConfigYAML(boundNodeName: String, fallbackNodeName: String? = nil, hostYAML: String) throws -> String {
        let nodes = try Self.parseHostClashProxies(text: hostYAML)
        return try generateFixedIPConfigYAML(boundNodeName: boundNodeName, fallbackNodeName: fallbackNodeName, nodes: nodes)
    }

    /// Provisions CMFA with 0700/0600 staging, trap/defer cleanup (F-P1-005), WAL checkpoint,
    /// and post-bind `tun0` + IPv6 leak guard + live egress country verification (RUNTIME-F-05).
    @discardableResult
    internal func provisionClashMetaVPN(
        serial: String,
        avdName: String,
        boundNodeName: String,
        fallbackNodeName: String? = nil,
        prebuiltConfigURL: URL? = nil,
        lockdown: Bool = false,
        verifyEgress: Bool = true,
        allowUnverifiedAsset: Bool = false
    ) async throws -> EgressStatus? {
        try ProtectedAVDGuard.validateAVDName(avdName)
        let package = "com.github.metacubex.clash.meta"
        let installed = try await adb.listThirdPartyPackages(serial: serial).contains { $0.packageName == package }
        if !installed {
            let verifiedCMFA = try AssetBootstrapEngine.verifyAssetBeforeExecution(
                .cmfa,
                paths: paths,
                allowUnverified: allowUnverifiedAsset
            )
            try await adb.installAPK(serial: serial, paths: [verifiedCMFA])
        }

        let dbExists = (try? await adb.runRootScript(serial: serial, script: "test -f /data/data/\(package)/databases/profiles && echo YES || echo NO", timeout: 15))?.stdout.contains("YES") == true
        if !dbExists {
            try await adb.launchApp(serial: serial, package: package)
            try await Task.sleep(for: .seconds(3))
        }

        // 0700 private host temp dir + fail-closed permission & cleanup handling (F-P1-005 / R6-P2-02)
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("nexus-cmfa-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tempDir.path)
        defer {
            if FileManager.default.fileExists(atPath: tempDir.path) {
                try? FileManager.default.removeItem(at: tempDir)
            }
        }

        let configURL = tempDir.appendingPathComponent("config.yaml")
        let yamlText: String
        if let prebuiltConfigURL {
            yamlText = String(decoding: try Data(contentsOf: prebuiltConfigURL), as: UTF8.self)
            try Self.validateFixedIPConfigYAML(yamlText, expectedBoundNode: boundNodeName)
        } else {
            let discovered = try discoverAllClashProxies()
            yamlText = try generateFixedIPConfigYAML(
                boundNodeName: boundNodeName,
                fallbackNodeName: fallbackNodeName,
                nodes: discovered
            )
        }
        try Data(yamlText.utf8).write(to: configURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configURL.path)

        try await adb.forceStopApp(serial: serial, package: package)

        let remoteStageDir = "/data/local/tmp/nexus_cmfa_\(UUID().uuidString.prefix(8))"
        // Ensure device staging directory is ALWAYS cleaned up fail-closed even if an intermediate push/pull throws!
        do {
            let stageScript = """
            set -e
            mkdir -p \(remoteStageDir)
            chown shell:shell \(remoteStageDir)
            chmod 700 \(remoteStageDir)
            for f in profiles profiles-wal profiles-shm; do
              if [ -f "/data/data/\(package)/databases/$f" ]; then
                cp "/data/data/\(package)/databases/$f" "\(remoteStageDir)/$f"
                chown shell:shell "\(remoteStageDir)/$f"
                chmod 600 "\(remoteStageDir)/$f"
                echo "STAGED_FILE=$f"
              fi
            done
            """
            let stageRes = try await adb.runRootScript(serial: serial, script: stageScript, timeout: 30)
            let stagedFiles = stageRes.stdout
                .split(whereSeparator: \.isNewline)
                .compactMap { line -> String? in
                    let trimmed = String(line).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard trimmed.hasPrefix("STAGED_FILE=") else { return nil }
                    return String(trimmed.dropFirst("STAGED_FILE=".count))
                }

            for stagedName in stagedFiles {
                let localPulled = tempDir.appendingPathComponent(stagedName)
                try await adb.pullFile(
                    serial: serial,
                    remotePath: "\(remoteStageDir)/\(stagedName)",
                    localURL: localPulled
                )
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: localPulled.path)
            }

            let dbURL = tempDir.appendingPathComponent("profiles")
            let profileUUID = deterministicProfileUUID(for: avdName)

            if FileManager.default.fileExists(atPath: dbURL.path) {
                try Self.updateCMFAProfilesDatabase(
                    at: dbURL,
                    profileUUID: profileUUID,
                    profileName: "Nexus-\(avdName)",
                    boundNodeName: boundNodeName
                )
                try await adb.pushFile(serial: serial, localURL: dbURL, remotePath: "\(remoteStageDir)/profiles_updated")
            }

            try await adb.pushFile(serial: serial, localURL: configURL, remotePath: "\(remoteStageDir)/config.yaml")

            let lockdownVal = lockdown ? "1" : "0"
            let installScript = """
            set -e
            trap 'rm -rf \(remoteStageDir)' EXIT INT TERM
            PKG=\(package)
            UUID=\(shellQuote(profileUUID))
            UIDGID=$(stat -c '%u:%g' /data/data/$PKG)
            mkdir -p /data/data/$PKG/databases /data/data/$PKG/files/imported/$UUID /data/data/$PKG/files/pending/$UUID /data/data/$PKG/shared_prefs
            if [ -f \(remoteStageDir)/profiles_updated ]; then
              cp \(remoteStageDir)/profiles_updated /data/data/$PKG/databases/profiles
              rm -f /data/data/$PKG/databases/profiles-wal /data/data/$PKG/databases/profiles-shm
              chown $UIDGID /data/data/$PKG/databases/profiles
              chmod 660 /data/data/$PKG/databases/profiles
            fi
            cp \(remoteStageDir)/config.yaml /data/data/$PKG/files/imported/$UUID/config.yaml
            cp \(remoteStageDir)/config.yaml /data/data/$PKG/files/pending/$UUID/config.yaml
            chown -R $UIDGID /data/data/$PKG/files/imported/$UUID /data/data/$PKG/files/pending/$UUID
            chmod 600 /data/data/$PKG/files/imported/$UUID/config.yaml /data/data/$PKG/files/pending/$UUID/config.yaml
            cat > /data/data/$PKG/shared_prefs/service.xml <<'XMLEOF'
            <?xml version='1.0' encoding='utf-8' standalone='yes' ?>
            <map>
                <string name="active_profile">\(profileUUID)</string>
            </map>
            XMLEOF
            chown $UIDGID /data/data/$PKG/shared_prefs/service.xml
            chmod 660 /data/data/$PKG/shared_prefs/service.xml
            restorecon -R /data/data/$PKG/databases /data/data/$PKG/files /data/data/$PKG/shared_prefs 2>/dev/null || true
            appops set $PKG ACTIVATE_VPN allow
            settings put secure always_on_vpn_app $PKG
            settings put secure always_on_vpn_lockdown \(lockdownVal)
            """
            _ = try await adb.runRootScript(serial: serial, script: installScript, timeout: 60)
        } catch let primaryError {
            do {
                _ = try await adb.runRootScript(serial: serial, script: "rm -rf \(remoteStageDir)", timeout: 10)
            } catch {
                // Preserve primary provisioning failure while ensuring cleanup was attempted via root
            }
            throw primaryError
        }

        _ = try? await adb.runADB([
            "-s", serial, "shell", "am", "start-activity",
            "-a", "com.github.metacubex.clash.meta.action.START_CLASH",
            "-n", "com.github.metacubex.clash.meta/com.github.kr328.clash.ExternalControlActivity"
        ], timeout: 20)

        var tunReady = false
        for _ in 0..<15 {
            let tun = try? await adb.runRootScript(serial: serial, script: "ip -o link show tun0 2>/dev/null || dumpsys connectivity | grep -m1 'InterfaceName: tun0'", timeout: 10)
            if tun?.stdout.contains("tun0") == true {
                tunReady = true
                break
            }
            try await Task.sleep(for: .milliseconds(750))
        }
        guard tunReady else {
            throw NexusDroidError.processFailed(command: "ip -o link show tun0", exitCode: 1, stderr: "tun0 VPN interface did not come up within 11s after starting Clash Meta")
        }

        if verifyEgress {
            let leak = try await adb.verifyVPNLeakGuard(serial: serial)
            let leakOK = lockdown ? leak.allPassed : leak.tun0Up
            guard leakOK else {
                throw NexusDroidError.verificationFailed("VPN leak check failed: \(leak.details)")
            }
            let egress = try await adb.checkEgressIP(serial: serial)
            if let expectedCountry = Self.inferredCountryCode(fromNodeName: boundNodeName),
               !egress.country.isEmpty,
               egress.country.uppercased() != expectedCountry {
                throw NexusDroidError.verificationFailed(
                    "Egress country mismatch for '\(boundNodeName)': expected \(expectedCountry), got \(egress.country) (\(egress.ip), \(egress.org))"
                )
            }
            return egress
        }
        return nil
    }

    public static func inferredCountryCode(fromNodeName name: String) -> String? {
        let upper = name.uppercased()
        if name.contains("🇰🇷") || upper.contains("-KR-") || upper.contains("SEOUL") { return "KR" }
        if name.contains("🇬🇧") || upper.contains("-UK-") || upper.contains("BRISTOL") || upper.contains("LONDON") { return "GB" }
        if name.contains("🇺🇸") || upper.contains("-US-") || upper.contains("AUSTIN") { return "US" }
        if name.contains("🇯🇵") || upper.contains("-JP-") || upper.contains("TOKYO") { return "JP" }
        if name.contains("🇸🇬") || upper.contains("-SG-") || upper.contains("SINGAPORE") { return "SG" }
        return nil
    }

    internal func enablePacketCapture(serial: String, hostProxyHost: String, hostProxyPort: Int) async throws {
        _ = try await adb.runADB(["-s", serial, "shell", "settings", "put", "global", "http_proxy", "\(hostProxyHost):\(hostProxyPort)"])
    }

    internal func disablePacketCapture(serial: String) async throws {
        _ = try? await adb.runADB(["-s", serial, "shell", "settings", "put", "global", "http_proxy", ":0"])
        _ = try await adb.runADB(["-s", serial, "shell", "settings", "delete", "global", "http_proxy"])
    }

    /// Toggles Clash Meta VPN on-device and verifies `tun0` UP + leak guard + live egress recovery within 25s (R6-P1-07).
    internal func testVPNReconnect(
        serial: String,
        clashPackage: String = "com.github.metacubex.clash.meta",
        timeout: TimeInterval = 25
    ) async throws -> Bool {
        try await adb.testVPNReconnect(serial: serial, clashPackage: clashPackage, timeout: timeout)
    }

    internal func installSystemCACert(serial: String, certURL: URL, apiLevel: Int) async throws -> String {
        let certData = try Data(contentsOf: certURL)
        var pemData = certData
        var digest = try await runner.run(
            executable: "/usr/bin/openssl",
            arguments: ["x509", "-subject_hash_old", "-noout"],
            environment: [:],
            workingDirectory: nil,
            stdinData: certData,
            timeout: 20
        )
        var hash = digest.stdout.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        if hash.isEmpty {
            digest = try await runner.run(
                executable: "/usr/bin/openssl",
                arguments: ["x509", "-inform", "DER", "-subject_hash_old", "-noout"],
                environment: [:],
                workingDirectory: nil,
                stdinData: certData,
                timeout: 20
            )
            hash = digest.stdout.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
            let converted = try await runner.run(
                executable: "/usr/bin/openssl",
                arguments: ["x509", "-inform", "DER", "-outform", "PEM"],
                environment: [:],
                workingDirectory: nil,
                stdinData: certData,
                timeout: 20
            )
            if converted.succeeded, !converted.stdoutData.isEmpty {
                pemData = converted.stdoutData
            }
        }
        guard !hash.isEmpty else {
            throw NexusDroidError.invalidConfig("Could not compute OpenSSL subject_hash_old for CA certificate")
        }

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("nexus-ca-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tempDir.path)
        defer {
            if FileManager.default.fileExists(atPath: tempDir.path) {
                try? FileManager.default.removeItem(at: tempDir)
            }
        }

        let certFile = tempDir.appendingPathComponent("\(hash).0")
        try pemData.write(to: certFile, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: certFile.path)
        try await adb.pushFile(serial: serial, localURL: certFile, remotePath: "/data/local/tmp/\(hash).0")

        var script = """
        set -e
        trap 'rm -f /data/local/tmp/\(hash).0' EXIT INT TERM
        MOD=/data/adb/modules/nexus-droid-cacerts
        mkdir -p "$MOD/system/etc/security/cacerts"
        cp /data/local/tmp/\(hash).0 "$MOD/system/etc/security/cacerts/\(hash).0"
        chmod 644 "$MOD/system/etc/security/cacerts/\(hash).0"
        cat > "$MOD/module.prop" <<'EOF'
        id=nexus-droid-cacerts
        name=Nexus Droid System CA Injector
        version=1.0
        versionCode=1
        author=Nexus Droid
        description=Systemless MITM CA certificate injection managed by Nexus Droid
        EOF
        """
        if apiLevel >= 34 {
            script += """

            cat > "$MOD/post-fs-data.sh" <<'EOF'
            #!/system/bin/sh
            MODDIR=${0%/*}
            mkdir -p /dev/nexus_cacerts
            mount -t tmpfs tmpfs /dev/nexus_cacerts
            cp -a /apex/com.android.conscrypt/cacerts/* /dev/nexus_cacerts/ 2>/dev/null || true
            cp -a "$MODDIR/system/etc/security/cacerts/"* /dev/nexus_cacerts/ 2>/dev/null || true
            chmod 644 /dev/nexus_cacerts/*
            mount --bind /dev/nexus_cacerts /apex/com.android.conscrypt/cacerts
            EOF
            chmod 755 "$MOD/post-fs-data.sh"
            """
        }
        _ = try await adb.runRootScript(serial: serial, script: script, timeout: 60)
        return hash
    }

    public static func updateCMFAProfilesDatabase(
        at url: URL,
        profileUUID: String,
        profileName: String,
        boundNodeName: String
    ) throws {
        var database: OpaquePointer?
        guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let database else {
            throw NexusDroidError.sqliteFailure("Could not open CMFA profiles database at \(url.path)")
        }
        defer { sqlite3_close(database) }

        try execSQL(database, "PRAGMA wal_checkpoint(TRUNCATE);")
        try execSQL(database, "PRAGMA journal_mode=DELETE;")
        try execSQL(database, "BEGIN IMMEDIATE TRANSACTION;")

        do {
            let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
            let importedCols = Set(try tableColumns(database, table: "imported"))
            if !importedCols.isEmpty {
                var colNames: [String] = []
                var binds: [SQLValue] = []
                func add(_ col: String, _ val: SQLValue) {
                    if importedCols.contains(col) { colNames.append(col); binds.append(val) }
                }
                add("uuid", .text(profileUUID))
                add("name", .text(profileName))
                add("type", .text("File"))
                add("source", .text(""))
                add("interval", .int64(0))
                add("upload", .int64(0))
                add("download", .int64(0))
                add("total", .int64(0))
                add("expire", .int64(0))
                add("createdAt", .int64(nowMs))

                if !colNames.isEmpty {
                    let colsSQL = colNames.map { quoteIdentifier($0) }.joined(separator: ", ")
                    let placeholders = Array(repeating: "?", count: colNames.count).joined(separator: ", ")
                    try execParameterized(database, sql: "INSERT OR REPLACE INTO \"imported\" (\(colsSQL)) VALUES (\(placeholders));", values: binds)
                }
            }

            for selTable in ["selections", "selection"] {
                let selCols = Set(try tableColumns(database, table: selTable))
                guard !selCols.isEmpty else { continue }
                if selCols.contains("uuid") && selCols.contains("proxy") && selCols.contains("selected") {
                    try execParameterized(
                        database,
                        sql: "INSERT OR REPLACE INTO \(quoteIdentifier(selTable)) (\"uuid\", \"proxy\", \"selected\") VALUES (?, ?, ?);",
                        values: [.text(profileUUID), .text("GLOBAL"), .text(boundNodeName)]
                    )
                }
            }

            try execSQL(database, "COMMIT;")
        } catch {
            _ = try? execSQL(database, "ROLLBACK;")
            throw error
        }
    }

    private func serialize(_ node: ClashProxyNode, overrideDialer: String?) -> [String] {
        var fields = node.rawFields
        fields["name"] = node.name
        fields["type"] = node.type
        fields["server"] = node.server
        fields["port"] = String(node.port)
        if let overrideDialer {
            fields["dialer-proxy"] = overrideDialer
        } else if let dialer = node.dialerProxy {
            fields["dialer-proxy"] = dialer
        }
        fields.removeValue(forKey: "alpn")

        let preferredOrder = [
            "name", "type", "server", "port", "password", "username", "uuid", "cipher",
            "tls", "sni", "servername", "skip-cert-verify", "client-fingerprint", "udp", "dialer-proxy"
        ]
        var orderedKeys: [String] = []
        for k in preferredOrder where fields[k] != nil { orderedKeys.append(k) }
        for k in fields.keys.sorted() where !orderedKeys.contains(k) { orderedKeys.append(k) }

        var lines: [String] = []
        for (idx, key) in orderedKeys.enumerated() {
            guard let val = fields[key] else { continue }
            let prefix = idx == 0 ? "  - " : "    "
            lines.append("\(prefix)\(key): \(formatYAMLValue(key: key, value: val))")
        }
        if !node.alpn.isEmpty {
            lines.append("    alpn:")
            for item in node.alpn { lines.append("      - \(yamlScalar(item))") }
        }
        return lines
    }

    private func formatYAMLValue(key: String, value: String) -> String {
        let lower = value.lowercased()
        if ["port", "alterId"].contains(key), Int(value) != nil { return value }
        if ["tls", "udp", "skip-cert-verify", "tfo", "mptcp"].contains(key), (lower == "true" || lower == "false") { return lower }
        return yamlScalar(value)
    }

    private func deterministicProfileUUID(for avdName: String) -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        let input = Array("nexus-droid-cmfa:\(avdName)".utf8)
        for (i, b) in input.enumerated() {
            bytes[i % 16] = bytes[i % 16] &+ b &+ UInt8((i * 31) & 0xFF)
        }
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        let i0 = hex.startIndex
        let i8 = hex.index(i0, offsetBy: 8)
        let i12 = hex.index(i0, offsetBy: 12)
        let i16 = hex.index(i0, offsetBy: 16)
        let i20 = hex.index(i0, offsetBy: 20)
        return "\(hex[i0..<i8])-\(hex[i8..<i12])-\(hex[i12..<i16])-\(hex[i16..<i20])-\(hex[i20...])"
    }

    private enum SQLValue {
        case text(String)
        case int64(Int64)
    }

    private static func execParameterized(_ database: OpaquePointer, sql: String, values: [SQLValue]) throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw NexusDroidError.sqliteFailure(String(cString: sqlite3_errmsg(database)))
        }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (idx, value) in values.enumerated() {
            let bindIdx = Int32(idx + 1)
            switch value {
            case .text(let s): sqlite3_bind_text(stmt, bindIdx, s, -1, transient)
            case .int64(let n): sqlite3_bind_int64(stmt, bindIdx, n)
            }
        }
        let stepResult = sqlite3_step(stmt)
        guard stepResult == SQLITE_DONE || stepResult == SQLITE_ROW else {
            throw NexusDroidError.sqliteFailure(String(cString: sqlite3_errmsg(database)))
        }
    }

    private static func tableColumns(_ database: OpaquePointer, table: String) throws -> [String] {
        var statement: OpaquePointer?
        let query = "PRAGMA table_info(\(quoteIdentifier(table)));"
        guard sqlite3_prepare_v2(database, query, -1, &statement, nil) == SQLITE_OK else {
            throw NexusDroidError.sqliteFailure(String(cString: sqlite3_errmsg(database)))
        }
        defer { sqlite3_finalize(statement) }
        var result: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            if let pointer = sqlite3_column_text(statement, 1) {
                result.append(String(cString: pointer))
            }
        }
        return result
    }

    private static func execSQL(_ database: OpaquePointer, _ sql: String) throws {
        var error: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(database, sql, nil, nil, &error) == SQLITE_OK else {
            let message = error.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(database))
            sqlite3_free(error)
            throw NexusDroidError.sqliteFailure(message)
        }
    }
}

private func splitYAMLKeyValue(_ value: String) -> (String, String)? {
    var quote: Character?
    var escaped = false
    for idx in value.indices {
        let ch = value[idx]
        if escaped {
            escaped = false
            continue
        }
        if ch == "\\" && quote == "\"" {
            escaped = true
            continue
        }
        if ch == "\"" || ch == "'" {
            if quote == nil { quote = ch } else if quote == ch { quote = nil }
            continue
        }
        if ch == ":" && quote == nil {
            let rawKey = String(value[..<idx]).trimmingCharacters(in: .whitespaces)
            let rawVal = String(value[value.index(after: idx)...]).trimmingCharacters(in: .whitespaces)
            return (unquote(rawKey), rawVal)
        }
    }
    return nil
}

private func parseFlowMap(_ value: String) -> [String: String] {
    var trimmed = value.trimmingCharacters(in: .whitespaces)
    if trimmed.first == "{" { trimmed.removeFirst() }
    if trimmed.last == "}" { trimmed.removeLast() }
    return splitCSV(trimmed).compactMap { splitYAMLKeyValue($0) }.reduce(into: [:]) { $0[$1.0] = unquote($1.1) }
}

private func splitCSV(_ value: String) -> [String] {
    var result: [String] = []
    var current = ""
    var quote: Character?
    var bracketDepth = 0
    for char in value {
        if char == "\"" || char == "'" {
            if quote == nil { quote = char } else if quote == char { quote = nil }
        } else if quote == nil {
            if char == "[" { bracketDepth += 1 }
            else if char == "]" { bracketDepth = max(0, bracketDepth - 1) }
        }
        if char == "," && quote == nil && bracketDepth == 0 {
            result.append(current)
            current = ""
        } else {
            current.append(char)
        }
    }
    if !current.isEmpty { result.append(current) }
    return result
}

private func parseInlineList(_ value: String) -> [String] {
    let trimmed = value.trimmingCharacters(in: .whitespaces)
    guard trimmed.hasPrefix("["), trimmed.hasSuffix("]") else { return [] }
    return splitCSV(String(trimmed.dropFirst().dropLast())).map { unquote($0.trimmingCharacters(in: .whitespaces)) }
}

private func unquote<S: StringProtocol>(_ value: S) -> String {
    let string = String(value).trimmingCharacters(in: .whitespaces)
    if string.count >= 2, (string.first == "\"" && string.last == "\"") || (string.first == "'" && string.last == "'") {
        return String(string.dropFirst().dropLast())
    }
    return string
}

private func stripComment(_ line: String) -> String {
    var quote: Character?
    var escaped = false
    for (index, char) in line.enumerated() {
        if escaped {
            escaped = false
            continue
        }
        if char == "\\" && quote == "\"" {
            escaped = true
            continue
        }
        if char == "\"" || char == "'" {
            if quote == nil { quote = char } else if quote == char { quote = nil }
            continue
        }
        if char == "#" && quote == nil {
            let prefix = line.prefix(index)
            if index == 0 || prefix.last == " " || prefix.last == "\t" {
                return String(prefix)
            }
        }
    }
    return line
}

private func yamlScalar(_ value: String) -> String {
    let hasControl = value.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F || $0.value == 0x85 || $0.value == 0x2028 || $0.value == 0x2029 }
    let needsQuotes = value.isEmpty || hasControl ||
        value.contains(":") || value.contains("#") || value.contains("[") || value.contains("]") ||
        value.contains("{") || value.contains("}") || value.contains(",") || value.contains("'") ||
        value.contains("\"") || value.hasPrefix("*") || value.hasPrefix("&") || value.hasPrefix("!")
    if !needsQuotes { return value }
    var escaped = "\""
    for scalar in value.unicodeScalars {
        switch scalar.value {
        case 0x5C: escaped += "\\\\"
        case 0x22: escaped += "\\\""
        case 0x0A: escaped += "\\n"
        case 0x0D: escaped += "\\r"
        case 0x09: escaped += "\\t"
        case 0x00..<0x20, 0x7F:
            escaped += String(format: "\\x%02X", scalar.value)
        case 0x85, 0x2028, 0x2029:
            escaped += String(format: "\\u%04X", scalar.value)
        default:
            escaped.unicodeScalars.append(scalar)
        }
    }
    escaped += "\""
    return escaped
}

private func quoteIdentifier(_ value: String) -> String {
    "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
}

private func shellQuote(_ value: String) -> String {
    "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
}
