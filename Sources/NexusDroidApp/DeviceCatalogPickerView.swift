import NexusDroidCore
import SwiftUI

/// Searchable, brand-grouped real Android phone catalog picker (134+ models across 19 brands)
/// designed under UI Quality OS (`liquid-glass`).
struct DeviceCatalogPickerView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @Binding var selectedPresetID: String
    let localization: LocalizationStore
    var listHeight: CGFloat = 230
    let onSelectPreset: (DeviceModelPreset) -> Void

    @State private var selectedBrand: String? = nil
    @State private var selectedRegion: String = "All"
    @State private var searchQuery: String = ""

    private let regionOptions: [String] = ["All", "Global", "China", "Korea", "US", "Japan"]

    private var brands: [String] {
        DeviceIdentityEngine.availableBrands
    }

    private var filteredPresets: [DeviceModelPreset] {
        let regionArg: String? = selectedRegion == "All" ? nil : selectedRegion
        return DeviceIdentityEngine.searchPresets(
            query: searchQuery,
            brand: selectedBrand,
            region: regionArg
        )
    }

    private var currentPreset: DeviceModelPreset? {
        DeviceIdentityEngine.presetLibrary.first(where: { $0.id == selectedPresetID })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Top Controls: Search + Region filter + 1-Click Random Real Phone
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    TextField(
                        localization.tr(
                            "搜索品牌 / 系列 / 型号 / 核准号 (共 \(DeviceIdentityEngine.presetLibrary.count) 款)…",
                            "Search brand / series / model / MIIT (\(DeviceIdentityEngine.presetLibrary.count) models)…"
                        ),
                        text: $searchQuery
                    )
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))

                    if !searchQuery.isEmpty {
                        Button {
                            searchQuery = ""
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
                        .fill(colorScheme == .dark ? Color.white.opacity(0.06) : Color.black.opacity(0.035))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: NexusTokens.radiusTile, style: .continuous)
                        .strokeBorder(NexusTokens.subtleStroke(for: colorScheme), lineWidth: 0.75)
                )

                // Region Filter Menu
                Menu {
                    ForEach(regionOptions, id: \.self) { region in
                        Button {
                            selectedRegion = region
                        } label: {
                            HStack {
                                Text(regionLabel(region))
                                if selectedRegion == region {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    NexusMenuLabel(
                        title: regionLabel(selectedRegion),
                        systemImage: "globe",
                        size: .compact
                    )
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .focusEffectDisabled()
                .fixedSize()

                // 1-Click Random Real Phone (honors active brand/region filter)
                NexusActionButton(
                    localization.tr("随机真机", "Random Phone"),
                    systemImage: "shuffle",
                    variant: .secondary,
                    size: .compact
                ) {
                    let regionArg: String? = selectedRegion == "All" ? nil : selectedRegion
                    let picked = DeviceIdentityEngine.randomPreset(brand: selectedBrand, region: regionArg)
                    selectedPresetID = picked.id
                    onSelectPreset(picked)
                }
            }

            // Brand Filter Chips Bar
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    brandChip(
                        title: localization.tr("全部", "All"),
                        count: DeviceIdentityEngine.presetLibrary.count,
                        isSelected: selectedBrand == nil
                    ) {
                        selectedBrand = nil
                    }

                    ForEach(brands, id: \.self) { brand in
                        let count = DeviceIdentityEngine.presets(forBrand: brand).count
                        brandChip(
                            title: brand,
                            count: count,
                            isSelected: selectedBrand == brand
                        ) {
                            selectedBrand = (selectedBrand == brand) ? nil : brand
                        }
                    }
                }
                .padding(.vertical, 1)
            }

            // Active Selection Summary Strip
            HStack(spacing: 6) {
                if let current = currentPreset {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(NexusTokens.accentForeground(for: colorScheme))
                    Text(
                        localization.tr(
                            "当前机型：\(current.displayName) · \(current.series) · \(current.model) · TAC \(current.tacPrefix)",
                            "Selected: \(current.displayName) · \(current.series) · \(current.model) · TAC \(current.tacPrefix)"
                        )
                    )
                    .font(NexusTokens.monoCaption)
                    .foregroundStyle(.primary.opacity(0.88))
                    .lineLimit(1)
                }
                Spacer()
                Text(
                    localization.tr(
                        "显示 \(filteredPresets.count) / \(DeviceIdentityEngine.presetLibrary.count) 款 · \(brands.count) 个品牌",
                        "\(filteredPresets.count) of \(DeviceIdentityEngine.presetLibrary.count) models · \(brands.count) brands"
                    )
                )
                .font(NexusTokens.monoCaption)
                .foregroundStyle(.secondary)
            }

            // Scrollable 2-Column Real Phone Catalog Grid
            if filteredPresets.isEmpty {
                HStack {
                    Spacer()
                    VStack(spacing: 6) {
                        Image(systemName: "iphone.slash")
                            .font(.system(size: 18))
                            .foregroundStyle(.secondary)
                        Text(localization.tr("没有匹配的机型，尝试清空搜索或切换品牌/地区。", "No matching phones. Clear search or switch brand/region."))
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 24)
                    Spacer()
                }
                .background(
                    RoundedRectangle(cornerRadius: NexusTokens.radiusTile, style: .continuous)
                        .fill(Color.primary.opacity(colorScheme == .dark ? 0.04 : 0.025))
                )
            } else {
                ScrollView {
                    LazyVGrid(
                        columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)],
                        spacing: 8
                    ) {
                        ForEach(filteredPresets) { preset in
                            presetTile(preset)
                        }
                    }
                    .padding(6)
                }
                .frame(height: listHeight)
                .background(
                    RoundedRectangle(cornerRadius: NexusTokens.radiusTile, style: .continuous)
                        .fill(colorScheme == .dark ? Color.black.opacity(0.20) : Color.black.opacity(0.025))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: NexusTokens.radiusTile, style: .continuous)
                        .strokeBorder(NexusTokens.subtleStroke(for: colorScheme), lineWidth: 0.75)
                )
            }
        }
    }

    private func brandChip(title: String, count: Int, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button {
            withAnimation(NexusTokens.animation(reduceMotion: reduceMotion)) {
                action()
            }
        } label: {
            HStack(spacing: 4) {
                Text(title)
                    .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                Text("\(count)")
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    .opacity(isSelected ? 0.88 : 0.6)
            }
            .foregroundStyle(
                isSelected
                    ? NexusTokens.onBrandForeground(for: colorScheme)
                    : Color.primary.opacity(0.84)
            )
            .padding(.horizontal, 9)
            .padding(.vertical, 4.5)
            .background {
                if isSelected {
                    Capsule(style: .continuous)
                        .fill(NexusTokens.primaryButtonGradient(for: colorScheme))
                } else {
                    Capsule(style: .continuous)
                        .fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.05))
                }
            }
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(
                        isSelected ? Color.white.opacity(0.22) : NexusTokens.subtleStroke(for: colorScheme),
                        lineWidth: 0.75
                    )
            )
        }
        .buttonStyle(NexusInteractiveButtonStyle(pressedScale: 0.97))
        .focusEffectDisabled()
    }

    private func presetTile(_ preset: DeviceModelPreset) -> some View {
        let isSelected = preset.id == selectedPresetID
        return Button {
            selectedPresetID = preset.id
            onSelectPreset(preset)
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(preset.displayName)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if isSelected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(NexusTokens.accentForeground(for: colorScheme))
                    }
                }

                HStack(spacing: 5) {
                    Text(preset.brand)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(NexusTokens.accentForeground(for: colorScheme))
                    if !preset.series.isEmpty {
                        Text("· \(preset.series)")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Text(preset.region)
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(
                            Capsule(style: .continuous)
                                .fill(Color.primary.opacity(colorScheme == .dark ? 0.09 : 0.06))
                        )
                }

                HStack(spacing: 6) {
                    Text(preset.model)
                        .font(NexusTokens.monoCaption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if !preset.device.isEmpty {
                        Text("(\(preset.device))")
                            .font(NexusTokens.monoCaption)
                            .foregroundStyle(.secondary.opacity(0.8))
                            .lineLimit(1)
                    }
                    Spacer(minLength: 2)
                    Text("TAC \(preset.tacPrefix)")
                        .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(.secondary.opacity(0.85))
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                    .fill(
                        isSelected
                            ? NexusTokens.brandPrimary.opacity(colorScheme == .dark ? 0.18 : 0.10)
                            : (colorScheme == .dark ? Color.white.opacity(0.05) : Color.white.opacity(0.86))
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                    .strokeBorder(
                        isSelected
                            ? NexusTokens.brandPrimary.opacity(0.75)
                            : NexusTokens.subtleStroke(for: colorScheme),
                        lineWidth: isSelected ? 1.25 : 0.75
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 8.5, style: .continuous))
        }
        .buttonStyle(NexusInteractiveButtonStyle(pressedScale: 0.985))
        .focusEffectDisabled()
    }

    private func regionLabel(_ region: String) -> String {
        switch region {
        case "All": return localization.tr("全部地区", "All Regions")
        case "Global": return localization.tr("国际版", "Global")
        case "China": return localization.tr("国行", "China")
        case "Korea": return localization.tr("韩版", "Korea")
        case "US": return localization.tr("美版", "US")
        case "Japan": return localization.tr("日版", "Japan")
        default: return region
        }
    }
}
