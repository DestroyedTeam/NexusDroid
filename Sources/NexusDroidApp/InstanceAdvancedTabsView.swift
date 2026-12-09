import AppKit
import NexusDroidCore
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 1. Identity Tab View

struct IdentityTabView: View {
    @Environment(\.colorScheme) private var colorScheme

    let instance: AVDInstance
    @Bindable var viewModel: DroidViewModel
    let localization: LocalizationStore

    @State private var identity: DeviceIdentity
    @State private var selectedPresetID: String
    @State private var mumuProfiles: [MuMuImportProfile] = []
    @State private var showMuMuSheet: Bool = false

    private var s: DroidStrings { localization.strings }

    init(instance: AVDInstance, viewModel: DroidViewModel, localization: LocalizationStore) {
        self.instance = instance
        self.viewModel = viewModel
        self.localization = localization
        let initial = instance.metadata.deviceIdentity
            ?? DeviceIdentityEngine.generateRandomIdentity(from: DeviceIdentityEngine.presetLibrary[0])
        self._identity = State(initialValue: initial)
        self._selectedPresetID = State(initialValue: initial.presetID ?? DeviceIdentityEngine.presetLibrary[0].id)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: NexusTokens.spaceMD) {
            if instance.isProtected {
                protectedBanner(s.overviewProtectedNotice)
            }

            // Preset Picker & MuMu Import
            LiquidGlassCard(padding: 14) {
                VStack(alignment: .leading, spacing: 12) {
                    NexusSectionHeader(s.identityTitle, subtitle: s.identitySubtitle, systemImage: "person.text.rectangle") {
                        HStack(spacing: 6) {
                            NexusActionButton(s.identityImportMuMu, systemImage: "square.and.arrow.down", variant: .secondary, size: .mini) {
                                mumuProfiles = viewModel.importMuMuBackup()
                                showMuMuSheet = true
                            }
                            NexusActionButton(localization.tr("随机全套指纹", "Randomize All"), systemImage: "shuffle", variant: .secondary, size: .mini) {
                                let preset = DeviceIdentityEngine.presetLibrary.first(where: { $0.id == selectedPresetID }) ?? DeviceIdentityEngine.presetLibrary[0]
                                identity = DeviceIdentityEngine.generateRandomIdentity(from: preset)
                            }
                        }
                    }

                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(s.identityPreset).font(.system(size: 11)).foregroundStyle(.secondary)
                            Picker("", selection: $selectedPresetID) {
                                ForEach(DeviceIdentityEngine.presetLibrary) { preset in
                                    Text("\(preset.displayName) · \(preset.model) (\(preset.region))").tag(preset.id)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 300)
                            .onChange(of: selectedPresetID) { _, newID in
                                if let preset = DeviceIdentityEngine.presetLibrary.first(where: { $0.id == newID }) {
                                    identity = DeviceIdentityEngine.generateRandomIdentity(from: preset)
                                }
                            }
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text(s.identityIMEI).font(.system(size: 11)).foregroundStyle(.secondary)
                                let valid = DeviceIdentityEngine.isValidLuhn(identity.imei)
                                NexusBadgePill(
                                    text: valid ? s.identityLuhnValid : s.identityLuhnInvalid,
                                    systemImage: valid ? "checkmark.seal.fill" : "xmark.octagon.fill",
                                    tint: valid ? NexusTokens.liveForeground(for: colorScheme) : NexusTokens.dangerForeground(for: colorScheme)
                                )
                            }
                            HStack(spacing: 6) {
                                TextField("15-digit IMEI", text: $identity.imei)
                                    .textFieldStyle(.roundedBorder)
                                    .font(NexusTokens.monoValue)
                                NexusActionButton(s.identityGenerateIMEI, systemImage: "die.face.5", variant: .secondary, size: .compact) {
                                    let tac = DeviceIdentityEngine.presetLibrary.first(where: { $0.id == selectedPresetID })?.tacPrefix ?? "35678911"
                                    identity.imei = DeviceIdentityEngine.generateValidIMEI(tacPrefix: tac)
                                }
                            }
                        }
                    }

                    Divider().opacity(0.5)

                    // Grid of device fields
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                        labeledField(s.identityBrand, text: $identity.brand)
                        labeledField(s.identityManufacturer, text: $identity.manufacturer)
                        labeledField(s.identityModel, text: $identity.model)
                        labeledField(s.identityMIIT, text: $identity.miitModel)
                        labeledField(s.identityDevice, text: $identity.device)
                        labeledField(s.identityProduct, text: $identity.product)
                        labeledField(s.identityIMSI, text: $identity.imsi, mono: true)
                        labeledField(s.identityICCID, text: $identity.iccid, mono: true)
                        labeledField(s.identitySerial, text: $identity.serialNo, mono: true)
                        labeledField(s.identityAndroidID, text: $identity.androidID, mono: true)
                        labeledField(s.identityWiFiMAC, text: $identity.wifiMAC, mono: true)
                        labeledField(s.identityBTMAC, text: $identity.bluetoothMAC, mono: true)
                    }

                    HStack(spacing: 12) {
                        labeledField(s.identityFingerprint, text: $identity.buildFingerprint, mono: true)
                        Toggle(localization.tr("覆盖 ro.build.fingerprint", "Spoof Fingerprint"), isOn: $identity.spoofBuildFingerprint)
                            .toggleStyle(NexusSwitchStyle())
                            .font(.system(size: 11.5))
                            .fixedSize()
                    }

                    HStack {
                        Text(s.identityPersistHint)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        Spacer()
                        NexusActionButton(
                            localization.tr("应用持久化 Resetprop", "Apply Persistent Resetprop"),
                            systemImage: "checkmark.shield.fill",
                            variant: .primary,
                            size: .regular
                        ) {
                            Task { await viewModel.applyIdentity(for: instance, identity: identity) }
                        }
                        .disabled(viewModel.isBusy(instance.name))
                    }
                }
            }
            .disabled(instance.isProtected)
            .opacity(instance.isProtected ? 0.6 : 1.0)

            // Honest Capability Boundary Note
            LiquidGlassCard(padding: 12) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "info.circle.fill")
                        .foregroundStyle(NexusTokens.infoForeground(for: colorScheme))
                        .font(.system(size: 14))
                    VStack(alignment: .leading, spacing: 3) {
                        Text(localization.tr("能力边界说明（诚实声明）", "Honest Capability Boundary"))
                            .font(.system(size: 12, weight: .semibold))
                        Text(
                            localization.tr(
                                "Layer 1 持久化 resetprop 可伪装系统构建属性、序列号、IMEI 属性与 Android ID，覆盖常规风控与重启持久化；更高强度的 Java 层 API 拦截需搭配 Zygisk + LSPosed 模块；由于 AVD 缺乏真实硬件 TEE Keybox，无法凭空伪造 Play Integrity MEETS_STRONG_INTEGRITY。",
                                "Layer 1 persistent resetprop spoofs system build properties, serials, IMEI props, and Android ID across reboots. Java-layer API hooks require Zygisk + LSPosed. Because AVDs lack a hardware TEE Keybox, MEETS_STRONG_INTEGRITY cannot be fabricated."
                            )
                        )
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .onChange(of: instance.name) { _, _ in
            let next = instance.metadata.deviceIdentity
                ?? DeviceIdentityEngine.generateRandomIdentity(from: DeviceIdentityEngine.presetLibrary[0])
            identity = next
            selectedPresetID = next.presetID ?? DeviceIdentityEngine.presetLibrary[0].id
        }
        .sheet(isPresented: $showMuMuSheet) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(s.identityImportMuMu).font(.system(size: 15, weight: .bold))
                    Spacer()
                    NexusActionButton(s.actionBrowse, systemImage: "folder", variant: .secondary, size: .mini) {
                        let panel = NSOpenPanel()
                        panel.allowedContentTypes = [.json]
                        if panel.runModal() == .OK, let url = panel.url {
                            mumuProfiles = viewModel.importMuMuBackup(from: url)
                        }
                    }
                }
                if mumuProfiles.isEmpty {
                    Text(localization.tr("未找到 MuMu 备份档案，点击「浏览…」选择 vm_profiles_backup.json。", "No MuMu backup profiles found. Click Browse to pick vm_profiles_backup.json."))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 14)
                } else {
                    ScrollView {
                        VStack(spacing: 8) {
                            ForEach(mumuProfiles) { profile in
                                LiquidGlassCard(padding: 10) {
                                    HStack {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text("\(profile.vmName) (\(profile.vmKey))").font(.system(size: 12.5, weight: .semibold))
                                            Text("\(profile.identity.displayTitle) · IMEI \(profile.identity.imei)")
                                                .font(NexusTokens.monoCaption).foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                        NexusActionButton(s.actionImport, variant: .primary, size: .mini) {
                                            identity = profile.identity
                                            if let pid = profile.identity.presetID { selectedPresetID = pid }
                                            showMuMuSheet = false
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                HStack {
                    Spacer()
                    NexusActionButton(s.actionClose, variant: .secondary, size: .compact) { showMuMuSheet = false }
                }
            }
            .padding(18)
            .frame(width: 480, height: 360)
        }
    }

    private func labeledField(_ title: String, text: Binding<String>, mono: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.secondary)
            TextField("", text: text)
                .textFieldStyle(.roundedBorder)
                .font(mono ? NexusTokens.monoCaption : .system(size: 12))
        }
    }

    private func protectedBanner(_ text: String) -> some View {
        LiquidGlassCard(padding: 10, isHighlighted: true, highlightColor: NexusTokens.warning) {
            HStack(spacing: 8) {
                Image(systemName: "lock.shield.fill")
                    .foregroundStyle(NexusTokens.warningForeground(for: colorScheme))
                Text(text)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(NexusTokens.warningForeground(for: colorScheme))
                Spacer()
            }
        }
    }
}

// MARK: - 2. Root & Modules Tab View

struct RootModulesTabView: View {
    @Environment(\.colorScheme) private var colorScheme

    let instance: AVDInstance
    @Bindable var viewModel: DroidViewModel
    let localization: LocalizationStore

    @State private var showRootConfirm: Bool = false
    @State private var checkedRecommendations: Set<RecommendedModuleKind> = [.magisk, .zygisk, .lsposed]

    private var s: DroidStrings { localization.strings }
    private var isRunning: Bool { instance.state == .running }
    private var rootStatus: RootStatus { viewModel.resolvedRootStatus(for: instance) }

    var body: some View {
        VStack(alignment: .leading, spacing: NexusTokens.spaceMD) {
            if instance.isProtected {
                LiquidGlassCard(padding: 12, isHighlighted: true, highlightColor: NexusTokens.warning) {
                    HStack(spacing: 8) {
                        Image(systemName: "lock.shield.fill")
                            .foregroundStyle(NexusTokens.warningForeground(for: colorScheme))
                        Text(s.rootProtectedHint)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(NexusTokens.warningForeground(for: colorScheme))
                        Spacer()
                    }
                }
            }

            // Root Status & 1-Click rootAVD Card
            LiquidGlassCard(padding: 14) {
                VStack(alignment: .leading, spacing: 12) {
                    NexusSectionHeader(s.rootTitle, subtitle: s.rootSubtitle, systemImage: "shield.lefthalf.filled") {
                        NexusActionButton(s.actionRefresh, systemImage: "arrow.clockwise", variant: .secondary, size: .mini) {
                            Task { await viewModel.inspectRootStatus(for: instance.name, hardware: instance.hardware) }
                        }
                        .disabled(!isRunning)
                    }

                    HStack(spacing: 10) {
                        NexusMetricPill(
                            title: s.rootStatus,
                            value: rootStatus.isRooted ? s.rootRooted : s.rootNotRooted,
                            systemImage: rootStatus.isRooted ? "checkmark.shield.fill" : "shield.slash",
                            tint: rootStatus.isRooted ? NexusTokens.live : NexusTokens.offline
                        )
                        NexusMetricPill(
                            title: s.rootMagiskVersion,
                            value: rootStatus.magiskVersion ?? "—",
                            systemImage: "sparkles",
                            tint: NexusTokens.brandPrimary
                        )
                        NexusMetricPill(
                            title: s.rootRamdiskBackup,
                            value: rootStatus.ramdiskBackupExists ? "ramdisk.img.orig ✓" : localization.tr("尚未备份", "Not yet"),
                            systemImage: "externaldrive.badge.checkmark",
                            tint: rootStatus.ramdiskBackupExists ? NexusTokens.live : NexusTokens.warning
                        )
                        NexusMetricPill(
                            title: s.rootShellAutoGrant,
                            value: rootStatus.shellAutoGranted ? s.labelEnabled : s.labelDisabled,
                            systemImage: "terminal",
                            tint: rootStatus.shellAutoGranted ? NexusTokens.live : NexusTokens.offline
                        )
                    }

                    Divider().opacity(0.5)

                    HStack(spacing: 10) {
                        NexusActionButton(
                            localization.tr("一键运行 rootAVD + Magisk + 授权 Shell SU", "Run rootAVD + Magisk + Grant Shell SU"),
                            systemImage: "bolt.shield.fill",
                            variant: .primary,
                            size: .regular
                        ) {
                            showRootConfirm = true
                        }
                        .disabled(instance.isProtected || !isRunning || viewModel.isBusy(instance.name))

                        NexusActionButton(
                            s.rootShellAutoGrant,
                            systemImage: "key.fill",
                            variant: .secondary,
                            size: .regular
                        ) {
                            Task { await viewModel.grantShellSU(for: instance) }
                        }
                        .disabled(instance.isProtected || !isRunning || viewModel.isBusy(instance.name))

                        Spacer()

                        Toggle(
                            s.rootZygisk,
                            isOn: Binding(
                                get: { rootStatus.zygiskEnabled },
                                set: { enabled in
                                    Task { await viewModel.setZygisk(for: instance, enabled: enabled) }
                                }
                            )
                        )
                        .toggleStyle(NexusSwitchStyle())
                        .font(.system(size: 12, weight: .medium))
                        .disabled(instance.isProtected || !isRunning || !rootStatus.isRooted)
                    }
                }
            }

            // Recommended Modules & File Installers
            LiquidGlassCard(padding: 14) {
                VStack(alignment: .leading, spacing: 10) {
                    NexusSectionHeader(s.rootModules, systemImage: "puzzlepiece.extension.fill") {
                        HStack(spacing: 6) {
                            NexusActionButton(localization.tr("安装模块 (.zip)", "Install Module (.zip)"), systemImage: "doc.zipper", variant: .secondary, size: .mini) {
                                pickAndInstallModuleZip()
                            }
                            .disabled(instance.isProtected || !isRunning)

                            NexusActionButton(localization.tr("安装 Frida Server", "Install Frida Binary"), systemImage: "ladybug.fill", variant: .secondary, size: .mini) {
                                pickAndInstallFrida()
                            }
                            .disabled(instance.isProtected || !isRunning)
                        }
                    }

                    VStack(spacing: 6) {
                        ForEach(RecommendedModuleKind.allCases) { kind in
                            let isChecked = checkedRecommendations.contains(kind)
                            HStack(spacing: 10) {
                                Toggle("", isOn: Binding(
                                    get: { isChecked },
                                    set: { val in
                                        if val { checkedRecommendations.insert(kind) } else { checkedRecommendations.remove(kind) }
                                    }
                                ))
                                .labelsHidden()
                                .toggleStyle(.checkbox)

                                VStack(alignment: .leading, spacing: 1) {
                                    Text(s.moduleTitle(kind))
                                        .font(.system(size: 12, weight: .semibold))
                                    Text(s.moduleSubtitle(kind))
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                            }
                            .padding(.vertical, 3)
                        }
                    }
                }
            }
            .disabled(instance.isProtected)
            .opacity(instance.isProtected ? 0.65 : 1.0)

            // Installed Modules List
            LiquidGlassCard(padding: 14) {
                VStack(alignment: .leading, spacing: 10) {
                    NexusSectionHeader(
                        s.rootInstalledModules,
                        subtitle: "\(rootStatus.modules.count)",
                        systemImage: "list.bullet.rectangle"
                    )

                    if rootStatus.modules.isEmpty {
                        Text(s.rootNoModules)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(rootStatus.modules) { mod in
                            HStack {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(mod.name)
                                        .font(.system(size: 12, weight: .semibold))
                                    Text([mod.id, mod.version, mod.author].filter { !$0.isEmpty }.joined(separator: " · "))
                                        .font(NexusTokens.monoCaption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                NexusBadgePill(
                                    text: mod.enabled ? s.rootModuleEnabled : s.rootModuleDisabled,
                                    tint: mod.enabled ? NexusTokens.liveForeground(for: colorScheme) : NexusTokens.offline
                                )
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }
            }
        }
        .alert(
            localization.tr("确认对 \(instance.name) 执行 rootAVD？", "Run rootAVD on \(instance.name)?"),
            isPresented: $showRootConfirm
        ) {
            Button(s.actionCancel, role: .cancel) {}
            Button(s.actionConfirm) {
                Task { await viewModel.rootInstance(instance) }
            }
        } message: {
            Text(
                localization.tr(
                    "Nexus Droid 会先校验并保留系统镜像原始 ramdisk.img.orig，再生成实例隔离的 Magisk patched ramdisk，并自动授予 com.android.shell 永久 su 权限。",
                    "Nexus Droid preserves the original ramdisk.img.orig, builds an isolated Magisk patched ramdisk for this AVD, and grants permanent Shell su."
                )
            )
        }
    }

    private func pickAndInstallModuleZip() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.zip]
        if panel.runModal() == .OK, let url = panel.url {
            Task { await viewModel.installMagiskModule(for: instance, zipURL: url) }
        }
    }

    private func pickAndInstallFrida() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            Task { await viewModel.installFridaServer(for: instance, binaryURL: url) }
        }
    }
}

// MARK: - 3. Network & Capture Tab View

struct NetworkTabView: View {
    @Environment(\.colorScheme) private var colorScheme

    let instance: AVDInstance
    @Bindable var viewModel: DroidViewModel
    let localization: LocalizationStore

    @State private var residentialOnly: Bool = true
    @State private var nodeFilter: String = ""
    @State private var selectedNodeName: String? = nil
    @State private var vpnLockdown: Bool = false
    @State private var alignGeoOnBind: Bool = true
    @State private var proxyHost: String
    @State private var proxyPort: String
    @State private var selectedThrottle: NetworkThrottleProfile
    @State private var pendingCACertURL: URL? = nil
    @State private var showCAConfirmAlert: Bool = false

    private var s: DroidStrings { localization.strings }
    private var isRunning: Bool { instance.state == .running }

    init(instance: AVDInstance, viewModel: DroidViewModel, localization: LocalizationStore) {
        self.instance = instance
        self.viewModel = viewModel
        self.localization = localization
        self._selectedNodeName = State(initialValue: instance.metadata.boundProxyNode)
        self._proxyHost = State(initialValue: instance.metadata.packetCapture.hostProxyHost)
        self._proxyPort = State(initialValue: String(instance.metadata.packetCapture.hostProxyPort))
        self._selectedThrottle = State(initialValue: instance.metadata.networkProfile)
    }

    private var filteredNodes: [ClashProxyNode] {
        viewModel.hostClashNodes.filter { node in
            if residentialOnly && !node.isResidentialCandidate { return false }
            let q = nodeFilter.trimmingCharacters(in: .whitespacesAndNewlines)
            if q.isEmpty { return true }
            return node.name.localizedCaseInsensitiveContains(q) || node.type.localizedCaseInsensitiveContains(q)
        }
    }

    private var selectedNode: ClashProxyNode? {
        guard let name = selectedNodeName else { return nil }
        return viewModel.hostClashNodes.first(where: { $0.name == name })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: NexusTokens.spaceMD) {
            // Live Egress IP Verifier Card
            let egress = viewModel.resolvedEgress(for: instance)
            LiquidGlassCard(padding: 14) {
                HStack(spacing: 12) {
                    Text(egress.map { DroidViewModel.flagEmoji(forCountryCode: $0.country) } ?? "🌐")
                        .font(.system(size: 28))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(s.networkLiveEgress)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Text(egress?.summary ?? localization.tr("尚未核验出口 IP", "Egress IP not verified yet"))
                            .font(.system(size: 14, weight: .bold, design: .monospaced))
                            .textSelection(.enabled)
                        if let org = egress?.org, !org.isEmpty {
                            Text(org)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    NexusActionButton(s.networkRefreshEgress, systemImage: "arrow.clockwise", variant: .primary, size: .compact) {
                        Task { await viewModel.checkEgressIP(for: instance) }
                    }
                    .disabled(!isRunning || viewModel.isBusy(instance.name))
                }
            }

            // Host Clash Party Node Browser
            LiquidGlassCard(padding: 14) {
                VStack(alignment: .leading, spacing: 10) {
                    NexusSectionHeader(s.networkTitle, subtitle: s.networkSubtitle, systemImage: "network") {
                        HStack(spacing: 6) {
                            NexusChipToggle(
                                title: localization.tr("仅住宅家宽", "Residential Only"),
                                activeIcon: "house.fill",
                                inactiveIcon: "house",
                                isOn: $residentialOnly
                            )
                            NexusIconButton(systemImage: "arrow.clockwise", dimension: 24, iconSize: 11) {
                                viewModel.refreshHostClashNodes()
                            }
                            .help(localization.tr("重新解析宿主 Clash Party 配置", "Reload host Clash Party config"))
                        }
                    }

                    // Group A Relay & Anti-Fake-IP Note
                    HStack(spacing: 8) {
                        Image(systemName: "bolt.shield")
                            .foregroundStyle(NexusTokens.infoForeground(for: colorScheme))
                        Text(
                            localization.tr(
                                "链式家宽自动优先 ᴬ 组稳定中转（过滤易 EOF 的 B 组节点），并强制注入纯 IP DoH 防止宿主 Clash TUN Fake-IP DNS 劫持。",
                                "Chained residential nodes prefer stable ᴬ-group relays and inject IP-based DoH to prevent host Clash TUN Fake-IP DNS hijacking."
                            )
                        )
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    }
                    .padding(8)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(NexusTokens.info.opacity(colorScheme == .dark ? 0.12 : 0.08))
                    )

                    TextField(localization.tr("搜索节点名或协议…", "Search node name or protocol…"), text: $nodeFilter)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12))

                    if filteredNodes.isEmpty {
                        Text(localization.tr("未解析到匹配节点（请确认宿主 Clash Party 配置文件存在）。", "No matching nodes found in host Clash Party config."))
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 8)
                    } else {
                        ScrollView {
                            LazyVStack(spacing: 5) {
                                ForEach(filteredNodes.prefix(80)) { node in
                                    let isSelected = selectedNodeName == node.name
                                    HStack(spacing: 8) {
                                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                            .foregroundStyle(isSelected ? NexusTokens.brandPrimary : .secondary)
                                        Text(node.name)
                                            .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                                            .lineLimit(1)
                                        Spacer()
                                        if let dialer = node.dialerProxy, !dialer.isEmpty {
                                            NexusBadgePill(text: "↪ \(dialer)", tint: .secondary)
                                        }
                                        if node.isGroupARelay {
                                            NexusBadgePill(text: "Relay ᴬ", tint: NexusTokens.liveForeground(for: colorScheme))
                                        }
                                        if node.isResidentialCandidate {
                                            NexusBadgePill(text: localization.tr("家宽", "Res"), tint: NexusTokens.infoForeground(for: colorScheme))
                                        }
                                        NexusBadgePill(text: node.type, tint: .secondary)
                                    }
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 6)
                                    .background(
                                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                                            .fill(isSelected ? NexusTokens.brandAccentSurface : Color.primary.opacity(0.03))
                                    )
                                    .contentShape(Rectangle())
                                    .onTapGesture {
                                        selectedNodeName = node.name
                                    }
                                }
                            }
                        }
                        .frame(maxHeight: 190)
                    }

                    HStack(spacing: 16) {
                        Toggle(localization.tr("Always-on 防泄露锁定 (Lockdown)", "Always-on VPN Lockdown"), isOn: $vpnLockdown)
                            .toggleStyle(NexusSwitchStyle())
                            .font(.system(size: 11.5))
                        Toggle(s.toolkitMatchIPCity, isOn: $alignGeoOnBind)
                            .toggleStyle(NexusSwitchStyle())
                            .font(.system(size: 11.5))
                        Spacer()
                        NexusActionButton(
                            localization.tr("一键绑定固定家宽 & Always-on VPN", "Bind Residential IP & Always-on VPN"),
                            systemImage: "lock.shield.fill",
                            variant: .primary,
                            size: .regular
                        ) {
                            if let node = selectedNode {
                                Task {
                                    await viewModel.provisionVPN(
                                        for: instance,
                                        boundNode: node,
                                        lockdown: vpnLockdown,
                                        alignGeo: alignGeoOnBind
                                    )
                                }
                            }
                        }
                        .disabled(instance.isProtected || !isRunning || selectedNode == nil || viewModel.isBusy(instance.name))
                    }
                }
            }

            // Packet Capture & System CA Card
            LiquidGlassCard(
                padding: 14,
                isHighlighted: instance.metadata.packetCapture.installedCAHash != nil,
                highlightColor: NexusTokens.warning
            ) {
                VStack(alignment: .leading, spacing: 10) {
                    NexusSectionHeader(
                        s.networkPacketCapture,
                        subtitle: localization.tr("宿主代理 10.0.2.2:<port> + 系统级 MITM CA 注入", "Host proxy 10.0.2.2:<port> + System MITM CA injection"),
                        systemImage: "waveform.path.ecg"
                    ) {
                        HStack(spacing: 6) {
                            if instance.metadata.packetCapture.installedCAHash != nil {
                                NexusBadgePill(
                                    text: "MITM CA ACTIVE",
                                    systemImage: "exclamationmark.triangle.fill",
                                    tint: NexusTokens.warningForeground(for: colorScheme)
                                )
                            }
                            NexusBadgePill(
                                text: instance.metadata.packetCapture.enabled ? s.networkCaptureEnabled : s.networkCaptureDisabled,
                                tint: instance.metadata.packetCapture.enabled ? NexusTokens.warningForeground(for: colorScheme) : NexusTokens.offline
                            )
                        }
                    }

                    if let caHash = instance.metadata.packetCapture.installedCAHash {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(NexusTokens.warningForeground(for: colorScheme))
                            Text("MITM CA ACTIVE · \(instance.metadata.packetCapture.installedCALabel ?? caHash) (\(caHash).0)")
                                .font(NexusTokens.monoCaption)
                                .foregroundStyle(NexusTokens.warningForeground(for: colorScheme))
                            Spacer()
                        }
                        .padding(8)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(NexusTokens.warning.opacity(colorScheme == .dark ? 0.22 : 0.14))
                        )
                    }

                    HStack(spacing: 8) {
                        TextField("10.0.2.2", text: $proxyHost)
                            .textFieldStyle(.roundedBorder)
                            .font(NexusTokens.monoValue)
                            .frame(width: 120)
                        TextField("9090", text: $proxyPort)
                            .textFieldStyle(.roundedBorder)
                            .font(NexusTokens.monoValue)
                            .frame(width: 72)

                        ForEach([("Proxyman", "9090"), ("Charles", "8888"), ("Reqable", "9000"), ("mitm", "8080")], id: \.0) { preset in
                            NexusActionButton("\(preset.0) :\(preset.1)", variant: .secondary, size: .mini) {
                                proxyHost = "10.0.2.2"
                                proxyPort = preset.1
                            }
                        }
                    }

                    HStack(spacing: 8) {
                        NexusActionButton(localization.tr("开启抓包代理", "Enable Capture Proxy"), systemImage: "play.circle.fill", variant: .subtleWarning, size: .compact) {
                            let port = Int(proxyPort) ?? 9090
                            Task { await viewModel.enablePacketCapture(for: instance, host: proxyHost, port: port) }
                        }
                        .disabled(instance.isProtected || !isRunning)

                        NexusActionButton(localization.tr("关闭代理", "Disable Proxy"), systemImage: "stop.circle", variant: .secondary, size: .compact) {
                            Task { await viewModel.disablePacketCapture(for: instance) }
                        }
                        .disabled(!isRunning)

                        Spacer()

                        NexusActionButton(s.networkInstallCA, systemImage: "checkmark.seal", variant: .secondary, size: .compact) {
                            pickAndInstallCA()
                        }
                        .disabled(instance.isProtected || !isRunning)
                    }
                }
            }

            // Virtual Network Throttling Card
            LiquidGlassCard(padding: 14) {
                HStack(spacing: 12) {
                    NexusSectionHeader(s.networkThrottle, subtitle: localization.tr("模拟弱网 / 蜂窝延迟与限速", "Simulate cellular speed & latency profiles"), systemImage: "antenna.radiowaves.left.and.right")
                    Picker("", selection: $selectedThrottle) {
                        ForEach(NetworkThrottleProfile.allCases) { profile in
                            Text(s.networkProfileTitle(profile)).tag(profile)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 170)
                    .disabled(!isRunning)
                    .onChange(of: selectedThrottle) { _, newProfile in
                        guard isRunning else { return }
                        Task { await viewModel.setNetworkProfile(for: instance, profile: newProfile) }
                    }
                }
            }
        }
        .onChange(of: instance.name) { _, _ in
            selectedNodeName = instance.metadata.boundProxyNode
            proxyHost = instance.metadata.packetCapture.hostProxyHost
            proxyPort = String(instance.metadata.packetCapture.hostProxyPort)
            selectedThrottle = instance.metadata.networkProfile
            pendingCACertURL = nil
            showCAConfirmAlert = false
        }
        .alert(
            localization.tr("安装系统 CA 证书？", "Install System CA Certificate?"),
            isPresented: $showCAConfirmAlert
        ) {
            Button(s.actionCancel, role: .cancel) {
                pendingCACertURL = nil
            }
            Button(localization.tr("确认注入系统 CA", "Install System CA"), role: .destructive) {
                if let url = pendingCACertURL {
                    pendingCACertURL = nil
                    Task { await viewModel.installSystemCA(for: instance, certURL: url) }
                }
            }
        } message: {
            Text(
                localization.tr(
                    "将「\(pendingCACertURL?.lastPathComponent ?? "")」注入系统信任库会让此 AVD 信任第三方 HTTPS MITM 抓包拦截；生效期间将持续显示琥珀色 MITM CA ACTIVE 警示标识。仅用于调试/逆向实例，切勿用于日常隐私账号。",
                    "Injecting '\(pendingCACertURL?.lastPathComponent ?? "")' into the system trust store allows third-party HTTPS MITM interception for all apps on '\(instance.name)'. An amber MITM CA ACTIVE warning badge will remain visible while installed."
                )
            )
        }
    }

    private func pickAndInstallCA() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [
            UTType(filenameExtension: "pem") ?? .data,
            UTType(filenameExtension: "crt") ?? .data,
            UTType(filenameExtension: "cer") ?? .data,
            UTType(filenameExtension: "der") ?? .data
        ]
        if panel.runModal() == .OK, let url = panel.url {
            pendingCACertURL = url
            showCAConfirmAlert = true
        }
    }
}

// MARK: - 4. Toolkit & Logcat Tab View

struct ToolkitTabView: View {
    @Environment(\.colorScheme) private var colorScheme

    let instance: AVDInstance
    @Bindable var viewModel: DroidViewModel
    let localization: LocalizationStore

    @State private var appSearch: String = ""
    @State private var logFilter: String = ""
    @State private var logLines: Int = 200
    @State private var uninstallTarget: String? = nil

    private var s: DroidStrings { localization.strings }
    private var isRunning: Bool { instance.state == .running }

    private var apps: [InstalledAppInfo] {
        let all = viewModel.installedAppsByAVD[instance.name] ?? []
        let q = appSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return all }
        return all.filter { $0.packageName.localizedCaseInsensitiveContains(q) }
    }

    private var filteredLogcat: String {
        let raw = viewModel.logcatByAVD[instance.name] ?? ""
        let q = logFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return raw }
        return raw.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { $0.localizedCaseInsensitiveContains(q) }
            .joined(separator: "\n")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: NexusTokens.spaceMD) {
            // Top Action Bar: Screenshot + ADB Terminal
            LiquidGlassCard(padding: 12) {
                HStack(spacing: 10) {
                    NexusActionButton(s.toolkitScreenshot, systemImage: "camera.fill", variant: .primary, size: .regular) {
                        Task { await viewModel.captureScreenshot(for: instance) }
                    }
                    .disabled(!isRunning)

                    NexusActionButton(s.toolkitADBTerminal, systemImage: "terminal.fill", variant: .secondary, size: .regular) {
                        viewModel.openADBTerminal(for: instance)
                    }

                    Spacer()

                    NexusActionButton(localization.tr("刷新应用列表", "Refresh Apps"), systemImage: "app.badge", variant: .secondary, size: .compact) {
                        Task { await viewModel.refreshInstalledApps(for: instance) }
                    }
                    .disabled(!isRunning)

                    NexusActionButton(localization.tr("拉取 Logcat", "Fetch Logcat"), systemImage: "doc.text.magnifyingglass", variant: .secondary, size: .compact) {
                        Task { await viewModel.refreshLogcat(for: instance, lines: logLines) }
                    }
                    .disabled(!isRunning)
                }
            }

            // Installed 3rd-Party Apps
            LiquidGlassCard(padding: 14) {
                VStack(alignment: .leading, spacing: 10) {
                    NexusSectionHeader(
                        s.toolkitAppManager,
                        subtitle: localization.tr("第三方已安装应用（启动 / 强停 / 卸载）", "Installed 3rd-party packages (Launch / Force Stop / Uninstall)"),
                        systemImage: "square.stack.3d.up.fill"
                    ) {
                        TextField(s.actionSearch, text: $appSearch)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11.5))
                            .frame(width: 190)
                    }

                    if apps.isEmpty {
                        Text(
                            isRunning
                                ? localization.tr("点击「刷新应用列表」加载第三方包名。", "Click Refresh Apps to list 3rd-party packages.")
                                : localization.tr("实例未运行。", "Instance is stopped.")
                        )
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                    } else {
                        ScrollView {
                            LazyVStack(spacing: 5) {
                                ForEach(apps) { app in
                                    HStack(spacing: 8) {
                                        Text(app.packageName)
                                            .font(NexusTokens.monoCaption)
                                            .lineLimit(1)
                                            .textSelection(.enabled)
                                        Spacer()
                                        NexusActionButton(localization.tr("启动", "Launch"), variant: .subtleLive, size: .mini) {
                                            Task { await viewModel.launchApp(for: instance, packageName: app.packageName) }
                                        }
                                        NexusActionButton(localization.tr("强停", "Stop"), variant: .secondary, size: .mini) {
                                            Task { await viewModel.forceStopApp(for: instance, packageName: app.packageName) }
                                        }
                                        NexusActionButton(localization.tr("卸载", "Uninstall"), variant: .destructive, size: .mini) {
                                            uninstallTarget = app.packageName
                                        }
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 5)
                                    .background(
                                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                                            .fill(Color.primary.opacity(colorScheme == .dark ? 0.05 : 0.03))
                                    )
                                }
                            }
                        }
                        .frame(maxHeight: 170)
                    }
                }
            }

            // Live Logcat Viewer
            LiquidGlassCard(padding: 14) {
                VStack(alignment: .leading, spacing: 10) {
                    NexusSectionHeader(s.toolkitLogcatTitle, systemImage: "text.alignleft") {
                        HStack(spacing: 6) {
                            TextField(s.toolkitLogcatFilter, text: $logFilter)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 11.5))
                                .frame(width: 170)

                            Picker("", selection: $logLines) {
                                Text("100").tag(100)
                                Text("200").tag(200)
                                Text("500").tag(500)
                            }
                            .labelsHidden()
                            .frame(width: 68)

                            NexusActionButton(s.actionRefresh, systemImage: "arrow.clockwise", variant: .secondary, size: .mini) {
                                Task { await viewModel.refreshLogcat(for: instance, lines: logLines) }
                            }
                            .disabled(!isRunning)

                            NexusActionButton(s.toolkitLogcatCopy, systemImage: "doc.on.doc", variant: .secondary, size: .mini) {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(filteredLogcat, forType: .string)
                                viewModel.showToast(localization.tr("Logcat 已复制", "Logcat copied"), kind: .info)
                            }
                            .disabled(filteredLogcat.isEmpty)

                            NexusActionButton(s.toolkitLogcatClear, variant: .secondary, size: .mini) {
                                viewModel.logcatByAVD[instance.name] = ""
                            }
                        }
                    }

                    ScrollView([.vertical, .horizontal]) {
                        Text(filteredLogcat.isEmpty ? s.toolkitLogcatEmpty : filteredLogcat)
                            .font(.system(size: 10.5, weight: .regular, design: .monospaced))
                            .foregroundStyle(filteredLogcat.isEmpty ? .secondary : .primary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                    }
                    .frame(height: 220)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(colorScheme == .dark ? Color.black.opacity(0.38) : Color.black.opacity(0.04))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(NexusTokens.subtleStroke(for: colorScheme), lineWidth: 0.75)
                    )
                }
            }
        }
        .task(id: instance.name) {
            if isRunning {
                await viewModel.refreshInstalledApps(for: instance, silent: true)
                await viewModel.refreshLogcat(for: instance, lines: logLines)
            }
        }
        .alert(
            localization.tr("确认卸载应用？", "Uninstall Package?"),
            isPresented: Binding(
                get: { uninstallTarget != nil },
                set: { if !$0 { uninstallTarget = nil } }
            )
        ) {
            Button(s.actionCancel, role: .cancel) { uninstallTarget = nil }
            Button(localization.tr("卸载", "Uninstall"), role: .destructive) {
                if let pkg = uninstallTarget {
                    uninstallTarget = nil
                    Task { await viewModel.uninstallApp(for: instance, packageName: pkg) }
                }
            }
        } message: {
            if let pkg = uninstallTarget {
                Text(pkg)
            }
        }
    }
}

// MARK: - 5. Settings & SDK Doctor Sheet

struct SettingsDoctorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    @Bindable var viewModel: DroidViewModel
    let localization: LocalizationStore

    @State private var selectedDownloadImage: String = "system-images;android-33;google_apis_playstore;arm64-v8a"
    @State private var isDownloadingImage: Bool = false
    @State private var unlockCandidateAVD: String? = nil

    private var s: DroidStrings { localization.strings }

    private let downloadableImages: [String] = [
        "system-images;android-33;google_apis_playstore;arm64-v8a",
        "system-images;android-34;google_apis_playstore;arm64-v8a",
        "system-images;android-35;google_apis_playstore;arm64-v8a",
        "system-images;android-36;google_apis_playstore;arm64-v8a",
        "system-images;android-33;google_apis;arm64-v8a"
    ]

    var body: some View {
        VStack(spacing: 0) {
            // Sheet Header
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(s.doctorTitle) & \(s.settingsTitle)")
                        .font(.system(size: 16, weight: .bold))
                    Text(s.doctorSubtitle)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                NexusActionButton(s.doctorRun, systemImage: "stethoscope", variant: .secondary, size: .compact) {
                    viewModel.refreshDoctor()
                }
                NexusActionButton(s.actionDone, variant: .primary, size: .compact) {
                    dismiss()
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)

            Divider().opacity(0.6)

            ScrollView {
                VStack(alignment: .leading, spacing: NexusTokens.spaceMD) {
                    // Appearance & Language Card
                    LiquidGlassCard(padding: 14) {
                        VStack(alignment: .leading, spacing: 12) {
                            NexusSectionHeader(s.settingsTitle, subtitle: s.settingsSubtitle, systemImage: "paintbrush.fill")

                            HStack {
                                Text(s.settingsAppearance)
                                    .font(.system(size: 12, weight: .semibold))
                                Spacer()
                                NexusSegmentedControl(
                                    options: AppAppearance.allCases,
                                    selection: $viewModel.appearance,
                                    title: { $0.displayName(strings: s) }
                                )
                            }

                            HStack {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(s.settingsLanguage)
                                        .font(.system(size: 12, weight: .semibold))
                                    Text(s.settingsLanguageHint)
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                NexusSegmentedControl(
                                    options: AppLanguage.allCases,
                                    selection: Binding(
                                        get: { localization.language },
                                        set: { localization.setLanguage($0) }
                                    ),
                                    title: { $0.displayName(in: localization.effectiveLanguage) }
                                )
                            }
                            HStack {
                                Text(s.settingsVersion)
                                    .font(.system(size: 12, weight: .semibold))
                                Spacer()
                                NexusBadgePill(
                                    text: "v\(viewModel.appVersion)",
                                    tint: NexusTokens.accentForeground(for: colorScheme)
                                )
                            }
                        }
                    }

                    // SDK Doctor Checks Card
                    LiquidGlassCard(padding: 14) {
                        VStack(alignment: .leading, spacing: 10) {
                            NexusSectionHeader(
                                s.doctorTitle,
                                subtitle: (viewModel.doctorReport?.allCriticalOK ?? false) ? s.doctorAllCriticalOK : s.doctorIssuesFound,
                                systemImage: "checkmark.seal.fill"
                            ) {
                                NexusActionButton(s.doctorOpenSDKFolder, systemImage: "folder", variant: .secondary, size: .mini) {
                                    NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: viewModel.service.paths.sdkRoot.path)
                                }
                            }

                            if let report = viewModel.doctorReport {
                                HStack(spacing: 10) {
                                    NexusMetricPill(
                                        title: localization.tr("SDK 工具链", "SDK Ready"),
                                        value: report.sdkReady ? localization.tr("就绪", "Ready") : localization.tr("缺失", "Missing"),
                                        systemImage: report.sdkReady ? "checkmark.seal.fill" : "exclamationmark.triangle.fill",
                                        tint: report.sdkReady ? NexusTokens.live : NexusTokens.warning
                                    )
                                    NexusMetricPill(
                                        title: localization.tr("JBR / Java", "JBR Detected"),
                                        value: report.jbrDetected ? localization.tr("已检测", "Detected") : localization.tr("未找到", "Missing"),
                                        systemImage: report.jbrDetected ? "cup.and.saucer.fill" : "exclamationmark.triangle.fill",
                                        tint: report.jbrDetected ? NexusTokens.live : NexusTokens.warning
                                    )
                                    NexusMetricPill(
                                        title: localization.tr("受保护 AVD", "Protected AVDs"),
                                        value: "\(report.protectedAVDStates.count)",
                                        systemImage: "lock.shield.fill",
                                        tint: NexusTokens.warning
                                    )
                                }

                                Divider().opacity(0.5)

                                ForEach(report.checks) { item in
                                    HStack(spacing: 8) {
                                        Image(systemName: item.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                            .foregroundStyle(item.ok ? NexusTokens.liveForeground(for: colorScheme) : NexusTokens.warningForeground(for: colorScheme))
                                        Text(item.name)
                                            .font(.system(size: 12, weight: .semibold))
                                            .frame(width: 155, alignment: .leading)
                                        Text(item.detail)
                                            .font(NexusTokens.monoCaption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                            .textSelection(.enabled)
                                        Spacer()
                                    }
                                    .padding(.vertical, 2)
                                }
                            }
                        }
                    }

                    // Installed System Images + Download
                    LiquidGlassCard(padding: 14) {
                        VStack(alignment: .leading, spacing: 10) {
                            NexusSectionHeader(s.doctorImages, systemImage: "internaldrive.fill")

                            if viewModel.installedImages.isEmpty {
                                Text(s.doctorNoImages)
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                            } else {
                                ForEach(viewModel.installedImages) { img in
                                    HStack(spacing: 8) {
                                        Text(img.packageID)
                                            .font(NexusTokens.monoCaption)
                                            .textSelection(.enabled)
                                        Spacer()
                                        if img.hasRamdiskBackup {
                                            NexusBadgePill(text: "ramdisk.img.orig ✓", tint: NexusTokens.liveForeground(for: colorScheme))
                                        }
                                        NexusBadgePill(text: "API \(img.apiLevel)", tint: NexusTokens.accentForeground(for: colorScheme))
                                    }
                                    .padding(.vertical, 2)
                                }
                            }

                            Divider().opacity(0.5)

                            HStack(spacing: 8) {
                                Picker("", selection: $selectedDownloadImage) {
                                    ForEach(downloadableImages, id: \.self) { pkg in
                                        Text(pkg).tag(pkg)
                                    }
                                }
                                .labelsHidden()
                                NexusActionButton(
                                    isDownloadingImage ? localization.tr("下载中…", "Downloading…") : localization.tr("下载镜像", "Download Image"),
                                    systemImage: "arrow.down.circle.fill",
                                    variant: .primary,
                                    size: .compact
                                ) {
                                    isDownloadingImage = true
                                    let pkg = selectedDownloadImage
                                    Task {
                                        await viewModel.installSystemImage(packageID: pkg)
                                        isDownloadingImage = false
                                    }
                                }
                                .disabled(isDownloadingImage)
                            }
                        }
                    }

                    // Protected AVDs Card (RELEASE-P2-02)
                    LiquidGlassCard(padding: 14) {
                        VStack(alignment: .leading, spacing: 10) {
                            NexusSectionHeader(
                                s.doctorProtectedAVDs,
                                subtitle: s.overviewProtectedNotice,
                                systemImage: "lock.shield.fill"
                            )

                            let states = viewModel.doctorReport?.protectedAVDStates ?? []
                            if states.isEmpty {
                                HStack(spacing: 8) {
                                    ForEach(Array(ProtectedAVDGuard.defaultProtectedNames).sorted(), id: \.self) { name in
                                        let isLocked = viewModel.isProtectedAVD(name)
                                        NexusBadgePill(
                                            text: "\(isLocked ? "🔒" : "🔓") \(name) (\(localization.tr("未检测到", "Not on disk")))",
                                            tint: NexusTokens.warningForeground(for: colorScheme)
                                        )
                                    }
                                }
                            } else {
                                VStack(spacing: 8) {
                                    ForEach(states, id: \.name) { state in
                                        let isLocked = viewModel.isProtectedAVD(state.name)
                                        HStack(alignment: .center, spacing: 10) {
                                            Image(systemName: isLocked ? "lock.shield.fill" : "lock.open.fill")
                                                .font(.system(size: 14, weight: .semibold))
                                                .foregroundStyle(isLocked ? NexusTokens.warningForeground(for: colorScheme) : NexusTokens.dangerForeground(for: colorScheme))

                                            VStack(alignment: .leading, spacing: 3) {
                                                HStack(spacing: 6) {
                                                    Text(state.name)
                                                        .font(.system(size: 12.5, weight: .bold))
                                                    NexusBadgePill(
                                                        text: isLocked ? state.protectionState : localization.tr("已解锁", "Unlocked"),
                                                        tint: isLocked ? NexusTokens.warningForeground(for: colorScheme) : NexusTokens.dangerForeground(for: colorScheme)
                                                    )
                                                }
                                                HStack(spacing: 10) {
                                                    if let iniHash = state.iniSHA256 {
                                                        Text("ini: \(String(iniHash.prefix(12)))…")
                                                            .font(NexusTokens.monoCaption)
                                                            .foregroundStyle(.secondary)
                                                            .textSelection(.enabled)
                                                    }
                                                    if let cfgHash = state.configSHA256 {
                                                        Text("config: \(String(cfgHash.prefix(12)))…")
                                                            .font(NexusTokens.monoCaption)
                                                            .foregroundStyle(.secondary)
                                                            .textSelection(.enabled)
                                                    }
                                                }
                                            }

                                            Spacer()

                                            if isLocked {
                                                NexusActionButton(
                                                    localization.tr("解锁保护", "Unlock"),
                                                    systemImage: "lock.open",
                                                    variant: .subtleWarning,
                                                    size: .mini
                                                ) {
                                                    unlockCandidateAVD = state.name
                                                }
                                            } else {
                                                NexusActionButton(
                                                    localization.tr("重新锁定", "Re-lock"),
                                                    systemImage: "lock.fill",
                                                    variant: .subtleLive,
                                                    size: .mini
                                                ) {
                                                    Task { await viewModel.setProtection(avdName: state.name, protected: true) }
                                                }
                                            }
                                        }
                                        .padding(10)
                                        .background(
                                            RoundedRectangle(cornerRadius: NexusTokens.radiusTile, style: .continuous)
                                                .fill(Color.primary.opacity(colorScheme == .dark ? 0.05 : 0.035))
                                        )
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(20)
            }
        }
        .frame(width: 690, height: 640)
        .background(NexusTokens.pageBackground(for: colorScheme))
        .onAppear {
            viewModel.refreshDoctor()
        }
        .alert(
            localization.tr("确认解锁受保护 AVD？", "Unlock Protected AVD?"),
            isPresented: Binding(
                get: { unlockCandidateAVD != nil },
                set: { if !$0 { unlockCandidateAVD = nil } }
            )
        ) {
            Button(s.actionCancel, role: .cancel) {
                unlockCandidateAVD = nil
            }
            Button(localization.tr("确认解锁", "Unlock Protection"), role: .destructive) {
                if let name = unlockCandidateAVD {
                    unlockCandidateAVD = nil
                    Task { await viewModel.setProtection(avdName: name, protected: false) }
                }
            }
        } message: {
            Text(
                localization.tr(
                    "解锁「\(unlockCandidateAVD ?? "")」后将允许修改配置、执行 Root、写入设备指纹或删除该外部 AVD。操作完成后请务必重新锁定保护。",
                    "Unlocking '\(unlockCandidateAVD ?? "")' permits modifying config.ini, rooting, spoofing identity, or deleting this external AVD. Re-lock protection as soon as you finish."
                )
            )
        }
    }
}
