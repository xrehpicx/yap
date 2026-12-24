import Foundation

// What the full-screen viewer and the photo grid go by, and nothing that draws: which moments a
// swipe goes through, where a picture sits, what a finger may begin, when a clip may be heard,
// and what the line over the picture says.

// MARK: - Which Moments

/// What the viewer goes through, by where it was opened from.
public enum YapMomentScope: Equatable, Sendable {
    /// `yyyy-MM-dd`, counted in the calendar that is passed along.
    case day(String)
    case meeting(UUID)
    case all
    /// Those taken with the iPhone locked. One behind a lock of its own does not say where it is from.
    case whileLocked
    case single(UUID)

    private func holds(_ moment: YapVisualMoment, calendar: Calendar) -> Bool {
        switch self {
        case .day(let key): return YapVibesDates.dayKey(for: moment.capturedAt, calendar: calendar) == key
        case .meeting(let id): return moment.meetingId == id
        case .all: return true
        case .whileLocked: return moment.capturedWhileLocked && !moment.isLocked
        case .single(let id): return moment.id == id
        }
    }

    /// The moments in it, in the order they were taken, whatever order they come in.
    public func ordered(_ moments: [YapVisualMoment], calendar: Calendar) -> [UUID] {
        Self.chronological(moments.filter { holds($0, calendar: calendar) }).map(\.id)
    }

    static func chronological(_ moments: [YapVisualMoment]) -> [YapVisualMoment] {
        moments.sorted {
            $0.capturedAt != $1.capturedAt ? $0.capturedAt < $1.capturedAt : $0.id.uuidString < $1.id.uuidString
        }
    }

    /// What is shown once `id` is gone: the next one, or the one before the last. `nil` when it was
    /// the only one.
    public static func neighbour(afterRemoving id: UUID, in order: [UUID]) -> UUID? {
        guard let index = order.firstIndex(of: id) else { return order.first }
        if index + 1 < order.count { return order[index + 1] }
        return index > 0 ? order[index - 1] : nil
    }

    /// The moments that are ready while `id` is shown: itself, and the one on either side.
    public static func preheat(around id: UUID, in order: [UUID]) -> [UUID] {
        guard let index = order.firstIndex(of: id) else { return [] }
        return Array(order[max(0, index - 1)...min(order.count - 1, index + 1)])
    }
}

/// A day of the gallery.
public struct YapMomentDay: Identifiable, Equatable, Sendable {
    /// `yyyy-MM-dd`.
    public let key: String
    /// In the order they were taken.
    public let moments: [YapVisualMoment]

    public var id: String { key }

    /// Newest day first.
    public static func days(_ moments: [YapVisualMoment], calendar: Calendar) -> [YapMomentDay] {
        Dictionary(grouping: moments) { YapVibesDates.dayKey(for: $0.capturedAt, calendar: calendar) }
            .map { YapMomentDay(key: $0.key, moments: YapMomentScope.chronological($0.value)) }
            .sorted { $0.key > $1.key }
    }
}

// MARK: - Where the Picture Is

public enum YapMediaFit {
    private static func isUsable(_ size: CGSize) -> Bool {
        size.width.isFinite && size.height.isFinite && size.width > 0 && size.height > 0
    }

    /// The whole picture, as large as it goes, in the middle of `space`.
    public static func fitted(size: CGSize, in space: CGRect) -> CGRect {
        guard isUsable(size), isUsable(space.size), space.minX.isFinite, space.minY.isFinite else { return .zero }
        let scale = min(space.width / size.width, space.height / size.height)
        // Never over by a rounding error: a picture that is a hair too wide can be dragged.
        let width = min(space.width, size.width * scale), height = min(space.height, size.height * scale)
        return CGRect(x: space.midX - width / 2, y: space.midY - height / 2, width: width, height: height)
    }

    /// The part of the picture a thumbnail of `sourceAspect` (width over height) shows of it: the
    /// page grows out of its own crop.
    public static func alignmentRect(imageFrame: CGRect, sourceAspect: CGFloat) -> CGRect {
        guard isUsable(imageFrame.size), sourceAspect.isFinite, sourceAspect > 0 else { return .zero }
        var width = imageFrame.width, height = imageFrame.height
        if width / height > sourceAspect { width = height * sourceAspect } else { height = width / sourceAspect }
        return CGRect(x: imageFrame.midX - width / 2, y: imageFrame.midY - height / 2, width: width, height: height)
    }
}

public extension YapViewerZoom {
    static let minimumMaximumScale = 2.5
    /// How many of the screen's pixels one of the picture's may take.
    static let pixelsPerPixel = 3.0

    /// How far a picture can be zoomed: until its own pixels are plainly seen, and no further.
    static func maximumScale(pixelWidth: Double, fittedWidth: Double, screenScale: Double) -> Double {
        guard pixelWidth.isFinite, fittedWidth.isFinite, screenScale.isFinite,
              pixelWidth > 0, fittedWidth > 0, screenScale > 0 else { return minimumMaximumScale }
        return min(maximumScale, max(minimumMaximumScale, pixelWidth * pixelsPerPixel / (fittedWidth * screenScale)))
    }

    /// What a double tap brings to the screen, in the fitted picture's own points and never past its
    /// edges.
    static func doubleTapRect(tap: CGPoint, scale: Double, picture: CGSize, viewport: CGSize) -> CGRect {
        guard scale.isFinite, scale > 0, picture.width > 0, picture.height > 0 else { return .zero }
        let width = min(picture.width, viewport.width / scale), height = min(picture.height, viewport.height / scale)
        return CGRect(
            x: min(max(0, tap.x - width / 2), picture.width - width), y: min(max(0, tap.y - height / 2), picture.height - height),
            width: width, height: height
        )
    }
}

// MARK: - What a Finger May Begin

/// Whether a drag on the picture may close the viewer or bring up what is known about it.
public struct YapViewerGestures: Equatable, Sendable {
    public var isZoomed = false
    public var isZooming = false
    public var isScrubbing = false
    /// Words are selected on the photo.
    public var hasSelection = false
    /// Blocks are being placed.
    public var isRedacting = false
    public var isInspectorOpen = false

    public init() {}

    private var isBusy: Bool { isZoomed || isZooming || isScrubbing || hasSelection || isRedacting }

    /// Downward. A drag that has not said where it is going yet is not refused for that.
    public func dismissMayBegin(dx: Double, dy: Double) -> Bool {
        !isBusy && !isInspectorOpen && dy >= 0 && dy >= abs(dx)
    }

    /// Upward, and only once it plainly is.
    public func inspectorMayOpen(dx: Double, dy: Double) -> Bool {
        !isBusy && !isInspectorOpen && dy < 0 && -dy > abs(dx)
    }

    /// The first swipe down puts the sheet away, and the next one closes the viewer.
    public func inspectorMayClose(dx: Double, dy: Double) -> Bool {
        !isBusy && isInspectorOpen && dy > 0 && dy > abs(dx)
    }
}

// MARK: - Clips

public enum YapClipTransport {
    /// A clip no longer than this begins again by itself.
    public static let loopSeconds = 10.0

    public static func usable(_ duration: Double) -> Double {
        duration.isFinite ? max(0, duration) : 0
    }

    public static func time(fraction: Double, duration: Double) -> Double {
        guard fraction.isFinite else { return 0 }
        return min(1, max(0, fraction)) * usable(duration)
    }

    public static func fraction(time: Double, duration: Double) -> Double {
        let duration = usable(duration)
        guard duration > 0, time.isFinite else { return 0 }
        return min(1, max(0, time / duration))
    }

    /// The nearest mark within `reach` of the finger. `nil` when there is none.
    public static func snapped(fraction: Double, markers: [Double], within reach: Double) -> Double? {
        markers.filter { abs($0 - fraction) <= reach }.min { abs($0 - fraction) < abs($1 - fraction) }
    }

    public static func loops(duration: Double) -> Bool {
        let duration = usable(duration)
        return duration > 0 && duration <= loopSeconds
    }

    /// `0:07`.
    public static func clock(_ seconds: Double) -> String {
        YapCameraReadout.clock(usable(seconds))
    }
}

/// Whether a clip is heard. It begins without its sound, and while Yap has the microphone it has
/// none: it would be written down as something that was said.
public enum YapClipSoundPolicy {
    public enum State: Equatable, Sendable {
        /// It was filmed without sound.
        case none
        case muted
        case on
        /// The user asked for its sound, and Yap is listening.
        case heldByMicrophone
    }

    public static let heldNotice = "Sound is off while Yap is listening."

    public static func state(
        hasAudio: Bool, wantsSound: Bool, microphoneInUse: Bool, privacyLocked: Bool
    ) -> State {
        guard hasAudio else { return .none }
        guard wantsSound, !privacyLocked else { return .muted }
        return microphoneInUse ? .heldByMicrophone : .on
    }

    /// Whether the app's audio session may be set up for the clip.
    public static func mayConfigureSession(
        hasAudio: Bool, wantsSound: Bool, microphoneInUse: Bool, privacyLocked: Bool
    ) -> Bool {
        state(
            hasAudio: hasAudio, wantsSound: wantsSound, microphoneInUse: microphoneInUse, privacyLocked: privacyLocked
        ) == .on
    }
}

// MARK: - What Was Being Said

/// The one line over the picture: what was being said as it was taken, or its caption when nothing
/// was. In a clip it follows what is played.
public struct YapMomentContextPill: Equatable, Sendable {
    /// Who said it. `nil` for a caption.
    public var speaker: String?
    public var text: String

    public var isCaption: Bool { speaker == nil }

    /// Asks about the locks itself, whatever it is handed.
    ///
    /// - Parameters:
    ///   - clipSeconds: how far into the clip it is. `nil` for a photo.
    ///   - isOpen: the moment is not locked, or Face ID has opened it.
    public static func make(
        transcript: YapMomentTranscript?, caption: String?, clipSeconds: Double?,
        privacyLockEnabled: Bool, isOpen: Bool, isChromeVisible: Bool, hasSelection: Bool, isScrubbing: Bool
    ) -> YapMomentContextPill? {
        guard !privacyLockEnabled, isOpen, isChromeVisible, !hasSelection, !isScrubbing else { return nil }
        if let transcript {
            let id = clipSeconds.flatMap { transcript.activeID(at: $0) } ?? transcript.focusedID
            if let line = transcript.lines.first(where: { $0.id == id }), !line.text.isEmpty {
                return YapMomentContextPill(speaker: line.speaker, text: line.text)
            }
        }
        guard let caption = caption?.trimmingCharacters(in: .whitespacesAndNewlines), !caption.isEmpty else { return nil }
        return YapMomentContextPill(speaker: nil, text: caption)
    }
}

public extension YapMomentTranscript {
    /// The moments something was said around, as `around` finds it, for a whole gallery at once.
    /// None under Privacy Lock, and never one that is locked itself.
    static func momentsWithWords(
        moments: [YapVisualMoment], turns: [YapTranscriptTurn], privacyLockEnabled: Bool, window: TimeInterval = window
    ) -> Set<UUID> {
        guard !privacyLockEnabled else { return [] }
        let times = turns
            .filter { $0.duplicateOfTurnID == nil && $0.text.contains { !$0.isWhitespace } }
            .map(\.timestamp).sorted()
        guard !times.isEmpty else { return [] }
        var found: Set<UUID> = []
        for moment in moments where !moment.isLocked {
            let from = moment.capturedAt.addingTimeInterval(-window)
            let to = moment.capturedAt.addingTimeInterval(max(0, moment.video?.durationSeconds ?? 0) + window)
            // The first turn that is not before it.
            var low = 0, high = times.count
            while low < high {
                let middle = (low + high) / 2
                if times[middle] < from { low = middle + 1 } else { high = middle }
            }
            if low < times.count, times[low] <= to { found.insert(moment.id) }
        }
        return found
    }
}

// MARK: - Where It Was Taken

/// The line under the time at the top of the viewer.
public enum YapMomentPlace {
    public static let ambient = "Ambient"
    public static let meeting = "Meeting"
    /// All there is to say of one behind its lock: a meeting's name says what it was about.
    public static let locked = "Locked"

    /// - Parameters:
    ///   - meetingTitle: as it may be shown now. `nil` when there is none, or no such meeting.
    ///   - isOpen: the moment is not locked, or Face ID has opened it.
    public static func label(isInMeeting: Bool, meetingTitle: String?, isOpen: Bool) -> String {
        guard isOpen else { return locked }
        guard isInMeeting else { return ambient }
        return meetingTitle.flatMap { $0.isEmpty ? nil : $0 } ?? meeting
    }
}

// MARK: - Grid

/// The three sizes a photo is decoded at to be shown small. Each place asks for the one that has
/// enough pixels for it, and places of about the same size share it.
public enum YapThumbnailBucket {
    public static let sizes = [160, 320, 480]

    public static func pixels(points: Double, scale: Double) -> Int {
        let needed = points.isFinite && scale.isFinite ? points * scale : 0
        return sizes.first { Double($0) >= needed } ?? sizes[sizes.count - 1]
    }

    /// What a photo is decoded at to be shown as wide as a page. They are kept apart from the small ones:
    /// one of these is as large as twenty of them.
    public static let journalSizes = [960, 1_440]

    /// The small one while it is enough, or else one of `journalSizes`.
    public static func journalPixels(points: Double, scale: Double) -> Int {
        let small = pixels(points: points, scale: scale)
        let needed = points.isFinite && scale.isFinite ? points * scale : 0
        guard needed > Double(small) else { return small }
        return journalSizes.first { Double($0) >= needed } ?? journalSizes[journalSizes.count - 1]
    }
}

public enum YapMomentGridLayout {
    public static let gap = 2.0

    public static func columns(width: Double) -> Int {
        width < 500 ? 3 : width < 900 ? 5 : 7
    }

    /// How wide a cell is. The cells and the gaps between them are the whole width.
    public static func side(width: Double) -> Double {
        let columns = Double(columns(width: width))
        return max(0, (width - gap * (columns - 1)) / columns)
    }
}

// MARK: - Undo

/// Photos that were deleted and can still be brought back. They are shown nowhere meanwhile, go
/// nowhere, and are deleted for good once the time is up.
public struct YapPendingMomentDeletion: Equatable, Sendable {
    /// How long Undo is there. At 0 a photo is gone as Delete is tapped.
    public static let seconds: TimeInterval = 5
    /// The same with VoiceOver on, where finding the button takes longer.
    public static let secondsWithVoiceOver: TimeInterval = 15

    public var ids: Set<UUID>
    public var deadline: Date

    public init(ids: Set<UUID>, deadline: Date) {
        self.ids = ids
        self.deadline = deadline
    }

    public static func window(voiceOverRunning: Bool) -> TimeInterval {
        voiceOverRunning ? secondsWithVoiceOver : seconds
    }

    public static func visible(_ moments: [YapVisualMoment], pending: YapPendingMomentDeletion?) -> [YapVisualMoment] {
        guard let pending, !pending.ids.isEmpty else { return moments }
        return moments.filter { !pending.ids.contains($0.id) }
    }

    /// `Deleted`, or `3 Deleted`.
    public static func label(count: Int) -> String {
        count > 1 ? "\(count) Deleted" : "Deleted"
    }
}

/// The deletion that can still be undone, for whoever reads the photos off the disk, where they are
/// until then, and on whatever thread: Quick Catch-Up.
public final class YapPendingDeletionLedger: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: YapPendingMomentDeletion?

    public init() {}

    public func note(_ pending: YapPendingMomentDeletion?) {
        lock.withLock { self.pending = pending }
    }

    /// What `load` reads, without the ones that are being deleted. Asked before and after: they may
    /// be deleted for good, and be pending no longer, right after they were read.
    public func visible(_ load: () -> [YapVisualMoment]) -> [YapVisualMoment] {
        let before = lock.withLock { pending }
        let loaded = YapPendingMomentDeletion.visible(load(), pending: before)
        return YapPendingMomentDeletion.visible(loaded, pending: lock.withLock { pending })
    }
}
