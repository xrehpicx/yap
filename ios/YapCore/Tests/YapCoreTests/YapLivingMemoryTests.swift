import XCTest
@testable import YapCore

/// Living Memory: the evening radio recap, place chapters, the card before a meeting, the
/// 30 second rewind, and cards made from a photo of a placard, a receipt or a menu.
final class YapLivingMemoryTests: XCTestCase {
    private var calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        return calendar
    }()

    /// Monday, December 21, 2026.
    private func at(_ hour: Int, _ minute: Int = 0, day: Int = 21) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
    }

    // MARK: - Radio

    private func compose(
        moments: [YapRadioMoment] = [], clips: [YapRadioClip] = [], saved: [YapRadioSavedItem] = [],
        locked: Bool = false, budget: Double = 90
    ) -> YapDailyRadioScript {
        YapDailyRadioComposer.compose(
            day: at(21), moments: moments, clips: clips, savedItems: saved,
            privacyLockEnabled: locked, budgetSeconds: budget, calendar: calendar
        )
    }

    private func busyDay() -> (moments: [YapRadioMoment], clips: [YapRadioClip], saved: [YapRadioSavedItem]) {
        let long = "We talked about the launch and everything that still has to happen before it can go out"
        return (
            (0..<30).map { .init(timestamp: at(8, $0 * 10), title: "\(long) \($0)") },
            (0..<30).map {
                .init(kind: $0 % 2 == 0 ? .laughter : .highlight, sourceID: "a", offsetSeconds: Double($0) * 60,
                      durationSeconds: 12, timestamp: at(9, $0), score: Double($0) / 30)
            },
            (0..<30).map { .init(title: "\(long) \($0)", savedAt: at(10, $0)) }
        )
    }

    func testRadioNeverRunsOverNinetySeconds() {
        let day = busyDay()
        for budget in [90, 500, 60, 30, 20] as [Double] {
            let script = compose(moments: day.moments, clips: day.clips, saved: day.saved, budget: budget)
            XCTAssertFalse(script.isEmpty)
            XCTAssertLessThanOrEqual(script.totalSeconds, min(budget, 90))
            // Back to back, with nothing overlapping.
            var clock = 0.0
            for segment in script.segments {
                XCTAssertEqual(segment.startSeconds, clock, accuracy: 0.0001)
                XCTAssertGreaterThan(segment.seconds, 0)
                clock += segment.seconds
                if case .audioClipSegment = segment { XCTAssertLessThanOrEqual(segment.seconds, 4) }
            }
            XCTAssertEqual(script.segments.last?.spokenText, "That was your Monday. Good night.")
        }
        for budget in [0, -5, 3, .nan] as [Double] {
            XCTAssertTrue(compose(moments: day.moments, budget: budget).isEmpty)
        }
    }

    func testRadioPlaysMomentsThenLaughterThenSavedItems() {
        let near = YapRadioClip(kind: .highlight, sourceID: "a", offsetSeconds: 40, timestamp: at(9, 0))
        let laugh = YapRadioClip(kind: .laughter, sourceID: "b", offsetSeconds: 12.5, durationSeconds: 9, timestamp: at(8))
        let item = YapRadioSavedItem(title: "Tartine\nBakery", savedAt: at(7))
        let moments = [
            YapRadioMoment(bookmark: YapMomentBookmark(timestamp: at(15, 5))),
            YapRadioMoment(timestamp: at(9), title: "Maya got the job"),
        ]
        let script = compose(moments: moments, clips: [laugh, near], saved: [item])

        XCTAssertEqual(script.narratorVoice, "caramel-2")
        XCTAssertEqual(script.segments.map { segment -> String in
            switch segment {
            case .narrationSegment(let text, _, _): return text
            case .audioClipSegment(_, let source, let offset, _, let seconds): return "\(source)@\(offset)+\(seconds)"
            case .savedHighlightSegment(let id, let text, _, _): return id == item.id ? text : "?"
            }
        }, [
            "Good evening. This is the soundtrack of your Monday.",
            "At 9:00 AM, you marked this: Maya got the job",
            "a@40.0+4.0",
            "At 3:05 PM, you marked a moment.",
            "Here is what had you laughing.",
            "b@12.5+4.0",
            "You saved this for later: Tartine Bakery",
            "That was your Monday. Good night.",
        ])
        // The order things are handed over in makes no difference.
        XCTAssertEqual(script, compose(moments: moments.reversed(), clips: [near, laugh], saved: [item]))
    }

    func testRadioFallsBackToWhatThereIs() {
        let laugh = YapRadioClip(kind: .laughter, sourceID: "b", offsetSeconds: 1, timestamp: at(8))
        XCTAssertEqual(compose(clips: [laugh]).segments.count, 4)
        XCTAssertEqual(compose(saved: [.init(title: "A reel", savedAt: at(8))]).segments.count, 3)
        XCTAssertTrue(compose().isEmpty)
        // Yesterday, blank, too short and broken: nothing to play.
        XCTAssertTrue(compose(
            moments: [.init(timestamp: at(9, day: 20))],
            clips: [
                .init(kind: .laughter, sourceID: "b", offsetSeconds: 1, durationSeconds: 0.1, timestamp: at(8)),
                .init(kind: .laughter, sourceID: "b", offsetSeconds: .nan, timestamp: at(8)),
                .init(kind: .laughter, sourceID: "b", offsetSeconds: -4, timestamp: at(8)),
            ],
            saved: [.init(title: " \n ", savedAt: at(8))]
        ).isEmpty)
        // The same laugh found twice is played once.
        let again = YapRadioClip(kind: .laughter, sourceID: "b", offsetSeconds: 3, timestamp: at(8))
        XCTAssertEqual(compose(clips: [laugh, again]).segments.count, 4)
    }

    func testRadioIsRefusedUnderPrivacyLock() {
        let day = busyDay()
        let locked = compose(moments: day.moments, clips: day.clips, saved: day.saved, locked: true)
        XCTAssertTrue(locked.isPrivacyLocked)
        XCTAssertTrue(locked.isEmpty)
        XCTAssertEqual(locked.totalSeconds, 0)
        XCTAssertEqual(compose(moments: day.moments).redacted(), locked)
    }

    // MARK: - Chapters

    private func chapters(_ visits: [(String, Date, Bool)], enabled: Bool = true, locked: Bool = false) -> [YapNeighborhoodChapter] {
        YapNeighborhoodChapterEngine.chapters(
            from: visits.map { YapPlaceVisit(label: $0.0, enteredAt: $0.1, isKnownPlace: $0.2) },
            isEnabled: enabled, privacyLockEnabled: locked, calendar: calendar
        )
    }

    func testChapterTitles() {
        let day = chapters([
            ("Office", at(13), true), ("Home", at(7), true), ("Valencia St", at(11), false),
            ("Mission Dolores", at(18), false), ("Home", at(23), true),
        ])
        XCTAssertEqual(day.map(\.title), [
            "Morning at Home", "Coffee · Valencia St", "Afternoon at Office", "Evening · Mission Dolores", "Night at Home",
        ])
        XCTAssertEqual(day.map(\.end), [at(11), at(13), at(18), at(23), nil])
        XCTAssertEqual(Set(day.map(\.id)).count, day.count)
    }

    func testALongMorningIsNotCoffee() {
        XCTAssertEqual(chapters([("Valencia St", at(8), false), ("Home", at(11), true)]).first?.title, "Morning · Valencia St")
        XCTAssertEqual(chapters([("Valencia St", at(8), false), ("Home", at(10), true)]).first?.title, "Coffee · Valencia St")
    }

    func testJitterIsCoalesced() {
        // Back within eight minutes, by way of one place or two.
        XCTAssertEqual(chapters([
            ("Home", at(7), true), ("Valencia St", at(8), false), ("home", at(8, 7), true),
            ("Valencia St", at(9), false), ("Guerrero St", at(9, 3), false), ("Home", at(9, 6), true),
        ]).map(\.title), ["Morning at Home"])
        // Eight minutes is a visit.
        XCTAssertEqual(chapters([
            ("Home", at(7), true), ("Valencia St", at(8), false), ("Home", at(8, 8), true),
        ]).count, 3)
        // Reported again without having left, and again the next day.
        XCTAssertEqual(chapters([
            ("Home", at(7), true), ("Home", at(12), true), ("Home", at(8, day: 22), true),
        ]).map(\.start), [at(7), at(8, day: 22)])
    }

    func testChaptersAreOptInAndHiddenByPrivacyLock() {
        let visits = [("Home", at(7), true)]
        XCTAssertEqual(chapters(visits).count, 1)
        XCTAssertTrue(chapters(visits, enabled: false).isEmpty)
        XCTAssertTrue(chapters(visits, locked: true).isEmpty)
    }

    func testOnlyCoarseLabelsAreEverStored() throws {
        func label(_ raw: String, known: Bool = false) -> String {
            YapPlaceVisit(label: raw, enteredAt: at(8), isKnownPlace: known).label
        }
        XCTAssertEqual(label("742 Valencia St, San Francisco, CA 94110"), "Valencia St")
        XCTAssertEqual(label("221B Baker Street"), "Baker Street")
        XCTAssertEqual(label("Hauptstraße 12"), "Hauptstraße")
        XCTAssertEqual(label("24th St"), "24th St")
        XCTAssertEqual(label("Pier 39"), "Pier 39")
        XCTAssertEqual(label("24 Hour Fitness", known: true), "24 Hour Fitness")
        XCTAssertEqual(label("742 Valencia St, San Francisco", known: true), "Valencia St")
        for exact in ["37.7599, -122.4148", "Home (37.7599,-122.4148)", "37°45'35\"N", "849VQHQ5+XX", "94110", " "] {
            XCTAssertEqual(label(exact), "", exact)
            XCTAssertEqual(label(exact, known: true), "", exact)
        }
        XCTAssertTrue(chapters([("37.7599, -122.4148", at(8), false)]).isEmpty)
        XCTAssertTrue(chapters([("37 45 35 N, 122 24 53 W", at(8), true)]).isEmpty)

        // The same goes for what is read back, and there is no field for anything else.
        let json = #"{"label":"742 Valencia St","enteredAt":0,"latitude":37.7599,"longitude":-122.4148}"#
        let visit = try JSONDecoder().decode(YapPlaceVisit.self, from: Data(json.utf8))
        XCTAssertEqual(visit.label, "Valencia St")
        let stored = try JSONSerialization.jsonObject(with: JSONEncoder().encode(visit)) as? [String: Any]
        XCTAssertEqual(stored.map { Set($0.keys) }, ["label", "enteredAt", "isKnownPlace"])
    }

    func testCoordinatesAreRefusedHoweverTheyAreWritten() {
        let coordinates = [
            // Degrees, minutes and seconds
            "37 45 35 N, 122 24 53 W", "37 45 35 N 122 24 53 W", "37 45 35N,122 24 53W", "N 37 45 35, W 122 24 53",
            "N37 45 35 W122 24 53", "37/45/35 N / 122/24/53 W", "37-45-35-N 122-24-53-W", "37:45:35N 122:24:53W",
            "37,45,35,N,122,24,53,W", "37 45 35.2 n, 122 24 53.9 w", "37 45 35 S; 122 24 53 E",
            "37°45'35\"N 122°24'53\"W", "37° 45′ 35″ N, 122° 24′ 53″ W", "37º45'35\" N", "37 45' 35\" N, 122 24' 53\" W",
            "37 45’ 35” N", "37d45m35sN 122d24m53sW", "37 deg 45 min 35 sec North, 122 deg 24 min 53 sec West",
            "37 degrees 45 minutes and 35 seconds north", "374535N 1222453W", "N374535 W1222453", "374535N1222453W",
            "３７ ４５ ３５ Ｎ, １２２ ２４ ５３ Ｗ",
            // Without a side, or only one of the two axes
            "37 45 35, 122 24 53", "37 45 35", "-37 45 35, +122 24 53", "37 45 35 N", "W 122 24 53",
            // Degrees and minutes, or degrees alone
            "37 45 N, 122 24 W", "N 37 45 W 122 24", "37 45.58 N", "37 45 N", "37 45, 122 24", "37.7 N, 122.4 W",
            "37 N 122 W", "37 45 1/2 N, 122 24 1/2 W", "N 37 1/2, W 122 1/2", "37 45 35 1/2", "Lat 37 Long 122", "37 45 N, 122 24 O",
            // Among words
            "Home 37 45 35 N, 122 24 53 W", "Home (37 45 35 N, 122 24 53 W)", "37 45 35 N, 122 24 53 W Home",
        ]
        for text in coordinates {
            for known in [true, false] {
                let visit = YapPlaceVisit(label: text, enteredAt: at(8), isKnownPlace: known)
                XCTAssertEqual(visit.label, "", "\(text), known: \(known)")
            }
        }
    }

    func testSignedAndFractionalPairsAreRefused() {
        let pairs = [
            "+37.7, -122", "-37½, +122½", "37.7, -122", "+37, -122", "-37.0, 122.0", "37.7, -122.4", "37.7, 122", "37, 122.4",
            "37, -122", "-37, 122", "+37, 122", "37, +122", "-37,-122", "+37.7,-122", "+37.7 , -122", "- 37, 122", "37.7; -122", "+37;-122",
            // The other way round, and the edges
            "-122, +37.7", "122.4, 37", "-90, 180", "+0, -0", "51.5, -.1",
            // Other minus signs, and full-width and Arabic characters
            "−37, 122", "37, −122", "–37, –122", "‑37, ‑122", "＋37.7， －122", "+٣٧, -١٢٢",
            // Fractions
            "37½, 122½", "37½, 122", "37, 122¼", "-37¾, 122", "37⅓, -122⅔", "37⅛, 122⅞", "37⅐, 122⅑", "37 ½, 122 ½", "51½, -½",
            "-37 1/2, +122 1/2", "-37 1⁄2, 122", "37, 122 1/2", "122; 37 1/2", "37½ N, 122½ W", "37½°, 122½°", "37½ 122½", "37½°",
            // A side on one of them
            "37 N, 122", "37, 122 W", "N 37, 122", "37, W122", "37S, 122",
            // Without a comma
            "+37.7 -122", "+37 -122", "-37 -122", "-37 122", "37 +122", "+37-122", "+37+122", "37.7 -122", "+37.7/-122", "+37.7 | -122",
            "(+37.7) (-122)", "+37.7), (-122",
            // Without a comma, and the sign on the second number, the first, or both
            "½ -½", "51½ -⅛", "37 −122", "-½ ½", "-51½ ⅛", "−37 122", "-½ -½", "−37 −122", "½ +½", "⅛ -51½", "122 -37", "37 -122", "37 –122",
            "37 ‑122", "37 −122½", "37½ −122", "51 1/2 -1/8", "½ −½", "37 -.5", "37−122", "37 − 122", "− 37 − 122", "-37/122", "37/-122",
            "37 / -122", "-37-122", "37--122", "37 (-122)", "(37) -122", "37 N -122", "٣٧ -١٢٢", "12 -14",
            // A fraction or a side on either number
            "51½ 122", "51 122½", "½ 122", "37 1/2 122", "N 37 122", "37 N 122", "37 122 W",
        ]
        for pair in pairs {
            for text in [pair, "Home (\(pair))", "Home \(pair)", "\(pair), Home", "Home [\(pair)] Valencia St"] {
                for known in [true, false] {
                    XCTAssertEqual(YapPlaceVisit(label: text, enteredAt: at(8), isKnownPlace: known).label, "", "\(text), known: \(known)")
                }
                XCTAssertTrue(chapters([(text, at(8), true)]).isEmpty, text)
            }
        }
    }

    func testLabelsAreBoundedInBytes() throws {
        let accents = String(repeating: "\u{301}", count: 2_000_000)
        let huge = [
            "accent on a letter": "e" + accents, "after a name": "Valencia St" + accents, "before a name": accents + "Valencia St",
            "accents alone": accents, "on a number": "742" + accents + " Valencia", "on a coordinate": "37" + accents + ".7, -122",
            "in every word": String(repeating: "Vale\u{301}ncia ", count: 300_000), "digits": String(repeating: "7", count: 4_000_000),
        ]
        for (name, raw) in huge {
            XCTAssertGreaterThan(raw.utf8.count, 3_000_000, name)
            let json = try JSONEncoder().encode(["label": raw])
            let read = try JSONDecoder().decode([String: String].self, from: json)["label"] ?? ""
            for text in [raw, read] {
                let visit = YapPlaceVisit(label: text, enteredAt: at(8), isKnownPlace: true)
                XCTAssertEqual(visit.label.utf8.count, 0, name)
                XCTAssertTrue(chapters([(text, at(8), true)]).isEmpty, name)
            }
            XCTAssertLessThan(milliseconds { _ = YapPlaceVisit(label: raw, enteredAt: at(8), isKnownPlace: true) }, 50, name)
        }

        // Around both limits: a few whole characters are kept, and reading them back changes nothing.
        for marks in [0, 1, 5, 6, 7, 12, 13, 30, 100, 238, 239, 240, 241, 509, 510, 511, 512] {
            for letters in [1, 2, 4, 10, 39, 40, 41, 200] {
                for space in ["", " "] {
                    let raw = String(repeating: "e" + String(repeating: "\u{301}", count: marks) + space, count: letters)
                    guard let label = YapNeighborhoodChapterEngine.coarseLabel(raw) else {
                        // Too long to begin with, or one letter that is over the limit by itself.
                        XCTAssertTrue(raw.utf8.count > 1_024 || 1 + 2 * marks > 480, "\(marks) \(letters)")
                        continue
                    }
                    XCTAssertLessThanOrEqual(raw.utf8.count, 1_024)
                    XCTAssertLessThanOrEqual(label.utf8.count, 480)
                    XCTAssertLessThanOrEqual(label.count, 40)
                    XCTAssertTrue(YapNeighborhoodChapterEngine.coarseLabel(label)?.utf8.elementsEqual(label.utf8) == true, "\(marks) \(letters)")
                }
            }
        }
        XCTAssertEqual(YapNeighborhoodChapterEngine.coarseLabel("Cafe\u{301} Trieste"), "Cafe\u{301} Trieste")

        // The same goes for the titles of the other cards.
        let item = YapDossierSavedItem(kind: .link, title: "Offsite plan e" + accents, mentionedAt: at(9), people: ["Ravi"])
        XCTAssertEqual(dossier("Ravi", items: [item])?.recentMentions.map(\.title), ["Offsite plan"])
    }

    func testAddressesThatLookLikePairsKeepTheirStreet() {
        let labels = [
            "Floor 3, 45 W Elm St": "Floor", "45 W 42 St": "W 42 St", "12, 14 Elm": "Elm", "12-14, Elm St": "Elm St",
            "2-4 Elm": "Elm", "12 - 14 Elm": "Elm", "Valencia-12-14": "Valencia", "45 W 42 Street": "W 42 Street", "9½ 42 St": "42 St",
            "742 -744 Valencia": "Valencia", "742 −744 Valencia": "Valencia", "Home (742−744)": "Home",
            "Home - 12/14 Elm": "Home - Elm", "9½-11½ Elm": "Elm", "9½ - 11 Elm": "Elm", "9½/11 Elm": "Elm",
            "9½, Elm St": "Elm St", "742⅓ Valencia": "Valencia", "7⅔-9⅞ Elm": "Elm", "Joe's 12, 14 Elm": "Joe's",
            "742½, 744 Valencia": "Valencia", "Home (742, Valencia)": "Home", "I-80, 12 Elm": "I-80",
        ]
        for (raw, expected) in labels {
            XCTAssertEqual(YapNeighborhoodChapterEngine.coarseLabel(raw), expected, raw)
            XCTAssertEqual(YapNeighborhoodChapterEngine.coarseLabel(expected), expected, raw)
        }
    }

    func testHouseNumbersAreAlwaysStripped() throws {
        let labels = [
            "742 Valencia": "Valencia", "742 Valencia St": "Valencia St", "Valencia 742": "Valencia",
            "#742 Valencia": "Valencia", "No. 742 Valencia": "Valencia", "742, Valencia St": "Valencia St",
            "742-Valencia": "Valencia", "742Valencia": "Valencia", "Valencia #742": "Valencia", "Valencia-742": "Valencia",
            "740-742 Valencia": "Valencia", "742B Valencia": "Valencia", "742 1/2 Valencia St": "Valencia St",
            "Home (742 Valencia)": "Home (Valencia)", "Home: 742 Valencia": "Home: Valencia", "Home 742": "Home",
            "Hauptstraße12": "Hauptstraße", "12-14 N Main St": "N Main St", "450 W 42nd St": "W 42nd St",
            "742Thornton": "Thornton", "741Stevenson": "Stevenson", "742AB Valencia": "AB Valencia", "742A1 Valencia": "Valencia",
            "742": "", "742B": "", "#742": "",
            // Ranges, with a letter on either end or both.
            "742A-744B Valencia": "Valencia", "100-104B Market": "Market", "12/14A Elm": "Elm", "742A-744 Valencia": "Valencia",
            "742A – 744B Valencia St": "Valencia St", "742A—744B Valencia": "Valencia", "742-A/744-B Valencia": "Valencia",
            "2A-4B-6C Elm": "Elm", "742A-744B": "", "Valencia 742A-744B": "Valencia", "Home (742A-744B Valencia)": "Home (Valencia)",
            "No. 742A-744B Valencia": "Valencia", "#742A-#744B Valencia": "Valencia", "742A-744B-Valencia": "Valencia",
            "742 1/2-744B Valencia": "Valencia", "742A-744B, Valencia St": "Valencia St", "742--Valencia": "Valencia",
            "740-24th St": "24th St", "740A-742B 24th St": "24th St",
            // Numbers that are the name.
            "24th St": "24th St", "742 24th St": "24th St", "Pier 39": "Pier 39", "Highway 101": "Highway 101", "I-80": "I-80",
            "1st Ave": "1st Ave", "22nd St": "22nd St", "3rd St": "3rd St",
            "24 Hour Fitness": "24 Hour Fitness", "7-Eleven": "7-Eleven", "Joe's 24th": "Joe's 24th",
            "Home": "Home", "Office": "Office", "Casino Royale": "Casino Royale",
        ]
        for (raw, expected) in labels {
            for known in [true, false] {
                let visit = YapPlaceVisit(label: raw, enteredAt: at(8), isKnownPlace: known)
                XCTAssertEqual(visit.label, expected, "\(raw), known: \(known)")
                // Doing it again, or reading it back, changes nothing more.
                XCTAssertEqual(YapNeighborhoodChapterEngine.coarseLabel(raw) ?? "", expected, raw)
                XCTAssertEqual(YapNeighborhoodChapterEngine.coarseLabel(expected) ?? "", expected, raw)
                XCTAssertEqual(try JSONDecoder().decode(YapPlaceVisit.self, from: JSONEncoder().encode(visit)), visit)
            }
        }
        XCTAssertEqual(chapters([("742 Valencia", at(8), true)]).map(\.title), ["Morning at Valencia"])
    }

    func testEveryShapeOfHouseRangeIsStrippedInOneGo() {
        let numbers = ["7", "742", "742A", "742b", "742-A", "742A1", "742 1/2", "742½"]
        for first in numbers {
            for separator in ["-", "–", "—", "/", " - ", " / "] {
                for second in numbers {
                    let range = first + separator + second
                    for (raw, expected) in [
                        ("\(range) Valencia", "Valencia"), ("Valencia \(range)", "Valencia"), ("Home (\(range) Elm St)", "Home (Elm St)"),
                    ] {
                        let once = YapNeighborhoodChapterEngine.coarseLabel(raw)
                        XCTAssertEqual(once, expected, raw)
                        XCTAssertEqual(once.flatMap(YapNeighborhoodChapterEngine.coarseLabel), once, raw)
                    }
                }
            }
        }
    }

    func testCoarseningTwiceIsTheSameAsOnce() {
        // Pieces put together every which way, sensible or not.
        let pieces = ["742", "742A", "-", "/", "24th", "No.", "(", ",", "Pier", "1/2"]
        for a in pieces { for b in pieces { for c in pieces { for glue in ["", " "] {
            let raw = [a, b, c, "Elm"].joined(separator: glue)
            guard let once = YapNeighborhoodChapterEngine.coarseLabel(raw) else { continue }
            XCTAssertEqual(YapNeighborhoodChapterEngine.coarseLabel(once), once, raw)
        } } } }
        let long = String(repeating: "Valencia 742A-744B ", count: 40)
        let once = YapNeighborhoodChapterEngine.coarseLabel(long)
        XCTAssertNotNil(once)
        XCTAssertEqual(once.flatMap(YapNeighborhoodChapterEngine.coarseLabel), once)
    }

    // MARK: - Dossier

    private func dossier(
        _ name: String, loops: [YapDossierOpenLoop] = [], items: [YapDossierSavedItem] = [],
        talks: [YapDossierConversation] = [], locked: Bool = false
    ) -> YapPersonDossier? {
        YapPersonDossierBuilder.build(
            personName: name, openLoops: loops, savedItems: items, conversations: talks,
            now: at(20), privacyLockEnabled: locked
        )
    }

    func testDossierIsOneShortCard() throws {
        let loops = (0..<6).map { YapDossierOpenLoop(text: "send draft \($0)", createdAt: at(9, $0), people: ["Maya Chen"]) } + [
            .init(text: "Send draft 5", createdAt: at(8), people: ["maya chen"]),
            .init(text: "Done already", createdAt: at(12), people: ["Maya Chen"], isResolved: true),
            .init(text: "For somebody else", createdAt: at(12), people: ["Ravi"]),
        ]
        let items = (0..<4).map {
            YapDossierSavedItem(kind: .place, title: "Place \($0)", mentionedAt: at(10, $0), people: ["Maya Chen"])
        }
        let talks = [
            YapDossierConversation(date: at(11, day: 18), participants: ["You", "Máya Chen"], summary: "Planned\nthe offsite."),
            .init(date: at(11, day: 14), participants: ["Maya Chen"], summary: "Older"),
            .init(date: at(11, day: 23), participants: ["Maya Chen"], summary: "Has not happened yet"),
            .init(date: at(11, day: 20), participants: ["Ravi"], summary: "Not her"),
        ]
        let card = try XCTUnwrap(dossier("  Maya Chen ", loops: loops, items: items, talks: talks))
        XCTAssertEqual(card.personName, "Maya Chen")
        XCTAssertEqual(card.openLoops, ["Send draft 5", "Send draft 4", "Send draft 3"])
        XCTAssertEqual(card.recentMentions.map(\.title), ["Place 3", "Place 2"])
        XCTAssertEqual(card.lastInteraction, .init(date: at(11, day: 18), summary: "Planned the offsite."))
        XCTAssertFalse(card.isEmpty)
    }

    func testDossierDoesNotMixUpNamesakes() {
        let loop = YapDossierOpenLoop(text: "Call back", createdAt: at(9), people: ["Maya"])
        XCTAssertEqual(dossier("Maya Chen", loops: [loop])?.openLoops, ["Call back"])
        let other = YapDossierConversation(date: at(9), participants: ["Maya Patel"], summary: "Hi")
        let card = dossier("Maya Chen", loops: [loop], talks: [other])
        XCTAssertEqual(card?.isEmpty, true)
        XCTAssertEqual(dossier("Maya", loops: [loop])?.openLoops, ["Call back"])
    }

    func testDossierRefusesAFirstNameSeveralPeopleHave() {
        let loops = ["Maya Chen", "Maya Patel", "Maya"].map {
            YapDossierOpenLoop(text: "From \($0)", createdAt: at(9), people: [$0])
        }
        for name in ["Maya", " maya ", "Máya"] { XCTAssertNil(dossier(name, loops: loops), name) }
        // The full names still work, and leave out what could be the other's.
        XCTAssertEqual(dossier("Maya Chen", loops: loops)?.openLoops, ["From Maya Chen"])
        XCTAssertEqual(dossier("Maya Patel", loops: loops)?.openLoops, ["From Maya Patel"])
        // Wherever the namesakes turn up, and with nothing under the bare name.
        let item = YapDossierSavedItem(kind: .link, title: "Link", mentionedAt: at(9), people: ["Maya Chen"])
        let talk = YapDossierConversation(date: at(9), participants: ["You", "Maya Patel"], summary: "Hi")
        XCTAssertNil(dossier("Maya", loops: [loops[2]], items: [item], talks: [talk]))
        XCTAssertNil(dossier("Maya", items: [item], talks: [talk]))
        // One Maya is no question, and the lock comes first.
        XCTAssertEqual(dossier("Maya", loops: [loops[0], loops[2]])?.openLoops.count, 2)
        XCTAssertEqual(dossier("Maya", loops: loops, locked: true)?.isPrivacyLocked, true)
    }

    func testDossierNeedsARealName() {
        for name in ["Speaker 2", "Speaker", " "] { XCTAssertNil(dossier(name), name) }
        XCTAssertEqual(dossier("Ravi")?.isEmpty, true)
    }

    func testDossierIsRedactedUnderPrivacyLock() throws {
        let loop = YapDossierOpenLoop(text: "Secret", createdAt: at(9), people: ["Maya"])
        let locked = try XCTUnwrap(dossier("Maya", loops: [loop], locked: true))
        XCTAssertTrue(locked.isPrivacyLocked)
        XCTAssertTrue(locked.isEmpty)
        XCTAssertNil(locked.personName)
        XCTAssertEqual(dossier("Maya", loops: [loop])?.redacted(), locked)
    }

    // MARK: - Rewind

    func testRewindKeepsTheNewestSamplesInOrder() {
        let buffer = YapEphemeralRewindBuffer(seconds: 10, sampleRate: 1)
        XCTAssertEqual(buffer.snapshotLast(seconds: 5), [])
        var all: [Float] = []
        // Chunks that do not divide the capacity, over many times round, and one too long.
        for (index, size) in [3, 4, 7, 1, 0, 10, 6, 23, 9, 2].enumerated() {
            let chunk = (0..<size).map { Float(index * 100 + $0 + 1) }
            buffer.append(samples: chunk)
            all += chunk
            XCTAssertEqual(buffer.count, min(10, all.count))
            for seconds in 1...12 {
                XCTAssertEqual(buffer.snapshotLast(seconds: Double(seconds)), all.suffix(min(seconds, 10)))
            }
        }
        for seconds in [0, -1, .nan] { XCTAssertEqual(buffer.snapshotLast(seconds: seconds), []) }
        XCTAssertEqual(buffer.snapshotLast(seconds: .infinity), all.suffix(10))
    }

    func testRewindCannotBeMadeLarger() {
        XCTAssertEqual(YapEphemeralRewindBuffer().capacity, 480_000)
        for (seconds, rate) in [(3_600, 16_000), (30, 48_000), (.infinity, 16_000), (1e300, 1e300)] as [(Double, Double)] {
            XCTAssertEqual(YapEphemeralRewindBuffer(seconds: seconds, sampleRate: rate).capacity, 480_000)
        }
        for (seconds, rate) in [(-1, 16_000), (.nan, 16_000), (0, 0), (0, .nan)] as [(Double, Double)] {
            XCTAssertEqual(YapEphemeralRewindBuffer(seconds: seconds, sampleRate: rate).capacity, 1)
        }
        let buffer = YapEphemeralRewindBuffer()
        buffer.append(samples: [Float](repeating: 0.5, count: 500_000))
        XCTAssertEqual(buffer.count, 480_000)
        XCTAssertEqual(buffer.availableSeconds, 30)
        XCTAssertEqual(buffer.snapshotLast(seconds: 10).count, 160_000)
    }

    func testWipingWritesZerosOverTheMemory() {
        let ways: [(String, (YapEphemeralRewindBuffer) -> Void, keepsListening: Bool)] = [
            ("wipe", { $0.wipe() }, true),
            ("pause", { $0.pause() }, false),
            ("lock", { $0.setPrivacyLock(true) }, false),
            ("teardown", { $0.tearDown() }, false),
        ]
        for (name, forget, keepsListening) in ways {
            let buffer = YapEphemeralRewindBuffer(seconds: 8, sampleRate: 1)
            XCTAssertTrue(buffer.isZeroed)
            buffer.append(samples: (1...13).map(Float.init))
            XCTAssertFalse(buffer.isZeroed, name)
            forget(buffer)
            XCTAssertTrue(buffer.isZeroed, name)
            XCTAssertEqual(buffer.count, 0, name)
            XCTAssertEqual(buffer.snapshotLast(seconds: 8), [], name)
            // A buffer the microphone delivers late.
            buffer.append(samples: [1, 2])
            XCTAssertEqual(buffer.isAccepting, keepsListening, name)
            XCTAssertEqual(buffer.snapshotLast(seconds: 8), keepsListening ? [1, 2] : [], name)
            XCTAssertEqual(buffer.isZeroed, !keepsListening, name)
        }
    }

    func testRewindStartsAgainOnlyWhenNothingHoldsItBack() {
        let buffer = YapEphemeralRewindBuffer(seconds: 4, sampleRate: 1, privacyLockEnabled: true)
        XCTAssertFalse(buffer.isAccepting)
        buffer.pause()
        buffer.setPrivacyLock(false)
        XCTAssertFalse(buffer.isAccepting)
        buffer.resume()
        XCTAssertTrue(buffer.isAccepting)
        buffer.append(samples: [7])
        XCTAssertEqual(buffer.snapshotLast(seconds: 1), [7])
        buffer.tearDown()
        buffer.resume()
        buffer.setPrivacyLock(false)
        XCTAssertFalse(buffer.isAccepting)
    }

    func testRewindTakesSoundFromManyThreads() {
        let buffer = YapEphemeralRewindBuffer(seconds: 1_000, sampleRate: 1)
        DispatchQueue.concurrentPerform(iterations: 200) { index in
            buffer.append(samples: [Float](repeating: Float(index + 1), count: 7))
            if index % 50 == 0 { buffer.wipe() }
            XCTAssertLessThanOrEqual(buffer.snapshotLast(seconds: 100).count, 100)
        }
        // Each append is in one piece.
        let kept = buffer.snapshotLast(seconds: 1_000)
        XCTAssertEqual(kept.count % 7, 1_000 == kept.count ? 1_000 % 7 : 0)
    }

    /// The buffer has no business with files, and nothing in Living Memory logs.
    func testNothingHereWritesOrLogs() throws {
        let folder = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/YapCore/LivingMemory")
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        XCTAssertGreaterThanOrEqual(files.count, 5)
        for file in files {
            let source = try String(contentsOf: file, encoding: .utf8)
            for word in ["FileManager", "FileHandle", "UserDefaults", ".write(", "print(", "NSLog", "Logger", "YapDiagnosticLog", "CLLocation"] {
                XCTAssertFalse(source.contains(word), "\(file.lastPathComponent): \(word)")
            }
            let imports = source.components(separatedBy: "\n").filter { $0.contains("import ") && !$0.hasPrefix("//") }
            XCTAssertEqual(imports, ["import Foundation"], file.lastPathComponent)
        }
    }

    // MARK: - Wi-Fi

    private func wifi(_ text: String) -> YapWiFiCard? {
        for card in YapSmartUtilityCardExtractor.cards(from: text, now: at(12)) {
            if case .wifi(let wifi) = card.content { return wifi }
        }
        return nil
    }

    /// Compares without printing what differs, the way the cards themselves do.
    private func assertWiFi(_ text: String, _ ssid: String?, _ password: String?, line: UInt = #line) {
        let card = wifi(text)
        XCTAssertNotNil(card, text, line: line)
        XCTAssertEqual(card?.ssid, ssid, line: line)
        XCTAssertEqual(card?.password, password, line: line)
    }

    func testWiFiCodes() {
        assertWiFi("WIFI:T:WPA;S:Cafe Guest;P:beans123;;", "Cafe Guest", "beans123")
        assertWiFi(#"wifi:P:a\;b\:c\\d\"e  f;H:true;S:My\, Net;T:WPA2;;"#, "My, Net", #"a;b:c\d"e  f"#)
        assertWiFi("WIFI:T:nopass;S:Open Net;P:;;", "Open Net", nil)
        assertWiFi("WIFI:S:Open Net;;", "Open Net", nil)
        assertWiFi(#"WIFI:T:WPA;S:"abcd";P:"quoted!";;"#, "abcd", #""quoted!""#)
        // Cut off, without a name, or without the password it needs.
        for broken in ["WIFI:T:WPA;S:Cafe;P:bea", "WIFI:T:WPA;P:beans123;;", "WIFI:T:WPA;S:Cafe;;", "WIFI:"] {
            XCTAssertNil(wifi(broken), broken)
        }
    }

    func testWiFiPlacards() {
        assertWiFi("FREE WI-FI\nNetwork: Cafe Guest\nPassword: Beans-123", "Cafe Guest", "Beans-123")
        assertWiFi("SSID: Loft\nPass: pour over", "Loft", "pour over")
        assertWiFi("Wi-Fi\nNetwork Name\nBlue Door\nPassword\nknock knock", "Blue Door", "knock knock")
        assertWiFi("Network: Loft  Password: k:e=y/1", "Loft", "k:e=y/1")
        assertWiFi("Wifi: Loft\nWPA2: sesame99", "Loft", "sesame99")
        assertWiFi("WiFi Password: “sesame99” (all lowercase)", nil, "sesame99")
        assertWiFi("SSID Loft_5G\nPassword sesame99", "Loft_5G", "sesame99")
        assertWiFi("Wi-Fi network: Loft\nPassword: none", "Loft", nil)
        for other in ["Password: hunter2", "Network: Visa\nTotal", "Free Wi-Fi\nPassword required", "Hello there", ""] {
            XCTAssertNil(wifi(other), other)
        }
    }

    // MARK: - Receipts

    private func receipt(_ text: String) -> YapReceiptCard? {
        for card in YapSmartUtilityCardExtractor.cards(from: text, now: at(12)) {
            if case .receipt(let receipt) = card.content { return receipt }
        }
        return nil
    }

    private let dinner = """
        Welcome to Foreign Cinema
        2534 Mission St
        12/21/2026 7:45 PM
        Table 12
        2 Oysters $24.00
        1x Pot de Crème $11.50
        Sparkling Water 2 @ 4.50 9.00
        Loyalty discount -$2.00
        Subtotal $42.50
        Sales Tax (8.625%) $3.67
        Tip 8.50
        Total $54.67
        VISA 1234 $54.67
        Suggested tip
        20% $8.50
        Total $99.99
        """

    func testReceipt() throws {
        let card = try XCTUnwrap(receipt(dinner))
        XCTAssertEqual(card.merchant, "Foreign Cinema")
        XCTAssertEqual(card.items.map(\.name), ["Oysters", "Pot de Crème", "Sparkling Water", "Loyalty discount"])
        XCTAssertEqual(card.items.map(\.quantity), [2, 1, 2, 1])
        XCTAssertEqual(card.items.map(\.amount), [2400, 1150, 900, -200])
        XCTAssertEqual([card.subtotal, card.tax, card.tip, card.total], [4250, 367, 850, 5467])
        XCTAssertEqual(card.currencySymbol, "$")
    }

    func testReceiptVariants() throws {
        let european = try XCTUnwrap(receipt("Café Central\nMelange 6,20 €\nSachertorte 1.008,90 €\nSumme 1.015,10 €"))
        XCTAssertEqual(european.total, 101_510)
        XCTAssertEqual(european.currencySymbol, "€")
        // The amounts as a column of their own, two taxes, and a tip between two totals.
        let column = try XCTUnwrap(receipt(
            "Corner Shop\nBagel\n4.00\nGST\n0.20\nPST\n0.30\nTotal\n4.50\nTip\n1.00\nTotal\n5.50"
        ))
        XCTAssertEqual(column.merchant, "Corner Shop")
        XCTAssertEqual(column.items.map(\.name), ["Bagel"])
        XCTAssertEqual([column.tax, column.tip, column.total], [50, 100, 550])
        XCTAssertNil(receipt("See you at 7.30\nTotal nonsense"))
    }

    func testSplittingAddsUpExactly() {
        let card = YapReceiptCard(total: 10_000)
        XCTAssertEqual(card.splitTotal(ways: 3), [3334, 3333, 3333])
        XCTAssertEqual(card.splitTotal(ways: 1), [10_000])
        for total in [0, 1, 5467, 99_999] {
            for ways in 1...100 {
                let shares = YapReceiptCard(total: total).splitTotal(ways: ways)
                XCTAssertEqual(shares.count, ways)
                XCTAssertEqual(shares.reduce(0, +), total)
                XCTAssertLessThanOrEqual(shares.max()! - shares.min()!, 1)
            }
        }
        for ways in [0, -2, 101, .max] { XCTAssertEqual(card.splitTotal(ways: ways), []) }
        XCTAssertEqual(YapReceiptCard().splitTotal(ways: 2), [])
        // There is no half yen.
        XCTAssertEqual(YapReceiptCard(total: 100_000, currencySymbol: "¥").splitTotal(ways: 3), [33_400, 33_300, 33_300])
    }

    // MARK: - Menus

    private func menu(_ text: String) -> YapMenuCard? {
        for card in YapSmartUtilityCardExtractor.cards(from: text, now: at(12)) {
            if case .menu(let menu) = card.content { return menu }
        }
        return nil
    }

    func testMenuGivesDishesToListenFor() throws {
        let card = try XCTUnwrap(menu("""
            DINNER MENU
            Open until 10
            1. Cacio e Pepe (V) ..... $19
            BRANZINO AL FORNO - $32.50
            Burrata – figs, basil, toast $17
            Latte 4.50 / 5.50
            cacio e pepe $19
            """))
        XCTAssertEqual(card.dishes.map(\.name), ["Cacio e Pepe", "Branzino Al Forno", "Burrata", "Latte"])
        XCTAssertEqual(card.dishes.map(\.price), [1900, 3250, 1700, 450])
        XCTAssertEqual(card.heardTerms, card.dishes.map(\.name))

        let bare = try XCTUnwrap(menu("Starters\nGyoza 9\nAgedashi Tofu 11"))
        XCTAssertEqual(bare.dishes, [.init(name: "Gyoza", price: 900), .init(name: "Agedashi Tofu", price: 1100)])
        XCTAssertNil(menu("Gyoza 9\nAgedashi Tofu 11"))
        XCTAssertNil(menu(dinner))
    }

    func testHeardTermsAreCleanAndCapped() {
        let many = YapMenuCard(dishes: (0..<60).map { .init(name: "Dish number \($0)", price: 100) })
        XCTAssertEqual(many.heardTerms.count, YapMenuCard.heardTermLimit)
        let odd = YapMenuCard(dishes: [
            .init(name: "Pho", price: 1), .init(name: "PHO", price: 1), .init(name: "7 A", price: 1),
        ])
        XCTAssertEqual(odd.heardTerms, ["Pho"])
    }

    // MARK: - Huge input

    /// Processor time of this thread, which other work on the machine does not add to. The
    /// best of a few, so that the first use of a pattern is not counted.
    private func milliseconds(_ work: () -> Void) -> Double {
        (0..<5).map { _ in
            let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            work()
            return Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1e6
        }.min() ?? .infinity
    }

    func testHugeTextIsCutBeforeItIsRead() {
        let huge: [(String, String)] = [
            ("lines", String(repeating: "Oat Milk Latte 4.50\n", count: 250_000)),
            ("short lines", String(repeating: "a\n", count: 2_000_000)),
            ("blank lines", String(repeating: "\n", count: 4_000_000)),
            ("windows lines", String(repeating: "a 1\r\n", count: 1_000_000)),
            ("spaces", String(repeating: " ", count: 4_000_000)),
            ("one line", String(repeating: "x", count: 4_000_000)),
            ("labels", String(repeating: "Network: a Password:\n", count: 250_000)),
            ("menu", "Menu\n" + String(repeating: String(repeating: "a", count: 40) + String(repeating: ".", count: 40) + "1234\n", count: 50_000)),
            ("accents", "e" + String(repeating: "\u{301}", count: 2_000_000)),
            ("emoji", String(repeating: "👩‍👩‍👧‍👦\n", count: 200_000)),
        ]
        for (name, text) in huge {
            let kept = YapSmartUtilityCardExtractor.bounded(text)
            XCTAssertLessThanOrEqual(kept.utf8.count, 64 * 1024, name)
            XCTAssertLessThanOrEqual(kept.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).count, 1_000, name)
            XCTAssertTrue(text.utf8.starts(with: kept.utf8), name)
            let time = milliseconds { _ = YapSmartUtilityCardExtractor.cards(from: text, now: at(12)) }
            XCTAssertLessThan(time, 50, name)
        }
    }

    /// One letter with two million accents is a single character of 4 MB. Wherever it comes
    /// in, it is cut or refused before anything goes over all of it.
    func testHugeCharactersAreCutEverywhere() throws {
        let accents = String(repeating: "\u{301}", count: 2_000_000)
        let huge = "a" + accents
        XCTAssertEqual(huge.utf8.count, 4_000_001)
        let texts: [(name: String, text: String, line: String?)] = [
            ("one character", huge, nil),
            ("accents alone", accents, nil),
            ("after words", "Offsite plan " + huge, "Offsite plan"),
            ("spaces", String(repeating: " ", count: 4_000_001), nil),
            ("control characters", String(repeating: "\u{1}", count: 4_000_001), nil),
            // Not stored as UTF-8, so even counting its bytes would go over all of it.
            ("from Foundation", NSString(string: "Offsite plan " + huge).appending("") as String, "Offsite plan"),
        ]
        let ravi = ["Ravi"]
        let day = at(9)

        for (name, text, line) in texts {
            func check(_ module: String, under limit: Double = 5, _ work: () -> Void) {
                XCTAssertLessThan(milliseconds(work), limit, "\(module), \(name)")
            }

            XCTAssertEqual(YapPlaceVisit(label: text, enteredAt: day, isKnownPlace: true).label, "", name)
            check("place") { _ = YapPlaceVisit(label: text, enteredAt: day, isKnownPlace: true) }

            let loop = YapDossierOpenLoop(text: text, createdAt: day, people: ravi)
            let item = YapDossierSavedItem(kind: .link, title: text, mentionedAt: day, people: ravi + [text])
            let talk = YapDossierConversation(date: day, participants: [text] + ravi, summary: text)
            let card = try XCTUnwrap(dossier("Ravi", loops: [loop], items: [item], talks: [talk]))
            XCTAssertEqual(card.openLoops, line.map { [$0] } ?? [], name)
            XCTAssertEqual(card.recentMentions.map(\.title), line.map { [$0] } ?? [], name)
            XCTAssertTrue(card.recentMentions.allSatisfy { $0.people == ravi }, name)
            XCTAssertEqual(card.lastInteraction, .init(date: day, summary: line), name)
            XCTAssertNil(dossier(text, loops: [loop]), name)
            check("dossier title") { _ = dossier("Ravi", items: [YapDossierSavedItem(kind: .link, title: text, mentionedAt: day, people: ravi)]) }
            check("dossier loop") { _ = dossier("Ravi", loops: [loop]) }
            check("dossier summary") { _ = dossier("Ravi", talks: [YapDossierConversation(date: day, participants: ravi, summary: text)]) }
            check("dossier people") { _ = dossier("Ravi", loops: [YapDossierOpenLoop(text: "Call", createdAt: day, people: [text])]) }
            check("dossier name") { _ = dossier(text, loops: [loop]) }

            let moment = YapRadioMoment(timestamp: day, title: text)
            let saved = YapRadioSavedItem(title: text, savedAt: day)
            let clips = [text, text + "b"].map {
                YapRadioClip(kind: .laughter, sourceID: $0, offsetSeconds: 0, durationSeconds: 4, timestamp: day, score: 1)
            }
            let spoken = compose(moments: [moment], clips: clips, saved: [saved]).segments.compactMap(\.spokenText)
            XCTAssertEqual(spoken.dropFirst().dropLast(), [
                line.map { "At 9:00 AM, you marked this: \($0)" } ?? "At 9:00 AM, you marked a moment.",
            ] + (line.map { ["You saved this for later: \($0)"] } ?? []), name)
            check("radio moment") { _ = compose(moments: [moment]) }
            check("radio saved") { _ = compose(saved: [saved]) }
            check("radio clips") { _ = compose(clips: clips) }

            XCTAssertTrue(YapSmartUtilityCardExtractor.cards(from: text, now: day).isEmpty, name)
            // This one reads 64 KB, where the others read 4.
            check("menu", under: 25) { _ = YapSmartUtilityCardExtractor.cards(from: text, now: day) }
            let photo = "Menu\nFlat White 4.50\nMocha 5.00\nLemon Tart 6.00\n" + text
            XCTAssertEqual(menu(photo)?.dishes.map(\.name), ["Flat White", "Mocha", "Lemon Tart"], name)
            check("menu with dishes", under: 25) { _ = YapSmartUtilityCardExtractor.cards(from: photo, now: day) }
            let dishes = YapMenuCard(dishes: [.init(name: text, price: 450), .init(name: "Mocha", price: 500)])
            XCTAssertEqual(dishes.heardTerms, ["Mocha"], name)
            check("menu terms") { _ = dishes.heardTerms }
        }
    }

    func testLinesAreCutInWholeCharacters() {
        let limit = YapLivingMemoryText.rawByteLimit
        for unit in ["a", "é", "e\u{301}", "語", "👍", "👩‍👩‍👧‍👦", "e\u{301}\u{302}\u{303}"] {
            for shift in 0..<8 {
                let text = String(repeating: "x", count: shift) + String(repeating: unit, count: limit)
                let head = YapLivingMemoryText.head(text)
                XCTAssertLessThanOrEqual(head.utf8.count, limit, unit)
                XCTAssertGreaterThan(head.utf8.count, limit - 64, unit)
                XCTAssertTrue(text.hasPrefix(head) && head.dropFirst(shift).allSatisfy { String($0) == unit }, unit)
            }
        }
        for count in [0, 1, limit - 1, limit] {
            let text = String(repeating: "a", count: count)
            XCTAssertEqual(YapLivingMemoryText.head(text), text)
        }
        XCTAssertTrue(YapLivingMemoryText.fits("éé", bytes: 4))
        XCTAssertFalse(YapLivingMemoryText.fits("éé", bytes: 3))
        // A long text still ends at a word, with a sign that there was more.
        let long = YapLivingMemoryText.line(String(repeating: "lorem ipsum ", count: 100_000), limit: 30)
        XCTAssertEqual(long, "lorem ipsum lorem ipsum…")
    }

    func testWhatComesFirstInAHugeTextIsStillRead() {
        let filler = String(repeating: "lorem ipsum\n", count: 300_000)
        assertWiFi("WIFI:T:WPA;S:Loft;P:sesame  99;;\n" + filler, "Loft", "sesame  99")
        assertWiFi("Network: Loft\nPassword: sesame99\n" + filler, "Loft", "sesame99")
        XCTAssertEqual(receipt(dinner + "\n" + filler), receipt(dinner))
        XCTAssertNil(wifi(filler + "Network: Loft\nPassword: sesame99"))
        // Never half a password, wherever the text is cut.
        for length in 5_960...6_010 {
            let text = "SSID: Loft\n" + String(repeating: "a\n", count: 10)
                + String(repeating: String(repeating: "b", count: 99) + "\n", count: 59)
            let padding = String(repeating: "c", count: max(0, length - text.count - 20))
            let found = wifi(text + padding + "\nPassword: sesame99sesame99")
            XCTAssertTrue(found?.password == nil || found?.password == "sesame99sesame99", "\(length)")
        }
    }

    // MARK: - Cards

    func testCardsStayInTheVault() throws {
        let cards = [dinner, "SSID: Loft\nPass: sesame99", "Menu\nGyoza $9\nTofu $11"]
            .flatMap { YapSmartUtilityCardExtractor.cards(from: $0, now: at(12)) }
        XCTAssertEqual(cards.count, 3)
        for card in cards {
            XCTAssertFalse(card.savedToPhotos)
            // Not even a stored card that says otherwise.
            var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(card)) as? [String: Any])
            json["savedToPhotos"] = true
            let read = try JSONDecoder().decode(YapSmartUtilityCard.self, from: JSONSerialization.data(withJSONObject: json))
            XCTAssertFalse(read.savedToPhotos)
            XCTAssertEqual(read, card)
        }
        // One photo with both on it.
        XCTAssertEqual(YapSmartUtilityCardExtractor.cards(from: dinner + "\nWi-Fi password: sesame99").count, 2)
    }

    func testCardsExpire() {
        let content = YapSmartUtilityCard.Content.wifi(.init(ssid: "Loft", password: "x"))
        let standard = YapSmartUtilityCard(content: content, createdAt: at(12))
        let short = YapSmartUtilityCard(content: content, createdAt: at(12), lifetime: 60)
        let kept = YapSmartUtilityCard(content: content, createdAt: at(12), lifetime: nil)
        XCTAssertEqual(standard.expiresAt, at(12).addingTimeInterval(30 * 86_400))
        XCTAssertNil(kept.expiresAt)

        var cards = [standard, short, kept]
        XCTAssertEqual(cards.purgeExpired(now: at(12)), [])
        XCTAssertEqual(cards.purgeExpired(now: at(12, 1)), [short.id])
        XCTAssertEqual(cards.purgeExpired(now: at(12).addingTimeInterval(30 * 86_400 - 1)), [])
        XCTAssertEqual(cards.purgeExpired(now: at(12).addingTimeInterval(30 * 86_400)), [standard.id])
        XCTAssertEqual(cards, [kept])
    }

    func testPrivacyLockMasksCards() throws {
        let card = try XCTUnwrap(YapSmartUtilityCardExtractor.cards(from: "SSID: Loft\nPass: sesame99").first)
        let open = card.presented(privacyLockEnabled: false)
        XCTAssertEqual(open.copyText, "sesame99")
        XCTAssertEqual(open.rows.map(\.value), ["Loft", "sesame99"])

        let locked = card.presented(privacyLockEnabled: true)
        XCTAssertNil(locked.copyText)
        XCTAssertEqual(locked.rows.map(\.value), ["••••••••", "••••••••"])

        let bill = try XCTUnwrap(YapSmartUtilityCardExtractor.cards(from: dinner).first)
        XCTAssertEqual(bill.presented(privacyLockEnabled: false).copyText, "$54.67")
        XCTAssertEqual(bill.presented(privacyLockEnabled: false).rows.first?.label, "2 × Oysters")
        let lockedBill = bill.presented(privacyLockEnabled: true)
        XCTAssertEqual(lockedBill.title, "Receipt")
        XCTAssertEqual(lockedBill.rows.map(\.value), ["••••••••"])
        XCTAssertNil(lockedBill.copyText)
    }

    func testCardsCannotBeLoggedByAccident() throws {
        let cards = YapSmartUtilityCardExtractor.cards(from: dinner + "\nSSID: Loft\nPass: sesame99")
        XCTAssertEqual(cards.count, 2)
        var printed = "\(cards) \(String(reflecting: cards)) "
        dump(cards, to: &printed)
        for card in cards {
            let shown = card.presented(privacyLockEnabled: false)
            printed += "\(card) \(card.content) \(shown) \(shown.rows)"
            dump(shown, to: &printed)
            switch card.content {
            case .wifi(let wifi): dump(wifi, to: &printed)
            case .receipt(let receipt):
                dump(receipt, to: &printed)
                dump(receipt.items, to: &printed)
            case .menu: XCTFail("not a menu")
            }
        }
        for secret in ["sesame99", "Loft", "54.67", "5467", "Oysters", "Foreign"] {
            XCTAssertFalse(printed.contains(secret), secret)
        }
    }
}
