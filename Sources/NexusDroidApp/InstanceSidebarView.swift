import AppKit
import NexusDroidCore
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Swift 6 Safe File Drop Collector

@MainActor
final class DroppedFileURLCollector {
    private var remaining: Int
    private var urls: [URL] = []
    private let completion: @MainActor ([URL]) -> Void

    init(expected: Int, completion: @escaping @MainActor ([URL]) -> Void) {
        self.remaining = expected
        self.completion = completion
    }

    func receive(_ url: URL?) {
        if let url { urls.append(url) }
        remaining -= 1
        if remaining <= 0 {
            completion(urls)
        }
    }

    static func handleDrop(providers: [NSItemProvider], onURLs: @escaping @MainActor ([URL]) -> Void) -> Bool {
        let matching = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !matching.isEmpty else { return false }
        let collector = DroppedFileURLCollector(expected: matching.count, completion: onURLs)
        for provider in matching {
            provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, _ in
                let decoded = data.flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
                Task { @MainActor in
                    collector.receive(decoded)
                }
            }
        }
        return true
    }
}

// MARK: - Sidebar Filter

private enum SidebarFilter: String, CaseIterable, Identifiable, Hashable {
    case all
    case running
    case stopped

    var id: String { rawValue }
}

// MARK: - Instance Sidebar View

struct InstanceSidebarView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    @Bindable var viewModel: DroidViewModel
    let localization: LocalizationStore

    @State private var searchText: String = ""
    @State private var filter: SidebarFilter = .all
    @State private var cloneSource: AVDInstance? = nil
    @State private var cloneNewName: String = ""
    @State private var deleteTarget: AVDInstance? = nil

    private var s: DroidStrings { localization.strings }

    private var filteredInstances: [AVDInstance] {
        viewModel.instances.filter { inst in
            switch filter {
            case .all: break
            case .running: if inst.state != .running { return false }
            case .stopped: if inst.state == .running { return false }
            }
            let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !query.isEmpty else { return true }
            return inst.name.localizedCaseInsensitiveContains(query)
                || (inst.metadata.boundProxyNode?.localizedCaseInsensitiveContains(query) ?? false)
                || "api \(inst.hardware.apiLevel)".localizedCaseInsensitiveContains(query)
        }
    }

    private var runningFiltered: [AVDInstance] {
        filteredInstances.filter { $0.state == .running }
    }

    private var stoppedManagedFiltered: [AVDInstance] {
        filteredInstances.filter { $0.state != .running && !$0.isProtected }
    }

    private var protectedStoppedFiltered: [AVDInstance] {
        filteredInstances.filter { $0.state != .running && $0.isProtected }
    }

    var body: some View {
        VStack(spacing: 0) {
            // Full-bleed Sidebar Brand Lockup (sits cleanly beneath traffic lights)
            HStack(spacing: 9) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(NexusTokens.brandGradient)
                        .frame(width: 28, height: 28)
                        .shadow(color: NexusTokens.brandPrimary.opacity(0.28), radius: 5, x: 0, y: 2)
                    Image(systemName: "cpu.fill")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.white)
                }

                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 5) {
                        Text(s.appName)
                            .font(.system(size: 13.5, weight: .bold))
                            .lineLimit(1)
                        Text("v\(viewModel.appVersion)")
                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(Color.primary.opacity(colorScheme == .dark ? 0.09 : 0.06))
                            )
                    }
                    Text(localization.tr("Android 虚拟工作站", "Android Workstation"))
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer()

                NexusIconButton(systemImage: "arrow.clockwise", dimension: 24, iconSize: 11) {
                    Task { await viewModel.refreshInstances(silent: false) }
                }
                .help(s.actionRefresh)
            }
            .padding(.horizontal, NexusTokens.spaceMD)
            .padding(.top, 38)
            .padding(.bottom, NexusTokens.spaceSM)

            // Search & Filter Bar
            VStack(spacing: NexusTokens.spaceSM) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    TextField(s.sidebarSearchPlaceholder, text: $searchText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))
                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .focusEffectDisabled()
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: NexusTokens.radiusTile, style: .continuous)
                        .fill(colorScheme == .dark ? Color.white.opacity(0.06) : Color.white.opacity(0.75))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: NexusTokens.radiusTile, style: .continuous)
                        .strokeBorder(NexusTokens.subtleStroke(for: colorScheme), lineWidth: 0.75)
                )

                NexusSegmentedControl(
                    options: SidebarFilter.allCases,
                    selection: $filter,
                    title: { option in
                        switch option {
                        case .all: return localization.tr("全部", "All")
                        case .running: return localization.tr("运行中", "Running")
                        case .stopped: return localization.tr("已停止", "Stopped")
                        }
                    },
                    badgeCount: { option in
                        switch option {
                        case .all: return viewModel.instances.count
                        case .running: return viewModel.runningInstances.count
                        case .stopped: return viewModel.stoppedInstances.count
                        }
                    }
                )
            }
            .padding(.horizontal, NexusTokens.spaceMD)
            .padding(.bottom, NexusTokens.spaceSM)

            // Instance Cards List
            ScrollView {
                LazyVStack(alignment: .leading, spacing: NexusTokens.spaceSM) {
                    if viewModel.instances.isEmpty && !viewModel.isLoading {
                        emptyStateView
                    } else if filteredInstances.isEmpty {
                        Text(s.sidebarNoMatches)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.top, 28)
                    } else {
                        if !runningFiltered.isEmpty {
                            sectionLabel(localization.tr("运行中", "Running"), count: runningFiltered.count)
                            ForEach(runningFiltered) { inst in
                                cardView(for: inst)
                            }
                        }

                        if !stoppedManagedFiltered.isEmpty {
                            sectionLabel(localization.tr("已停止", "Stopped"), count: stoppedManagedFiltered.count)
                            ForEach(stoppedManagedFiltered) { inst in
                                cardView(for: inst)
                            }
                        }

                        if !protectedStoppedFiltered.isEmpty {
                            sectionLabel(localization.tr("受保护的外部 AVD", "Protected External AVDs"), count: protectedStoppedFiltered.count)
                            ForEach(protectedStoppedFiltered) { inst in
                                cardView(for: inst)
                            }
                        }
                    }
                }
                .padding(.horizontal, NexusTokens.spaceMD)
                .padding(.bottom, NexusTokens.spaceMD)
            }

            Divider().opacity(colorScheme == .dark ? 0.35 : 0.55)

            // Pinned Sidebar Telemetry & SDK Health Footer
            sidebarStatusFooter
        }
        .background {
            if reduceTransparency {
                Color(nsColor: .windowBackgroundColor)
                    .ignoresSafeArea(.all, edges: .top)
            } else {
                VisualEffectBackground(material: .sidebar, blendingMode: .behindWindow)
                    .overlay(
                        (colorScheme == .dark ? Color.black.opacity(0.18) : Color.white.opacity(0.24))
                            .allowsHitTesting(false)
                    )
                    .ignoresSafeArea(.all, edges: .top)
            }
        }
        .alert(
            localization.tr("克隆实例", "Clone Instance"),
            isPresented: Binding(
                get: { cloneSource != nil },
                set: { if !$0 { cloneSource = nil } }
            )
        ) {
            TextField(s.wizardNamePlaceholder, text: $cloneNewName)
            Button(s.actionCancel, role: .cancel) { cloneSource = nil }
            Button(s.actionClone) {
                if let src = cloneSource {
                    let target = cloneNewName
                    cloneSource = nil
                    Task { await viewModel.cloneInstance(src, newName: target) }
                }
            }
        } message: {
            Text(localization.tr("输入新 AVD 的名称（仅字母、数字、_、.、-）", "Enter a new AVD name (letters, digits, _, ., -)"))
        }
        .alert(
            localization.tr("确认删除实例？", "Delete Instance?"),
            isPresented: Binding(
                get: { deleteTarget != nil },
                set: { if !$0 { deleteTarget = nil } }
            )
        ) {
            Button(s.actionCancel, role: .cancel) { deleteTarget = nil }
            Button(s.actionDelete, role: .destructive) {
                if let target = deleteTarget {
                    deleteTarget = nil
                    Task { await viewModel.deleteInstance(target) }
                }
            }
        } message: {
            if let target = deleteTarget {
                Text(localization.tr("将永久删除 \(target.name) 及其所有数据，无法恢复。", "This permanently removes \(target.name) and its disk data."))
            }
        }
    }

    private var sidebarStatusFooter: some View {
        let rssGB = viewModel.totalRunningRSSMB / 1024.0
        let hostGB = viewModel.totalPhysicalMemoryGB
        let ratio = min(max(viewModel.memoryPressureRatio, 0), 1)
        let doctorOK = viewModel.doctorReport?.allCriticalOK ?? false
        let barColor: Color = ratio > 0.65
            ? NexusTokens.warning
            : (viewModel.runningInstances.isEmpty ? NexusTokens.offline : NexusTokens.brandPrimary)

        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Image(systemName: "memorychip")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(barColor)
                Text(localization.tr("宿主 RSS", "Host RSS"))
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(String(format: "%.1f / %.0f GB", rssGB, hostGB))
                    .font(NexusTokens.monoCaption)
                    .foregroundStyle(.primary)
                    .monospacedDigit()
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule(style: .continuous)
                        .fill(Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.08))
                    Capsule(style: .continuous)
                        .fill(barColor)
                        .frame(width: max(4, geo.size.width * ratio))
                }
            }
            .frame(height: 4)

            HStack {
                Button {
                    viewModel.refreshDoctor()
                    viewModel.showSettingsDoctor = true
                } label: {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(doctorOK ? NexusTokens.live : NexusTokens.warning)
                            .frame(width: 6.5, height: 6.5)
                        Text(
                            doctorOK
                                ? localization.tr("SDK 就绪", "SDK Ready")
                                : localization.tr("环境检查", "SDK Check")
                        )
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .help(s.doctorSubtitle)

                Spacer()

                Text(
                    localization.tr(
                        "\(viewModel.runningInstances.count) 台运行中",
                        "\(viewModel.runningInstances.count) running"
                    )
                )
                .font(NexusTokens.monoCaption)
                .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, NexusTokens.spaceMD)
        .padding(.vertical, 10)
    }

    private func sectionLabel(_ title: String, count: Int) -> some View {
        HStack(spacing: 4) {
            Text(title.uppercased())
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
                .tracking(0.4)
            Text("(\(count))")
                .font(NexusTokens.monoCaption)
                .foregroundStyle(.secondary.opacity(0.75))
            Spacer()
        }
        .padding(.top, 4)
        .padding(.horizontal, 2)
    }

    private func cardView(for instance: AVDInstance) -> some View {
        InstanceSidebarCard(
            instance: instance,
            isSelected: viewModel.selectedInstanceName == instance.name,
            isBusy: viewModel.isBusy(instance.name),
            isClipboardTarget: viewModel.clipboardSyncTargetAVD == instance.name,
            flag: viewModel.countryFlag(for: instance),
            egress: viewModel.resolvedEgress(for: instance),
            rootStatus: viewModel.resolvedRootStatus(for: instance),
            localization: localization,
            onSelect: {
                viewModel.selectedInstanceName = instance.name
            },
            onPlayStop: {
                Task {
                    if instance.state == .running {
                        await viewModel.stopInstance(instance)
                    } else {
                        await viewModel.startInstance(instance)
                    }
                }
            },
            onDropAPK: { urls in
                Task { await viewModel.installAPKs(for: instance, urls: urls) }
            }
        )
        .contextMenu {
            if instance.state == .running {
                Button(s.actionStop) {
                    Task { await viewModel.stopInstance(instance) }
                }
                Button(s.actionRestart) {
                    Task { await viewModel.restartInstance(instance, coldBoot: false) }
                }
                Button(s.toolkitADBTerminal) {
                    viewModel.openADBTerminal(for: instance)
                }
                Button(s.toolkitClipboardSync) {
                    viewModel.toggleClipboardSync(for: instance)
                }
            } else {
                Button(s.actionStart) {
                    Task { await viewModel.startInstance(instance, coldBoot: false) }
                }
                Button(localization.tr("冷启动 (Cold Boot)", "Cold Boot")) {
                    Task { await viewModel.startInstance(instance, coldBoot: true) }
                }
                Button(localization.tr("无头启动 (Headless)", "Start Headless")) {
                    Task { await viewModel.startInstance(instance, coldBoot: false, headless: true) }
                }
            }

            Divider()

            Button(s.actionClone) {
                cloneNewName = "\(instance.name)_Copy"
                cloneSource = instance
            }

            Button(s.actionRevealInFinder) {
                NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: instance.avdDirectoryPath)
            }

            Divider()

            Button(s.actionDelete, role: .destructive) {
                deleteTarget = instance
            }
            .disabled(instance.isProtected)
        }
    }

    private var emptyStateView: some View {
        LiquidGlassCard(padding: 16) {
            VStack(spacing: 10) {
                Image(systemName: "iphone.slash")
                    .font(.system(size: 24))
                    .foregroundStyle(.secondary)
                Text(s.sidebarNoInstances)
                    .font(.system(size: 13, weight: .semibold))
                Text(s.sidebarNoInstancesHint)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                NexusActionButton(s.sidebarNewInstance, systemImage: "plus", variant: .primary, size: .compact) {
                    viewModel.showCreationWizard = true
                }
            }
            .frame(maxWidth: .infinity)
        }
        .padding(.top, 12)
    }
}

// MARK: - Individual Sidebar Card

private struct InstanceSidebarCard: View {
    @Environment(\.colorScheme) private var colorScheme

    let instance: AVDInstance
    let isSelected: Bool
    let isBusy: Bool
    let isClipboardTarget: Bool
    let flag: String?
    let egress: EgressStatus?
    let rootStatus: RootStatus
    let localization: LocalizationStore
    let onSelect: () -> Void
    let onPlayStop: () -> Void
    let onDropAPK: @MainActor ([URL]) -> Void

    @State private var isDropTargeted: Bool = false

    private var s: DroidStrings { localization.strings }

    private var statusColor: Color {
        switch instance.state {
        case .running: return NexusTokens.live
        case .booting: return NexusTokens.warning
        case .stopped: return NexusTokens.offline
        }
    }

    var body: some View {
        LiquidGlassCard(
            cornerRadius: NexusTokens.radiusCard,
            padding: 10,
            isHighlighted: isDropTargeted || isSelected,
            highlightColor: isDropTargeted ? NexusTokens.androidGreen : NexusTokens.brandPrimary
        ) {
            VStack(alignment: .leading, spacing: 7) {
                // Top Row: Status dot + Name + Play/Stop button
                HStack(alignment: .center, spacing: 7) {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 8, height: 8)
                        .shadow(color: instance.state == .running ? NexusTokens.live.opacity(0.6) : .clear, radius: 4)

                    VStack(alignment: .leading, spacing: 1) {
                        Text(instance.name)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        HStack(spacing: 5) {
                            Text("API \(instance.hardware.apiLevel)")
                                .font(NexusTokens.monoCaption)
                                .foregroundStyle(.secondary)
                            Text("·")
                                .foregroundStyle(.secondary)
                            Text("\(instance.hardware.cpuCores)c / \(instance.hardware.ramMB)MB")
                                .font(NexusTokens.monoCaption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Spacer(minLength: 4)

                    if isBusy {
                        ProgressView()
                            .controlSize(.small)
                            .frame(width: 24, height: 24)
                    } else {
                        NexusIconButton(
                            systemImage: instance.state == .running ? "stop.fill" : "play.fill",
                            dimension: 24,
                            iconSize: 10.5,
                            isActive: instance.state == .running
                        ) {
                            onPlayStop()
                        }
                        .help(instance.state == .running ? s.actionStop : s.actionStart)
                    }
                }

                // Badges Row: Protected / Country + IP / Root / MITM CA / Clipboard
                HStack(spacing: 5) {
                    if instance.isProtected {
                        NexusBadgePill(
                            text: "🔒 \(s.sidebarProtected)",
                            tint: NexusTokens.warningForeground(for: colorScheme)
                        )
                    }

                    if let egress, !egress.ip.isEmpty {
                        NexusBadgePill(
                            text: "\(flag ?? "🌐") \(egress.ip)",
                            tint: NexusTokens.liveForeground(for: colorScheme)
                        )
                    } else if let boundNode = instance.metadata.boundProxyNode, !boundNode.isEmpty {
                        NexusBadgePill(
                            text: Self.deduplicatedProxyLabel(boundNode: boundNode, flag: flag),
                            tint: NexusTokens.infoForeground(for: colorScheme)
                        )
                    }

                    if rootStatus.isRooted {
                        NexusBadgePill(
                            text: "Root",
                            systemImage: "shield.lefthalf.filled",
                            tint: NexusTokens.accentForeground(for: colorScheme)
                        )
                    }

                    if instance.metadata.packetCapture.installedCAHash != nil {
                        NexusBadgePill(
                            text: "MITM CA",
                            systemImage: "exclamationmark.triangle.fill",
                            tint: NexusTokens.warningForeground(for: colorScheme)
                        )
                    }

                    if isClipboardTarget {
                        Image(systemName: "doc.on.clipboard.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(NexusTokens.accentForeground(for: colorScheme))
                    }
                }

                // Running Telemetry Row
                if instance.state == .running {
                    HStack(spacing: 8) {
                        if let serial = instance.adbSerial {
                            Text(serial)
                                .font(NexusTokens.monoCaption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if let tel = instance.telemetry {
                            Text(String(format: "%.1f GB · %.0f%%", tel.rssMB / 1024.0, tel.cpuPercent))
                                .font(NexusTokens.monoCaption)
                                .foregroundStyle(.primary.opacity(0.82))
                                .monospacedDigit()
                        }
                    }
                }

                if isDropTargeted && instance.state == .running {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.down.doc.fill")
                            .font(.system(size: 10.5))
                        Text(localization.tr("松手以安装 APK / XAPK", "Drop to install APK / XAPK"))
                            .font(.system(size: 10.5, weight: .semibold))
                    }
                    .foregroundStyle(NexusTokens.liveForeground(for: colorScheme))
                }
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: NexusTokens.radiusCard, style: .continuous))
        .onTapGesture { onSelect() }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            guard instance.state == .running else { return false }
            return DroppedFileURLCollector.handleDrop(providers: providers, onURLs: onDropAPK)
        }
    }

    /// Prevents duplicate flag emojis like `🇰🇷 🇰🇷 UR-KR-SKB-Seoul` when the
    /// Clash node name already starts with a regional-indicator flag pair.
    private static func deduplicatedProxyLabel(boundNode: String, flag: String?) -> String {
        let trimmed = boundNode.trimmingCharacters(in: .whitespacesAndNewlines)
        if let firstScalar = trimmed.unicodeScalars.first,
           (0x1F1E6...0x1F1FF).contains(firstScalar.value) {
            return trimmed
        }
        if let flag, !flag.isEmpty {
            return "\(flag) \(trimmed)"
        }
        return "🌐 \(trimmed)"
    }
}
