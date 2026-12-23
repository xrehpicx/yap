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
        /// The recording is not what it should be: a link, or damaged.
        case unreadable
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

    /// The same clip as it can be taken out: without its sound when nobody can say that all of what
    /// must not be in it was written down. Nil when the recording cannot be read safely.
    func settled() -> TranscriptClip? {
        guard let folder = try? RecordingFolder(session), let manifest = try? folder.manifest() else { return nil }
        guard hasAudio else { return self }
        // One that is gone has no sound either; the drop says so.
        guard let doc = try? folder.transcript(), RecordingExclusions.ofSound(in: doc, manifest: manifest) == nil else { return self }
        return TranscriptClip(session: session, source: source, isAmbient: isAmbient, clock: clock, speaker: speaker, text: text, hasAudio: false)
    }

    /// The same line with the words it has now, without the excluded ones. Nil when it was removed
    /// or redacted since the drag began, or when nothing is left of it.
    func refreshed() -> TranscriptClip? {
        guard let folder = try? RecordingFolder(session) else { return nil }
        return try? refreshed(in: folder)
    }

    private func refreshed(in folder: RecordingFolder) throws -> TranscriptClip? {
        guard let doc = try folder.transcript() else { return nil }
        let excluded = RecordingExclusions.known(in: doc, manifest: try folder.manifest())
        switch source {
        case .turn(let id):
            guard var turn = doc.segments.first(where: { $0.id == id }) else { return nil }
            if Self.reaches(turn, into: excluded) {
                // Which words to leave out is only known of a turn that says when each was said.
                guard Self.isTimed(turn) else { return nil }
                let said = turn.words.filter { !RecordingExclusions.touch(excluded, $0.start, $0.end) }
                turn.text = said.map(\.text).joined(separator: " ")
            }
            return TranscriptClip(turn: turn, speaker: speaker, clock: clock, session: session, isAmbient: isAmbient, hasAudio: hasAudio)
        case .moment(let id):
            guard var moment = try folder.moments().first(where: { $0.id == id }) else { return nil }
            if Self.reaches(moment, of: doc, into: excluded) {
                // Its quote does not say which words were whose, so it goes whole, and a bookmark
                // is nothing else.
                guard !moment.isBookmarkOnly else { return nil }
                moment.sourceQuote = nil
                // Made from the same words. What the user wrote is theirs.
                moment.autoDraft = nil
                moment.finalSummary = nil
            }
            return TranscriptClip(moment: moment, session: session, isAmbient: isAmbient, hasAudio: hasAudio)
        }
    }

    /// By the turn's own times or by those of any of its words. One that takes no time could have
    /// been said anywhere.
    private static func reaches(_ turn: MeetingSegment, into excluded: [ClosedRange<Double>]) -> Bool {
        guard !excluded.isEmpty else { return false }
        // What was said during an excluded stretch can be beside it, in words that were spread. Older
        // transcripts do not say whether theirs were, and a turn without words says nothing.
        let isHeard = !turn.words.isEmpty && turn.words.allSatisfy { $0.isTimed == true }
        let slack = isHeard ? 0 : MeetingASRRunner.longestPieceSeconds
        return !(turn.end > turn.start) || RecordingExclusions.touch(excluded, turn.start - slack, turn.end + slack)
            || turn.words.contains { $0.end > $0.start && RecordingExclusions.touch(excluded, $0.start, $0.end) }
    }

    /// By any of the turns its quote was made of. Those are whole ones, which can reach further than
    /// the moment does.
    private static func reaches(
        _ moment: MeetingMoment, of doc: MeetingTranscriptDocument, into excluded: [ClosedRange<Double>]
    ) -> Bool {
        guard !excluded.isEmpty else { return false }
        let around = doc.segments.filter { $0.end >= moment.windowStart && $0.start <= moment.windowEnd }
        // Without a turn of this transcript to its name, the quote is from the live preview or from
        // an earlier transcript, and nobody knows how its words were timed.
        let isFromHere = around.contains { $0.id == moment.segmentId }
        let slack = isFromHere ? 0 : MeetingASRRunner.longestPieceSeconds
        return RecordingExclusions.touch(excluded, moment.windowStart - slack, moment.windowEnd + slack)
            || around.contains { reaches($0, into: excluded) }
    }

    /// Whether every word has the time the recognizer heard it at, in order, from the turn's
    /// beginning to its end. Times that were worked out from the text look just as good.
    private static func isTimed(_ turn: MeetingSegment) -> Bool {
        guard let first = turn.words.first, let last = turn.words.last,
              turn.words.allSatisfy({ $0.isTimed == true && $0.start.isFinite && $0.end.isFinite && $0.end > $0.start }),
              zip(turn.words, turn.words.dropFirst()).allSatisfy({ $0.start <= $1.start && $0.end <= $1.end }) else { return false }
        // A little off is how recognizers count. Far off is another clock, or words that are missing.
        return abs(first.start - turn.start) < 0.5 && abs(last.end - turn.end) < 0.5
    }

    // MARK: The file, made when it is dropped

    /// The clip as a file, read from the recording as it is now.
    func export() throws -> Data {
        do { return try export(from: RecordingFolder(session)) } catch let error as Failure { throw error } catch
            RecordingFolder.Failure.sealed { throw TranscriptGate.Refusal.sealed } catch {
            // Not passed on: what a decoder says of a damaged file can quote it.
            throw Failure.unreadable
        }
    }

    private func export(from folder: RecordingFolder) throws -> Data {
        guard hasAudio else {
            guard let now = try refreshed(in: folder) else { throw Failure.nothingLeft }
            return Data(now.markdown.utf8)
        }
        guard let doc = try folder.transcript() else { throw Failure.gone }
        let range: ClosedRange<Double>
        switch source {
        case .turn(let id):
            guard let turn = doc.segments.first(where: { $0.id == id }), !turn.isPeerMuted else { throw Failure.gone }
            range = turn.start...max(turn.start, turn.end)
        case .moment(let id):
            guard let moment = try folder.moments().first(where: { $0.id == id }) else { throw Failure.gone }
            range = moment.windowStart...max(moment.windowStart, moment.windowEnd)
        }
        guard let excluded = RecordingExclusions.ofSound(in: doc, manifest: try folder.manifest()), let sound = folder.audio() else {
            throw Failure.noAudio
        }
        let time = AmbientMomentClock(doc: doc, fallbackDuration: 0)
        // A meeting's page plays its file by the transcript's own clock.
        let shift = isAmbient ? time.base + time.audioOffset : 0
        let samples = try RecordingExclusions.kept(of: range, without: excluded).flatMap { span -> [Float] in
            try Self.samples(of: sound.file, from: span.lowerBound - shift, to: span.upperBound - shift)
        }
        guard samples.count >= Int(Recorder.targetSampleRate / 10) else { throw Failure.nothingLeft }
        return DictationAudioStore.wavData(samples)
    }

    /// 16 kHz mono samples, reading no more of the file than asked for: a frame that is only partly
    /// inside is left out.
    private static func samples(of audio: AVAudioFile, from start: Double, to end: Double) throws -> [Float] {
        let rate = audio.processingFormat.sampleRate
        let first = min(audio.length, max(0, AVAudioFramePosition((start * rate).rounded(.up))))
        let last = min(audio.length, max(first, AVAudioFramePosition((end * rate).rounded(.down))))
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
