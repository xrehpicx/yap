import Foundation
import YapCore

/// What this iPhone made, as references: which item, when, and how many words. Never a word of it,
/// and never a picture. The items stay in stores of their own.
public enum YapTraceDeviceEvents {
    public struct Made: Equatable, Sendable {
        public var type: YapTraceEvent.DeviceEventType
        /// The id of the item.
        public var ref: String
        public var start: Double
        public var end: Double
        public var count: Int?
        public var words: Int?
    }

    /// Dictations no further apart than this are one burst.
    static let burstGap: TimeInterval = 120

    /// - Parameters:
    ///   - history: dictations as `YapSharedStore.saveHistory` kept them. One that was not kept is
    ///     not in here, and so is never noted.
    ///   - turns: only the ones heard on this iPhone are looked at.
    public static func made(
        history: [YapDictationItem] = [], visuals: [YapVisualMoment] = [], turns: [YapTranscriptTurn] = [],
        meetings: [YapMeetingSession] = []
    ) -> [Made] {
        bursts(history) + visuals.compactMap(visual) + episodes(turns) + meetings.compactMap(meeting)
    }

    private static func bursts(_ history: [YapDictationItem]) -> [Made] {
        var bursts: [Made] = []
        for item in history.filter({ $0.source != .mac }).sorted(by: { $0.createdAt < $1.createdAt }) {
            // `createdAt` is when it was done.
            let end = item.createdAt.timeIntervalSince1970
            let start = end - max(0, item.durationSeconds)
            let words = item.formattedText.split(whereSeparator: \.isWhitespace).count
            if let last = bursts.last, start - last.end <= burstGap {
                bursts[bursts.count - 1].end = max(last.end, end)
                bursts[bursts.count - 1].count = (last.count ?? 1) + 1
                bursts[bursts.count - 1].words = (last.words ?? 0) + words
            } else {
                bursts.append(Made(type: .dictation, ref: item.id.uuidString, start: start, end: end, count: 1, words: words))
            }
        }
        return bursts
    }

    private static func visual(_ moment: YapVisualMoment) -> Made? {
        let type: YapTraceEvent.DeviceEventType
        switch moment.kind {
        case .whiteboard, .slide: type = .scan
        case .ambientPhoto: type = .snap
        // Not taken: made by Yap.
        case .dayCover: return nil
        }
        let at = moment.capturedAt.timeIntervalSince1970
        return Made(type: type, ref: moment.id.uuidString, start: at, end: at)
    }

    private static func episodes(_ turns: [YapTranscriptTurn]) -> [Made] {
        // Grouped as the timeline groups them, so a moment there is a moment here.
        YapAmbientTimeline.days(turns: turns.filter { $0.origin == nil && $0.source == .ambient }).flatMap(\.episodes).map {
            Made(type: .episode, ref: $0.id, start: $0.start.timeIntervalSince1970, end: $0.end.timeIntervalSince1970)
        }
    }

    private static func meeting(_ session: YapMeetingSession) -> Made? {
        // One still being recorded is noted when it is over.
        guard let end = session.endedAt else { return nil }
        return Made(
            type: .meeting, ref: session.id.uuidString, start: session.startedAt.timeIntervalSince1970,
            end: end.timeIntervalSince1970)
    }
}
