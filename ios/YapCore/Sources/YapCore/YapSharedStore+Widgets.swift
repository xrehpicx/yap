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
        guard let data = try? readFile(named: widgetInteractionURL.lastPathComponent),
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
            try writeFile(data, named: widgetInteractionURL.lastPathComponent)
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
    // Everything here is done in the opened folder (`withSubfolder`). A link in place of it, or
    // of Yap's folder, is not followed: there are no covers then, and none is saved or deleted.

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
        guard let name = YapWidgetArtwork.filename(for: id) else { return false }
        return (try? withSubfolder(YapWidgetArtwork.directoryName) { $0.hasFile(name) }) ?? false
    }

    /// The covers there are copies of, the one used last first.
    func widgetArtworkIDs() -> [String] {
        ((try? withSubfolder(YapWidgetArtwork.directoryName) { Self.widgetArtworkFiles(in: $0) }) ?? []).map(\.id)
    }

    /// Keeps `jpegData` as the widgets' copy of cover `id`, then makes room.
    ///
    /// Refused, and any copy already there removed, when `id` is the artwork of a day whose
    /// cover the computer made from a photo Privacy Lock hides.
    ///
    /// - Parameter privateIDs: those artwork ids. Read from the store when left out.
    @discardableResult
    func saveWidgetArtwork(jpegData: Data, id: String, privateIDs: Set<String>? = nil) -> Bool {
        guard let name = YapWidgetArtwork.filename(for: id) else { return false }
        let privateIDs = privateIDs ?? privateCoverArtworkIDs()
        guard !privateIDs.contains(id) else {
            removeWidgetArtwork(id: id)
            return false
        }
        guard !jpegData.isEmpty, jpegData.count <= YapWidgetArtwork.maxBytes else { return false }
        do {
            let saved: Void? = try withSubfolder(YapWidgetArtwork.directoryName, creating: true) {
                try $0.save(jpegData, as: name, replacingLinks: true)
            }
            guard saved != nil else { return false }
        } catch {
            return false
        }
        pruneWidgetArtwork(keeping: id, privateIDs: privateIDs)
        return true
    }

    /// Marks a copy as just used, which is what making room goes by.
    func touchWidgetArtwork(id: String) {
        guard let name = YapWidgetArtwork.filename(for: id) else { return }
        _ = try? withSubfolder(YapWidgetArtwork.directoryName) { $0.touch(name) }
    }

    func removeWidgetArtwork(id: String) {
        guard let name = YapWidgetArtwork.filename(for: id) else { return }
        _ = try? withSubfolder(YapWidgetArtwork.directoryName) { try $0.removeAll(name) }
    }

    /// Removes every copy of a cover Privacy Lock hides. Returns how many went.
    @discardableResult
    func purgePrivateWidgetArtwork(privateIDs: Set<String>? = nil) -> Int {
        let privateIDs = privateIDs ?? privateCoverArtworkIDs()
        return (try? withSubfolder(YapWidgetArtwork.directoryName) { folder in
            var removed = 0
            for file in Self.widgetArtworkFiles(in: folder) where privateIDs.contains(file.id) {
                try? folder.removeAll(file.name)
                removed += 1
            }
            return removed
        }) ?? 0
    }

    /// Removes what does not belong, every copy of a cover Privacy Lock hides, and then
    /// the copies used longest ago until at most `YapWidgetArtwork.maxImages` and
    /// `maxBytes` are left. `kept` always stays.
    func pruneWidgetArtwork(keeping kept: String? = nil, privateIDs: Set<String>? = nil) {
        let privateIDs = privateIDs ?? privateCoverArtworkIDs()
        _ = try? withSubfolder(YapWidgetArtwork.directoryName) { folder in
            var count = 0
            var bytes = 0
            for file in Self.widgetArtworkFiles(in: folder, removingStrays: true) {
                if privateIDs.contains(file.id) {
                    try? folder.removeAll(file.name)
                    continue
                }
                let fits = count < YapWidgetArtwork.maxImages && bytes + file.bytes <= YapWidgetArtwork.maxBytes
                if file.id == kept || fits {
                    count += 1
                    bytes += file.bytes
                } else {
                    try? folder.removeAll(file.name)
                }
            }
        }
    }

    /// Unpairing: the covers belonged to that computer.
    func clearWidgetArtwork() {
        removeSubfolder(YapWidgetArtwork.directoryName)
    }

    /// The copies in the directory, the one used last first, with the one being kept
    /// counted before any other when making room.
    private static func widgetArtworkFiles(
        in folder: YapDrawerDirectory, removingStrays: Bool = false
    ) -> [(id: String, name: String, used: Date, bytes: Int)] {
        var covers: [(id: String, name: String, used: Date, bytes: Int)] = []
        for file in (try? folder.entries()) ?? [] where !file.name.hasPrefix(".") {
            guard file.isRegularFile, let id = YapWidgetArtwork.id(ofFileNamed: file.name) else {
                // Nothing but covers belongs here, and a link is not one.
                if removingStrays { try? folder.removeAll(file.name) }
                continue
            }
            covers.append((id, file.name, file.modifiedAt, file.byteCount))
        }
        return covers.sorted { $0.used != $1.used ? $0.used > $1.used : $0.id < $1.id }
    }
}
