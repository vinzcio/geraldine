import SwiftUI

struct KeepAwakeView: View {
    @EnvironmentObject private var keepAwake: KeepAwakeController

    private var tint: Color { Module.keepAwake.tint }

    var body: some View {
        ModulePage(module: .keepAwake, headerTint: keepAwake.isActive ? Theme.Chart.red : tint,
                   headerStyle: .utility, widthRole: .focused) {
            KeepAwakeWatchPanel()

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 320), spacing: Theme.Spacing.md)],
                      alignment: .leading, spacing: Theme.Spacing.md) {
                SectionCard(tier: .base, padding: 18, cornerRadius: Theme.Radius.card) {
                    SectionHeader("Power Policy", subtitle: "Fine-tune what stays awake during the session.")
                    Toggle(isOn: $keepAwake.allowDisplaySleep) { Label("Allow Display Sleep", systemImage: "display") }
                    Toggle(isOn: $keepAwake.deactivateOnBattery) { Label("Deactivate On Battery", systemImage: "battery.25") }
                    Toggle(isOn: $keepAwake.pauseWhenScreenLocked) { Label("Pause While Screen Is Locked", systemImage: "lock.display") }
                }
                .toggleStyle(.switch)

                SectionCard(tier: .tinted(tint), padding: 18, cornerRadius: Theme.Radius.card) {
                    SectionHeader("Automation", subtitle: "Use URL commands from Shortcuts, launchers, or scripts.")
                    VStack(alignment: .leading, spacing: 8) {
                        Label("geraldine:activate?minutes=10", systemImage: "link")
                            .font(.callout.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                        HStack(spacing: 8) {
                            ForEach(["activate", "deactivate", "toggle"], id: \.self) { command in
                                StatusPill(title: command, tint: tint, font: .caption.weight(.semibold), verticalPadding: 4)
                            }
                            Spacer()
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Keep Awake eye interaction

private struct KeepAwakeEyePressedKey: EnvironmentKey { static let defaultValue = false }

private extension EnvironmentValues {
    var keepAwakeEyePressed: Bool {
        get { self[KeepAwakeEyePressedKey.self] }
        set { self[KeepAwakeEyePressedKey.self] = newValue }
    }
}

/// Reads pressed state from `KeepAwakeEyeButtonStyle` so pupil and catchlight respond locally.
struct KeepAwakePokeableEye: View {
    @Environment(\.keepAwakeEyePressed) private var isPressed
    let isActive: Bool
    let size: CGFloat

    var body: some View { EyeView(isActive: isActive, size: size, isPressed: isPressed) }
}

struct KeepAwakeEyeButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        KeepAwakeEyeButtonBody(configuration: configuration)
    }
}

private struct KeepAwakeEyeButtonBody: View {
    let configuration: ButtonStyleConfiguration
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    var body: some View {
        configuration.label
            .environment(\.keepAwakeEyePressed, configuration.isPressed)
            .frame(minWidth: Theme.Layout.minimumHitArea, minHeight: Theme.Layout.minimumHitArea)
            .geraldineInteractiveChrome(
                in: Circle(), isPressed: configuration.isPressed, isHovered: $isHovered,
                defaultBorder: Theme.accent.opacity(isEnabled && isHovered ? 0.18 : 0),
                scaleOnPress: false, disabledOpacity: 0.45, animateFocus: true
            )
    }
}

extension ButtonStyle where Self == KeepAwakeEyeButtonStyle {
    static var keepAwakeEye: KeepAwakeEyeButtonStyle { KeepAwakeEyeButtonStyle() }
}
