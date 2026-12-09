import Foundation

/// Stdio JSON-RPC 2.0 MCP Server (protocolVersion 2024-11-05) sharing `NexusDroidService`
/// with strict `ProtectedAVDGuard` & `SecretRedactor` enforcement (F-P1-002 / RELEASE-P1-01).
public final class MCPServerHandler: @unchecked Sendable {
    public let service: NexusDroidService

    public init(service: NexusDroidService = NexusDroidService()) {
        self.service = service
    }

    public func handleLine(_ line: String) async -> String? {
        guard let data = line.data(using: .utf8),
              let req = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let method = req["method"] as? String else {
            return encodeError(id: nil, code: -32700, message: "Parse error")
        }

        let id = req["id"]
        let params = req["params"] as? [String: Any] ?? [:]

        // Notifications (no id) require no response
        if id == nil && method.hasPrefix("notifications/") {
            return nil
        }

        switch method {
        case "initialize":
            let result: [String: Any] = [
                "protocolVersion": "2024-11-05",
                "capabilities": ["tools": [:]],
                "serverInfo": ["name": "nexus-droid", "version": NexusDroidVersion.current]
            ]
            return encodeResult(id: id, result: result)

        case "ping":
            return encodeResult(id: id, result: [:])

        case "tools/list":
            let tools: [[String: Any]] = [
                toolDef("doctor", "Inspect Android SDK, JBR, installed images, and protected AVD baselines", [:]),
                toolDef("list_instances", "List all local AVDs with running state, specs, and protection status", [:]),
                toolDef("start_instance", "Start a non-protected AVD instance (protected AVDs are rejected)", ["avdName": ["type": "string"], "coldBoot": ["type": "boolean"]]),
                toolDef("stop_instance", "Stop a running non-protected AVD instance (protected AVDs are rejected)", ["avdName": ["type": "string"]]),
                toolDef("verify_egress", "Verify live egress IP, country, city, and ASN for a running AVD", ["avdName": ["type": "string"]]),
                toolDef("set_gps", "Set virtual GPS coordinates by city preset", ["avdName": ["type": "string"], "city": ["type": "string"]]),
                toolDef("clipboard_push", "Push UTF-8 text to a single non-protected AVD clipboard", ["avdName": ["type": "string"], "text": ["type": "string"]]),
                toolDef("clipboard_pull", "Pull privacy-filtered UTF-8 text from a single non-protected AVD clipboard", ["avdName": ["type": "string"]])
            ]
            return encodeResult(id: id, result: ["tools": tools])

        case "tools/call":
            guard let name = params["name"] as? String else {
                return encodeError(id: id, code: -32602, message: "Missing tool name")
            }
            let args = params["arguments"] as? [String: Any] ?? [:]
            do {
                let text = try await dispatchTool(name: name, args: args)
                return encodeResult(id: id, result: [
                    "content": [["type": "text", "text": SecretRedactor.redact(text)]],
                    "isError": false
                ])
            } catch {
                return encodeResult(id: id, result: [
                    "content": [["type": "text", "text": SecretRedactor.redact(error.localizedDescription)]],
                    "isError": true
                ])
            }

        default:
            return encodeError(id: id, code: -32601, message: "Method not found: \(method)")
        }
    }

    private func dispatchTool(name: String, args: [String: Any]) async throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601

        switch name {
        case "doctor":
            return String(decoding: try encoder.encode(service.runDoctor()), as: UTF8.self)
        case "list_instances":
            return String(decoding: try encoder.encode(try await service.listInstances()), as: UTF8.self)
        case "start_instance":
            guard let avd = args["avdName"] as? String else { throw NexusDroidError.invalidConfig("Missing avdName") }
            let cold = args["coldBoot"] as? Bool ?? false
            let inst = try await service.startInstance(avdName: avd, coldBoot: cold, waitForBoot: true)
            return String(decoding: try encoder.encode(inst), as: UTF8.self)
        case "stop_instance":
            guard let avd = args["avdName"] as? String else { throw NexusDroidError.invalidConfig("Missing avdName") }
            try await service.stopInstance(avdName: avd)
            return #"{"ok":true}"#
        case "verify_egress":
            guard let avd = args["avdName"] as? String else { throw NexusDroidError.invalidConfig("Missing avdName") }
            let status = try await service.checkEgressIP(avdName: avd)
            return String(decoding: try encoder.encode(status), as: UTF8.self)
        case "set_gps":
            guard let avd = args["avdName"] as? String,
                  let cityRaw = args["city"] as? String,
                  let city = CityGPSPreset(rawValue: cityRaw) else {
                throw NexusDroidError.invalidConfig("Missing or invalid avdName/city")
            }
            try await service.setGPS(avdName: avd, city: city)
            return #"{"ok":true}"#
        case "clipboard_push":
            guard let avd = args["avdName"] as? String, let text = args["text"] as? String else {
                throw NexusDroidError.invalidConfig("Missing avdName/text")
            }
            try await service.pushClipboard(avdName: avd, text: text)
            return #"{"ok":true}"#
        case "clipboard_pull":
            guard let avd = args["avdName"] as? String else { throw NexusDroidError.invalidConfig("Missing avdName") }
            let text = try await service.pullClipboard(avdName: avd)
            return String(decoding: try encoder.encode(["text": text]), as: UTF8.self)
        default:
            throw NexusDroidError.invalidConfig("Unknown MCP tool: \(name)")
        }
    }

    private func toolDef(_ name: String, _ description: String, _ properties: [String: Any]) -> [String: Any] {
        [
            "name": name,
            "description": description,
            "inputSchema": ["type": "object", "properties": properties]
        ]
    }

    private func encodeResult(id: Any?, result: [String: Any]) -> String {
        var obj: [String: Any] = ["jsonrpc": "2.0", "result": result]
        if let id { obj["id"] = id }
        let data = (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    private func encodeError(id: Any?, code: Int, message: String) -> String {
        var obj: [String: Any] = ["jsonrpc": "2.0", "error": ["code": code, "message": SecretRedactor.redact(message)]]
        if let id { obj["id"] = id }
        let data = (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}
