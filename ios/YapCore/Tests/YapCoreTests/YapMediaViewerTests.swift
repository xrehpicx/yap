import Foundation
import XCTest
@testable import YapCore

/// The full-screen viewer and the photo grid: what they go by, and that the app is wired to it.
final class YapMediaViewerTests: XCTestCase {
    private var utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()
    /// Noon.
    private let noon = Date(timeIntervalSince1970: 1_766_491_200)

    private func moment(_ seconds: TimeInterval, meeting: UUID? = nil, clip: Double? = nil) -> YapVisualMoment {
        let id = UUID()
        return YapVisualMoment(
            id: id, capturedAt: noon.addingTimeInterval(seconds), kind: .ambientPhoto, meetingId: meeting,
            video: clip.map { YapVisualVideo(filename: YapVisualVideo.filename(for: id), durationSeconds: $0, hasAudio: true) },
            calendar: utc
        )
    }

    private func turn(_ seconds: TimeInterval, _ text: String = "Ship it Friday.", speaker: String = "Priya", of session: UUID? = nil) -> YapTranscriptTurn {
        YapTranscriptTurn(speaker: speaker, text: text, timestamp: noon.addingTimeInterval(seconds), sessionId: session)
    }

    // MARK: - Which Moments

    func testTheOrderIsByWhenEachWasTakenWhateverOrderTheyComeIn() {
        let all = (0..<6).map { moment(Double($0) * 60) }
        for order in [all, all.reversed(), all.shuffled()] {
            XCTAssertEqual(YapMomentScope.all.ordered(order, calendar: utc), all.map(\.id))
        }
        let together = (0..<5).map { _ in moment(0) }
        XCTAssertEqual(
            YapMomentScope.all.ordered(together, calendar: utc), YapMomentScope.all.ordered(together.reversed(), calendar: utc),
            "taken in the same instant, they still have one order"
        )
    }

    func testADayIsCountedInTheCalendarThatIsPassed() {
        let late = moment(11 * 3_600), next = moment(13 * 3_600)
        XCTAssertEqual(YapMomentScope.day("2025-12-23").ordered([late, next], calendar: utc), [late.id])
        var tokyo = utc
        tokyo.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        XCTAssertEqual(YapMomentScope.day("2025-12-24").ordered([late, next], calendar: tokyo), [late.id, next.id])
    }

    func testAMeetingHasItsOwnPhotosAndASingleOneIsAlone() {
        let meeting = UUID()
        let own = [moment(0, meeting: meeting), moment(60, meeting: meeting)]
        let all = own + [moment(30), moment(40, meeting: UUID())]
        XCTAssertEqual(YapMomentScope.meeting(meeting).ordered(all, calendar: utc), own.map(\.id))
        XCTAssertEqual(YapMomentScope.single(all[2].id).ordered(all, calendar: utc), [all[2].id])
        XCTAssertEqual(YapMomentScope.single(UUID()).ordered(all, calendar: utc), [])
    }

    func testDeletingGoesToTheNextOneOrBackFromTheLast() {
        let ids = (0..<3).map { _ in UUID() }
        XCTAssertEqual(YapMomentScope.neighbour(afterRemoving: ids[0], in: ids), ids[1])
        XCTAssertEqual(YapMomentScope.neighbour(afterRemoving: ids[1], in: ids), ids[2])
        XCTAssertEqual(YapMomentScope.neighbour(afterRemoving: ids[2], in: ids), ids[1])
        XCTAssertNil(YapMomentScope.neighbour(afterRemoving: ids[0], in: [ids[0]]))
        XCTAssertNil(YapMomentScope.neighbour(afterRemoving: ids[0], in: []))
    }

    func testOnlyTheOnesOnEitherSideAreMadeReady() {
        let ids = (0..<5).map { _ in UUID() }
        XCTAssertEqual(YapMomentScope.preheat(around: ids[2], in: ids), [ids[1], ids[2], ids[3]])
        XCTAssertEqual(YapMomentScope.preheat(around: ids[0], in: ids), [ids[0], ids[1]])
        XCTAssertEqual(YapMomentScope.preheat(around: ids[4], in: ids), [ids[3], ids[4]])
        XCTAssertEqual(YapMomentScope.preheat(around: ids[0], in: [ids[0]]), [ids[0]])
        XCTAssertEqual(YapMomentScope.preheat(around: UUID(), in: ids), [])
    }

    func testTheGalleryHasTheNewestDayFirstAndEachDayInOrder() {
        let early = moment(-86_400), first = moment(0), second = moment(60)
        let days = YapMomentDay.days([second, early, first], calendar: utc)
        XCTAssertEqual(days.map(\.key), ["2025-12-23", "2025-12-22"])
        XCTAssertEqual(days[0].moments.map(\.id), [first.id, second.id])
        XCTAssertEqual(YapMomentDay.days([], calendar: utc), [])
    }

    // MARK: - Where the Picture Is

    func testTheWholePictureIsInTheMiddle() {
        let screen = CGRect(x: 0, y: 0, width: 400, height: 800)
        for (size, fitted) in [
            (CGSize(width: 1600, height: 1200), CGRect(x: 0, y: 250, width: 400, height: 300)),
            (CGSize(width: 300, height: 1200), CGRect(x: 100, y: 0, width: 200, height: 800)),
            (CGSize(width: 90, height: 90), CGRect(x: 0, y: 200, width: 400, height: 400)),
            (CGSize(width: 3000, height: 1000), CGRect(x: 0, y: 1_000.0 / 3, width: 400, height: 400.0 / 3))
        ] {
            let got = YapMediaFit.fitted(size: size, in: screen)
            XCTAssertEqual(got.minX, fitted.minX, accuracy: 0.001)
            XCTAssertEqual(got.minY, fitted.minY, accuracy: 0.001)
            XCTAssertEqual(got.width, fitted.width, accuracy: 0.001)
            XCTAssertEqual(got.height, fitted.height, accuracy: 0.001)
            XCTAssertTrue(screen.insetBy(dx: -0.001, dy: -0.001).contains(got))
        }
        for bad in [CGSize.zero, CGSize(width: CGFloat.nan, height: 1), CGSize(width: CGFloat.infinity, height: 1), CGSize(width: -1, height: 1)] {
            XCTAssertEqual(YapMediaFit.fitted(size: bad, in: screen), .zero)
        }
        XCTAssertEqual(YapMediaFit.fitted(size: CGSize(width: 1, height: 1), in: .zero), .zero)
    }

    func testThePageGrowsOutOfThePartTheThumbnailShows() {
        for frame in [CGRect(x: 0, y: 250, width: 400, height: 300), CGRect(x: 100, y: 0, width: 200, height: 800)] {
            for aspect in [1, 132.0 / 99, 0.68] {
                let rect = YapMediaFit.alignmentRect(imageFrame: frame, sourceAspect: aspect)
                XCTAssertEqual(rect.width / rect.height, aspect, accuracy: 0.001)
                XCTAssertEqual(rect.midX, frame.midX, accuracy: 0.001)
                XCTAssertEqual(rect.midY, frame.midY, accuracy: 0.001)
                XCTAssertTrue(frame.insetBy(dx: -0.001, dy: -0.001).contains(rect))
            }
        }
        XCTAssertEqual(YapMediaFit.alignmentRect(imageFrame: .zero, sourceAspect: 1), .zero)
        XCTAssertEqual(YapMediaFit.alignmentRect(imageFrame: CGRect(x: 0, y: 0, width: 1, height: 1), sourceAspect: .nan), .zero)
    }

    func testAPictureIsZoomedAsFarAsItsPixelsGo() {
        let usual = YapViewerZoom.maximumScale(pixelWidth: 1_600, fittedWidth: 393, screenScale: 3)
        XCTAssertGreaterThan(usual, 2.5)
        XCTAssertLessThan(usual, 8)
        XCTAssertEqual(YapViewerZoom.maximumScale(pixelWidth: 200, fittedWidth: 393, screenScale: 3), 2.5)
        XCTAssertEqual(YapViewerZoom.maximumScale(pixelWidth: 90_000, fittedWidth: 393, screenScale: 3), 8)
        for bad in [0, -1, Double.nan, .infinity] {
            XCTAssertEqual(YapViewerZoom.maximumScale(pixelWidth: bad, fittedWidth: 393, screenScale: 3), 2.5)
            XCTAssertEqual(YapViewerZoom.maximumScale(pixelWidth: 1_600, fittedWidth: bad, screenScale: 3), 2.5)
        }
    }

    func testADoubleTapNeverGoesPastThePicture() {
        let picture = CGSize(width: 393, height: 295), screen = CGSize(width: 393, height: 852)
        let whole = CGRect(origin: .zero, size: picture).insetBy(dx: -0.001, dy: -0.001)
        for tap in [CGPoint.zero, CGPoint(x: 393, y: 295), CGPoint(x: 0, y: 295), CGPoint(x: 200, y: 150), CGPoint(x: -50, y: 900)] {
            for scale in [1.2, 2.5, 8] {
                let rect = YapViewerZoom.doubleTapRect(tap: tap, scale: scale, picture: picture, viewport: screen)
                XCTAssertTrue(whole.contains(rect), "\(tap) \(scale)")
                XCTAssertGreaterThan(rect.width, 0)
            }
        }
        let middle = YapViewerZoom.doubleTapRect(tap: CGPoint(x: 200, y: 150), scale: 2.5, picture: picture, viewport: screen)
        XCTAssertEqual(middle.midX, 200, accuracy: 0.001)
        XCTAssertEqual(middle.width, 393 / 2.5, accuracy: 0.001)
        XCTAssertEqual(YapViewerZoom.doubleTapRect(tap: .zero, scale: 0, picture: picture, viewport: screen), .zero)
    }

    // MARK: - Fingers

    func testNothingClosesTheViewerWhileSomethingElseIsBeingDone() {
        XCTAssertTrue(YapViewerGestures().dismissMayBegin(dx: 0, dy: 300))
        XCTAssertTrue(YapViewerGestures().inspectorMayOpen(dx: 0, dy: -300))
        let blockers: [WritableKeyPath<YapViewerGestures, Bool>] = [
            \.isZoomed, \.isZooming, \.isScrubbing, \.hasSelection, \.isRedacting, \.isInspectorOpen
        ]
        for blocker in blockers {
            var gestures = YapViewerGestures()
            gestures[keyPath: blocker] = true
            XCTAssertFalse(gestures.dismissMayBegin(dx: 0, dy: 300), "\(blocker)")
            XCTAssertFalse(gestures.inspectorMayOpen(dx: 0, dy: -300), "\(blocker)")
        }
    }

    func testADragSidewaysIsThePagersAndUpAndDownAreNeverTheSame() {
        let gestures = YapViewerGestures()
        for dx in [-400.0, 400] {
            for dy in [-100.0, 0, 100] {
                XCTAssertFalse(gestures.dismissMayBegin(dx: dx, dy: dy))
                XCTAssertFalse(gestures.inspectorMayOpen(dx: dx, dy: dy))
            }
        }
        XCTAssertFalse(gestures.inspectorMayOpen(dx: 0, dy: 300))
        XCTAssertFalse(gestures.dismissMayBegin(dx: 0, dy: -300))
        XCTAssertFalse(gestures.inspectorMayClose(dx: 0, dy: 300), "there is no sheet")
        var open = gestures
        open.isInspectorOpen = true
        XCTAssertTrue(open.inspectorMayClose(dx: 10, dy: 300))
        XCTAssertFalse(open.inspectorMayClose(dx: 0, dy: -300))
    }

    // MARK: - Clips

    func testTheLineOfAClipStaysInsideIt() {
        XCTAssertEqual(YapClipTransport.time(fraction: 0.5, duration: 24), 12)
        XCTAssertEqual(YapClipTransport.time(fraction: -1, duration: 24), 0)
        XCTAssertEqual(YapClipTransport.time(fraction: 7, duration: 24), 24)
        XCTAssertEqual(YapClipTransport.time(fraction: .nan, duration: 24), 0)
        XCTAssertEqual(YapClipTransport.time(fraction: 0.5, duration: .nan), 0)
        XCTAssertEqual(YapClipTransport.fraction(time: 6, duration: 24), 0.25)
        XCTAssertEqual(YapClipTransport.fraction(time: 6, duration: 0), 0)
        XCTAssertEqual(YapClipTransport.fraction(time: .nan, duration: 24), 0)
        XCTAssertEqual(YapClipTransport.clock(83), "1:23")
        XCTAssertEqual(YapClipTransport.clock(.nan), "0:00")
    }

    func testTheFingerIsDrawnToTheNearerMark() {
        XCTAssertEqual(YapClipTransport.snapped(fraction: 0.51, markers: [0.2, 0.5], within: 0.02), 0.5)
        XCTAssertNil(YapClipTransport.snapped(fraction: 0.53, markers: [0.2, 0.5], within: 0.02))
        XCTAssertEqual(YapClipTransport.snapped(fraction: 0.52, markers: [0.5, 0.53], within: 0.05), 0.53)
        XCTAssertNil(YapClipTransport.snapped(fraction: 0.5, markers: [], within: 1))
    }

    func testAShortClipBeginsAgainByItself() {
        XCTAssertTrue(YapClipTransport.loops(duration: 10))
        XCTAssertFalse(YapClipTransport.loops(duration: 10.1))
        XCTAssertFalse(YapClipTransport.loops(duration: 0))
        XCTAssertFalse(YapClipTransport.loops(duration: .nan))
    }

    func testAClipIsNeverHeardWhileYapListensOrIsLocked() {
        for hasAudio in [false, true] {
            for wantsSound in [false, true] {
                for microphoneInUse in [false, true] {
                    for privacyLocked in [false, true] {
                        let state = YapClipSoundPolicy.state(
                            hasAudio: hasAudio, wantsSound: wantsSound, microphoneInUse: microphoneInUse, privacyLocked: privacyLocked
                        )
                        let mayConfigure = YapClipSoundPolicy.mayConfigureSession(
                            hasAudio: hasAudio, wantsSound: wantsSound, microphoneInUse: microphoneInUse, privacyLocked: privacyLocked
                        )
                        XCTAssertEqual(mayConfigure, state == .on)
                        if microphoneInUse || privacyLocked || !wantsSound || !hasAudio { XCTAssertNotEqual(state, .on) }
                        if !hasAudio { XCTAssertEqual(state, .none) }
                    }
                }
            }
        }
        XCTAssertEqual(YapClipSoundPolicy.state(hasAudio: true, wantsSound: false, microphoneInUse: false, privacyLocked: false), .muted)
        XCTAssertEqual(YapClipSoundPolicy.state(hasAudio: true, wantsSound: true, microphoneInUse: false, privacyLocked: false), .on)
        XCTAssertEqual(
            YapClipSoundPolicy.state(hasAudio: true, wantsSound: true, microphoneInUse: true, privacyLocked: false), .heldByMicrophone
        )
        XCTAssertEqual(YapClipSoundPolicy.heldNotice, "Sound is off while Yap is listening.")
    }

    // MARK: - The Line Over the Picture

    private func pill(
        _ transcript: YapMomentTranscript?, caption: String? = nil, at seconds: Double? = nil, locked: Bool = false, open: Bool = true,
        chrome: Bool = true, selection: Bool = false, scrubbing: Bool = false
    ) -> YapMomentContextPill? {
        YapMomentContextPill.make(
            transcript: transcript, caption: caption, clipSeconds: seconds, privacyLockEnabled: locked, isOpen: open,
            isChromeVisible: chrome, hasSelection: selection, isScrubbing: scrubbing
        )
    }

    func testTheLineSaysNothingUnderALockWhateverItIsHanded() throws {
        let transcript = try XCTUnwrap(YapMomentTranscript.around(moment(0), turns: [turn(2)], privacyLockEnabled: false))
        XCTAssertNotNil(pill(transcript))
        XCTAssertNil(pill(transcript, caption: "Mine", locked: true))
        XCTAssertNil(pill(transcript, caption: "Mine", open: false))
        XCTAssertNil(pill(transcript, chrome: false))
        XCTAssertNil(pill(transcript, selection: true))
        XCTAssertNil(pill(transcript, scrubbing: true))
    }

    func testTheLineIsTheClosestOneAndFollowsAClip() throws {
        let photo = try XCTUnwrap(YapMomentTranscript.around(
            moment(0), turns: [turn(-20, "Before."), turn(1, "Now.", speaker: "Alex"), turn(20, "After.")], privacyLockEnabled: false
        ))
        XCTAssertEqual(pill(photo), YapMomentContextPill(speaker: "Alex", text: "Now."))
        let clip = try XCTUnwrap(YapMomentTranscript.around(
            moment(0, clip: 20), turns: [turn(1, "One."), turn(9, "Two.")], privacyLockEnabled: false
        ))
        XCTAssertEqual(pill(clip, at: 2)?.text, "One.")
        XCTAssertEqual(pill(clip, at: 12)?.text, "Two.")
        XCTAssertEqual(pill(clip, at: 0)?.text, "One.", "before the first it is the closest one")
    }

    func testACaptionIsThereWhenNothingWasSaid() {
        XCTAssertEqual(pill(nil, caption: "  The board \n"), YapMomentContextPill(speaker: nil, text: "The board"))
        XCTAssertEqual(pill(nil, caption: "The board")?.isCaption, true)
        XCTAssertNil(pill(nil, caption: "  "))
        XCTAssertNil(pill(nil))
    }

    func testTheMarkOnAPhotoAgreesWithItsPage() {
        var twice = turn(500)
        twice.duplicateOfTurnID = UUID()
        let turns = [turn(-31), turn(0), turn(95), turn(300, "   "), twice, turn(1_000)].shuffled()
        let moments = [-62, -61, -60.5, -30, 0, 30, 31, 64, 65, 125, 126, 300, 500, 970, 1_030, 1_031].map { moment($0) }
            + [moment(60, clip: 4), moment(60, clip: 6), moment(900, clip: 90)]
        let marked = YapMomentTranscript.momentsWithWords(moments: moments, turns: turns, privacyLockEnabled: false)
        for moment in moments {
            XCTAssertEqual(
                marked.contains(moment.id), YapMomentTranscript.around(moment, turns: turns, privacyLockEnabled: false) != nil,
                "\(moment.capturedAt.timeIntervalSince(noon))"
            )
        }
        XCTAssertFalse(marked.isEmpty)
        XCTAssertLessThan(marked.count, moments.count)
        XCTAssertEqual(YapMomentTranscript.momentsWithWords(moments: moments, turns: turns, privacyLockEnabled: true), [])
        XCTAssertEqual(YapMomentTranscript.momentsWithWords(moments: moments, turns: [], privacyLockEnabled: false), [])
    }

    // MARK: - Grid

    func testAThumbnailHasEnoughPixelsAndNeverAWholePhoto() {
        XCTAssertEqual(YapThumbnailBucket.pixels(points: 44, scale: 3), 160)
        XCTAssertEqual(YapThumbnailBucket.pixels(points: 92, scale: 3), 320)
        XCTAssertEqual(YapThumbnailBucket.pixels(points: 129, scale: 3), 480)
        XCTAssertEqual(YapThumbnailBucket.pixels(points: 4_000, scale: 3), 480)
        XCTAssertEqual(YapThumbnailBucket.pixels(points: .nan, scale: 3), 160)
    }

    func testTheGridIsThreeAcrossOnAnIPhoneAndFillsItsWidth() {
        for (width, columns) in [(320.0, 3), (402, 3), (499, 3), (500, 5), (899, 5), (900, 7), (1_366, 7)] {
            XCTAssertEqual(YapMomentGridLayout.columns(width: width), columns)
            XCTAssertEqual(
                YapMomentGridLayout.side(width: width) * Double(columns) + YapMomentGridLayout.gap * Double(columns - 1), width, accuracy: 1e-9
            )
        }
        XCTAssertEqual(YapMomentGridLayout.side(width: 0), 0)
    }

    // MARK: - Undo

    func testWhatWasDeletedIsNowhereAndNothingElseIsMissing() {
        let all = (0..<4).map { moment(Double($0)) }
        let pending = YapPendingMomentDeletion(ids: [all[1].id, all[2].id], deadline: noon)
        XCTAssertEqual(YapPendingMomentDeletion.visible(all, pending: pending).map(\.id), [all[0].id, all[3].id])
        XCTAssertEqual(YapPendingMomentDeletion.visible(all, pending: nil), all)
        XCTAssertEqual(YapPendingMomentDeletion.window(voiceOverRunning: false), 5)
        XCTAssertEqual(YapPendingMomentDeletion.window(voiceOverRunning: true), 15)
        XCTAssertEqual(YapPendingMomentDeletion.label(count: 1), "Deleted")
        XCTAssertEqual(YapPendingMomentDeletion.label(count: 3), "3 Deleted")
    }

    /// The photos are on the disk until Undo is over, which is where Catch-Up reads them.
    func testCatchUpHasNothingOfAPhotoWhileItsDeletionCanBeUndone() async {
        let kept = YapVisualMoment(capturedAt: noon.addingTimeInterval(-60), kind: .slide, ocrText: "Roadmap\nPhase one", calendar: utc)
        let deleted = YapVisualMoment(
            capturedAt: noon.addingTimeInterval(-90), kind: .whiteboard, caption: "Not for sharing", ocrText: "NORTHWIND offer", calendar: utc
        )
        let ledger = YapPendingDeletionLedger(), now = noon
        let engine = YapQuickRecapEngine(visualMomentSource: { ledger.visible { [kept, deleted] } })
        func everything() async -> String {
            let written = await engine.summarizeAsync(turns: [], window: .fiveMinutes, now: now)
            return [
                engine.summarize(turns: [], window: .fiveMinutes, now: now),
                engine.summarizeExtractive(turns: [], window: .fiveMinutes, now: now), written
            ].map(\.shareableText).joined(separator: "\n")
        }
        let before = await everything()
        XCTAssertTrue(before.contains("NORTHWIND") && before.contains("Not for sharing"), before)

        // The summary from a moment ago, with it in, is not what is shown now.
        ledger.note(YapPendingMomentDeletion(ids: [deleted.id], deadline: noon))
        let during = await everything()
        XCTAssertTrue(during.contains("Roadmap"), during)
        for word in ["NORTHWIND", "Not for sharing"] { XCTAssertFalse(during.contains(word), during) }

        ledger.note(nil)
        let after = await everything()
        XCTAssertEqual(after, before, "Undo brings it back")
    }

    /// Deleted for good, or just deleted, while the photos are being read.
    func testAPhotoDoesNotSlipIntoCatchUpAsItsDeletionBeginsOrEnds() {
        let photo = moment(0), other = moment(1)
        let pending = YapPendingMomentDeletion(ids: [photo.id], deadline: noon)
        let ledger = YapPendingDeletionLedger()
        for (before, during) in [(pending, nil), (nil, pending)] as [(YapPendingMomentDeletion?, YapPendingMomentDeletion?)] {
            ledger.note(before)
            let seen = ledger.visible {
                ledger.note(during)
                return [photo, other]
            }
            XCTAssertEqual(seen.map(\.id), [other.id])
        }
    }

    // MARK: - Where It Was Taken

    func testAMeetingsNameIsNotSaidOverAMomentBehindItsLock() {
        for title in ["Acme acquisition", "", nil] as [String?] {
            for isInMeeting in [true, false] {
                XCTAssertEqual(YapMomentPlace.label(isInMeeting: isInMeeting, meetingTitle: title, isOpen: false), "Locked")
            }
        }
        XCTAssertEqual(YapMomentPlace.label(isInMeeting: true, meetingTitle: "Acme acquisition", isOpen: true), "Acme acquisition")
        XCTAssertEqual(YapMomentPlace.label(isInMeeting: true, meetingTitle: "", isOpen: true), "Meeting")
        XCTAssertEqual(YapMomentPlace.label(isInMeeting: true, meetingTitle: nil, isOpen: true), "Meeting")
        XCTAssertEqual(YapMomentPlace.label(isInMeeting: false, meetingTitle: nil, isOpen: true), "Ambient")
    }

    /// Yap is ended with Undo still up: the photo is there, and goes nowhere until the user says so.
    func testAPhotoWhoseUndoWasCutShortIsKeptAndHeld() {
        let photo = moment(0)
        var hold = YapCaptureHold()
        hold.beginEditing(photo.id)
        XCTAssertTrue(hold.isHeld(photo.id))
        let next = hold.afterRelaunch(existing: [photo.id])
        XCTAssertTrue(next.isHeld(photo.id))
        XCTAssertEqual(next.reason(photo.id), .interrupted)
    }

    // MARK: - Save to Photos

    private final class Saved: @unchecked Sendable {
        var settings = YapSettings()
    }

    func testAPhotoAskedForByNameIsSavedWithTheSwitchOff() {
        let saved = Saved()
        saved.settings.saveSnapsToPhotos = false
        let gate = YapPhotoSaveGate(settings: { saved.settings })
        XCTAssertNil(gate.begin(), "the switch is about the ones that are saved by themselves")
        let ticket = gate.beginExplicit()
        XCTAssertNotNil(ticket)
        guard let ticket else { return }
        XCTAssertNil(gate.refusal(for: ticket))
        var asked = 0
        XCTAssertNil(gate.performIfAuthorized(ticket) { asked += 1 })
        XCTAssertEqual(asked, 1)
        XCTAssertEqual(gate.performIfAuthorized(ticket) { asked += 1 }, .cancelled, "once")
        XCTAssertEqual(asked, 1)
        XCTAssertNil(gate.requestEnded(ticket))
    }

    func testPrivacyLockRefusesAPhotoAskedForByName() throws {
        let saved = Saved()
        saved.settings.saveSnapsToPhotos = false
        let gate = YapPhotoSaveGate(settings: { saved.settings })
        // It comes on before the library is asked.
        let first = try XCTUnwrap(gate.beginExplicit())
        gate.setPrivacyLock(true) { saved.settings.privacyLockEnabled = true }
        XCTAssertEqual(gate.performIfAuthorized(first) { XCTFail("asked") }, .cancelled)
        XCTAssertNil(gate.beginExplicit())
        gate.setPrivacyLock(false) { saved.settings.privacyLockEnabled = false }
        XCTAssertEqual(gate.refusal(for: first), .cancelled, "it stays called off")
        // And while the library has it.
        let second = try XCTUnwrap(gate.beginExplicit())
        XCTAssertNil(gate.performIfAuthorized(second) {})
        gate.setPrivacyLock(true)
        XCTAssertEqual(gate.requestEnded(second), .privacyLock)
        // Saved by another process, and not told to this gate.
        gate.setPrivacyLock(false)
        saved.settings.privacyLockEnabled = true
        XCTAssertNil(gate.beginExplicit())
    }

    func testAPhotoAskedForByNameWaitsForTheHoldAndKeepsItsLeaveWhenItIsRenewed() throws {
        let saved = Saved()
        saved.settings.saveSnapsToPhotos = false
        let gate = YapPhotoSaveGate(settings: { saved.settings }, isHoldSaved: false)
        let ticket = try XCTUnwrap(gate.beginExplicit())
        XCTAssertEqual(gate.performIfAuthorized(ticket) { XCTFail("asked") }, .holdNotSaved)
        let next = try XCTUnwrap(gate.renew(ticket))
        XCTAssertEqual(gate.refusal(for: ticket), .cancelled)
        XCTAssertTrue(gate.settleHold { true })
        XCTAssertNil(gate.refusal(for: next))
        gate.callOff(next)
        XCTAssertEqual(gate.refusal(for: next), .cancelled)
    }

    // MARK: - How the App Is Wired

    private let ios = (0..<4).reduce(URL(fileURLWithPath: #filePath)) { url, _ in url.deletingLastPathComponent() }

    private func code(_ path: String) throws -> String {
        try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)
            .components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }

    private func block(_ code: String, _ opening: String, line: UInt = #line) throws -> String {
        let start = try XCTUnwrap(code.range(of: opening), "\(opening) is missing", line: line)
        var depth = 1, index = start.upperBound
        while index < code.endIndex, depth > 0 {
            if code[index] == "{" { depth += 1 }
            if code[index] == "}" { depth -= 1 }
            index = code.index(after: index)
        }
        return String(code[start.lowerBound..<index])
    }

    private func assertInOrder(_ parts: [String], in text: String, line: UInt = #line) {
        var from = text.startIndex
        for part in parts {
            guard let found = text.range(of: part, range: from..<text.endIndex) else {
                return XCTFail("\(part) is missing, or comes too early", line: line)
            }
            from = found.upperBound
        }
    }

    func testAClipNeverTouchesTheAudioSessionWhileYapListens() throws {
        let clip = try code("Yap/Services/YapClipPlayback.swift")
        XCTAssertFalse(clip.contains("setActive(false"), "it is given back by its claim")
        XCTAssertEqual(clip.components(separatedBy: "setCategory(").count - 1, 1)
        XCTAssertEqual(clip.components(separatedBy: "setActive(").count - 1, 1)
        assertInOrder(
            ["guard !isMicrophoneInUse(), !isPrivacyLocked() else {", "setCategory(.playback", "setActive(true"],
            in: try block(clip, "private func switchSoundOn() {")
        )
        assertInOrder(["guard !isMicrophoneInUse() else { return }", "claim {"], in: try block(clip, "private func claimSession() {"))
        assertInOrder(
            ["guard !isMicrophoneInUse() else {", "relinquish(claim)", "return", "deactivateAudioSession(claim)"],
            in: try block(clip, "private func releaseSession() {")
        )
        // Begins without its sound, and is not something that is heard then.
        XCTAssertTrue(try block(clip, "init() {").contains("player.isMuted = true"))
        XCTAssertTrue(clip.contains("$0.isPlaying && !$0.player.isMuted"))
    }

    func testThereIsOnePlayerAndNoneOfTheSystemsControls() throws {
        let views = ios.appendingPathComponent("Yap/Views")
        for name in try FileManager.default.contentsOfDirectory(atPath: views.path) where name.hasSuffix(".swift") {
            let text = try code("Yap/Views/\(name)")
            XCTAssertFalse(text.contains("AVPlayerViewController"), name)
            XCTAssertFalse(text.contains("YapVisualMomentDetailView"), name)
        }
        let model = try code("Yap/Services/YapMediaViewerModel.swift")
        XCTAssertEqual(model.components(separatedBy: "YapClipPlayback()").count - 1, 1)
    }

    func testEveryWayInOpensTheViewerOverTheWholeScreen() throws {
        for (file, count) in [
            ("AmbientTabView", 1), ("MeetingDetailView", 1), ("LiveMeetingView", 1), ("YapCameraCaptureView", 1),
            ("YapVisualMomentViews", 1), ("YapMomentGrid", 1)
        ] {
            XCTAssertEqual(try code("Yap/Views/\(file).swift").components(separatedBy: ".yapMediaViewer(").count - 1, count, file)
        }
        let viewer = try code("Yap/Views/YapMediaViewerController.swift")
        XCTAssertTrue(viewer.contains("modalPresentationStyle = .fullScreen"))
        // Out of its own crop, back into what is shown by then, and not in the middle of something.
        XCTAssertTrue(viewer.contains("alignmentRectProvider"))
        XCTAssertTrue(viewer.contains("id: viewer.model.currentID"))
        XCTAssertTrue(viewer.contains("gestures.dismissMayBegin(dx: context.velocity.dx, dy: context.velocity.dy)"))
        // Each goes through what it was opened from.
        XCTAssertTrue(try code("Yap/Views/MeetingDetailView.swift").contains("photo.meetingId.map { .meeting($0) }"))
        XCTAssertTrue(try code("Yap/Views/LiveMeetingView.swift").contains("moment.meetingId.map { .meeting($0) }"))
        // Settled as it opens. Looked up later, deleting the photo it was opened on would close it.
        let ambient = try code("Yap/Views/AmbientTabView.swift")
        let request = try block(ambient, "private var photoRequest: Binding<YapMediaViewerRequest?> {")
        XCTAssertTrue(request.contains("scope: .day($0.day)"))
        XCTAssertFalse(request.contains("visual.moment("))
    }

    func testPrivacyLockClearsEveryDecodedPhotoAndRefusesEveryChange() throws {
        let service = try code("Yap/Services/YapVisualCaptureService.swift")
        let locks = try block(service, "func setPrivacyLock(_ enabled: Bool, saving save: () -> Void) {")
        assertInOrder(["photoSaves.setPrivacyLock(enabled, write: save)", "if enabled {", "images.forgetAll()", "commitDeletion()"], in: locks)
        assertInOrder(
            ["isPrivacyLocked = isLocked", "guard isLocked else { return }", "images.forgetAll()"],
            in: try block(service, "func refreshPrivacyLock(enabled: Bool? = nil) {")
        )
        let forgets = try block(service, "func forgetAll() {")
        for cache in ["thumbs.removeAllObjects()", "pages.removeAllObjects()", "journal.removeAllObjects()", "purges += 1"] { XCTAssertTrue(forgets.contains(cache), cache) }
        for (opening, guarded) in [
            ("func delete(_ moment: YapVisualMoment) -> Bool {", "guard !isLockedNow() else { return false }"),
            ("func deleteSoon(_ moments: [YapVisualMoment]) -> Bool {", "guard !isLockedNow() else { return false }"),
            ("func setCaption(_ id: UUID, _ caption: String?) {", "guard !isLockedNow() else { return }"),
            ("func setDayCover(_ moment: YapVisualMoment, _ isCover: Bool) {", "guard !isLockedNow() else { return }"),
            ("func saveToPhotos(_ moment: YapVisualMoment) async -> YapPhotosSaveOutcome {", "guard !isLockedNow() else { return .refusedByPrivacyLock }")
        ] {
            let body = try block(service, opening).dropFirst(opening.count).trimmingCharacters(in: .whitespacesAndNewlines)
            XCTAssertTrue(body.hasPrefix(guarded), opening)
        }
        XCTAssertTrue(try block(service, "func isLockedNow() -> Bool {").contains("!store.isPrivacyLockConfirmedOff()"))
        let model = try code("Yap/Services/YapMediaViewerModel.swift")
        XCTAssertTrue(try block(model, "func copy(_ text: String) {").contains("guard mayAct else { return }"))
        XCTAssertTrue(try block(model, "func sendToKeyboard(_ text: String) {").contains("guard mayAct,"))
        XCTAssertTrue(model.contains("private var mayAct: Bool { isOpen && !visual.isLockedNow() }"))
        XCTAssertTrue(try block(model, "func share(_ moments: [YapVisualMoment], original: Bool = false, from presenter: @escaping () -> UIViewController?) {")
            .contains("!visual.isLockedNow()"))
    }

    /// Whoever asks for a photo, the loader asks the saved settings: before it hands one out of memory,
    /// before it reads one, and again before it shows or keeps what it decoded.
    func testNoDecodedPhotoIsHandedOutUnderPrivacyLock() throws {
        let service = try code("Yap/Services/YapVisualCaptureService.swift")
        let loader = try block(service, "final class YapVisualImageLoader: @unchecked Sendable {")
        assertInOrder(
            ["guard store.isPrivacyLockConfirmedOff() else {", "forgetAll()", "return nil", "return found"],
            in: try block(loader, "private func allowed(_ found: UIImage?, _ store: YapSharedStore) -> UIImage? {")
        )
        XCTAssertEqual(loader.components(separatedBy: ".object(forKey:").count - 1, 1, "there is one way into the caches")
        XCTAssertEqual(loader.components(separatedBy: "allowed(cached(").count - 1, 1)
        XCTAssertTrue(loader.contains("return allowed(sizes.lazy.compactMap"))
        assertInOrder([
            "memoryImage(filename: filename, maxPixel: maxPixel, look: look, store: store)",
            "guard isWanted(), store.isPrivacyLockConfirmedOff(), let data = store.visualMomentImageData(filename: filename)",
            "guard let decoded, store.isPrivacyLockConfirmedOff(), forgetCount(filename).purge == purge else { return nil }",
            ".setObject(decoded"
        ], in: loader)

        // And whoever shows one asks before it does.
        let pager = try code("Yap/Views/YapMediaPager.swift")
        assertInOrder(["!model.visual.isLockedNow() {", "canvas.showPlaceholder("], in: pager)
        assertInOrder(["await model.picture(of: moment)", "guard !model.visual.isLockedNow() else {", "canvas.show(loaded.original"], in: pager)
        assertInOrder(
            ["!visual.isLockedNow()", "image = nil", "return", "anyMemoryImage("],
            in: try block(try code("Yap/Views/YapMediaViewerController.swift"), "fileprivate func fill() {")
        )
        let preview = try block(try code("Yap/Views/YapMomentGrid.swift"), "private struct YapMomentPreview: View {")
        assertInOrder([
            "YapVisualCaptureService.shared.isLockedNow()", "guard !isPrivacyLocked else { return }", "YapDecodedPicture.ready(",
            "if isPrivacyLocked {", "Color.black", "} else if let picture", "YapMomentPreviewPicture(image: picture.image)",
            ".onReceive(visual.$isPrivacyLocked) { if $0 { hide() } }",
            "YapDecodedPicture.load(", "guard !visual.isLockedNow() else { return hide() }", "picture = loaded"
        ], in: preview)
        // UIKit puts the preview away as the grid goes: the photo is off the screen before that begins.
        let blackens = try block(try code("Yap/Views/YapMomentGrid.swift"), "private final class YapMomentPreviewView: UIImageView {")
        assertInOrder(["$isPrivacyLocked.filter { $0 }.sink", "self.image = nil", "CATransaction.flush()", "isLockedNow()"], in: blackens)
        // Face ID opens nothing under it either, however long the prompt was up.
        let opens = try block(service, "func openLocked(_ moment: YapVisualMoment, reason: String = \"Open this locked moment.\") async -> Bool {")
        assertInOrder(
            ["guard !isLockedNow() else { return false }", "YapMomentAuthenticator.authenticate(reason)", "guard !isLockedNow(),", "access.grant("],
            in: opens
        )
    }

    func testAClipIsSilentAgainAfterPrivacyLockAndNothingIsLeftOfOneThatWasRefused() throws {
        let clip = try code("Yap/Services/YapClipPlayback.swift")
        assertInOrder(["wantsSound = false", "evict()"], in: try block(clip, "func letGoForPrivacyLock() {"))
        assertInOrder(
            ["guard let copy, !Task.isCancelled, ticket == generation, !isPrivacyLocked() else {", "copy?.remove()", "evict()", "return", "staged = copy"],
            in: try block(clip, "func load(_ moment: YapVisualMoment, store: YapSharedStore, access: YapMomentAccess, look recipe: YapLookRecipe?) async {")
        )
    }

    func testWhatOnePhotoPlaysStopsAsThePageTurns() throws {
        let card = try block(try code("Yap/Views/YapMomentViewer.swift"), "struct YapSaidAroundCard: View {")
        assertInOrder(["playback.stop()", "playing = nil"], in: try block(card, ".onChange(of: momentID) { _, _ in"))
        XCTAssertTrue(try code("Yap/Views/YapMomentInspector.swift").contains("YapSaidAroundCard(momentID: moment.id,"))
    }

    func testTheLockTakesDownWhatIsOverThePageBeforeThePage() throws {
        let viewer = try code("Yap/Views/YapMediaViewerController.swift")
        let locks = try block(viewer, "func privacyLockChanged(isLocked: Bool) {")
        assertInOrder(
            ["sharer.dismiss()", "dismiss(animated: false)", "model.letGoForPrivacyLock()", "pager?.letGo()", "remove(child)", "showLock()"],
            in: locks
        )
        let model = try code("Yap/Services/YapMediaViewerModel.swift")
        assertInOrder(["clip.letGoForPrivacyLock()", "evict()", "visual.closeLockedMoments()"], in: try block(model, "func letGoForPrivacyLock() {"))
        XCTAssertTrue(model.contains("excludedActivityTypes = [.saveToCameraRoll]"))
        assertInOrder(
            ["dismiss(animated: false)", "dropCopies()"], in: try block(model, "func dismiss() {")
        )
        // On black, and never the photo made unclear.
        let lock = try block(try code("Yap/Views/YapMediaViewerChrome.swift"), "struct YapViewerLockView: View {")
        XCTAssertTrue(lock.contains("Text(\"Hidden by Privacy Lock\")"))
        XCTAssertTrue(lock.contains("Color.black.ignoresSafeArea()"))
        for shows in ["uiImage", "Palette", "title", "capturedAt", "blur"] { XCTAssertFalse(lock.contains(shows), shows) }
        for file in ["YapMediaViewerController", "YapMediaPager", "YapMediaViewerChrome", "YapMomentInspector", "YapMomentGrid"] {
            XCTAssertFalse(try code("Yap/Views/\(file).swift").contains(".blur("), file)
        }
    }

    func testAPhotoIsHeldFromTheTapOnDeleteUntilItIsGoneOrBack() throws {
        let service = try code("Yap/Services/YapVisualCaptureService.swift")
        assertInOrder(
            ["commitDeletion()", "ids.forEach(beginEditing)", "pendingDeletion = ", "reload()"],
            in: try block(service, "func deleteSoon(_ moments: [YapVisualMoment]) -> Bool {")
        )
        assertInOrder(
            ["pendingDeletion = nil", "reload()", "pending.ids.forEach(endEditing)"], in: try block(service, "func undoDeletion() {")
        )
        assertInOrder(
            ["!remove($0)", "pendingDeletion = nil", "failedDeletions += 1"], in: try block(service, "func commitDeletion() -> Bool {")
        )
        assertInOrder(["UIApplication.didEnterBackgroundNotification", "self.commitDeletion()"], in: service)
        // Catch-Up reads the disk, and goes by the same.
        XCTAssertTrue(service.contains("didSet { Self.deletions.note(pendingDeletion) }"))
        XCTAssertTrue(try code("Yap/Services/YapDictationBridge.swift")
            .contains("visualMomentSource: { YapVisualCaptureService.deletions.visible { YapSharedStore.shared.loadVisualMoments() } }"))
        XCTAssertTrue(service.contains("YapPendingMomentDeletion.visible(store.loadVisualMoments().reversed(), pending: pendingDeletion)"))
    }

    func testTheGridNeverDecodesAWholePhotoForACell() throws {
        let page = try code("Yap/Views/YapVisualMomentViews.swift")
        let thumbnail = try block(page, "struct YapVisualThumbnail: View {")
        XCTAssertTrue(thumbnail.contains("maxPixel = YapThumbnailBucket.pixels("))
        XCTAssertFalse(thumbnail.contains("maxLongEdge"))
        // A panorama does not take the taps of the photo beside it.
        for part in [thumbnail, try block(try code("Yap/Views/YapDeckMedia.swift"), "struct YapDeckVisualThumb: View {")] {
            assertInOrder([".scaledToFill()", ".clipShape(shape)", ".contentShape(shape)"], in: part)
        }
        let cell = try block(try code("Yap/Views/YapMomentGrid.swift"), "private struct YapMomentGridCell: View {")
        XCTAssertTrue(cell.contains("YapVisualThumbnail(moment: moment, side: side"))
        XCTAssertFalse(cell.contains("ProgressView"))
        let gallery = try block(try code("Yap/Views/YapMomentGrid.swift"), "struct YapMomentGalleryView: View {")
        assertInOrder(["if isPrivacyLocked {", "Hidden by Privacy Lock", "wall(width:"], in: gallery)
        XCTAssertTrue(gallery.contains("pinnedViews: [.sectionHeaders]"))
    }

    func testTheNewFilesAreTheAppsAlone() throws {
        let project = try String(contentsOf: ios.appendingPathComponent("Yap.xcodeproj/project.pbxproj"), encoding: .utf8)
        for file in [
            "YapMediaViewerController", "YapMediaPager", "YapMediaViewerChrome", "YapMomentInspector", "YapMomentGrid",
            "YapMediaViewerModel", "YapClipPlayback", "YapSampleMoments"
        ] {
            XCTAssertEqual(project.components(separatedBy: "/* \(file).swift in Sources */").count - 1, 2, file)
        }
        let sample = try String(contentsOf: ios.appendingPathComponent("Yap/Services/YapSampleMoments.swift"), encoding: .utf8)
        XCTAssertTrue(sample.hasPrefix("#if DEBUG && targetEnvironment(simulator)\n"))
        XCTAssertTrue(sample.hasSuffix("#endif\n"))
    }
}
