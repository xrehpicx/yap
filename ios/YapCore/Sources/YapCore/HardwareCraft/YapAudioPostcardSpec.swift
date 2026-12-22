import Foundation

// An audio postcard: up to half a minute of a moment as a short video, with its waveform on
// the chosen hardware deck and its words coming in as they are said. This is everything the
// renderer needs to know, worked out and checked here.

// MARK: - Clip Range

/// The part of a recording a postcard plays: 2 to 30 seconds of it.
public struct YapPostcardClipRange: Equatable, Sendable {
    public static let seconds = 2.0...30.0

    public let startSeconds: Double
    public let endSeconds: Double

    public var durationSeconds: Double { endSeconds - startSeconds }

    /// Keeps the start and moves the end. When the recording ends too soon for that, the
    /// start moves back. `nil` for a recording shorter than a postcard can be.
    ///
    /// - Parameter sourceDuration: how long the recording is, when that is known.
    public init?(startSeconds: Double, endSeconds: Double, sourceDuration: Double? = nil) {
        var start = startSeconds.isFinite ? min(max(startSeconds, 0), YapPlaybackTimeline.longest) : 0
        let asked = endSeconds - start
        var length = asked.isNaN ? Self.seconds.lowerBound : asked
        length = min(max(length, Self.seconds.lowerBound), Self.seconds.upperBound)
        if let sourceDuration {
            guard sourceDuration.isFinite, sourceDuration >= Self.seconds.lowerBound else { return nil }
            // Past the end there is nothing to play, so an end beyond it is the end itself.
            if start + length > sourceDuration {
                length = max(Self.seconds.lowerBound, sourceDuration - start)
                start = sourceDuration - length
            }
        }
        self.startSeconds = start
        self.endSeconds = start + length
    }
}

// MARK: - Waveform

public enum YapPostcardWaveform {
    public static let defaultBarCount = 48
    public static let barCounts = 8...256
    /// Quieter than this at its loudest (about -80 dB), a clip is silence. Its bars are
    /// flat: brought up to full height they would be a drawing of hiss.
    public static let silence = 0.0001

    /// Exactly `barCount` bars for `samples`, each the root mean square of its part of the
    /// clip, with the loudest at 1. A sample that is not a number counts as silence.
    public static func bars(from samples: [Float], barCount: Int = defaultBarCount) -> [Float] {
        let barCount = clamped(barCount)
        guard !samples.isEmpty else { return Array(repeating: 0, count: barCount) }
        let levels = (0..<barCount).map { bar -> Double in
            // With fewer samples than bars, a sample is drawn as several.
            let from = bar * samples.count / barCount
            let to = max(from + 1, (bar + 1) * samples.count / barCount)
            let sum = samples[from..<to].reduce(0.0) { sum, sample in
                sample.isFinite ? sum + Double(sample) * Double(sample) : sum
            }
            return (sum / Double(to - from)).squareRoot()
        }
        guard let loudest = levels.max(), loudest > silence else {
            return Array(repeating: 0, count: barCount)
        }
        return levels.map { Float(min($0 / loudest, 1)) }
    }

    static func clamped(_ barCount: Int) -> Int {
        min(max(barCount, barCounts.lowerBound), barCounts.upperBound)
    }
}

// MARK: - Captions

/// A word, or several said together, and when. In seconds.
public struct YapPostcardWord: Codable, Equatable, Sendable {
    public var text: String
    public var startSeconds: Double
    public var endSeconds: Double

    public init(text: String, startSeconds: Double, endSeconds: Double) {
        self.text = text
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
    }
}

/// The words on screen together. Times are seconds into the clip.
public struct YapPostcardCaptionCue: Codable, Equatable, Sendable {
    /// One to six, each with the time it lights up.
    public let words: [YapPostcardWord]
    public let startSeconds: Double
    public let endSeconds: Double

    public var text: String {
        words.map(\.text).joined(separator: " ")
    }

    fileprivate init(words: [YapPostcardWord]) {
        self.words = words
        startSeconds = words.first?.startSeconds ?? 0
        endSeconds = words.last?.endSeconds ?? 0
    }

    /// Whether a cue read back is one `YapPostcardCaptions` could have made.
    fileprivate func isValid(within duration: Double) -> Bool {
        (1...YapPostcardCaptions.maximumWords).contains(words.count)
            && startSeconds >= 0 && startSeconds <= endSeconds && endSeconds <= duration
    }
}

public enum YapPostcardCaptions {
    public static let maximumWords = 6
    /// A silence this long starts a new cue.
    public static let pause = 0.7

    /// The words said within `range`, a few at a time: a new cue after six, after the end
    /// of a sentence, and after a pause. Cues never overlap.
    ///
    /// - Parameter words: timed from the start of the recording. One that holds several
    ///   words, as a turn without word timings does, is spread evenly over its time.
    public static func cues(for words: [YapPostcardWord], in range: YapPostcardClipRange) -> [YapPostcardCaptionCue] {
        var cues: [YapPostcardCaptionCue] = []
        var current: [YapPostcardWord] = []
        func finish() {
            if !current.isEmpty { cues.append(YapPostcardCaptionCue(words: current)) }
            current = []
        }
        for word in timed(words, in: range) {
            if let last = current.last,
               current.count == maximumWords
                || endsSentence(last.text)
                || word.startSeconds - last.endSeconds >= pause {
                finish()
            }
            current.append(word)
        }
        finish()
        return cues
    }

    /// Single words in the order they are said, in clip time, none beginning before the one
    /// in front of it ends.
    private static func timed(_ words: [YapPostcardWord], in range: YapPostcardClipRange) -> [YapPostcardWord] {
        let single = words
            .filter { $0.startSeconds.isFinite && $0.endSeconds.isFinite }
            .flatMap(split)
            .enumerated()
            .sorted { ($0.element.startSeconds, $0.offset) < ($1.element.startSeconds, $1.offset) }
            .map(\.element)
        var out: [YapPostcardWord] = []
        for word in single {
            // A word cut by an end of the clip is in it when most of it is.
            let middle = (word.startSeconds + word.endSeconds) / 2
            guard middle >= range.startSeconds, middle < range.endSeconds else { continue }
            let earliest = out.last?.endSeconds ?? 0
            let start = max(word.startSeconds - range.startSeconds, earliest)
            let end = min(word.endSeconds - range.startSeconds, range.durationSeconds)
            out.append(YapPostcardWord(text: word.text, startSeconds: start, endSeconds: max(start, end)))
        }
        return out
    }

    private static func split(_ word: YapPostcardWord) -> [YapPostcardWord] {
        let parts = word.text.split(whereSeparator: \.isWhitespace)
        let each = max(0, word.endSeconds - word.startSeconds) / Double(max(1, parts.count))
        return parts.enumerated().map { index, part in
            let start = word.startSeconds + each * Double(index)
            return YapPostcardWord(text: String(part), startSeconds: start, endSeconds: start + each)
        }
    }

    private static func endsSentence(_ word: String) -> Bool {
        let bare = word.reversed().drop { "\"'”’)]".contains($0) }
        return bare.first.map { ".?!…。？！".contains($0) } ?? false
    }
}

// MARK: - Postcard

public enum YapPostcardAspectRatio: String, Codable, CaseIterable, Identifiable, Sendable {
    case square1x1 = "1:1"
    case vertical9x16 = "9:16"
    case landscape16x9 = "16:9"

    public var id: String { rawValue }

    public var pixelWidth: Int {
        self == .landscape16x9 ? 1_920 : 1_080
    }

    public var pixelHeight: Int {
        self == .vertical9x16 ? 1_920 : 1_080
    }
}

/// One postcard, ready to be rendered.
public struct YapAudioPostcardSpec: Identifiable, Codable, Equatable, Sendable {
    public enum Invalid: String, Error, Equatable, Sendable {
        /// The moment's id has something in it that ids do not: a slash, a dot-dot.
        case sourceMomentID = "source_moment_id"
        /// The recording is shorter than two seconds.
        case sourceTooShort = "source_too_short"
    }

    public static let fileExtension = YapCraftExportExtension.mp4

    public let id: UUID
    /// The moment it is from: `YapAmbientEpisode.id`, or a meeting's id in the library.
    public let sourceMomentID: String
    public let startSeconds: Double
    public let endSeconds: Double
    public var aspectRatio: YapPostcardAspectRatio
    public var deckTheme: YapHardwareDeckStyle
    /// Use the paired Mac's recording with the voice isolated, in place of this iPhone's.
    public var useMacIsolatedAudio: Bool
    public private(set) var kineticCaptions: [YapPostcardCaptionCue]
    /// 0 to 1, as many as were asked for.
    public let waveformBars: [Float]
    /// In the Photos library. `false` until the user shares this postcard.
    public private(set) var savedToPhotos: Bool

    /// - Parameters:
    ///   - sourceDuration: how long the recording is, when that is known.
    ///   - words: timed from the start of the recording.
    ///   - samples: the sound of the clip alone, already cut to its range (`YapPostcardClipRange`).
    public init(
        id: UUID = UUID(),
        sourceMomentID: String,
        startSeconds: Double,
        endSeconds: Double,
        sourceDuration: Double? = nil,
        aspectRatio: YapPostcardAspectRatio = .square1x1,
        deckTheme: YapHardwareDeckStyle = .default,
        useMacIsolatedAudio: Bool = false,
        words: [YapPostcardWord] = [],
        samples: [Float] = [],
        barCount: Int = YapPostcardWaveform.defaultBarCount
    ) throws {
        guard YapCraftExportPolicy.isValidSourceID(sourceMomentID) else { throw Invalid.sourceMomentID }
        guard let range = YapPostcardClipRange(
            startSeconds: startSeconds, endSeconds: endSeconds, sourceDuration: sourceDuration
        ) else { throw Invalid.sourceTooShort }
        self.id = id
        self.sourceMomentID = sourceMomentID
        self.startSeconds = range.startSeconds
        self.endSeconds = range.endSeconds
        self.aspectRatio = aspectRatio
        self.deckTheme = deckTheme
        self.useMacIsolatedAudio = useMacIsolatedAudio
        kineticCaptions = YapPostcardCaptions.cues(for: words, in: range)
        waveformBars = YapPostcardWaveform.bars(from: samples, barCount: barCount)
        savedToPhotos = false
    }

    private enum CodingKeys: String, CodingKey {
        case id, sourceMomentID, startSeconds, endSeconds, aspectRatio, deckTheme, useMacIsolatedAudio
        case kineticCaptions, waveformBars, savedToPhotos
    }

    /// A postcard read back is held to what a new one is.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let cues = (try? c.decodeIfPresent([YapPostcardCaptionCue].self, forKey: .kineticCaptions)) ?? []
        let bars = (try? c.decodeIfPresent([Float].self, forKey: .waveformBars)) ?? []
        try self.init(
            id: try c.decode(UUID.self, forKey: .id),
            sourceMomentID: try c.decode(String.self, forKey: .sourceMomentID),
            startSeconds: try c.decode(Double.self, forKey: .startSeconds),
            endSeconds: try c.decode(Double.self, forKey: .endSeconds),
            aspectRatio: (try? c.decodeIfPresent(YapPostcardAspectRatio.self, forKey: .aspectRatio)) ?? .square1x1,
            deckTheme: (try? c.decodeIfPresent(YapHardwareDeckStyle.self, forKey: .deckTheme)) ?? .default,
            useMacIsolatedAudio: (try? c.decodeIfPresent(Bool.self, forKey: .useMacIsolatedAudio)) ?? false,
            // One sample a bar comes out as the bars that went in.
            samples: bars,
            barCount: bars.isEmpty ? YapPostcardWaveform.defaultBarCount : bars.count
        )
        kineticCaptions = cues.filter { $0.isValid(within: durationSeconds) }
        savedToPhotos = (try? c.decodeIfPresent(Bool.self, forKey: .savedToPhotos)) ?? false
    }

    public var durationSeconds: Double { endSeconds - startSeconds }

    /// `<id>.mp4`. Never a path, and nothing in it says what the clip is of.
    public var exportFilename: String {
        YapCraftExportPolicy.filename(for: id, fileExtension: Self.fileExtension)
    }

    /// Marks the postcard as saved to Photos, after the user pressed Share on it. Returns
    /// why not when it may not be.
    @discardableResult
    public mutating func markSavedToPhotos(
        by action: YapCraftShareAction?,
        privacyLockEnabled: Bool
    ) -> YapCraftExportPolicy.Refusal? {
        let refusal = YapCraftExportPolicy.refusal(itemID: id, action: action, privacyLockEnabled: privacyLockEnabled)
        if refusal == nil { savedToPhotos = true }
        return refusal
    }
}
