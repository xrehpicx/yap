import CryptoKit
import Darwin
import Foundation

/// The audio of one queued Ambient slice, moved out of RAM while it waits its turn.
///
/// In Low Power Mode, on a low battery or a hot Mac, slices are captured but not finalized, and
/// raw Float32 audio grows by about 220 MB per channel per hour of speech. Parked audio is PCM16
/// sealed with AES-GCM under a key that exists only in this process's memory: nothing readable
/// reaches the disk, vault or no vault, and after a quit or crash what is left cannot be opened.
/// The file goes when the last reference does, so forgetting a slice erases it.
final class AmbientParkedAudio: @unchecked Sendable {
    struct Samples {
        let primary: [Float]
        let secondary: [Float]?
    }

    let url: URL
    let primaryCount: Int
    let secondaryCount: Int?

    private static let key = SymmetricKey(size: .bits256)
    private static let directoryPrefix = "ambient-queue-"

    static func directory(in root: URL, pid: pid_t = getpid()) -> URL {
        root.appendingPathComponent("\(directoryPrefix)\(pid)", isDirectory: true)
    }

    /// Nil when the audio could not be written; the caller keeps it in RAM then.
    init?(primary: [Float], secondary: [Float]?, root: URL) {
        let directory = Self.directory(in: root)
        let name = UUID().uuidString
        url = directory.appendingPathComponent(name)
        primaryCount = primary.count
        secondaryCount = secondary?.count
        var plain = Data(capacity: (primary.count + (secondary?.count ?? 0)) * 2)
        Self.appendPCM16(primary, to: &plain)
        if let secondary { Self.appendPCM16(secondary, to: &plain) }
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            if let free = AmbientEpisodeSpool.availableCapacity(at: directory),
               free < AmbientEpisodeSpool.minimumFreeBytes + Int64(plain.count) { return nil }
            let box = try AES.GCM.seal(plain, using: Self.key, authenticating: Data(name.utf8))
            guard let sealed = box.combined,
                  FileManager.default.createFile(
                    atPath: url.path, contents: sealed, attributes: [.posixPermissions: 0o600])
            else {
                try? FileManager.default.removeItem(at: url)
                return nil
            }
        } catch {
            return nil
        }
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }

    /// Reads the audio back; nil when the file is gone or was changed.
    func load() -> Samples? {
        guard let sealed = try? Data(contentsOf: url),
              let box = try? AES.GCM.SealedBox(combined: sealed),
              let plain = try? AES.GCM.open(
                box, using: Self.key, authenticating: Data(url.lastPathComponent.utf8)),
              plain.count == (primaryCount + (secondaryCount ?? 0)) * 2
        else { return nil }
        return Samples(
            primary: Self.floats(plain, from: 0, count: primaryCount),
            secondary: secondaryCount.map { Self.floats(plain, from: primaryCount, count: $0) })
    }

    /// Removes what earlier runs left behind. Their keys are gone, so it is only disk space.
    static func sweepLeftovers(in root: URL) {
        let fm = FileManager.default
        for name in (try? fm.contentsOfDirectory(atPath: root.path)) ?? [] where name.hasPrefix(directoryPrefix) {
            guard let pid = pid_t(name.dropFirst(directoryPrefix.count)), pid != getpid(),
                  kill(pid, 0) != 0, errno == ESRCH
            else { continue }
            try? fm.removeItem(at: root.appendingPathComponent(name, isDirectory: true))
        }
    }

    // MARK: - PCM16

    /// The same rounding as `PCM16WAVFile`, and `floats` inverts it exactly, so the finalizer is
    /// handed byte-identical WAVs whether or not a slice was parked.
    private static func appendPCM16(_ samples: [Float], to data: inout Data) {
        let pcm = samples.map { Int16((max(-1, min(1, $0)) * 32767).rounded()) }
        pcm.withUnsafeBytes { data.append(contentsOf: $0) }
    }

    private static func floats(_ data: Data, from start: Int, count: Int) -> [Float] {
        data.withUnsafeBytes { raw in
            let pcm = raw.bindMemory(to: Int16.self)
            return (start..<(start + count)).map { Float(pcm[$0]) / 32767 }
        }
    }
}
