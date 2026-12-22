import Foundation
#if canImport(ImageIO) && canImport(CoreGraphics)
import CoreGraphics
import ImageIO
#endif

// What the widgets need from the shared container that nothing needed before them: whether
// Privacy Lock is on, what their own buttons were last set to, a copy of the paired
// computer's covers that the widget extension can read, and which session is running.

// MARK: - Covers For The Widgets

/// The paired computer's cover art is kept in the app's own Caches, where the widget
/// extension cannot reach. A small copy of each cover goes into `widget-artwork/` in the
/// shared container instead: 360 pixels at most on its longer side, a few dozen kilobytes.
///
/// A cover the computer made from a photo Privacy Lock hides is never copied, and one
/// already there is removed, lock on or off: what is not in the directory cannot be drawn.
public enum YapWidgetArtwork {
    public static let directoryName = "widget-artwork"
    /// No more covers than this are kept. The ones looked at longest ago go first.
    public static let maxImages = 16
    public static let maxBytes = 2 * 1024 * 1024
    /// The longer side of a copy, in pixels.
    public static let maxPixels = 360
    public static let jpegQuality = 0.78

    /// `<id>.jpg`. `nil` for anything that is not an artwork id: it never becomes a path.
    public static func filename(for id: String) -> String? {
        YapArtwork.isValidID(id) ? "\(id).jpg" : nil
    }

    /// The artwork id a file in the directory is named after.
    static func id(ofFileNamed name: String) -> String? {
        guard name.hasSuffix(".jpg") else { return nil }
        let id = String(name.dropLast(4))
        return YapArtwork.isValidID(id) ? id : nil
    }

    #if canImport(ImageIO) && canImport(CoreGraphics)
    /// A cover as the computer sent it, made into the copy the widgets get: upright, at most
    /// `maxPixels` on its longer side, a JPEG at `jpegQuality`. `nil` for anything that is
    /// not an image.
    public static func thumbnailJPEG(from data: Data) -> Data? {
        guard data.count <= YapArtwork.maxBytes,
              let image = YapVisualImageProcessor.decode(data, maxPixel: maxPixels) else { return nil }
        return YapVisualImageProcessor.jpegData(image, quality: jpegQuality)
    }
    #endif
}

private let widgetInteractionLock = NSLock()

public extension YapSharedStore {
    // MARK: - Privacy Lock

    /// Whether Privacy Lock is on. Every widget asks before it reads anything else, and
    /// every button on a widget that copies asks again when it is pressed. Settings that are
    /// there and cannot be read count as on (`loadSettings`).
    func loadPrivacyLockEnabled() -> Bool {
        loadSettings().privacyLockEnabled
    }

    // MARK: - What Was Pressed On A Widget

    private var widgetInteractionURL: URL {
        containerURL.appendingPathComponent("\(YapWidgetInteractionState.storageKey).json", isDirectory: false)
    }

    /// A file that is missing or cannot be read is a widget nobody has pressed yet.
    func loadWidgetInteractionState() -> YapWidgetInteractionState {
        widgetInteractionLock.lock()
        defer { widgetInteractionLock.unlock() }
        guard let data = try? Data(contentsOf: widgetInteractionURL),
              let state = try? JSONDecoder().decode(YapWidgetInteractionState.self, from: data) else {
            return YapWidgetInteractionState()
        }
        return state
    }

    /// Written to its file only. Nothing is told about it: the widget that was pressed is
    /// drawn again by the system, and Yap does not read this.
    @discardableResult
    func saveWidgetInteractionState(_ state: YapWidgetInteractionState) -> Bool {
        widgetInteractionLock.lock()
        defer { widgetInteractionLock.unlock() }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(state) else { return false }
        do {
            try FileManager.default.createDirectory(at: containerURL, withIntermediateDirectories: true)
            try data.write(to: widgetInteractionURL, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    /// A 5m / 10m / 15m pill. Anything else is not a window and changes nothing.
    @discardableResult
    func selectWidgetCatchUpWindow(minutes: Int) -> YapCatchUpWindow? {
        guard let window = YapCatchUpWindow(rawValue: minutes) else { return nil }
        var state = loadWidgetInteractionState()
        state.catchUpWindowOverride = window
        saveWidgetInteractionState(state)
        return window
    }

    /// The Today / 7D / 30D pill: on to the next range.
    @discardableResult
    func cycleWidgetStatsWindow() -> YapWidgetStatsWindow {
        var state = loadWidgetInteractionState()
        let next = (state.statsWindowOverride ?? .today).next
        state.statsWindowOverride = next
        saveWidgetInteractionState(state)
        return next
    }

    /// A Copy button put something on the clipboard: its checkmark shows from `now`.
    func noteWidgetCopy(targetKey: String, now: Date = Date()) {
        var state = loadWidgetInteractionState()
        state.copyFeedback = YapWidgetCopyFeedback(targetKey: targetKey, copiedAt: now)
        saveWidgetInteractionState(state)
    }

    /// What the Quick Catch-Up widget's Copy button copies, worked out when it is pressed.
    /// `nil` with Privacy Lock on, without the turns or the photos being read, and `nil`
    /// when the window is quiet.
    func widgetCatchUpCopyText(
        minutes: Int? = nil,
        includeVisualNotes: Bool = true,
        now: Date = Date()
    ) -> String? {
        guard !loadPrivacyLockEnabled() else { return nil }
        let window = minutes.flatMap(YapCatchUpWindow.init(rawValue:))
            ?? loadWidgetInteractionState().catchUpWindowOverride
            ?? loadSettings().defaultCatchUpWindow
        return YapWidgetSnapshotBuilder.catchUpShareableText(
            turns: loadTurns(),
            visualMoments: includeVisualNotes ? loadVisualMoments() : [],
            window: window,
            privacyLockEnabled: false,
            now: now
        )
    }

    /// The text of one dictation for its Copy button. `nil` with Privacy Lock on, without
    /// the history being read.
    func widgetDictationCopyText(id: UUID) -> String? {
        guard !loadPrivacyLockEnabled() else { return nil }
        return YapWidgetSnapshotBuilder.dictationCopyText(history: loadHistory(), id: id, privacyLockEnabled: false)
    }

    /// The route button on Compute & Sync: Automatic, or This Device Only. With no computer
    /// paired there is nothing to switch between, and nothing is changed.
    @discardableResult
    func toggleWidgetComputeRoute() -> YapComputeMode? {
        guard !loadPairedMacs().isEmpty else { return nil }
        var preference = loadComputePreference()
        // Pressing the button is choosing, which is what answers the offer to use a computer.
        preference.choose(YapWidgetSnapshotBuilder.toggledComputeMode(preference.mode))
        saveComputePreference(preference)
        return preference.mode
    }

    // MARK: - What Is Running

    /// The Yap Ambient control's kind. Read through `isControlActive(_:now:)`, which a
    /// build without that control answers with "off".
    internal static let ambientControlKind = "com.yap-dictate.ios.control.ambient"

    /// Whether Ambient Listening is on, as far as the shared container says.
    func isAmbientListeningActiveForWidgets(now: Date = Date()) -> Bool {
        isControlActive(Self.ambientControlKind, now: now)
    }

    /// What Yap is doing right now, for a widget that shows it: a dictation before a
    /// meeting before Ambient Listening before a warm keyboard voice bridge. `nil` when
    /// nothing is running.
    func activeSessionMode(now: Date = Date()) -> YapLiveSessionMode? {
        YapWidgetSnapshotBuilder.activeMode(
            isDictating: isDictationActive(now: now),
            isMeetingOn: isMeetingActive(now: now),
            isAmbientOn: isAmbientListeningActiveForWidgets(now: now),
            isBridgeWarm: isBridgeWarm(now: now)
        )
    }

    // MARK: - Covers For The Widgets

    /// `widget-artwork/` in the shared container.
    var widgetArtworkDirectory: URL {
        containerURL.appendingPathComponent(YapWidgetArtwork.directoryName, isDirectory: true)
    }

    /// Where the copy of a cover is, whether or not it is there. `nil` for anything that
    /// is not an artwork id.
    func widgetArtworkURL(id: String) -> URL? {
        YapWidgetArtwork.filename(for: id).map {
            widgetArtworkDirectory.appendingPathComponent($0, isDirectory: false)
        }
    }

    func hasWidgetArtwork(id: String) -> Bool {
        widgetArtworkURL(id: id).map { FileManager.default.fileExists(atPath: $0.path) } ?? false
    }

    /// The covers there are copies of, the one used last first.
    func widgetArtworkIDs() -> [String] {
        widgetArtworkFiles().map(\.id)
    }

    /// Keeps `jpegData` as the widgets' copy of cover `id`, then makes room.
    ///
    /// Refused, and any copy already there removed, when `id` is the artwork of a day whose
    /// cover the computer made from a photo Privacy Lock hides.
    ///
    /// - Parameter privateIDs: those artwork ids. Read from the store when left out.
    @discardableResult
    func saveWidgetArtwork(jpegData: Data, id: String, privateIDs: Set<String>? = nil) -> Bool {
        guard let url = widgetArtworkURL(id: id) else { return false }
        let privateIDs = privateIDs ?? privateCoverArtworkIDs()
        guard !privateIDs.contains(id) else {
            try? FileManager.default.removeItem(at: url)
            return false
        }
        guard !jpegData.isEmpty, jpegData.count <= YapWidgetArtwork.maxBytes else { return false }
        do {
            try FileManager.default.createDirectory(at: widgetArtworkDirectory, withIntermediateDirectories: true)
            try jpegData.write(to: url, options: .atomic)
        } catch {
            return false
        }
        pruneWidgetArtwork(keeping: id, privateIDs: privateIDs)
        return true
    }

    /// Marks a copy as just used, which is what making room goes by.
    func touchWidgetArtwork(id: String) {
        guard let url = widgetArtworkURL(id: id) else { return }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
    }

    func removeWidgetArtwork(id: String) {
        guard let url = widgetArtworkURL(id: id) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// Removes every copy of a cover Privacy Lock hides. Returns how many went.
    @discardableResult
    func purgePrivateWidgetArtwork(privateIDs: Set<String>? = nil) -> Int {
        let privateIDs = privateIDs ?? privateCoverArtworkIDs()
        var removed = 0
        for file in widgetArtworkFiles() where privateIDs.contains(file.id) {
            try? FileManager.default.removeItem(at: file.url)
            removed += 1
        }
        return removed
    }

    /// Removes what does not belong, every copy of a cover Privacy Lock hides, and then
    /// the copies used longest ago until at most `YapWidgetArtwork.maxImages` and
    /// `maxBytes` are left. `kept` always stays.
    func pruneWidgetArtwork(keeping kept: String? = nil, privateIDs: Set<String>? = nil) {
        let privateIDs = privateIDs ?? privateCoverArtworkIDs()
        var count = 0
        var bytes = 0
        for file in widgetArtworkFiles(removingStrays: true) {
            if privateIDs.contains(file.id) {
                try? FileManager.default.removeItem(at: file.url)
                continue
            }
            let fits = count < YapWidgetArtwork.maxImages && bytes + file.bytes <= YapWidgetArtwork.maxBytes
            if file.id == kept || fits {
                count += 1
                bytes += file.bytes
            } else {
                try? FileManager.default.removeItem(at: file.url)
            }
        }
    }

    /// Unpairing: the covers belonged to that computer.
    func clearWidgetArtwork() {
        try? FileManager.default.removeItem(at: widgetArtworkDirectory)
    }

    /// The copies in the directory, the one used last first, with the one being kept
    /// counted before any other when making room.
    private func widgetArtworkFiles(removingStrays: Bool = false) -> [(id: String, url: URL, used: Date, bytes: Int)] {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: widgetArtworkDirectory, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]
        ) else { return [] }
        var covers: [(id: String, url: URL, used: Date, bytes: Int)] = []
        for file in files {
            guard let id = YapWidgetArtwork.id(ofFileNamed: file.lastPathComponent) else {
                // Nothing but covers belongs here.
                if removingStrays { try? FileManager.default.removeItem(at: file) }
                continue
            }
            let values = try? file.resourceValues(forKeys: Set(keys))
            covers.append((id, file, values?.contentModificationDate ?? .distantPast, values?.fileSize ?? 0))
        }
        return covers.sorted { $0.used != $1.used ? $0.used > $1.used : $0.id < $1.id }
    }
}
