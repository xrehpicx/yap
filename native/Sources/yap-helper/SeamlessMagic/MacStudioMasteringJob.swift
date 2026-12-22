import CryptoKit
import Foundation

// This Mac's side of `YapOvernightMasteringPlanner.swift` in YapCore, which yap-helper does not link. The types that
// cross the wire have the same fields and the same limits, and the tests of both packages read
// the same JSON. A change to one belongs in the other.

// Overnight mastering: the iPhone decides whether tonight is a good time and what is left to
// do. This Mac runs the jobs in order, each of them once, and sends the results back.

// MARK: - Jobs (wire types)

/// In the order they run: each step works better on what the ones before it made.
enum MacMasteringTask: String, Codable, CaseIterable, Sendable {
    case voiceIsolation
    case fullDiarization
    case moodRibbon
    case fluxDayCover
    case mlxDailyDigest

    /// Works on a whole day rather than on one recording.
    var isPerDay: Bool { self == .fluxDayCover || self == .mlxDailyDigest }

    /// What it needs finished first, for the recording or for every recording of the day.
    var prerequisites: [MacMasteringTask] {
        switch self {
        case .voiceIsolation: return []
        case .fullDiarization: return [.voiceIsolation]
        case .moodRibbon: return [.fullDiarization]
        case .fluxDayCover: return [.moodRibbon]
        case .mlxDailyDigest: return [.fullDiarization]
        }
    }
}

struct MacMasteringJob: Codable, Equatable, Sendable, Identifiable {
    /// The same for the same work: task, subject and checksum of the input.
    var id: String
    var task: MacMasteringTask
    /// Lowest first.
    var priority: Int
    /// `yyyy-MM-dd`.
    var dayKey: String
    /// One recording, or all of the day's.
    var recordingIDs: [String]
    var inputChecksum: String
    /// Jobs of the same manifest that have to be finished first.
    var dependsOn: [String]

    init(
        task: MacMasteringTask,
        priority: Int,
        dayKey: String,
        recordingIDs: [String],
        inputChecksum: String,
        dependsOn: [String]
    ) {
        self.id = Self.id(task: task, subject: task.isPerDay ? dayKey : recordingIDs.first ?? "", inputChecksum: inputChecksum)
        self.task = task
        self.priority = priority
        self.dayKey = dayKey
        self.recordingIDs = recordingIDs
        self.inputChecksum = inputChecksum
        self.dependsOn = dependsOn
    }

    static func id(task: MacMasteringTask, subject: String, inputChecksum: String) -> String {
        "\(task.rawValue)|\(subject)|\(inputChecksum)"
    }

    /// The ID says what the rest of the job says. One that does not was put together wrongly,
    /// and could make other work look finished.
    var isWellFormed: Bool {
        !recordingIDs.isEmpty && !inputChecksum.isEmpty && !dayKey.isEmpty
            && (task.isPerDay || recordingIDs.count == 1)
            && id == Self.id(task: task, subject: task.isPerDay ? dayKey : recordingIDs[0], inputChecksum: inputChecksum)
    }
}

struct MacMasteringManifest: Codable, Equatable, Sendable {
    /// The same for the same jobs.
    var manifestID: String
    var originDeviceID: String
    var createdAt: Double
    var jobs: [MacMasteringJob]

    init(manifestID: String, originDeviceID: String, createdAt: Double, jobs: [MacMasteringJob]) {
        self.manifestID = manifestID
        self.originDeviceID = originDeviceID
        self.createdAt = createdAt
        self.jobs = jobs
    }
}

/// A job the Mac finished. `outputChecksum` is of the file or JSON that comes with it.
struct MacMasteringCompletion: Codable, Equatable, Sendable {
    var jobID: String
    var inputChecksum: String
    var outputChecksum: String
    var completedAt: Double

    init(jobID: String, inputChecksum: String, outputChecksum: String, completedAt: Double) {
        self.jobID = jobID
        self.inputChecksum = inputChecksum
        self.outputChecksum = outputChecksum
        self.completedAt = completedAt
    }
}

// MARK: - Sync-back

struct MacMasteringMark: Codable, Equatable, Sendable, Identifiable {
    var id: String
    var offsetSeconds: Double
    var label: String
    /// Made or changed by hand.
    var isUserEdited: Bool

    init(id: String, offsetSeconds: Double, label: String, isUserEdited: Bool) {
        self.id = id
        self.offsetSeconds = offsetSeconds
        self.label = label
        self.isUserEdited = isUserEdited
    }
}

/// The parts of a recording that both the user and mastering write to.
struct MacMasteredRecordingDetails: Codable, Equatable, Sendable {
    var recordingID: String
    var title: String
    var isTitleUserEdited: Bool
    var marks: [MacMasteringMark]
    /// Marks the user deleted, so that they do not come back.
    var deletedMarkIDs: Set<String>

    init(
        recordingID: String,
        title: String,
        isTitleUserEdited: Bool,
        marks: [MacMasteringMark],
        deletedMarkIDs: Set<String> = []
    ) {
        self.recordingID = recordingID
        self.title = title
        self.isTitleUserEdited = isTitleUserEdited
        self.marks = marks
        self.deletedMarkIDs = deletedMarkIDs
    }
}

enum MacStudioMastering {
    /// The input checksum of a job for a whole day, from its recordings' checksums by ID.
    static func dayChecksum(_ audioChecksums: [String: String]) -> String {
        fingerprint(audioChecksums.map { "\($0.key)=\($0.value)" }.sorted())
    }

    /// FNV-1a, 64 bit: tells one list from another, and is not meant to withstand anyone.
    static func fingerprint(_ parts: [String]) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for part in parts {
            for byte in Array(part.utf8) + [0] {
                hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01b3
            }
        }
        let hex = String(hash, radix: 16)
        return String(repeating: "0", count: 16 - hex.count) + hex
    }

    /// What the recording says after mastering. `current` is read when the result arrives, not
    /// when the job was sent: whatever the user changed during the night counts.
    ///
    /// A title or mark the user wrote stays as it is, a mark they deleted stays deleted, and
    /// no mark is lost because the Mac did not send it back. Doing it twice changes nothing.
    static func merge(
        mastered: MacMasteredRecordingDetails,
        into current: MacMasteredRecordingDetails
    ) -> MacMasteredRecordingDetails {
        guard mastered.recordingID == current.recordingID else { return current }
        var result = current
        if !current.isTitleUserEdited,
           mastered.isTitleUserEdited || !mastered.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            result.title = mastered.title
            result.isTitleUserEdited = mastered.isTitleUserEdited
        }
        var marks: [String: MacMasteringMark] = [:]
        for mark in current.marks { marks[mark.id] = mark }
        for mark in mastered.marks where !current.deletedMarkIDs.contains(mark.id) {
            if marks[mark.id]?.isUserEdited != true { marks[mark.id] = mark }
        }
        result.marks = marks.values.sorted { ($0.offsetSeconds, $0.id) < ($1.offsetSeconds, $1.id) }
        return result
    }
}

// MARK: - Queue

/// The jobs this Mac has been given. It is saved after every change, and a job that was running
/// when the app quit is run again (`recoverAfterRestart`).
struct MacStudioMasteringQueue: Codable, Equatable, Sendable {
    enum State: String, Codable, Sendable {
        case queued
        case running
        case completed
        /// Failed too often. The iPhone asks again the next night, and then it gets new tries.
        case gaveUp
    }

    static let maxAttempts = 3

    private struct Entry: Codable, Equatable, Sendable {
        var job: MacMasteringJob
        var state = State.queued
        var attempts = 0
        var completion: MacMasteringCompletion?
    }

    private var entries: [String: Entry] = [:]
    /// The order the iPhone asked for, across manifests.
    private var order: [String] = []

    func state(of jobID: String) -> State? { entries[jobID]?.state }

    /// Takes in what is new and returns how many jobs there are to run because of it. A job that
    /// was finished before is not run again: its completion is in `completions(for:)`.
    @discardableResult
    mutating func enqueue(_ manifest: MacMasteringManifest) -> Int {
        var added = 0
        // By priority, so a job only ever depends on jobs that are already here.
        for job in manifest.jobs.sorted(by: { ($0.priority, $0.id) < ($1.priority, $1.id) }) {
            guard job.isWellFormed, job.dependsOn.allSatisfy({ entries[$0] != nil && $0 != job.id }) else { continue }
            switch entries[job.id]?.state {
            case nil:
                entries[job.id] = Entry(job: job)
                order.append(job.id)
                added += 1
            case .gaveUp?:
                entries[job.id]?.state = .queued
                entries[job.id]?.attempts = 0
                added += 1
            case .queued?, .running?, .completed?:
                continue
            }
        }
        return added
    }

    /// The next job whose prerequisites are finished. One job runs at a time.
    var nextJob: MacMasteringJob? {
        guard !entries.values.contains(where: { $0.state == .running }) else { return nil }
        for id in order {
            guard let entry = entries[id], entry.state == .queued else { continue }
            if entry.job.dependsOn.allSatisfy({ entries[$0]?.state == .completed }) { return entry.job }
        }
        return nil
    }

    /// - Parameter inputChecksum: worked out from the audio that is actually here.
    /// - Returns: whether to run it. False when it is not its turn, or for other audio.
    mutating func start(_ jobID: String, inputChecksum: String) -> Bool {
        guard let job = nextJob, job.id == jobID, job.inputChecksum == inputChecksum else { return false }
        entries[jobID]?.state = .running
        entries[jobID]?.attempts += 1
        return true
    }

    /// The completion to send along with `output`. Nil when the job was not running.
    mutating func finish(_ jobID: String, output: Data, now: Date) -> MacMasteringCompletion? {
        guard let entry = entries[jobID], entry.state == .running else { return nil }
        let completion = MacMasteringCompletion(
            jobID: jobID,
            inputChecksum: entry.job.inputChecksum,
            outputChecksum: Self.checksum(output),
            completedAt: now.timeIntervalSince1970
        )
        entries[jobID]?.state = .completed
        entries[jobID]?.completion = completion
        return completion
    }

    mutating func fail(_ jobID: String) {
        guard let entry = entries[jobID], entry.state == .running else { return }
        entries[jobID]?.state = entry.attempts >= Self.maxAttempts ? .gaveUp : .queued
    }

    /// Nothing is running after a restart. The try that was cut short counts, so a job that
    /// brings the app down does not do so forever.
    mutating func recoverAfterRestart() {
        for (id, entry) in entries where entry.state == .running { fail(id) }
    }

    /// What is finished of a manifest, to send or to send again.
    func completions(for manifest: MacMasteringManifest) -> [MacMasteringCompletion] {
        manifest.jobs.compactMap { entries[$0.id]?.completion }
    }

    /// SHA-256, in hex.
    static func checksum(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
