import SwiftUI
import YapCore

/// Sync History: what a paired Mac changed on this iPhone, when, and the way to take it back.
struct YapSyncHistoryView: View {
    @ObservedObject var people: YapPeopleModel

    var body: some View {
        Group {
            if people.isLocked {
                YapPeopleLockedView()
            } else if people.syncs.isEmpty {
                ContentUnavailableView(
                    "Nothing Yet", systemImage: "arrow.triangle.2.circlepath",
                    description: Text(people.problem ?? "When a paired Mac changes something here, it is listed for 30 days and can be taken back.")
                )
            } else {
                List(people.syncs) { sync in
                    NavigationLink { YapSyncReceiptView(people: people, syncID: sync.id) } label: { YapSyncReceiptRow(sync: sync) }
                        .accessibilityIdentifier("sync_history_row")
                }
            }
        }
        .navigationTitle("Sync History")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { people.reloadSyncs() }
    }
}

private struct YapSyncReceiptRow: View {
    let sync: YapSyncReceipt

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: sync.deviceSymbol).font(.title3).foregroundStyle(.secondary).frame(width: 30).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(sync.deviceName).lineLimit(1)
                Text("\(sync.at.formatted(date: .abbreviated, time: .shortened))\n\(sync.countsLine)")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            YapSyncStatusTag(status: sync.status)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct YapSyncStatusTag: View {
    let status: YapSyncReceiptItem.Status

    var body: some View {
        switch status {
        case .added: YapEditorialTag(title: "Added", tint: .green)
        case .needsReview: YapEditorialTag(title: "Needs review", tint: .orange)
        case .reverted: YapEditorialTag(title: "Reverted")
        }
    }
}

private struct YapSyncReceiptView: View {
    @ObservedObject var people: YapPeopleModel
    let syncID: UUID
    @State private var picked: Set<String>?
    @State private var isConfirming = false

    private var sync: YapSyncReceipt? { people.syncs.first { $0.id == syncID } }

    var body: some View {
        Group {
            if people.isLocked {
                YapPeopleLockedView()
            } else if let sync {
                page(sync)
            } else {
                ContentUnavailableView("Not Kept Any More", systemImage: "clock")
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(
            "\(people.asking?.edited ?? 0) edited since the sync",
            isPresented: Binding(get: { people.asking != nil }, set: { if !$0 { people.asking = nil } }), titleVisibility: .visible
        ) {
            Button("Revert Anyway", role: .destructive) { people.revertEdited() }
            Button("Keep My Edits", role: .cancel) { people.asking = nil }
        } message: {
            Text("Reverting puts back what was here before the sync, and your edits are lost.")
        }
    }

    private func page(_ sync: YapSyncReceipt) -> some View {
        let held = sync.items.filter { $0.status == .needsReview }
        // What needs an answer is ticked to begin with.
        let chosen = picked ?? Set(held.map(\.id))
        let items = sync.items.filter { chosen.contains($0.id) }
        // These cannot be kept again afterwards, as a word can.
        let deleted = items.filter { $0.status == .added && ($0.kind == .transcript || $0.kind == .moment) }
        return List {
            Section { YapSyncReceiptRow(sync: sync) } footer: {
                if sync.trust == .otherPerson {
                    Text("From somebody else’s device. Changes to people and words wait here until you keep them.")
                } else if !people.canRevert(sync) {
                    Text("Older than 30 days: it can no longer be reverted.")
                }
            }
            if let problem = people.problem { Section { YapPeopleProblem(text: problem) } }
            ForEach(YapSyncReceiptItem.Kind.allCases, id: \.self) { kind in
                let group = sync.items.filter { $0.kind == kind }
                if !group.isEmpty {
                    Section(Self.title(kind)) {
                        ForEach(Array(group.enumerated()), id: \.element.id) { index, item in
                            row(item, name: item.title ?? "\(Self.singular(kind)) \(index + 1)", isPicked: chosen.contains(item.id)) {
                                picked = chosen.symmetricDifference([item.id])
                            }
                        }
                    }
                }
            }
            Section {
                if !held.isEmpty {
                    Button("Keep All") { people.keep(sync, items: Set(held.map(\.id))) }.accessibilityIdentifier("sync_keep_all")
                }
                Button("Keep Selected") { people.keep(sync, items: chosen) }
                    .disabled(!items.contains(where: \.canBeKept))
                Button("Revert Selected", role: .destructive) {
                    if deleted.isEmpty { people.revert(sync, items: chosen) } else { isConfirming = true }
                }
                .confirmationDialog(
                    "Delete \(YapEditorialFormat.count(deleted.count, "Item")) From This iPhone?", isPresented: $isConfirming, titleVisibility: .visible
                ) {
                    Button("Delete and Revert", role: .destructive) { people.revert(sync, items: chosen) }
                } message: {
                    Text("Transcripts and moments that are reverted are deleted here and can’t be brought back.")
                }
                    .disabled(!items.contains { $0.status != .reverted } || !(people.canRevert(sync) || !held.isEmpty))
                    .accessibilityIdentifier("sync_revert")
                Button(chosen.count == sync.items.count ? "Select None" : "Select All") {
                    picked = chosen.count == sync.items.count ? [] : Set(sync.items.map(\.id))
                }
                .accessibilityIdentifier("sync_select_all")
            } footer: {
                Text("Reverting deletes transcripts and moments from this iPhone, and puts words back as they were on both devices.")
            }
        }
    }

    private func row(_ item: YapSyncReceiptItem, name: String, isPicked: Bool, toggle: @escaping () -> Void) -> some View {
        Button(action: toggle) {
            HStack(spacing: 12) {
                Image(systemName: isPicked ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isPicked ? YapEditorialPalette.accent : Color.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).foregroundStyle(YapTheme.textPrimary).lineLimit(2)
                    Text(item.change == .add ? "New" : item.change == .update ? "Changed" : "Removed")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                if item.status != .added { YapSyncStatusTag(status: item.status) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isPicked ? .isSelected : [])
    }

    private static func title(_ kind: YapSyncReceiptItem.Kind) -> String {
        switch kind {
        case .transcript: return "Transcripts"
        case .person: return "People"
        case .word: return "Words"
        case .moment: return "Moments"
        }
    }

    private static func singular(_ kind: YapSyncReceiptItem.Kind) -> String {
        switch kind {
        case .transcript: return "Transcript"
        case .person: return "Person"
        case .word: return "Word"
        case .moment: return "Moment"
        }
    }
}
