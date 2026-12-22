import Foundation

// What moves in Settings, and what search does when it leads to a row. The app draws it; which
// animation is used, or none, and what happens in which order is decided here.

/// How the changes in Settings are animated. With Reduce Motion on none of them are: the same
/// change happens, at once.
public struct YapSettingsMotion: Equatable, Sendable {
    public enum Change: CaseIterable, Sendable {
        /// Scrolling to the row search led to.
        case scroll
        /// The highlight of that row going out.
        case highlightEnd
        /// Fine-Tune opening and closing.
        case fineTune
        /// Choosing a hardware deck.
        case deck
        /// The finer haptic switches coming and going with haptics.
        case haptics
        /// A preview button of the Sound Pack page, lit while its sound plays.
        case soundCue
    }

    public enum Curve: Equatable, Sendable {
        /// The system's own.
        case standard
        case easeOut(seconds: Double)
        case snappy(seconds: Double)
    }

    public let reduceMotion: Bool

    public init(reduceMotion: Bool) {
        self.reduceMotion = reduceMotion
    }

    /// `nil` is without animation.
    public func curve(for change: Change) -> Curve? {
        guard !reduceMotion else { return nil }
        switch change {
        case .scroll, .fineTune: return .standard
        case .highlightEnd: return .easeOut(seconds: 0.4)
        case .deck, .haptics: return .snappy(seconds: 0.2)
        case .soundCue: return .easeOut(seconds: 0.12)
        }
    }
}

/// Search leading to a row: the page scrolls to it, opening Fine-Tune on the way when the row is
/// in there, and the row is lit for a moment. Reduce Motion changes how, never where or how long.
public enum YapSettingsLanding {
    /// Long enough to be seen after the page has slid in and scrolled.
    static let litFor = Duration.seconds(2.5)

    /// Scrolls to `row`. Throws, and stops there, once another row is asked for.
    @MainActor
    public static func scroll(
        to row: String,
        motion: YapSettingsMotion,
        sleep: @MainActor (Duration) async throws -> Void,
        scrollTo: @MainActor (_ row: String, _ curve: YapSettingsMotion.Curve?) -> Void
    ) async throws {
        // Once the page is on screen.
        try await sleep(.milliseconds(350))
        try Task.checkCancellation()
        if let page = YapSettingsCatalog.fineTunePage(ofRow: row) {
            // A list only makes the rows it shows: Fine-Tune has to be on screen before it can
            // open, and open before its row is there to go to.
            scrollTo(page.fineTuneRow, motion.curve(for: .scroll))
            try await sleep(.milliseconds(450))
            try Task.checkCancellation()
        }
        scrollTo(row, motion.curve(for: .scroll))
    }

    /// Lets the highlight go once it has been seen.
    @MainActor
    public static func endHighlight(
        motion: YapSettingsMotion,
        sleep: @MainActor (Duration) async throws -> Void,
        clear: @MainActor (_ curve: YapSettingsMotion.Curve?) -> Void
    ) async throws {
        try await sleep(litFor)
        try Task.checkCancellation()
        clear(motion.curve(for: .highlightEnd))
    }

    /// Whether the Fine-Tune of `page` has to open for the row search led to.
    public static func opensFineTune(of page: YapSettingsPage, for row: String?) -> Bool {
        row.flatMap(YapSettingsCatalog.fineTunePage(ofRow:)) == page
    }
}

public extension YapSettingsPage {
    /// The name of the page's Fine-Tune row.
    var fineTuneRow: String { "settings_fine_tune_\(rawValue)" }
}
