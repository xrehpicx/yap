import Foundation

/// What the voice key is doing. Derived by the host (keyboard extension or in-app sandbox).
///
/// It lives in YapCore so that what each phase looks like on the keys (`micKey`), what the
/// status pill says (`statusTitle`) and what a tap or a hold does (`YapMicKeyGesture`) can
/// be unit tested without a keyboard.
public enum YapKeyboardVoicePhase: Equatable, Sendable {
    /// The voice bridge is live: hold or tap to dictate without leaving the current app.
    case ready
    /// Waiting for Yap to answer. Bounded by `YapBridgeTiming.wakeAckTimeout`, never indefinite.
    case connecting
    case listening(hold: Bool)
    case processing
    /// Yap is suspended, so the next tap opens it once to take the microphone.
    case needsWake
    case needsFullAccess

    public var isListening: Bool {
        if case .listening = self { return true }
        return false
    }

    public var isBusy: Bool {
        switch self {
        case .connecting, .listening, .processing: return true
        case .ready, .needsWake, .needsFullAccess: return false
        }
    }

    /// The microphone is open, or about to be: the bar is a recording strip.
    public var isCapturing: Bool {
        isListening || self == .connecting
    }
}

// MARK: - The Microphone Key

/// How the microphone key is drawn for a voice phase: on the letter deck's Mic keycap and
/// on the voice-only deck's pad. One look at the key says whether a press dictates right
/// here or first has to open Yap.
public struct YapMicKeyAppearance: Equatable, Sendable {
    /// How loud the key is.
    public enum Emphasis: String, Equatable, Sendable {
        /// An ordinary function key.
        case plain
        /// Something is asked of the user first: a small accent dot in the key's corner.
        case attention
        /// Live: the key is filled with the accent.
        case active
        /// Busy: the glyph is faded and a press does nothing.
        case dimmed
    }

    /// The SF Symbol on the key.
    public var symbolName: String
    public var emphasis: Emphasis
    /// What VoiceOver reads for the key.
    public var accessibilityLabel: String

    public init(symbolName: String, emphasis: Emphasis, accessibilityLabel: String) {
        self.symbolName = symbolName
        self.emphasis = emphasis
        self.accessibilityLabel = accessibilityLabel
    }

    /// The key is filled with the accent color.
    public var isAccentFilled: Bool { emphasis == .active }
    /// A dot in the key's corner says a tap leaves this app for a moment.
    public var showsAttentionDot: Bool { emphasis == .attention }
}

public extension YapKeyboardVoicePhase {
    /// The microphone key for this phase.
    ///
    ///   ready             `mic.fill`                    hold to talk, right here
    ///   needsWake         `arrow.up.forward.app.fill`   one tap opens Yap to wake the mic
    ///   listening         `stop.fill`, accent fill      live, and a tap finishes (`waveform` while held)
    ///   connecting        `mic.fill`, faded             starting
    ///   processing        `ellipsis`, faded             the words are on their way
    ///   needsFullAccess   `lock.fill`                   opens Settings
    var micKey: YapMicKeyAppearance {
        switch self {
        case .ready:
            return YapMicKeyAppearance(
                symbolName: "mic.fill", emphasis: .plain,
                accessibilityLabel: "Dictate. Hold to talk, or double tap for hands-free."
            )
        case .needsWake:
            return YapMicKeyAppearance(
                symbolName: "arrow.up.forward.app.fill", emphasis: .attention,
                accessibilityLabel: "Open Yap to wake the microphone"
            )
        case .listening(let hold):
            return YapMicKeyAppearance(
                // The one thing on the bar that finishes says so. Held, letting go does.
                symbolName: hold ? "waveform" : "stop.fill", emphasis: .active,
                accessibilityLabel: "Finish dictation and insert"
            )
        case .connecting:
            return YapMicKeyAppearance(
                symbolName: "mic.fill", emphasis: .dimmed, accessibilityLabel: "Starting dictation"
            )
        case .processing:
            return YapMicKeyAppearance(
                symbolName: "ellipsis", emphasis: .dimmed, accessibilityLabel: "Formatting dictation"
            )
        case .needsFullAccess:
            return YapMicKeyAppearance(
                symbolName: "lock.fill", emphasis: .attention,
                accessibilityLabel: "Allow Full Access in Settings"
            )
        }
    }

    /// The status pill at the top of the voice-only keyboard.
    var statusTitle: String {
        switch self {
        case .ready: return "Bridge Ready"
        case .needsWake: return "Tap to Wake"
        case .connecting: return "Starting"
        case .listening: return "Listening"
        case .processing: return "Processing"
        case .needsFullAccess: return "Full Access"
        }
    }

    /// The pill's dot is the accent color: only while the microphone is live.
    var statusIsLive: Bool { isListening }
}

// MARK: - What a Press on the Microphone Key Does

/// What the keyboard does when the microphone key is tapped, held or let go.
///
/// The same answers for the letter deck's Mic key (inline push-to-talk: the letters stay on
/// screen) and for the voice-only pad. Nothing here touches the bridge; the host carries
/// the answer out.
public enum YapMicKeyGesture {
    public enum Action: Equatable, Sendable {
        /// Start a dictation that ends when the finger lifts.
        case startHold
        /// Start a hands-free dictation: it ends on the next tap.
        case startHandsFree
        /// Stop listening and insert what was said.
        case finish
        /// Stop a dictation that has not begun to listen yet.
        case cancel
        /// Open Yap once, so it can take the microphone. Nothing is recorded there.
        case wakeHost
        case openSettings
        case none
    }

    /// A quick tap.
    public static func tap(in phase: YapKeyboardVoicePhase) -> Action {
        switch phase {
        case .ready: return .startHandsFree
        case .needsWake: return .wakeHost
        case .listening: return .finish
        case .connecting: return .cancel
        case .processing: return .none
        case .needsFullAccess: return .openSettings
        }
    }

    /// The key has been held past `YapBridgeTiming.holdThreshold`.
    public static func holdBegan(in phase: YapKeyboardVoicePhase) -> Action {
        switch phase {
        case .ready: return .startHold
        // Waking Yap takes the user out of this app, so there is nothing to hold for.
        case .needsWake: return .wakeHost
        case .listening: return .finish
        case .needsFullAccess: return .openSettings
        case .connecting, .processing: return .none
        }
    }

    /// How far to the left a held microphone key is flicked to throw away what was said.
    public static let discardDistance: Double = 44

    /// Whether a finger that holds the key, and is this far from where it came down, throws the
    /// dictation away when it lifts. To the left, and not up or down: sliding back takes it back.
    public static func discards(dx: Double, dy: Double) -> Bool {
        dx <= -discardDistance && abs(dx) > abs(dy) * 1.2
    }

    /// The same upwards: what was said goes into a draft, and not into the field.
    public static func drafts(dx: Double, dy: Double) -> Bool {
        dy <= -discardDistance && abs(dy) > abs(dx) * 1.2
    }

    /// The finger that was holding the key lifted.
    ///
    /// - Parameter startedByHold: the dictation in flight was started by this hold. A
    ///   hands-free dictation is not ended by a finger that happens to lift.
    public static func holdEnded(in phase: YapKeyboardVoicePhase, startedByHold: Bool) -> Action {
        guard startedByHold else { return .none }
        switch phase {
        case .listening, .connecting: return .finish
        case .ready, .processing, .needsWake, .needsFullAccess: return .none
        }
    }
}

// MARK: - Waking Yap From the Keyboard

/// The link Yap Keyboard opens when the voice bridge is cold.
///
/// `wake=1` asks Yap for the microphone and nothing else: no dictation is started there, so
/// the user comes straight back and holds the Mic key in the app they were typing in. A
/// link without it is the older request, a dictation recorded in Yap itself.
public enum YapKeyboardWakeLink {
    public static let scheme = "yap"
    public static let host = "dictate"
    public static let sourceValue = "keyboard"

    /// `yap://dictate?source=keyboard&wake=1`
    public static var wakeOnlyURL: URL {
        var components = URLComponents()
        components.scheme = scheme
        components.host = host
        components.queryItems = [
            URLQueryItem(name: "source", value: sourceValue),
            URLQueryItem(name: "wake", value: "1")
        ]
        // Built from constants: it cannot fail.
        return components.url ?? URL(fileURLWithPath: "/")
    }

    /// What a `yap://dictate` link from the keyboard asks for.
    public enum Request: Equatable, Sendable {
        /// Take the microphone and stay ready: `wake=1`.
        case wakeOnly
        /// Take the microphone and record a dictation in Yap.
        case dictate(requestId: UUID?)
        /// Go on with a dictation, or with a draft that is done, on the draft's own page:
        /// `continue=<request>&note=<draft>`. Nothing new is recorded.
        case continueDraft(requestId: UUID, noteID: UUID)
    }

    /// `yap://dictate?source=keyboard&continue=<request>&note=<draft>`. Two identifiers, and nothing
    /// of what was said.
    public static func continueURL(requestID: UUID, noteID: UUID) -> URL {
        var components = URLComponents()
        components.scheme = scheme
        components.host = host
        components.queryItems = [
            URLQueryItem(name: "source", value: sourceValue),
            URLQueryItem(name: "continue", value: requestID.uuidString),
            URLQueryItem(name: "note", value: noteID.uuidString)
        ]
        // Built from constants and two UUIDs: it cannot fail.
        return components.url ?? URL(fileURLWithPath: "/")
    }

    /// `nil` when the link is not a keyboard's `yap://dictate`.
    public static func request(from url: URL) -> Request? {
        guard url.scheme?.lowercased() == scheme, url.host?.lowercased() == host else { return nil }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? {
            items.first(where: { $0.name == name })?.value
        }
        guard value("source") == sourceValue else { return nil }
        if value("wake") == "1" { return .wakeOnly }
        if let continued = value("continue") {
            // One that is cut short must not start a recording instead.
            guard let requestId = UUID(uuidString: continued),
                  let noteID = value("note").flatMap(UUID.init(uuidString:)) else { return nil }
            return .continueDraft(requestId: requestId, noteID: noteID)
        }
        return .dictate(requestId: value("request").flatMap(UUID.init(uuidString:)))
    }
}

// MARK: - Quick Punctuation on the Voice-Only Keyboard

/// The `,` `.` `?` keys under the dictation pad.
///
/// A dictation goes in with a space after it, so that the next one does not run into it.
/// A mark typed straight after would land on the far side of that space ("done ." where
/// "done." was meant). So a mark that follows a word and one space takes the space's
/// place and puts it back behind itself.
public enum YapQuickPunctuation {
    public static let marks = [",", ".", "?"]

    public struct Edit: Equatable, Sendable {
        /// How many characters to delete backward before inserting.
        public var deleteCount: Int
        public var insert: String

        public init(deleteCount: Int, insert: String) {
            self.deleteCount = deleteCount
            self.insert = insert
        }
    }

    /// - Parameter contextBefore: the text in front of the cursor, as the field reports it.
    ///   `nil` or empty types the mark as it is.
    public static func edit(for mark: String, contextBefore: String?) -> Edit {
        let plain = Edit(deleteCount: 0, insert: mark)
        guard let context = contextBefore, context.last == " " else { return plain }
        let body = context.dropLast()
        // Exactly one space, after something a mark can close: a letter, a digit, a
        // closing quote or bracket. After two spaces, a newline or another mark the user
        // is laying the text out by hand.
        guard let last = body.last, last.isLetter || last.isNumber || "\"”’')]".contains(last) else {
            return plain
        }
        return Edit(deleteCount: 1, insert: mark + " ")
    }
}

// MARK: - Back in Yap After a Wake

/// What Yap shows across the top of the screen when Yap Keyboard has sent the user over to
/// wake the microphone: how far along that is, and how to get back.
public enum YapKeyboardWakeStage: Equatable, Sendable {
    /// The microphone is being opened.
    case waking
    /// The voice bridge is warm: the user can go back and hold to talk.
    case ready
    /// The microphone could not be opened, and why.
    case failed(String)

    public static let readyTitle = "Mic Ready"
    /// Points at the system's own way back, the previous app's name in the status bar.
    public static let returnInstruction = "Tap ↖ Back in the top-left to return to your app"
    public static let swipeInstruction = "Or swipe right along the Home bar"
    /// How long the banner stays once the microphone is ready, if the user does not leave.
    public static let readyLifetime: TimeInterval = 45

    /// - Parameters:
    ///   - isWarm: the bridge is live right now.
    ///   - isStarting: the microphone is being opened.
    ///   - isBridgeOn: the bridge has been asked for and not turned off or refused.
    ///   - failureMessage: what the app said when it could not start it.
    public static func resolve(
        isWarm: Bool,
        isStarting: Bool,
        isBridgeOn: Bool,
        failureMessage: String?
    ) -> YapKeyboardWakeStage {
        if isWarm { return .ready }
        if isStarting || (isBridgeOn && failureMessage == nil) { return .waking }
        return .failed(failureMessage ?? "Yap couldn’t turn on the microphone.")
    }

    public var title: String {
        switch self {
        case .waking: return "Waking the Mic…"
        case .ready: return Self.readyTitle
        case .failed: return "Mic Isn’t Ready"
        }
    }

    public var detail: String {
        switch self {
        case .waking: return "One moment, then head straight back to your app."
        case .ready: return Self.returnInstruction
        case .failed(let message): return message
        }
    }

    /// The second way back, said only when there is somewhere to go back to.
    public var footnote: String? {
        self == .ready ? Self.swipeInstruction : nil
    }

    /// The headline and the instruction as one sentence, for VoiceOver.
    public var spokenText: String {
        switch self {
        case .ready: return "\(title). \(detail). \(Self.swipeInstruction)."
        case .waking, .failed: return "\(title) \(detail)"
        }
    }
}

// MARK: - The Words So Far

/// What the keyboard shows of a dictation while it is being taken: the end of it.
///
/// The newest words are the ones being watched, and there is room for a line or two. Cut
/// from the front, the text starts on a whole word behind an ellipsis, never mid-word.
public enum YapLiveTranscriptTail {
    /// Two lines of the dictation pad.
    public static let padLength = 84

    public static func tail(of text: String, limit: Int = padLength) -> String {
        guard limit > 0, text.count > limit else { return text }
        let tail = text.suffix(limit)
        // One unbroken run longer than the limit: its end, as it is.
        guard let space = tail.firstIndex(of: " ") else { return "…" + tail }
        let words = tail[tail.index(after: space)...]
        return words.isEmpty ? "…" + tail : "…" + words
    }
}
