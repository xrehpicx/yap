import Foundation

// The bar while a dictation is taken, and what it says right after: which controls there are, what
// can still be undone, and what became of a draft. Pure logic, so that it can be tested without a
// keyboard. The views draw it, and `KeyboardExtensionViewModel` carries it out.

/// What is on the bar while the microphone is open.
///
/// There is one control that finishes, the microphone key itself, and it is not among these: it is
/// where the thumb started the dictation, and the only thing on the bar filled with the accent.
public struct YapDictationBar: Equatable, Sendable {
    public enum Control: String, CaseIterable, Sendable {
        case cancel
        /// Moves the dictation out of the field and into a new draft.
        case talkIntoDraft
        case continueInYap

        public var symbolName: String {
            switch self {
            case .cancel: return "xmark.circle.fill"
            case .talkIntoDraft: return "note.text.badge.plus"
            case .continueInYap: return "arrow.up.left.and.arrow.down.right"
            }
        }

        public var accessibilityLabel: String {
            switch self {
            case .cancel: return "Cancel"
            case .talkIntoDraft: return "Talk Into a Draft"
            case .continueInYap: return "Continue in Yap"
            }
        }
    }

    /// The line between the controls.
    public enum Line: Equatable, Sendable {
        case starting
        case listening
        /// Nothing has been heard yet, and the user is new to this.
        case howToFinish
        case words(String)
        /// The words are on the pad under the bar, and go nowhere else.
        case intoDraft
        case intoNote

        public var text: String {
            switch self {
            case .starting: return "Starting…"
            case .listening: return "Listening…"
            case .howToFinish: return "Tap mic to finish"
            case .words(let words): return words
            case .intoDraft: return "Talking into a draft"
            case .intoNote: return "Talking into the note"
            }
        }

        /// Something the user said, and not something Yap says.
        public var isSpoken: Bool {
            if case .words = self { return true }
            return false
        }
    }

    /// Where the words of the dictation go.
    public enum Destination: Equatable, Sendable {
        case field
        case draft
        case note

        public init(noteID: UUID?, isDraft: Bool?) {
            self = noteID == nil ? .field : isDraft == true ? .draft : .note
        }
    }

    /// How often the way to finish is said, before it is known.
    public static let coachedTakes = 3

    public var leading: [Control]
    public var trailing: [Control]
    public var line: Line

    /// There is no dictation, and nothing on the bar for one.
    public static let closed = YapDictationBar(leading: [], trailing: [], line: .starting)

    /// How wide a control is, whatever else there is no room for: a full target for a finger.
    public static let controlWidth: Double = 44
    /// The live dot, the waveform and the gaps round them.
    static let dotWidth: Double = 24, waveformWidth: Double = 50
    /// Two or three words. With fewer there is nothing to read.
    static let shortestLine: Double = 84

    /// On a narrow bar the waveform goes first, and never a control. The dot still says that the
    /// microphone is open.
    public func showsWaveform(width: Double) -> Bool {
        let controls = Double(leading.count + trailing.count) * Self.controlWidth
        return width - controls - Self.dotWidth - Self.waveformWidth >= Self.shortestLine
    }

    /// - Parameters:
    ///   - isHeld: a finger holds the microphone. There is none left for a button then: letting go
    ///     finishes, and sliding away says what else is to become of it.
    ///   - hasMicOnBar: the letters. The voice-only keyboard's microphone is the pad under the bar,
    ///     and nothing on the bar is near it.
    ///   - offersDrafts: drafts may be written here at all (`YapDraftAccess`).
    ///   - takesSoFar: how many hands-free dictations were taken on this keyboard before this one.
    /// - Returns: `nil` when the microphone is not open.
    public static func resolve(
        phase: YapKeyboardVoicePhase, isHeld: Bool, hasMicOnBar: Bool, offersDrafts: Bool,
        destination: Destination, words: String, takesSoFar: Int
    ) -> YapDictationBar? {
        guard phase.isCapturing else { return nil }
        let line: Line
        if !phase.isListening {
            line = .starting
        } else if destination != .field {
            line = destination == .draft ? .intoDraft : .intoNote
        } else if !words.isEmpty {
            line = .words(words)
        } else {
            line = !isHeld && hasMicOnBar && takesSoFar < coachedTakes ? .howToFinish : .listening
        }
        guard !isHeld else { return YapDictationBar(leading: [], trailing: [], line: line) }
        var trailing: [Control] = []
        // Not before Yap has the microphone: there is no dictation to move yet.
        if offersDrafts, phase.isListening, destination != .note {
            trailing = destination == .draft ? [.continueInYap] : [.talkIntoDraft, .continueInYap]
        }
        // Away from the key that finishes, where a finger that slips would throw it all away.
        return hasMicOnBar
            ? YapDictationBar(leading: [.cancel], trailing: trailing, line: line)
            : YapDictationBar(leading: [], trailing: trailing + [.cancel], line: line)
    }
}

/// Whether anything of a draft may be shown, written, brought back or typed. Every step asks again.
public enum YapDraftAccess {
    /// - Parameters:
    ///   - hasStorage: the shared store can be written, which takes Full Access.
    ///   - generation: `YapSharedStore.draftsUnlockedGeneration`, read right now.
    public static func isOpen(
        isPrivacyLocked: Bool, generation: UInt64?, sensitivity: YapFieldSensitivity, hasStorage: Bool
    ) -> Bool {
        hasStorage && !isPrivacyLocked && generation != nil && sensitivity == .ordinary
    }
}

public extension YapSharedStore {
    /// How often Privacy Lock was on so far, while it is off. `nil` while it is on, and wherever
    /// the saved settings cannot be read or do not agree. The same number later on means that the
    /// lock was not on in between.
    var draftsUnlockedGeneration: UInt64? { YapDrawerSharedFiles(store: self).unlockedGeneration() }
}

// MARK: - A Cancelled Dictation

/// A dictation that was cancelled a moment ago and can still be had back.
///
/// Yap keeps its audio in memory for as long as Undo is on the bar, and writes nothing down. The
/// keyboard keeps the words that were on screen, for when Yap does not answer.
public struct YapCancelledTake: Equatable, Sendable, YapRedactedDebugOutput {
    /// How long Undo is on the bar.
    public static let window: TimeInterval = 5
    /// The same for VoiceOver, which has to find it first.
    public static let spokenWindow: TimeInterval = 15
    /// Yap keeps the audio this much longer: Undo may be pressed in the last moment.
    public static let grace: TimeInterval = 2
    /// Anything shorter with no word in it was a slip of the finger the other way.
    public static let shortestSilentTake: TimeInterval = 1

    /// The keyboard's request for it.
    public let requestID: UUID
    /// Where Undo puts it: the note it was spoken into, or for one into the field a new draft. Not
    /// back in the field, where the cursor and everything around it may be another by now.
    public let noteID: UUID
    public let isDraft: Bool
    /// What was on screen of it.
    public let heard: String
    public let cancelledAt: Date
    public let window: TimeInterval
    private let generation: UInt64

    /// - Parameters:
    ///   - generation: `YapSharedStore.draftsUnlockedGeneration` now. With `nil` nothing is kept.
    /// - Returns: `nil` when there is nothing worth having back, or it may not be kept.
    public init?(
        requestID: UUID, noteID: UUID, isDraft: Bool, heard: String, startedAt: Date, wasListening: Bool,
        generation: UInt64?, isSpoken: Bool = false, now: Date = Date()
    ) {
        let heard = heard.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let generation, wasListening,
              !heard.isEmpty || now.timeIntervalSince(startedAt) >= Self.shortestSilentTake else { return nil }
        self.requestID = requestID
        self.noteID = noteID
        self.isDraft = isDraft
        self.heard = heard
        self.generation = generation
        cancelledAt = now
        window = isSpoken ? Self.spokenWindow : Self.window
    }

    /// Whether it can be had back at this moment. Not once its time is up, and never when Privacy
    /// Lock has been on since, also if it is off again.
    ///
    /// - Parameter grace: only for Yap, which waits for a word from the keyboard.
    public func isRestorable(generation: UInt64?, grace: TimeInterval = 0, now: Date = Date()) -> Bool {
        let age = now.timeIntervalSince(cancelledAt)
        return isUntouchedByLock(generation: generation) && age >= -1 && age < window + grace
    }

    /// Whether Privacy Lock has been off all the time since it was cancelled. Asked for as long as
    /// anything is done with it: reading it may take longer than Undo is on the bar.
    public func isUntouchedByLock(generation: UInt64?) -> Bool { generation == self.generation }

    public var redactedSummary: String { "YapCancelledTake(\(heard.count) graphemes)" }
}

// MARK: - What Became of a Draft

/// What the bar says of a draft right after something happened to it.
public enum YapDraftBar: Equatable, Sendable {
    /// Its words are in: a dictation is done, or text was taken back out of the field.
    case ready(UUID)
    /// It was typed into the field, and is still there.
    case pasted(UUID)
    /// The field went empty after that, and nobody deleted anything.
    case sent(UUID)

    public enum Action: String, Sendable {
        case paste
        case continueInYap
        case undo
        case markDone

        public var title: String {
            switch self {
            case .paste: return "Paste"
            case .continueInYap: return "Continue in Yap"
            case .undo: return "Undo"
            case .markDone: return "Mark Done"
            }
        }
    }

    public var draftID: UUID {
        switch self {
        case .ready(let id), .pasted(let id), .sent(let id): return id
        }
    }

    public var message: String {
        switch self {
        case .ready: return "Draft ready"
        case .pasted: return "Pasted"
        case .sent: return "Sent · Draft cleared"
        }
    }

    public var actions: [Action] {
        switch self {
        case .ready: return [.continueInYap, .paste]
        case .pasted: return [.undo, .markDone]
        case .sent: return [.undo]
        }
    }

    /// How long it stays by itself. One that is ready is what the user came back for: it is there
    /// until something is typed.
    public func lifetime(isSpoken: Bool) -> TimeInterval? {
        switch self {
        case .ready: return nil
        case .pasted, .sent: return isSpoken ? 15 : 6
        }
    }
}

/// Watches a draft that was pasted until it is sent, which clears it. By the same signs that a
/// dictation is timed by, and as careful: whatever is not certainly a send clears nothing.
public struct YapPastedDraft: Sendable {
    public let id: UUID
    /// How far along it was before, for Undo.
    public let previous: YapNoteDraft.State
    private var tracker = YapDictationSendSessionTracker()

    /// - Parameter time: as every other here, a reading of `YapDictationSendClock`.
    public init(id: UUID, previous: YapNoteDraft.State, length: Int, at time: Double) {
        self.id = id
        self.previous = previous
        tracker.dictationStarted(at: time)
        tracker.dictationDelivered(at: time, wordCount: 1, insertedCharCount: length)
    }

    /// It may still be sent.
    public var isAwaitingSend: Bool { tracker.isAwaitingSend }
    public var needsRecheck: Bool { tracker.needsHostRecheck }

    public mutating func edited(at time: Double) { tracker.userEdited(at: time) }

    /// Return on the keyboard. Says whether that sent it.
    public mutating func returnPressed(at time: Double, returnKeyType: Int) -> Bool {
        tracker.returnOrSendKeyPressed(
            at: time, isShiftModified: false, isCommandModified: false, returnKeyType: returnKeyType) != nil
    }

    /// The app says that the text changed. Says whether it was sent.
    public mutating func fieldChanged(at time: Double, before: Int, after: Int, hadRecentDelete: Bool) -> Bool {
        tracker.hostDocumentChanged(
            at: time, beforeLength: before, afterLength: after, hadRecentDeleteOrCut: hadRecentDelete) != nil
    }

    public mutating func leftTheField() { tracker.fieldOrAppChanged() }
}
