import Foundation

/// One line as the user's own lips said it. Numbers only: no picture is ever kept.
public struct YapLipPersonalTemplate: Codable, Equatable, Identifiable, Sendable {
    /// A recording is kept at this many frames, however long it was.
    static let frames = 48

    public var id: UUID
    public var phrase: String
    public var engine: YapLipEngineKind
    public var recordedAt: Date
    public var duration: TimeInterval
    /// `frames` rows of eighteen, in `YapLipFeature`'s order.
    public var rows: [[Double]]
    /// The likeliest viseme of each row.
    public var visemes: [YapLipViseme]

    /// `nil` when there is not enough of a line in it, or it is nothing like as long as the
    /// phrase takes to say: the user said something else, or nothing.
    public init?(phrase: String, engine: YapLipEngineKind, utterance: YapLipUtterance, recordedAt: Date = Date()) {
        let phrase = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
        let source = utterance.frames
        guard YapLipPhraseBank.isReadable(phrase), engine != .dualBenchmark,
              source.count >= YapLipDecoder.minimumFrames, let first = source.first, let last = source.last else { return nil }
        let duration = last.timestamp - first.timestamp
        let expected = YapLipLexicon.visemes(for: phrase).reduce(0) { $0 + $1.duration }
        guard duration > expected * 0.4, duration < expected * 4 + 1 else { return nil }

        let steps = YapLipDecoder.Line.resample(source.map(\.features.values), times: source.map(\.timestamp))
        let rows = (0..<Self.frames).map { (index: Int) -> [Double] in
            let step: [Double] = steps[index * (steps.count - 1) / (Self.frames - 1)]
            // Three decimals: finer than either engine measures.
            return step.map { (value: Double) -> Double in (value * 1_000).rounded() / 1_000 }
        }
        id = UUID()
        self.phrase = phrase
        self.engine = engine
        self.recordedAt = recordedAt
        self.duration = duration
        self.rows = rows
        visemes = YapLipVisemeClassifier(engine: engine).distributions(ofValues: rows).map(YapLipVisemeClassifier.likeliest)
    }

    /// What was read from a file is only used when it is whole.
    var isValid: Bool {
        engine != .dualBenchmark && duration > 0 && duration.isFinite && !phrase.isEmpty
            && rows.count == Self.frames
            && rows.allSatisfy { $0.count == YapLipFeature.count && $0.allSatisfy { (0...1).contains($0) } }
    }
}

/// The user's calibration, in one small file in the App Group.
///
/// It stays on this iPhone: it is not synced, and is left out of backups. While Privacy Lock is
/// on nothing is read from it and nothing is added. Erasing it always works.
public final class YapLipCalibrationStore: @unchecked Sendable {
    public static let filename = "lip_calibration_v1.json"
    /// Recordings kept of one phrase by one engine. A newer one takes the oldest one's place.
    static let maximumTakes = 3
    static let maximumTemplates = 160

    /// Ten lines to calibrate with. Together they have every family of sounds in them at least
    /// twice, and all ten take about half a minute to say.
    public static let prompts = [
        "Give me five minutes",
        "We should go home now",
        "I think that works for both",
        "Please bring my coffee",
        "Choose a fresh shirt",
        "Yes she is very busy",
        "Thank you for the good news",
        "What time does the show start",
        "Can you hear the music",
        "Move over there with them"
    ]

    public struct Summary: Equatable, Sendable {
        /// How many recordings there are.
        public var count = 0
        /// The phrases recorded, in the order they were first recorded.
        public var phrases: [String] = []
        public var lastRecordedAt: Date?

        public init(count: Int = 0, phrases: [String] = [], lastRecordedAt: Date? = nil) {
            self.count = count
            self.phrases = phrases
            self.lastRecordedAt = lastRecordedAt
        }

        public var isEmpty: Bool { count == 0 }
    }

    public enum Failure: Error, Equatable {
        case privacyLocked
    }

    private struct File: Codable {
        var version = 1
        var templates: [YapLipPersonalTemplate] = []
    }

    public let url: URL
    private let isPrivacyLocked: @Sendable () -> Bool
    private let lock = NSLock()

    public init(directory: URL, isPrivacyLocked: @escaping @Sendable () -> Bool) {
        url = directory.appendingPathComponent(Self.filename)
        self.isPrivacyLocked = isPrivacyLocked
    }

    /// The calibration that goes with `store`, behind that store's Privacy Lock.
    public convenience init(store: YapSharedStore) {
        self.init(directory: store.containerURL) { store.loadSettings().privacyLockEnabled }
    }

    /// The recordings, the oldest first. None while Privacy Lock is on.
    public func templates() -> [YapLipPersonalTemplate] {
        guard !isPrivacyLocked() else { return [] }
        return lock.withLock { read() }
    }

    public func summary() -> Summary {
        let templates = templates()
        var seen = Set<String>()
        return Summary(
            count: templates.count,
            phrases: templates.map(\.phrase).filter { seen.insert(YapLipPhraseBank.key($0)).inserted },
            lastRecordedAt: templates.map(\.recordedAt).max()
        )
    }

    public func add(_ new: [YapLipPersonalTemplate]) throws {
        guard !isPrivacyLocked() else { throw Failure.privacyLocked }
        guard !new.isEmpty else { return }
        try lock.withLock {
            var templates = read()
            for template in new {
                templates.append(template)
                let key = YapLipPhraseBank.key(template.phrase)
                let takes = templates.indices.filter {
                    templates[$0].engine == template.engine && YapLipPhraseBank.key(templates[$0].phrase) == key
                }
                if takes.count > Self.maximumTakes { templates.remove(at: takes[0]) }
            }
            try write(File(templates: Array(templates.suffix(Self.maximumTemplates))))
        }
    }

    /// "Reset Calibration": the file goes, whatever is in it and whether or not Privacy Lock is
    /// on.
    public func clearAll() throws {
        try lock.withLock {
            guard FileManager.default.fileExists(atPath: url.path) else { return }
            try FileManager.default.removeItem(at: url)
        }
    }

    private func read() -> [YapLipPersonalTemplate] {
        // A file that cannot be read is no calibration. The next one recorded replaces it.
        guard let data = try? Data(contentsOf: url),
              let file = try? JSONDecoder().decode(File.self, from: data), file.version == 1 else { return [] }
        return file.templates.filter(\.isValid)
    }

    private func write(_ file: File) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(file).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        // Again every time: an atomic write puts a new file there.
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var file = url
        try? file.setResourceValues(values)
    }
}
