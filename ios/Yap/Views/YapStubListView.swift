import SwiftUI
import YapCore

/// The short forms Yap knows: those the user wrote, those it learned from them, and the ones it came
/// with. Under Privacy Lock only the last are shown, and nothing can be changed.
struct YapStubListView: View {
    @EnvironmentObject private var model: YapAppModel
    @StateObject private var list = YapStubListModel(store: YapStubStore(store: .shared))

    private struct Draft: Identifiable {
        let id = UUID()
        /// What it was before. `nil` for a new one.
        var original: String?
        var short = ""
        var text = ""
    }

    @State private var draft: Draft?
    @State private var isConfirmingReset = false
    @State private var couldNotSave = false
    @Environment(\.scenePhase) private var scenePhase

    private var book: YapStubBook { list.book }
    /// Yap knows of its own lock before anything is read again.
    private var isLocked: Bool { model.settings.privacyLockEnabled || list.state == .locked }
    private var isLoaded: Bool {
        if case .open = list.state { return !isLocked }
        return false
    }

    var body: some View {
        List {
            if isLocked {
                Section {
                    // Until it has been saved once, or when the copies differ, nobody can tell.
                    Label(
                        model.settings.privacyLockEnabled
                            ? "Your stubs are put away while Privacy Lock is on."
                            : "Yap can’t confirm that Privacy Lock is off. Turn it on and off again in Settings → Privacy & Data to use your stubs.",
                        systemImage: "lock"
                    )
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("stubs_locked")
                }
            } else if isLoaded {
                ownSection
                learnedSection
            } else if list.state == .damaged {
                Section {
                    Text("Your stubs can’t be read.")
                    Button("Delete Them and Start Over", role: .destructive) {
                        couldNotSave = (try? list.clear()) == nil
                    }
                    .accessibilityIdentifier("stubs_start_over")
                }
            }
            builtInSection
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Your Stubs")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            Button("Add Stub", systemImage: "plus") { draft = Draft() }
                .disabled(isLocked || !isLoaded)
                .accessibilityIdentifier("stubs_add")
        }
        .onAppear(perform: load)
        .onChange(of: model.settings.privacyLockEnabled) { _, _ in load() }
        // Privacy Lock may have been turned on from somewhere else.
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { load() }
        }
        .onChange(of: isLocked) { _, isLocked in
            guard isLocked else { return }
            draft = nil
            isConfirmingReset = false
        }
        .sheet(item: $draft) { draft in
            YapStubEditor(isNew: draft.original == nil, short: draft.short, text: draft.text) { short, text in
                try save(short, text, replacing: draft.original)
            }
        }
        .alert("That Couldn’t Be Saved", isPresented: $couldNotSave) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Yap couldn’t write the change to this iPhone. Check that Privacy Lock is off and that there is storage free, then try again.")
        }
    }

    // MARK: - Sections

    private var ownSection: some View {
        Section {
            ForEach(book.own) { row($0) }
                .onDelete { places in remove(places.map { book.own[$0].short }) }
            Button("Add Stub") { draft = Draft() }
        } header: {
            Text("Written by You")
        } footer: {
            Text("Flick up on Space to write out what you typed short. Yours come before any other.")
        }
    }

    private var learnedSection: some View {
        Section {
            if book.learned.isEmpty {
                Text("Nothing yet").foregroundStyle(.secondary)
            }
            ForEach(book.learned) { row($0) }
                .onDelete { places in remove(places.map { book.learned[$0].short }) }
            Button("Reset Learned Stubs", role: .destructive) { isConfirmingReset = true }
                .disabled(book.learned.isEmpty)
                .accessibilityIdentifier("stubs_reset")
                .confirmationDialog("Reset Learned Stubs?", isPresented: $isConfirmingReset, titleVisibility: .visible) {
                    Button("Reset", role: .destructive) { change { $0.forgetLearned() } }
                } message: {
                    Text("Yap forgets the short forms it learned from you. Those you wrote stay.")
                }
        } header: {
            Text("Learned from You")
        } footer: {
            Text("Everyday words you write out and keep. Never names or numbers, and nothing from a private field or while Privacy Lock is on.")
        }
    }

    private var builtInSection: some View {
        Section("Built In") {
            ForEach(YapStubTable.all, id: \.short) { stub in
                LabeledContent(stub.short, value: stub.texts.joined(separator: ", "))
                    .accessibilityElement(children: .combine)
            }
        }
    }

    private func row(_ stub: YapStubBook.Stub) -> some View {
        Button { draft = Draft(original: stub.short, short: stub.short, text: stub.text) } label: {
            LabeledContent(stub.short, value: stub.text)
                .contentShape(Rectangle())
        }
        .foregroundStyle(.primary)
        .accessibilityHint("Edits it")
        .accessibilityIdentifier("stub_\(stub.short)")
    }

    // MARK: - Changes

    private func load() {
        if model.settings.privacyLockEnabled { list.lock() } else { list.refresh() }
    }

    private func save(_ short: String, _ text: String, replacing original: String?) throws {
        guard !isLocked else { throw YapDraftRejection.privacyLocked }
        try list.change { book in
            try book.set(short, to: text)
            if let original, original != short.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() { book.remove(original) }
        }
        YapHaptics.success()
    }

    private func remove(_ shorts: [String]) { change { book in shorts.forEach { book.remove($0) } } }

    private func change(_ change: (inout YapStubBook) -> Void) {
        do {
            guard !isLocked else { throw YapDraftRejection.privacyLocked }
            try list.change(change)
        } catch {
            couldNotSave = true
            load()
        }
    }
}

/// One stub, being written.
private struct YapStubEditor: View {
    let isNew: Bool
    @State var short: String
    @State var text: String
    let onSave: (String, String) throws -> Void

    @State private var problem: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Short, such as “tm”", text: $short)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("stub_short")
                    TextField("What it stands for", text: $text)
                        .accessibilityIdentifier("stub_text")
                } footer: {
                    if let problem { Text(problem).foregroundStyle(.red) }
                }
            }
            .navigationTitle(isNew ? "New Stub" : "Edit Stub")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save)
                        .disabled(short.isEmpty || text.isEmpty)
                        .accessibilityIdentifier("stub_save")
                }
            }
        }
        .presentationDetents([.medium])
    }

    private func save() {
        do {
            try onSave(short, text)
            dismiss()
        } catch let found as YapStubBook.Problem {
            switch found {
            case .shortForm: problem = "Use one to eight letters or digits, with no spaces."
            case .text: problem = "Write what it stands for, in one line."
            case .isAWord: problem = "That is a word already, and would be written out wherever you type it."
            case .full: problem = "There is room for \(YapStubBook.maximumOwn) of your own. Delete one first."
            }
        } catch {
            problem = "Yap couldn’t save it. Check that Privacy Lock is off and that there is storage free."
        }
    }
}
