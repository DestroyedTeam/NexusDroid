import Foundation

public enum ProvisioningStage: String, Codable, CaseIterable, Sendable {
    case createAVD = "create-avd"
    case coldBoot = "cold-boot"
    case rootAndShellSU = "root-and-shell-su"
    case applyIdentity = "apply-identity"
    case bindResidentialVPN = "bind-residential-vpn"
    case alignGPS = "align-gps"
    case verifyClipboard = "verify-clipboard"
}

public struct ProvisioningStageResult: Codable, Equatable, Sendable {
    public let stage: ProvisioningStage
    public let succeeded: Bool
    public let detail: String
    public let durationSeconds: Double

    public init(stage: ProvisioningStage, succeeded: Bool, detail: String, durationSeconds: Double) {
        self.stage = stage
        self.succeeded = succeeded
        self.detail = detail
        self.durationSeconds = durationSeconds
    }
}

public struct ProvisioningOptions: Codable, Equatable, Sendable {
    public var enableRoot: Bool
    public var applyIdentity: Bool
    public var bindVPN: Bool
    public var alignGPS: Bool
    public var prebuiltClashConfigPath: String?
    public var rollbackOnFailure: Bool

    public init(
        enableRoot: Bool = true,
        applyIdentity: Bool = true,
        bindVPN: Bool = true,
        alignGPS: Bool = true,
        prebuiltClashConfigPath: String? = nil,
        rollbackOnFailure: Bool = false
    ) {
        self.enableRoot = enableRoot
        self.applyIdentity = applyIdentity
        self.bindVPN = bindVPN
        self.alignGPS = alignGPS
        self.prebuiltClashConfigPath = prebuiltClashConfigPath
        self.rollbackOnFailure = rollbackOnFailure
    }
}

public struct ProvisioningReport: Codable, Equatable, Sendable {
    public let avdName: String
    public let stages: [ProvisioningStageResult]
    public let egress: EgressStatus?
    public let baselineVerified: Bool

    public var succeeded: Bool { stages.allSatisfy(\.succeeded) && baselineVerified }

    public init(avdName: String, stages: [ProvisioningStageResult], egress: EgressStatus? = nil, baselineVerified: Bool = true) {
        self.avdName = avdName
        self.stages = stages
        self.egress = egress
        self.baselineVerified = baselineVerified
    }
}

/// Staged, retryable, baseline-verified provisioning state machine (RUNTIME-F-02 / RELEASE-P1-01).
public actor ProvisioningPipelineActor {
    private let service: NexusDroidService

    public init(service: NexusDroidService) {
        self.service = service
    }

    public func run(
        request: AVDCreationRequest,
        options: ProvisioningOptions = ProvisioningOptions(),
        onProgress: (@Sendable (ProvisioningStage, String) -> Void)? = nil
    ) async throws -> ProvisioningReport {
        let baseline = ProtectedAVDGuard.captureProtectedBaseline(paths: service.paths)
        var results: [ProvisioningStageResult] = []
        var createdAVD = false
        var verifiedEgress: EgressStatus?
        var createdInstance: AVDInstance?

        do {
            // Stage 1: Create AVD + config.ini
            let s1Start = Date()
            onProgress?(.createAVD, "Creating AVD '\(request.name)'...")
            let inst = try await service.createInstance(request)
            createdAVD = true
            createdInstance = inst
            let s1Msg = "Created \(inst.name) (API \(inst.hardware.apiLevel), \(inst.hardware.ramMB) MB)"
            results.append(ProvisioningStageResult(stage: .createAVD, succeeded: true, detail: s1Msg, durationSeconds: Date().timeIntervalSince(s1Start)))
            onProgress?(.createAVD, s1Msg)

            // Stage 2: Cold Boot + Guest RAM check
            let s2Start = Date()
            onProgress?(.coldBoot, "Cold-booting '\(request.name)'...")
            let running = try await service.startInstance(avdName: request.name, coldBoot: true, waitForBoot: true)
            let s2Msg: String
            if let serial = running.adbSerial, let memMB = try? await service.adb.readGuestMemTotalMB(serial: serial) {
                s2Msg = "Booted \(serial), Guest MemTotal=\(memMB) MB"
            } else {
                s2Msg = "Booted \(running.adbSerial ?? "emulator")"
            }
            results.append(ProvisioningStageResult(stage: .coldBoot, succeeded: true, detail: s2Msg, durationSeconds: Date().timeIntervalSince(s2Start)))
            onProgress?(.coldBoot, s2Msg)

            // Stage 3: Isolated Magisk Root + Shell SU
            if options.enableRoot, let inst = createdInstance {
                let s3Start = Date()
                onProgress?(.rootAndShellSU, "Patching isolated Magisk ramdisk & granting Shell SU...")
                let ramdiskURL = try await service.rootInstance(avdName: request.name, hardware: inst.hardware)
                try await service.stopInstance(avdName: request.name)
                _ = try await service.startInstance(avdName: request.name, coldBoot: true, waitForBoot: true)
                try await service.grantShellPermanentRoot(avdName: request.name)
                let s3Msg = "Rooted via isolated ramdisk \(ramdiskURL.lastPathComponent) + Shell SU granted"
                results.append(ProvisioningStageResult(stage: .rootAndShellSU, succeeded: true, detail: s3Msg, durationSeconds: Date().timeIntervalSince(s3Start)))
                onProgress?(.rootAndShellSU, s3Msg)
            }

            // Stage 4: Persistent Resetprop Device Identity + Read-back Verification
            if options.applyIdentity, let rawIdentity = createdInstance?.metadata.deviceIdentity ?? request.deviceIdentity {
                let s4Start = Date()
                onProgress?(.applyIdentity, "Applying persistent Magisk resetprop identity...")
                let effectiveIdentity: DeviceIdentity
                if let city = request.boundCityPreset {
                    effectiveIdentity = DeviceIdentityEngine.alignIdentity(
                        rawIdentity,
                        to: city,
                        allowNonDefaultLocale: rawIdentity.allowNonDefaultLocale
                    )
                } else {
                    var normalized = rawIdentity
                    normalized.locale = DeviceIdentity.normalizedDisplayLocale(
                        rawIdentity.locale,
                        allowNonDefault: rawIdentity.allowNonDefaultLocale
                    )
                    effectiveIdentity = normalized
                }
                let verify = try await service.applyIdentityAndVerify(avdName: request.name, identity: effectiveIdentity)
                guard verify.allMatched else {
                    let s4Fail = "Identity verification failed: mismatched \(verify.mismatchedFields.joined(separator: ", "))"
                    results.append(ProvisioningStageResult(stage: .applyIdentity, succeeded: false, detail: s4Fail, durationSeconds: Date().timeIntervalSince(s4Start)))
                    onProgress?(.applyIdentity, s4Fail)
                    throw NexusDroidError.verificationFailed(s4Fail)
                }
                let s4Msg = "Verified \(verify.brand) \(verify.model) (IMEI \(verify.imei))"
                results.append(ProvisioningStageResult(stage: .applyIdentity, succeeded: true, detail: s4Msg, durationSeconds: Date().timeIntervalSince(s4Start)))
                onProgress?(.applyIdentity, s4Msg)
            }

            // Stage 5: Fixed Residential IP VPN + Leak Guard + Country Match
            if options.bindVPN, let node = request.boundProxyNode, !node.isEmpty {
                let s5Start = Date()
                onProgress?(.bindResidentialVPN, "Binding Clash Meta VPN to '\(node)'...")
                let prebuiltURL = options.prebuiltClashConfigPath.map { URL(fileURLWithPath: $0) }
                let egress = try await service.provisionVPN(
                    avdName: request.name,
                    boundNodeName: node,
                    fallbackNodeName: request.fallbackProxyNode,
                    prebuiltConfigURL: prebuiltURL,
                    lockdown: false
                )
                verifiedEgress = egress
                let s5Msg = egress.map { "VPN active -> \($0.summary) (\($0.org))" } ?? "VPN active (tun0)"
                results.append(ProvisioningStageResult(stage: .bindResidentialVPN, succeeded: true, detail: s5Msg, durationSeconds: Date().timeIntervalSince(s5Start)))
                onProgress?(.bindResidentialVPN, s5Msg)
            }

            // Stage 6: Align City GPS
            if options.alignGPS, let city = request.boundCityPreset {
                let s6Start = Date()
                onProgress?(.alignGPS, "Aligning GPS to \(city.displayName)...")
                try await service.setGPS(avdName: request.name, city: city)
                let s6Msg = "GPS aligned to \(city.displayName) (\(city.latitude), \(city.longitude))"
                results.append(ProvisioningStageResult(stage: .alignGPS, succeeded: true, detail: s6Msg, durationSeconds: Date().timeIntervalSince(s6Start)))
                onProgress?(.alignGPS, s6Msg)
            }

            // Stage 7: UTF-8 Clipboard Smoke (fail-closed on read-back mismatch — R6-P1-09)
            let s7Start = Date()
            onProgress?(.verifyClipboard, "Verifying bidirectional UTF-8 clipboard...")
            let probe = "NexusDroid-OK-中文"
            try await service.pushClipboard(avdName: request.name, text: probe)
            let pulled = try await service.pullClipboard(avdName: request.name)
            let clipboardMatched = (pulled == probe)
            let s7Msg = clipboardMatched
                ? "gRPC UTF-8 clipboard round-trip verified"
                : "Clipboard round-trip mismatch: expected '\(probe)', got '\(SecretRedactor.redact(pulled))'"
            results.append(ProvisioningStageResult(
                stage: .verifyClipboard,
                succeeded: clipboardMatched,
                detail: s7Msg,
                durationSeconds: Date().timeIntervalSince(s7Start)
            ))
            onProgress?(.verifyClipboard, s7Msg)
            if !clipboardMatched && options.rollbackOnFailure {
                throw NexusDroidError.verificationFailed(s7Msg)
            }
        } catch let pipelineError {
            if options.rollbackOnFailure && createdAVD {
                try? await service.deleteInstance(avdName: request.name)
            }
            do {
                try ProtectedAVDGuard.verifyProtectedBaseline(baseline)
            } catch let baselineError {
                throw NexusDroidError.verificationFailed(
                    "Protected baseline verification failed after provisioning error: \(baselineError.localizedDescription); original error: \(pipelineError.localizedDescription)"
                )
            }
            throw pipelineError
        }

        try ProtectedAVDGuard.verifyProtectedBaseline(baseline)
        return ProvisioningReport(avdName: request.name, stages: results, egress: verifiedEgress, baselineVerified: true)
    }
}
