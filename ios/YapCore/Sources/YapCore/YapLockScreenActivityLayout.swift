import Foundation

// The Live Activity's Lock Screen banner, in numbers, and a dictation's result wherever
// it is shown.
//
// The banner has 160 points of height, and the system cuts off what is over. Its text
// grows with the text size setting, two sizes past the default, and the room does not
// grow with it. So how many lines the latest line gets, how many bullets of Quick
// Catch-Up are shown and how many lines a result's parts take is worked out here, from
// the state and the text size alone: the same way the expanded Dynamic Island is counted
// (`YapExpandedIslandLayout`), and for the same reason. Nothing is laid out taller first
// to see whether it fits.

// MARK: - Text Sizes

/// The text sizes the Live Activity is laid out for.
///
/// The expanded Dynamic Island is always `regular`: it has 97 points under its header and
/// they are full at that size. The Lock Screen banner follows the text size setting up to
/// `xxLarge`, and is held there for the sizes above it.
public enum YapActivityTextSize: Int, CaseIterable, Sendable {
    /// The default ("Large") and every size under it.
    case regular
    case xLarge
    case xxLarge
}

/// The three text styles the Live Activity's words are set in.
public enum YapActivityTextStyle: Sendable {
    /// Titles, the latest line, what was dictated.
    case subheadline
    /// A bullet of Quick Catch-Up, what a paired computer is doing.
    case footnote
    /// The small print: counts, a countdown, a result's detail.
    case caption
}

extension YapActivityTextSize {
    /// How tall `lines` lines of text are, in points, rounded up to a whole one.
    ///
    /// Measured on an iPhone 16 Pro simulator (iOS 27.3). A line of the default size's
    /// subheadline is 18.00 and two are 38.00; of its footnote 15.67 and 33.67; of its
    /// caption 14.33 and 30.33. The sizes above are 20.33 and 42.33, 18.00 and 38.00,
    /// 17.00 and 36.00, then 23.00 and 47.00, 20.33 and 42.33, 19.33 and 40.33. Thai and
    /// Devanagari lines measure the same.
    public func height(of style: YapActivityTextStyle, lines: Int = 1) -> Double {
        guard lines > 0 else { return 0 }
        // The first line, and what each line after it adds.
        let metrics: (first: Double, next: Double)
        switch (style, self) {
        case (.subheadline, .regular): metrics = (18, 20)
        case (.subheadline, .xLarge): metrics = (21, 22)
        case (.subheadline, .xxLarge): metrics = (23, 24)
        case (.footnote, .regular): metrics = (16, 18)
        case (.footnote, .xLarge): metrics = (18, 20)
        case (.footnote, .xxLarge): metrics = (21, 22)
        case (.caption, .regular): metrics = (15, 16)
        case (.caption, .xLarge): metrics = (17, 19)
        case (.caption, .xxLarge): metrics = (20, 21)
        }
        return metrics.first + Double(lines - 1) * metrics.next
    }

    /// About how wide `text` is on one line, in points.
    ///
    /// Nothing here can measure it, so it goes by length: the average letter of each
    /// style (38 letters of semibold subheadline measured 285 points at the default
    /// size, 14 of footnote 97, 17 of semibold caption 110), and a Chinese, Japanese or
    /// Korean one, or an emoji, counted as two. Close enough to decide between one line
    /// and two, or between a label and its short form; whatever is decided, the text is
    /// drawn in the room it was given and no taller.
    public func estimatedWidth(of text: String, style: YapActivityTextStyle) -> Double {
        // From U+2E80 on: the CJK blocks, kana, hangul, the full-width forms, emoji.
        let units = text.unicodeScalars.reduce(0) { $0 + ($1.value >= 0x2E80 ? 2 : 1) }
        let letter: Double
        switch (style, self) {
        case (.subheadline, .regular): letter = 7.6
        case (.subheadline, .xLarge): letter = 8.5
        case (.subheadline, .xxLarge): letter = 9.4
        case (.footnote, .regular): letter = 7.0
        case (.footnote, .xLarge): letter = 7.9
        case (.footnote, .xxLarge): letter = 8.8
        case (.caption, .regular): letter = 6.6
        case (.caption, .xLarge): letter = 7.5
        case (.caption, .xxLarge): letter = 8.4
        }
        return Double(units) * letter
    }
}

// MARK: - A Dictation's Result

/// How many lines each part of a dictation's result may take.
public struct YapDictationResultLines: Equatable, Sendable {
    /// "Pasted into Notes on Raj's MacBook Pro".
    public var title: Int
    /// What was said. 0 for a result that has no text to show: a saved meeting, a failure.
    public var text: Int
    /// The small print under it. 0 when there is none.
    public var detail: Int

    public init(title: Int, text: Int, detail: Int) {
        self.title = title
        self.text = text
        self.detail = detail
    }
}

/// A dictation's result: its title, what was said, and the small print, each given a
/// number of lines that is known to fit before any of it is drawn.
public enum YapDictationResultLayout {
    /// A title estimated to be no wider than this is given one line.
    ///
    /// Beside its symbol the title has 291 points in the expanded Dynamic Island of an
    /// iPhone 402 points wide, and more on the Lock Screen. A title on one line may be
    /// drawn at 85% of its size, so 342 points of it fit there; this leaves the estimate
    /// a tenth to be wrong by, and a narrower iPhone its share.
    public static let oneLineTitleWidth: Double = 300

    /// Whether the title is given one line or two, by its length
    /// (`YapActivityTextSize.estimatedWidth`).
    ///
    /// "Pasted into Notes on Raj's MacBook Pro" goes on one line and leaves what was said
    /// two; "Pasted into Visual Studio Code Insiders on Raj's MacBook Pro 16-inch" gets
    /// two. A title that is given one line and turns out wider is drawn a little smaller,
    /// and ends in an ellipsis if that is not enough. It is never taller than was counted.
    public static func titleLines(_ title: String, textSize: YapActivityTextSize) -> Int {
        textSize.estimatedWidth(of: title, style: .subheadline) <= oneLineTitleWidth ? 1 : 2
    }

    /// What the symbol beside the title can add to its row: the crossed-out microphone
    /// and the people stand a point or two taller than the line they are on. Results
    /// that show text have symbols that do not, give or take a third of a point.
    public static func symbolAllowance(for content: YapLiveActivityContent) -> Double {
        content.completion?.hasText == true ? 1 : 2
    }

    /// How tall those lines are, `spacing` apart. A part with no lines takes no gap.
    public static func height(
        of lines: YapDictationResultLines,
        spacing: Double,
        textSize: YapActivityTextSize
    ) -> Double {
        let parts = [
            textSize.height(of: .subheadline, lines: lines.title),
            textSize.height(of: .subheadline, lines: lines.text),
            textSize.height(of: .caption, lines: lines.detail)
        ].filter { $0 > 0 }
        return parts.reduce(0, +) + spacing * Double(max(0, parts.count - 1))
    }

    /// The lines each part gets in `room` points of height.
    ///
    /// Two each to begin with, and one for a title that is short. Where that is too tall
    /// the small print gives up its second line first, then what was said, then the title.
    public static func lines(
        for content: YapLiveActivityContent,
        room: Double,
        spacing: Double,
        textSize: YapActivityTextSize
    ) -> YapDictationResultLines {
        let detail = content.completion?.detail.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var lines = YapDictationResultLines(
            title: titleLines(content.titleText, textSize: textSize),
            text: content.completion?.hasText == true ? 2 : 0,
            detail: detail.isEmpty ? 0 : 2
        )
        func fits() -> Bool {
            height(of: lines, spacing: spacing, textSize: textSize) <= room
        }
        if !fits(), lines.detail > 1 { lines.detail = 1 }
        if !fits(), lines.text > 1 { lines.text = 1 }
        if !fits(), lines.title > 1 { lines.title = 1 }
        return lines
    }
}

// MARK: - Quick Catch-Up on the Lock Screen

/// Which of Quick Catch-Up's bullets the Lock Screen shows, and how many lines each gets.
public struct YapLockScreenCatchUp: Equatable, Sendable {
    /// The first this many.
    public var bulletCount: Int
    public var linesPerBullet: Int

    public init(bulletCount: Int, linesPerBullet: Int) {
        self.bulletCount = bulletCount
        self.linesPerBullet = linesPerBullet
    }
}

/// Quick Catch-Up on the Lock Screen, where a bullet may take two lines when there is room.
public enum YapLockScreenCatchUpLayout {
    /// Between two bullets.
    public static let bulletSpacing: Double = 3

    /// `bulletCount` bullets of `linesPerBullet` lines each.
    public static func height(
        bulletCount: Int,
        linesPerBullet: Int,
        textSize: YapActivityTextSize = .regular
    ) -> Double {
        guard bulletCount > 0 else { return 0 }
        return Double(bulletCount) * textSize.height(of: .footnote, lines: linesPerBullet)
            + Double(bulletCount - 1) * bulletSpacing
    }

    /// How many of `bulletCount` bullets fit in `maximumHeight` at a line each. One at least.
    public static func shownBulletCount(
        bulletCount: Int,
        maximumHeight: Double,
        textSize: YapActivityTextSize = .regular
    ) -> Int {
        guard bulletCount > 1 else { return max(0, bulletCount) }
        var shown = bulletCount
        while shown > 1, height(bulletCount: shown, linesPerBullet: 1, textSize: textSize) > maximumHeight {
            shown -= 1
        }
        return shown
    }

    /// How many lines each of `bulletCount` bullets may take in `maximumHeight` points:
    /// two when they all fit that way, one otherwise. Counted from how many there are,
    /// not found out by laying the taller ones out first and seeing whether they fit.
    public static func linesPerBullet(
        bulletCount: Int,
        maximumHeight: Double,
        textSize: YapActivityTextSize = .regular
    ) -> Int {
        guard bulletCount > 0 else { return 1 }
        return height(bulletCount: bulletCount, linesPerBullet: 2, textSize: textSize) <= maximumHeight ? 2 : 1
    }
}

// MARK: - The Banner

/// The form "Catch-Up · 5m" takes in the Lock Screen banner's header.
public enum YapCatchUpLabelForm: Equatable, Sendable {
    /// "Catch-Up · 5m".
    case writtenOut
    /// Catch-Up's symbol and "5m".
    case short
    /// Not shown: the name beside it needs the row.
    case hidden
}

/// The Lock Screen banner of the Live Activity: what it has, and how it is spent at each
/// text size.
///
/// At the default size it is what it was: two lines of the latest thing said, three
/// bullets of Quick Catch-Up, two lines for each part of a result. A size up, a paired
/// computer's latest line is one line and so is this iPhone's where it has counts under
/// it. Two sizes up, Quick Catch-Up is two bullets. The rows with a symbol in them (the
/// header, what a computer is doing) are held to the heights here, so that a symbol a
/// little taller than its neighbours moves nothing.
public enum YapLockScreenLayout {
    // MARK: What the System Gives

    /// The most the Lock Screen gives a Live Activity. What is over is cut off.
    public static let maximumHeight: Double = 160
    /// Kept back from it. The heights of text here are already rounded up.
    public static let minimumClearance: Double = 1

    /// A button on the Lock Screen. The island's are 28.
    public static let buttonHeight: Double = 32

    // MARK: This iPhone's Session

    public static let verticalPadding: Double = 12
    /// Quick Catch-Up gives up a little margin for another line of text.
    public static let catchUpVerticalPadding: Double = 10
    /// Between the header, what is shown and the buttons.
    public static let spacing: Double = 9
    public static let catchUpSpacing: Double = 8
    public static let dictationWaveformHeight: Double = 34
    public static let meetingWaveformHeight: Double = 26
    /// Between a meeting's waveform and its line.
    public static let meetingSpacing: Double = 6
    public static let countdownSpacing: Double = 4
    public static let countsSpacing: Double = 3
    /// Between the parts of a dictation's result.
    public static let resultSpacing: Double = 7

    /// The header: the session's symbol and name, and its clock. The symbols stand as
    /// tall as 20.00, 22.33 and 25.33 points (the people of a meeting).
    public static func headerHeight(_ textSize: YapActivityTextSize) -> Double {
        switch textSize {
        case .regular: return 20
        case .xLarge: return 23
        case .xxLarge: return 26
        }
    }

    // MARK: A Paired Computer's Session

    public static let remoteSpacing: Double = 7

    /// The text size of the computer's badge and of the buttons: one size past the
    /// default at most. They are the banner's furniture and share their rows: four
    /// buttons in one, the badge with the clock. A name of thirty letters two sizes up
    /// would be cut short beside a clock; one size up it is whole.
    public static func badgeTextSize(_ textSize: YapActivityTextSize) -> YapActivityTextSize {
        textSize == .regular ? .regular : .xLarge
    }

    /// The computer's badge, and the clock opposite. The badge is a line of caption with
    /// 4 points over and under it (23 and 25 points); the clock is as tall as 23.
    public static func remoteHeaderHeight(_ textSize: YapActivityTextSize) -> Double {
        textSize == .regular ? 24 : 26
    }

    /// What the computer is doing: its session's symbol and name. The symbols stand as
    /// tall as 17.00, 20.00 and 22.33 points.
    public static func remoteModeRowHeight(_ textSize: YapActivityTextSize) -> Double {
        switch textSize {
        case .regular: return 17
        case .xLarge: return 20
        case .xxLarge: return 23
        }
    }

    /// The clock and the cross that sends the activity away (22, and 6 between). A clock
    /// of ten hours and more is 66 points wide at the default size, 74 and 82 above.
    public static func remoteTrailingWidth(_ textSize: YapActivityTextSize) -> Double {
        switch textSize {
        case .regular: return 96
        case .xLarge: return 104
        case .xxLarge: return 112
        }
    }

    // MARK: "Catch-Up · 5m" in the Header

    /// The banner's width on an iPhone 402 points wide, and the padding at its sides.
    public static let bannerWidth: Double = 373
    public static let horizontalPadding: Double = 16

    /// What this iPhone's header keeps for its clock. A timer's text takes all the width
    /// it is offered, so it is offered what a clock of ten hours and more needs (66, 74
    /// and 82 points) and the session's name has the rest.
    public static func trailingWidth(_ textSize: YapActivityTextSize) -> Double {
        switch textSize {
        case .regular: return 68
        case .xLarge: return 76
        case .xxLarge: return 84
        }
    }

    /// What the header says while Quick Catch-Up shows: how far back the bullets reach.
    public static func catchUpLabel(for content: YapLiveActivityContent) -> String {
        "Catch-Up · \(content.catchUpWindowMinutes)m"
    }

    /// The same where there is not room for it: beside Catch-Up's symbol, "5m".
    public static func shortCatchUpLabel(for content: YapLiveActivityContent) -> String {
        "\(content.catchUpWindowMinutes)m"
    }

    /// The form "Catch-Up · 5m" takes in the header.
    ///
    /// It shares its row with the session's name and clock, or with the computer's badge
    /// and clock, and comes after them: a name cut short says less than a label cut down.
    /// Written out it would be squeezed to "Catch-U…" beside "Raj's MacBook Pro", and
    /// beside "Ambient" at the larger text sizes. So it is written out only where the
    /// row is estimated to have the room (`YapActivityTextSize.estimatedWidth`), and cut
    /// down to Catch-Up's symbol and "5m" where it has room for that. The name may be
    /// drawn a little smaller to let the short form in. Where even that would cut the
    /// name short, the label is left out: the bullets under it say what they are.
    ///
    /// Whatever is decided, the label is drawn whole and the name takes what is left.
    ///
    /// - Parameter computerName: the name on a paired computer's badge. Not used for
    ///   this iPhone's own session, whose header shows `content.titleText`.
    public static func catchUpLabelForm(
        for content: YapLiveActivityContent,
        owner: YapLiveActivityOwner,
        computerName: String = "",
        textSize: YapActivityTextSize
    ) -> YapCatchUpLabelForm {
        let inner: Double = bannerWidth - 2 * horizontalPadding
        // What stands in the row and does not give way, the name, and the style the
        // label is set in.
        let fixed: Double
        let name: Double
        let labelStyle: YapActivityTextStyle
        if owner == .pairedComputer {
            // The badge: its symbol (as wide as 21 and 25 points), 5, the name, and 8 of
            // padding at each end. Then the label and the clock, 8 between each.
            let badge: YapActivityTextSize = badgeTextSize(textSize)
            let badgeSymbol: Double = badge == .regular ? 21 : 25
            let badgeChrome: Double = 5 + 16
            let badgeGaps: Double = 3 * 8
            let clock: Double = remoteTrailingWidth(textSize)
            fixed = badgeSymbol + badgeChrome + badgeGaps + clock
            name = badge.estimatedWidth(of: computerName, style: .caption)
            labelStyle = .caption
        } else {
            // The session's symbol (as wide as 28, 32 and 36 points), its name, the
            // recording dot (6), the label, 8 at least, and the clock: 7 between each.
            let symbol: Double = pointWidth(textSize, 28, 32, 36)
            let dotAndGap: Double = 6 + 8
            let gaps: Double = 5 * 7
            let clock: Double = trailingWidth(textSize)
            fixed = symbol + dotAndGap + gaps + clock
            name = textSize.estimatedWidth(of: content.titleText, style: .subheadline)
            labelStyle = .footnote
        }
        let room: Double = inner - fixed
        // The estimate runs short for a few wide letters ("Meeting Paused" is a twelfth
        // wider than its length says), so the name is counted a tenth wider than
        // estimated. The label is Yap's own words and was measured: "Catch-Up · 15m" is
        // 91 points of caption and 97 of footnote, just under what its length says.
        let widest: Double = name * estimateMargin
        let written: Double = textSize.estimatedWidth(of: catchUpLabel(for: content), style: labelStyle)
        if widest + written <= room {
            return .writtenOut
        }
        // Catch-Up's symbol at its small scale (12, 14 and 16 points), 3, and "5m":
        // figures and an m, which are wider than the average letter by two fifths.
        let symbol: Double = pointWidth(textSize, 12, 14, 16)
        let shortLabel: Double = textSize.estimatedWidth(of: shortCatchUpLabel(for: content), style: labelStyle)
        let short: Double = symbol + 3 + shortLabel * 1.4
        let smallestName: Double = widest * smallestNameScaleBesideLabel
        return smallestName + short <= room ? .short : .hidden
    }

    /// The one of three widths that goes with `textSize`. A function of its own, with its
    /// types spelled out: nested conditionals of literals inside a sum are what Xcode 26.3's
    /// type checker gives up on in a Release build.
    private static func pointWidth(
        _ textSize: YapActivityTextSize, _ regular: Double, _ xLarge: Double, _ xxLarge: Double
    ) -> Double {
        switch textSize {
        case .regular: return regular
        case .xLarge: return xLarge
        case .xxLarge: return xxLarge
        }
    }

    /// How much wider than estimated a name is counted, when the question is whether
    /// something fits beside it.
    public static let estimateMargin: Double = 1.1

    /// How much smaller a name may be drawn to let the short label in beside it. It can
    /// be drawn down to 80% (the badge) or 85% (the session's name) before it is cut
    /// short; this asks less of it.
    public static let smallestNameScaleBesideLabel: Double = 0.9

    // MARK: What Is Not the Body

    /// Everything in the banner but what stands between the header and the buttons: the
    /// padding, the header, the gaps, the buttons. For a result, the padding and what its
    /// symbol can add.
    public static func frameHeight(
        for content: YapLiveActivityContent,
        owner: YapLiveActivityOwner,
        textSize: YapActivityTextSize
    ) -> Double {
        if owner == .pairedComputer {
            // The badge and the clock, the body, the buttons; and what the computer is
            // doing between the first two, unless Quick Catch-Up has taken its place.
            let modeRow = content.showingCatchUp ? 0 : remoteModeRowHeight(textSize) + remoteSpacing
            return 2 * verticalPadding + remoteHeaderHeight(textSize) + remoteSpacing + modeRow
                + remoteSpacing + buttonHeight
        }
        if content.mode == .completed {
            return 2 * verticalPadding + YapDictationResultLayout.symbolAllowance(for: content)
        }
        if content.showsCatchUpBullets {
            return 2 * catchUpVerticalPadding + headerHeight(textSize) + 2 * catchUpSpacing + buttonHeight
        }
        return 2 * verticalPadding + headerHeight(textSize) + 2 * spacing + buttonHeight
    }

    /// The room what stands between the header and the buttons may take.
    public static func bodyRoom(
        for content: YapLiveActivityContent,
        owner: YapLiveActivityOwner,
        textSize: YapActivityTextSize
    ) -> Double {
        maximumHeight - minimumClearance - frameHeight(for: content, owner: owner, textSize: textSize)
    }

    // MARK: What Fits

    /// The bullets of Quick Catch-Up the banner shows, and the lines each gets.
    public static func catchUp(
        for content: YapLiveActivityContent,
        owner: YapLiveActivityOwner,
        textSize: YapActivityTextSize
    ) -> YapLockScreenCatchUp {
        guard content.showsCatchUpBullets else {
            return YapLockScreenCatchUp(bulletCount: 0, linesPerBullet: 1)
        }
        let room = bodyRoom(for: content, owner: owner, textSize: textSize)
        let shown = YapLockScreenCatchUpLayout.shownBulletCount(
            bulletCount: content.catchUpBullets.count, maximumHeight: room, textSize: textSize
        )
        return YapLockScreenCatchUp(
            bulletCount: shown,
            linesPerBullet: YapLockScreenCatchUpLayout.linesPerBullet(
                bulletCount: shown, maximumHeight: room, textSize: textSize
            )
        )
    }

    /// What stands under the latest line of this iPhone's session: its counts.
    private static func countsHeight(for content: YapLiveActivityContent, textSize: YapActivityTextSize) -> Double {
        content.countText == nil ? 0 : countsSpacing + textSize.height(of: .caption)
    }

    /// How many lines the latest line (or the lock text, or why there is no Catch-Up)
    /// gets: two where they fit, one where they do not. A meeting on this iPhone has its
    /// waveform over the line, and that line is always one.
    public static func bodyLines(
        for content: YapLiveActivityContent,
        owner: YapLiveActivityOwner,
        textSize: YapActivityTextSize
    ) -> Int {
        let room = bodyRoom(for: content, owner: owner, textSize: textSize)
        let two = textSize.height(of: .subheadline, lines: 2)
        if owner == .pairedComputer {
            return two <= room ? 2 : 1
        }
        if content.mode == .dictating || content.showsWaveform {
            return 1
        }
        return two + countsHeight(for: content, textSize: textSize) <= room ? 2 : 1
    }

    /// The lines each part of a dictation's result gets on the Lock Screen.
    public static func resultLines(
        for content: YapLiveActivityContent,
        textSize: YapActivityTextSize
    ) -> YapDictationResultLines {
        YapDictationResultLayout.lines(
            for: content,
            room: bodyRoom(for: content, owner: .thisDevice, textSize: textSize),
            spacing: resultSpacing,
            textSize: textSize
        )
    }

    // MARK: Heights

    /// The most that what stands between the header and the buttons takes.
    public static func bodyHeight(
        for content: YapLiveActivityContent,
        owner: YapLiveActivityOwner,
        textSize: YapActivityTextSize
    ) -> Double {
        if owner == .thisDevice, content.mode == .completed {
            return YapDictationResultLayout.height(
                of: resultLines(for: content, textSize: textSize), spacing: resultSpacing, textSize: textSize
            )
        }
        if content.showsCatchUpBullets {
            let shown = catchUp(for: content, owner: owner, textSize: textSize)
            return YapLockScreenCatchUpLayout.height(
                bulletCount: shown.bulletCount, linesPerBullet: shown.linesPerBullet, textSize: textSize
            )
        }
        let lines = bodyLines(for: content, owner: owner, textSize: textSize)
        if owner == .pairedComputer {
            return textSize.height(of: .subheadline, lines: lines)
        }
        if content.mode == .dictating {
            return dictationWaveformHeight
                + (content.countdownText == nil ? 0 : countdownSpacing + textSize.height(of: .caption))
        }
        if content.showsWaveform {
            return meetingWaveformHeight + meetingSpacing + textSize.height(of: .subheadline)
        }
        return textSize.height(of: .subheadline, lines: lines) + countsHeight(for: content, textSize: textSize)
    }

    /// The most the banner is tall. Never over `maximumHeight`.
    public static func height(
        for content: YapLiveActivityContent,
        owner: YapLiveActivityOwner,
        textSize: YapActivityTextSize
    ) -> Double {
        frameHeight(for: content, owner: owner, textSize: textSize)
            + bodyHeight(for: content, owner: owner, textSize: textSize)
    }
}
