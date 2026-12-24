import AVFoundation
import Foundation

/// What must not leave a recording with a clip of it: people who muted themselves, and what was
/// said to Yap or by it. On the transcript's clock.
enum RecordingExclusions {
    /// All that is written down. Enough for the words, which were taken out of the transcript once
    /// already, and not proof that nothing else is in the sound: see `ofSound`.
    static func known(in doc: MeetingTranscriptDocument, manifest: [MeetingManifestEvent]) -> [ClosedRange<Double>] {
        let muted = doc.segments.filter(\.isPeerMuted).compactMap { span($0.start, $0.end) }
        if let spans = written(in: doc) { return muted + spans }
        return muted + manifest.compactMap { event in
            switch event {
            case .dictationSpan(let said), .dictationMutedSpan(_, let said):
                return span(said.startSessionSeconds, said.endSessionSeconds)
            case .peerMuteSpan(_, let start, let end): return span(start, end)
            default: return nil
            }
        }
    }

    /// The same for the sound, or nil when it is not certain that every stretch was written down.
    ///
    /// Certain are a transcript that says so itself, and a meeting this Mac recorded alone, whose
    /// recorder notes each stretch as it goes. Not certain are Ambient moments from before they kept
    /// it, also as the meetings some were made into, combined meetings from then, and rooms, whose
    /// transcript may be on another clock than this Mac's notes.
    static func ofSound(in doc: MeetingTranscriptDocument, manifest: [MeetingManifestEvent]) -> [ClosedRange<Double>]? {
        if doc.excludedAudioSpans != nil {
            guard written(in: doc) != nil, doc.collab.map({ $0.role == .host }) ?? true else { return nil }
        } else {
            guard !doc.isAmbient, doc.ambientClockVersion == nil, doc.collab == nil, isRecordedHere(manifest) else { return nil }
        }
        return known(in: doc, manifest: manifest)
    }

    /// Nil too for a list that cannot be read as one.
    private static func written(in doc: MeetingTranscriptDocument) -> [ClosedRange<Double>]? {
        guard let spans = doc.excludedAudioSpans,
              spans.allSatisfy({ $0.count == 2 && $0[0].isFinite && $0[1].isFinite && $0[0] <= $0[1] }) else { return nil }
        return spans.compactMap { span($0[0], $0[1]) }
    }

    /// The microphone's own clock is on what the recorder writes, and on nothing that was put
    /// together from other recordings.
    private static func isRecordedHere(_ manifest: [MeetingManifestEvent]) -> Bool {
        manifest.contains {
            if case .chunkClosed(let chunk) = $0 { chunk.anchors.contains { $0.hostTime != 0 } } else { false }
        }
    }

    private static func span(_ start: Double, _ end: Double) -> ClosedRange<Double>? { end > start ? start...end : nil }

    /// Whether any of `start` to `end` is excluded. Meeting at the edge is not.
    static func touch(_ excluded: [ClosedRange<Double>], _ start: Double, _ end: Double) -> Bool {
        excluded.contains { start < $0.upperBound && end > $0.lowerBound }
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
}

/// The folder of one recording, opened once. Everything is read in that folder by descriptor and no
/// link is followed to it or in it, so what is checked is what is used, whatever is put under the
/// same names meanwhile.
final class RecordingFolder {
    enum Failure: Error, Equatable {
        /// A link, or something else that is not the plain file or folder it should be.
        case refused
        /// The Ambient Vault has it.
        case sealed
    }

    private static let largestSidecar = 512 << 20
    private let folder: Int32

    init(_ session: URL) throws {
        guard let path = NoFollowFile.canonicalPath(session), let folder = NoFollowFile.openFolder(path) else { throw Failure.refused }
        self.folder = folder
        var info = stat()
        guard fstatat(folder, AmbientVault.envelopeFileName, &info, AT_SYMLINK_NOFOLLOW) != 0 else { throw Failure.sealed }
    }

    deinit { close(folder) }

    /// Nil when there is no such file.
    private func read(_ name: String) throws -> Data? {
        switch NoFollowFile.read(name, in: folder, maxBytes: Self.largestSidecar) {
        case .data(let data): return data
        case .missing: return nil
        case .refused, .failed: throw Failure.refused
        }
    }

    func transcript() throws -> MeetingTranscriptDocument? {
        try read("transcript.json").map { try JSONDecoder().decode(MeetingTranscriptDocument.self, from: $0) }
    }

    func summary() throws -> MeetingSessionRecord? {
        try read("summary.json").map { try JSONDecoder().decode(MeetingSessionRecord.self, from: $0) }
    }

    func moments() throws -> [MeetingMoment] {
        try read("moments.json").map { try JSONDecoder().decode([MeetingMoment].self, from: $0) } ?? []
    }

    /// All of it or none: a line that cannot be read may be the one that excludes something.
    func manifest() throws -> [MeetingManifestEvent] {
        guard let data = try read("manifest.jsonl") else { return [] }
        let decoder = JSONDecoder()
        return try data.split(separator: UInt8(ascii: "\n")).map { try decoder.decode(MeetingManifestEvent.self, from: $0) }
    }

    /// The kept sound, or nil when there is none. It has to be used while this folder is held.
    func audio() -> Sound? {
        ["audio.m4a", "audio.wav"].lazy.compactMap { [folder] in NoFollowFile.openRegular($0, in: folder) }.first.flatMap(Sound.init)
    }

    /// An audio file read through the descriptor it was opened with. Its path is not used again.
    final class Sound {
        private let descriptor: Int32
        let file: AVAudioFile

        fileprivate init?(_ descriptor: Int32) {
            guard let file = try? AVAudioFile(forReading: URL(fileURLWithPath: "/dev/fd/\(descriptor)")) else {
                close(descriptor)
                return nil
            }
            self.descriptor = descriptor
            self.file = file
        }

        deinit { close(descriptor) }
    }
}
