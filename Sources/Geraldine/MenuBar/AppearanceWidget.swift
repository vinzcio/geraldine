import SwiftUI

/// Light, Dark, or Auto for the whole Mac as a popover tile.
struct AppearanceWidget: View {
    let size: WidgetSize
    @EnvironmentObject private var appearance: SystemAppearanceController
    @Environment(\.widgetCustomizationActive) private var customizationActive

    var body: some View {
        VStack(alignment: .leading, spacing: size == .small ? 6 : 8) {
            HStack(spacing: 5) {
                Image(systemName: Module.appearance.systemImage)
                    .font(.caption).foregroundStyle(Module.appearance.tint)
                Text(Module.appearance.title)
                    .font(.caption.weight(.medium)).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 4)
                // Hidden while editing so it never sits under the resize badge.
                if size != .small, !customizationActive {
                    Text(appearance.summary).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            AppearanceSwitch()
        }
        .metricTileFrame(customizationActive: customizationActive)
    }
}
