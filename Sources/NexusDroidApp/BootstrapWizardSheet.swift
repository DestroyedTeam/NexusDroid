import AppKit
import NexusDroidCore
import SwiftUI

/// macOS Tahoe Liquid Glass sheet for zero-Android-Studio environment bootstrap.
/// Drives `BootstrapCoordinatorActor` via `DroidViewModel` with non-invasive reuse
/// of existing SDK components and protected AVDs.
struct BootstrapWizardSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    @Bindable var viewModel: DroidViewModel
    let localization: LocalizationStore

    @State private var includeSystemImage: Bool = true
    @State private var showNetworkOptions: Bool = false
    @State private var proxyURLInput: String = ""
    @State private var mirrorBaseURLInput: String = ""
    @State private var isAuditing: Bool = false

    private var s: DroidStrings { localization.strings }

    private var currentOptions: BootstrapOptions {
        let trimmedProxy = proxyURLInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedMirror = mirrorBaseURLInput.trimmingCharacters(in: .whitespacesAndNewlines)
        return BootstrapOptions(
            sdkRootOverride: nil,
            includeSystemImage: includeSystemImage,
            systemImagePackage: BootstrapOptions.defaultSystemImagePackage,
            proxyURL: trimmedProxy.isEmpty ? nil : trimmedProxy,
            mirrorBaseURL: trimmedMirror.isEmpty ? nil : trimmedMirror,
            minimumFreeBytesForImage: BootstrapOptions.defaultMinimumFreeBytesForImage,
            forceReinstall: false
        )
    }

    private var proxyValidationError: String? {
        let trimmed = proxyURLInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard !containsControlCharacters(trimmed) else {
            return localization.tr("代理地址不能包含控制字符或换行", "Proxy URL must not contain control characters or newlines")
        }
        do {
            _ = try BootstrapProxyConfig.parse(trimmed)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private var mirrorValidationError: String? {
        let trimmed = mirrorBaseURLInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard !containsControlCharacters(trimmed) else {
            return localization.tr("镜像地址不能包含控制字符或换行", "Mirror URL must not contain control characters or newlines")
        }
        guard !trimmed.contains(where: { $0.isWhitespace }) else {
            return localization.tr("镜像地址不能包含空白字符", "Mirror URL must not contain whitespace")
        }
        guard let url = URL(string: trimmed), url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty else {
            return localization.tr("仅支持有效的 HTTPS 镜像地址", "Mirror URL must be a valid HTTPS URL")
        }
        guard url.query == nil, url.fragment == nil else {
            return localization.tr("镜像地址不能包含查询或片段", "Mirror URL must not contain query or fragment")
        }
        if url.user != nil || url.password != nil {
            return localization.tr("镜像地址不允许嵌入账号密码", "Mirror URL must not embed credentials")
        }
        return nil
    }

    private func containsControlCharacters(_ value: String) -> Bool {
        value.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }

    private var isCompletedReady: Bool {
        !viewModel.isBootstrapping
            && viewModel.bootstrapError == nil
            && viewModel.bootstrapLastResult?.finalPhase == .ready
    }

    private var showProgressSection: Bool {
        viewModel.isBootstrapping
            || viewModel.bootstrapProgress != nil
            || viewModel.bootstrapError != nil
            || viewModel.bootstrapLastResult != nil
    }

    private var canStartBootstrap: Bool {
        guard !viewModel.isBootstrapping, !isAuditing else { return false }
        guard proxyValidationError == nil, mirrorValidationError == nil else { return false }
        if let plan = viewModel.bootstrapPlan, plan.needsBootstrap, !plan.diskSpaceSufficient {
            return false
        }
        return true
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider().opacity(0.6)

            ScrollView {
                VStack(alignment: .leading, spacing: NexusTokens.spaceMD) {
                    auditChecklistCard
                    optionsCard
                    if showProgressSection {
                        liveProgressCard
                    }
                }
                .padding(20)
            }

            Divider().opacity(0.6)
            footerBar
        }
        .frame(minWidth: 640, idealWidth: 680, minHeight: 560, idealHeight: 620)
        .background(NexusTokens.pageBackground(for: colorScheme))
        .interactiveDismissDisabled(viewModel.isBootstrapping)
        .task {
            if !viewModel.isBootstrapping {
                viewModel.bootstrapError = nil
                viewModel.bootstrapLastResult = nil
                viewModel.bootstrapProgress = nil
            }
            await performAudit()
        }
        .onChange(of: includeSystemImage) { _, _ in
            guard !viewModel.isBootstrapping else { return }
            Task { await performAudit() }
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(alignment: .center, spacing: NexusTokens.spaceMD) {
            Image(systemName: "shippingbox.and.arrow.backward.fill")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(NexusTokens.accentForeground(for: colorScheme))
                .frame(width: 34, height: 34)
                .background(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(NexusTokens.brandPrimary.opacity(colorScheme == .dark ? 0.22 : 0.12))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(NexusTokens.brandPrimaryHover.opacity(0.28), lineWidth: 0.75)
                )

            VStack(alignment: .leading, spacing: 2) {
                Text(localization.tr("环境一键初始化", "Environment Bootstrap"))
                    .font(.system(size: 16, weight: .bold))
                Text(
                    localization.tr(
                        "无需安装 Android Studio，自动补齐 JRE 21 与官方 SDK；既有 SDK 与受保护 AVD 100% 零侵入复用。",
                        "Zero-Android-Studio setup for JRE 21 & official SDK — 100% non-invasive reuse of existing SDK & protected AVDs."
                    )
                )
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .lineLimit(2)
            }

            Spacer(minLength: 8)

            NexusActionButton(
                s.actionClose,
                variant: .secondary,
                size: .compact
            ) {
                dismiss()
            }
            .disabled(viewModel.isBootstrapping)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    // MARK: - Environment Audit Checklist Card

    private var auditChecklistCard: some View {
        let plan = viewModel.bootstrapPlan
        let installCount = plan?.items.filter { $0.action == BootstrapPlanItem.actionInstall }.count ?? 0

        return LiquidGlassCard(padding: 14) {
            VStack(alignment: .leading, spacing: 10) {
                NexusSectionHeader(
                    localization.tr("环境审计清单", "Environment Audit"),
                    subtitle: plan.map { p in
                        localization.tr(
                            "SDK 路径：\(p.sdkRoot)",
                            "SDK Root: \(p.sdkRoot)"
                        )
                    } ?? localization.tr("正在检测宿主 Java 与 Android SDK…", "Auditing host Java & Android SDK…"),
                    systemImage: "checklist"
                ) {
                    if isAuditing {
                        ProgressView()
                            .controlSize(.small)
                    } else if let plan {
                        if !plan.needsBootstrap {
                            NexusBadgePill(
                                text: localization.tr("全部就绪", "All Ready"),
                                systemImage: "checkmark.seal.fill",
                                tint: NexusTokens.liveForeground(for: colorScheme)
                            )
                        } else {
                            NexusBadgePill(
                                text: localization.tr("待安装 \(installCount) 项", "\(installCount) to Install"),
                                systemImage: "arrow.down.circle",
                                tint: NexusTokens.warningForeground(for: colorScheme)
                            )
                        }
                    }
                }

                if let plan {
                    VStack(spacing: 6) {
                        ForEach(plan.items) { item in
                            planItemRow(item)
                        }
                    }

                    Divider().opacity(0.45)

                    HStack(spacing: 12) {
                        Label(
                            plan.totalEstimatedDownloadMB > 0
                                ? localization.tr(
                                    "预计总下载：~\(plan.totalEstimatedDownloadMB) MB",
                                    "Estimated download: ~\(plan.totalEstimatedDownloadMB) MB"
                                )
                                : localization.tr(
                                    "所有选定组件均已存在，无需下载",
                                    "All selected components already installed"
                                ),
                            systemImage: "arrow.down.doc"
                        )
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)

                        Spacer()

                        if let javaHome = plan.javaHome, !javaHome.isEmpty {
                            Text("Java: \(javaHome)")
                                .font(NexusTokens.monoCaption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .frame(maxWidth: 260, alignment: .trailing)
                        }
                    }
                } else {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text(localization.tr("正在扫描宿主机环境…", "Scanning host environment…"))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 8)
                }
            }
        }
    }

    private func planItemRow(_ item: BootstrapPlanItem) -> some View {
        let isReuse = item.action == BootstrapPlanItem.actionReuse
        let isInstall = item.action == BootstrapPlanItem.actionInstall

        let iconName: String = if isReuse {
            "checkmark.circle.fill"
        } else if isInstall {
            "circle.dashed"
        } else {
            "minus.circle"
        }

        let iconTint: Color = if isReuse {
            NexusTokens.liveForeground(for: colorScheme)
        } else if isInstall {
            NexusTokens.warningForeground(for: colorScheme)
        } else {
            .secondary
        }

        return HStack(alignment: .center, spacing: 10) {
            Image(systemName: iconName)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(iconTint)
                .frame(width: 18)

            VStack(alignment: .leading, spacing: 2) {
                Text(localizedItemTitle(item))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(isReuse || isInstall ? .primary : .secondary)
                Text(item.detail)
                    .font(NexusTokens.monoCaption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }

            Spacer(minLength: 8)

            if isInstall && item.estimatedMB > 0 {
                Text("~\(item.estimatedMB) MB")
                    .font(NexusTokens.monoCaption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }

            if isReuse {
                NexusBadgePill(
                    text: localization.tr("复用", "Reuse"),
                    systemImage: "checkmark",
                    tint: NexusTokens.liveForeground(for: colorScheme)
                )
            } else if isInstall {
                NexusBadgePill(
                    text: localization.tr("待安装", "Install"),
                    tint: NexusTokens.warningForeground(for: colorScheme)
                )
            } else {
                NexusBadgePill(
                    text: localization.tr("跳过", "Skip"),
                    tint: .secondary
                )
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: NexusTokens.radiusTile, style: .continuous)
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.045 : 0.03))
        )
    }

    // MARK: - Options Card

    private var optionsCard: some View {
        let plan = viewModel.bootstrapPlan
        let availableBytes = plan?.availableDiskBytes ?? -1
        let requiredBytes: Int64 = {
            if let plan, plan.minimumRequiredDiskBytes > 0 {
                return plan.minimumRequiredDiskBytes
            }
            return includeSystemImage ? BootstrapOptions.defaultMinimumFreeBytesForImage : 0
        }()
        let diskOK = plan?.diskSpaceSufficient ?? true

        return LiquidGlassCard(padding: 14) {
            VStack(alignment: .leading, spacing: 12) {
                NexusSectionHeader(
                    localization.tr("初始化选项", "Bootstrap Options"),
                    subtitle: localization.tr("按需选择默认系统镜像与网络下载配置", "Configure default system image and optional network settings"),
                    systemImage: "slider.horizontal.3"
                )

                // System image toggle + live disk space pill
                HStack(alignment: .center, spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(
                            localization.tr(
                                "立即下载默认 Android 13 (API 33) Play Store 镜像 (~1.45 GB)",
                                "Download default Android 13 (API 33) Play Store image (~1.45 GB)"
                            )
                        )
                        .font(.system(size: 12, weight: .semibold))
                        Text(
                            localization.tr(
                                "推荐勾选，初始化完成后即可直接创建实例；磁盘空间紧张时可取消稍后下载。",
                                "Recommended for instant AVD creation; uncheck to skip when disk space is tight."
                            )
                        )
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                    }

                    Spacer(minLength: 8)

                    Toggle("", isOn: $includeSystemImage)
                        .labelsHidden()
                        .toggleStyle(NexusSwitchStyle())
                        .disabled(viewModel.isBootstrapping)
                }

                // Disk space indicator row
                HStack(spacing: 8) {
                    NexusMetricPill(
                        title: localization.tr("目标卷可用空间", "Disk Available"),
                        value: formatGB(availableBytes),
                        unit: requiredBytes > 0
                            ? localization.tr("/ 需 \(formatGB(requiredBytes))", "/ req \(formatGB(requiredBytes))")
                            : nil,
                        systemImage: diskOK ? "internaldrive.fill" : "exclamationmark.triangle.fill",
                        tint: diskOK ? NexusTokens.live : NexusTokens.warning
                    )

                    if !diskOK {
                        Text(
                            localization.tr(
                                "可用磁盘空间不足（至少需要 \(formatGB(requiredBytes))），请释放空间或取消勾选系统镜像。",
                                "Insufficient free disk space (at least \(formatGB(requiredBytes)) required). Free space or uncheck the system image."
                            )
                        )
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(NexusTokens.warningForeground(for: colorScheme))
                        .lineLimit(2)
                    }

                    Spacer(minLength: 0)
                }

                Divider().opacity(0.45)

                // Collapsible Network Proxy & Mirror Settings
                DisclosureGroup(isExpanded: $showNetworkOptions) {
                    VStack(alignment: .leading, spacing: 10) {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(localization.tr("网络代理 (可选)", "Network Proxy (Optional)"))
                                    .font(.system(size: 11.5, weight: .semibold))
                                Spacer()
                                if let detected = plan?.detectedProxy {
                                    NexusBadgePill(
                                        text: localization.tr("已检测：\(detected)", "Detected: \(detected)"),
                                        tint: NexusTokens.infoForeground(for: colorScheme)
                                    )
                                }
                            }

                            TextField(
                                plan?.detectedProxy ?? "http://127.0.0.1:7890 / socks5://127.0.0.1:7891",
                                text: $proxyURLInput
                            )
                            .textFieldStyle(.roundedBorder)
                            .font(NexusTokens.monoCaption)
                            .disabled(viewModel.isBootstrapping)

                            if let proxyErr = proxyValidationError {
                                Text(proxyErr)
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(NexusTokens.dangerForeground(for: colorScheme))
                            } else {
                                Text(
                                    localization.tr(
                                        "留空则自动使用环境变量或 macOS 系统代理；支持 http:// 与 socks5://（不含认证信息）。",
                                        "Leave blank to auto-detect environment or macOS system proxy; supports http:// and socks5://."
                                    )
                                )
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                            }
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            Text(localization.tr("HTTPS 镜像基址 (可选)", "HTTPS Mirror Base URL (Optional)"))
                                .font(.system(size: 11.5, weight: .semibold))

                            TextField(
                                "https://dl.google.com/android/repository/",
                                text: $mirrorBaseURLInput
                            )
                            .textFieldStyle(.roundedBorder)
                            .font(NexusTokens.monoCaption)
                            .disabled(viewModel.isBootstrapping)

                            if let mirrorErr = mirrorValidationError {
                                Text(mirrorErr)
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(NexusTokens.dangerForeground(for: colorScheme))
                            } else {
                                Text(
                                    localization.tr(
                                        "仅用于加速 cmdline-tools 下载；仍严格校验 Google 官方哈希签名。",
                                        "Accelerates cmdline-tools download only; official upstream checksums are still enforced."
                                    )
                                )
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                            }
                        }

                        HStack {
                            Spacer()
                            NexusActionButton(
                                localization.tr("重新检测", "Re-audit"),
                                systemImage: "arrow.clockwise",
                                variant: .secondary,
                                size: .mini
                            ) {
                                Task { await performAudit() }
                            }
                            .disabled(viewModel.isBootstrapping || isAuditing || proxyValidationError != nil || mirrorValidationError != nil)
                        }
                    }
                    .padding(.top, 8)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "network")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(NexusTokens.accentForeground(for: colorScheme))
                        Text(localization.tr("网络代理与镜像设置", "Network Proxy & Mirror Settings"))
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.primary)
                        if let detected = plan?.detectedProxy, proxyURLInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            NexusBadgePill(
                                text: detected,
                                tint: .secondary
                            )
                        }
                    }
                }
            }
        }
    }

    // MARK: - Live Progress / Error / Success Card

    @ViewBuilder
    private var liveProgressCard: some View {
        if isCompletedReady, let result = viewModel.bootstrapLastResult {
            successSummaryCard(result)
        } else if let errorText = viewModel.bootstrapError, !viewModel.isBootstrapping {
            failureDiagnosticCard(errorText)
        } else {
            runningProgressCard
        }
    }

    private var runningProgressCard: some View {
        let progress = viewModel.bootstrapProgress
        let step = max(progress?.stepIndex ?? 0, viewModel.isBootstrapping ? 1 : 0)
        let total = max(progress?.totalSteps ?? BootstrapCoordinatorActor.totalSteps, 1)
        let fraction = min(max(progress?.fraction ?? 0, 0), 1)
        let phase = progress?.phase ?? .auditing

        return LiquidGlassCard(
            padding: 14,
            isHighlighted: viewModel.isBootstrapping,
            highlightColor: NexusTokens.brandPrimary
        ) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    if viewModel.isBootstrapping {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: phase == .cancelled ? "xmark.circle.fill" : "clock.arrow.circlepath")
                            .foregroundStyle(phase == .cancelled ? NexusTokens.warningForeground(for: colorScheme) : .secondary)
                    }

                    Text(
                        localization.tr(
                            "第 \(step) / \(total) 步",
                            "Step \(step) / \(total)"
                        )
                    )
                    .font(.system(size: 12, weight: .semibold))
                    .monospacedDigit()

                    NexusBadgePill(
                        text: localizedPhaseTitle(phase),
                        tint: phase == .cancelled
                            ? NexusTokens.warningForeground(for: colorScheme)
                            : NexusTokens.accentForeground(for: colorScheme)
                    )

                    Spacer()

                    Text("\(Int((fraction * 100).rounded()))%")
                        .font(NexusTokens.monoValue)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }

                ProgressView(value: fraction)
                    .progressViewStyle(.linear)
                    .tint(NexusTokens.brandPrimary)

                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(
                        progress?.message
                            ?? localization.tr("正在准备初始化任务…", "Preparing bootstrap pipeline…")
                    )
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)

                    Spacer(minLength: 8)

                    if let downloaded = progress?.bytesDownloaded {
                        Text(formatTransferProgress(downloaded: downloaded, total: progress?.bytesTotal))
                            .font(NexusTokens.monoCaption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
            }
        }
    }

    private func failureDiagnosticCard(_ errorText: String) -> some View {
        LiquidGlassCard(
            padding: 14,
            isHighlighted: true,
            highlightColor: NexusTokens.danger
        ) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.octagon.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(NexusTokens.dangerForeground(for: colorScheme))
                    Text(localization.tr("初始化未能完成", "Bootstrap Failed"))
                        .font(.system(size: 13, weight: .semibold))
                    Spacer()
                    NexusActionButton(
                        s.actionRetry,
                        systemImage: "arrow.clockwise",
                        variant: .subtleWarning,
                        size: .compact
                    ) {
                        startBootstrap()
                    }
                    .disabled(!canStartBootstrap)
                }

                Text(errorText)
                    .font(NexusTokens.monoCaption)
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: NexusTokens.radiusTile, style: .continuous)
                            .fill(NexusTokens.danger.opacity(colorScheme == .dark ? 0.14 : 0.08))
                    )
            }
        }
    }

    private func successSummaryCard(_ result: BootstrapResult) -> some View {
        LiquidGlassCard(
            padding: 14,
            isHighlighted: true,
            highlightColor: NexusTokens.live
        ) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(NexusTokens.liveForeground(for: colorScheme))
                    Text(localization.tr("运行环境已就绪", "Environment Ready"))
                        .font(.system(size: 13, weight: .semibold))
                    Spacer()
                    NexusActionButton(
                        s.actionDone,
                        systemImage: "checkmark",
                        variant: .subtleLive,
                        size: .compact
                    ) {
                        dismiss()
                    }
                }

                HStack(spacing: 10) {
                    NexusBadgePill(
                        text: result.doctorReport.sdkReady
                            ? localization.tr("SDK 已就绪 ✓", "SDK Ready ✓")
                            : localization.tr("SDK 待检", "SDK Check"),
                        systemImage: result.doctorReport.sdkReady ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                        tint: result.doctorReport.sdkReady
                            ? NexusTokens.liveForeground(for: colorScheme)
                            : NexusTokens.warningForeground(for: colorScheme)
                    )
                    NexusBadgePill(
                        text: result.doctorReport.jbrDetected
                            ? localization.tr("Java 17+ 已就绪 ✓", "Java 17+ Ready ✓")
                            : localization.tr("Java 待检", "Java Check"),
                        systemImage: result.doctorReport.jbrDetected ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                        tint: result.doctorReport.jbrDetected
                            ? NexusTokens.liveForeground(for: colorScheme)
                            : NexusTokens.warningForeground(for: colorScheme)
                    )
                    Spacer()
                    Text(
                        localization.tr(
                            "新安装 \(result.installedComponents.count) 项 · 复用 \(result.reusedComponents.count) 项",
                            "Installed \(result.installedComponents.count) · Reused \(result.reusedComponents.count)"
                        )
                    )
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: - Footer

    private var footerBar: some View {
        HStack(spacing: NexusTokens.spaceMD) {
            Group {
                if viewModel.isBootstrapping {
                    Text(
                        localization.tr(
                            "取消后将自动终止子进程并清理临时下载目录，绝不破坏既有 SDK。",
                            "Cancelling terminates child processes and cleans temporary files without touching existing SDKs."
                        )
                    )
                } else if isCompletedReady {
                    Text(
                        localization.tr(
                            "所有核心环境检查通过，现在可以创建或启动 Android 实例。",
                            "Core environment ready. You can now create and launch Android instances."
                        )
                    )
                } else if let plan = viewModel.bootstrapPlan, !plan.needsBootstrap {
                    Text(
                        localization.tr(
                            "检测到所需组件均已就绪，点击可执行完整性复检。",
                            "All selected components are present. Run to re-verify integrity."
                        )
                    )
                } else {
                    Text(
                        localization.tr(
                            "所有下载强制 HTTPS + 哈希校验，仅补齐缺失组件。",
                            "HTTPS-only downloads with checksum verification; installs missing components only."
                        )
                    )
                }
            }
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .lineLimit(2)

            Spacer(minLength: 8)

            if viewModel.isBootstrapping {
                NexusActionButton(
                    localization.tr("取消并清理", "Cancel & Clean Up"),
                    systemImage: "xmark.circle.fill",
                    variant: .destructive,
                    size: .regular
                ) {
                    Task { await viewModel.cancelBootstrap() }
                }
            } else if isCompletedReady {
                NexusActionButton(
                    s.actionDone,
                    systemImage: "checkmark",
                    variant: .primary,
                    size: .regular
                ) {
                    dismiss()
                }
            } else {
                NexusActionButton(
                    localization.tr("一键初始化环境", "Initialize Environment"),
                    systemImage: "sparkles",
                    variant: .primary,
                    size: .regular
                ) {
                    startBootstrap()
                }
                .disabled(!canStartBootstrap)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    // MARK: - Actions & Formatting Helpers

    private func performAudit() async {
        isAuditing = true
        defer { isAuditing = false }
        await viewModel.refreshBootstrapPlan(options: currentOptions)
    }

    private func startBootstrap() {
        let options = currentOptions
        Task {
            await viewModel.runBootstrap(options: options)
        }
    }

    private func localizedItemTitle(_ item: BootstrapPlanItem) -> String {
        switch item.id {
        case "jre":
            return localization.tr("JRE 21 运行时 (Temurin arm64)", "JRE 21 Runtime (Temurin arm64)")
        case "cmdline-tools":
            return localization.tr("Android SDK 命令行工具 (cmdline-tools)", "Android SDK cmdline-tools")
        case "platform-tools":
            return localization.tr("Platform-Tools (adb)", "Platform-Tools (adb)")
        case "emulator":
            return localization.tr("Android Emulator (Apple Silicon HVF)", "Android Emulator (Apple Silicon HVF)")
        case "system-image":
            return localization.tr("默认系统镜像 (Android 13 Play Store)", "Default System Image (Android 13 Play Store)")
        default:
            return item.title
        }
    }

    private func localizedPhaseTitle(_ phase: BootstrapPhase) -> String {
        switch phase {
        case .auditing: return localization.tr("环境审计", "Auditing")
        case .needsBootstrap: return localization.tr("待初始化", "Needs Setup")
        case .planning: return localization.tr("生成计划", "Planning")
        case .installingJRE: return localization.tr("安装 JRE 21", "Installing JRE 21")
        case .installingCmdlineTools: return localization.tr("安装 cmdline-tools", "Installing cmdline-tools")
        case .acceptingLicenses: return localization.tr("签署 SDK 许可", "Accepting Licenses")
        case .installingSDKPackages: return localization.tr("安装核心 SDK", "Installing SDK Core")
        case .installingSystemImage: return localization.tr("安装系统镜像", "Installing System Image")
        case .ready: return localization.tr("已就绪", "Ready")
        case .cancelled: return localization.tr("已取消", "Cancelled")
        case .failed: return localization.tr("失败", "Failed")
        }
    }

    private func formatGB(_ bytes: Int64) -> String {
        guard bytes >= 0 else {
            return localization.tr("未知", "Unknown")
        }
        let gb = Double(bytes) / 1_073_741_824.0
        return String(format: "%.1f GB", gb)
    }

    private func formatTransferProgress(downloaded: Int64, total: Int64?) -> String {
        let dlMB = Double(downloaded) / 1_048_576.0
        if let total, total > 0 {
            let totalMB = Double(total) / 1_048_576.0
            return String(format: "%.1f / %.1f MB", dlMB, totalMB)
        }
        return String(format: "%.1f MB", dlMB)
    }
}
