import XCTest
@testable import YapCore

/// Today's Vibe and Voice Rhythm: the two widgets about how the days went.
///
/// The widgets are compiled into the widget extension, where no test target reaches, so
/// they are tested from both sides. What they are handed is decided in YapCore and tested
/// here as it is: with Privacy Lock on no cover of any kind reaches Today's Vibe, nor a
/// caption or a title somebody wrote, while the day's date, moods and chill score do; a
/// locked snapshot has no file for the widget to read; Voice Rhythm counts nothing with the lock on; a
/// streak, the seven and thirty day totals and the word goal hold at their edges; and
/// both are drawn again at midnight. What the two files say, import and call is read from
/// their source: the words exported with a build may not name a product or feature of the
/// platform's maker (ITMS-90626), a cover is only ever read as a thumbnail, and the only
/// button is the range pill.
final class YapWidgetsVibesRhythmTests: XCTestCase {
    // MARK: - Helpers

    private let now = Date(timeIntervalSince1970: 1_800_000_000) // Friday 2027-01-15 08:00:00 UTC

    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private func calendar(in zone: String) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: zone)!
        return calendar
    }

    private func makeStore() -> (store: YapSharedStore, cleanUp: () -> Void) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("YapWidgetsVibesRhythmTests-\(UUID().uuidString)", isDirectory: true)
        let suiteName = "com.yap.tests.widgets.vibesrhythm.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let store = YapSharedStore(
            customContainerURL: directory,
            customDefaults: defaults,
            enableDarwinNotifications: false
        )
        return (store, {
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: suiteName)
        })
    }

    private func setPrivacyLock(_ isOn: Bool, in store: YapSharedStore) {
        var settings = store.loadSettings()
        settings.privacyLockEnabled = isOn
        store.saveSettings(settings, explicitUnlock: !isOn)
    }

    private func words(_ count: Int) -> String {
        Array(repeating: "word", count: count).joined(separator: " ")
    }

    /// Everything a snapshot holds, written out: what a leak would show up in.
    private func contents<T>(of value: T) -> String {
        var text = ""
        dump(value, to: &text)
        return text
    }

    /// A dictation at ten to eight in the morning, `daysAgo` days before `now`.
    private func dictation(_ wordCount: Int, daysAgo: Int) -> YapDictationItem {
        YapDictationItem(
            rawText: words(wordCount), formattedText: words(wordCount),
            createdAt: now.addingTimeInterval(TimeInterval(-daysAgo * 86_400) - 600)
        )
    }

    private let dayArtwork = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    private let olderArtwork = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
    private let personaArtwork = "cccccccccccccccccccccccccccccccc"

    private func mirrored(_ id: String) -> URL {
        URL(fileURLWithPath: "/widget-artwork/\(id).jpg")
    }

    private func local(_ filename: String) -> URL {
        URL(fileURLWithPath: "/visual-moments/\(filename)")
    }

    /// A photo taken in Yap at ten to eight, `daysAgo` days before `now`, and chosen as
    /// that day's cover.
    private func photo(_ kind: YapVisualMomentKind, daysAgo: Int, text: String? = nil) -> YapVisualMoment {
        YapVisualMoment(
            capturedAt: now.addingTimeInterval(TimeInterval(-daysAgo * 86_400) - 600),
            kind: kind,
            ocrText: text,
            useAsDayCover: true,
            calendar: utc
        )
    }

    /// Four days from a paired computer, each with a caption that says what was talked
    /// about, and a persona with one too.
    private func computerVibes() -> YapVibesSnapshot {
        let calm = YapVibesMoodShare(mood: "neutral", label: "Calm", count: 8, fraction: 0.8)
        let upbeat = YapVibesMoodShare(mood: "happy", label: "Upbeat", count: 2, fraction: 0.2)
        let sounds = ["Laughter", "Rain", "Typing", "Birds"].map {
            YapVibesSoundTag(label: $0, category: "ambient", count: 3)
        }
        let archetype = YapVibesArchetype(title: "Steady Strategist", summary: "Grounded, calm delivery.")
        func day(_ date: String, _ title: String, chill: Int, artwork: String?) -> YapVibesDay {
            YapVibesDay(
                date: date, title: title, caption: "You argued about the secret roadmap.",
                dominantMood: "neutral", dominantMoodLabel: "Calm", chillScore: chill,
                moods: [calm, upbeat], topSounds: sounds, speakingMinutes: 11, listeningMinutes: 28,
                turnCount: 40, dictationCount: 18, wordCount: 1_420, archetype: archetype,
                artworkId: artwork, artworkEtag: "v1"
            )
        }
        var week = YapVibesWindowSummary(days: 7)
        week.activeDays = 4
        week.chillScore = 80
        week.chillChange = -3
        week.dominantMood = "neutral"
        week.moods = [calm, upbeat]
        week.topSounds = sounds
        week.turnCount = 120
        week.wordCount = 5_000
        week.archetype = archetype
        return YapVibesSnapshot(
            generatedAt: YapVibesDates.iso(now),
            macName: "Studio",
            timeZone: "UTC",
            persona: YapVibesPersona(
                title: "The Night Editor", summary: "You do your best thinking out loud after dark.",
                caption: "Mostly about the secret roadmap.", artworkId: personaArtwork
            ),
            days: [
                day("2027-01-15", "Launch Day", chill: 84, artwork: dayArtwork),
                day("2027-01-14", "Quiet Thursday", chill: 71, artwork: olderArtwork),
                day("2027-01-13", "Midweek", chill: 66, artwork: nil),
                day("2027-01-10", "Sunday", chill: 90, artwork: nil),
            ],
            trends: YapVibesTrends(
                last7Days: week,
                daily: (0..<10).map {
                    YapVibesDailyPoint(date: "2027-01-\(String(format: "%02d", 6 + $0))", chillScore: 70 + $0)
                }
            )
        )
    }

    // MARK: - Today's Vibe And Privacy Lock

    func testTodaysVibeKeepsTheDayItsMoodsAndItsChillScoreWithTheLockOn() {
        for style in YapWidgetVibesStyle.allCases {
            let open = YapWidgetSnapshotBuilder.vibes(
                mac: computerVibes(), turns: [], dictations: [], style: style, privacyLockEnabled: false,
                now: now, calendar: utc, mirroredArtworkURL: { self.mirrored($0) }
            )
            let locked = YapWidgetSnapshotBuilder.vibes(
                mac: computerVibes(), turns: [], dictations: [], style: style, privacyLockEnabled: true,
                now: now, calendar: utc, mirroredArtworkURL: { self.mirrored($0) }
            )
            XCTAssertTrue(locked.isPrivacyLocked, style.rawValue)
            XCTAssertFalse(locked.isEmpty, style.rawValue)
            XCTAssertFalse(locked.showsLockedPlaceholder, style.rawValue)
            XCTAssertTrue(locked.showsRedactedCovers, style.rawValue)
            XCTAssertFalse(open.showsRedactedCovers, style.rawValue)
            // How the day felt is the same with the lock on.
            XCTAssertEqual(locked.dayLabel, open.dayLabel, style.rawValue)
            XCTAssertEqual(locked.dayKey, open.dayKey, style.rawValue)
            XCTAssertEqual(locked.chillScore, open.chillScore, style.rawValue)
            XCTAssertNotNil(locked.chillScore, style.rawValue)
            XCTAssertEqual(locked.chillChange7D, -3, style.rawValue)
            XCTAssertEqual(locked.dominantMood, .neutral, style.rawValue)
            XCTAssertEqual(locked.moodShares, open.moodShares, style.rawValue)
            XCTAssertEqual(locked.moodShares.map(\.mood), ["neutral", "happy"], style.rawValue)
            XCTAssertEqual(locked.topSounds, open.topSounds, style.rawValue)
            XCTAssertEqual(locked.dailyChillPoints, open.dailyChillPoints, style.rawValue)
            XCTAssertEqual(locked.palette, open.palette, style.rawValue)
            XCTAssertEqual(locked.recentDays.map(\.label), open.recentDays.map(\.label), style.rawValue)
            XCTAssertEqual(locked.recentDays.map(\.chillScore), [84, 71, 66], style.rawValue)
            XCTAssertEqual(locked.recentDays.map(\.mood), [.neutral, .neutral, .neutral], style.rawValue)

            // A day goes by its date, worked out on this device, and not by what a paired
            // computer called it.
            XCTAssertEqual(open.recentDays.map(\.title), ["Launch Day", "Quiet Thursday", "Midweek"], style.rawValue)
            XCTAssertEqual(
                locked.recentDays.map(\.title), ["Friday, Jan 15", "Thursday, Jan 14", "Wednesday, Jan 13"],
                style.rawValue
            )
            switch style {
            case .todayCover, .recentGallery:
                XCTAssertEqual(open.featuredTitle, "Launch Day", style.rawValue)
                XCTAssertEqual(locked.featuredTitle, "Friday, Jan 15", style.rawValue)
                XCTAssertEqual(locked.featuredSubtitle, "Steady Strategist", style.rawValue)
            case .persona:
                // The persona's name is written by a model: locked, it is its archetype.
                XCTAssertEqual(open.featuredTitle, "The Night Editor", style.rawValue)
                XCTAssertEqual(locked.featuredTitle, "Steady Strategist", style.rawValue)
                XCTAssertNil(locked.featuredSubtitle, style.rawValue)
            case .weeklyMoods:
                XCTAssertEqual(locked.featuredTitle, open.featuredTitle, style.rawValue)
                XCTAssertEqual(locked.featuredTitle, "Steady Strategist", style.rawValue)
                XCTAssertNil(locked.featuredSubtitle, style.rawValue)
            }

            // What was said about it is gone, from every field.
            let written = contents(of: locked)
            for said in ["roadmap", "after dark", "argued", "Launch Day", "Quiet Thursday", "Midweek", "Night Editor",
                         "Grounded"] {
                XCTAssertFalse(written.contains(said), "\(style.rawValue): \(said)")
            }
        }

        // The caption is what the lock takes: with it off, it is the line under the title.
        let open = YapWidgetSnapshotBuilder.vibes(
            mac: computerVibes(), turns: [], dictations: [], privacyLockEnabled: false, now: now, calendar: utc
        )
        XCTAssertEqual(open.featuredSubtitle, "You argued about the secret roadmap.")
    }

    func testEveryCoverIsStrippedFromTodaysVibeInEveryViewWithTheLockOn() {
        // Which covers are private makes no difference: none of them is handed over.
        let hiddenSets: [Set<String>] = [[], [dayArtwork, personaArtwork], [dayArtwork, olderArtwork, personaArtwork]]
        for style in YapWidgetVibesStyle.allCases {
            for hidden in hiddenSets {
                let name = "\(style.rawValue) \(hidden.sorted())"
                var asked: [String] = []
                let locked = YapWidgetSnapshotBuilder.vibes(
                    mac: computerVibes(), turns: [], dictations: [],
                    privateCoverArtworkIDs: hidden,
                    style: style, privacyLockEnabled: true, now: now, calendar: utc,
                    localCoverURL: { asked.append($0); return self.local($0) },
                    mirroredArtworkURL: { asked.append($0); return self.mirrored($0) }
                )
                // Not the day's cover, not the persona's, and not a tile's: a cover made
                // from a private photo and one painted from nothing private alike.
                XCTAssertNil(locked.artworkFileURL, name)
                XCTAssertEqual(locked.recentDays.count, 3, name)
                XCTAssertEqual(locked.recentDays.map(\.artworkFileURL), [nil, nil, nil], name)
                XCTAssertNil(locked.drawableArtworkFileURL, name)
                // Not so much as asked for: a file that is never named is never read.
                XCTAssertEqual(asked, [], name)
                let written = contents(of: locked)
                for artwork in [dayArtwork, olderArtwork, personaArtwork, "widget-artwork", ".jpg"] {
                    XCTAssertFalse(written.contains(artwork), "\(name): \(artwork)")
                }
                // The day without its cover keeps its date, its score and its colors.
                XCTAssertFalse(locked.isEmpty, name)
                XCTAssertFalse(locked.showsLockedPlaceholder, name)
                XCTAssertTrue(locked.showsRedactedCovers, name)
                XCTAssertFalse(locked.featuredTitle.isEmpty, name)
                XCTAssertNotNil(locked.chillScore, name)
                XCTAssertFalse(locked.moodShares.isEmpty, name)
                XCTAssertEqual(locked.recentDays.first?.title, "Friday, Jan 15", name)
            }
        }

        // The covers are there to be had: with the lock off each of them is handed over.
        let open = YapWidgetSnapshotBuilder.vibes(
            mac: computerVibes(), turns: [], dictations: [], style: .recentGallery, privacyLockEnabled: false,
            now: now, calendar: utc, mirroredArtworkURL: { self.mirrored($0) }
        )
        XCTAssertEqual(open.artworkFileURL, mirrored(dayArtwork))
        XCTAssertEqual(open.recentDays.map(\.artworkFileURL), [mirrored(dayArtwork), mirrored(olderArtwork), nil])
        let persona = YapWidgetSnapshotBuilder.vibes(
            mac: computerVibes(), turns: [], dictations: [], style: .persona, privacyLockEnabled: false,
            now: now, calendar: utc, mirroredArtworkURL: { self.mirrored($0) }
        )
        XCTAssertEqual(persona.artworkFileURL, mirrored(personaArtwork))

        // The persona's own cover, with nothing private about it, goes with the lock too.
        let lockedPersona = YapWidgetSnapshotBuilder.vibes(
            mac: computerVibes(), turns: [], dictations: [],
            style: .persona, privacyLockEnabled: true, now: now, calendar: utc,
            mirroredArtworkURL: { self.mirrored($0) }
        )
        XCTAssertNil(lockedPersona.artworkFileURL)
        XCTAssertEqual(lockedPersona.chillScore, 80)
    }

    func testAPhotoTakenInYapIsNeverTheCoverWithTheLockOn() {
        // Three days, three photos chosen as their covers: a whiteboard, which has writing
        // on it, and two pictures taken to be covers, which have nothing to hide.
        let board = photo(.whiteboard, daysAgo: 0, text: "Launch plan\nShip Friday")
        let sunset = photo(.dayCover, daysAgo: 1)
        let garden = photo(.dayCover, daysAgo: 2)
        let photos = [board, sunset, garden]

        for style in YapWidgetVibesStyle.allCases {
            var asked: [String] = []
            let locked = YapWidgetSnapshotBuilder.vibes(
                mac: computerVibes(), turns: [], dictations: [], visualMoments: photos,
                style: style, privacyLockEnabled: true, now: now, calendar: utc,
                localCoverURL: { asked.append($0); return self.local($0) },
                mirroredArtworkURL: { asked.append($0); return self.mirrored($0) }
            )
            XCTAssertNil(locked.artworkFileURL, style.rawValue)
            XCTAssertEqual(locked.recentDays.map(\.artworkFileURL), [nil, nil, nil], style.rawValue)
            XCTAssertEqual(asked, [], style.rawValue)
            let written = contents(of: locked)
            for moment in photos {
                XCTAssertFalse(written.contains(moment.imageFilename), style.rawValue)
            }
            XCTAssertFalse(written.contains("visual-moments"), style.rawValue)
            XCTAssertFalse(written.contains("Launch plan"), style.rawValue)
        }

        // With the lock off the photos are the covers of their days, over the computer's.
        var asked: [String] = []
        let open = YapWidgetSnapshotBuilder.vibes(
            mac: computerVibes(), turns: [], dictations: [], visualMoments: photos,
            style: .recentGallery, privacyLockEnabled: false, now: now, calendar: utc,
            localCoverURL: { asked.append($0); return self.local($0) },
            mirroredArtworkURL: { self.mirrored($0) }
        )
        XCTAssertEqual(open.artworkFileURL, local(board.imageFilename))
        XCTAssertEqual(
            open.recentDays.map(\.artworkFileURL),
            [local(board.imageFilename), local(sunset.imageFilename), local(garden.imageFilename)]
        )
        XCTAssertEqual(Set(asked), Set(photos.map(\.imageFilename)))
    }

    func testALockedSnapshotHasNoCoverForTheWidgetToReadWhateverItHolds() {
        // Not one the builder makes: a snapshot with the lock on and a cover everywhere.
        let palette = YapLocalVibesBuilder.palette(for: .neutral, seed: "yap")
        func tile(_ date: String, _ artwork: String) -> YapVibesWidgetDayTile {
            YapVibesWidgetDayTile(
                date: date, label: date, title: date, mood: .neutral, chillScore: 80,
                artworkFileURL: mirrored(artwork), palette: palette
            )
        }
        func snapshot(locked: Bool) -> YapVibesWidgetSnapshot {
            YapVibesWidgetSnapshot(
                isPrivacyLocked: locked, isEmpty: false, featuredTitle: "Friday, Jan 15", dayLabel: "Today",
                artworkFileURL: local("cover.jpg"), palette: palette,
                recentDays: [tile("2027-01-15", dayArtwork), tile("2027-01-14", olderArtwork)]
            )
        }

        let locked = snapshot(locked: true)
        XCTAssertNil(locked.drawableArtworkFileURL)
        XCTAssertEqual(locked.recentDays.map { locked.drawableArtworkFileURL(for: $0) }, [nil, nil])
        XCTAssertTrue(locked.showsRedactedCovers)
        XCTAssertFalse(locked.showsLockedPlaceholder)

        let open = snapshot(locked: false)
        XCTAssertEqual(open.drawableArtworkFileURL, local("cover.jpg"))
        XCTAssertEqual(
            open.recentDays.map { open.drawableArtworkFileURL(for: $0) }, [mirrored(dayArtwork), mirrored(olderArtwork)]
        )
        XCTAssertFalse(open.showsRedactedCovers)

        // With nothing in it the lock is the whole widget, and there is no cover to redact.
        let nothing = YapVibesWidgetSnapshot(isPrivacyLocked: true, palette: palette)
        XCTAssertTrue(nothing.showsLockedPlaceholder)
        XCTAssertFalse(nothing.showsRedactedCovers)
        XCTAssertNil(nothing.drawableArtworkFileURL)
        XCTAssertEqual(YapWidgetPrivacy.lockIsOn, "Privacy Lock is on")
    }

    func testNothingWrittenAboutADayIsInTodaysVibeWithTheLockOn() {
        // Every line a paired computer or a model writes says "SECRET" here, and so does
        // everything a meeting holds: its title, summary, highlights and caption.
        var vibes = computerVibes()
        vibes.days = vibes.days.map { day in
            var day = day
            day.title = "SECRET title \(day.date)"
            day.caption = "SECRET caption"
            day.archetype = YapVibesArchetype(title: "Steady Strategist", summary: "SECRET day archetype summary")
            return day
        }
        vibes.persona = YapVibesPersona(
            title: "SECRET persona", summary: "SECRET persona summary", caption: "SECRET persona caption",
            artworkId: personaArtwork
        )
        vibes.trends.last7Days.archetype = YapVibesArchetype(
            title: "Steady Strategist", summary: "SECRET week archetype summary"
        )
        vibes.meetings = [
            YapVibesMeeting(
                id: "meeting-1", title: "SECRET meeting with Priya", createdAt: YapVibesDates.iso(now),
                date: "2027-01-15", speakerCount: 3, summary: "SECRET summary",
                highlights: ["SECRET quote from Priya"], caption: "SECRET meeting caption", artworkId: olderArtwork
            ),
        ]

        for style in YapWidgetVibesStyle.allCases {
            let open = YapWidgetSnapshotBuilder.vibes(
                mac: vibes, turns: [], dictations: [], style: style, privacyLockEnabled: false, now: now, calendar: utc
            )
            let locked = YapWidgetSnapshotBuilder.vibes(
                mac: vibes, turns: [], dictations: [], style: style, privacyLockEnabled: true, now: now, calendar: utc
            )
            // With the lock off the widget does show what was written.
            XCTAssertTrue(contents(of: open).contains("SECRET"), style.rawValue)
            let written = contents(of: locked)
            XCTAssertFalse(written.contains("SECRET"), "\(style.rawValue): \(written)")
            XCTAssertFalse(written.contains("Priya"), style.rawValue)
            XCTAssertFalse(locked.isEmpty, style.rawValue)
            // What is left to read is a date, the name of an archetype, or nothing.
            XCTAssertTrue(
                ["Friday, Jan 15", "Steady Strategist"].contains(locked.featuredTitle),
                "\(style.rawValue): \(locked.featuredTitle)"
            )
            XCTAssertTrue(
                [nil, "Steady Strategist"].contains(locked.featuredSubtitle),
                "\(style.rawValue): \(locked.featuredSubtitle ?? "")"
            )
        }

        // A persona with no archetype to go by is "Voice Persona", not its own name.
        vibes.trends.last7Days.archetype = nil
        let unnamed = YapWidgetSnapshotBuilder.vibes(
            mac: vibes, turns: [], dictations: [], style: .persona, privacyLockEnabled: true, now: now, calendar: utc
        )
        XCTAssertEqual(unnamed.featuredTitle, "Voice Persona")
        XCTAssertNil(unnamed.featuredSubtitle)
        XCTAssertFalse(contents(of: unnamed).contains("SECRET"))
    }

    func testADayIsDrawnInTheColorsOfItsMoodWithTheLockOn() {
        // A paired computer's palette is the colors of a cover.
        let ofCover = YapVibesPalette(
            dominant: YapVibesRGBColor(r: 0.9, g: 0.1, b: 0.1),
            secondary: YapVibesRGBColor(r: 0.1, g: 0.9, b: 0.1),
            accent: YapVibesRGBColor(r: 0.1, g: 0.1, b: 0.9)
        )
        var vibes = computerVibes()
        vibes.days = vibes.days.map { day in
            var day = day
            day.palette = ofCover
            return day
        }
        vibes.persona?.palette = ofCover

        for style in [YapWidgetVibesStyle.todayCover, .recentGallery, .persona] {
            let open = YapWidgetSnapshotBuilder.vibes(
                mac: vibes, turns: [], dictations: [], style: style, privacyLockEnabled: false, now: now, calendar: utc
            )
            XCTAssertEqual(open.palette, ofCover, style.rawValue)
            XCTAssertEqual(open.recentDays.map(\.palette), [ofCover, ofCover, ofCover], style.rawValue)

            let locked = YapWidgetSnapshotBuilder.vibes(
                mac: vibes, turns: [], dictations: [], style: style, privacyLockEnabled: true, now: now, calendar: utc
            )
            XCTAssertEqual(
                locked.palette,
                YapLocalVibesBuilder.palette(for: .neutral, seed: style == .persona ? "persona" : "2027-01-15"),
                style.rawValue
            )
            XCTAssertEqual(
                locked.recentDays.map(\.palette),
                ["2027-01-15", "2027-01-14", "2027-01-13"].map { YapLocalVibesBuilder.palette(for: .neutral, seed: $0) },
                style.rawValue
            )
            XCTAssertFalse(contents(of: locked).contains(ofCover.dominant.hex), style.rawValue)
        }
    }

    func testADayAPrivatePhotoWasSentForLosesItsCoverInTheGalleryToo() {
        let yesterday = now.addingTimeInterval(-86_400)
        let locked = YapWidgetSnapshotBuilder.vibes(
            mac: computerVibes(), turns: [], dictations: [],
            privateCoverDays: [YapPrivateCoverDay(dateKey: "2027-01-14", earliest: yesterday, latest: yesterday)],
            style: .recentGallery, privacyLockEnabled: true, now: now, calendar: utc,
            mirroredArtworkURL: { self.mirrored($0) }
        )
        let tiles = locked.recentDays
        XCTAssertEqual(tiles.map(\.date), ["2027-01-15", "2027-01-14", "2027-01-13"])
        XCTAssertNil(tiles[1].artworkFileURL)
        // The tile is still there, with everything about the day that is not its cover.
        XCTAssertEqual(tiles[1].label, "Yesterday")
        XCTAssertEqual(tiles[1].title, "Thursday, Jan 14")
        XCTAssertEqual(tiles[1].chillScore, 71)
        XCTAssertEqual(tiles[1].mood, .neutral)
        XCTAssertEqual(tiles[1].palette, YapLocalVibesBuilder.palette(for: .neutral, seed: "2027-01-14"))

        // With the lock off the same day has its cover, and what the computer called it.
        let open = YapWidgetSnapshotBuilder.vibes(
            mac: computerVibes(), turns: [], dictations: [],
            privateCoverDays: [YapPrivateCoverDay(dateKey: "2027-01-14", earliest: yesterday, latest: yesterday)],
            style: .recentGallery, privacyLockEnabled: false, now: now, calendar: utc,
            mirroredArtworkURL: { self.mirrored($0) }
        )
        XCTAssertEqual(open.recentDays[1].artworkFileURL, mirrored(olderArtwork))
        XCTAssertEqual(open.recentDays[1].title, "Quiet Thursday")
    }

    func testTodaysVibeIsTheLockItselfOnlyWhenNothingIsLeftToShow() {
        for style in YapWidgetVibesStyle.allCases {
            let nothing = YapWidgetSnapshotBuilder.vibes(
                mac: nil, turns: [], dictations: [], style: style, privacyLockEnabled: true, now: now, calendar: utc
            )
            XCTAssertTrue(nothing.isEmpty, style.rawValue)
            XCTAssertTrue(nothing.showsLockedPlaceholder, style.rawValue)
            XCTAssertNil(nothing.artworkFileURL, style.rawValue)
            XCTAssertEqual(nothing.recentDays, [], style.rawValue)

            // Nothing at all and no lock is the empty state, not the lock.
            let empty = YapWidgetSnapshotBuilder.vibes(
                mac: nil, turns: [], dictations: [], style: style, privacyLockEnabled: false, now: now, calendar: utc
            )
            XCTAssertTrue(empty.isEmpty, style.rawValue)
            XCTAssertFalse(empty.showsLockedPlaceholder, style.rawValue)
        }

        // A paired computer that withholds every Ambient moment and has nothing else.
        var withheld = YapVibesSnapshot(generatedAt: YapVibesDates.iso(now), macName: "Studio", timeZone: "UTC")
        withheld.ambientLocked = true
        let sealed = YapWidgetSnapshotBuilder.vibes(
            mac: withheld, turns: [], dictations: [], privacyLockEnabled: false, now: now, calendar: utc
        )
        XCTAssertTrue(sealed.isAmbientLocked)
        XCTAssertFalse(sealed.isPrivacyLocked)
        XCTAssertTrue(sealed.showsLockedPlaceholder)
    }

    func testTodaysVibeNeverHandsOverMoreThanItsWidgetDraws() {
        let snapshot = YapWidgetSnapshotBuilder.vibes(
            mac: computerVibes(), turns: [], dictations: [], style: .recentGallery, privacyLockEnabled: false,
            now: now, calendar: utc, mirroredArtworkURL: { self.mirrored($0) }
        )
        XCTAssertEqual(snapshot.topSounds.count, YapVibesWidgetSnapshot.soundLimit)
        XCTAssertEqual(snapshot.recentDays.count, YapVibesWidgetSnapshot.recentDayLimit)
        XCTAssertEqual(snapshot.dailyChillPoints.count, YapVibesWidgetSnapshot.chillPointLimit)
        XCTAssertEqual(YapVibesWidgetSnapshot.soundLimit, 3)
        XCTAssertEqual(YapVibesWidgetSnapshot.recentDayLimit, 3)
        XCTAssertEqual(YapVibesWidgetSnapshot.chillPointLimit, 7)
        // Oldest first and ending today: the last capsule of the sparkline is today's.
        XCTAssertEqual(snapshot.dailyChillPoints.first?.date, "2027-01-09")
        XCTAssertEqual(snapshot.dailyChillPoints.last?.date, YapVibesDates.dayKey(for: now, calendar: utc))
        // Three days are at most three covers, which is as many as one entry may read.
        XCTAssertLessThanOrEqual(snapshot.recentDays.filter { $0.artworkFileURL != nil }.count, 3)

        // One day is one tile, not three.
        var single = computerVibes()
        single.days = Array(single.days.prefix(1))
        let one = YapWidgetSnapshotBuilder.vibes(
            mac: single, turns: [], dictations: [], style: .recentGallery, privacyLockEnabled: false,
            now: now, calendar: utc
        )
        XCTAssertEqual(one.recentDays.map(\.label), ["Today"])
    }

    func testTodaysVibeOpensTheDayThePersonaOrTheTrends() throws {
        let snapshot = YapWidgetSnapshotBuilder.vibes(
            mac: computerVibes(), turns: [], dictations: [], privacyLockEnabled: false, now: now, calendar: utc
        )
        let day = try XCTUnwrap(snapshot.dayKey)
        XCTAssertEqual(YapWidgetLink.vibes(day: day).absoluteString, "yap://vibes?day=2027-01-15")
        XCTAssertEqual(
            snapshot.recentDays.map { YapWidgetLink.vibes(day: $0.date).absoluteString },
            ["yap://vibes?day=2027-01-15", "yap://vibes?day=2027-01-14", "yap://vibes?day=2027-01-13"]
        )
        XCTAssertEqual(YapWidgetLink.vibes(focus: .persona).absoluteString, "yap://vibes?focus=persona")
        XCTAssertEqual(YapWidgetLink.vibes(focus: .trends).absoluteString, "yap://vibes?focus=trends")
        // With no day to open, and for anything that is not a day, the Vibes tab itself.
        XCTAssertEqual(YapWidgetLink.vibes(day: nil).absoluteString, "yap://vibes")
        XCTAssertEqual(YapWidgetLink.vibes(day: "today&focus=persona").absoluteString, "yap://vibes")
        XCTAssertEqual(YapWidgetLink.vibes.absoluteString, "yap://vibes")
    }

    // MARK: - Voice Rhythm: Streaks

    func testAStreakCountsEveryDayOfTheMonthAndNoFurtherBack() {
        // Thirty days in a row, then five more before them.
        let thirty = (0..<30).map { dictation(40, daysAgo: $0) }
        let full = YapWidgetSnapshotBuilder.stats(
            mac: nil, turns: [], dictations: thirty, privacyLockEnabled: false, now: now, calendar: utc
        )
        XCTAssertEqual(full.activeStreakDays, 30)
        XCTAssertEqual(full.last30DayActivity.count, 30)
        XCTAssertEqual(full.last30DayActivity.filter { $0 > 0 }.count, 30)

        let longer = YapWidgetSnapshotBuilder.stats(
            mac: nil, turns: [], dictations: (0..<35).map { dictation(40, daysAgo: $0) },
            privacyLockEnabled: false, now: now, calendar: utc
        )
        // The widget looks back thirty days, so that is as long as a streak reads.
        XCTAssertEqual(longer.activeStreakDays, 30)
        XCTAssertEqual(longer.last30DayActivity.count, 30)
    }

    func testAStreakEndsAtTheFirstDayWithNothingInIt() {
        func streak(_ daysAgo: [Int]) -> Int {
            YapWidgetSnapshotBuilder.stats(
                mac: nil, turns: [], dictations: daysAgo.map { dictation(25, daysAgo: $0) },
                privacyLockEnabled: false, now: now, calendar: utc
            ).activeStreakDays
        }
        XCTAssertEqual(streak([]), 0)
        XCTAssertEqual(streak([0]), 1)
        XCTAssertEqual(streak([0, 1, 2, 3, 4, 5, 6]), 7)
        // Two dictations on one day are one day.
        XCTAssertEqual(streak([0, 0, 1, 1]), 2)
        // The day before yesterday is missing.
        XCTAssertEqual(streak([0, 1, 3, 4, 5]), 2)
        // Nothing yet today: yesterday's streak stands.
        XCTAssertEqual(streak([1, 2, 3]), 3)
        // Nothing today and nothing yesterday: it is over.
        XCTAssertEqual(streak([2, 3, 4]), 0)
        // Something today after a gap starts again at one.
        XCTAssertEqual(streak([0, 2, 3, 4]), 1)
        // A day outside the thirty the widget looks at is not counted at all.
        XCTAssertEqual(streak([30, 31]), 0)
    }

    func testADayThePairedComputerHeardCountsTowardsTheStreak() {
        // No words counted on this device: only the computer's points on the trend.
        let points = [
            YapVibesDailyPoint(date: "2027-01-12", chillScore: 60, sampleCount: 0, speakingMinutes: 0),
            YapVibesDailyPoint(date: "2027-01-13", chillScore: 70, sampleCount: 4, speakingMinutes: 0),
            YapVibesDailyPoint(date: "2027-01-14", chillScore: 72, sampleCount: 0, speakingMinutes: 6),
            YapVibesDailyPoint(date: "2027-01-15", chillScore: 75, sampleCount: 2, speakingMinutes: 0),
        ]
        let computer = YapVibesSnapshot(
            generatedAt: YapVibesDates.iso(now), macName: "Studio", timeZone: "UTC",
            trends: YapVibesTrends(daily: points)
        )
        let snapshot = YapWidgetSnapshotBuilder.stats(
            mac: computer, turns: [], dictations: [], privacyLockEnabled: false, now: now, calendar: utc
        )
        // The 15th, 14th and 13th; the 12th has a score but nobody was heard.
        XCTAssertEqual(snapshot.activeStreakDays, 3)
        XCTAssertEqual(snapshot.wordCount, 0)
        XCTAssertEqual(snapshot.chillScore, 75)
        // A day with anything in it shows on the month, however little.
        XCTAssertEqual(snapshot.last30DayActivity[29], 0.1, accuracy: 0.0001)
        XCTAssertEqual(snapshot.last30DayActivity[26], 0)
        XCTAssertEqual(snapshot.last30DayActivity.filter { $0 > 0 }.count, 3)
        XCTAssertEqual(snapshot.last7DayBars.last?.mood, nil)
    }

    // MARK: - Voice Rhythm: 7 Days And 30 Days

    func testSevenDaysAndThirtyDaysEndTodayAndStartWhereTheySay() {
        // The first and last day of the week, the first day outside it, the first day of
        // the month, and the day before that.
        let dictations = [
            dictation(100, daysAgo: 0), dictation(20, daysAgo: 6), dictation(3, daysAgo: 7),
            dictation(4_000, daysAgo: 29), dictation(50_000, daysAgo: 30),
        ]
        func stats(_ range: YapWidgetStatsWindow) -> YapStatsWidgetSnapshot {
            YapWidgetSnapshotBuilder.stats(
                mac: nil, turns: [], dictations: dictations, configuredRange: range,
                privacyLockEnabled: false, now: now, calendar: utc
            )
        }
        let today = stats(.today)
        XCTAssertEqual(today.wordCount, 100)
        XCTAssertEqual(today.dictationCount, 1)

        let week = stats(.week)
        XCTAssertEqual(week.wordCount, 120)
        XCTAssertEqual(week.dictationCount, 2)

        let month = stats(.month)
        XCTAssertEqual(month.wordCount, 4_123)
        XCTAssertEqual(month.dictationCount, 4)

        for snapshot in [today, week, month] {
            // Whatever range is shown, the goal, the streak and the charts are the same.
            XCTAssertFalse(snapshot.isRangeInteractive)
            XCTAssertEqual(snapshot.todayWordCount, 100)
            XCTAssertEqual(snapshot.goalProgress, 0.1, accuracy: 0.0001)
            XCTAssertEqual(snapshot.activeStreakDays, 1)
            XCTAssertEqual(snapshot.last7DayBars.map(\.value), [20, 0, 0, 0, 0, 0, 100])
            XCTAssertEqual(snapshot.last7DayBars.map(\.date).first, "2027-01-09")
            XCTAssertEqual(snapshot.last7DayBars.filter(\.isToday).map(\.date), ["2027-01-15"])
            XCTAssertEqual(snapshot.last30DayActivity.count, 30)
            // Thirty days ago is not one of the thirty.
            XCTAssertEqual(snapshot.last30DayActivity.filter { $0 > 0 }.count, 4)
            XCTAssertEqual(snapshot.last30DayActivity[0], 1)
        }
        XCTAssertEqual(today.range.shortLabel, "Today")
        XCTAssertEqual(week.range.shortLabel, "7D")
        XCTAssertEqual(month.range.shortLabel, "30D")
    }

    func testTheRangePillStepsTodaySevenDaysThirtyDaysAndBackAgain() {
        let (store, cleanUp) = makeStore()
        defer { cleanUp() }
        store.saveHistory([dictation(100, daysAgo: 0), dictation(20, daysAgo: 3), dictation(7, daysAgo: 12)])

        func shown(pinnedTo range: YapWidgetStatsWindow? = nil) -> YapStatsWidgetSnapshot {
            YapWidgetSnapshotBuilder.stats(store: store, configuredRange: range, now: now, calendar: utc)
        }
        XCTAssertEqual(shown().range, .today)
        XCTAssertTrue(shown().isRangeInteractive)
        XCTAssertEqual(shown().wordCount, 100)

        XCTAssertEqual(store.cycleWidgetStatsWindow(), .week)
        XCTAssertEqual(shown().range, .week)
        XCTAssertEqual(shown().wordCount, 120)

        XCTAssertEqual(store.cycleWidgetStatsWindow(), .month)
        XCTAssertEqual(shown().range, .month)
        XCTAssertEqual(shown().wordCount, 127)

        // A widget pinned to a range does not follow the pill of another one.
        XCTAssertEqual(shown(pinnedTo: .today).range, .today)
        XCTAssertFalse(shown(pinnedTo: .today).isRangeInteractive)
        XCTAssertEqual(shown(pinnedTo: .today).wordCount, 100)

        XCTAssertEqual(store.cycleWidgetStatsWindow(), .today)
        XCTAssertEqual(shown().range, .today)
        XCTAssertEqual(YapWidgetStatsWindow.allCases.map(\.next), [.week, .month, .today])
    }

    // MARK: - Voice Rhythm: The Word Goal

    func testEachWordGoalIsMeasuredAgainstTodaysWords() {
        func stats(words: Int, goal: Int) -> YapStatsWidgetSnapshot {
            YapWidgetSnapshotBuilder.stats(
                mac: nil, turns: [], dictations: words > 0 ? [dictation(words, daysAgo: 0)] : [],
                dailyGoalWords: goal, privacyLockEnabled: false, now: now, calendar: utc
            )
        }
        // The four goals the widget offers, against 1,250 words.
        let expected: [(goal: Int, progress: Double, percent: Int)] = [
            (500, 1, 250), (1_000, 1, 125), (2_500, 0.5, 50), (5_000, 0.25, 25),
        ]
        for item in expected {
            let snapshot = stats(words: 1_250, goal: item.goal)
            XCTAssertEqual(snapshot.dailyGoalWords, item.goal)
            XCTAssertEqual(snapshot.todayWordCount, 1_250)
            XCTAssertEqual(snapshot.goalProgress, item.progress, accuracy: 0.0001, "\(item.goal)")
            // The ring stops at full; the percentage says by how much the goal was beaten.
            XCTAssertEqual(snapshot.goalPercent, item.percent, "\(item.goal)")
        }

        // Exactly the goal is the goal met, and one word short is not.
        XCTAssertEqual(stats(words: 500, goal: 500).goalProgress, 1)
        XCTAssertEqual(stats(words: 500, goal: 500).goalPercent, 100)
        XCTAssertLessThan(stats(words: 499, goal: 500).goalProgress, 1)
        XCTAssertEqual(stats(words: 499, goal: 500).goalPercent, 100)
        XCTAssertEqual(stats(words: 497, goal: 500).goalPercent, 99)

        // Nothing said is nothing of any goal.
        XCTAssertEqual(stats(words: 0, goal: 1_000).goalProgress, 0)
        XCTAssertEqual(stats(words: 0, goal: 1_000).goalPercent, 0)

        // A goal of nothing, or less, is never met and never divides by zero.
        for goal in [0, -100] {
            let none = stats(words: 800, goal: goal)
            XCTAssertEqual(none.dailyGoalWords, 0)
            XCTAssertEqual(none.goalProgress, 0)
            XCTAssertEqual(none.goalPercent, 0)
        }
        XCTAssertEqual(YapStatsWidgetSnapshot.defaultDailyGoalWords, 1_000)
    }

    func testYesterdaysWordsNeverCountTowardsTodaysGoal() {
        let snapshot = YapWidgetSnapshotBuilder.stats(
            mac: nil, turns: [], dictations: [dictation(5_000, daysAgo: 1), dictation(100, daysAgo: 0)],
            configuredRange: .week, dailyGoalWords: 1_000, privacyLockEnabled: false, now: now, calendar: utc
        )
        XCTAssertEqual(snapshot.wordCount, 5_100)
        XCTAssertEqual(snapshot.todayWordCount, 100)
        XCTAssertEqual(snapshot.goalProgress, 0.1, accuracy: 0.0001)
        XCTAssertEqual(snapshot.goalPercent, 10)
    }

    // MARK: - Voice Rhythm And Privacy Lock

    func testVoiceRhythmHoldsNoNumberAtAllWithTheLockOn() {
        let (store, cleanUp) = makeStore()
        defer { cleanUp() }
        store.saveHistory((0..<9).map { dictation(300, daysAgo: $0) })
        store.saveVibesSnapshot(computerVibes())
        store.cycleWidgetStatsWindow()

        let open = YapWidgetSnapshotBuilder.stats(store: store, dailyGoalWords: 2_500, now: now, calendar: utc)
        XCTAssertFalse(open.isPrivacyLocked)
        XCTAssertGreaterThan(open.wordCount, 0)
        XCTAssertGreaterThan(open.activeStreakDays, 0)

        setPrivacyLock(true, in: store)
        let locked = YapWidgetSnapshotBuilder.stats(store: store, dailyGoalWords: 2_500, now: now, calendar: utc)
        XCTAssertTrue(locked.isPrivacyLocked)
        XCTAssertEqual(
            locked,
            YapStatsWidgetSnapshot(isPrivacyLocked: true, range: .week, isRangeInteractive: true, dailyGoalWords: 2_500)
        )
        XCTAssertEqual(locked.wordCount, 0)
        XCTAssertEqual(locked.todayWordCount, 0)
        XCTAssertEqual(locked.dictationCount, 0)
        XCTAssertEqual(locked.speakingMinutes, 0)
        XCTAssertEqual(locked.listeningMinutes, 0)
        XCTAssertEqual(locked.activeStreakDays, 0)
        XCTAssertNil(locked.chillScore)
        XCTAssertEqual(locked.goalProgress, 0)
        XCTAssertEqual(locked.goalPercent, 0)
        XCTAssertEqual(locked.last7DayBars, [])
        XCTAssertEqual(locked.last30DayActivity, [])
        XCTAssertEqual(locked.topSounds, [])
        // It is still drawn again at midnight, so the lock coming off is not what it waits for.
        XCTAssertEqual(
            locked.refreshPlan(now: now, calendar: utc).reloadAfter,
            YapWidgetSnapshotBuilder.startOfTomorrow(after: now, calendar: utc)
        )

        setPrivacyLock(false, in: store)
        XCTAssertEqual(YapWidgetSnapshotBuilder.stats(store: store, dailyGoalWords: 2_500, now: now, calendar: utc), open)
    }

    // MARK: - Midnight

    func testBothWidgetsAreDrawnAgainAtTheNextMidnight() throws {
        let midnight = now.addingTimeInterval(16 * 3_600) // Saturday 2027-01-16 00:00:00 UTC
        typealias Builder = YapWidgetSnapshotBuilder
        XCTAssertEqual(Builder.startOfTomorrow(after: now, calendar: utc), midnight)
        // The last second of the day, and the first of the next.
        XCTAssertEqual(Builder.startOfTomorrow(after: midnight.addingTimeInterval(-1), calendar: utc), midnight)
        XCTAssertEqual(
            Builder.startOfTomorrow(after: midnight, calendar: utc), midnight.addingTimeInterval(86_400)
        )
        // Midnight is where the device is, not in Greenwich: 13:30 in Kolkata, 10½ hours to go.
        XCTAssertEqual(
            Builder.startOfTomorrow(after: now, calendar: calendar(in: "Asia/Kolkata")),
            now.addingTimeInterval(10.5 * 3_600)
        )

        // The night the clocks go forward has 23 hours, and the widget is not an hour late.
        let pacific = calendar(in: "America/Los_Angeles")
        let springForward = try XCTUnwrap(
            pacific.date(from: DateComponents(year: 2027, month: 3, day: 14, hour: 1, minute: 30))
        )
        let nextDay = Builder.startOfTomorrow(after: springForward, calendar: pacific)
        XCTAssertEqual(nextDay.timeIntervalSince(pacific.startOfDay(for: springForward)), 23 * 3_600)
        XCTAssertEqual(pacific.dateComponents([.month, .day, .hour, .minute], from: nextDay),
                       DateComponents(month: 3, day: 15, hour: 0, minute: 0))

        let vibes = Builder.vibes(
            mac: computerVibes(), turns: [], dictations: [], privacyLockEnabled: false, now: now, calendar: utc
        )
        let stats = Builder.stats(
            mac: nil, turns: [], dictations: [dictation(300, daysAgo: 0)], privacyLockEnabled: false,
            now: now, calendar: utc
        )
        let plan = YapWidgetRefreshPlan(entryDates: [now], reloadAfter: midnight)
        // One entry, starting now, and the next asked for at midnight: never "never".
        XCTAssertEqual(vibes.refreshPlan(now: now, calendar: utc), plan)
        XCTAssertEqual(stats.refreshPlan(now: now, calendar: utc), plan)
        // Empty and locked widgets roll over as well.
        XCTAssertEqual(
            YapVibesWidgetSnapshot(palette: vibes.palette).refreshPlan(now: now, calendar: utc), plan
        )
        XCTAssertEqual(YapStatsWidgetSnapshot(isPrivacyLocked: true).refreshPlan(now: now, calendar: utc), plan)
    }

    func testTodaysCountStartsAgainAtMidnightAndTheStreakCarriesOver() {
        let midnight = now.addingTimeInterval(-8 * 3_600) // Friday 2027-01-15 00:00:00 UTC
        let lateLastNight = YapDictationItem(
            rawText: words(200), formattedText: words(200), createdAt: midnight.addingTimeInterval(-600)
        )
        func stats(at moment: Date) -> YapStatsWidgetSnapshot {
            YapWidgetSnapshotBuilder.stats(
                mac: nil, turns: [], dictations: [lateLastNight], dailyGoalWords: 500,
                privacyLockEnabled: false, now: moment, calendar: utc
            )
        }

        let before = stats(at: midnight.addingTimeInterval(-60))
        XCTAssertEqual(before.wordCount, 200)
        XCTAssertEqual(before.todayWordCount, 200)
        XCTAssertEqual(before.goalProgress, 0.4, accuracy: 0.0001)
        XCTAssertEqual(before.activeStreakDays, 1)
        XCTAssertEqual(before.last7DayBars.last?.date, "2027-01-14")
        XCTAssertEqual(before.last7DayBars.last?.value, 200)
        XCTAssertEqual(before.last7DayBars.last?.isToday, true)
        // The timeline entry made a minute before midnight is replaced at midnight.
        XCTAssertEqual(before.refreshPlan(now: midnight.addingTimeInterval(-60), calendar: utc).reloadAfter, midnight)

        let after = stats(at: midnight.addingTimeInterval(1))
        XCTAssertEqual(after.wordCount, 0)
        XCTAssertEqual(after.todayWordCount, 0)
        XCTAssertEqual(after.goalProgress, 0)
        XCTAssertEqual(after.goalPercent, 0)
        // A day that has only just started does not end a streak.
        XCTAssertEqual(after.activeStreakDays, 1)
        XCTAssertEqual(after.last7DayBars.map(\.value), [0, 0, 0, 0, 0, 200, 0])
        XCTAssertEqual(after.last7DayBars.last?.date, "2027-01-15")
        XCTAssertEqual(after.last7DayBars.map(\.isToday), [false, false, false, false, false, false, true])
        XCTAssertEqual(after.last30DayActivity.last, 0)
        XCTAssertEqual(after.last30DayActivity[28], 1)
        XCTAssertEqual(
            after.refreshPlan(now: midnight.addingTimeInterval(1), calendar: utc).reloadAfter,
            midnight.addingTimeInterval(86_400)
        )

        // And "Today" on Today's Vibe is "Yesterday" a second after midnight.
        func label(at moment: Date) -> String {
            YapWidgetSnapshotBuilder.vibes(
                mac: nil, turns: [], dictations: [lateLastNight], privacyLockEnabled: false,
                now: moment, calendar: utc
            ).dayLabel
        }
        XCTAssertEqual(label(at: midnight.addingTimeInterval(-60)), "Today")
        XCTAssertEqual(label(at: midnight.addingTimeInterval(1)), "Yesterday")
    }

    // MARK: - The Two Widget Files, Read From Their Source

    /// ios/YapCore/Tests/YapCoreTests/<this file> → ios
    private var ios: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private static let vibesFile = "YapVibesWidget.swift"
    private static let rhythmFile = "YapVoiceRhythmWidget.swift"
    private static let widgetFiles = [vibesFile, rhythmFile]

    /// A widget file without its comments: they explain, among other things, which words
    /// may not be used, and are not exported with a build.
    private func code(_ name: String) throws -> String {
        let url = ios.appendingPathComponent("YapLiveActivity/Widgets/\(name)")
        return try String(contentsOf: url, encoding: .utf8)
            .components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }

    /// From `opening` to the brace that closes it. An opening that stops short of its
    /// brace, the first words of a function, is followed to the brace its body starts with.
    private func block(in code: String, from opening: String, file: StaticString = #filePath, line: UInt = #line) -> String {
        guard let start = code.range(of: opening) else {
            XCTFail("\(opening) is missing", file: file, line: line)
            return ""
        }
        var bodyStart = start.upperBound
        if !opening.hasSuffix("{") {
            guard let brace = code.range(of: "{", range: start.upperBound..<code.endIndex) else {
                XCTFail("\(opening) has no body", file: file, line: line)
                return ""
            }
            bodyStart = brace.upperBound
        }
        var depth = 1
        var index = bodyStart
        while index < code.endIndex {
            if code[index] == "{" { depth += 1 }
            if code[index] == "}" { depth -= 1 }
            if depth == 0 { return String(code[start.lowerBound...index]) }
            index = code.index(after: index)
        }
        XCTFail("\(opening) is never closed", file: file, line: line)
        return ""
    }

    /// What is between double quotes: titles, descriptions, labels, symbol names.
    private func stringLiterals(in code: String) -> [String] {
        let regex = try! NSRegularExpression(pattern: #""((?:[^"\\\n]|\\.)*)""#)
        let range = NSRange(code.startIndex..., in: code)
        return regex.matches(in: code, range: range).compactMap { match in
            Range(match.range(at: 1), in: code).map { String(code[$0]) }
        }
    }

    /// What is written between `opening` and the next `closing` after it.
    private func text(in code: String, from opening: String, to closing: String, file: StaticString = #filePath, line: UInt = #line) -> String {
        guard let start = code.range(of: opening),
              let end = code.range(of: closing, range: start.upperBound..<code.endIndex) else {
            XCTFail("\(opening) … \(closing) is missing", file: file, line: line)
            return ""
        }
        return String(code[start.upperBound..<end.lowerBound])
    }

    /// Every match of the first group of `pattern` in `code`.
    private func captures(_ pattern: String, in code: String) -> [String] {
        let regex = try! NSRegularExpression(pattern: pattern)
        let range = NSRange(code.startIndex..., in: code)
        return regex.matches(in: code, range: range).compactMap { match in
            Range(match.range(at: 1), in: code).map { String(code[$0]) }
        }
    }

    private func count(of needle: String, in code: String) -> Int {
        code.components(separatedBy: needle).count - 1
    }

    /// The modifiers chained onto each place `needle` is written: the lines after it that
    /// start with a dot.
    private func modifierChains(after needle: String, in code: String) -> [[String]] {
        let lines = code.components(separatedBy: "\n")
        return lines.indices.filter { lines[$0].contains(needle) }.map { index in
            Array(lines[(index + 1)...].prefix { $0.trimmingCharacters(in: .whitespaces).hasPrefix(".") })
                .map { $0.trimmingCharacters(in: .whitespaces) }
        }
    }

    /// Products and features of the platform's maker. App Store Connect turns a build down
    /// when an intent, a parameter, an option or a widget's name or description has one.
    private static let forbiddenWords = [
        "Apple", "iPhone", "iPad", "Mac", "MacBook", "iMac", "Siri", "Dynamic Island", "Lock Screen",
        "Home Screen", "Control Center", "Action Button", "StandBy", "Watch", "AirPods", "iOS", "macOS",
        "watchOS", "visionOS", "Spotlight", "Shortcuts", "Safari", "iCloud",
    ]

    /// The forbidden words in `text`, as whole words in any case: "Mac", not "machine".
    private func forbiddenWords(in text: String) -> [String] {
        Self.forbiddenWords.filter { word in
            let pattern = "\\b" + NSRegularExpression.escapedPattern(for: word) + "\\b"
            return text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
        }
    }

    func testNoPlatformTrademarksInTheVibesAndRhythmWidgets() throws {
        XCTAssertEqual(Self.forbiddenWords.count, 23)
        // The check itself: whole words, in any case, and nothing that only contains one.
        XCTAssertEqual(forbiddenWords(in: "Shown on your lock screen and in standby"), ["Lock Screen", "StandBy"])
        XCTAssertEqual(forbiddenWords(in: "Synced from your Mac to your iphone"), ["iPhone", "Mac"])
        XCTAssertEqual(forbiddenWords(in: "A stopwatch on a machine, locked, on screen, on this device"), [])

        var checked = 0
        for name in Self.widgetFiles {
            let literals = stringLiterals(in: try code(name))
            XCTAssertGreaterThan(literals.count, 40, name)
            for literal in literals {
                XCTAssertEqual(forbiddenWords(in: literal), [], "\(name): \"\(literal)\"")
                checked += 1
            }
        }
        XCTAssertGreaterThan(checked, 100)

        // The words the two widgets take from YapCore instead of writing themselves.
        let shared = [YapWidgetPrivacy.lockedTitle]
            + YapVibeMood.allCases.flatMap { [$0.label, $0.symbolName] }
            + YapWidgetStatsWindow.allCases.flatMap { [$0.shortLabel, $0.displayTitle] }
            + YapSoundTag.allCases.flatMap { [$0.displayLabel, $0.symbolName] }
            + ["Today", "Yesterday", "Voice Persona", "Last 7 Days", "7-Day Moods"]
        for text in shared {
            XCTAssertEqual(forbiddenWords(in: text), [], text)
        }
    }

    func testTheGalleryNamesAndTheSettingsAreTheApprovedCopy() throws {
        let vibes = try code(Self.vibesFile)
        XCTAssertTrue(vibes.contains(#".configurationDisplayName("Today's Vibe")"#))
        XCTAssertTrue(vibes.contains(
            #".description("Display your daily album cover art, voice persona, chill score, and mood spectrum.")"#
        ))
        let vibesIntent = block(in: vibes, from: "struct YapVibesConfigIntent: WidgetConfigurationIntent {")
        XCTAssertTrue(vibesIntent.contains(#"static let title: LocalizedStringResource = "Configure Vibe""#))
        XCTAssertTrue(vibesIntent.contains(
            #"static let description = IntentDescription("Choose which vibe view, cover art, and metrics to show.")"#
        ))
        XCTAssertEqual(
            captures(#"@Parameter\(title: "([^"]+)""#, in: vibesIntent),
            ["View", "Show Cover Art", "Show Chill Score", "Show Top Sounds"]
        )
        XCTAssertTrue(vibesIntent.contains(#"@Parameter(title: "View", default: .todayCover)"#))
        XCTAssertEqual(count(of: "default: true)", in: vibesIntent), 3)
        let style = block(in: vibes, from: "enum YapVibesWidgetStyleOption: String, AppEnum {")
        XCTAssertTrue(style.contains(#"static let typeDisplayRepresentation: TypeDisplayRepresentation = "View""#))
        for title in ["Latest Day Cover", "Voice Persona", "7-Day Moods", "Recent Days"] {
            XCTAssertTrue(style.contains("\"\(title)\","), title)
        }

        let rhythm = try code(Self.rhythmFile)
        XCTAssertTrue(rhythm.contains(#".configurationDisplayName("Voice Rhythm")"#))
        XCTAssertTrue(rhythm.contains(
            #".description("Track daily words spoken, active streak, goal progress, and 30-day rhythm.")"#
        ))
        let rhythmIntent = block(in: rhythm, from: "struct YapVoiceRhythmConfigIntent: WidgetConfigurationIntent {")
        XCTAssertTrue(rhythmIntent.contains(#"static let title: LocalizedStringResource = "Configure Voice Rhythm""#))
        XCTAssertTrue(rhythmIntent.contains(
            #"IntentDescription("Choose your primary metric, time range, and daily word goal.")"#
        ))
        XCTAssertEqual(
            captures(#"@Parameter\(title: "([^"]+)""#, in: rhythmIntent),
            ["Primary Metric", "Range", "Daily Word Goal"]
        )
        XCTAssertTrue(rhythmIntent.contains(#"@Parameter(title: "Primary Metric", default: .words)"#))
        XCTAssertTrue(rhythmIntent.contains(#"@Parameter(title: "Range", default: .auto)"#))
        XCTAssertTrue(rhythmIntent.contains(#"@Parameter(title: "Daily Word Goal", default: .oneThousand)"#))
        let metric = block(in: rhythm, from: "enum YapStatsMetricOption: String, AppEnum {")
        XCTAssertTrue(metric.contains(#"TypeDisplayRepresentation = "Metric""#))
        for title in ["Words Spoken", "Speaking Time", "Active Streak", "Dictations", "Chill Score"] {
            XCTAssertTrue(metric.contains("\"\(title)\","), title)
        }
        let range = block(in: rhythm, from: "enum YapStatsRangeOption: String, AppEnum {")
        XCTAssertTrue(range.contains(#"TypeDisplayRepresentation = "Range""#))
        for title in ["Interactive (Today / 7D / 30D)", "Today", "Last 7 Days", "Last 30 Days"] {
            XCTAssertTrue(range.contains("\"\(title)\","), title)
        }
        let goal = block(in: rhythm, from: "enum YapWordGoalOption: Int, AppEnum {")
        XCTAssertTrue(goal.contains(#"TypeDisplayRepresentation = "Daily Word Goal""#))
        for title in ["500 words", "1,000 words", "2,500 words", "5,000 words"] {
            XCTAssertTrue(goal.contains("\"\(title)\","), title)
        }

        // A widget's settings are an intent as the system expects one. Hidden from the
        // system, the sheet that edits a widget has nothing to open.
        for intent in [vibesIntent, rhythmIntent] {
            XCTAssertFalse(intent.contains("isDiscoverable"))
        }
    }

    func testBothWidgetsAreConfiguredWithAnAppIntentUnderTheirOwnKind() throws {
        XCTAssertEqual(YapWidgetKind.vibes, "com.yap-dictate.ios.widget.vibes")
        XCTAssertEqual(YapWidgetKind.stats, "com.yap-dictate.ios.widget.stats")
        let expected: [(file: String, widget: String, kind: String, intent: String, provider: String)] = [
            (Self.vibesFile, "YapVibesWidget", "vibes", "YapVibesConfigIntent", "YapVibesTimelineProvider"),
            (Self.rhythmFile, "YapVoiceRhythmWidget", "stats", "YapVoiceRhythmConfigIntent", "YapVoiceRhythmTimelineProvider"),
        ]
        for item in expected {
            let source = try code(item.file)
            let widget = block(in: source, from: "struct \(item.widget): Widget {")
            XCTAssertTrue(widget.contains("AppIntentConfiguration("), item.file)
            XCTAssertTrue(widget.contains("kind: YapWidgetKind.\(item.kind),"), item.file)
            XCTAssertTrue(widget.contains("intent: \(item.intent).self,"), item.file)
            XCTAssertTrue(widget.contains("provider: \(item.provider)()"), item.file)
            XCTAssertTrue(source.contains("struct \(item.intent): WidgetConfigurationIntent {"), item.file)
            XCTAssertTrue(source.contains("struct \(item.provider): AppIntentTimelineProvider {"), item.file)
            // One widget a file, and neither of the older ways of configuring one.
            XCTAssertEqual(count(of: ": Widget {", in: source), 1, item.file)
            XCTAssertEqual(count(of: "AppIntentConfiguration(", in: source), 1, item.file)
            let older = source.replacingOccurrences(of: "AppIntentConfiguration(", with: "")
            XCTAssertFalse(older.contains("StaticConfiguration("), item.file)
            XCTAssertFalse(older.contains("IntentConfiguration("), item.file)
            XCTAssertFalse(source.contains("INIntent"), item.file)
            // The kind is YapCore's, never typed out a second time.
            XCTAssertFalse(source.contains("com.yap-dictate"), item.file)

            // Every family the suite gives this widget, on the locked device and off it.
            let families = text(in: widget, from: ".supportedFamilies([", to: "])")
            XCTAssertEqual(
                captures(#"\.(\w+),"#, in: families),
                ["accessoryInline", "accessoryCircular", "accessoryRectangular",
                 "systemSmall", "systemMedium", "systemLarge"],
                item.file
            )
            // And each one is laid out for itself, with the medium one as what is left.
            let content = block(in: source, from: "private var content: some View {")
            for family in ["accessoryInline", "accessoryCircular", "accessoryRectangular", "systemSmall", "systemLarge"] {
                XCTAssertTrue(content.contains("case .\(family):"), "\(item.file): \(family)")
            }
            XCTAssertTrue(content.contains("default:"), item.file)
        }
    }

    func testWhatAWidgetCanBeSetToIsWhatYapCoreUnderstands() throws {
        let vibes = try code(Self.vibesFile)
        let style = block(in: vibes, from: "enum YapVibesWidgetStyleOption: String, AppEnum {")
        let styleMap = block(in: style, from: "var style: YapWidgetVibesStyle {")
        XCTAssertEqual(captures(#"(?m)^    case (\w+)$"#, in: style), YapWidgetVibesStyle.allCases.map(\.rawValue))
        for value in YapWidgetVibesStyle.allCases.map(\.rawValue) {
            XCTAssertTrue(styleMap.contains("case .\(value): return .\(value)"), value)
        }
        // The three switches reach the builder and the views, and are not just settings.
        let provider = block(in: vibes, from: "struct YapVibesTimelineProvider: AppIntentTimelineProvider {")
        XCTAssertTrue(provider.contains("YapWidgetSnapshotBuilder.vibes("))
        XCTAssertTrue(provider.contains("store: YapSharedStore.shared,"))
        XCTAssertTrue(provider.contains("showArtwork: configuration.showArtwork,"))
        XCTAssertTrue(provider.contains("showsChillScore: configuration.showChillScore,"))
        XCTAssertTrue(provider.contains("showsTopSounds: configuration.showTopSounds"))

        let rhythm = try code(Self.rhythmFile)
        let range = block(in: rhythm, from: "enum YapStatsRangeOption: String, AppEnum {")
        let rangeMap = block(in: range, from: "var window: YapWidgetStatsWindow? {")
        XCTAssertEqual(
            captures(#"(?m)^    case (\w+)$"#, in: range), ["auto"] + YapWidgetStatsWindow.allCases.map(\.rawValue)
        )
        // Left interactive, the widget follows its pill; otherwise it is pinned.
        XCTAssertTrue(rangeMap.contains("case .auto: return nil"))
        for value in YapWidgetStatsWindow.allCases.map(\.rawValue) {
            XCTAssertTrue(rangeMap.contains("case .\(value): return .\(value)"), value)
        }
        let goal = block(in: rhythm, from: "enum YapWordGoalOption: Int, AppEnum {")
        XCTAssertEqual(captures(#"case \w+ = (\d+)"#, in: goal), ["500", "1000", "2500", "5000"])
        XCTAssertTrue(goal.contains("case oneThousand = \(YapStatsWidgetSnapshot.defaultDailyGoalWords)"))
        let rhythmProvider = block(in: rhythm, from: "struct YapVoiceRhythmTimelineProvider: AppIntentTimelineProvider {")
        XCTAssertTrue(rhythmProvider.contains("YapWidgetSnapshotBuilder.stats("))
        XCTAssertTrue(rhythmProvider.contains("store: YapSharedStore.shared,"))
        XCTAssertTrue(rhythmProvider.contains("configuredRange: configuration.range.window,"))
        XCTAssertTrue(rhythmProvider.contains("dailyGoalWords: configuration.dailyWordGoal.rawValue,"))
        XCTAssertTrue(rhythmProvider.contains("metric: configuration.metric"))

        // Neither widget reads the store past the builder, where Privacy Lock is applied.
        for name in Self.widgetFiles {
            let source = try code(name)
            XCTAssertEqual(count(of: "YapSharedStore.shared", in: source), 1, name)
            for reach in [".load", ".save", "UserDefaults", "FileManager", "URLSession", "UIPasteboard"] {
                XCTAssertFalse(source.contains(reach), "\(name): \(reach)")
            }
        }
    }

    func testBothWidgetsAskForTheNextTimelineAtMidnight() throws {
        for name in Self.widgetFiles {
            let source = try code(name)
            let timeline = block(in: source, from: "func timeline(")
            // The plan is YapCore's (`refreshPlan`), tested above; here it is only carried out.
            XCTAssertTrue(timeline.contains("entry.snapshot.refreshPlan(now: now)"), name)
            XCTAssertTrue(timeline.contains("plan.entryDates.map"), name)
            XCTAssertTrue(timeline.contains("policy: plan.reloadAfter.map { .after($0) } ?? .never"), name)
            XCTAssertFalse(timeline.contains(".atEnd"), name)
            // What is in the store, and the same moment for the entry and for the plan.
            XCTAssertEqual(count(of: "Date()", in: timeline), 1, name)
            XCTAssertTrue(timeline.contains("Self.entry(for: configuration, now: now)"), name)
            // The gallery and the loading state are never somebody's own numbers.
            let placeholder = block(in: source, from: "func placeholder(in context: Context)")
            XCTAssertTrue(placeholder.contains("Sample.snapshot(now: now"), name)
            XCTAssertFalse(placeholder.contains("YapSharedStore"), name)
        }
    }

    func testTheLockComesBeforeAnythingIsDrawn() throws {
        let vibes = block(in: try code(Self.vibesFile), from: "private var content: some View {")
        let vibesLock = try XCTUnwrap(vibes.range(of: "if entry.snapshot.showsLockedPlaceholder {"))
        let vibesEmpty = try XCTUnwrap(vibes.range(of: "} else if entry.snapshot.isEmpty {"))
        let vibesFamilies = try XCTUnwrap(vibes.range(of: "switch family {"))
        XCTAssertLessThan(vibesLock.lowerBound, vibesEmpty.lowerBound)
        XCTAssertLessThan(vibesEmpty.lowerBound, vibesFamilies.lowerBound)
        XCTAssertEqual(count(of: "YapWidgetLockedView(", in: vibes), 1)
        XCTAssertTrue(vibes.contains(#"inlineTitle: "Vibes locked""#))

        let rhythm = block(in: try code(Self.rhythmFile), from: "private var content: some View {")
        let rhythmLock = try XCTUnwrap(rhythm.range(of: "if entry.snapshot.isPrivacyLocked {"))
        let rhythmEmpty = try XCTUnwrap(rhythm.range(of: "} else if entry.isEmpty {"))
        let rhythmFamilies = try XCTUnwrap(rhythm.range(of: "switch family {"))
        XCTAssertLessThan(rhythmLock.lowerBound, rhythmEmpty.lowerBound)
        XCTAssertLessThan(rhythmEmpty.lowerBound, rhythmFamilies.lowerBound)
        XCTAssertEqual(count(of: "YapWidgetLockedView(", in: rhythm), 1)
        XCTAssertTrue(rhythm.contains(#"inlineTitle: "Stats locked""#))
        // A locked Voice Rhythm is never mistaken for one with nothing in it.
        let isEmpty = block(in: try code(Self.rhythmFile), from: "var isEmpty: Bool {")
        XCTAssertTrue(isEmpty.contains("!snapshot.isPrivacyLocked"))

        // The sample shown in the gallery never stands in for the lock.
        let vibesPreview = block(in: try code(Self.vibesFile), from: "func snapshot(for configuration:")
        XCTAssertTrue(vibesPreview.contains(
            "guard context.isPreview, entry.snapshot.isEmpty, !entry.snapshot.showsLockedPlaceholder else {"
        ))
        let rhythmPreview = block(in: try code(Self.rhythmFile), from: "func snapshot(for configuration:")
        XCTAssertTrue(rhythmPreview.contains("guard context.isPreview, entry.isEmpty else { return entry }"))

        // Both have something to say when there is nothing to show.
        XCTAssertTrue(vibes.contains("YapVibesEmptyView("))
        XCTAssertTrue(try code(Self.vibesFile).contains(#"title: "No Vibes Yet""#))
        XCTAssertTrue(try code(Self.vibesFile).contains(
            #"detail: "Dictate or start Ambient Listening to paint your day.""#
        ))
        XCTAssertTrue(rhythm.contains("YapWidgetEmptyView("))
    }

    func testWhatADayIsCalledIsHiddenWhenTheDeviceIsLocked() throws {
        let vibes = try code(Self.vibesFile)
        // A day's title and the line under it, wherever they are drawn.
        for needle in ["Text(entry.snapshot.featuredTitle)", "Text(subtitle)", "Text(day.title)"] {
            let chains = modifierChains(after: needle, in: vibes)
            XCTAssertGreaterThanOrEqual(chains.count, needle == "Text(day.title)" ? 1 : 2, needle)
            for chain in chains {
                XCTAssertTrue(chain.contains(".privacySensitive()"), "\(needle): \(chain)")
            }
        }
        // The one line above the clock never has a title on it: a mood and a number.
        let inline = block(in: vibes, from: "var inlineText: String {")
        XCTAssertFalse(inline.contains("featuredTitle"))
        XCTAssertFalse(inline.contains("featuredSubtitle"))
        // Nor does the rectangle, unless it is the persona's name, which is then hidden.
        let compact = block(in: vibes, from: "var compactTitle: String {")
        XCTAssertEqual(count(of: "snapshot.featuredTitle", in: compact), 1)
        XCTAssertTrue(compact.contains("case .persona: return snapshot.featuredTitle"))
        let rectangle = block(in: vibes, from: "private struct YapVibesRectangularView: View {")
        XCTAssertTrue(rectangle.contains(".privacySensitive(entry.style == .persona)"))
        XCTAssertFalse(rectangle.contains("featuredSubtitle"))
        // Nothing in the file writes a caption any other way, and nothing in it holds the
        // Vibes themselves: only the snapshot the lock has already been applied to.
        XCTAssertEqual(count(of: "entry.snapshot.featuredSubtitle", in: vibes), count(of: "Text(subtitle)", in: vibes))
        XCTAssertEqual(count(of: "snapshot.featuredSubtitle", in: vibes), 2)
        for model in ["YapVibesDay", "YapVibesPersona", "YapVibesSnapshot", "YapVibesMeeting", "YapVisualMoment"] {
            XCTAssertFalse(vibes.contains(model), model)
        }
    }

    func testNoCoverIsReadByTodaysVibeWithTheLockOn() throws {
        let vibes = try code(Self.vibesFile)

        // The file of a cover is only ever taken from what has none for a locked snapshot.
        // The snapshot's own field is not read anywhere in the widget, for a day or a tile.
        XCTAssertEqual(count(of: "artworkFileURL", in: vibes.replacingOccurrences(of: "drawableArtworkFileURL", with: "")), 0)
        XCTAssertEqual(count(of: "fileURL: entry.snapshot.drawableArtworkFileURL,", in: vibes), 3)
        XCTAssertEqual(count(of: "fileURL: entry.largeHeroArtworkURL,", in: vibes), 2)
        XCTAssertEqual(count(of: "fileURL: entry.snapshot.drawableArtworkFileURL(for: day),", in: vibes), 1)
        let hero = block(in: vibes, from: "var largeHeroArtworkURL: URL? {")
        XCTAssertEqual(count(of: "snapshot.drawableArtworkFileURL", in: hero), 3)
        XCTAssertTrue(hero.contains("snapshot.drawableArtworkFileURL(for: $0) != nil"))

        // Every cover drawn is told whether the lock is on, from the snapshot itself. The
        // cover cannot be made without being told: `isLocked` has no default.
        XCTAssertEqual(count(of: "YapVibesCover(", in: vibes), 6)
        XCTAssertEqual(count(of: "isLocked: entry.snapshot.isPrivacyLocked,", in: vibes), 6)
        // Nothing else is ever handed over as the file of a cover.
        XCTAssertEqual(Set(captures(#"fileURL: ([^\n,]+)"#, in: vibes)), [
            "URL?", "fileURL", "entry.snapshot.drawableArtworkFileURL", "entry.largeHeroArtworkURL",
            "entry.snapshot.drawableArtworkFileURL(for: day)",
        ])
        let cover = block(in: vibes, from: "private struct YapVibesCover: View {")
        XCTAssertTrue(cover.contains("let isLocked: Bool\n"))

        // The lock is asked before anything else, and a locked cover is not the view that
        // reads a picture: that one is only reached with the lock off.
        let body = block(in: cover, from: "var body: some View {")
        let lock = try XCTUnwrap(body.range(of: "if isLocked {"))
        let locked = try XCTUnwrap(body.range(of: "YapVibesLockedCover("))
        let unlocked = try XCTUnwrap(body.range(of: "} else if renderingMode == .fullColor || fileURL != nil {"))
        let reader = try XCTUnwrap(body.range(of: "YapWidgetArtworkView("))
        XCTAssertEqual(body.range(of: "if ")?.lowerBound, lock.lowerBound)
        XCTAssertLessThan(lock.lowerBound, locked.lowerBound)
        XCTAssertLessThan(locked.lowerBound, unlocked.lowerBound)
        XCTAssertLessThan(unlocked.lowerBound, reader.lowerBound)
        XCTAssertEqual(count(of: "YapWidgetArtworkView(", in: vibes), 1)
        XCTAssertEqual(count(of: "YapVibesLockedCover(", in: vibes), 1)

        // What is drawn instead is handed colors and nothing else: no file, no loader.
        let lockedCover = block(in: vibes, from: "private struct YapVibesLockedCover: View {")
        for reads in ["fileURL", "URL", "YapWidgetArtworkView", "YapWidgetImageLoader", "entry", "snapshot"] {
            XCTAssertFalse(lockedCover.contains(reads), reads)
        }
        XCTAssertEqual(captures(#"(?m)^    (?:let|var) ([A-Za-z]+)"#, in: lockedCover).sorted(), ["body", "palette", "showsLock"])
        XCTAssertTrue(lockedCover.contains("YapWidgetPaletteGradient(palette: palette)"))
        XCTAssertTrue(lockedCover.contains(#"Image(systemName: "lock.fill")"#))
        XCTAssertTrue(lockedCover.contains(".accessibilityLabel(YapWidgetPrivacy.lockIsOn)"))

        // The loader is named for its sizes and for how many pictures an entry may read,
        // and is never asked for a picture here.
        for use in captures(#"YapWidgetImageLoader\.([A-Za-z]+)"#, in: vibes) {
            XCTAssertTrue(["grid", "hero", "maxThumbnailsPerEntry"].contains(use), use)
        }

        // Over a cover with words on it the lock is a badge, and there is one wherever
        // the cover fills the widget. It is drawn for a locked day and for nothing else.
        let badge = block(in: vibes, from: "private struct YapVibesLockBadge: View {")
        XCTAssertTrue(badge.contains(#"Image(systemName: "lock.fill")"#))
        XCTAssertTrue(badge.contains("Text(YapWidgetPrivacy.lockIsOn)"))
        XCTAssertFalse(badge.contains("entry"))
        XCTAssertFalse(badge.contains("snapshot"))
        XCTAssertEqual(count(of: "YapVibesLockBadge(", in: vibes), 2)
        XCTAssertEqual(count(of: "if entry.snapshot.showsRedactedCovers {", in: vibes), 2)
        for view in ["private struct YapVibesSmallView: View {", "private struct YapVibesLargeView: View {"] {
            let drawn = block(in: block(in: vibes, from: view), from: "if entry.snapshot.showsRedactedCovers {")
            XCTAssertTrue(drawn.contains("YapVibesLockBadge("), view)
        }
        // Everywhere else the lock is on the cover itself: a square beside the words, or
        // a tile. Only the two covers with a badge over them are drawn without it.
        XCTAssertTrue(cover.contains("YapVibesLockedCover(palette: palette, showsLock: showsLockOnCover)"))
        XCTAssertTrue(cover.contains("var showsLockOnCover = true\n"))
        XCTAssertEqual(count(of: "showsLockOnCover: false,", in: vibes), 2)
        XCTAssertEqual(count(of: "showsLockOnCover: ", in: vibes), 2)

        // What the model answers for a locked snapshot: no file, whatever it holds.
        let models = try String(
            contentsOf: ios.appendingPathComponent("YapCore/Sources/YapCore/YapWidgetModels.swift"), encoding: .utf8
        )
        let snapshot = block(in: models, from: "public struct YapVibesWidgetSnapshot: Equatable, Sendable {")
        XCTAssertTrue(
            block(in: snapshot, from: "public var drawableArtworkFileURL: URL? {")
                .contains("isPrivacyLocked ? nil : artworkFileURL")
        )
        XCTAssertTrue(
            block(in: snapshot, from: "public func drawableArtworkFileURL(for day: YapVibesWidgetDayTile) -> URL? {")
                .contains("isPrivacyLocked ? nil : day.artworkFileURL")
        )
    }

    func testTheBuilderAsksForNoCoverWithTheLockOn() throws {
        let builder = try String(
            contentsOf: ios.appendingPathComponent("YapCore/Sources/YapCore/YapWidgetSnapshotBuilder.swift"),
            encoding: .utf8
        )
        let vibes = text(in: builder, from: "// MARK: - Today's Vibe", to: "// MARK: - Recent Dictations")
        // Both ways to a cover stop at the lock before they name a file.
        let mirrored = block(in: vibes, from: "func mirrored(_ id: String?) -> URL? {")
        XCTAssertTrue(mirrored.contains("guard !privacyLockEnabled, showArtwork, let id,"))
        let artwork = block(in: vibes, from: "func artwork(of day: YapVibesDay) -> URL? {")
        XCTAssertTrue(artwork.contains("guard !privacyLockEnabled, showArtwork else { return nil }"))
        let guarded = try XCTUnwrap(artwork.range(of: "guard !privacyLockEnabled"))
        let named = try XCTUnwrap(artwork.range(of: "localCoverURL(filename)"))
        XCTAssertLessThan(guarded.lowerBound, named.lowerBound)
        // And there is no third: a cover is only ever set from one of the two.
        XCTAssertEqual(captures(#"artworkFileURL(?::| =) ([^\n]+)"#, in: vibes).sorted(), [
            "artwork(of: day)", "artwork(of: day),", "mirrored(persona?.artworkId)",
        ])
        XCTAssertEqual(count(of: "localCoverURL(", in: vibes), 1)
        XCTAssertEqual(count(of: "mirroredArtworkURL(", in: vibes), 1)
    }

    func testCoversAreOnlyEverDrawnAsThumbnails() throws {
        let vibes = try code(Self.vibesFile)
        // One place draws a cover, and it is the shared view that asks for a thumbnail.
        XCTAssertEqual(count(of: "YapWidgetArtworkView(", in: vibes), 1)
        XCTAssertTrue(block(in: vibes, from: "private struct YapVibesCover: View {").contains("YapWidgetArtworkView("))
        for whole in ["UIImage", "Image(uiImage", "CGImage", "Data(contentsOf", "Image(decorative", "AsyncImage",
                      "YapWidgetImageLoader.thumbnail"] {
            XCTAssertFalse(vibes.contains(whole), whole)
        }
        // Every size asked for is one of the loader's own, or smaller.
        let sizes = Set(captures(#"maxPixelSize: ([A-Za-z0-9_.]+)"#, in: vibes))
        XCTAssertEqual(sizes, ["maxPixelSize", "YapWidgetImageLoader.grid", "YapWidgetImageLoader.hero", "200"])
        XCTAssertTrue(vibes.contains("var maxPixelSize = YapWidgetImageLoader.grid"))
        // A small widget is a 240 pixel cover, a medium and a large one 360, a tile 200.
        XCTAssertEqual(count(of: "maxPixelSize: YapWidgetImageLoader.hero", in: vibes), 3)
        XCTAssertEqual(count(of: "maxPixelSize: 200", in: vibes), 1)

        // Three tiles and a cover over them would be four pictures: one entry reads three.
        let hero = block(in: vibes, from: "var largeHeroArtworkURL: URL? {")
        XCTAssertTrue(hero.contains("guard style == .recentGallery else { return snapshot.drawableArtworkFileURL }"))
        XCTAssertTrue(hero.contains(
            "pictures < YapWidgetImageLoader.maxThumbnailsPerEntry ? snapshot.drawableArtworkFileURL : nil"
        ))
        let large = block(in: vibes, from: "private struct YapVibesLargeView: View {")
        XCTAssertEqual(count(of: "fileURL: entry.largeHeroArtworkURL,", in: large), 2)
        XCTAssertFalse(large.contains("fileURL: entry.snapshot.drawableArtworkFileURL,"))
        XCTAssertTrue(large.contains("entry.snapshot.recentDays.prefix(YapVibesWidgetSnapshot.recentDayLimit)"))

        // In the tinted and clear appearances a cover keeps its own colors, as the sleeve
        // of a record does, and nothing but a cover asks the shared view for that. In
        // grays a dark cover is nearly clear, and on a gradient it was a white square.
        let views = try code("YapWidgetSharedViews.swift")
        let artwork = block(in: views, from: "struct YapWidgetArtworkView: View {")
        XCTAssertTrue(artwork.contains(".yapAccentedRendering(keepsColor: keepsColorInAccentedMode)"))
        XCTAssertTrue(artwork.contains("YapWidgetImageLoader.thumbnail(at: fileURL, maxPixelSize: maxPixelSize)"))
        XCTAssertTrue(artwork.contains("var keepsColorInAccentedMode = false"))
        let cover = block(in: vibes, from: "private struct YapVibesCover: View {")
        XCTAssertEqual(count(of: "keepsColorInAccentedMode: true", in: cover), 1)
        XCTAssertEqual(count(of: "keepsColorInAccentedMode", in: vibes), 1)
        XCTAssertTrue(views.contains("self.widgetAccentedRenderingMode(keepsColor ? .fullColor : .desaturated)"))
        // A locked cover is the day's colors, and those only in full color.
        let lockedCover = block(in: vibes, from: "private struct YapVibesLockedCover: View {")
        XCTAssertTrue(lockedCover.contains(
            "if renderingMode == .fullColor {\n                YapWidgetPaletteGradient(palette: palette)\n            } else {"
        ))

        // Voice Rhythm has no picture in it at all, and every image in either is a symbol.
        let rhythm = try code(Self.rhythmFile)
        for picture in ["YapWidgetArtworkView", "YapWidgetImageLoader", "UIImage", "CGImage", "artworkFileURL"] {
            XCTAssertFalse(rhythm.contains(picture), picture)
        }
        for source in [vibes, rhythm] {
            XCTAssertEqual(count(of: "Image(", in: source), count(of: "Image(systemName: ", in: source))
        }
    }

    func testTheOnlyButtonOnEitherWidgetIsTheRangePill() throws {
        // Today's Vibe is a picture with a way in: no buttons over the cover.
        let vibes = try code(Self.vibesFile)
        XCTAssertFalse(vibes.contains("Button("))
        XCTAssertFalse(vibes.contains("Toggle("))
        XCTAssertEqual(count(of: "Link(destination: ", in: vibes), 1)
        XCTAssertTrue(vibes.contains("Link(destination: YapWidgetLink.vibes(day: day.date)) {"))
        let url = block(in: vibes, from: "var url: URL {")
        XCTAssertTrue(url.contains("case .todayCover: return YapWidgetLink.vibes(day: snapshot.dayKey)"))
        XCTAssertTrue(url.contains("case .persona: return YapWidgetLink.vibes(focus: .persona)"))
        XCTAssertTrue(url.contains("case .weeklyMoods: return YapWidgetLink.vibes(focus: .trends)"))
        XCTAssertTrue(url.contains("case .recentGallery: return YapWidgetLink.vibes"))
        XCTAssertEqual(count(of: ".widgetURL(entry.url)", in: vibes), 3)

        let rhythm = try code(Self.rhythmFile)
        XCTAssertEqual(count(of: "Button(", in: rhythm), 1)
        XCTAssertFalse(rhythm.contains("Toggle("))
        XCTAssertFalse(rhythm.contains("Link("))
        let pill = block(in: rhythm, from: "private struct YapRhythmRangePill: View {")
        XCTAssertTrue(pill.contains("Button(intent: YapWidgetSelectStatsWindowIntent()) {"))
        // Only a widget left on its interactive range has a pill that can be pressed.
        let interactive = try XCTUnwrap(pill.range(of: "if snapshot.isRangeInteractive {"))
        let button = try XCTUnwrap(pill.range(of: "Button(intent:"))
        let pinned = try XCTUnwrap(pill.range(of: "} else {"))
        XCTAssertLessThan(interactive.lowerBound, button.lowerBound)
        XCTAssertLessThan(button.lowerBound, pinned.lowerBound)
        // On the medium and large widgets, and nowhere on the locked device.
        XCTAssertEqual(count(of: "YapRhythmRangePill(snapshot: entry.snapshot)", in: rhythm), 2)
        XCTAssertTrue(block(in: rhythm, from: "private struct YapRhythmMediumView: View {").contains("YapRhythmRangePill("))
        XCTAssertTrue(block(in: rhythm, from: "private struct YapRhythmLargeView: View {").contains("YapRhythmRangePill("))
        XCTAssertTrue(rhythm.contains("static let url = YapWidgetLink.vibes(focus: .trends)"))
        XCTAssertEqual(count(of: ".widgetURL(YapVoiceRhythmEntry.url)", in: rhythm), 1)

        // No intent but the range pill's and each widget's own settings, and no link
        // spelled out by hand.
        for (name, source) in [(Self.vibesFile, vibes), (Self.rhythmFile, rhythm)] {
            let intents = Set(captures(#"\b(Yap\w+Intent)\b"#, in: source))
            let own = name == Self.vibesFile ? "YapVibesConfigIntent" : "YapVoiceRhythmConfigIntent"
            let allowed: Set<String> = name == Self.vibesFile ? [own] : [own, "YapWidgetSelectStatsWindowIntent"]
            XCTAssertEqual(intents, allowed, name)
            XCTAssertFalse(source.contains("yap://"), name)
            XCTAssertFalse(source.contains("URL(string:"), name)
        }
    }

    func testNothingNewerThanTheOldestSystemIsUsedWithoutTheSharedGuards() throws {
        for name in Self.widgetFiles {
            let source = try code(name)
            // What only newer systems have is behind a check in the shared views, once.
            for newer in ["#available", "@available", "MeshGradient", "widgetAccentedRenderingMode",
                          "ControlWidget", "#if ", "containerBackground("] {
                XCTAssertFalse(source.contains(newer), "\(name): \(newer)")
            }
            // Each draws itself for one color as well as for all of them.
            XCTAssertTrue(source.contains("@Environment(\\.widgetRenderingMode) private var renderingMode"), name)
            XCTAssertTrue(source.contains("renderingMode == .fullColor"), name)
            XCTAssertTrue(source.contains(".widgetAccentable()"), name)
            XCTAssertTrue(source.contains("@Environment(\\.showsWidgetContainerBackground) private var showsBackground"), name)
            // Red is for a microphone being recorded, and neither of these records.
            for color in ["Color.red", "YapWidgetTheme.recording", "Color.orange", ".tint("] {
                XCTAssertFalse(source.contains(color), "\(name): \(color)")
            }
            // Orange is only ever drawn where there is color to draw it in.
            for line in source.components(separatedBy: "\n") where line.contains("YapWidgetTheme.accent") {
                XCTAssertTrue(line.contains("renderingMode == .fullColor"), "\(name): \(line)")
            }
        }
        let vibes = try code(Self.vibesFile)
        // A cover goes to the edge of its widget; a card keeps the system's own background.
        XCTAssertEqual(count(of: ".contentMarginsDisabled()", in: vibes), 1)
        XCTAssertTrue(vibes.contains(".yapWidgetArtBackground()"))
        XCTAssertTrue(vibes.contains(".yapWidgetCardBackground()"))
        XCTAssertTrue(vibes.contains("@Environment(\\.widgetContentMargins) private var margins"))
        let rhythm = try code(Self.rhythmFile)
        XCTAssertEqual(count(of: ".yapWidgetCardBackground()", in: rhythm), 1)
        XCTAssertFalse(rhythm.contains("contentMarginsDisabled"))
        XCTAssertFalse(rhythm.contains("yapWidgetArtBackground"))
        // On the locked device a number sits in a gauge, on the system's own backdrop.
        for source in [vibes, rhythm] {
            XCTAssertTrue(source.contains(".gaugeStyle(.accessoryCircular)"))
        }
        XCTAssertTrue(vibes.contains("AccessoryWidgetBackground()"))
    }

    func testTheTwoWidgetFilesImportNothingHeavy() throws {
        let allowed: Set<String> = [
            "YapCore", "WidgetKit", "AppIntents", "SwiftUI", "UIKit", "ImageIO", "CoreGraphics", "Foundation",
        ]
        for name in Self.widgetFiles {
            let url = ios.appendingPathComponent("YapLiveActivity/Widgets/\(name)")
            let imported = Set(try String(contentsOf: url, encoding: .utf8)
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { $0.hasPrefix("import ") || $0.hasPrefix("@preconcurrency import ") }
                .compactMap { $0.components(separatedBy: " ").last })
            XCTAssertEqual(imported, ["AppIntents", "SwiftUI", "WidgetKit", "YapCore"], name)
            XCTAssertTrue(imported.isSubset(of: allowed), name)
        }
    }
}
