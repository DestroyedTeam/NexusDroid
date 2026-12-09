import AppKit
import NexusDroidCore
import SwiftUI
import UniformTypeIdentifiers

struct CreationWizardView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    @Bindable var viewModel: DroidViewModel
    let localization: LocalizationStore

    @State private var step: Int = 1
    @State private var scenario: ScenarioPreset = .lightweightGoogle
    @State private var avdName: String = "AVD_KR_Seoul"
    @State private var hardware: HardwareSpec = ScenarioPreset.lightweightGoogle.defaultHardware
    @State private var ramText: String = "3072"
    @State private var selectedPresetID: String = DeviceIdentityEngine.presetLibrary.first?.id ?? "samsung-sm-s9180"
    @State private var identity: DeviceIdentity = DeviceIdentityEngine.generateRandomIdentity(
        from: DeviceIdentityEngine.presetLibrary[0]
    )

    // Step 3: Network, GPS & Auto-Provision Pipeline
    @State private var residentialOnly: Bool = true
    @State private var nodeSearch: String = ""
    @State private var selectedProxyNode: ClashProxyNode? = nil
    @State private var selectedCityPreset: CityGPSPreset? = nil
    @State private var autoProvisionPipeline: Bool = true
    @State private var pipelineEnableRoot: Bool = true
    @State private var pipelineApplyIdentity: Bool = true
    @State private var pipelineBindVPN: Bool = true
    @State private var pipelineAlignGPS: Bool = true

    // MuMu Import
    @State private var mumuProfiles: [MuMuImportProfile] = []
    @State private var showMuMuPicker: Bool = false

    // Creation & Provisioning state
    @State private var isCreating: Bool = false
    @State private var creationError: String? = nil
    @State private var currentStage: ProvisioningStage? = nil
    @State private var completedStages: Set<ProvisioningStage> = []
    @State private var stageDetails: [ProvisioningStage: String] = [:]

    private var s: DroidStrings { localization.strings }

    private var activePipelineStages: [ProvisioningStage] {
        var list: [ProvisioningStage] = [.createAVD, .coldBoot]
        if pipelineEnableRoot { list.append(.rootAndShellSU) }
        if pipelineApplyIdentity { list.append(.applyIdentity) }
        if pipelineBindVPN, selectedProxyNode != nil { list.append(.bindResidentialVPN) }
        if pipelineAlignGPS, selectedCityPreset != nil { list.append(.alignGPS) }
        list.append(.verifyClipboard)
        return list
    }

    private var nameValidationError: String? {
        let trimmed = avdName.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            try ProtectedAVDGuard.validateAVDName(trimmed)
        } catch {
            return s.wizardNameInvalid
        }
        if viewModel.isProtectedAVD(trimmed) {
            return s.wizardProtectedName
        }
        if viewModel.instances.contains(where: { $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            return s.wizardDuplicateName
        }
        return nil
    }

    private var filteredNodes: [ClashProxyNode] {
        viewModel.hostClashNodes.filter { node in
            if residentialOnly && !node.isResidentialCandidate { return false }
            let q = nodeSearch.trimmingCharacters(in: .whitespacesAndNewlines)
            if q.isEmpty { return true }
            return node.name.localizedCaseInsensitiveContains(q) || node.type.localizedCaseInsensitiveContains(q)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider().opacity(0.6)

            if let creationError {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(NexusTokens.dangerForeground(for: colorScheme))
                    Text(creationError)
                        .font(.system(size: 11.5, weight: .medium))
                    Spacer()
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 8)
                .background(NexusTokens.danger.opacity(0.14))
            }

            ScrollView {
                VStack(alignment: .leading, spacing: NexusTokens.spaceMD) {
                    switch step {
                    case 1: step1ScenarioCards
                    case 2: step2HardwareAndIdentity
                    default: step3NetworkAndReview
                    }
                }
                .padding(20)
            }

            Divider().opacity(0.6)
            footerBar
        }
        .frame(width: 740, height: 630)
        .background(NexusTokens.pageBackground(for: colorScheme))
        .onAppear {
            viewModel.refreshHostClashNodes()
            // Pick a clean default name that doesn't collide
            if viewModel.instances.contains(where: { $0.name == avdName }) {
                avdName = "AVD_Droid_\(viewModel.instances.count + 1)"
            }
            if let firstInstalled = viewModel.installedImages.first(where: { $0.apiLevel == 33 && $0.tag == SystemImageTag.googleApisPlaystore.rawValue })
                ?? viewModel.installedImages.first {
                hardware.apiLevel = firstInstalled.apiLevel
                if let tag = SystemImageTag(rawValue: firstInstalled.tag) {
                    hardware.imageTag = tag
                }
                hardware.abi = firstInstalled.abi
            }
        }
        .sheet(isPresented: $showMuMuPicker) {
            mumuImportSheet
        }
    }

    // MARK: - Header & Stepper

    private var headerBar: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(s.wizardTitle)
                    .font(.system(size: 16, weight: .bold))
                Text(s.wizardSubtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
            Spacer()

            HStack(spacing: 6) {
                stepPill(1, title: localization.tr("1. 按用途选配", "1. Scenario"))
                stepPill(2, title: localization.tr("2. 硬件与改机", "2. Specs & ID"))
                stepPill(3, title: localization.tr("3. 家宽与定位", "3. IP & GPS"))
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private func stepPill(_ index: Int, title: String) -> some View {
        let active = step == index
        let done = step > index
        return Button {
            if !isCreating { step = index }
        } label: {
            NexusBadgePill(
                text: title,
                systemImage: done ? "checkmark.circle.fill" : nil,
                tint: active ? NexusTokens.brandPrimary : (done ? NexusTokens.live : .secondary),
                filled: active
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Step 1: 4 Scenario Preset Cards

    private var step1ScenarioCards: some View {
        VStack(alignment: .leading, spacing: NexusTokens.spaceMD) {
            NexusSectionHeader(s.wizardChoosePreset, subtitle: s.wizardPresetSubtitle, systemImage: "sparkles")

            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: NexusTokens.spaceMD) {
                ForEach(ScenarioPreset.allCases) { preset in
                    let selected = scenario == preset
                    let hw = preset.defaultHardware
                    LiquidGlassCard(
                        cornerRadius: NexusTokens.radiusCard,
                        padding: 14,
                        isHighlighted: selected,
                        highlightColor: NexusTokens.brandPrimary
                    ) {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Image(systemName: iconForPreset(preset))
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(selected ? NexusTokens.accentForeground(for: colorScheme) : .secondary)
                                Spacer()
                                if preset == .lightweightGoogle {
                                    NexusBadgePill(text: s.labelRecommended, tint: NexusTokens.liveForeground(for: colorScheme))
                                }
                            }

                            Text(s.scenarioTitle(preset))
                                .font(.system(size: 13.5, weight: .bold))
                                .foregroundStyle(.primary)

                            Text(s.scenarioSummary(preset))
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)

                            Spacer(minLength: 4)

                            HStack(spacing: 6) {
                                NexusBadgePill(text: "API \(hw.apiLevel)", tint: .secondary)
                                NexusBadgePill(text: "\(hw.cpuCores) vCPU", tint: .secondary)
                                NexusBadgePill(text: "\(hw.ramMB) MB", tint: NexusTokens.accentForeground(for: colorScheme))
                            }
                        }
                        .frame(maxWidth: .infinity, minHeight: 135, alignment: .topLeading)
                    }
                    .contentShape(RoundedRectangle(cornerRadius: NexusTokens.radiusCard, style: .continuous))
                    .onTapGesture {
                        scenario = preset
                        hardware = preset.defaultHardware
                        ramText = String(hardware.ramMB)
                    }
                }
            }
        }
    }

    private func iconForPreset(_ preset: ScenarioPreset) -> String {
        switch preset {
        case .lightweightGoogle: return "person.2.badge.gearshape.fill"
        case .packetCapture: return "waveform.path.ecg.rectangle"
        case .minimalAutomation: return "terminal.fill"
        case .custom: return "slider.horizontal.3"
        }
    }

    // MARK: - Step 2: Name, Hardware & Device Identity

    private var step2HardwareAndIdentity: some View {
        VStack(alignment: .leading, spacing: NexusTokens.spaceMD) {
            // AVD Name & System Image
            LiquidGlassCard(padding: 14) {
                VStack(alignment: .leading, spacing: 10) {
                    NexusSectionHeader(s.wizardHardwareTitle, subtitle: s.hardwareSubtitle, systemImage: "cpu")

                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(s.wizardName).font(.system(size: 11.5, weight: .semibold))
                            TextField(s.wizardNamePlaceholder, text: $avdName)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 12.5, weight: .medium, design: .monospaced))
                            if let err = nameValidationError {
                                Text(err)
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(NexusTokens.dangerForeground(for: colorScheme))
                            }
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            Text(s.wizardAndroidVersion).font(.system(size: 11.5, weight: .semibold))
                            Picker("", selection: $hardware.apiLevel) {
                                ForEach([30, 31, 32, 33, 34, 35, 36], id: \.self) { api in
                                    let installed = viewModel.installedImages.contains(where: { $0.apiLevel == api })
                                    Text("Android API \(api)\(installed ? " ✓" : "")").tag(api)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 155)
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            Text(s.wizardImageFlavor).font(.system(size: 11.5, weight: .semibold))
                            Picker("", selection: $hardware.imageTag) {
                                ForEach(SystemImageTag.allCases) { tag in
                                    Text(s.imageTagTitle(tag)).tag(tag)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 165)
                        }
                    }

                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(s.wizardCPUCores).font(.system(size: 11)).foregroundStyle(.secondary)
                            Picker("", selection: $hardware.cpuCores) {
                                ForEach([1, 2, 4, 6, 8], id: \.self) { c in
                                    Text("\(c) vCPU").tag(c)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 90)
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            Text(s.wizardRAM).font(.system(size: 11)).foregroundStyle(.secondary)
                            TextField("3072", text: $ramText)
                                .textFieldStyle(.roundedBorder)
                                .font(NexusTokens.monoValue)
                                .frame(width: 85)
                                .onChange(of: ramText) { _, val in
                                    let digits = val.filter(\.isNumber)
                                    if digits != val { ramText = digits }
                                    if let num = Int(digits), num >= 512 { hardware.ramMB = num }
                                }
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            Text(s.hardwareResolution).font(.system(size: 11)).foregroundStyle(.secondary)
                            HStack(spacing: 4) {
                                NexusActionButton("720×1600", variant: hardware.screenWidth == 720 && hardware.screenHeight == 1600 ? .primary : .secondary, size: .mini) {
                                    hardware.screenWidth = 720; hardware.screenHeight = 1600; hardware.screenDPI = 320
                                }
                                NexusActionButton("720×1280", variant: hardware.screenWidth == 720 && hardware.screenHeight == 1280 ? .primary : .secondary, size: .mini) {
                                    hardware.screenWidth = 720; hardware.screenHeight = 1280; hardware.screenDPI = 280
                                }
                                NexusActionButton("1080×2400", variant: hardware.screenWidth == 1080 ? .primary : .secondary, size: .mini) {
                                    hardware.screenWidth = 1080; hardware.screenHeight = 2400; hardware.screenDPI = 420
                                }
                            }
                        }

                        Spacer()

                        VStack(alignment: .leading, spacing: 4) {
                            Text(s.hardwareDPI).font(.system(size: 11)).foregroundStyle(.secondary)
                            TextField("320", value: $hardware.screenDPI, format: .number)
                                .textFieldStyle(.roundedBorder)
                                .font(NexusTokens.monoValue)
                                .frame(width: 60)
                        }
                    }

                    LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading), GridItem(.flexible(), alignment: .leading)], spacing: 8) {
                        Toggle(s.hardwareKeyboard, isOn: $hardware.hardwareKeyboard)
                            .toggleStyle(NexusSwitchStyle())
                            .font(.system(size: 11.5, weight: .medium))
                        Toggle(s.wizardDisableAnimations, isOn: $hardware.disableAnimations)
                            .toggleStyle(NexusSwitchStyle())
                            .font(.system(size: 11.5))
                        Toggle(s.wizardDisableCameras, isOn: $hardware.disableCameras)
                            .toggleStyle(NexusSwitchStyle())
                            .font(.system(size: 11.5))
                        Toggle(s.wizardHeadless, isOn: $hardware.headless)
                            .toggleStyle(NexusSwitchStyle())
                            .font(.system(size: 11.5))
                    }
                }
            }

            // Device Model Preset + 1-click Luhn IMEI + MuMu Import
            LiquidGlassCard(padding: 14) {
                VStack(alignment: .leading, spacing: 10) {
                    NexusSectionHeader(s.wizardIdentityTitle, subtitle: s.wizardIdentitySubtitle, systemImage: "person.text.rectangle") {
                        NexusActionButton(s.identityImportMuMu, systemImage: "square.and.arrow.down", variant: .secondary, size: .mini) {
                            loadMuMuProfiles()
                        }
                    }

                    DeviceCatalogPickerView(
                        selectedPresetID: $selectedPresetID,
                        localization: localization,
                        listHeight: 185
                    ) { preset in
                        let prevLocale = identity.locale
                        let prevOverride = identity.allowNonDefaultLocale
                        var generated = DeviceIdentityEngine.generateRandomIdentity(from: preset)
                        generated.allowNonDefaultLocale = prevOverride
                        generated.locale = DeviceIdentity.normalizedDisplayLocale(prevLocale, allowNonDefault: prevOverride)
                        identity = generated
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(s.identityIMEI).font(.system(size: 11)).foregroundStyle(.secondary)
                            let valid = DeviceIdentityEngine.isValidLuhn(identity.imei)
                            NexusBadgePill(
                                text: valid ? s.identityLuhnValid : s.identityLuhnInvalid,
                                systemImage: valid ? "checkmark.circle.fill" : "xmark.circle.fill",
                                tint: valid ? NexusTokens.liveForeground(for: colorScheme) : NexusTokens.dangerForeground(for: colorScheme)
                            )
                        }
                        HStack(spacing: 6) {
                            TextField("IMEI", text: $identity.imei)
                                .textFieldStyle(.roundedBorder)
                                .font(NexusTokens.monoValue)
                            NexusActionButton(s.identityGenerateIMEI, systemImage: "die.face.5", variant: .secondary, size: .mini) {
                                let tac = DeviceIdentityEngine.presetLibrary.first(where: { $0.id == selectedPresetID })?.tacPrefix ?? "35678911"
                                identity.imei = DeviceIdentityEngine.generateValidIMEI(tacPrefix: tac)
                            }
                        }
                    }

                    HStack(spacing: 10) {
                        NexusBadgePill(text: "\(identity.brand) \(identity.model)", tint: .secondary)
                        if !identity.miitModel.isEmpty {
                            NexusBadgePill(text: "MIIT: \(identity.miitModel)", tint: .secondary)
                        }
                        NexusBadgePill(text: "SN: \(identity.serialNo)", tint: .secondary)
                        NexusBadgePill(text: "MAC: \(identity.wifiMAC)", tint: .secondary)
                    }

                    Divider().opacity(0.5)

                    // Req 1: System Display Language Selector (Default strictly en-US / zh-CN)
                    VStack(alignment: .leading, spacing: 7) {
                        HStack(alignment: .center, spacing: 8) {
                            VStack(alignment: .leading, spacing: 1.5) {
                                Text(s.identityDisplayLanguage)
                                    .font(.system(size: 11.5, weight: .semibold))
                                Text(s.identityDisplayLanguageNote)
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            NexusSegmentedControl(
                                options: PreferredDisplayLocale.allCases,
                                selection: Binding(
                                    get: {
                                        let normalized = DeviceIdentity.normalizedDisplayLocale(identity.locale, allowNonDefault: false)
                                        return PreferredDisplayLocale(rawValue: normalized) ?? .englishUS
                                    },
                                    set: { picked in
                                        identity.allowNonDefaultLocale = false
                                        identity.locale = picked.rawValue
                                    }
                                ),
                                title: { loc in
                                    switch loc {
                                    case .englishUS: return "English (en-US)"
                                    case .chineseCN: return "简体中文 (zh-CN)"
                                    }
                                }
                            )
                            .disabled(identity.allowNonDefaultLocale)
                            .opacity(identity.allowNonDefaultLocale ? 0.55 : 1.0)
                        }

                        HStack(spacing: 10) {
                            Toggle(s.identityOverrideLocale, isOn: $identity.allowNonDefaultLocale)
                                .toggleStyle(NexusSwitchStyle())
                                .font(.system(size: 11))
                                .onChange(of: identity.allowNonDefaultLocale) { _, allowCustom in
                                    if !allowCustom {
                                        identity.locale = DeviceIdentity.normalizedDisplayLocale(identity.locale, allowNonDefault: false)
                                    }
                                }

                            if identity.allowNonDefaultLocale {
                                TextField(s.identityCustomLocalePlaceholder, text: $identity.locale)
                                    .textFieldStyle(.roundedBorder)
                                    .font(NexusTokens.monoCaption)
                                    .frame(maxWidth: 200)
                            }
                            Spacer()
                        }
                    }
                }
            }
        }
    }

    // MARK: - Step 3: Optional Residential IP + City GPS + Summary

    private var step3NetworkAndReview: some View {
        VStack(alignment: .leading, spacing: NexusTokens.spaceMD) {
            LiquidGlassCard(padding: 14) {
                VStack(alignment: .leading, spacing: 10) {
                    NexusSectionHeader(
                        s.wizardBindNode,
                        subtitle: localization.tr("可选：从本机 Clash Party 选择唯一固定家宽节点（支持自动匹配城市 GPS）", "Optional: Bind a fixed residential proxy node from host Clash Party"),
                        systemImage: "network"
                    ) {
                        HStack(spacing: 6) {
                            NexusChipToggle(
                                title: localization.tr("仅家宽", "Residential"),
                                activeIcon: "house.fill",
                                inactiveIcon: "house",
                                isOn: $residentialOnly
                            )
                            if selectedProxyNode != nil {
                                NexusActionButton(localization.tr("清除绑定", "Clear"), variant: .secondary, size: .mini) {
                                    selectedProxyNode = nil
                                }
                            }
                        }
                    }

                    TextField(localization.tr("搜索 Clash 节点…", "Filter Clash nodes…"), text: $nodeSearch)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12))

                    if filteredNodes.isEmpty {
                        Text(localization.tr("未找到匹配的本机 Clash Party 节点（可跳过，创建后再绑定）。", "No matching host Clash Party nodes found (optional — you can bind later)."))
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 6)
                    } else {
                        ScrollView {
                            LazyVStack(spacing: 5) {
                                ForEach(filteredNodes.prefix(60)) { node in
                                    let isChosen = selectedProxyNode?.name == node.name
                                    HStack(spacing: 8) {
                                        Image(systemName: isChosen ? "checkmark.circle.fill" : "circle")
                                            .foregroundStyle(isChosen ? NexusTokens.brandPrimary : .secondary)
                                        Text(node.name)
                                            .font(.system(size: 12, weight: isChosen ? .semibold : .regular))
                                            .lineLimit(1)
                                        Spacer()
                                        if node.isGroupARelay {
                                            NexusBadgePill(text: "Relay ᴬ", tint: NexusTokens.liveForeground(for: colorScheme))
                                        }
                                        if node.isResidentialCandidate {
                                            NexusBadgePill(text: localization.tr("家宽", "Res"), tint: NexusTokens.infoForeground(for: colorScheme))
                                        }
                                        NexusBadgePill(text: node.type, tint: .secondary)
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 5)
                                    .background(
                                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                                            .fill(isChosen ? NexusTokens.brandAccentSurface : Color.primary.opacity(0.03))
                                    )
                                    .contentShape(Rectangle())
                                    .onTapGesture {
                                        selectedProxyNode = node
                                        if let suggested = node.suggestedCityPreset {
                                            selectedCityPreset = suggested
                                        }
                                    }
                                }
                            }
                        }
                        .frame(maxHeight: 165)
                    }

                    // City GPS Match
                    HStack(spacing: 8) {
                        Text(s.wizardBindCity)
                            .font(.system(size: 11.5, weight: .semibold))
                        Picker("", selection: $selectedCityPreset) {
                            Text(localization.tr("不预设", "None")).tag(CityGPSPreset?.none)
                            ForEach(CityGPSPreset.allCases) { city in
                                Text("\(s.cityTitle(city)) (\(city.timezone))").tag(CityGPSPreset?.some(city))
                            }
                        }
                        .labelsHidden()
                        .frame(width: 240)
                        Spacer()
                    }
                }
            }

            // Auto-Provision Pipeline Card (RUNTIME-F-02)
            LiquidGlassCard(
                padding: 14,
                isHighlighted: autoProvisionPipeline,
                highlightColor: NexusTokens.brandPrimary
            ) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .center, spacing: 10) {
                        Image(systemName: "wand.and.stars")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(autoProvisionPipeline ? NexusTokens.accentForeground(for: colorScheme) : .secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(localization.tr("自动编排流水线（启动 + Root + 改机 + 家宽 VPN）", "Auto-Provision Pipeline (Boot + Root + Identity + VPN)"))
                                .font(.system(size: 12.5, weight: .bold))
                            Text(localization.tr("创建后按阶段自动执行冷启动、隔离 Magisk、持久化设备指纹、固定家宽 VPN 与剪贴板校验", "Automatically executes Create → Cold Boot → Root → Identity → VPN → GPS → Clipboard"))
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Toggle("", isOn: $autoProvisionPipeline)
                            .labelsHidden()
                            .toggleStyle(NexusSwitchStyle())
                            .disabled(isCreating)
                    }

                    if autoProvisionPipeline {
                        Divider().opacity(0.5)

                        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], alignment: .leading, spacing: 8) {
                            Toggle(localization.tr("隔离 Magisk Root + Shell SU", "Isolated Root & Shell SU"), isOn: $pipelineEnableRoot)
                                .toggleStyle(NexusSwitchStyle())
                                .font(.system(size: 11.5))
                                .disabled(isCreating)

                            Toggle(localization.tr("持久化设备身份 (resetprop)", "Apply Device Identity"), isOn: $pipelineApplyIdentity)
                                .toggleStyle(NexusSwitchStyle())
                                .font(.system(size: 11.5))
                                .disabled(isCreating)

                            Toggle(
                                selectedProxyNode == nil
                                    ? localization.tr("绑定家宽 VPN（未选节点将跳过）", "Bind VPN (skipped: no node)")
                                    : localization.tr("绑定固定家宽 VPN", "Bind Residential VPN"),
                                isOn: $pipelineBindVPN
                            )
                            .toggleStyle(NexusSwitchStyle())
                            .font(.system(size: 11.5))
                            .disabled(isCreating)

                            Toggle(
                                selectedCityPreset == nil
                                    ? localization.tr("对齐城市 GPS（未选城市将跳过）", "Align GPS (skipped: no city)")
                                    : localization.tr("对齐城市 GPS 定位", "Align City GPS"),
                                isOn: $pipelineAlignGPS
                            )
                            .toggleStyle(NexusSwitchStyle())
                            .font(.system(size: 11.5))
                            .disabled(isCreating)
                        }
                    }

                    if isCreating && autoProvisionPipeline {
                        Divider().opacity(0.5)

                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 6) {
                                ProgressView()
                                    .controlSize(.small)
                                Text(viewModel.provisioningStageText ?? localization.tr("正在执行编排流水线…", "Running provisioning pipeline…"))
                                    .font(NexusTokens.monoCaption)
                                    .foregroundStyle(NexusTokens.accentForeground(for: colorScheme))
                                    .lineLimit(1)
                                Spacer()
                            }

                            ForEach(activePipelineStages, id: \.self) { stage in
                                let isDone = completedStages.contains(stage)
                                let isActive = currentStage == stage && !isDone
                                HStack(spacing: 8) {
                                    if isDone {
                                        Image(systemName: "checkmark.circle.fill")
                                            .font(.system(size: 11.5))
                                            .foregroundStyle(NexusTokens.liveForeground(for: colorScheme))
                                    } else if isActive {
                                        ProgressView()
                                            .controlSize(.mini)
                                            .frame(width: 12, height: 12)
                                    } else {
                                        Image(systemName: "circle")
                                            .font(.system(size: 11))
                                            .foregroundStyle(.secondary.opacity(0.6))
                                    }

                                    Text(s.provisioningStageTitle(stage))
                                        .font(.system(size: 11.5, weight: isActive ? .semibold : .medium))
                                        .foregroundStyle(isDone || isActive ? .primary : .secondary)

                                    Spacer()

                                    if let detail = stageDetails[stage] {
                                        Text(detail)
                                            .font(NexusTokens.monoCaption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .truncationMode(.tail)
                                    }
                                }
                                .padding(.vertical, 1)
                            }
                        }
                    }
                }
            }

            // Summary Card
            LiquidGlassCard(padding: 14, isHighlighted: !autoProvisionPipeline, highlightColor: NexusTokens.brandPrimary) {
                VStack(alignment: .leading, spacing: 8) {
                    NexusSectionHeader(s.wizardReviewSummary, systemImage: "checkmark.seal.fill")
                    HStack(spacing: 16) {
                        summaryItem(s.wizardName, avdName)
                        summaryItem(s.wizardScenario, s.scenarioTitle(scenario))
                        summaryItem(s.hardwareAPI, "API \(hardware.apiLevel) (\(hardware.imageTag.displayName))")
                    }
                    HStack(spacing: 16) {
                        summaryItem(s.hardwareTitle, "\(hardware.cpuCores) vCPU · \(hardware.ramMB) MB · \(hardware.resolutionSummary) · KB:\(hardware.hardwareKeyboard ? "yes" : "no")")
                        summaryItem(s.identityTitle, "\(identity.displayTitle) · \(DeviceIdentity.normalizedDisplayLocale(identity.locale, allowNonDefault: identity.allowNonDefaultLocale))")
                    }
                    if let node = selectedProxyNode {
                        summaryItem(s.networkBoundNode, node.name)
                    }
                }
            }
        }
    }

    private func summaryItem(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                .lineLimit(1)
        }
    }

    // MARK: - Footer

    private var footerBar: some View {
        HStack {
            NexusActionButton(s.wizardClose, variant: .secondary, size: .regular) {
                dismiss()
            }
            .disabled(isCreating)

            if isCreating, let stageText = viewModel.provisioningStageText {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.small)
                    Text(stageText)
                        .font(NexusTokens.monoCaption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .frame(maxWidth: 320, alignment: .leading)
            }

            Spacer()

            if step > 1 {
                NexusActionButton(s.wizardBack, systemImage: "chevron.left", variant: .secondary, size: .regular) {
                    step -= 1
                }
                .disabled(isCreating)
            }

            if step < 3 {
                NexusActionButton(s.wizardNext, systemImage: "chevron.right", variant: .primary, size: .regular) {
                    step += 1
                }
                .disabled(step == 2 && nameValidationError != nil)
            } else {
                NexusActionButton(
                    isCreating
                        ? (autoProvisionPipeline ? localization.tr("自动编排中…", "Provisioning…") : s.wizardCreating)
                        : (autoProvisionPipeline ? localization.tr("创建并自动编排", "Create & Auto-Provision") : s.wizardCreate),
                    systemImage: isCreating ? "hourglass" : (autoProvisionPipeline ? "wand.and.stars" : "plus.circle.fill"),
                    variant: .primary,
                    size: .regular
                ) {
                    createAVD()
                }
                .disabled(isCreating || nameValidationError != nil)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    // MARK: - MuMu Import Sheet

    private var mumuImportSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(s.identityImportMuMu)
                    .font(.system(size: 15, weight: .bold))
                Spacer()
                NexusActionButton(s.actionBrowse, systemImage: "folder", variant: .secondary, size: .mini) {
                    pickCustomMuMuFile()
                }
            }

            if mumuProfiles.isEmpty {
                Text(localization.tr("默认路径未发现 MuMu 备份文件，可点击「浏览…」选择 vm_profiles_backup.json。", "No MuMu profiles found at default path. Click Browse to pick vm_profiles_backup.json."))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 16)
            } else {
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach(mumuProfiles) { profile in
                            LiquidGlassCard(padding: 10) {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("\(profile.vmName) (\(profile.vmKey))")
                                            .font(.system(size: 12.5, weight: .semibold))
                                        Text("\(profile.identity.displayTitle) · IMEI \(profile.identity.imei)")
                                            .font(NexusTokens.monoCaption)
                                            .foregroundStyle(.secondary)
                                        Text(profile.hardwareSummary)
                                            .font(.system(size: 10.5))
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    NexusActionButton(s.actionImport, variant: .primary, size: .mini) {
                                        identity = profile.identity
                                        if let pid = profile.identity.presetID {
                                            selectedPresetID = pid
                                        }
                                        showMuMuPicker = false
                                    }
                                }
                            }
                        }
                    }
                }
            }

            HStack {
                Spacer()
                NexusActionButton(s.actionClose, variant: .secondary, size: .compact) {
                    showMuMuPicker = false
                }
            }
        }
        .padding(18)
        .frame(width: 500, height: 380)
    }

    private func loadMuMuProfiles() {
        mumuProfiles = viewModel.importMuMuBackup()
        showMuMuPicker = true
    }

    private func pickCustomMuMuFile() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.json]
        if panel.runModal() == .OK, let url = panel.url {
            mumuProfiles = viewModel.importMuMuBackup(from: url)
        }
    }

    private func createAVD() {
        guard nameValidationError == nil else { return }
        isCreating = true
        creationError = nil
        currentStage = nil
        completedStages = []
        stageDetails = [:]

        var normalizedIdentity = identity
        normalizedIdentity.locale = DeviceIdentity.normalizedDisplayLocale(
            identity.locale,
            allowNonDefault: identity.allowNonDefaultLocale
        )
        let request = AVDCreationRequest(
            name: avdName.trimmingCharacters(in: .whitespacesAndNewlines),
            scenario: scenario,
            hardware: hardware,
            deviceIdentity: normalizedIdentity,
            boundProxyNode: selectedProxyNode?.name,
            boundCityPreset: selectedCityPreset,
            packetCapture: PacketCaptureConfig(enabled: scenario == .packetCapture)
        )

        if autoProvisionPipeline {
            let options = ProvisioningOptions(
                enableRoot: pipelineEnableRoot,
                applyIdentity: pipelineApplyIdentity,
                bindVPN: pipelineBindVPN,
                alignGPS: pipelineAlignGPS
            )
            let plannedStages = activePipelineStages
            Task {
                let report = await viewModel.provisionInstance(request: request, options: options) { stage, detail in
                    if let stageIdx = plannedStages.firstIndex(of: stage) {
                        for prev in plannedStages.prefix(stageIdx) {
                            completedStages.insert(prev)
                        }
                    }
                    currentStage = stage
                    stageDetails[stage] = detail
                }
                if let report {
                    for res in report.stages where res.succeeded {
                        completedStages.insert(res.stage)
                        stageDetails[res.stage] = res.detail
                    }
                    currentStage = nil
                    isCreating = false
                    dismiss()
                } else {
                    isCreating = false
                    creationError = viewModel.errorBanner ?? localization.tr("自动编排失败，请检查 SDK 镜像、rootAVD 与 Clash 配置。", "Auto-provisioning failed. Check SDK images, rootAVD, and Clash configuration.")
                }
            }
        } else {
            Task {
                let created = await viewModel.createInstance(request)
                isCreating = false
                if created != nil {
                    dismiss()
                } else {
                    creationError = viewModel.errorBanner ?? localization.tr("创建失败，请检查 SDK 镜像与配置。", "Failed to create AVD. Check SDK images & logs.")
                }
            }
        }
    }
}
