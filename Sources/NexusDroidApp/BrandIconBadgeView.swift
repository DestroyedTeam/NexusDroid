import NexusDroidCore
import SwiftUI

/// High-legibility brand emblem badge covering all 19 built-in smartphone brands plus generic Android fallback.
struct BrandIconBadgeView: View {
    let brand: DeviceBrandIcon
    var size: CGFloat = 24
    var cornerRadius: CGFloat? = nil

    private var resolvedRadius: CGFloat {
        cornerRadius ?? max(5, size * 0.27)
    }

    private var accentColor: Color {
        Color(hexString: brand.accentHex)
    }

    private var fgColor: Color {
        Color(hexString: brand.foregroundHex)
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: resolvedRadius, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [accentColor, accentColor.opacity(0.78)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )

            RoundedRectangle(cornerRadius: resolvedRadius, style: .continuous)
                .strokeBorder(.white.opacity(0.26), lineWidth: 0.75)

            Text(brand.monogram)
                .font(.system(size: max(8.5, size * (brand.monogram.count > 1 ? 0.40 : 0.50)), weight: .bold, design: .rounded))
                .foregroundStyle(fgColor)
                .minimumScaleFactor(0.6)
                .lineLimit(1)
        }
        .frame(width: size, height: size)
        .shadow(color: accentColor.opacity(0.26), radius: 2.5, y: 1)
        .help(brand.displayName)
    }
}

/// Compact modal sheet for renaming an instance's display name and optionally overriding its brand icon.
struct InstanceBrandingEditorSheet: View {
    @Environment(\.dismiss) private var dismiss

    let instance: AVDInstance
    let localization: LocalizationStore
    let onSave: (String?, DeviceBrandIcon?, Bool) -> Void

    @State private var draftName: String
    @State private var selectedIcon: DeviceBrandIcon?

    init(
        instance: AVDInstance,
        localization: LocalizationStore,
        onSave: @escaping (String?, DeviceBrandIcon?, Bool) -> Void
    ) {
        self.instance = instance
        self.localization = localization
        self.onSave = onSave
        self._draftName = State(initialValue: instance.metadata.displayName ?? "")
        self._selectedIcon = State(initialValue: instance.metadata.customBrandIcon)
    }

    private var defaultName: String {
        var copy = instance.metadata
        copy.displayName = nil
        return copy.resolvedDisplayName
    }

    private var defaultBrand: DeviceBrandIcon {
        var copy = instance.metadata
        copy.customBrandIcon = nil
        return copy.resolvedBrandIcon
    }

    private var previewBrand: DeviceBrandIcon {
        selectedIcon ?? defaultBrand
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                BrandIconBadgeView(brand: previewBrand, size: 34)
                VStack(alignment: .leading, spacing: 2) {
                    Text(localization.tr("自定义名称与品牌图标", "Customize Name & Brand Icon"))
                        .font(.system(size: 14, weight: .semibold))
                    Text("AVD ID: \(instance.name)")
                        .font(NexusTokens.monoCaption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(localization.tr("显示名称（留空则跟随机型默认名）", "Display Name (blank = model default)"))
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
                TextField(defaultName, text: $draftName)
                    .textFieldStyle(.roundedBorder)
                Text(localization.tr("将同步至模拟器窗口标题、系统设备名、中控台与右侧伴随栏。", "Syncs to emulator window title, Android device_name, control center & floating dock."))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(localization.tr("品牌图标", "Brand Icon"))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(localization.tr("跟随机型默认 (\(defaultBrand.displayName))", "Auto (\(defaultBrand.displayName))")) {
                        selectedIcon = nil
                    }
                    .buttonStyle(.link)
                    .font(.system(size: 11))
                }

                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 5), spacing: 6) {
                    ForEach(DeviceBrandIcon.allCases) { brand in
                        let isSelected = (selectedIcon == brand) || (selectedIcon == nil && brand == defaultBrand)
                        Button {
                            selectedIcon = brand
                        } label: {
                            VStack(spacing: 3) {
                                BrandIconBadgeView(brand: brand, size: 26)
                                Text(brand.displayName)
                                    .font(.system(size: 9.5, weight: isSelected ? .semibold : .regular))
                                    .lineLimit(1)
                                    .foregroundStyle(isSelected ? .primary : .secondary)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 5)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(isSelected ? NexusTokens.brandPrimary.opacity(0.16) : Color.clear)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(isSelected ? NexusTokens.brandPrimary : Color.clear, lineWidth: 1)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            HStack {
                Button(localization.tr("恢复默认", "Reset Default")) {
                    draftName = ""
                    selectedIcon = nil
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                Spacer()
                Button(localization.tr("取消", "Cancel")) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Button(localization.tr("保存", "Save")) {
                    let trimmed = draftName.trimmingCharacters(in: .whitespacesAndNewlines)
                    onSave(trimmed.isEmpty ? nil : trimmed, selectedIcon, selectedIcon == nil)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 440)
    }
}

private extension Color {
    init(hexString: String) {
        let cleaned = hexString.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: cleaned).scanHexInt64(&int)
        let r = Double((int >> 16) & 0xFF) / 255.0
        let g = Double((int >> 8) & 0xFF) / 255.0
        let b = Double(int & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: 1.0)
    }
}
