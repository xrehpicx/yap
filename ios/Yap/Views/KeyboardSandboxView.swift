import Combine
import SwiftUI
import UIKit
import YapCore

/// The two ways to try the keyboard on this page.
enum KeyboardSandboxMode: String, CaseIterable, Identifiable {
    /// A real text field: iOS brings up whichever keyboard is chosen, Yap Keyboard's own
    /// extension included. What is tested is what other apps get.
    case live = "Live Keyboard"
    /// The keyboard drawn inside Yap, typing into a document held in memory. Works before
    /// the keyboard has been added, and shows either mode without changing a setting.
    case preview = "Preview"

    var id: String { rawValue }
}

/// The kinds of field the sandbox can pretend to be, one per keyboard layout.
enum KeyboardSandboxField: String, CaseIterable, Identifiable {
    case standard = "Default"
    case url = "URL"
    case email = "Email"
    case search = "Search"
    case numbers = "Numbers"
    case decimal = "Decimal"

    var id: String { rawValue }

    var keyboardType: YapKeyboardType {
        switch self {
        case .standard: return .default
        case .url: return .URL
        case .email: return .emailAddress
        case .search: return .webSearch
        case .numbers: return .numberPad
        case .decimal: return .decimalPad
        }
    }

    var keyboardKind: YapKeyboardKind {
        switch self {
        case .standard: return .default
        case .url: return .url
        case .email: return .emailAddress
        case .search: return .webSearch
        case .numbers: return .numberPad
        case .decimal: return .decimalPad
        }
    }

    /// What a field of this kind asks of the keyboard. An address, an email and a search
    /// start in lowercase, as they do in Safari and Mail; the others say nothing and get
    /// sentences.
    var autocapitalizationKind: YapAutocapitalizationKind? {
        switch self {
        case .url, .email, .search: return YapAutocapitalizationKind.none
        case .standard, .numbers, .decimal: return nil
        }
    }

    /// A search field keeps Search off until there is something to search for.
    var enablesReturnKeyAutomatically: Bool {
        self == .search
    }

    // MARK: Live Keyboard

    /// The fields the live writing pad can be: the ones that change which keys iOS asks a
    /// keyboard for. In the order they are offered.
    static let liveFields: [KeyboardSandboxField] = [.standard, .search, .email, .url, .numbers]

    /// What the real text view asks iOS for.
    var uiKeyboardType: UIKeyboardType {
        switch self {
        case .standard: return .default
        case .url: return .URL
        case .email: return .emailAddress
        case .search: return .webSearch
        case .numbers: return .numberPad
        case .decimal: return .decimalPad
        }
    }

    var uiReturnKeyType: UIReturnKeyType {
        switch self {
        case .search: return .search
        case .url: return .go
        case .standard, .email, .numbers, .decimal: return .default
        }
    }

    var uiAutocapitalization: UITextAutocapitalizationType {
        switch self {
        case .url, .email, .search: return .none
        case .standard, .numbers, .decimal: return .sentences
        }
    }
}

extension YapKeyboardAppearanceMode {
    /// The same choice, for a real text view.
    var uiKeyboardAppearance: UIKeyboardAppearance {
        switch self {
        case .light: return .light
        case .dark: return .dark
        default: return .default
        }
    }
}

/// The sandbox's text field: a document held in memory, with a cursor. The keyboard types
/// into it through the same bridge protocol it uses for a real app's field.
final class KeyboardSandboxDocument: YapTextInputBridge {
    let storage = YapInMemoryTextBridge(documentIdentifier: KeyboardSandboxField.standard.rawValue)
    /// Called before and after the keyboard changes the text or moves the cursor.
    var willChange: (() -> Void)?
    var didChange: (() -> Void)?

    var documentContextBeforeInput: String? { storage.documentContextBeforeInput }
    var documentContextAfterInput: String? { storage.documentContextAfterInput }
    var selectedText: String? { storage.selectedText }
    var hasText: Bool { storage.hasText }
    var documentIdentifier: String? { storage.documentIdentifier }

    func insertText(_ text: String) {
        willChange?()
        storage.insertText(text)
        didChange?()
    }

    func deleteBackward() {
        willChange?()
        storage.deleteBackward()
        didChange?()
    }

    func adjustTextPosition(byCharacterOffset offset: Int) {
        storage.adjustTextPosition(byCharacterOffset: offset)
        didChange?()
    }
}

/// Everything the keyboard sandbox keeps: its document, the typing session the real
/// keyboard uses, and which field and appearance it is trying out.
@MainActor
final class KeyboardSandboxModel: ObservableObject {
    @Published private(set) var textBefore = ""
    @Published private(set) var textAfter = ""
    @Published private(set) var canUndo = false
    @Published var note: String?
    /// The bar offers Copy and Insert Again for the dictation that was just inserted.
    @Published var showsResultActions = false
    @Published var isQwerty = false
    @Published var drawerOpen = false
    /// Live Keyboard or Preview.
    @Published var mode = KeyboardSandboxMode.preview
    /// What the live writing pad holds. A real text view owns the editing; this follows it.
    @Published var liveText = ""
    /// The live writing pad has the cursor, so a keyboard is up.
    @Published var isLiveFocused = false
    /// Which of the two keyboards the preview shows. It starts on the one chosen in
    /// Settings → Keyboard and changes nothing there.
    @Published var previewMode: YapKeyboardDeckMode {
        didSet {
            guard previewMode != oldValue else { return }
            let showsLetters = previewMode == .abc
            if session.isDeckActive != showsLetters {
                session.isDeckActive = showsLetters
            }
        }
    }
    /// The preview pretends the voice bridge is cold, to show what the keys look like
    /// before Yap has the microphone. Nothing is recorded while it is on.
    @Published var previewsColdBridge = false
    @Published var field = KeyboardSandboxField.standard {
        didSet {
            guard field != oldValue else { return }
            // A different field is a different document: the keyboard starts clean in it.
            document.storage.documentIdentifier = field.rawValue
            session.begin(field: fieldContext)
            // A field type is about the letter keys: the preview shows them.
            if mode == .preview {
                previewMode = .abc
            }
        }
    }
    @Published var appearance = YapKeyboardAppearanceMode.default {
        didSet {
            guard appearance != oldValue else { return }
            session.hostDidChange(field: fieldContext)
        }
    }

    let document = KeyboardSandboxDocument()
    let session: YapKeyboardTypingSession

    private var undoStack: [(text: String, cursor: Int)] = []
    private var snapshotTakenThisTurn = false
    private var sessionChanges: AnyCancellable?
    /// Settings → Keyboard as the session last took it.
    private var appliedPreferences: YapKeyboardPreferences

    /// - Parameter preferences: Settings → Keyboard as the shared store has it, the same
    ///   place the keyboard extension reads it from.
    init(preferences: YapKeyboardPreferences = YapSharedStore.shared.loadKeyboardPreferences()) {
        appliedPreferences = preferences
        previewMode = preferences.defaultDeckMode
        session = YapKeyboardTypingSession(
            bridge: document,
            settings: YapKeyboardRuntimeSettings(preferences: preferences),
            field: YapKeyboardFieldContext(showsGlobe: false),
            // The drawers keep what they keep where the extension's do, so a sticker added
            // here is in the keyboard everywhere.
            drawers: YapKeyboardDrawerModel(store: .shared),
            macDraft: YapContinueFromMacModel(store: .shared),
            // Shorthand, Burst, the Pocket and the Reply Pad only do anything while the store says
            // that Privacy Lock is off.
            sandboxStore: .shared
        )
        // Yap has the model. The keyboard has not.
        session.silent.composer = { await YapSilentComposeService.shared.compose($0, heard: $1) }
        document.willChange = { [weak self] in self?.pushUndoSnapshot() }
        document.didChange = { [weak self] in self?.refresh() }
        session.onLocalEdit = { [weak self] in
            guard let self, self.showsResultActions else { return }
            self.showsResultActions = false
        }
        // The panel's height and backdrop follow the session, so its changes redraw the page.
        sessionChanges = session.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        isQwerty = session.isDeckActive
    }

    /// The page is on screen: the keyboard starts on its field, as it does when it comes up.
    func appear() {
        session.begin(field: fieldContext)
    }

    /// The page is gone, and with it whatever a drawer or the bar was showing.
    func disappear() {
        session.drawers.close()
        session.silent.forget()
        session.macDraft.end()
    }

    /// Takes Settings → Keyboard as it is now: every switch reaches the keys under the
    /// user's fingers the moment it is flipped, as it does in the extension.
    func apply(_ preferences: YapKeyboardPreferences) {
        guard preferences != appliedPreferences else { return }
        let previous = appliedPreferences
        appliedPreferences = preferences
        session.apply(preferences, replacing: previous)
        // "Keyboard Mode" was changed in Settings: the preview follows it.
        let shown: YapKeyboardDeckMode = session.isDeckActive ? .abc : .voice
        if previewMode != shown {
            previewMode = shown
        }
    }

    /// The text on screen: the live pad's in Live Keyboard, the document's in Preview.
    var text: String {
        mode == .live ? liveText : textBefore + textAfter
    }

    var wordCount: Int {
        text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count
    }

    /// "1 word", "2 words".
    var wordCountLabel: String {
        let count = wordCount
        return count == 1 ? "1 word" : "\(count) words"
    }

    private var fieldContext: YapKeyboardFieldContext {
        YapKeyboardFieldContext(
            keyboardType: field.keyboardType,
            appearance: appearance,
            traits: YapTextFieldTraits(
                keyboardKind: field.keyboardKind,
                autocapitalizationKind: field.autocapitalizationKind,
                enablesReturnKeyAutomatically: field.enablesReturnKeyAutomatically
            ),
            showsGlobe: false,
            hasTraits: true
        )
    }

    /// Dark or light as the pretend field asks, or as the app is when it says nothing.
    func scheme(fallback: ColorScheme) -> ColorScheme {
        appearance.isDark(fallbackIsDark: fallback == .dark) ? .dark : .light
    }

    /// The keyboard's height, from its own width and active Studio/Reed layout options.
    var keyboardHeight: CGFloat {
        YapKeyboardMetrics.height(
            isQwerty: isQwerty,
            drawerOpen: drawerOpen,
            width: session.surfaceWidth,
            keyboardType: field.keyboardType,
            options: session.studio.layoutOptions,
            isReed: session.reed.isShown
        )
    }

    // MARK: Edits that do not come from the letter keys

    /// A dictation, a snippet, Catch-Up, or the voice deck's own Space and Return.
    func insert(_ text: String) {
        pushUndoSnapshot()
        session.followUps.inserted(text, isUsersOwn: false)
        document.storage.insertText(text)
        externalEditHappened()
    }

    func deleteBackward() {
        guard document.storage.hasText else { return }
        pushUndoSnapshot()
        document.storage.deleteBackward()
        externalEditHappened()
    }

    func deleteWord() {
        let count = YapBackspaceEngine.wordDeletionLength(in: document.storage.textBeforeCursor)
        guard count > 0 else { return }
        pushUndoSnapshot()
        for _ in 0..<count {
            document.storage.deleteBackward()
        }
        externalEditHappened()
    }

    func clear() {
        pushUndoSnapshot()
        document.storage.setText("")
        showsResultActions = false
        externalEditHappened()
    }

    /// `,` `.` or `?` from the voice-only keyboard, against the word before it.
    func insertPunctuation(_ mark: String) {
        let edit = YapQuickPunctuation.edit(for: mark, contextBefore: document.storage.textBeforeCursor)
        pushUndoSnapshot()
        for _ in 0..<edit.deleteCount {
            document.storage.deleteBackward()
        }
        document.storage.insertText(edit.insert)
        externalEditHappened()
    }

    /// "Reset Text": the text and everything Undo remembers, in both modes.
    func reset() {
        liveText = ""
        document.storage.setText("")
        undoStack = []
        canUndo = false
        showsResultActions = false
        note = nil
        externalEditHappened()
    }

    func undo() {
        guard let previous = undoStack.popLast() else { return }
        document.storage.setText(previous.text, cursorGraphemeOffset: previous.cursor)
        canUndo = !undoStack.isEmpty
        externalEditHappened()
    }

    func flash(_ message: String) {
        note = message
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.4))
            if self?.note == message {
                self?.note = nil
            }
        }
    }

    private func externalEditHappened() {
        refresh()
        session.noteExternalEdit()
    }

    private func refresh() {
        let before = document.storage.textBeforeCursor
        let after = document.storage.selection + document.storage.textAfterCursor
        if textBefore != before { textBefore = before }
        if textAfter != after { textAfter = after }
    }

    /// One snapshot per turn of the run loop: a correction is several deletes and an
    /// insert, and Undo should take it back as one step.
    private func pushUndoSnapshot() {
        guard !snapshotTakenThisTurn else { return }
        snapshotTakenThisTurn = true
        DispatchQueue.main.async { [weak self] in
            self?.snapshotTakenThisTurn = false
        }
        undoStack.append((document.storage.text, document.storage.cursorGraphemeOffset))
        if undoStack.count > 25 {
            undoStack.removeFirst()
        }
        if !canUndo { canUndo = true }
    }
}

// MARK: - Live Writing Pad

/// A real `UITextView`. Giving it the cursor has iOS bring up the keyboard the user has
/// chosen, and with Yap Keyboard added that is the real extension, in its own process,
/// exactly as it runs in any other app.
struct KeyboardSandboxLivePad: UIViewRepresentable {
    @Binding var text: String
    @Binding var isFocused: Bool
    var field: KeyboardSandboxField
    var appearance: YapKeyboardAppearanceMode

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.delegate = context.coordinator
        view.backgroundColor = .clear
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.textColor = .label
        view.textContainerInset = UIEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        view.textContainer.lineFragmentPadding = 0
        view.alwaysBounceVertical = true
        view.keyboardDismissMode = .interactive
        view.accessibilityIdentifier = "keyboard_sandbox_live_pad"
        view.accessibilityLabel = "Writing pad"
        apply(to: view)
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.parent = self
        if view.text != text {
            view.text = text
        }
        if apply(to: view), view.isFirstResponder {
            // The keyboard that is up was asked for the old field: ask again.
            view.reloadInputViews()
        }
        // Outside the update pass: taking or giving up the cursor changes state.
        if isFocused, !view.isFirstResponder {
            DispatchQueue.main.async { view.becomeFirstResponder() }
        } else if !isFocused, view.isFirstResponder {
            DispatchQueue.main.async { view.resignFirstResponder() }
        }
    }

    /// Sets what the text view asks a keyboard for. Returns whether anything changed.
    @discardableResult
    private func apply(to view: UITextView) -> Bool {
        var changed = false
        if view.keyboardType != field.uiKeyboardType {
            view.keyboardType = field.uiKeyboardType
            changed = true
        }
        if view.keyboardAppearance != appearance.uiKeyboardAppearance {
            view.keyboardAppearance = appearance.uiKeyboardAppearance
            changed = true
        }
        if view.returnKeyType != field.uiReturnKeyType {
            view.returnKeyType = field.uiReturnKeyType
            changed = true
        }
        if view.autocapitalizationType != field.uiAutocapitalization {
            view.autocapitalizationType = field.uiAutocapitalization
            changed = true
        }
        return changed
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: KeyboardSandboxLivePad

        init(_ parent: KeyboardSandboxLivePad) {
            self.parent = parent
        }

        func textViewDidChange(_ textView: UITextView) {
            if parent.text != textView.text {
                parent.text = textView.text
            }
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            if !parent.isFocused { parent.isFocused = true }
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            if parent.isFocused { parent.isFocused = false }
        }
    }
}

// MARK: - Sandbox

/// Settings → Keyboard → Keyboard Sandbox: the keyboard, to try out without leaving Yap.
///
/// Two ways, switched at the top of the page:
///
///   Live Keyboard   a real text field. iOS brings up the keyboard the user has chosen,
///                   which with Yap Keyboard added is the real extension. A chip says
///                   whether it is added and has Full Access, with a way to Settings.
///   Preview         the same keyboard drawn inside Yap: the SwiftUI bar and voice-only
///                   keyboard, the UIKit multi-touch key deck over it, and the callout
///                   overlay on top (`YapKeyboardSurfaceController`), typing into a document
///                   held in memory. A picker shows either of the two keyboards.
///
/// The tab bar is hidden while this is on screen, so the keyboard sits at the bottom edge
/// the way it does in any app, with nothing stacked under it.
struct KeyboardSandboxView: View {
    @EnvironmentObject private var model: YapAppModel
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var sandbox = KeyboardSandboxModel()
    @State private var hasChosenInitialMode = false
    @State private var isShowingStickerImporter = false

    var body: some View {
        List {
            modeSection
            switch sandbox.mode {
            case .live:
                liveSection
                liveOptionsSection
            case .preview:
                sandboxSection
                previewOptionsSection
            }
            bridgeSection
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Keyboard Sandbox")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Reset Text") {
                    sandbox.reset()
                }
                .disabled(sandbox.text.isEmpty && !sandbox.canUndo)
                .accessibilityIdentifier("keyboard_sandbox_reset")
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            // The drawn keyboard belongs to Preview. In Live Keyboard the bottom of the
            // screen is the system's, for the real one.
            if sandbox.mode == .preview {
                keyboardPanel
            }
        }
        .onAppear {
            // The Mic key on the letters: push-to-talk right there, the letters still up.
            sandbox.session.studio.onHideLearningIndicator = {
                model.updateKeyboardPreferences { $0.customization.fields.showsLearningLamp = false }
            }
            sandbox.session.onMicTap = { voiceTapped() }
            sandbox.session.onMicHoldBegan = { voiceHoldBegan() }
            sandbox.session.onMicHoldEnded = { voiceHoldEnded() }
            sandbox.session.onMicHoldCancelled = { voiceHoldEnded() }
            // Whatever was changed in Settings → Keyboard on the way here.
            sandbox.apply(model.keyboardPreferences)
            sandbox.appear()
            model.refreshKeyboardSetup()
            chooseInitialMode()
        }
        .onChange(of: model.keyboardPreferences) { _, preferences in
            sandbox.apply(preferences)
        }
        .onChange(of: model.settings.privacyLockEnabled, initial: true) { _, isLocked in
            sandbox.session.isPrivacyLocked = isLocked
            if isLocked { isShowingStickerImporter = false }
        }
        .sheet(isPresented: $isShowingStickerImporter, onDismiss: {
            // Reload saved stickers in the Sandbox drawer if Stickers or inline Emoji Stickers is open.
            let drawers = sandbox.session.drawers
            if drawers.open == .stickers {
                drawers.close()
                drawers.show(.stickers)
            } else if drawers.open == .emoji && drawers.showsStickersInEmoji {
                drawers.showStickersInEmoji(false)
                drawers.showStickersInEmoji(true)
            }
        }) {
            NavigationStack {
                YapIOSStickerImportView(isModal: true)
            }
            .environmentObject(model)
        }
        .onChange(of: model.history.first?.id) { _, _ in
            // Something may have come from the Mac.
            sandbox.session.macDraft.refresh()
        }
        .onChange(of: sandbox.mode) { _, mode in
            // One keyboard at a time: the real one goes down for the preview, and a
            // dictation into the preview has nowhere to go once it is off screen.
            if mode == .preview {
                sandbox.isLiveFocused = false
            } else if model.sandboxPhase.isListening {
                model.cancelDictation()
            }
        }
        .onChange(of: scenePhase) { _, phase in
            // Back from the Settings app: the keyboard may be added now.
            if phase == .active {
                model.refreshKeyboardSetup()
            }
        }
        .onDisappear {
            sandbox.disappear()
            sandbox.isLiveFocused = false
            // Leaving with the microphone open would leave a dictation with nowhere to go.
            if model.sandboxPhase.isListening {
                model.cancelDictation()
            }
        }
    }

    /// Opens on the real keyboard once there is one to bring up, and on the preview until
    /// then. Decided once: after that the switch is the user's.
    private func chooseInitialMode() {
        guard !hasChosenInitialMode else { return }
        hasChosenInitialMode = true
        sandbox.mode = model.keyboardSetup.isReady ? .live : .preview
    }

    // MARK: - Live Keyboard | Preview

    private var modeSection: some View {
        Section {
            Picker("Sandbox Mode", selection: $sandbox.mode) {
                ForEach(KeyboardSandboxMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets())
            .accessibilityIdentifier("keyboard_sandbox_mode")
        }
        .listSectionSpacing(.compact)
    }

    // MARK: - Live Keyboard

    private var liveSection: some View {
        Section {
            liveStatusChip

            KeyboardSandboxLivePad(
                text: $sandbox.liveText,
                isFocused: $sandbox.isLiveFocused,
                field: sandbox.field,
                appearance: sandbox.appearance
            )
            .frame(minHeight: 168, maxHeight: 220)
            .overlay(alignment: .topLeading) {
                if sandbox.liveText.isEmpty {
                    Text("Tap here to bring up the keyboard. Touch and hold the Globe key to switch to Yap.")
                        .foregroundStyle(.tertiary)
                        .padding(12)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .listRowInsets(EdgeInsets())

            HStack(spacing: 6) {
                // The one thing in the row that gives way when it is short of room. The
                // buttons are measured first (`layoutPriority`) and this has what is left:
                // "116 words" where that fits, smaller where that fits, and otherwise
                // the number alone.
                ViewThatFits(in: .horizontal) {
                    Text(sandbox.wordCountLabel)
                    Text(sandbox.wordCountLabel).font(.caption2)
                    Text(verbatim: "\(sandbox.wordCount)")
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(sandbox.wordCountLabel)
                // Last of all, so the count is offered the whole of what is left.
                Spacer(minLength: 0)
                    .layoutPriority(-1)
                Button("Copy") {
                    model.copyToClipboard(sandbox.liveText)
                }
                .disabled(sandbox.liveText.isEmpty)
                .accessibilityIdentifier("keyboard_sandbox_live_copy")
                .layoutPriority(1)
                Button("Reset") {
                    sandbox.reset()
                }
                .disabled(sandbox.liveText.isEmpty)
                .accessibilityIdentifier("keyboard_sandbox_live_reset")
                .layoutPriority(1)
                // The row's one primary action, in the label color like `YapPrimaryButtonStyle`.
                // Not `.borderedProminent`: Settings is tinted with the label color, which
                // is white in Dark, and a prominent button there is white text on white.
                Button {
                    sandbox.isLiveFocused.toggle()
                } label: {
                    // As wide as its words: the row offered it less, with room to spare
                    // beside it, and "Hide Keyboard" broke onto two lines in its pill.
                    Text(sandbox.isLiveFocused ? "Hide Keyboard" : "Show Keyboard")
                        .font(.subheadline.weight(.semibold))
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(Color(uiColor: .systemBackground))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Color(uiColor: .label), in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("keyboard_sandbox_live_focus")
                .layoutPriority(1)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .font(.subheadline)
            // One line each, the count and the three buttons.
            .lineLimit(1)
        } footer: {
            Text("This is a real text field, so the keyboard here is the one other apps get. Nothing typed here is kept.")
        }
    }

    /// Whether the real keyboard can come up, and with what: added or not, Full Access or
    /// not. Anything short of ready offers the way to Settings.
    private var liveStatusChip: some View {
        let setup = model.keyboardSetup
        return HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: setup.isReady ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                    .foregroundStyle(setup.isReady ? YapTheme.success : YapTheme.warning)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(Self.keyboardStatus(setup))
                        .font(.subheadline.weight(.semibold))
                    Text(Self.fullAccessStatus(setup))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("keyboard_sandbox_live_status")

            Spacer(minLength: 0)

            if !setup.isReady {
                Button {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text("Settings")
                        Image(systemName: "arrow.up.forward")
                            .font(.caption2.weight(.bold))
                    }
                    .font(.subheadline.weight(.medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityLabel("Open Settings")
                .accessibilityIdentifier("keyboard_sandbox_live_settings")
            }
        }
    }

    private static func keyboardStatus(_ setup: YapKeyboardSetupState) -> String {
        switch setup {
        case .notAdded: return "Yap Keyboard Isn’t Added"
        case .needsFullAccess, .ready: return "Yap Keyboard Is Added"
        }
    }

    private static func fullAccessStatus(_ setup: YapKeyboardSetupState) -> String {
        switch setup {
        case .notAdded: return "Settings → Keyboards → turn on Yap Keyboard"
        case .needsFullAccess: return "Full Access is off: voice needs it"
        case .ready: return "Full Access is on"
        }
    }

    private var liveOptionsSection: some View {
        Section {
            fieldSwitcher(KeyboardSandboxField.liveFields)
            appearancePicker
        } header: {
            Text("Field")
        } footer: {
            Text("Each field type asks the keyboard for different keys, and the appearance for a light or a dark one, as an app would.")
        }
    }

    // MARK: - Preview

    private var sandboxSection: some View {
        Section {
            ScrollView {
                // Read-only on purpose: the system keyboard would cover the one being tried out.
                Group {
                    if sandbox.text.isEmpty {
                        Text(
                            sandbox.previewMode == .abc
                                ? "Type on the keys. Hold the microphone over them to talk, or tap it for hands-free."
                                : "Hold the pad and talk, or tap it for hands-free."
                        )
                        .foregroundStyle(.tertiary)
                    } else {
                        // The cursor is drawn in, so the space bar's trackpad can be seen
                        // moving it.
                        Text(sandbox.textBefore).foregroundStyle(.primary)
                            + Text("|").foregroundStyle(.tint)
                            + Text(sandbox.textAfter).foregroundStyle(.primary)
                    }
                }
                .font(.body)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 72, maxHeight: 132)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Sandbox text")
            .accessibilityValue(sandbox.text)
            .accessibilityIdentifier("keyboard_sandbox_editor")

            if !sandbox.text.isEmpty {
                HStack {
                    Text(sandbox.wordCountLabel)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                    Spacer()
                    Button("Copy") {
                        model.copyToClipboard(sandbox.text)
                        sandbox.flash("Copied")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityIdentifier("keyboard_sandbox_copy")
                    Button("Clear") {
                        sandbox.clear()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityIdentifier("keyboard_sandbox_clear")
                }
                .font(.subheadline)
            }
        }
    }

    private var previewOptionsSection: some View {
        Section {
            // Either keyboard, without changing which one other apps get.
            Picker("Keyboard", selection: $sandbox.previewMode) {
                ForEach(YapKeyboardDeckMode.allCases) { mode in
                    Text(mode.shortTitle).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("keyboard_sandbox_preview_mode")

            Picker("Voice Bridge", selection: $sandbox.previewsColdBridge) {
                Text("Mic Ready").tag(false)
                Text("Needs Wake").tag(true)
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("keyboard_sandbox_preview_bridge")

            if sandbox.previewMode == .abc {
                fieldSwitcher(KeyboardSandboxField.allCases)
            }
            appearancePicker
        } header: {
            Text("Preview")
        } footer: {
            Text("Native Keyboard is the default. Which one other apps get is set in Settings → Keyboard. Needs Wake shows the keys as they are before Yap has the microphone.")
        }
    }

    private var appearancePicker: some View {
        Picker("Keyboard Appearance", selection: $sandbox.appearance) {
            Text("Auto").tag(YapKeyboardAppearanceMode.default)
            Text("Light").tag(YapKeyboardAppearanceMode.light)
            Text("Dark").tag(YapKeyboardAppearanceMode.dark)
        }
        .pickerStyle(.segmented)
        .accessibilityIdentifier("keyboard_sandbox_appearance")
    }

    /// One pill per kind of field: each asks the keyboard for the keys an app would.
    ///
    /// The pills can be wider than an iPhone, so the strip scrolls. It runs the full width
    /// of its row and rests 20 pt in from each side, in line with the rows round it: a
    /// pill that is scrolled away slides under the row's own edge instead of being cut off
    /// part-way across it.
    private func fieldSwitcher(_ fields: [KeyboardSandboxField]) -> some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(fields) { field in
                        let isOn = sandbox.field == field
                        Button {
                            sandbox.field = field
                        } label: {
                            // The chosen pill is the label color with the background color
                            // on it, like the app's primary button: the app's tint is the
                            // label color too, so white on the tint vanishes in Dark.
                            Text(field.rawValue)
                                .font(.subheadline.weight(isOn ? .semibold : .regular))
                                .foregroundStyle(isOn ? Color(uiColor: .systemBackground) : Color.primary)
                                .lineLimit(1)
                                .fixedSize()
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(
                                    isOn ? Color(uiColor: .label) : Color(uiColor: .tertiarySystemFill),
                                    in: Capsule()
                                )
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .id(field)
                        .accessibilityAddTraits(isOn ? .isSelected : [])
                        .accessibilityIdentifier("keyboard_sandbox_field_\(field.rawValue.lowercased())")
                    }
                }
            }
            .contentMargins(.horizontal, 20, for: .scrollContent)
            .onChange(of: sandbox.field) { _, field in
                // A pill chosen at the edge comes fully into view.
                withAnimation(.snappy(duration: 0.25)) {
                    proxy.scrollTo(field, anchor: .center)
                }
            }
        }
        .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
    }

    /// Whether dictating from the keyboard in another app would work right now.
    private var bridgeSection: some View {
        Section {
            LabeledContent {
                HStack(spacing: 5) {
                    Circle()
                        .fill(model.isVoiceBridgeWarm ? YapTheme.success : Color(uiColor: .systemGray3))
                        .frame(width: 7, height: 7)
                        .accessibilityHidden(true)
                    // Re-read every 20 s so the end of the window shows up unprompted.
                    TimelineView(.periodic(from: .now, by: 20)) { _ in
                        Text(bridgeStatus)
                            .monospacedDigit()
                    }
                }
            } label: {
                YapRowLabel("Voice Bridge", systemImage: "dot.radiowaves.left.and.right")
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("keyboard_sandbox_bridge_status")
        } footer: {
            if sandbox.mode == .live {
                Text("With the bridge on, hold the Mic key and talk. Off, one tap on it opens Yap to wake the microphone, and you come straight back.")
            }
        }
    }

    private var bridgeStatus: String {
        guard let until = model.bridgeWarmUntil else { return "Off" }
        if model.isVoiceBridgeStarting { return "Turning on…" }
        guard model.isVoiceBridgeWarm else { return "Paused" }
        return "On until \(until.formatted(date: .omitted, time: .shortened))"
    }

    // MARK: - The Drawn Keyboard

    /// The whole keyboard, stacked as it is in the extension: SwiftUI bar and voice-only
    /// keyboard, the UIKit key deck over it, and the callout overlay on top.
    private var keyboardPanel: some View {
        // The color of the system's keyboard glass, in the appearance the field asks for. The
        // keyboard lays the theme over it exactly as it does in the extension.
        let glass = YapKeyboardThemeVariant.systemBackdrop(
            isDark: sandbox.appearance.isDark(fallbackIsDark: colorScheme == .dark)
        )
        return YapKeyboardSurfaceRepresentable(session: sandbox.session) {
            keyboardChrome
        }
        .frame(height: sandbox.keyboardHeight)
        // 2 pt over the bar: with its 42 pt and the 6 pt under it, the top row of keys
        // starts 50 pt down, as it does under the system's QuickType bar on iOS 27.
        .padding(.top, 2)
        .padding(.bottom, 4)
        // Edge to edge and down under the home indicator, where the system's own strip is in
        // any other app. The tab bar is hidden on this page.
        .background(Color(uiColor: UIColor(glass)).ignoresSafeArea(edges: .bottom))
    }

    /// What the voice key is doing in the preview: the real dictation's phase, or a cold
    /// bridge when that is what is being looked at.
    private var previewPhase: YapKeyboardVoicePhase {
        let live = model.sandboxPhase
        if sandbox.previewsColdBridge, !live.isBusy {
            return .needsWake
        }
        return live
    }

    private var keyboardChrome: some View {
        YapKeyboardView(
            phase: previewPhase,
            liveText: model.livePartialText,
            audioLevel: model.audioLevel,
            note: sandbox.note,
            showsResultActions: sandbox.showsResultActions && model.sandboxLastResult != nil,
            needsInputModeSwitchKey: false,
            canUndo: sandbox.canUndo,
            snippets: model.settings.activeSnippets,
            turns: model.turns,
            privacyLockEnabled: model.settings.privacyLockEnabled,
            defaultCatchUpWindow: model.settings.defaultCatchUpWindow,
            paintsBackdrop: false,
            typing: sandbox.session,
            actions: YapKeyboardActions(
                onVoiceTap: { voiceTapped() },
                onVoiceHoldBegan: { voiceHoldBegan() },
                onVoiceHoldEnded: { voiceHoldEnded() },
                onVoiceCancel: {
                    if model.sandboxPhase.isListening {
                        model.cancelDictation()
                    }
                },
                onInsertText: {
                    sandbox.showsResultActions = false
                    sandbox.insert($0)
                },
                onDeleteBackward: {
                    sandbox.showsResultActions = false
                    sandbox.deleteBackward()
                },
                onDeleteWord: {
                    sandbox.showsResultActions = false
                    sandbox.deleteWord()
                },
                onNewLine: {
                    sandbox.showsResultActions = false
                    sandbox.insert("\n")
                },
                onUndo: { sandbox.undo() },
                onCopyLast: {
                    if let last = model.sandboxLastResult {
                        model.copyToClipboard(last)
                        sandbox.flash("Copied")
                    }
                },
                onInsertLastAgain: {
                    if let last = model.sandboxLastResult {
                        sandbox.insert(last + " ")
                        sandbox.flash("Inserted")
                    }
                },
                onCatchUpWindowChange: { model.setCatchUpWindow($0) },
                onInsertPunctuation: {
                    sandbox.showsResultActions = false
                    sandbox.insertPunctuation($0)
                },
                onNextKeyboard: nil,
                onLayoutChange: { isQwerty, drawerOpen in
                    withAnimation(.snappy(duration: 0.2)) {
                        sandbox.isQwerty = isQwerty
                        sandbox.drawerOpen = drawerOpen
                    }
                },
                onLipRead: { YapLipReadingService.shared.open(in: model) },
                onImportStickers: {
                    guard !model.settings.privacyLockEnabled, model.store.isPrivacyLockConfirmedOff() else { return }
                    isShowingStickerImporter = true
                }
            )
        )
    }

    // MARK: - Voice Key

    /// The pad, or the Mic key on the letters: what a press means is `YapMicKeyGesture`'s
    /// to say, the same as in the extension. Only how it is carried out differs: the
    /// sandbox dictates in this process, with no bridge to cross.
    private func voiceTapped() {
        perform(YapMicKeyGesture.tap(in: previewPhase))
    }

    private func voiceHoldBegan() {
        perform(YapMicKeyGesture.holdBegan(in: previewPhase))
    }

    private func voiceHoldEnded() {
        let phase = model.sandboxPhase
        perform(YapMicKeyGesture.holdEnded(in: phase, startedByHold: phase == .listening(hold: true)))
    }

    private func perform(_ action: YapMicKeyGesture.Action) {
        switch action {
        case .startHold:
            startSandboxDictation(.hold)
        case .startHandsFree:
            startSandboxDictation(.tap)
        case .finish:
            model.stopDictation()
        case .cancel:
            model.cancelDictation()
        case .wakeHost:
            // In another app this is where the keyboard opens Yap. Here Yap is in front.
            sandbox.flash("Opens Yap to wake the mic")
        case .openSettings, .none:
            break
        }
    }

    private func startSandboxDictation(_ trigger: YapDictationTrigger) {
        sandbox.showsResultActions = false
        model.sandboxStart(trigger: trigger) { dictated in
            sandbox.insert(dictated + " ")
            sandbox.showsResultActions = true
            sandbox.flash(model.settings.autoCopyDictations ? "Inserted · Copied" : "Inserted")
        }
    }
}
