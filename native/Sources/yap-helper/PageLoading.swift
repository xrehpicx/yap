import AppKit

/// Snapshot view inputs before calling this. The work closure never inherits SwiftUI's main actor.
/// Propagate cancellation so a superseded day/search can stop between files or rows.
enum PageLoading {
    static func run<Value: Sendable>(
        _ work: @escaping @Sendable () -> Value
    ) async -> Value {
        let task = Task.detached(priority: .userInitiated, operation: work)
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }
}

/// Decoded once on a worker and never mutated after publication.
struct CoverAsset: @unchecked Sendable {
    let image: NSImage
    let palette: CoverColorPalette?

    static func load(_ url: URL) -> Self? {
        guard let image = LocalImageGenerator.loadCachedImage(at: url) else { return nil }
        return Self(image: image, palette: CoverColorPalette.loadOrExtract(forImageAt: url))
    }

    static func memory(_ url: URL) -> Self? {
        guard let image = LocalImageGenerator.memoryImage(at: url) else { return nil }
        return Self(image: image, palette: CoverColorPalette.memoryPalette(at: url))
    }
}

/// Only Vibes consumes these reduced documents. Never share them with the transcript reader.
/// Validate each path against the current file, including atomic same-size replacements.
final class VibeTranscriptCache: @unchecked Sendable {
    private final class Entry {
        let modified: Date
        let size: Int
        let inode: UInt64
        let doc: MeetingTranscriptDocument

        init(_ doc: MeetingTranscriptDocument, modified: Date, size: Int, inode: UInt64) {
            self.doc = doc
            self.modified = modified
            self.size = size
            self.inode = inode
        }
    }

    private let entries = NSCache<NSString, Entry>()

    init() {
        entries.countLimit = 256
        entries.totalCostLimit = 24 * 1024 * 1024
    }

    func clear() { entries.removeAllObjects() }

    func document(in dir: URL, encrypted: Bool,
                  read: (URL) -> MeetingTranscriptDocument? = MeetingStore.loadTranscript) -> MeetingTranscriptDocument? {
        let file = dir.appendingPathComponent("transcript.json")
        let path = file.path as NSString
        guard !encrypted, let attrs = try? FileManager.default.attributesOfItem(atPath: file.path),
              let date = attrs[.modificationDate] as? Date, let size = attrs[.size] as? Int,
              let inode = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value else {
            entries.removeObject(forKey: path)
            return nil
        }
        if let hit = entries.object(forKey: path), hit.modified == date, hit.size == size, hit.inode == inode {
            return hit.doc
        }
        guard var doc = read(dir) else { return nil }
        doc.soundEvents = []
        doc.pauseEvents = []
        doc.collab = nil
        for i in doc.speakers.indices { doc.speakers[i].embedding = nil }
        var cost = 1024 + doc.segments.count * MemoryLayout<MeetingSegment>.stride
        for i in doc.segments.indices {
            doc.segments[i].words = []
            cost += doc.segments[i].text.utf8.count + 128
        }
        if !Task.isCancelled {
            entries.setObject(Entry(doc, modified: date, size: size, inode: inode), forKey: path, cost: cost)
        }
        return doc
    }
}

/// Built alongside the session index. Home redraws for hover, playback and recording updates.
struct HomeLibrarySnapshot {
    struct Day {
        let dayKey: Date
        let dateLabel: String
        var sessions: [MeetingSessionRecord]

        var label: String {
            if Calendar.current.isDateInToday(dayKey) { return "Today" }
            if Calendar.current.isDateInYesterday(dayKey) { return "Yesterday" }
            return dateLabel
        }
    }

    private(set) var sessions: [MeetingSessionRecord] = []
    private(set) var groups: [Day] = []
    private(set) var stamps: [String: String] = [:]
    private(set) var completedCount = 0
    private var ambientCounts: [Date: Int] = [:]

    var todayCount: Int { ambientCounts[Calendar.current.startOfDay(for: Date()), default: 0] }

    init(_ records: [MeetingSessionRecord] = [], excluding activeID: String? = nil) {
        guard !records.isEmpty else { return }
        let calendar = Calendar.current, now = Date()
        let dateFormat = DateFormatter()
        dateFormat.dateFormat = "EEE, MMM d"
        var indices: [Date: Int] = [:]
        for record in records {
            let date = record.createdDate
            let day = calendar.startOfDay(for: date ?? .distantPast)
            if record.isAmbient {
                ambientCounts[day, default: 0] += 1
                continue
            }
            guard record.id != activeID, record.status != .recording else { continue }
            sessions.append(record)
            stamps[record.id] = date.map { MeetingFormatting.shortDateTime($0, now: now, calendar: calendar) } ?? ""
            if record.status == .completed { completedCount += 1 }
            if let index = indices[day] {
                groups[index].sessions.append(record)
            } else {
                indices[day] = groups.count
                groups.append(Day(dayKey: day, dateLabel: dateFormat.string(from: day), sessions: [record]))
            }
        }
    }
}
