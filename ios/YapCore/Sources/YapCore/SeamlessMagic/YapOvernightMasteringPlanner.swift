import Foundation

// Overnight mastering: while the iPhone charges on Wi-Fi, a paired Mac goes over the day's
// recordings again with the models an iPhone has no room for. The iPhone decides whether
// tonight is a good time and what is left to do; the Mac does it and sends the results back.
//
// Every job is named after what it works on, so the same work has the same name on every
// night and on both devices. That is what keeps anything from running twice.
//
// The planner does not know about "This iPhone Only": whoever calls it leaves out recordings
// that may not go to a Mac.

// MARK: - Eligibility

/// A nightly window in minutes after midnight, local time. It may run past midnight; when it
/// starts and ends at the same minute it is the whole day.
public struct YapMasteringQuietHours: Codable, Equatable, Sendable {
    public var startMinute: Int
    public var endMinute: Int

    public init(startMinute: Int, endMinute: Int) {
        self.startMinute = min(max(startMinute, 0), 1439)
        self.endMinute = min(max(endMinute, 0), 1439)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            startMinute: try c.decode(Int.self, forKey: .startMinute),
            endMinute: try c.decode(Int.self, forKey: .endMinute)
        )
    }

    public func contains(minuteOfDay minute: Int) -> Bool {
        if startMinute == endMinute { return true }
        if startMinute < endMinute { return minute >= startMinute && minute < endMinute }
        return minute >= startMinute || minute < endMinute
    }

    public func contains(_ date: Date, calendar: Calendar = .current) -> Bool {
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        return contains(minuteOfDay: (parts.hour ?? 0) * 60 + (parts.minute ?? 0))
    }
}

public struct YapMasteringConditions: Equatable, Sendable {
    public var isPluggedIn: Bool
    public var isOnWiFi: Bool
    public var isPairedMacReachable: Bool
    /// 0...1. iOS says -1 when it does not know, which counts as too low.
    public var batteryLevel: Double
    public var thermalStateNominal: Bool

    public init(
        isPluggedIn: Bool,
        isOnWiFi: Bool,
        isPairedMacReachable: Bool,
        batteryLevel: Double,
        thermalStateNominal: Bool
    ) {
        self.isPluggedIn = isPluggedIn
        self.isOnWiFi = isOnWiFi
        self.isPairedMacReachable = isPairedMacReachable
        self.batteryLevel = batteryLevel
        self.thermalStateNominal = thermalStateNominal
    }
}

/// Why mastering does not start now.
public enum YapMasteringBlocker: String, Codable, Equatable, Sendable, CaseIterable {
    case notPluggedIn
    case notOnWiFi
    case macUnreachable
    case batteryLow
    case tooWarm
    case outsideQuietHours
}

// MARK: - Jobs (wire types)

/// In the order they run: each step works better on what the ones before it made.
public enum YapMasteringTask: String, Codable, CaseIterable, Sendable {
    case voiceIsolation
    case fullDiarization
    case moodRibbon
    case fluxDayCover
    case mlxDailyDigest

    /// Works on a whole day rather than on one recording.
    public var isPerDay: Bool { self == .fluxDayCover || self == .mlxDailyDigest }

    /// What it needs finished first, for the recording or for every recording of the day.
    public var prerequisites: [YapMasteringTask] {
        switch self {
        case .voiceIsolation: return []
        case .fullDiarization: return [.voiceIsolation]
        case .moodRibbon: return [.fullDiarization]
        case .fluxDayCover: return [.moodRibbon]
        case .mlxDailyDigest: return [.fullDiarization]
        }
    }
}

public struct YapMasteringJob: Codable, Equatable, Sendable, Identifiable {
    /// The same for the same work: task, subject and checksum of the input.
    public var id: String
    public var task: YapMasteringTask
    /// Lowest first.
    public var priority: Int
    /// `yyyy-MM-dd`.
    public var dayKey: String
    /// One recording, or all of the day's.
    public var recordingIDs: [String]
    public var inputChecksum: String
    /// Jobs of the same manifest that have to be finished first.
    public var dependsOn: [String]

    public init(
        task: YapMasteringTask,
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

    public static func id(task: YapMasteringTask, subject: String, inputChecksum: String) -> String {
        "\(task.rawValue)|\(subject)|\(inputChecksum)"
    }

    /// The ID says what the rest of the job says. One that does not was put together wrongly,
    /// and could make other work look finished.
    public var isWellFormed: Bool {
        !recordingIDs.isEmpty && !inputChecksum.isEmpty && !dayKey.isEmpty
            && (task.isPerDay || recordingIDs.count == 1)
            && id == Self.id(task: task, subject: task.isPerDay ? dayKey : recordingIDs[0], inputChecksum: inputChecksum)
    }
}

public struct YapMasteringManifest: Codable, Equatable, Sendable {
    /// The same for the same jobs.
    public var manifestID: String
    public var originDeviceID: String
    public var createdAt: Double
    public var jobs: [YapMasteringJob]

    public init(manifestID: String, originDeviceID: String, createdAt: Double, jobs: [YapMasteringJob]) {
        self.manifestID = manifestID
        self.originDeviceID = originDeviceID
        self.createdAt = createdAt
        self.jobs = jobs
    }
}

/// A job the Mac finished. `outputChecksum` is of the file or JSON that comes with it.
public struct YapMasteringCompletion: Codable, Equatable, Sendable {
    public var jobID: String
    public var inputChecksum: String
    public var outputChecksum: String
    public var completedAt: Double

    public init(jobID: String, inputChecksum: String, outputChecksum: String, completedAt: Double) {
        self.jobID = jobID
        self.inputChecksum = inputChecksum
        self.outputChecksum = outputChecksum
        self.completedAt = completedAt
    }
}

// MARK: - Ledger

/// What has been mastered, for good. Kept on disk by whoever owns it.
public struct YapMasteringLedger: Codable, Equatable, Sendable {
    public enum Outcome: String, Equatable, Sendable {
        case recorded
        /// It was finished before. The first result stands and this one is to be dropped.
        case alreadyCompleted
        /// What arrived is not what the Mac made. Nothing is recorded, so it is asked for again.
        case checksumMismatch
        /// For another job, or for an earlier version of the recording.
        case wrongInput
    }

    public private(set) var completions: [String: YapMasteringCompletion] = [:]

    public init() {}

    public func isCompleted(_ jobID: String) -> Bool { completions[jobID] != nil }

    /// - Parameter receivedChecksum: worked out here, from what actually arrived.
    public mutating func record(
        _ completion: YapMasteringCompletion,
        for job: YapMasteringJob,
        receivedChecksum: String
    ) -> Outcome {
        guard completion.jobID == job.id, completion.inputChecksum == job.inputChecksum else { return .wrongInput }
        guard completions[job.id] == nil else { return .alreadyCompleted }
        guard !receivedChecksum.isEmpty, completion.outputChecksum == receivedChecksum else { return .checksumMismatch }
        completions[job.id] = completion
        return .recorded
    }
}

// MARK: - Planner

/// One of the day's recordings, as far as planning needs to know it.
public struct YapMasteringRecording: Equatable, Sendable {
    public var id: String
    /// `yyyy-MM-dd`.
    public var dayKey: String
    public var startedAt: Double
    public var durationSeconds: Double
    /// Of the audio. A recording that was cut or restored gets a new one and is mastered again.
    public var audioChecksum: String
    /// Still being recorded, or not put away yet.
    public var isInProgress: Bool

    public init(
        id: String,
        dayKey: String,
        startedAt: Double,
        durationSeconds: Double,
        audioChecksum: String,
        isInProgress: Bool = false
    ) {
        self.id = id
        self.dayKey = dayKey
        self.startedAt = startedAt
        self.durationSeconds = durationSeconds
        self.audioChecksum = audioChecksum
        self.isInProgress = isInProgress
    }
}

public enum YapOvernightMasteringPlanner {
    public static let minimumBatteryLevel = 0.35

    /// Everything that stands in the way now. Empty means go.
    public static func blockers(
        _ conditions: YapMasteringConditions,
        quietHours: YapMasteringQuietHours? = nil,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> [YapMasteringBlocker] {
        var blockers: [YapMasteringBlocker] = []
        if !conditions.isPluggedIn { blockers.append(.notPluggedIn) }
        if !conditions.isOnWiFi { blockers.append(.notOnWiFi) }
        if !conditions.isPairedMacReachable { blockers.append(.macUnreachable) }
        // Written so that a level that is not a number is too low as well.
        if !(conditions.batteryLevel >= minimumBatteryLevel) { blockers.append(.batteryLow) }
        if !conditions.thermalStateNominal { blockers.append(.tooWarm) }
        if let quietHours, !quietHours.contains(now, calendar: calendar) { blockers.append(.outsideQuietHours) }
        return blockers
    }

    public static func isEligible(
        _ conditions: YapMasteringConditions,
        quietHours: YapMasteringQuietHours? = nil,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> Bool {
        blockers(conditions, quietHours: quietHours, now: now, calendar: calendar).isEmpty
    }

    /// What is left to do, most recent day first and within a day in the order of the tasks.
    /// Nil when everything is done.
    ///
    /// A day with a recording still under way gets no cover and no digest yet: they are about
    /// the whole day and would have to be made again.
    public static func manifest(
        recordings: [YapMasteringRecording],
        ledger: YapMasteringLedger,
        originDeviceID: String,
        now: Date
    ) -> YapMasteringManifest? {
        var seen = Set<String>()
        let unique = recordings.filter { seen.insert($0.id).inserted }
        let days = Dictionary(grouping: unique, by: \.dayKey).sorted { $0.key > $1.key }
        var jobs: [YapMasteringJob] = []

        for (dayKey, all) in days {
            let ready = all
                .filter { !$0.isInProgress && $0.durationSeconds > 0 && !$0.audioChecksum.isEmpty }
                .sorted { ($0.startedAt, $0.id) < ($1.startedAt, $1.id) }
            guard !ready.isEmpty else { continue }
            let isDayOver = !all.contains(where: \.isInProgress)
            let checksum = Self.dayChecksum(Dictionary(uniqueKeysWithValues: ready.map { ($0.id, $0.audioChecksum) }))

            for task in YapMasteringTask.allCases {
                func pending(_ ids: [String]) -> [String] { ids.filter { !ledger.isCompleted($0) } }
                func add(_ job: YapMasteringJob) {
                    if !ledger.isCompleted(job.id) { jobs.append(job) }
                }
                if task.isPerDay {
                    guard isDayOver else { continue }
                    add(YapMasteringJob(
                        task: task, priority: jobs.count, dayKey: dayKey,
                        recordingIDs: ready.map(\.id), inputChecksum: checksum,
                        dependsOn: pending(task.prerequisites.flatMap { step in
                            ready.map { YapMasteringJob.id(task: step, subject: $0.id, inputChecksum: $0.audioChecksum) }
                        })
                    ))
                } else {
                    for recording in ready {
                        add(YapMasteringJob(
                            task: task, priority: jobs.count, dayKey: dayKey,
                            recordingIDs: [recording.id], inputChecksum: recording.audioChecksum,
                            dependsOn: pending(task.prerequisites.map {
                                YapMasteringJob.id(task: $0, subject: recording.id, inputChecksum: recording.audioChecksum)
                            })
                        ))
                    }
                }
            }
        }
        guard !jobs.isEmpty else { return nil }
        return YapMasteringManifest(
            manifestID: fingerprint([originDeviceID] + jobs.map(\.id)),
            originDeviceID: originDeviceID,
            createdAt: now.timeIntervalSince1970,
            jobs: jobs
        )
    }

    /// The input checksum of a job for a whole day, from its recordings' checksums by ID.
    public static func dayChecksum(_ audioChecksums: [String: String]) -> String {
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
}

// MARK: - Sync-back

public struct YapMasteringMark: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var offsetSeconds: Double
    public var label: String
    /// Made or changed by hand.
    public var isUserEdited: Bool

    public init(id: String, offsetSeconds: Double, label: String, isUserEdited: Bool) {
        self.id = id
        self.offsetSeconds = offsetSeconds
        self.label = label
        self.isUserEdited = isUserEdited
    }
}

/// The parts of a recording that both the user and mastering write to.
public struct YapMasteredRecordingDetails: Codable, Equatable, Sendable {
    public var recordingID: String
    public var title: String
    public var isTitleUserEdited: Bool
    public var marks: [YapMasteringMark]
    /// Marks the user deleted, so that they do not come back.
    public var deletedMarkIDs: Set<String>

    public init(
        recordingID: String,
        title: String,
        isTitleUserEdited: Bool,
        marks: [YapMasteringMark],
        deletedMarkIDs: Set<String> = []
    ) {
        self.recordingID = recordingID
        self.title = title
        self.isTitleUserEdited = isTitleUserEdited
        self.marks = marks
        self.deletedMarkIDs = deletedMarkIDs
    }
}

public extension YapOvernightMasteringPlanner {
    /// What the recording says after mastering. `current` is read when the result arrives, not
    /// when the job was sent: whatever the user changed during the night counts.
    ///
    /// A title or mark the user wrote stays as it is, a mark they deleted stays deleted, and
    /// no mark is lost because the Mac did not send it back. Doing it twice changes nothing.
    static func merge(
        mastered: YapMasteredRecordingDetails,
        into current: YapMasteredRecordingDetails
    ) -> YapMasteredRecordingDetails {
        guard mastered.recordingID == current.recordingID else { return current }
        var result = current
        if !current.isTitleUserEdited,
           mastered.isTitleUserEdited || !mastered.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            result.title = mastered.title
            result.isTitleUserEdited = mastered.isTitleUserEdited
        }
        var marks: [String: YapMasteringMark] = [:]
        for mark in current.marks { marks[mark.id] = mark }
        for mark in mastered.marks where !current.deletedMarkIDs.contains(mark.id) {
            if marks[mark.id]?.isUserEdited != true { marks[mark.id] = mark }
        }
        result.marks = marks.values.sorted { ($0.offsetSeconds, $0.id) < ($1.offsetSeconds, $1.id) }
        return result
    }
}
