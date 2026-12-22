import SwiftUI
import YapCore

/// Who owes what on a photographed receipt, by what was said while it was taken. Worked out on
/// this iPhone each time it is shown, and kept nowhere: not with the photo, and never in Photos.
struct YapReceiptSplitView: View {
    let receipt: YapReceipt

    @EnvironmentObject private var model: YapAppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                switch decision {
                case .refused(let reason):
                    ContentUnavailableView(
                        "No Split", systemImage: reason == .locked ? "lock.fill" : "receipt", description: Text(reason.message)
                    )
                    .accessibilityIdentifier("receipt_split_refused")
                case .split(let split):
                    content(split)
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Split Receipt")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .onChange(of: model.settings.privacyLockEnabled) { _, locked in
            if locked { dismiss() }
        }
        .accessibilityIdentifier("receipt_split_view")
    }

    private var decision: YapReceiptSplitDecision {
        YapReceiptSpokenSplitEngine().split(receipt, turns: model.turns, gate: model.pureYapGate)
    }

    @ViewBuilder
    private func content(_ split: YapReceiptSpokenSplit) -> some View {
        Section {
            ForEach(split.shares, id: \.participant) { share in
                VStack(alignment: .leading, spacing: 2) {
                    LabeledContent(share.participant, value: split.amount(share.amountMinor))
                    if !share.items.isEmpty {
                        Text(share.items.joined(separator: ", ")).font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
            LabeledContent("Total", value: split.amount(split.totalMinor)).fontWeight(.semibold)
        } header: {
            Text(split.merchant ?? "Receipt")
        }
        if split.needsConfirmation {
            Section("Check This First") {
                ForEach(YapReceiptSplitAssumption.allCases.filter(split.assumptions.contains), id: \.self) {
                    Text($0.message).font(.callout)
                }
            }
        }
        Section {
            ShareLink(item: split.shareText) {
                YapRowLabel("Share Split", systemImage: "square.and.arrow.up")
            }
        }
    }
}
