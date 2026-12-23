import Foundation

// Between the PY2 engines and what Yap already has: turns, library entries, audio timelines and
// the names iOS gives an audio output. Nothing is decided here that an engine decides.

// MARK: - Where Sound Goes

public extension YapAudioOutputRoute {
    /// From the ports of the current route, as `AVAudioSession.Port` spells them, and their
    /// names. More than one output, or one this does not know, is `unknown`: never private.
    init(ports: [String], names: [String] = []) {
        guard ports.count == 1, let port = ports.first else {
            self = .unknown
            return
        }
        switch port {
        case "Speaker": self = .builtInSpeaker
        case "Receiver": self = .builtInReceiver
        case "Headphones": self = .wiredHeadphones
        case "BluetoothA2DPOutput", "BluetoothHFP", "BluetoothLE":
            self = names.first?.localizedCaseInsensitiveContains("AirPods") == true ? .airPods : .bluetoothHeadphones
        case "CarAudio": self = .carAudio
        default: self = .unknown
        }
    }
}

// MARK: - Knock to Mark

/// When the motion sensor may be read for a knock on the back of the iPhone.
public enum YapKnockListening {
    /// Only for a page that is in front: not while the app is inactive or in the background, where
    /// the sensor would go on for as long as the meeting is recorded.
    public static func isAllowed(
        isSwitchedOn: Bool, isRecording: Bool, isPaused: Bool, isPrivacyLocked: Bool, isSceneActive: Bool
    ) -> Bool {
        isSwitchedOn && isRecording && !isPaused && !isPrivacyLocked && isSceneActive
    }
}

// MARK: - Source Tape

public extension YapSourceTapeSelection {
    /// The turn `id` of a saved meeting. A turn says when it was said on the wall clock, and the
    /// audio leaves out what the meeting was paused for: `timeline` knows where in it that is.
    /// `nil` when the turn is not one of these, or the meeting has no audio.
    init?(turn id: UUID, of turns: [YapTranscriptTurn], timeline: YapMeetingAudioTimeline) {
        guard !timeline.isEmpty, let index = turns.firstIndex(where: { $0.id == id }) else { return nil }
        let start = timeline.audioTime(for: turns[index].timestamp)
        let next = turns[(index + 1)...].first.map { timeline.audioTime(for: $0.timestamp) }
        self.init(
            segmentID: id, segmentStart: start, segmentEnd: next.flatMap { $0 > start ? $0 : nil },
            segmentText: turns[index].text
        )
    }
}

// MARK: - Whisper Brief

public extension YapWhisperPriorMeeting {
    /// The meetings on this iPhone, as a brief looks back at them. Nothing of one that is kept
    /// locked, or that is still being recorded.
    static func history(from entries: [YapMeetingLibraryEntry], isDone: (String) -> Bool = { _ in false }) -> [YapWhisperPriorMeeting] {
        entries.filter { !$0.isLocked && !$0.isRecording && !$0.isAmbient }.map { entry in
            YapWhisperPriorMeeting(
                date: entry.startedAt, attendeeNames: entry.speakers,
                promises: entry.brief.actions.map {
                    YapWhisperPromise(text: $0.text, owedBy: $0.speaker, isDone: isDone($0.id))
                },
                summary: entry.brief.summary
            )
        }
    }
}

// MARK: - Receipts

public extension YapReceiptLineReader {
    /// From the text kept with a photo, whose rows `YapVisualOCRText` has put together already.
    /// `nil` when there is no total on it: it is then not a receipt that can be split.
    static func receipt(
        ocrText: String?, capturedAt: Date, currencyHint: String?, gate: YapPY2Gate
    ) -> YapReceipt? {
        guard gate.isOpen, let ocrText else { return nil }
        let lines = ocrText.components(separatedBy: .newlines)
        let receipt = receipt(lines: lines, capturedAt: capturedAt, currencyHint: currencyHint, gate: gate)
        return receipt?.totalMinor == nil ? nil : receipt
    }
}

public extension YapReceiptSpokenSplitEngine {
    /// The split of a photographed receipt by what was said while it was taken. Turns that
    /// `YapOneRoomDeduplicator` found twice count once.
    func split(_ receipt: YapReceipt, turns: [YapTranscriptTurn], gate: YapPY2Gate) -> YapReceiptSplitDecision {
        split(receipt, segments: turns.filter { $0.duplicateOfTurnID == nil }.map(YapReceiptSpokenSegment.init(turn:)), gate: gate)
    }
}

public extension YapReceiptSplitRefusal {
    /// Why, for the user. Says nothing of what is on the receipt.
    var message: String {
        switch self {
        case .locked: return "Privacy Lock is on."
        case .noTotal, .unknownCurrency, .invalidAmount: return "Yap couldn't read this receipt's total."
        case .receiptDoesNotAddUp: return "The items on this receipt don't add up to its total, so Yap won't guess who had what."
        case .nothingSaid: return "Nothing was said about splitting it within 20 seconds of the photo."
        case .unclear, .ambiguousItem, .unclearPerson: return "What was said isn't clear enough to divide money by."
        case .canceled: return "The split was called off."
        case .conflicting: return "Two things were said that don't go together."
        case .unknownSpeaker: return "Someone said “I”, and Yap doesn't know who it was."
        case .peopleUnknown, .headcountMismatch: return "Yap doesn't know who to split it between."
        case .tooManyPeople: return "That's more people than Yap can split between."
        }
    }
}

public extension YapReceiptSplitAssumption {
    var message: String {
        switch self {
        case .peopleNotNamed: return "Not everyone was named."
        case .onlyNamedPeople: return "Shared only by the people who were named."
        case .unclaimedItemsShared: return "Items nobody claimed are shared by everyone."
        case .categoryGuessed: return "Some items were matched by what kind of thing they are."
        case .itemGuessed: return "An item was matched by part of its name."
        case .claimNotOnReceipt: return "Someone had something that isn't on the receipt."
        case .newPerson: return "Someone new was named."
        }
    }
}

public extension YapReceiptSpokenSplit {
    /// `$12.50`, to the unit the currency has.
    func amount(_ minor: Int) -> String {
        let digits = YapCurrencyCatalog.currency(currencyCode)?.minorUnitExponent ?? 2
        let value = Decimal(minor) / pow(Decimal(10), digits)
        return value.formatted(.currency(code: currencyCode).precision(.fractionLength(digits)))
    }

    /// What Share and Copy send.
    var shareText: String {
        ([[merchant ?? "Receipt", amount(totalMinor)].joined(separator: " · ")]
            + shares.map { "\($0.participant): \(amount($0.amountMinor))" }).joined(separator: "\n")
    }
}

// MARK: - The Sensor

public extension YapScreenAwakePolicy {
    /// Whether the proximity sensor is on, all told: for a meeting that lies face down, for one
    /// that is playing, or for a quote that is waiting to be held to the ear. The last never while
    /// something is being recorded, where a hand over the sensor would blank the screen. And for
    /// Raise to Talk, while that is served (`serves`).
    static func usesSensor(
        decision: YapScreenAwakeDecision, isPlaybackAsking: Bool, isTapeWaiting: Bool, isRecording: Bool,
        appActivity: YapAppActivity, isRaiseServed: Bool = false
    ) -> Bool {
        decision.enableProximityDimming || isPlaybackAsking || isRaiseServed
            || (isTapeWaiting && !isRecording && appActivity == .active)
    }
}

// MARK: - Covers From a Mac

public extension YapMacCoverRequest {
    /// For a meeting's cover: how it felt, and a thing to paint. Never its title or a word of it.
    init(mood: YapVibeMood?, style: YapMeetingCoverStyle, seed: UInt64) {
        let motif: String
        switch style {
        case .opticalPrism: motif = "glass prism splitting light"
        case .nocturneHorizon: motif = "receding ridgelines at dusk"
        case .acousticRings: motif = "concentric vinyl grooves"
        case .architecturalLight: motif = "tall planes and falling light"
        case .liquidCaustics: motif = "sunlight through moving water"
        case .botanicalShadow: motif = "leaf shadows on a lit wall"
        }
        self.init(kind: .meetingCover, mood: mood?.rawValue, abstractMotif: motif, seed: seed)
    }
}
