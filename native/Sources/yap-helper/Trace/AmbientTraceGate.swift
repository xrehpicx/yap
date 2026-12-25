import AppKit
import ApplicationServices
import Foundation

/// Whether what is in front may be noted. Asked before anything about a window is read, again with
/// what was read, and again after its text was. The first that says no answers, and what cannot be
/// answered is a no.
enum AmbientTraceGate {
    enum Refusal: String, CaseIterable, Sendable {
        /// Trace is off, Yap or Trace is paused, or the place says so.
        case paused
        case ambientMuted
        /// The screen is locked, another user is in front, or Yap has no Accessibility access.
        case notAllowed
        case secureInput
        /// A password manager or an app the user excluded, or one that does not say what it is.
        case blockedApp
        case yap
        case privateWindow
        case secureField
        /// The app did not say what has the focus. It could be a password field.
        case unreadable

        /// The same work going on shortly afterwards is still the same span. Otherwise the span
        /// would cover time that was not to be noted.
        var isResumable: Bool { self == .yap || self == .notAllowed || self == .unreadable }
    }

    struct State {
        var paused = true
        var ambientMuted = false
        /// `MakimaFocus.allowed`: this user's own unlocked screen, with Accessibility access.
        var allowed = false
        var secureInput = false
        /// `ambientExcludedApps` and `traceExcludedApps`.
        var excluded: [String] = []
        var excludedHosts: [String] = []
        var ownPID: pid_t = getpid()
        var ownBundleID: String? = Bundle.main.bundleIdentifier
    }

    static func refusal(of app: PhoneSyncPasteApp, state: State) -> Refusal? {
        if state.paused { return .paused }
        if state.ambientMuted { return .ambientMuted }
        if !state.allowed { return .notAllowed }
        if state.secureInput { return .secureInput }
        guard let id = app.bundleID, !id.isEmpty else { return .blockedApp }
        if PhoneSyncSelection.isBlocked(app, excluded: state.excluded) { return .blockedApp }
        if app.pid == state.ownPID || id == state.ownBundleID { return .yap }
        return nil
    }

    static func refusal(
        of window: AmbientTraceWindow, isBrowser: Bool, bundleID: String, state: State, rules: [AmbientTraceBrowserRule]
    ) -> Refusal? {
        if isBrowser, let rule = rules.first(where: { $0.bundleID == bundleID.lowercased() }) {
            guard rule.isOrdinary(window.title ?? "") else { return .privateWindow }
            if let host = window.document.flatMap(AmbientTraceSanitizer.host),
               state.excludedHosts.contains(where: { host == $0 || host.hasSuffix("." + $0) })
            {
                return .blockedApp
            }
        }
        guard window.isAnswered else { return .unreadable }
        if let focus = window.focus {
            let kinds = [focus.role, focus.subrole].compactMap { $0 }
            if focus.protected || kinds.contains(where: PhoneSyncSelectionGuards.namesASecret)
                || BenchSecretFilter.isSensitiveField(role: focus.role, subrole: focus.subrole, labels: focus.labels)
            {
                return .secureField
            }
        }
        return nil
    }

    /// What may be said of a window that got through.
    static func focus(
        of app: PhoneSyncPasteApp, window: AmbientTraceWindow, isBrowser: Bool, websiteNames: Bool,
        rules: [AmbientTraceBrowserRule]
    ) -> AmbientTraceWorkCoalescer.Focus {
        let id = app.bundleID ?? ""
        var focus = AmbientTraceWorkCoalescer.Focus(appId: id, app: app.name ?? id)
        if isBrowser {
            // Only of a browser whose private windows Yap can tell apart. Of the others only that
            // it was in front.
            let isTold = rules.contains { $0.bundleID == id.lowercased() && $0.isOrdinary(window.title ?? "") }
            if websiteNames, isTold { focus.host = window.document.flatMap(AmbientTraceSanitizer.host) }
        } else {
            let file = window.document.flatMap(URL.init(string:)).flatMap { $0.isFileURL ? $0.lastPathComponent : nil }
            focus.title = (file ?? window.title).flatMap(AmbientTraceSanitizer.title)
        }
        return focus
    }
}

/// What the app in front said about itself, in three questions.
struct AmbientTraceWindow: Equatable, Sendable {
    struct Focus: Equatable, Sendable {
        var role: String?
        var subrole: String?
        var labels: [String?] = []
        var protected = false
    }

    var title: String?
    /// `AXDocument`: the file that is open, or a browser's page.
    var document: String?
    /// Nil when nothing has the focus.
    var focus: Focus?
    /// Every question got an answer, if only that there is no such thing.
    var isAnswered = true
}

/// How to tell that a window of a browser is an ordinary one. Nothing is noted of any other.
struct AmbientTraceBrowserRule: Sendable {
    /// Lowercase.
    var bundleID: String
    /// Whether a window with this title is certainly not a private one.
    var isOrdinary: @Sendable (_ title: String) -> Bool

    /// The browsers whose private windows were looked at, by hand, and told apart by these rules.
    ///
    /// None yet. Until one has been, every browser is noted by its name alone: no site, no topic.
    /// `chrome` is written from what Chromium's source says and is ready to be tried: open an
    /// ordinary and an Incognito window, in more than one language, and see that Trace names the
    /// site of the first and has nothing at all of the second. Then add it here.
    static let tested: [AmbientTraceBrowserRule] = []

    /// Chromium ends the title of an ordinary window with its name, and maybe the profile's. In an
    /// Incognito window something in brackets comes right after the name, in whichever language.
    static let chrome = AmbientTraceBrowserRule(bundleID: "com.google.chrome") { title in
        guard let name = title.range(of: " - Google Chrome", options: .backwards) else { return false }
        let rest = title[name.upperBound...]
        return rest.isEmpty || rest.hasPrefix(" - ")
    }
}

// MARK: - A topic

/// One to three terms for what is on screen. The text is only ever in memory, for as long as it
/// takes to find them.
enum AmbientTraceTopic {
    static let after: TimeInterval = 30
    static let budget: TimeInterval = 0.15
    static let maxCharacters = 8_000
    static let minimumBattery = 0.2

    static func distill(_ texts: [String], app: String) -> String? {
        var counts: [String: (word: String, count: Int, first: Int)] = [:]
        let own = Set(app.lowercased().split(separator: " ").map(String.init))
        var place = 0
        for line in texts.joined(separator: "\n").split(whereSeparator: \.isNewline) {
            let line = String(line)
            guard !BenchSecretFilter.isSensitiveField(role: nil, subrole: nil, labels: [line]) else { continue }
            for word in Vocabulary.extractTerms(in: BenchSecretFilter.scrub(line)) where BenchVocabularyEngine.isLearnable(word) {
                let key = word.lowercased()
                guard !own.contains(key) else { continue }
                place += 1
                counts[key] = (counts[key]?.word ?? word, (counts[key]?.count ?? 0) + 1, counts[key]?.first ?? place)
            }
        }
        // Said once is in passing.
        let terms = counts.values.filter { $0.count > 1 }.sorted { ($1.count, $0.first) < ($0.count, $1.first) }.prefix(3)
        return AmbientTraceSanitizer.topic(terms.map(\.word).joined(separator: ", "))
    }
}
