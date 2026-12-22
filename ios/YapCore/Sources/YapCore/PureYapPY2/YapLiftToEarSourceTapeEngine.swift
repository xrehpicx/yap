import Foundation

// Hold the iPhone to the ear on a quote, and hear the five seconds it was said in. Which five
// seconds, when they start and when they stop is decided here. The app reads the proximity
// sensor, switches the audio route and plays the file.

/// What the proximity sensor says. Not known is not held.
public enum YapEarSensing: String, CaseIterable, Sendable {
    case held
    case away
    case unknown
}

/// The words the user picked in a saved transcript. Times are seconds from the start of the
/// audio.
public struct YapSourceTapeSelection: Equatable, Sendable {
    public var segmentID: UUID
    public var segmentStart: Double
    /// `nil` when the transcript does not say. A quote then starts with its segment.
    public var segmentEnd: Double?
    public var segmentText: String
    /// Part of `segmentText`. `nil` picks all of it.
    public var quote: String?
    /// Which one, from 0, when the quote is in the segment more than once.
    public var quoteOccurrence: Int

    public init(
        segmentID: UUID, segmentStart: Double, segmentEnd: Double?, segmentText: String = "",
        quote: String? = nil, quoteOccurrence: Int = 0
    ) {
        self.segmentID = segmentID
        self.segmentStart = segmentStart
        self.segmentEnd = segmentEnd
        self.segmentText = segmentText
        self.quote = quote
        self.quoteOccurrence = quoteOccurrence
    }
}

extension YapSourceTapeSelection: YapPrivateDescription {}

/// A piece of the audio, in whole milliseconds so that its length is exact.
public struct YapSourceTapeWindow: Equatable, Sendable {
    public let startMilliseconds: Int
    public let endMilliseconds: Int

    public var durationMilliseconds: Int { endMilliseconds - startMilliseconds }
    public var start: Double { Double(startMilliseconds) / 1_000 }
    public var end: Double { Double(endMilliseconds) / 1_000 }

    /// The sample frames to schedule, for a file at `sampleRate`.
    public func frames(sampleRate: Int) -> Range<Int64>? {
        guard (1...768_000).contains(sampleRate) else { return nil }
        return Int64(startMilliseconds) * Int64(sampleRate) / 1_000 ..< Int64(endMilliseconds) * Int64(sampleRate) / 1_000
    }
}

/// Where the tape is heard. There is no loudspeaker.
public enum YapSourceTapeRoute: String, Sendable {
    /// The app has to switch to it before it starts playing.
    case earpiece
    /// Already private, and left as it is.
    case headphones
}

public enum YapSourceTapeBlock: String, CaseIterable, Sendable {
    /// Privacy Lock, the Vault or Privacy Mute is on, or it is not known whether they are.
    case locked
    /// A call is under way, or it is not known.
    case callActive
    /// A dictation is under way, or it is not known.
    case dictationActive
    /// A car, or an output Yap does not know: others would hear it.
    case routeNotPrivate
    case nothingSelected
    case noAudio
    /// The selection is not in this audio.
    case outsideAudio
}

public enum YapSourceTapeDecision: Equatable, Sendable {
    case ready(YapSourceTapeWindow, YapSourceTapeRoute)
    case blocked(YapSourceTapeBlock)

    public var window: YapSourceTapeWindow? {
        guard case .ready(let window, _) = self else { return nil }
        return window
    }
}

/// Everything the engine looks at, as it is at one moment.
public struct YapSourceTapeInput: Sendable {
    public var ear: YapEarSensing
    public var selection: YapSourceTapeSelection?
    /// Seconds.
    public var audioDuration: Double
    /// Where sound comes out at this moment.
    public var route: YapAudioOutputRoute
    public var gate: YapPY2Gate
    public var isCallActive: Bool?
    public var isDictationActive: Bool?
    /// A clock that never goes back, such as `ProcessInfo.systemUptime`.
    public var uptime: TimeInterval

    public init(
        ear: YapEarSensing, selection: YapSourceTapeSelection?, audioDuration: Double, route: YapAudioOutputRoute,
        gate: YapPY2Gate, isCallActive: Bool?, isDictationActive: Bool?, uptime: TimeInterval
    ) {
        self.ear = ear
        self.selection = selection
        self.audioDuration = audioDuration
        self.route = route
        self.gate = gate
        self.isCallActive = isCallActive
        self.isDictationActive = isDictationActive
        self.uptime = uptime
    }
}

/// Call `update` whenever anything in the input changes, and at `finishesAt`.
///
/// It only plays on a lift: the iPhone was away from the ear while the tape could be played,
/// and now it is held. An iPhone that is at the ear already when a call ends or a lock opens
/// stays silent until it is lifted again.
public struct YapLiftToEarSourceTapeEngine: Sendable {
    public static let tapeMilliseconds = 5_000
    /// Heard before the quote, so that its first word is not cut.
    public static let leadInMilliseconds = 500
    /// Kept free behind a quote that is short enough.
    public static let leadOutMilliseconds = 300
    /// Lifted again within this time, the tape goes on. After it, it starts over.
    public static let resumeWithin: TimeInterval = 8
    static let resumeOverlapMilliseconds = 500

    public enum State: Equatable, Sendable {
        case idle
        /// Waits to be lifted.
        case ready(YapSourceTapeWindow)
        /// `from` and `at` are milliseconds in the audio.
        case playing(YapSourceTapeWindow, from: Int, since: TimeInterval)
        case paused(YapSourceTapeWindow, at: Int, since: TimeInterval)
        case finished(YapSourceTapeWindow)
        case blocked(YapSourceTapeBlock)
    }

    public enum Command: Equatable, Sendable {
        case none
        case play(YapSourceTapeWindow, fromMilliseconds: Int, YapSourceTapeRoute)
        case pause
        /// Stop, and let go of the audio.
        case stop
    }

    public private(set) var state = State.idle
    private var segmentID: UUID?
    private var wasAway = false

    public init() {}

    /// When the tape is over, on the clock of `YapSourceTapeInput.uptime`.
    public var finishesAt: TimeInterval? {
        guard case .playing(let window, let from, let since) = state else { return nil }
        return since + Double(window.endMilliseconds - from) / 1_000
    }

    public mutating func update(_ input: YapSourceTapeInput) -> Command {
        let window: YapSourceTapeWindow, route: YapSourceTapeRoute
        switch Self.decide(input) {
        case .blocked(let reason):
            let command: Command = isLoaded ? .stop : .none
            state = reason == .nothingSelected ? .idle : .blocked(reason)
            segmentID = nil
            wasAway = false
            return command
        case .ready(let planned, let output):
            (window, route) = (planned, output)
        }
        guard input.uptime.isFinite else {
            let command: Command = isLoaded ? .stop : .none
            state = .ready(window)
            wasAway = false
            return command
        }

        // Another quote: whatever was playing is not what is asked for now.
        if segmentID != input.selection?.segmentID || loadedWindow != window {
            let command: Command = isLoaded ? .stop : .none
            segmentID = input.selection?.segmentID
            state = .ready(window)
            if command == .stop {
                wasAway = input.ear == .away
                return command
            }
        }

        if case .playing(_, let from, let since) = state {
            let position = from + Int(min(max(0, input.uptime - since), 60) * 1_000)
            if position >= window.endMilliseconds {
                state = .finished(window)
                wasAway = input.ear == .away
                return .stop
            }
            // Out of the loudspeaker is as bad as away from the ear: the earpiece was lost, or
            // the headphones were taken out.
            guard input.ear == .held, input.route != .builtInSpeaker else {
                state = .paused(window, at: position, since: input.uptime)
                wasAway = input.ear == .away
                return .pause
            }
            return .none
        }

        guard input.ear == .held else {
            wasAway = input.ear == .away
            return .none
        }
        guard wasAway else { return .none }
        wasAway = false
        var from = window.startMilliseconds
        if case .paused(_, let position, let since) = state, (0...Self.resumeWithin).contains(input.uptime - since) {
            from = max(from, position - Self.resumeOverlapMilliseconds)
        }
        state = .playing(window, from: from, since: input.uptime)
        return .play(window, fromMilliseconds: from, route)
    }

    private var isLoaded: Bool {
        switch state {
        case .playing, .paused: return true
        case .idle, .ready, .finished, .blocked: return false
        }
    }

    private var loadedWindow: YapSourceTapeWindow? {
        switch state {
        case .ready(let window), .playing(let window, _, _), .paused(let window, _, _), .finished(let window): return window
        case .idle, .blocked: return nil
        }
    }

    // MARK: - What May Be Played

    /// The tape for this input and where it is to be heard, whether or not the iPhone is held
    /// to the ear. The locks come first: with one on, not even the reason says more.
    public static func decide(_ input: YapSourceTapeInput) -> YapSourceTapeDecision {
        guard input.gate.isOpen else { return .blocked(.locked) }
        guard input.isCallActive == false else { return .blocked(.callActive) }
        guard input.isDictationActive == false else { return .blocked(.dictationActive) }
        let route: YapSourceTapeRoute
        switch input.route {
        case .builtInSpeaker, .builtInReceiver: route = .earpiece
        case .airPods, .bluetoothHeadphones, .wiredHeadphones: route = .headphones
        case .carAudio, .unknown: return .blocked(.routeNotPrivate)
        }
        guard let selection = input.selection else { return .blocked(.nothingSelected) }
        guard YapSeamlessWire.isValidOffset(input.audioDuration), input.audioDuration >= 0.001 else { return .blocked(.noAudio) }
        guard let window = window(for: selection, audioDuration: input.audioDuration) else { return .blocked(.outsideAudio) }
        return .ready(window, route)
    }

    /// Five seconds of the audio with the quote in them, a little before its first word. All
    /// of the audio when it is shorter than that. A longer quote is heard from its beginning.
    /// `nil` when the selection is not in the audio.
    static func window(for selection: YapSourceTapeSelection, audioDuration: Double) -> YapSourceTapeWindow? {
        guard YapSeamlessWire.isValidOffset(audioDuration), YapSeamlessWire.isValidOffset(selection.segmentStart) else { return nil }
        // Rounded down: never past the end of the file.
        let duration = Int(audioDuration * 1_000)
        let segmentStart = Int(selection.segmentStart * 1_000)
        guard segmentStart < duration else { return nil }
        guard duration > tapeMilliseconds else { return YapSourceTapeWindow(startMilliseconds: 0, endMilliseconds: duration) }

        var quoteStart = segmentStart
        var quoteEnd = segmentStart
        if let end = selection.segmentEnd, YapSeamlessWire.isValidOffset(end), end > selection.segmentStart {
            let length = min(Int(end * 1_000), duration) - segmentStart
            let part = quotedPart(of: selection)
            quoteStart += length * part.lowerBound / 1_000
            quoteEnd += length * part.upperBound / 1_000
        }
        var start = quoteStart - leadInMilliseconds
        // The quote fits, but not with the whole lead-in: its end matters more.
        if quoteEnd - quoteStart <= tapeMilliseconds {
            start = min(max(start, quoteEnd + leadOutMilliseconds - tapeMilliseconds), quoteStart)
        }
        start = min(max(0, start), duration - tapeMilliseconds)
        return YapSourceTapeWindow(startMilliseconds: start, endMilliseconds: start + tapeMilliseconds)
    }

    private static let maxTextBytes = 8 * 1_024
    /// Enough of a quote to find it by.
    private static let maxSearchedCharacters = 64

    /// Where in its segment the quote is, in thousandths: people speak evenly enough for that
    /// within one utterance. All of it when the quote is not in there.
    private static func quotedPart(of selection: YapSourceTapeSelection) -> Range<Int> {
        let whole = 0..<1_000
        let text = selection.segmentText
        guard let quote = selection.quote?.trimmingCharacters(in: .whitespacesAndNewlines), !quote.isEmpty,
              text.utf8.count <= maxTextBytes, quote.utf8.count <= maxTextBytes else { return whole }
        let head = String(quote.prefix(maxSearchedCharacters))
        var from = text.startIndex
        var left = max(0, selection.quoteOccurrence)
        var found: Range<String.Index>?
        while let match = text.range(of: head, options: [.caseInsensitive, .diacriticInsensitive], range: from..<text.endIndex) {
            if left == 0 { found = match }
            left -= 1
            guard found == nil, match.upperBound > from else { break }
            from = match.upperBound
        }
        guard let found else { return whole }
        let count = text.count
        let lower = text.distance(from: text.startIndex, to: found.lowerBound)
        let upper = min(count, lower + quote.count)
        return lower * 1_000 / count..<max(lower * 1_000 / count, upper * 1_000 / count)
    }
}
