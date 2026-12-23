import AppKit

/// What Yap does for the Services menu, apart from the pasteboard. Main thread.
///
/// Neither the text that comes in nor what goes back is ever logged, and the messages here say
/// nothing about it.
final class MacServices {
    enum Refusal: String, Error, Equatable {
        case yapIsOff = "Yap is switched off."
        case macLocked = "This Mac is locked."
        case privacyLocked = "Privacy Lock is on."
        case vaultLocked = "The Ambient Vault is on."
        case noMeeting = "No meeting is being recorded."
        case empty = "There is no text selected."
        case tooLong = "That is too much text to pin."
        case notAFile = "Choose an audio file."
        case failed = "The text could not be pinned."
    }

    /// How long the app that asked is kept waiting for a rewrite. Less than `NSTimeout` in
    /// services.plist, so that the answer is Yap's and not macOS giving up.
    static let rewriteDeadline: TimeInterval = 8
    static let longestNote = 4_000

    private let actions: MacSystemActions
    private let deadline: TimeInterval
    var isOff: Bool
    private var isRewriting = false

    init(_ actions: MacSystemActions, isOff: Bool = false, deadline: TimeInterval = MacServices.rewriteDeadline) {
        self.actions = actions
        self.isOff = isOff
        self.deadline = deadline
    }

    /// The text to put in place of the selection: `text` itself, to the letter, when there is no
    /// answer in time, when the guard turns it down, or when anything is off, or locked or
    /// forgotten before it is done.
    func rewrite(_ text: String, bundleID: String?) -> String {
        guard !isOff, !isRewriting, let pass = actions.privacyPass(), DictationRewriter.shouldPolish(text, formattingRaw: true),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return text }
        isRewriting = true
        defer { isRewriting = false }
        let first = FirstAnswer<String>(), rewriteText = actions.rewriteText
        let work = Task.detached(priority: .userInitiated) { first.give(await rewriteText(text, bundleID)) }
        // Not a plain wait: the keyboard is listened to on this thread.
        let end = Date().addingTimeInterval(deadline)
        while first.given == nil, Date() < end, pass.isValid {
            if CFRunLoopRunInMode(.defaultMode, min(0.02, max(0, end.timeIntervalSinceNow)), false) == .finished { usleep(5_000) }
        }
        work.cancel()
        guard let answer = first.given ?? nil else { return text }
        // Past the guard whoever answered, with the rules the rewriter had for the same app.
        let words = text.split(whereSeparator: \.isWhitespace).count
        let outcome = DictationRewriter.guarded(
            response: answer, for: text, formattingRaw: words < DictationRewriter.minimumPolishWords,
            literal: DictationStyle.forApp(bundleIdentifier: bundleID) == .technical)
        // Looked at last: nothing comes between this and the pasteboard.
        guard outcome.verdict == .accept, !isOff, pass.isValid else { return text }
        return SelectionRewriteCapsule.keepingEdges(of: text, around: outcome.text)
    }

    func readAloud(_ text: String) throws {
        try checkOpen()
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Refusal.empty }
        actions.readAloud(text)
    }

    /// Into the meeting being recorded, if there is one and nothing is locked.
    func pin(_ text: String) throws {
        try checkOpen()
        guard actions.isRecordingMeeting() else { throw Refusal.noMeeting }
        let note = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !note.isEmpty else { throw Refusal.empty }
        guard note.count <= Self.longestNote else { throw Refusal.tooLong }
        guard actions.pinNote(note) else { throw Refusal.failed }
        actions.notify("pin.fill", "Pinned to the meeting", nil)
    }

    func transcribe(_ files: [URL]) throws {
        try checkOpen()
        guard let file = files.first(where: \.isFileURL) else { throw Refusal.notAFile }
        actions.transcribeFile(file)
    }

    /// Why nothing goes through any of the four now, or nil when it does.
    private var refusal: Refusal? {
        if isOff { return .yapIsOff }
        let now = actions.privacy()
        if now.macLocked { return .macLocked }
        if now.privacyLocked { return .privacyLocked }
        return now.vaultLocked ? .vaultLocked : nil
    }

    private func checkOpen() throws {
        if let refusal { throw refusal }
    }

    func sayUnchanged() {
        actions.notify("text.badge.checkmark", "Your text was left as it is", refusal?.rawValue)
    }

    func say(_ refusal: Refusal) {
        actions.notify("exclamationmark.triangle.fill", refusal.rawValue, nil)
    }
}

/// The methods `native/Resources/InfoPlist.d/services.plist` names. macOS calls them on the main thread.
final class MacServicesProvider: NSObject {
    let services: MacServices

    init(_ services: MacServices) {
        self.services = services
    }

    func register() {
        NSApp.servicesProvider = self
        NSUpdateDynamicServices()
    }

    func unregister() {
        if NSApp.servicesProvider as? MacServicesProvider === self { NSApp.servicesProvider = nil }
    }

    /// The pasteboard still has the original, which is what the app puts back when nothing is written.
    @objc func rewriteWithYap(_ board: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        guard let text = board.string(forType: .string) else { return }
        let result = services.rewrite(text, bundleID: NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
        guard result != text else { return services.sayUnchanged() }
        board.clearContents()
        board.setString(result, forType: .string)
    }

    @objc func readAloudInYap(_ board: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        perform(error) { try services.readAloud(board.string(forType: .string) ?? "") }
    }

    @objc func pinSelectionToMeeting(_ board: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        perform(error) { try services.pin(board.string(forType: .string) ?? "") }
    }

    @objc func transcribeFileInYap(_ board: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        let files = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        perform(error) { try services.transcribe(files ?? []) }
    }

    /// macOS writes the error to its own log, so it is one of a few fixed sentences.
    private func perform(_ error: AutoreleasingUnsafeMutablePointer<NSString>, _ work: () throws -> Void) {
        do { try work() } catch let refusal {
            let refusal = refusal as? MacServices.Refusal ?? .failed
            error.pointee = refusal.rawValue as NSString
            services.say(refusal)
        }
    }
}
