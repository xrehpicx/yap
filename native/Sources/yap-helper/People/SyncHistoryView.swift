import AppKit
import SwiftUI

/// Sync History: who changed what on this Mac, when, and the way to keep it or take it back.
struct SyncHistorySheet: View {
    @ObservedObject var model: SyncHistoryModel
    @ObservedObject private var gate: PeoplePrivacyGate
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @State private var openId: String?
    @State private var picked = Set<String>()
    @State private var copied = false

    init(model: SyncHistoryModel) {
        self.model = model
        gate = model.gate
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                if open != nil {
                    Button { openId = nil } label: { Label("All", systemImage: "chevron.left").font(.system(size: 11.5, weight: .medium)) }
                        .buttonStyle(QuietButtonStyle())
                }
                Text("Sync History").font(.system(size: 14, weight: .semibold))
                if model.isWorking { ProgressView().controlSize(.mini) }
                Spacer()
                Button("Done") { dismiss() }.buttonStyle(MatteButtonStyle()).keyboardShortcut(.cancelAction)
            }
            .padding(14)
            Rectangle().fill(Surface.faintHairline(scheme)).frame(height: 0.5)
            if gate.isShut {
                PeopleLockedView(gate: gate)
            } else if let open {
                detail(open)
            } else {
                list
            }
        }
        .frame(width: 560, height: 500)
        .background(Palette.paper(scheme))
        .onAppear { model.open() }
        .onDisappear { model.close() }
        .onChange(of: gate.isShut) { _, shut in
            if shut {
                openId = nil
                picked = []
            }
        }
        .confirmationDialog(
            "\(model.asking?.edited ?? 0) of these were edited since the sync",
            isPresented: Binding(get: { model.asking != nil }, set: { if !$0 { model.asking = nil } })
        ) {
            Button("Revert Them Too", role: .destructive) { model.answer(overwritingEdits: true) }
            if let asking = model.asking, asking.edited < asking.items.count {
                Button("Revert Only the Others") { model.answer(overwritingEdits: false) }
            }
        } message: {
            Text("Reverting puts back what was here before the sync, and your edits are lost.")
        }
    }

    private var open: SyncReceipt? { openId.flatMap { id in model.syncs.first { $0.syncId == id } } }

    @ViewBuilder private var list: some View {
        if model.syncs.isEmpty {
            VStack(spacing: 6) {
                Text(model.isUnreadable ? "Can’t open Sync History" : "Nothing yet").font(.system(size: 13, weight: .semibold))
                Text(model.problem ?? "When your iPhone or another Mac changes something here, it is listed here for 30 days, and can be taken back until then.")
                    .font(.system(size: 11.5)).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 330)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(model.syncs) { sync in
                        Button { pick(sync) } label: { row(sync) }.buttonStyle(.plain)
                        Rectangle().fill(Surface.faintHairline(scheme)).frame(height: 0.5).padding(.leading, 44)
                    }
                }
                .padding(.horizontal, 6)
            }
        }
    }

    private func pick(_ sync: SyncReceipt) {
        // An agent's view shows as ticks that are filled in already.
        let decided = sync.items.filter { $0.kind.isRevertible }
        picked = Set(decided.filter { $0.recommendation?.keep ?? ($0.status == .needsReview) }.map(\.id))
        openId = sync.syncId
    }

    private func row(_ sync: SyncReceipt) -> some View {
        HStack(spacing: 11) {
            Image(systemName: sync.peer.kind == .iPhone ? "iphone" : "laptopcomputer").font(.system(size: 15)).foregroundStyle(.secondary).frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(sync.peer.name).font(.system(size: 12.5, weight: .medium)).lineLimit(1)
                Text("\(sync.at.formatted(date: .abbreviated, time: .shortened)) · \(SyncHistoryFormat.counts(sync))")
                    .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 6)
            SyncStatusBadge(status: sync.status)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private func detail(_ sync: SyncReceipt) -> some View {
        let revertible = sync.items.filter(\.kind.isRevertible)
        let held = revertible.filter { $0.status == .needsReview }
        let chosen = revertible.filter { picked.contains($0.id) }
        return VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    row(sync).padding(.horizontal, -10)
                    if sync.trust == .otherPeer {
                        PeopleNote(symbol: "person.crop.circle.badge.questionmark", text: "From somebody else’s Mac. Changes to people and words wait here until you keep them.")
                    }
                    ForEach(SyncHistoryFormat.groups(sync), id: \.title) { group in
                        VStack(alignment: .leading, spacing: 6) {
                            Text("\(group.title) · \(group.items.count)").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                            if group.isListed {
                                ForEach(group.items) { item in itemRow(item) }
                            }
                        }
                    }
                    if let problem = model.problem { PeopleNote(symbol: "exclamationmark.circle", text: problem, tint: .orange) }
                    if !model.canRevert(sync), held.isEmpty { PeopleNote(symbol: "clock", text: "Older than 30 days: it can no longer be reverted.") }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Rectangle().fill(Surface.faintHairline(scheme)).frame(height: 0.5)
            HStack(spacing: 8) {
                Button {
                    guard let prompt = model.agentPrompt(for: sync) else { return }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(prompt, forType: .string)
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { copied = false }
                } label: { Label(copied ? "Copied" : "Review with Agent", systemImage: copied ? "checkmark" : "terminal") }
                    .help("Copies a prompt with commands and identifiers, never what is in the sync.")
                    .disabled(revertible.isEmpty)
                Spacer()
                Button("Revert") { model.revert(sync, items: chosen.filter { $0.status != .reverted }.map(\.id)) }
                    .disabled(!chosen.contains { $0.status == .needsReview || ($0.status == .added && model.canRevert(sync)) })
                Button("Keep Selected") { model.keep(sync, items: chosen.filter { $0.status != .added }.map(\.id)) }
                    .disabled(!chosen.contains { $0.status != .added })
                Button("Keep All") { model.keep(sync, items: held.map(\.id)) }
                    .buttonStyle(MatteButtonStyle(prominent: true))
                    .disabled(held.isEmpty)
            }
            .buttonStyle(MatteButtonStyle())
            .disabled(model.isWorking)
            .padding(12)
        }
    }

    private func itemRow(_ item: SyncLedgerItem) -> some View {
        Toggle(isOn: Binding(
            get: { picked.contains(item.id) },
            set: { if $0 { picked.insert(item.id) } else { picked.remove(item.id) } }
        )) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(SyncHistoryFormat.title(item)).font(.system(size: 12, weight: .medium)).lineLimit(1)
                    Text(SyncHistoryFormat.change(item)).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2)
                    if let view = item.recommendation {
                        Text("\(view.agent) would \(view.keep ? "keep" : "revert") this\(view.reason.map { ": \($0)" } ?? "")")
                            .font(.system(size: 11)).foregroundStyle(Palette.accent).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 6)
                SyncStatusBadge(status: item.status)
            }
        }
        .toggleStyle(.checkbox)
    }
}

struct SyncStatusBadge: View {
    let status: SyncLedgerItem.Status

    var body: some View {
        let (text, color): (String, Color) = switch status {
        case .added: ("Added", .green)
        case .needsReview: ("Needs review", .orange)
        case .reverted: ("Reverted", .secondary)
        }
        Text(text)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(color.opacity(0.13)))
            .onOneLine()
    }
}

/// How a receipt reads.
enum SyncHistoryFormat {
    struct Group: Equatable {
        var title: String
        var items: [SyncLedgerItem]
        /// Transcripts and moments are counted. What they say is in History and on the timeline.
        var isListed: Bool
    }

    /// An iPhone syncs after every dictation. Receipts of one device within half an hour, with
    /// nothing in them to decide about, are one line. Newest first, as they come.
    static func joined(_ syncs: [SyncReceipt]) -> [SyncReceipt] {
        var out: [SyncReceipt] = []
        for sync in syncs {
            if let last = out.last, last.peer == sync.peer, !last.items.isEmpty,
               !(last.items + sync.items).contains(where: \.kind.isRevertible), last.at.timeIntervalSince(sync.at) < 1800 {
                out[out.count - 1].items += sync.items
            } else {
                out.append(sync)
            }
        }
        return out
    }

    private static func isWord(_ kind: SyncLedgerItem.Kind) -> Bool {
        switch kind {
        case .vocabulary, .replacement, .snippet, .correction: return true
        case .person, .dictation, .moment: return false
        }
    }

    /// "12 transcripts · 2 people · 31 words · 4 moments".
    static func counts(_ sync: SyncReceipt) -> String {
        func count(_ matches: (SyncLedgerItem.Kind) -> Bool) -> Int { sync.items.filter { matches($0.kind) }.count }
        let parts = [
            (count { $0 == .dictation }, "transcript", "transcripts"), (count { $0 == .person }, "person", "people"),
            (count(isWord), "word", "words"), (count { $0 == .moment }, "moment", "moments"),
        ]
        return parts.filter { $0.0 > 0 }.map { "\($0.0) \($0.0 == 1 ? $0.1 : $0.2)" }.joined(separator: " · ")
    }

    static func groups(_ sync: SyncReceipt) -> [Group] {
        [
            Group(title: "People", items: sync.items.filter { $0.kind == .person }, isListed: true),
            Group(title: "Words", items: sync.items.filter { isWord($0.kind) }, isListed: true),
            Group(title: "Transcripts", items: sync.items.filter { $0.kind == .dictation }, isListed: false),
            Group(title: "Moments", items: sync.items.filter { $0.kind == .moment }, isListed: false),
        ].filter { !$0.items.isEmpty }
    }

    private static func correction(_ text: String?) -> LearnedEntry? {
        text.flatMap { try? JSONDecoder.learned.decode(LearnedEntry.self, from: Data($0.utf8)) }
    }

    static func title(_ item: SyncLedgerItem) -> String {
        guard let key = item.key else { return "No longer kept" }
        if item.kind == .correction, let entry = correction(item.proposed ?? item.before) { return "\(entry.heard) → \(entry.intended)" }
        return key
    }

    static func change(_ item: SyncLedgerItem) -> String {
        switch (item.kind, item.change) {
        case (_, _) where item.key == nil: return "Its details are kept for 30 days"
        case (.person, .add): return "New"
        case (.person, .update): return "Adds a clip to \(item.key ?? "this person")"
        case (.person, .remove): return "Removed"
        case (.replacement, _), (.snippet, _):
            if item.change == .add { return "Becomes “\(item.proposed ?? "")”" }
            if item.change == .remove { return "Removed. It was “\(item.before ?? "")”" }
            return "“\(item.before ?? "")” became “\(item.proposed ?? "")”"
        case (_, .add): return "New word"
        case (_, .update): return "Changed"
        case (_, .remove): return "Removed"
        }
    }
}
