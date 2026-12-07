import SwiftUI

struct LargeFilesView: View {
    @StateObject private var vm = LargeFilesViewModel()
    private static let stops = [50.0, 100.0, 500.0, 1_000.0]

    var body: some View {
        ScanCleanupFlow(
            model: vm, module: .largeFiles,
            scanningLabel: "Scanning \(vm.root.lastPathComponent)",
            scanningIcon: Module.largeFiles.systemImage,
            emptyIcon: "doc.text.magnifyingglass",
            emptyTitle: "No Matching Files Found",
            emptyMessage: vm.emptyMessage,
            rescanTitle: "New Scan", emptyActionTitle: "New Scan",
            rescanStartsScan: false, startScan: vm.scan
        ) {
            CenteredWorkflowState(
                state: .idle, tint: Module.largeFiles.tint, icon: Module.largeFiles.systemImage,
                markSize: 96, spacing: 18,
                title: "Find Your Biggest Files", titleFont: .rounded(20, .semibold),
                message: "Geraldine lists files over a size you choose, plus anything you haven't touched in a year — so nothing gets deleted by surprise.",
                messageFont: .callout, messageMaxWidth: 440
            ) {
                SectionCard(tier: .tinted(Module.largeFiles.tint), padding: 16, cornerRadius: Theme.Radius.card, spacing: 14) {
                    HStack(spacing: 10) {
                        ModuleGlyph(systemImage: "folder.fill", tint: Module.largeFiles.tint, size: 38)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Included Folder").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                            Text(vm.root.path).lineLimit(1).truncationMode(.middle).font(.callout.weight(.medium))
                        }
                        Spacer()
                        Button("Choose Folder") { vm.chooseFolder() }.buttonStyle(.soft(Module.largeFiles.tint))
                    }

                    Divider()

                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("Minimum Size").font(.callout.weight(.medium))
                            Spacer()
                            Text(vm.thresholdLabel).font(.caption.weight(.semibold).monospacedDigit())
                                .foregroundStyle(Module.largeFiles.tint)
                        }
                        Picker("", selection: $vm.minSizeMB) {
                            Text("50 MB").tag(50.0)
                            Text("100 MB").tag(100.0)
                            Text("500 MB").tag(500.0)
                            Text("1 GB").tag(1000.0)
                        }
                        .labelsHidden().pickerStyle(.segmented)

                        HStack(spacing: 5) {
                            ForEach(Self.stops, id: \.self) { stop in
                                Capsule().fill(stop <= vm.minSizeMB ? Module.largeFiles.tint : Theme.surfaceMuted)
                                    .frame(height: 4)
                            }
                        }
                        .accessibilityHidden(true)

                        Text("Files at or above the threshold are shown with older files over 5 MB. Nothing is pre-selected or removed until you review it.")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: 460)

                PrimaryButton(title: "Scan", icon: "magnifyingglass", action: vm.scan).padding(.top, 4)
            }
        } reviewAccessory: { EmptyView() }
    }
}
