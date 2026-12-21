import SwiftUI

struct LylaCommandSheet: View {
    @ObservedObject var store: AppStore
    @ObservedObject private var ambient: AmbientStatusModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @State private var session: Session
    @State private var delete: EventHook?
    @FocusState private var focus: Field?
    private enum Field { case phrase, target, test }

    struct Editor {
        let prior: EventHook?
        let id: String
        var draft: LylaTrigger

        init(_ hook: EventHook? = nil, template: LylaTrigger = LylaTrigger()) {
            prior = hook
            id = hook?.id ?? UUID().uuidString.lowercased()
            draft = hook?.lyla ?? template
        }
    }

    /// Keep a concrete draft for the lifetime of the fields. SwiftUI can read
    /// bindings again while removing the editor after Save or Cancel.
    @Observable final class Session {
        var editor: Editor
        var editing: Bool
        var test = ""
        var error: String?
        private(set) var saving = false
        private let commands: HookStore

        init(editor: Editor? = nil, commands: HookStore = .lylaCommands) {
            self.editor = editor ?? Editor()
            editing = editor != nil
            self.commands = commands
        }

        func edit(_ item: Editor) {
            editor = item
            test = ""
            error = nil
            editing = true
        }

        func cancel() {
            editing = false
            test = ""
            error = nil
        }

        @MainActor func save(reload: (() -> Void)?) {
            let item = editor
            if item.draft.action == .app,
               NSWorkspace.shared.fullPath(forApplication: item.draft.value) == nil {
                error = "App not found. Enter the full name shown in Applications, including any edition in parentheses."
                return
            }
            write(reload: reload) { commands in
                if let speaker = item.draft.speaker,
                   speaker.resolve(in: LylaSpeaker.available(in: SpeakerVoiceprintStore.load())) == nil {
                    throw HookStoreError(message: "This Voice ID is unavailable. Choose a speaker again.")
                }
                try commands.saveLyla(item.draft, id: item.id, replacing: item.prior, approve: true)
            }
        }

        @MainActor func change(_ expected: EventHook, enabled: Bool?, reload: (() -> Void)?) {
            write(reload: reload) { commands in
                try commands.mutate { doc in
                    guard let i = doc.hooks.firstIndex(of: expected) else {
                        throw HookStoreError(message: "The command changed. Try again.")
                    }
                    if let enabled {
                        doc.hooks[i].enabled = enabled
                        if enabled { doc.hooks[i].autoDisabledReason = nil }
                    } else { doc.hooks.remove(at: i) }
                }
            }
        }

        @MainActor private func write(reload: (() -> Void)?, _ update: @escaping @Sendable (HookStore) throws -> Void) {
            guard !saving else { return }
            error = nil
            saving = true
            Task {
                do {
                    try await Task.detached { [commands] in try update(commands) }.value
                    cancel()
                } catch { self.error = error.localizedDescription }
                saving = false
                reload?()
            }
        }
    }

    struct Example {
        let trigger: LylaTrigger
        let symbol: String
        let description: String

        func hasSameAction(as other: LylaTrigger) -> Bool {
            trigger.action == other.action && trigger.value == other.value
        }
    }

    static let examples = [
        Example(trigger: LylaTrigger(phrase: "Open my calendar", action: .app, value: "Calendar"),
                symbol: "calendar", description: "Opens Calendar"),
        Example(trigger: LylaTrigger(phrase: "What is this", action: .narrateScreen),
                symbol: "macwindow.and.cursorarrow", description: "Reads the latest reply or visible text aloud"),
        Example(trigger: LylaTrigger(phrase: "Check the weather", action: .url, value: "https://weather.com"),
                symbol: "cloud.sun.fill", description: "Opens weather.com in your browser"),
        Example(trigger: LylaTrigger(phrase: "Show my downloads", action: .shell, value: #"/usr/bin/open "$HOME/Downloads""#),
                symbol: "folder.fill", description: "Opens the Downloads folder in Finder")
    ]

    init(store: AppStore, session: Session = Session()) {
        self.store = store
        self.ambient = store.live.ambient
        _session = State(initialValue: session)
    }

    private var snapshot: HookEngineSnapshot { store.lylaCommands }
    private var invalid: Bool { snapshot.failedClosed || snapshot.invalidEntryCount > 0 }
    private var title: String {
        guard session.editing else { return "Custom commands" }
        guard let prior = session.editor.prior else { return "New command" }
        return snapshot.approvals[prior.id]?.isApproved == true ? "Edit command" : "Review command"
    }

    private var guidance: String? {
        if invalid { return snapshot.loadError ?? "Commands are paused because the command file has invalid entries." }
        if !snapshot.document.enabled || !store.config.hooksEnabled { return "Turn on Event Hooks in Settings → Agents to run commands." }
        if !store.config.ambientEnabled || !store.config.lylaEnabled {
            return "To use commands, enable Ambient recording and “Listen for voice commands” in Settings."
        }
        if !ambient.snapshot.isActivelyListening { return "Voice commands are paused while Ambient is off or paused." }
        if !store.activeAmbientMutedPeers.isEmpty { return "A nearby privacy mute is active." }
        if !store.state.modelReady { return "Waiting for the local speech model." }
        if !store.state.accessibility { return "Allow Accessibility for Yap in System Settings." }
        return nil
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "waveform").font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(Palette.accent).accessibilityHidden(true)
                Text(title).font(.system(size: 19, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                if !session.editing {
                    Button { session.edit(Editor()) } label: { Label("New Command", systemImage: "plus") }
                        .buttonStyle(MatteButtonStyle(prominent: true))
                        .keyboardShortcut("n")
                        .disabled(invalid)
                }
            }
            .padding(.horizontal, 22).padding(.top, 21).padding(.bottom, 16)

            if session.editing {
                editor
            } else {
                library
            }

            Divider()
            HStack(spacing: 10) {
                if let error = session.error {
                    Text(error).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                } else {
                    Label(session.editing && session.editor.draft.action == .shell
                          ? "Runs in /bin/sh as you. Review the full command."
                          : "Recordings can also match Voice ID.", systemImage: "person.wave.2")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                if session.editing {
                    Button("Cancel") { session.cancel() }
                        .buttonStyle(MatteButtonStyle()).keyboardShortcut(.cancelAction)
                    Button("Save & Approve") { session.save(reload: store.reloadLylaCommands) }
                        .buttonStyle(MatteButtonStyle(prominent: true))
                        .disabled(session.editor.draft.phrase.isEmpty || invalid ||
                                  (session.editor.draft.action != .narrateScreen && session.editor.draft.value.isEmpty))
                } else {
                    Button("Done") { dismiss() }.buttonStyle(MatteButtonStyle()).keyboardShortcut(.cancelAction)
                }
            }
            .padding(.horizontal, 22).padding(.vertical, 15)
        }
        .frame(width: 540)
        .disabled(session.saving)
        .interactiveDismissDisabled(session.saving)
        .background(Palette.paper(scheme))
        .tint(Palette.accent)
        .confirmationDialog("Remove this voice command?", isPresented: Binding(
            get: { delete != nil }, set: { if !$0 { delete = nil } }
        ), presenting: delete) { item in
            Button("Remove Command", role: .destructive) {
                session.change(item, enabled: nil, reload: store.reloadLylaCommands)
            }
        }
        .onAppear { store.reloadLylaCommands?() }
    }

    private var library: some View {
        let profiles = LylaSpeaker.available(in: store.speakerProfiles)
        let hooks = snapshot.pendingHooks + snapshot.approvedHooks
        let examples = Self.examples.filter { example in
            !hooks.contains { hook in
                guard let existing = hook.lyla else { return false }
                return example.hasSameAction(as: existing)
                    || LylaMatcher.normalizedPhrase(existing.phrase) == LylaMatcher.normalizedPhrase(example.trigger.phrase)
            }
        }
        return VStack(alignment: .leading, spacing: 16) {
            if let guidance {
                Label(guidance, systemImage: invalid ? "exclamationmark.triangle" : "pause.circle")
                    .foregroundStyle(invalid ? Color.red : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let last = store.lylaDiagnostics?.last {
                Label("Last check · " + last.rawValue, systemImage: "waveform")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !hooks.isEmpty {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(hooks) { hook in
                            if let trigger = hook.lyla {
                                if hook.id != hooks.first?.id { Divider().padding(.leading, 50) }
                                row(hook, trigger, profiles: profiles)
                            }
                        }
                    }
                }
                .frame(height: min(330, CGFloat(hooks.count) * 67))
                .scrollBounceBehavior(.basedOnSize)
                .background(Surface.card(scheme), in: RoundedRectangle(cornerRadius: 13))
            }
            if !invalid, hooks.count < 3, !examples.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text(hooks.isEmpty ? "Start with an example" : "More ideas")
                        .font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary)
                    VStack(spacing: 0) {
                        ForEach(examples.prefix(3 - hooks.count), id: \.trigger.phrase) { example in
                            if example.trigger != examples.first?.trigger { Divider().padding(.leading, 58) }
                            Button { session.edit(Editor(template: example.trigger)) } label: {
                                HStack(spacing: 12) {
                                    actionIcon(example.trigger)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text("“\(example.trigger.phrase)”").font(.system(size: 14, weight: .medium))
                                        Text(example.description).font(.callout).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right").font(.callout.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 9).frame(height: 52).contentShape(Rectangle())
                            }
                            .buttonStyle(QuietButtonStyle())
                            .accessibilityHint("Opens a draft for review. Nothing runs.")
                        }
                    }
                    .padding(4)
                    .background(Surface.card(scheme), in: RoundedRectangle(cornerRadius: 13))
                }
            }
            if !invalid {
                Text(hooks.isEmpty ? "Edit and approve a phrase, then say it on its own. No wake words needed."
                     : "Say the full phrase. You can require “Hey Lyla” for individual commands.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 22).padding(.bottom, 19)
    }

    private func actionIcon(_ trigger: LylaTrigger) -> some View {
        let fallback: String
        let color: Color
        switch trigger.action {
        case .app: (fallback, color) = ("macwindow", .orange)
        case .url: (fallback, color) = ("globe", .blue)
        case .shortcut: (fallback, color) = ("square.stack.3d.up.fill", .purple)
        case .narrateScreen: (fallback, color) = ("macwindow.and.cursorarrow", .indigo)
        case .speak: (fallback, color) = ("speaker.wave.2.fill", .pink)
        case .shell: (fallback, color) = ("terminal.fill", .teal)
        }
        let symbol = Self.examples.first { $0.hasSameAction(as: trigger) }?.symbol ?? fallback
        return Image(systemName: symbol).font(.system(size: 16, weight: .semibold))
            .foregroundStyle(color).brightness(scheme == .dark ? 0.12 : -0.21)
            .frame(width: 33, height: 33)
            .background(color.opacity(0.14), in: RoundedRectangle(cornerRadius: 9))
            .accessibilityHidden(true)
    }

    private func row(_ hook: EventHook, _ trigger: LylaTrigger, profiles: [LylaSpeaker.Profile]) -> some View {
        let who = trigger.speaker.map { speaker in
            guard let profile = speaker.resolve(in: profiles) else { return "Voice ID unavailable" }
            return profile.isSelfProfile ? "Only me" : profile.name
        } ?? "Anyone"
        let approved = snapshot.approvals[hook.id]?.isApproved == true
        let recent = snapshot.recentRuns.first { $0.hookId == hook.id }
        let mode = trigger.mode == .exact ? "Exact" : String(format: "Semantic ≥ %.2f", trigger.threshold)
        let action = trigger.action == .shell || trigger.action.isNarration ? trigger.action.label : trigger.value
        return HStack(spacing: 11) {
            actionIcon(trigger)
            VStack(alignment: .leading, spacing: 3) {
                Text((trigger.requiresWake ? "Hey Lyla, " : "") + trigger.phrase).font(.body.weight(.medium))
                Text(action + " · " + mode + " · " + who).font(.callout).foregroundStyle(.secondary).truncationMode(.middle)
                if let reason = hook.autoDisabledReason {
                    Text(reason).foregroundStyle(.orange).font(.caption).help(reason)
                } else if let recent, approved, !trigger.action.isNarration {
                    Text("Last run · " + recent.status.label).font(.caption).foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
            Spacer(minLength: 0)
            Button(approved ? "Edit" : "Review") { session.edit(Editor(hook)) }
                .buttonStyle(MatteButtonStyle(prominent: !approved))
            if approved {
                Toggle("Enable \(trigger.phrase)", isOn: Binding(
                    get: { hook.enabled && hook.autoDisabledReason == nil },
                    set: { session.change(hook, enabled: $0, reload: store.reloadLylaCommands) }
                )).labelsHidden().toggleStyle(.switch).controlSize(.small)
            }
            Button { delete = hook } label: { Image(systemName: "trash").frame(width: 16, height: 18) }
                .buttonStyle(QuietButtonStyle()).foregroundStyle(.secondary)
                .accessibilityLabel("Remove \(trigger.phrase)")
        }
        .frame(height: 66).padding(.leading, 14).padding(.trailing, 9)
    }

    private func speakerPicker(_ selection: Binding<LylaSpeaker?>) -> some View {
        let profiles = LylaSpeaker.available(in: store.speakerProfiles)
        let missing = selection.wrappedValue.map { $0.resolve(in: profiles) == nil } ?? false
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Who can trigger").font(.body.weight(.semibold)).foregroundStyle(.primary)
                Spacer()
                Picker("Who can trigger", selection: selection) {
                    Text("Anyone").tag(LylaSpeaker?.none)
                    if missing, let speaker = selection.wrappedValue {
                        Text("Voice ID unavailable").tag(Optional(speaker))
                    }
                    if #available(macOS 15, *) {
                        ForEach(profiles.sorted { $0.isSelfProfile && !$1.isSelfProfile }) { profile in
                            Text(profile.isSelfProfile ? "Only me" : "Only " + profile.name)
                                .tag(Optional(LylaSpeaker(profile)))
                        }
                    }
                }.labelsHidden().frame(maxWidth: 240, alignment: .trailing)
            }
            if #unavailable(macOS 15) {
                Text("Voice ID for commands requires macOS 15 or later.")
            } else if missing {
                Text("This command is blocked. Choose an available Voice ID.").foregroundStyle(.orange)
            } else if selection.wrappedValue != nil {
                Text("Short phrases are harder to verify. Try three or more words.")
            } else if !profiles.contains(where: { $0.isSelfProfile }) {
                Text("Set up Your Voice ID in Speaker Profiles to use Only me.")
            } else {
                Text("Anyone nearby can say this command.")
            }
        }.foregroundStyle(.secondary).font(.callout)
    }

    private var editor: some View {
        let draft = $session.editor.draft
        let trigger = draft.wrappedValue
        return ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("When I say").fontWeight(.semibold)
                        Spacer()
                        Toggle("Require “Hey Lyla” first", isOn: draft.requiresWake)
                            .toggleStyle(.switch).controlSize(.small)
                    }
                    HStack(spacing: 5) {
                        if trigger.requiresWake { Text("Hey Lyla,").foregroundStyle(.secondary) }
                        TextField("Phrase", text: draft.phrase, prompt: Text("Open my calendar"))
                            .focused($focus, equals: .phrase)
                    }
                    .font(.system(size: 16, weight: .medium))
                    .commandField(scheme, focused: focus == .phrase)
                }
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Run this action").fontWeight(.semibold)
                        Spacer()
                        Picker("Action", selection: Binding(get: { trigger.action }, set: { action in
                            guard action != trigger.action else { return }
                            draft.action.wrappedValue = action
                            draft.value.wrappedValue = ""
                            focus = action == .narrateScreen ? nil : .target
                        })) {
                            ForEach(LylaTrigger.Action.allCases, id: \.self) { Text($0.label).tag($0) }
                        }.labelsHidden().fixedSize()
                    }
                    if trigger.action == .narrateScreen {
                        Label(store.config.screenContext
                              ? "Reads the latest reply or visible text in the focused window aloud."
                              : "To read the focused window aloud, turn on “Use what’s on screen” in Dictation.",
                              systemImage: store.config.screenContext ? "speaker.wave.2" : "exclamationmark.triangle")
                            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    } else {
                        TextField(trigger.action == .speak ? "Text to read aloud" : "Target",
                                  text: draft.value, prompt: Text(trigger.action.placeholder), axis: .vertical)
                            .font(trigger.action == .shell ? .body.monospaced() : .body)
                            .lineLimit(1...).fixedSize(horizontal: false, vertical: true)
                            .focused($focus, equals: .target)
                            .commandField(scheme, focused: focus == .target)
                    }
                }
                VStack(alignment: .leading, spacing: 7) {
                    HStack {
                        Text("Match").fontWeight(.semibold)
                        Spacer()
                        Picker("Match", selection: draft.mode) {
                            Text("Exact").tag(LylaTrigger.Mode.exact)
                            Text("Semantic").tag(LylaTrigger.Mode.semantic)
                        }.labelsHidden().pickerStyle(.segmented).frame(width: 188)
                    }
                    if trigger.mode == .semantic {
                        HStack {
                            Text("English paraphrases. Higher is stricter.")
                                .foregroundStyle(.secondary).font(.callout)
                            Spacer()
                            Text("Minimum score").font(.callout)
                            Picker("Minimum score", selection: draft.threshold) {
                                ForEach(90...100, id: \.self) { n in
                                    Text(String(format: "%.2f", Double(n) / 100)).tag(Double(n) / 100)
                                }
                            }.labelsHidden().fixedSize().help("Minimum score. 1.00 requires an exact match.")
                        }
                    } else {
                        Text(trigger.action == .app
                             ? "Matches the whole phrase. App names like T3 also match “T three”."
                             : "Matches the entire phrase, ignoring capitalization and final punctuation.")
                            .foregroundStyle(.secondary).font(.callout)
                    }
                }
                speakerPicker(draft.speaker)
                Divider()
                HStack(spacing: 8) {
                    Image(systemName: "text.bubble").foregroundStyle(.secondary)
                    TextField("Test without running", text: $session.test,
                              prompt: Text(trigger.requiresWake ? "Test with “Hey Lyla, …”" : "Test a phrase without running it"))
                        .focused($focus, equals: .test)
                    if !session.test.isEmpty {
                        Button { session.test = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Clear test")
                    }
                }.commandField(scheme, focused: focus == .test)
                if !session.test.isEmpty {
                    Text(preview(session.editor)).font(.callout).fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 22).padding(.bottom, 16)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(height: trigger.mode == .semantic ? 400 : 390)
        .onAppear { focus = trigger.phrase.isEmpty ? .phrase : nil }
    }

    private func preview(_ item: Editor) -> String {
        do {
            let proposed = try item.draft.hook(id: item.id)
            let others = snapshot.activeLylaCommands.filter { $0.id != item.id }
            let rules = LylaTrigger.rules(others + [proposed])
            guard let match = LylaMatcher.match(session.test, rules: rules) else { return "No unique match" }
            guard match.id == item.id else { return "Matches a different command" }
            return String(format: "Phrase matches · %.2f", match.score) +
                (item.draft.speaker == nil ? "" : " · Voice ID wasn’t tested")
        } catch { return error.localizedDescription }
    }
}

private extension View {
    func commandField(_ scheme: ColorScheme, focused: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        return self.textFieldStyle(.plain).labelsHidden().padding(.horizontal, 12).padding(.vertical, 10)
            .background(Surface.card(scheme), in: shape)
            .overlay(shape.strokeBorder(focused ? Palette.accent : Surface.hairline(scheme), lineWidth: focused ? 1.5 : 0.75))
    }
}
