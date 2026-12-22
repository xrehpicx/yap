import Foundation

// What "When Are You Sharpest?" is worked out from: when Yap was used, how lively the voice
// was, how fast the words came and whether something was saved. Numbers and one of a fixed
// set of names, never a word that was said or typed, a title or what a device is called.

/// What Yap was being used for when a sample was taken.
public enum YapCadenceSource: String, Codable, CaseIterable, Sendable, Hashable {
    case dictation
    case keyboard
    case meeting
    case ambient
    case markMoment
    case shareCapture

    /// How much a sample of this kind counts as a creative capture when nobody says: one
    /// for something deliberately kept, nothing for the rest.
    public var defaultCaptureWeight: Double {
        switch self {
        case .markMoment, .shareCapture: return 1
        case .dictation, .keyboard, .meeting, .ambient: return 0
        }
    }

    /// Typing and speaking run at very different speeds, so each is only ever compared
    /// with itself.
    var isTyped: Bool { self == .keyboard }
}

/// Which kind of device took a sample. Never which one.
public enum YapCadenceDeviceOrigin: String, Codable, CaseIterable, Sendable, Hashable {
    case iphone
    case mac
}

/// One moment of using Yap, as numbers.
///
/// Whatever a sample is made from, the initializer or a file or another device, its
/// numbers go through the same checks: one that is not a finite number is dropped, and one
/// out of range is brought to the nearest end of it. Nothing can be changed afterwards.
public struct YapCadenceSample: Codable, Identifiable, Equatable, Hashable, Sendable {
    public static let vocalEnergyRange: ClosedRange<Double> = 0...1
    public static let wordsPerMinuteRange: ClosedRange<Double> = 10...300
    public static let captureWeightRange: ClosedRange<Double> = 0...5

    /// The same wherever the sample goes, so two devices that swap samples keep one of each.
    public let id: UUID
    public let timestamp: Date
    public let source: YapCadenceSource
    public let deviceOrigin: YapCadenceDeviceOrigin
    /// `nil` when nothing was spoken, or it was not measured.
    public let vocalEnergy: Double?
    /// Typed or spoken. `nil` when it was not measured.
    public let wordsPerMinute: Double?
    public let captureWeight: Double

    /// `captureWeight` left out is the source's own: see `defaultCaptureWeight`.
    public init(
        id: UUID = UUID(),
        timestamp: Date,
        source: YapCadenceSource,
        deviceOrigin: YapCadenceDeviceOrigin,
        vocalEnergy: Double? = nil,
        wordsPerMinute: Double? = nil,
        captureWeight: Double? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.source = source
        self.deviceOrigin = deviceOrigin
        self.vocalEnergy = Self.sanitized(vocalEnergy, to: Self.vocalEnergyRange)
        self.wordsPerMinute = Self.sanitized(wordsPerMinute, to: Self.wordsPerMinuteRange)
        self.captureWeight = Self.sanitized(
            captureWeight ?? source.defaultCaptureWeight, to: Self.captureWeightRange
        ) ?? 0
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try container.decode(UUID.self, forKey: .id),
            timestamp: try container.decode(Date.self, forKey: .timestamp),
            source: try container.decode(YapCadenceSource.self, forKey: .source),
            deviceOrigin: try container.decode(YapCadenceDeviceOrigin.self, forKey: .deviceOrigin),
            vocalEnergy: try container.decodeIfPresent(Double.self, forKey: .vocalEnergy),
            wordsPerMinute: try container.decodeIfPresent(Double.self, forKey: .wordsPerMinute),
            captureWeight: try container.decodeIfPresent(Double.self, forKey: .captureWeight)
        )
    }

    /// Whether the sample says anything about how sharp the moment was, beyond that Yap
    /// was open.
    public var carriesSignal: Bool {
        vocalEnergy != nil || wordsPerMinute != nil || captureWeight > 0
    }

    /// Oldest first, and always the same order for the same samples.
    static func isOrderedBefore(_ lhs: YapCadenceSample, _ rhs: YapCadenceSample) -> Bool {
        if lhs.timestamp != rhs.timestamp { return lhs.timestamp < rhs.timestamp }
        return lhs.id.uuidString < rhs.id.uuidString
    }

    /// One of each `id`, oldest first, the same whatever order they came in.
    static func onePerID(_ samples: [YapCadenceSample]) -> [YapCadenceSample] {
        var kept: [UUID: YapCadenceSample] = [:]
        for sample in samples {
            if let held = kept[sample.id], !sample.isPreferred(over: held) { continue }
            kept[sample.id] = sample
        }
        return kept.values.sorted(by: isOrderedBefore)
    }

    /// Which of two samples with one `id` is kept: the later one, and at the same time the
    /// one whose other fields compare higher. Only two equal samples are neither.
    private func isPreferred(over other: YapCadenceSample) -> Bool {
        if timestamp != other.timestamp { return timestamp > other.timestamp }
        if source != other.source { return source.rawValue > other.source.rawValue }
        if deviceOrigin != other.deviceOrigin { return deviceOrigin.rawValue > other.deviceOrigin.rawValue }
        return other.comparableNumbers.lexicographicallyPrecedes(comparableNumbers)
    }

    /// None of the three can be negative, so what was not measured comes below them all.
    private var comparableNumbers: [Double] {
        [vocalEnergy ?? -1, wordsPerMinute ?? -1, captureWeight]
    }

    private static func sanitized(_ value: Double?, to range: ClosedRange<Double>) -> Double? {
        guard let value, value.isFinite else { return nil }
        return min(max(value, range.lowerBound), range.upperBound)
    }
}
