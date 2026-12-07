import SwiftUI

struct PrivacyView: View {
    @StateObject private var vm = PrivacyViewModel()

    var body: some View {
        ScanCleanupFlow(
            model: vm, module: .privacy,
            scanningLabel: "Checking Your Browsers",
            scanningIcon: Module.privacy.systemImage,
            emptyIcon: "checkmark.shield.fill",
            emptyTitle: "No Browser Cleanup Found",
            emptyMessage: vm.emptyMessage,
            actionTitle: "Clean Selected",
            confirmation: ScanCleanupConfirmation(
                title: "Clean cookies and browsing history?",
                confirmTitle: "Delete Cookies and History",
                message: "This removes selected cookie and history databases. You may be signed out of websites and browser history may not be recoverable.",
                cancelledNotice: "Cleanup cancelled · Browser data was not changed.",
                isRequired: { [vm] in vm.selectedIncludesCookiesOrHistory }
            ),
            startScan: vm.scan,
            accessoryOnTop: true
        ) {
            CenteredWorkflowState(
                state: .idle, tint: Module.privacy.tint, icon: "hand.raised.fill",
                markSize: 96, spacing: 18,
                title: "Review Browser Traces", titleFont: .rounded(20, .semibold),
                message: "Caches are selected by default. Cookies and history stay off until you explicitly choose them, so Geraldine never signs you out by surprise.",
                messageFont: .callout, messageMaxWidth: 460
            ) {
                HStack(spacing: 10) {
                    ForEach(BrowserIdentity.allCases) { browser in
                        if let url = browser.applicationURL {
                            FileIconPlate(url: url, size: 38).help(browser.rawValue)
                        }
                    }
                }
                .frame(minHeight: 38)
                PrimaryButton(title: "Scan Browsers", icon: "magnifyingglass", action: vm.scan)
            }
        } reviewAccessory: {
            PrivacySelectionSummary(isSensitive: vm.selectedIncludesCookiesOrHistory)
                .padding(.horizontal, 16).padding(.bottom, 8)
        }
    }
}

private struct PrivacySelectionSummary: View {
    let isSensitive: Bool

    var body: some View {
        let tint = isSensitive ? Theme.warn : Module.privacy.tint
        HStack(spacing: 10) {
            ContextualSymbol(inactive: "shippingbox.fill", active: "exclamationmark.shield.fill",
                             isActive: isSensitive, tint: tint, size: 17)
            VStack(alignment: .leading, spacing: 2) {
                Text(isSensitive ? "Sensitive Browser Data Selected" : "Cache-Only Cleanup")
                    .font(.caption.weight(.semibold))
                Text(isSensitive
                     ? "Cookies or history can sign you out or erase local records. Geraldine will confirm before cleaning."
                     : "Only disposable browser caches are selected. Cookies and history remain untouched.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
        }
        .padding(12)
        .background(tint.opacity(0.09), in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
        .geraldineAnimation(.standard, value: isSensitive)
    }
}
