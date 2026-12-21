import AppKit
import SwiftUI

/// Snapshot view inputs before calling this. The work closure never inherits SwiftUI's main actor.
/// Propagate cancellation so a superseded day/search can stop between files or rows.
enum PageLoading {
    private static let isoDateLock = NSLock()
    private static let isoFormatter = ISO8601DateFormatter()
    private static let isoDateCache: NSCache<NSString, NSDate> = {
        let cache = NSCache<NSString, NSDate>()
        cache.countLimit = 512
        return cache
    }()

    static func parseISO8601Date(_ raw: String) -> Date? {
        guard !raw.isEmpty else { return nil }
        let key = raw as NSString
        if let cached = isoDateCache.object(forKey: key) {
            return cached as Date
        }
        isoDateLock.lock()
        let parsed = isoFormatter.date(from: raw)
        isoDateLock.unlock()
        if let parsed {
            isoDateCache.setObject(parsed as NSDate, forKey: key)
        }
        return parsed
    }

    static func run<Value: Sendable>(
        _ work: @escaping @Sendable () -> Value
    ) async -> Value {
        let task = Task.detached(priority: .userInitiated, operation: work)
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }
}

/// Per-tab visibility observable injected once by reference via `EnvironmentValues.yapTabVisibility`.
/// Because the environment stores the immutable reference rather than changing `Bool` values on the
/// root `EnvironmentValues`, toggling tabs or window occlusion never invalidates unrelated `@Environment`
/// readers (such as `@Environment(\.colorScheme)`) across hundreds of views in the tab.
final class TabVisibilityModel: ObservableObject {
    @Published var isActive: Bool
    @Published var isWindowOnScreen: Bool

    init(isActive: Bool, isWindowOnScreen: Bool) {
        self.isActive = isActive
        self.isWindowOnScreen = isWindowOnScreen
    }
}

private struct YapTabVisibilityKey: EnvironmentKey {
    static let defaultValue: TabVisibilityModel? = nil
}

extension EnvironmentValues {
    var yapTabVisibility: TabVisibilityModel? {
        get { self[YapTabVisibilityKey.self] }
        set { self[YapTabVisibilityKey.self] = newValue }
    }
}

/// Observes `TabVisibilityModel` when hosted inside `IsolatedTabContainer`, falling back to
/// `yapIsActiveTab` / `yapWindowOnScreen` for standalone previews and unit tests.
struct TabVisibilityReader<Content: View>: View {
    @Environment(\.yapTabVisibility) private var model
    @Environment(\.yapIsActiveTab) private var fallbackActive
    @Environment(\.yapWindowOnScreen) private var fallbackOnScreen
    @ViewBuilder let content: (_ isActiveTab: Bool, _ isWindowOnScreen: Bool) -> Content

    var body: some View {
        if let model {
            Observed(model: model, content: content)
        } else {
            content(fallbackActive, fallbackOnScreen)
        }
    }

    private struct Observed: View {
        @ObservedObject var model: TabVisibilityModel
        @ViewBuilder let content: (_ isActiveTab: Bool, _ isWindowOnScreen: Bool) -> Content

        var body: some View {
            content(model.isActive, model.isWindowOnScreen)
        }
    }
}

/// Non-observed per-tab activity box held in `@State` so lifecycle callbacks can check
/// whether the tab is active or dirty without triggering SwiftUI body invalidations on tab switches.
final class TabActivityState {
    var isActive = true
    var isDirty = false
}

/// Zero-size observer that reacts to tab activation transitions without making the
/// enclosing tab view depend on tab visibility inside its own `body`.
struct TabActivityObserver: View {
    var onAppearActive: (() -> Void)? = nil
    let onChange: (Bool) -> Void

    var body: some View {
        TabVisibilityReader { isActiveTab, _ in
            Color.clear
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .onAppear {
                    if isActiveTab {
                        onAppearActive?()
                    }
                }
                .onChange(of: isActiveTab) { _, active in
                    onChange(active)
                }
        }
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
    /// What the library was built from besides the sessions: its stamps say "Today", and the
    /// meeting being recorded is left out of it.
    struct Key: Equatable {
        var day: Date?
        var activeID: String?
    }
    private(set) var key = Key()
    private var ambientCounts: [Date: Int] = [:]

    var todayCount: Int { ambientCounts[Calendar.current.startOfDay(for: Date()), default: 0] }

    init(_ records: [MeetingSessionRecord] = [], excluding activeID: String? = nil) {
        let calendar = Calendar.current, now = Date()
        key = Key(day: calendar.startOfDay(for: now), activeID: activeID)
        guard !records.isEmpty else { return }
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
