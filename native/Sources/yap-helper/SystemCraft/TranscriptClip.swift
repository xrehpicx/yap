import AVFoundation
import FluidAudio
import Foundation

/// One line of a saved recording, or one moment of it, as something that can be dragged out of Yap.
struct TranscriptClip: Equatable, Sendable {
    enum Source: Equatable, Sendable {
        case turn(id: String)
        case moment(id: String)
    }

    enum Failure: Error, Equatable {
        /// It is not in the recording any more, or was redacted since.
        case gone
        case noAudio
        /// All of it is redacted, or was never for the recording.
        case nothingLeft
        case unsafeDestination
        case notWritten
    }

    let session: URL
    let source: Source
    let isAmbient: Bool
    let clock: String
    let speaker: String
    let text: String
    let hasAudio: Bool

    /// Nil for a line there is nothing to take from: a redacted one, or one still being heard.
    init?(
        turn: MeetingSegment, speaker: String, clock: String, session: URL, isAmbient: Bool, hasAudio: Bool
    ) {
        let text = turn.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !turn.isPeerMuted, !turn.isProvisional, !text.isEmpty else { return nil }
        self.init(session: session, source: .turn(id: turn.id), isAmbient: isAmbient, clock: clock, speaker: speaker, text: text, hasAudio: hasAudio)
    }

    init?(moment: MeetingMoment, session: URL, isAmbient: Bool, hasAudio: Bool) {
        let quote = MeetingStore.oneLine(moment.sourceQuote ?? "")
        let note = moment.displayNote
        self.init(
            session: session, source: .moment(id: moment.id), isAmbient: isAmbient, clock: moment.clockLabel,
            speaker: moment.speakerNames.joined(separator: ", "),
            text: quote.isEmpty || quote == note ? note : "\(note)\n\(quote)", hasAudio: hasAudio)
    }

    private init(
        session: URL, source: Source, isAmbient: Bool, clock: String, speaker: String, text: String, hasAudio: Bool
    ) {
        self.session = session
        self.source = source
        self.isAmbient = isAmbient
        self.clock = clock
        self.speaker = speaker
        self.text = text
        self.hasAudio = hasAudio
    }

    var plainText: String { speaker.isEmpty ? "[\(clock)] \(text)" : "[\(clock)] \(speaker): \(text)" }

    var markdown: String {
        let quoted = text.split(separator: "\n", omittingEmptySubsequences: false).map { "> \($0)" }.joined(separator: "\n")
        return "**\(speaker.isEmpty ? clock : "\(speaker) · \(clock)")**\n\n\(quoted)\n"
    }

    /// Says when, and neither who nor what.
    var fileName: String { "Yap \(clock.replacingOccurrences(of: ":", with: "-")).\(hasAudio ? "wav" : "md")" }

    /// The same line with the words it has now, without the excluded ones. Nil when it was removed
    /// or redacted since the drag began, or when nothing is left of it.
    func refreshed() -> TranscriptClip? {
        guard let doc = MeetingStore.loadTranscript(in: session) else { return nil }
        return refreshed(from: doc, excluded: Self.excludedSpans(of: doc, manifest: MeetingStore.readManifest(in: session)))
    }

    private func refreshed(from doc: MeetingTranscriptDocument, excluded: [ClosedRange<Double>]) -> TranscriptClip? {
        switch source {
        case .turn(let id):
            guard var turn = doc.segments.first(where: { $0.id == id }),
                  !Self.kept(of: turn.start...turn.end, without: excluded).isEmpty else { return nil }
            let said = turn.words.filter { word in !excluded.contains { $0.contains((word.start + word.end) / 2) } }
            if said.count < turn.words.count { turn.text = said.map(\.text).joined(separator: " ") }
            return TranscriptClip(turn: turn, speaker: speaker, clock: clock, session: session, isAmbient: isAmbient, hasAudio: hasAudio)
        case .moment(let id):
            guard var moment = MeetingStore.loadMoments(in: session).first(where: { $0.id == id }) else { return nil }
            // Its quote does not say which words were whose, so it goes whole.
            let window = moment.windowStart...max(moment.windowStart, moment.windowEnd)
            if excluded.contains(where: { $0.overlaps(window) }) {
                moment.sourceQuote = nil
                // Made from the same words. What the user wrote is theirs.
                moment.autoDraft = nil
                moment.finalSummary = nil
            }
            return TranscriptClip(moment: moment, session: session, isAmbient: isAmbient, hasAudio: hasAudio)
        }
    }

    // MARK: The file, made when it is dropped

    /// The clip as a file, read from the recording as it is now.
    func export() throws -> Data {
        guard let doc = MeetingStore.loadTranscript(in: session) else { throw Failure.gone }
        let range: ClosedRange<Double>
        var gaps: [ClosedRange<Double>] = []
        switch source {
        case .turn(let id):
            guard let turn = doc.segments.first(where: { $0.id == id }), !turn.isPeerMuted else { throw Failure.gone }
            range = turn.start...turn.end
            if isAmbient { gaps = Self.unheard(in: turn) }
        case .moment(let id):
            guard let moment = MeetingStore.loadMoments(in: session).first(where: { $0.id == id }) else { throw Failure.gone }
            range = moment.windowStart...max(moment.windowStart, moment.windowEnd)
            if isAmbient { gaps = Self.unheard(in: range, of: doc) }
        }
        let excluded = Self.excludedSpans(of: doc, manifest: MeetingStore.readManifest(in: session)) + gaps
        guard hasAudio else {
            guard let now = refreshed(from: doc, excluded: excluded) else { throw Failure.nothingLeft }
            return Data(now.markdown.utf8)
        }
        let time = AmbientMomentClock(doc: doc, fallbackDuration: 0)
        // A meeting's page plays its file by the transcript's own clock.
        let shift = isAmbient ? time.base + time.audioOffset : 0
        let samples = try Self.kept(of: range, without: excluded).flatMap { span -> [Float] in
            try Self.samples(in: session, from: span.lowerBound - shift, to: span.upperBound - shift)
        }
        guard samples.count >= Int(Recorder.targetSampleRate / 10) else { throw Failure.nothingLeft }
        return DictationAudioStore.wavData(samples)
    }

    /// What must not be in a clip, on the transcript's clock: people who muted themselves, and what
    /// was said to Yap or by it.
    static func excludedSpans(of doc: MeetingTranscriptDocument, manifest: [MeetingManifestEvent]) -> [ClosedRange<Double>] {
        func span(_ start: Double, _ end: Double) -> ClosedRange<Double>? { end > start ? start...end : nil }
        return doc.segments.filter(\.isPeerMuted).compactMap { span($0.start, $0.end) }
            + manifest.compactMap { event in
                switch event {
                case .dictationSpan(let said), .dictationMutedSpan(_, let said):
                    return span(said.startSessionSeconds, said.endSessionSeconds)
                case .peerMuteSpan(_, let start, let end): return span(start, end)
                default: return nil
                }
            }
    }

    /// Ambient leaves a dictation out of the transcript and does not say where it was. So a stretch
    /// in the middle of a turn without a word in it is left out too.
    static func unheard(in turn: MeetingSegment) -> [ClosedRange<Double>] {
        unheard(in: turn.start...turn.end, words: turn.words.map { ($0.start, $0.end) })
    }

    private static func unheard(in range: ClosedRange<Double>, of doc: MeetingTranscriptDocument) -> [ClosedRange<Double>] {
        unheard(in: range, words: doc.segments.filter { !$0.isPeerMuted && $0.end > range.lowerBound && $0.start < range.upperBound }
            .flatMap { $0.words.isEmpty ? [($0.start, $0.end)] : $0.words.map { ($0.start, $0.end) } })
    }

    private static let breath = 0.25

    private static func unheard(in range: ClosedRange<Double>, words: [(Double, Double)]) -> [ClosedRange<Double>] {
        guard !words.isEmpty else { return [] }
        var gaps: [ClosedRange<Double>] = []
        var heardUntil = range.lowerBound - breath
        for (start, end) in words.sorted(by: { $0.0 < $1.0 }) + [(range.upperBound + breath, range.upperBound + breath)] {
            if start - heardUntil > 1 { gaps.append((heardUntil + breath)...(start - breath)) }
            heardUntil = max(heardUntil, end)
        }
        return gaps
    }

    /// What is left of `range`.
    static func kept(of range: ClosedRange<Double>, without excluded: [ClosedRange<Double>]) -> [ClosedRange<Double>] {
        var left: [ClosedRange<Double>] = []
        var from = range.lowerBound
        for span in excluded.sorted(by: { $0.lowerBound < $1.lowerBound }) where span.upperBound > from {
            guard span.lowerBound < range.upperBound else { break }
            if span.lowerBound > from { left.append(from...span.lowerBound) }
            from = span.upperBound
        }
        if from < range.upperBound { left.append(from...range.upperBound) }
        return left
    }

    /// 16 kHz mono samples of the kept recording, reading no more of it than asked for.
    private static func samples(in session: URL, from start: Double, to end: Double) throws -> [Float] {
        let file = ["audio.m4a", "audio.wav"].map(session.appendingPathComponent).first { url in
            var info = stat()
            return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
        }
        guard let file, let audio = try? AVAudioFile(forReading: file) else { throw Failure.noAudio }
        let rate = audio.processingFormat.sampleRate
        let first = min(audio.length, max(0, AVAudioFramePosition(start * rate)))
        let last = min(audio.length, max(first, AVAudioFramePosition(end * rate)))
        guard last > first else { return [] }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: AVAudioFrameCount(last - first)) else {
            throw Failure.noAudio
        }
        audio.framePosition = first
        do {
            try audio.read(into: buffer, frameCount: AVAudioFrameCount(last - first))
            return try AudioConverter().resampleBuffer(buffer)
        } catch {
            throw Failure.noAudio
        }
    }

    // MARK: Writing it

    /// Makes the file the receiver asked for, and only makes it: nothing that has the name already,
    /// a link included, is written to, and no link is followed on the way. `isAllowed` is asked once
    /// more when all of it is written; what must not stay is taken away again.
    static func write(_ data: Data, to destination: URL, isAllowed: () -> Bool) throws {
        guard let path = NoFollowFile.canonicalPath(destination), let (folder, name) = NoFollowFile.split(path),
              let directory = NoFollowFile.openFolder(folder)
        else { throw Failure.unsafeDestination }
        defer { close(directory) }
        let file = openat(directory, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw errno == EEXIST || errno == ELOOP ? Failure.unsafeDestination : Failure.notWritten }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
        } catch {
            unlinkat(directory, name, 0)
            throw Failure.notWritten
        }
        guard isAllowed() else {
            unlinkat(directory, name, 0)
            throw TranscriptGate.Refusal.locked
        }
    }
}
