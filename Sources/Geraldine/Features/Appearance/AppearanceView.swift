import SwiftUI

struct AppearanceView: View {
    @EnvironmentObject private var appearance: SystemAppearanceController

    var body: some View {
        ModulePage(module: .appearance, headerTint: appearance.mode?.tint, headerStyle: .utility, widthRole: .focused) {
            SectionCard(tier: .base, padding: 18, cornerRadius: Theme.Radius.card) {
                SectionHeader("Your Mac", subtitle: appearance.summary)
                AppearanceSwitch().frame(height: 96)
            }
            SectionCard(tier: .base, padding: 18, cornerRadius: Theme.Radius.card) {
                SectionHeader("Auto On Time", subtitle: """
                    macOS waits for a full minute without any input before Auto switches. Working through sunset, or \
                    leaving Stay Active on, can hold that off for hours. While Geraldine is running, Auto switches on \
                    time, give or take a minute.
                    """)
            }
        }
    }
}

/// One click sets the whole Mac. Shared by the Appearance page and the popover tile.
struct AppearanceSwitch: View {
    @EnvironmentObject private var appearance: SystemAppearanceController
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 2) {
            ForEach(SystemAppearanceMode.allCases) { mode in
                let selected = appearance.mode == mode
                Button { appearance.select(mode) } label: {
                    VStack(spacing: 6) {
                        Image(systemName: mode.icon).font(.system(size: 18, weight: .semibold)).frame(height: 22)
                        Text(mode.title).font(.caption2.weight(.semibold)).lineLimit(1)
                    }
                    .foregroundStyle(selected ? mode.tint : .secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .buttonStyle(.geraldineSelection(mode.tint, isSelected: selected, cornerRadius: Theme.Radius.badge,
                                                 showsSelectionRail: false))
                .help(mode.summary)
                .accessibilityLabel(mode.title)
                .accessibilityHint(mode.summary)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(3)
        .background(Color.primary.opacity(0.045),
                    in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
        .disabled(appearance.mode == nil)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Mac Appearance")
        // Control Center and System Settings can change it while this is on screen.
        .onChange(of: colorScheme) { appearance.refresh() }
    }
}
