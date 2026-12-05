#if os(iOS)
import SwiftUI
import StrandDesign

/// The upgrades the Coach noted (`CoachImprovement`): what looks wrong and what would fix it, newest first, to
/// read, drop or share with whoever builds Yoop. Nothing leaves the phone unless the wearer shares it.
struct WhoopImprovementsView: View {
    @ObservedObject private var store = CoachImprovementStore.shared
    @Environment(\.dismiss) private var dismiss

    private var exportText: String {
        CoachImprovement.export(
            store.items, version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: NoopMetrics.space4) {
                    Text("These notes stay on this phone until you share them.")
                        .font(WhoopStyle.caption)
                        .foregroundStyle(StrandPalette.textTertiary)
                    if store.items.isEmpty {
                        Text("Nothing yet. Tell your Coach what looks wrong, or ask what Yoop should improve.")
                            .font(WhoopStyle.body)
                            .foregroundStyle(StrandPalette.textTertiary)
                    }
                    ForEach(store.items) { note in
                        card(note)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(NoopMetrics.space4)
            }
            .background(WhoopStyle.sheetFill.ignoresSafeArea())
            .navigationTitle(Text("App suggestions"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                if !store.items.isEmpty {
                    ToolbarItem(placement: .primaryAction) {
                        ShareLink(item: exportText) {
                            Label("Share all", systemImage: "square.and.arrow.up")
                        }
                    }
                }
            }
        }
    }

    private func card(_ note: CoachImprovement) -> some View {
        VStack(alignment: .leading, spacing: NoopMetrics.space2) {
            HStack {
                Text(note.category == .accuracy ? LocalizedStringKey("Accuracy") : LocalizedStringKey("Experience"))
                    .textCase(.uppercase)
                    .font(WhoopStyle.smallLabel)
                    .foregroundStyle(StrandPalette.textTertiary)
                Spacer()
                Text(note.date.formatted(.dateTime.day().month(.abbreviated)))
                    .font(WhoopStyle.caption)
                    .foregroundStyle(StrandPalette.textTertiary)
                Button { store.remove(note.id) } label: {
                    Image(systemName: "trash")
                        .font(WhoopStyle.caption)
                        .foregroundStyle(StrandPalette.textTertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Delete"))
            }
            Text(verbatim: note.title)
                .font(WhoopStyle.body)
                .foregroundStyle(StrandPalette.textPrimary)
            Text(verbatim: note.detail)
                .font(WhoopStyle.caption)
                .foregroundStyle(StrandPalette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(WhoopStyle.compactPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .whoopCard()
    }
}
#endif
