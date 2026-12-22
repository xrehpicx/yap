import Accelerate
import AVFoundation
import Foundation

/// One channel of a recording, as 16 kHz mono samples that are read a stretch at a time.
///
/// A three-hour call is 690 MB for each channel as `[Float]`, and most of the work on a finished
/// recording needs a few seconds of it at once. The samples stay on disk here, and only what is asked
/// for is in memory. Holds no position, so several threads may read at the same time.
struct MeetingAudioTrack: Sendable {
    enum Failure: LocalizedError {
        /// A file is gone, shorter than it was when the recording was opened, or cannot be read.
        case unreadable(String)
        /// An archived recording could not be unpacked to a temporary file.
        case noRoomToUnpack
        /// The temporary file for it could not be hidden from everything else on this Mac.
        case cannotUnpackPrivately

        var errorDescription: String? {
            switch self {
            case .unreadable(let name): "The recording could not be read (\(name))."
            case .noRoomToUnpack: "There is not enough free disk space to open this recording."
            case .cannotUnpackPrivately: "This recording could not be unpacked privately."
            }
        }
    }

    private struct Piece: Sendable {
        let name: String
        let start: Int
        let file: PCM16WAVFile.Recording
        var end: Int { start + file.frames }
    }

    /// Something held open for as long as the track is in use.
    private final class Opened: Sendable {
        let descriptor: Int32
        init(descriptor: Int32) { self.descriptor = descriptor }
        deinit { close(descriptor) }
    }

    private enum Source: Sendable {
        case memory([Float])
        /// The files of one folder, which stays the one that was opened whatever happens to its name.
        case wavFiles([Piece], in: Opened)
        /// 16-bit samples in a file that has no name any more, so nothing is left behind when Yap quits.
        case scratch(Opened)
    }

    static let sampleRate = 16_000
    /// How much is read in one go where the amount does not matter: 4 s, 256 KB.
    static let chunkFrames = 65_536
    /// A compressed recording no longer than this is decoded into memory. It is about as much as one
    /// slice of a long session.
    static let maxDecodedInMemorySeconds = 15.0 * 60

    let count: Int
    private let source: Source
    /// Every sample is multiplied by this when it is read.
    private var gain: Float = 1

    var isEmpty: Bool { count == 0 }
    var durationSeconds: Double { Double(count) / Double(Self.sampleRate) }

    init(samples: [Float]) {
        count = samples.count
        source = .memory(samples)
    }

    private init(count: Int, source: Source) {
        self.count = count
        self.source = source
    }

    /// The sorted 16-bit mono `*.wav` files of one channel, end to end. Nil when there is no such folder
    /// or no audio in it. Throws when there is some that cannot be read: a channel taken for empty
    /// would be archived as such, and its files deleted. Repairs headers a crash left unfinished.
    init?(wavFilesIn directory: URL) throws {
        let descriptor = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else {
            if errno == ENOENT { return nil }
            throw Failure.unreadable(directory.lastPathComponent)
        }
        let folder = Opened(descriptor: descriptor)
        guard let names = Self.names(in: descriptor) else { throw Failure.unreadable(directory.lastPathComponent) }
        var pieces: [Piece] = []
        var total = 0
        // Yap hides what it has not finished writing.
        for name in names.sorted() where !name.hasPrefix(".") && (name as NSString).pathExtension.lowercased() == "wav" {
            let file = try PCM16WAVFile.examine(name, in: descriptor)
            guard file.frames > 0 else { continue }
            pieces.append(Piece(name: name, start: total, file: file))
            total += file.frames
        }
        guard total > 0 else { return nil }
        self.init(count: total, source: .wavFiles(pieces, in: folder))
    }

    /// Everything in an open folder, or nil when it could not be gone through to the end.
    private static func names(in folder: Int32) -> [String]? {
        let copy = openat(folder, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard copy >= 0 else { return nil }
        guard let stream = fdopendir(copy) else {
            close(copy)
            return nil
        }
        defer { closedir(stream) }
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(stream) else { return errno == 0 ? names : nil }
            names.append(withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: MemoryLayout.size(ofValue: $0.pointee)) { String(cString: $0) }
            })
        }
    }

    /// A compressed or imported audio file. A long one is unpacked once, a chunk at a time, to 16-bit
    /// samples on disk (115 MB an hour): a finished recording is gone through several times, and in
    /// parts, and decoding it anew each time would take far longer.
    /// Throws when it cannot be decoded to its end, or there is nothing in it: Yap keeps no empty ones.
    static func decoding(
        _ url: URL, maxInMemorySeconds: Double = maxDecodedInMemorySeconds,
        unlink: (String) -> Int32 = { Darwin.unlink($0) }
    ) throws -> MeetingAudioTrack {
        let unreadable = Failure.unreadable(url.lastPathComponent)
        guard let seconds = MeetingStorageTier.audioDurationSeconds(of: url) else { throw unreadable }
        do {
            if seconds > 0, seconds <= maxInMemorySeconds {
                let samples = try MeetingStorageTier.decodeAudioFileTo16kMono(at: url)
                guard !samples.isEmpty else { throw unreadable }
                return MeetingAudioTrack(samples: samples)
            }
            let scratch = try makeScratch(unlink)
            var total = 0
            try MeetingStorageTier.decodeAudioFileTo16kMono(at: url) { chunk in
                try append(chunk, to: scratch.descriptor)
                total += chunk.count
            }
            guard total > 0 else { throw unreadable }
            return MeetingAudioTrack(count: total, source: .scratch(scratch))
        } catch let failure as Failure {
            throw failure
        } catch {
            Log.info("meeting storage: could not decode \(url.lastPathComponent): \(error.localizedDescription)")
            throw unreadable
        }
    }

    /// The same audio, louder or quieter.
    func scaled(by factor: Float) -> MeetingAudioTrack {
        var copy = self
        copy.gain *= factor
        return copy
    }

    // MARK: Reading

    /// The samples in `range`, or in as much of it as there is.
    func read(_ range: Range<Int>) throws -> [Float] {
        let range = range.clamped(to: 0..<count)
        guard !range.isEmpty else { return [] }
        if case .memory(let samples) = source, gain == 1 {
            return range.count == count ? samples : Array(samples[range])
        }
        return try [Float](unsafeUninitializedCapacity: range.count) { buffer, filled in
            try fill(buffer.baseAddress!, from: range.lowerBound, count: range.count)
            filled = range.count
        }
    }

    /// All of it. Only for a recording that is known to be short.
    func readAll() throws -> [Float] { try read(0..<count) }

    /// Hands `range` (or everything) to `body` in order, `frames` samples at a time and the rest at the
    /// end, each with the position of its first sample. Uses one buffer throughout.
    func forEachChunk(
        in range: Range<Int>? = nil, frames: Int = chunkFrames,
        _ body: (UnsafeBufferPointer<Float>, Int) throws -> Void
    ) throws {
        let range = (range ?? 0..<count).clamped(to: 0..<count)
        guard !range.isEmpty, frames > 0 else { return }
        if case .memory(let samples) = source, gain == 1 {
            try samples.withUnsafeBufferPointer { all in
                for start in stride(from: range.lowerBound, to: range.upperBound, by: frames) {
                    try body(UnsafeBufferPointer(rebasing: all[start..<min(range.upperBound, start + frames)]), start)
                }
            }
            return
        }
        var buffer = [Float](repeating: 0, count: min(frames, range.count))
        for start in stride(from: range.lowerBound, to: range.upperBound, by: frames) {
            let n = min(frames, range.upperBound - start)
            try buffer.withUnsafeMutableBufferPointer { out in
                try fill(out.baseAddress!, from: start, count: n)
                try body(UnsafeBufferPointer(rebasing: out[0..<n]), start)
            }
        }
    }

    /// `start..<(start + count)` has to be within the track.
    private func fill(_ out: UnsafeMutablePointer<Float>, from start: Int, count n: Int) throws {
        switch source {
        case .memory(let samples):
            samples.withUnsafeBufferPointer { out.update(from: $0.baseAddress! + start, count: n) }
        case .scratch(let file):
            try Self.readPCM16(file.descriptor, byteOffset: start * 2, into: out, count: n, name: "unpacked audio")
        case .wavFiles(let pieces, let folder):
            for piece in pieces where piece.start < start + n && piece.end > start {
                let lo = max(start, piece.start), hi = min(start + n, piece.end)
                // Opened for each read: a long call has more files than a process may hold open.
                let (file, info) = try PCM16WAVFile.openPlain(piece.name, in: folder.descriptor)
                defer { close(file) }
                guard info.st_dev == piece.file.device, info.st_ino == piece.file.inode else {
                    throw Failure.unreadable(piece.name)
                }
                try Self.readPCM16(
                    file, byteOffset: PCM16WAVFile.headerSize + (lo - piece.start) * 2,
                    into: out + (lo - start), count: hi - lo, name: piece.name)
            }
        }
        if gain != 1 {
            var factor = gain
            vDSP_vsmul(out, 1, &factor, out, 1, vDSP_Length(n))
        }
    }

    private static func readPCM16(
        _ descriptor: Int32, byteOffset: Int, into out: UnsafeMutablePointer<Float>, count: Int, name: String
    ) throws {
        var scale: Float = 1.0 / 32_768
        try withUnsafeTemporaryAllocation(of: Int16.self, capacity: min(count, 32_768)) { pcm in
            var done = 0
            while done < count {
                let n = min(pcm.count, count - done)
                var bytes = 0
                while bytes < n * 2 {
                    let got = pread(
                        descriptor, UnsafeMutableRawPointer(pcm.baseAddress!) + bytes, n * 2 - bytes,
                        off_t(byteOffset + done * 2 + bytes))
                    if got < 0, errno == EINTR { continue }
                    // Never silence instead: it would be archived, and the recording deleted.
                    guard got > 0 else { throw Failure.unreadable(name) }
                    bytes += got
                }
                vDSP_vflt16(pcm.baseAddress!, 1, out + done, 1, vDSP_Length(n))
                vDSP_vsmul(out + done, 1, &scale, out + done, 1, vDSP_Length(n))
                done += n
            }
        }
    }

    // MARK: Unpacking

    private static func makeScratch(_ unlink: (String) -> Int32) throws -> Opened {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("yap-audio-\(UUID().uuidString)")
        let descriptor = open(url.path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw Failure.noRoomToUnpack }
        let file = Opened(descriptor: descriptor)
        var result: Int32
        repeat { result = unlink(url.path) } while result != 0 && errno == EINTR
        guard result == 0 else {
            // With a name, the sound of a meeting would be left behind for anything to find. The file is
            // still empty here.
            try? FileManager.default.removeItem(at: url)
            throw Failure.cannotUnpackPrivately
        }
        return file
    }

    private static func append(_ chunk: UnsafeBufferPointer<Float>, to descriptor: Int32) throws {
        guard let base = chunk.baseAddress, !chunk.isEmpty else { return }
        var pcm = [Int16](repeating: 0, count: chunk.count)
        for i in 0..<chunk.count {
            // A sample that is not a number becomes silence.
            let value = (base[i] * 32_768).rounded()
            pcm[i] = value.isNaN ? 0 : Int16(max(-32_768, min(32_767, value)))
        }
        try pcm.withUnsafeBytes { raw in
            var written = 0
            while written < raw.count {
                let n = write(descriptor, raw.baseAddress! + written, raw.count - written)
                if n < 0, errno == EINTR { continue }
                guard n > 0 else { throw Failure.noRoomToUnpack }
                written += n
            }
        }
    }
}
