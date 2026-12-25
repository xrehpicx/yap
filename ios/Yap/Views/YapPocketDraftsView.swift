import SwiftUI
import YapCore

/// The drafts in the Pocket: dictated while nobody listens, and dropped in from the keyboard later.
struct YapPocketDraftsView: View {
    @ObservedObject private var pocket = YapPocketService.shared
    @State private var editing: YapPocketDraft?
    @State private var isConfirmingEmpty = false

    var body: some View {
        List {
            if pocket.isLocked {
                Section {
                    if pocket.needsConfirmation {
                        ContentUnavailableView {
                            Label("Use Your Pocket?", systemImage: "tray")
                        } description: {
                            Text("Privacy Lock is off, so your drafts can be seen here and on your keyboard. Turn it on in Settings at any time to hide them.")
                        } actions: {
                            Button("Use Pocket") { pocket.confirmLockIsOff() }
                                .buttonStyle(YapPrimaryButtonStyle())
                                .accessibilityIdentifier("pocket_confirm")
                        }
                    } else {
                        ContentUnavailableView(
                            "Your Pocket Is Locked", systemImage: "lock",
                            description: Text("Turn off Privacy Lock in Settings to see and dictate drafts.")
                        )
                    }
                }
            } else {
                dictateSection
                if !pocket.drafts.isEmpty { draftsSection }
            }
            if pocket.count > 0 {
                Section {
                    Button("Empty Pocket", role: .destructive) { isConfirmingEmpty = true }
                        .accessibilityIdentifier("pocket_empty")
                }
            }
        }
        .modifier(YapPocketCover())
        .navigationTitle("Pocket")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { pocket.pageIsUp(true) }
        .onDisappear { pocket.pageIsUp(false) }
        .onChange(of: pocket.isLocked) { _, isLocked in if isLocked { editing = nil } }
        .sheet(item: $editing) { YapPocketDraftEditor(draft: $0) }
        .confirmationDialog("Empty Your Pocket?", isPresented: $isConfirmingEmpty, titleVisibility: .visible) {
            Button("Empty Pocket", role: .destructive) { pocket.empty() }
        } message: {
            Text("Every draft in it is deleted. This can’t be undone.")
        }
    }

    // MARK: Dictating

    private var dictateSection: some View {
        Section {
            switch pocket.dictation {
            case .idle:
                Button {
                    pocket.dictate()
                } label: {
                    Label("Dictate a Draft", systemImage: "mic")
                }
                .accessibilityIdentifier("pocket_dictate")
            case .listening:
                VStack(spacing: 14) {
                    YapWaveformView(level: pocket.level, isActive: true, barCount: 17, maxBarHeight: 36)
                    Text(pocket.partial.isEmpty ? "Listening…" : pocket.partial)
                        .foregroundStyle(pocket.partial.isEmpty ? .secondary : .primary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                        .accessibilityIdentifier("pocket_live_text")
                    Button("Done") { pocket.finish() }
                        .buttonStyle(YapPrimaryButtonStyle())
                        .accessibilityIdentifier("pocket_done")
                    Button("Cancel") { pocket.cancel() }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("pocket_cancel")
                }
                .padding(.vertical, 8)
            case .saving:
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Putting it away…").foregroundStyle(.secondary)
                }
            }
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                if let problem = pocket.problem {
                    Text(problem)
                        .foregroundStyle(YapTheme.danger)
                        .accessibilityIdentifier("pocket_problem")
                }
                Text("Drafts stay on this iPhone, and are never copied or added to your history. In any app, type the first two letters of the name or topic, then tap it on the bar.")
            }
        }
    }

    // MARK: Drafts

    private var draftsSection: some View {
        Section("Drafts") {
            ForEach(pocket.drafts) { draft in
                Button { editing = draft } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(draft.label).font(.headline)
                            Spacer()
                            Text(draft.createdAt, format: .relative(presentation: .named))
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        Text(draft.text)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint("Edits the draft")
                .accessibilityIdentifier("pocket_draft")
                .swipeActions {
                    Button("Delete", role: .destructive) { pocket.remove(draft) }
                        .tint(.red)
                }
            }
        }
    }
}

/// Takes the page away while Yap is not the app being used: the app switcher keeps a picture of it.
///
/// By the app's own notifications and not the scene's phase, which a page that UIKit presents, as the
/// shortcut's is, is never told.
private struct YapPocketCover: ViewModifier {
    @State private var isCovered = false

    func body(content: Content) -> some View {
        content
            .opacity(isCovered ? 0 : 1)
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in isCovered = true }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in isCovered = false }
    }
}

/// The Pocket over the rest of Yap, for the shortcut.
struct YapPocketSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            YapPocketDraftsView()
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Close") { dismiss() }
                            .accessibilityIdentifier("pocket_close")
                    }
                }
        }
        .tint(YapTheme.control)
    }
}

/// One draft: what it is called, and what it says.
private struct YapPocketDraftEditor: View {
    let draft: YapPocketDraft
    @Environment(\.dismiss) private var dismiss
    @State private var label: String
    @State private var text: String

    init(draft: YapPocketDraft) {
        self.draft = draft
        _label = State(initialValue: draft.label)
        _text = State(initialValue: draft.text)
    }

    private var changed: YapPocketDraft? {
        YapPocketDraft(id: draft.id, text: text, label: label, createdAt: draft.createdAt)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name or Topic", text: $label)
                        .accessibilityIdentifier("pocket_edit_label")
                } footer: {
                    Text("This is all the keyboard shows of it.")
                }
                Section {
                    TextField("Draft", text: $text, axis: .vertical)
                        .lineLimit(5...14)
                        .accessibilityIdentifier("pocket_edit_text")
                }
            }
            .modifier(YapPocketCover())
            .navigationTitle("Draft")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        if let changed { YapPocketService.shared.save(changed) }
                        dismiss()
                    }
                    .disabled(changed == nil || changed == draft)
                    .accessibilityIdentifier("pocket_edit_save")
                }
            }
        }
    }
}
