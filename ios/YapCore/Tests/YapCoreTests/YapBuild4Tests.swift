import XCTest
@testable import YapCore

/// Build 4 (0.1.83): safe Undo, safe delivery of a waiting dictation, the diagnostic log
/// that syncs to the Mac, Privacy Lock, and the logic behind the reworked screens.
final class YapBuild4Tests: XCTestCase {

    // MARK: - Helpers

    private func makeDirectory() -> (URL, () -> Void) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("YapBuild4Tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return (directory, { try? FileManager.default.removeItem(at: directory) })
    }

    private func makeStore() -> (YapSharedStore, () -> Void) {
        let (directory, removeDirectory) = makeDirectory()
        let suiteName = "com.yap.tests.build4.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let store = YapSharedStore(
            customContainerURL: directory,
            customDefaults: defaults,
            enableDarwinNotifications: false
        )
        return (store, {
            removeDirectory()
            defaults.removePersistentDomain(forName: suiteName)
        })
    }

    private func fileSize(_ url: URL) -> Int {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.intValue ?? 0
    }

    private let documentA = UUID(uuidString: "AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA")!
    private let documentB = UUID(uuidString: "BBBBBBBB-BBBB-4BBB-8BBB-BBBBBBBBBBBB")!

    // MARK: - Safe Undo

    func testUndoRemovesExactlyWhatWasInsertedWhenItIsStillBeforeTheCursor() {
        var stack = YapKeyboardUndoStack()
        stack.record("Ship it at four. ")
        XCTAssertTrue(stack.canUndo)

        let context = "Hi Maya. Ship it at four. "
        XCTAssertTrue(stack.isValid(contextBeforeInput: context))
        XCTAssertEqual(stack.popForUndo(contextBeforeInput: context), "Ship it at four. ".count)
        XCTAssertFalse(stack.canUndo)
    }

    func testUndoIsRefusedOnceTheCursorMoved() {
        var stack = YapKeyboardUndoStack()
        stack.record("Ship it at four. ")
        // The cursor was put back in the middle of the sentence.
        let context = "Hi Maya. Ship it"
        XCTAssertFalse(stack.isValid(contextBeforeInput: context))
        XCTAssertNil(stack.popForUndo(contextBeforeInput: context), "must not delete 17 characters from somewhere else")
        XCTAssertFalse(stack.canUndo, "a refused Undo is not offered again")
    }

    func testUndoIsRefusedOnceTheTextWasEdited() {
        var stack = YapKeyboardUndoStack()
        stack.record("Ship it at four. ")
        XCTAssertFalse(stack.validate(contextBeforeInput: "Hi Maya. Ship it at four. Thanks"), "typed after it")
        XCTAssertFalse(stack.canUndo)

        stack.record("Ship it at four. ")
        XCTAssertFalse(stack.validate(contextBeforeInput: "Hi Maya. Ship it at four."), "one character deleted")
        XCTAssertFalse(stack.canUndo)
    }

    func testUndoIsRefusedInADifferentOrEmptyField() {
        var stack = YapKeyboardUndoStack()
        stack.record("Ship it at four. ")
        XCTAssertNil(stack.popForUndo(contextBeforeInput: "Dear landlord, "))

        stack.record("Ship it at four. ")
        XCTAssertNil(stack.popForUndo(contextBeforeInput: ""))

        stack.record("Ship it at four. ")
        XCTAssertNil(stack.popForUndo(contextBeforeInput: nil))
        XCTAssertFalse(stack.canUndo)
    }

    func testUndoValidationKeepsTheStackWhileNothingChanged() {
        var stack = YapKeyboardUndoStack()
        stack.record("Hello ")
        stack.record("world ")
        XCTAssertTrue(stack.validate(contextBeforeInput: "Hello world "))
        XCTAssertEqual(stack.entries, ["Hello ", "world "])

        // Newest first, each one checked against what is then in front of the cursor.
        XCTAssertEqual(stack.popForUndo(contextBeforeInput: "Hello world "), 6)
        XCTAssertEqual(stack.popForUndo(contextBeforeInput: "Hello "), 6)
        XCTAssertNil(stack.popForUndo(contextBeforeInput: ""))
    }

    func testUndoAcceptsAnAppThatOnlyShowsTheEndOfALongInsertion() {
        let inserted = "First sentence of a long dictation. Second sentence that ends here. "
        // Some apps only hand over the text back to the last sentence.
        XCTAssertEqual(
            YapKeyboardUndoStack.deleteCount(forInserted: inserted, contextBeforeInput: " Second sentence that ends here. "),
            inserted.count
        )
        // Too little to go on.
        XCTAssertNil(YapKeyboardUndoStack.deleteCount(forInserted: inserted, contextBeforeInput: "re. "))
        // The visible text is not the end of the insertion.
        XCTAssertNil(YapKeyboardUndoStack.deleteCount(forInserted: inserted, contextBeforeInput: " Second sentence that ends"))
    }

    func testUndoCountsCharactersNotBytes() {
        let inserted = "Café 👍🏽 done "
        XCTAssertEqual(
            YapKeyboardUndoStack.deleteCount(forInserted: inserted, contextBeforeInput: "Note: " + inserted),
            inserted.count
        )
        XCTAssertEqual(inserted.count, 12, "the emoji with its skin tone is one character, and one delete")
    }

    func testUndoStackIsBoundedAndIgnoresEmptyInsertions() {
        var stack = YapKeyboardUndoStack()
        stack.record("")
        XCTAssertFalse(stack.canUndo)
        for index in 0..<(YapKeyboardUndoStack.limit + 5) {
            stack.record("\(index) ")
        }
        XCTAssertEqual(stack.entries.count, YapKeyboardUndoStack.limit)
        XCTAssertEqual(stack.entries.last, "\(YapKeyboardUndoStack.limit + 4) ")
        stack.removeAll()
        XCTAssertFalse(stack.canUndo)
    }

    // MARK: - Pending Dictation Delivery

    private let asked = Date(timeIntervalSince1970: 1_800_000_000)
    /// A field that said it is no private one. Nothing goes into any other.
    private let plain = YapTextTraitsFingerprint(
        keyboardType: 0, returnKeyType: 0, autocapitalizationType: 2, sensitivity: .ordinary
    )

    func testDictationIsInsertedInTheFieldItWasAskedFor() {
        let anchor = YapDocumentAnchor(documentID: documentA, contextBeforeInput: "", traits: plain, at: asked)
        let current = YapDocumentAnchor(documentID: documentA, contextBeforeInput: "", traits: plain, at: asked.addingTimeInterval(8))
        XCTAssertEqual(
            YapPendingDeliveryLogic.decide(
                anchor: anchor,
                current: current,
                completedAt: asked.addingTimeInterval(7),
                now: asked.addingTimeInterval(8)
            ),
            .insert
        )
    }

    func testDictationIsNeverInsertedIntoADifferentField() {
        // Two empty message fields look exactly the same, apart from their identifier.
        let anchor = YapDocumentAnchor(documentID: documentA, contextBeforeInput: "", traits: plain, at: asked)
        let other = YapDocumentAnchor(documentID: documentB, contextBeforeInput: "", traits: plain, at: asked.addingTimeInterval(8))
        XCTAssertEqual(
            YapPendingDeliveryLogic.decide(
                anchor: anchor,
                current: other,
                completedAt: asked.addingTimeInterval(7),
                now: asked.addingTimeInterval(8)
            ),
            .askFirst(.documentChanged)
        )

        // Different text in front of the cursor, too.
        let elsewhere = YapDocumentAnchor(documentID: documentB, contextBeforeInput: "Dear landlord, about the rent", traits: plain, at: asked)
        let reply = YapDocumentAnchor(documentID: documentA, contextBeforeInput: "Sounds good, see you at", traits: plain, at: asked)
        XCTAssertEqual(
            YapPendingDeliveryLogic.decide(anchor: reply, current: elsewhere, completedAt: asked, now: asked),
            .askFirst(.documentChanged)
        )
    }

    func testStaleDictationAlwaysAsksEvenInTheSameField() {
        let anchor = YapDocumentAnchor(documentID: documentA, contextBeforeInput: "Sounds good, see you at", traits: plain, at: asked)
        let completedAt = asked.addingTimeInterval(5)
        XCTAssertEqual(
            YapPendingDeliveryLogic.decide(
                anchor: anchor,
                current: anchor,
                completedAt: completedAt,
                now: completedAt.addingTimeInterval(YapPendingDeliveryLogic.maximumResultAge + 1)
            ),
            .askFirst(.stale)
        )
        // Right at the limit it is still fresh.
        XCTAssertEqual(
            YapPendingDeliveryLogic.decide(
                anchor: anchor,
                current: anchor,
                completedAt: completedAt,
                now: completedAt.addingTimeInterval(YapPendingDeliveryLogic.maximumResultAge)
            ),
            .insert
        )
        XCTAssertEqual(YapPendingDeliveryLogic.maximumResultAge, 60)
    }

    func testDictationWithNoKnownOriginAsksFirst() {
        let current = YapDocumentAnchor(documentID: documentA, contextBeforeInput: "Hello", traits: plain, at: asked)
        XCTAssertEqual(
            YapPendingDeliveryLogic.decide(anchor: nil, current: current, completedAt: asked, now: asked),
            .askFirst(.unverifiable)
        )
    }

    func testTheLogSaysWhatWasMissingWhenAFieldCannotBeTold() {
        func field(_ id: UUID?, _ text: String?) -> YapDocumentAnchor {
            YapDocumentAnchor(documentID: id, contextBeforeInput: text, traits: plain, at: asked)
        }
        let long = "Sounds good, see you at"
        let branch = YapPendingDeliveryLogic.unverifiableBranch
        XCTAssertEqual(branch(nil, field(documentA, long)), "no_anchor")
        XCTAssertEqual(branch(field(documentA, long), nil), "no_current")
        XCTAssertEqual(branch(field(nil, "Hi"), field(nil, "Hi")), "both_unnamed_context_short")
        XCTAssertEqual(branch(field(nil, long), field(documentA, "Else")), "anchor_unnamed_context_differs")
        XCTAssertEqual(branch(field(documentA, long), field(nil, "Else")), "current_unnamed_context_differs")
    }

    // MARK: - Waiting for the Text

    func testTheKeyboardWaitsWhileYapSaysThatItIsAtWork() {
        let request = UUID()
        func verdict(_ waited: Double, quietFor: Double? = nil, audio: Double = 90, of other: UUID? = nil) -> YapFinishWatch.Verdict {
            let now = asked.addingTimeInterval(waited)
            let progress = quietFor.map {
                YapKeyboardProgress(
                    requestId: other ?? request, stage: .mac, audioSeconds: audio, stampedAt: now.addingTimeInterval(-$0))
            }
            return YapFinishWatch.verdict(request: request, askedAt: asked, progress: progress, now: now)
        }
        // A Yap that says nothing gets the twelve seconds it always had. One look before that is
        // enough: whatever it says after this one is not old by then.
        XCTAssertEqual(verdict(0), .wait(8))
        XCTAssertEqual(verdict(8), .wait(4))
        XCTAssertEqual(verdict(11), .wait(1))
        XCTAssertEqual(verdict(12), .gone)
        // One that says that it is at work is waited for past them.
        XCTAssertEqual(verdict(3, quietFor: 1), .wait(7), "until that word is too old")
        XCTAssertEqual(verdict(9, quietFor: 1), .wait(3))
        XCTAssertEqual(verdict(12, quietFor: 1), .wait(2))
        XCTAssertEqual(verdict(24, quietFor: 1.9), .wait(1), "no longer than there is left")
        XCTAssertEqual(verdict(25, quietFor: 1), .tooLong)
        // It has gone quiet, or it speaks of another dictation, or the clock was set back.
        XCTAssertEqual(verdict(14, quietFor: 8), .gone)
        XCTAssertEqual(verdict(14, quietFor: 7), .wait(1))
        XCTAssertEqual(verdict(14, quietFor: 1, of: UUID()), .gone)
        XCTAssertEqual(verdict(14, quietFor: -5), .gone)
        // Neither of those two is a word about this one, so they do not cut the twelve short.
        XCTAssertEqual(verdict(9, quietFor: 9, of: UUID()), .wait(3))
        XCTAssertEqual(verdict(9, quietFor: -5), .wait(3))
        // As long as it takes, and never for ever.
        XCTAssertEqual(YapFinishWatch.limit(audioSeconds: 5), 16.5)
        XCTAssertEqual(YapFinishWatch.limit(audioSeconds: 600), 28)
        XCTAssertEqual(verdict(27, quietFor: 1, audio: 600), .wait(1))
        XCTAssertEqual(verdict(28, quietFor: 0, audio: 600), .tooLong)
        // Longer than a Mac may take, so this iPhone's own words still make it.
        XCTAssertGreaterThan(YapFinishWatch.limit(audioSeconds: 0), YapComputeTiming.keyboardDeadline(audioSeconds: 600))
        XCTAssertGreaterThanOrEqual(YapFinishWatch.staleAfter, 3 * YapBridgeTiming.progressInterval)
    }

    /// Yap said one thing, a second after it was asked, and was gone. The keyboard sleeps for as
    /// long as it is told to and looks again.
    func testAYapThatStopsTalkingIsGivenUpAfterEightSecondsAndNotTwelve() {
        func givesUp(lastWordAt: Double?) -> Double {
            let request = UUID()
            var waited = YapFinishWatch.firstLook
            for _ in 0..<50 {
                let progress = lastWordAt.flatMap { said in
                    said > waited ? nil : YapKeyboardProgress(
                        requestId: request, stage: .mac, audioSeconds: 90, stampedAt: asked.addingTimeInterval(said))
                }
                let verdict = YapFinishWatch.verdict(
                    request: request, askedAt: asked, progress: progress, now: asked.addingTimeInterval(waited))
                guard case .wait(let pause) = verdict else {
                    XCTAssertEqual(verdict, .gone)
                    return waited
                }
                waited += pause
            }
            XCTFail("it never gave up")
            return waited
        }
        XCTAssertEqual(givesUp(lastWordAt: 1), 9)
        XCTAssertEqual(givesUp(lastWordAt: 0), 8)
        XCTAssertEqual(givesUp(lastWordAt: 3), 11)
        XCTAssertEqual(givesUp(lastWordAt: 7), 15)
        XCTAssertEqual(givesUp(lastWordAt: nil), 12, "not a word")
    }

    func testProgressIsInTheSharedStoreAndHoldsNothingThatWasSaid() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("yap-progress-\(UUID().uuidString)")
        let suite = "yap.progress.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        let store = YapSharedStore(customContainerURL: folder, customDefaults: defaults, enableDarwinNotifications: false)
        XCTAssertNil(store.loadKeyboardProgress())
        let progress = YapKeyboardProgress(requestId: UUID(), stage: .formatting, audioSeconds: 41.5, stampedAt: asked)
        store.saveKeyboardProgress(progress)
        XCTAssertEqual(store.loadKeyboardProgress(), progress)
        XCTAssertNil(defaults.data(forKey: "yap.shared.keyboardProgress.v1"), "one small file, and nothing beside it")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(progress)) as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["requestId", "stage", "audioSeconds", "stampedAt"])
        store.clearKeyboardProgress()
        XCTAssertNil(store.loadKeyboardProgress())
    }

    func testTextThatCameTooLateIsOfferedAndOnlyGoesInWhereNothingChanged() throws {
        let field = YapDocumentAnchor(documentID: documentA, contextBeforeInput: "See you at", traits: plain, at: asked)
        var request = YapKeyboardPendingRequest(startedAt: asked, anchor: field)
        XCTAssertFalse(YapLateDelivery.isAwaited(request, now: asked), "still waited for")
        request.gaveUpAt = asked.addingTimeInterval(12).timeIntervalSince1970
        let done = asked.addingTimeInterval(13)
        XCTAssertTrue(YapLateDelivery.isAwaited(request, now: done))
        XCTAssertTrue(YapLateDelivery.isAwaited(request, now: asked.addingTimeInterval(132)))
        XCTAssertFalse(YapLateDelivery.isAwaited(request, now: asked.addingTimeInterval(133)))
        XCTAssertTrue(YapLateDelivery.isOffered(request, completedAt: done, now: done.addingTimeInterval(120)))
        XCTAssertFalse(YapLateDelivery.isOffered(request, completedAt: done, now: done.addingTimeInterval(121)))

        func goesIn(_ current: YapDocumentAnchor?, locked: Bool = false, after wait: Double = 1) -> Bool {
            YapLateDelivery.insertsByItself(
                request, current: current, completedAt: done, isPrivacyLocked: locked, now: done.addingTimeInterval(wait))
        }
        XCTAssertTrue(goesIn(field))
        XCTAssertFalse(goesIn(field, locked: true))
        XCTAssertFalse(goesIn(nil))
        XCTAssertFalse(goesIn(field, after: 61), "it has been ready for too long")
        // Written by hand meanwhile, or another field, or a password's.
        XCTAssertFalse(goesIn(YapDocumentAnchor(documentID: documentA, contextBeforeInput: "See you at 7", traits: plain)))
        XCTAssertFalse(goesIn(YapDocumentAnchor(documentID: documentB, contextBeforeInput: "See you at", traits: plain)))
        XCTAssertFalse(goesIn(YapDocumentAnchor(documentID: documentA, contextBeforeInput: "See you at")))
        // Not named by iOS, now or when it was asked for, or both: long as the same words are.
        let long = "Sounds good, see you at"
        func named(_ id: UUID?) -> YapDocumentAnchor {
            YapDocumentAnchor(documentID: id, contextBeforeInput: long, traits: plain, at: asked)
        }
        for (then, now) in [(nil, nil), (documentA, nil), (nil, documentA)] as [(UUID?, UUID?)] {
            request.anchor = named(then)
            XCTAssertFalse(goesIn(named(now)))
        }
        request.anchor = named(documentA)
        XCTAssertTrue(goesIn(named(documentA)))
        request.dropAnchor(.fieldChanged)
        XCTAssertFalse(goesIn(field), "the cursor has been somewhere else")
        request.dropAnchor(.inkLeft)
        XCTAssertEqual(request.anchorLoss, .fieldChanged, "the first reason stands")

        // A request an older keyboard saved has neither.
        let old = try JSONDecoder().decode(
            YapKeyboardPendingRequest.self,
            from: Data(#"{"id":"\#(UUID().uuidString)","startedAt":1,"trigger":"tap"}"#.utf8))
        XCTAssertNil(old.gaveUpAt)
        XCTAssertNil(old.anchorLoss)
    }

    func testSameTextStandsInForAMissingIdentifierOnlyWhileTheKeyboardStayed() {
        let text = "Sounds good, see you at"
        func field(_ id: UUID?, _ text: String) -> YapDocumentAnchor {
            YapDocumentAnchor(documentID: id, contextBeforeInput: text, traits: plain, at: asked)
        }
        func decide(_ anchor: YapDocumentAnchor, _ current: YapDocumentAnchor, stayed: Bool) -> YapPendingDeliveryDecision {
            YapPendingDeliveryLogic.decide(
                anchor: anchor, current: current, completedAt: asked, isUninterrupted: stayed, now: asked)
        }
        // Another document is another document, whatever is written in it.
        for stayed in [true, false] {
            XCTAssertEqual(decide(field(documentA, text), field(documentB, text), stayed: stayed), .askFirst(.documentChanged))
        }

        // No identifier on one side or on both, same text. Once the keyboard was away, that may be
        // the same draft in another app.
        for (then, now) in [(nil, nil), (documentA, nil), (nil, documentA)] as [(UUID?, UUID?)] {
            XCTAssertEqual(decide(field(then, text), field(now, text), stayed: true), .insert)
            XCTAssertEqual(decide(field(then, text), field(now, text), stayed: false), .askFirst(.unverifiable))
            XCTAssertEqual(
                YapPendingDeliveryLogic.decide(
                    anchor: field(then, text), current: field(now, text), completedAt: asked, now: asked),
                .askFirst(.unverifiable), "nobody said that it stayed")
        }

        // The same document with other words in front of the cursor: only without a trip.
        XCTAssertEqual(decide(field(documentA, text), field(documentA, "Dear"), stayed: true), .insert)
        XCTAssertEqual(decide(field(documentA, text), field(documentA, "Dear"), stayed: false), .askFirst(.unverifiable))

        // A couple of characters prove nothing.
        let short = YapDocumentAnchor(documentID: nil, contextBeforeInput: "Hi", traits: plain, at: asked)
        XCTAssertEqual(
            YapPendingDeliveryLogic.decide(anchor: short, current: short, completedAt: asked, now: asked),
            .askFirst(.unverifiable)
        )
        let empty = YapDocumentAnchor(documentID: nil, contextBeforeInput: nil, traits: plain, at: asked)
        XCTAssertEqual(
            YapPendingDeliveryLogic.decide(anchor: empty, current: empty, completedAt: asked, now: asked),
            .askFirst(.unverifiable)
        )
    }

    func testDocumentAnchorKeepsAHashAndNeverTheText() throws {
        let secret = "my bank PIN is 4471 and the door code is"
        let anchor = YapDocumentAnchor(documentID: documentA, contextBeforeInput: secret, traits: plain, at: asked)
        XCTAssertEqual(anchor.contextLength, secret.count)
        XCTAssertNotNil(anchor.contextHash)

        let request = YapKeyboardPendingRequest(trigger: .tap, anchor: anchor)
        let json = try XCTUnwrap(String(data: JSONEncoder().encode(request), encoding: .utf8))
        XCTAssertFalse(json.contains("bank"))
        XCTAssertFalse(json.contains("4471"))
        XCTAssertEqual(try JSONDecoder().decode(YapKeyboardPendingRequest.self, from: Data(json.utf8)), request)

        // Only the last 64 characters count, and the hash is stable from launch to launch.
        let long = String(repeating: "x", count: 200) + secret
        XCTAssertEqual(YapDocumentAnchor(documentID: nil, contextBeforeInput: long).contextLength, 64)
        XCTAssertEqual(YapDocumentAnchor.hash("abc"), "e71fa2190541574b")
        XCTAssertNil(YapDocumentAnchor(documentID: nil, contextBeforeInput: "").contextHash)
    }

    func testPendingRequestSavedByAnOlderBuildStillDecodes() throws {
        let old = #"{"id":"11111111-1111-4111-8111-111111111111","startedAt":1800000000,"trigger":"hold"}"#
        let request = try JSONDecoder().decode(YapKeyboardPendingRequest.self, from: Data(old.utf8))
        XCTAssertEqual(request.trigger, .hold)
        XCTAssertNil(request.anchor)
    }

    // MARK: - Auto-Listen

    func testAutoListenStaysQuietInQwertyAndWhileYapIsAlreadyCapturing() {
        func autoListens(isQwerty: Bool = false, hostIsCapturing: Bool = false) -> Bool {
            YapBridgeLogic.shouldAutoListen(
                hasFullAccess: true,
                autoListenEnabled: true,
                isWarm: true,
                isBusy: false,
                isQwerty: isQwerty,
                hostIsCapturing: hostIsCapturing
            )
        }
        XCTAssertTrue(autoListens())
        XCTAssertFalse(autoListens(isQwerty: true), "someone who switched to the letter keys wants to type")
        XCTAssertFalse(autoListens(hostIsCapturing: true), "a second capture would cut the first one off")
    }

    // MARK: - Diagnostic Log

    func testDiagnosticLogWritesTimestampedStructuredLines() throws {
        let (directory, cleanup) = makeDirectory()
        defer { cleanup() }
        let log = YapDiagnosticLog(directory: directory, now: { Date(timeIntervalSince1970: 1_800_000_000.123) })
        let request = UUID(uuidString: "0F8FAD5B-D9CB-469F-A165-70867728950E")!

        log.log(.keyboard, "wake.requested", ["trigger": "tap", "warm": false, "request": request])
        log.log(.sync, "sync.finished", ["status": 200, "ms": 184, "skipped": nil])

        let batch = log.pendingBatch()
        XCTAssertEqual(batch.lines, [
            "2027-01-15T08:00:00.123Z [keyboard] wake.requested trigger=tap warm=false request=0f8fad5b",
            "2027-01-15T08:00:00.123Z [sync] sync.finished status=200 ms=184"
        ])
        XCTAssertFalse(batch.hasMore)
        XCTAssertEqual(Set(YapLogSubsystem.allCases.map(\.rawValue)), ["app", "keyboard", "island", "sync", "audio"])
        XCTAssertEqual(YapDiagnosticLog.fileName, "yap-ios.log")
    }

    func testDiagnosticLogNeverWritesTranscriptsPasswordsOrTokens() throws {
        let (directory, cleanup) = makeDirectory()
        defer { cleanup() }
        let log = YapDiagnosticLog(directory: directory)

        let spoken = "let's move the launch to Friday and tell nobody"
        let token = "Bearer 4f9a2c7e1b8d4f9a2c7e1b8d4f9a2c7e"
        let bareToken = "4f9a2c7e1b8d4f9a2c7e1b8d4f9a2c7e"
        log.log(.app, "dictation.finished", [
            "text": spoken,
            "auth": token,
            "token": bareToken,
            "password": "hunter2 is my password",
            "error": "The operation couldn’t be completed. (Speech error 203.)",
            "words": 9
        ])
        log.log(.app, spoken, [spoken: 1])

        let contents = try String(contentsOf: log.fileURL, encoding: .utf8)
        for word in ["launch", "Friday", "nobody", "hunter2", "4f9a2c7e", "couldn", "Speech error"] {
            XCTAssertFalse(contents.contains(word), "\(word) leaked into the log")
        }
        XCTAssertTrue(contents.contains("text=<redacted>"))
        XCTAssertTrue(contents.contains("auth=<redacted>"))
        XCTAssertTrue(contents.contains("token=<redacted>"))
        XCTAssertTrue(contents.contains("password=<redacted>"))
        XCTAssertTrue(contents.contains("error=<redacted>"))
        XCTAssertTrue(contents.contains("words=9"))
        // An event name or a key that is really a sentence is not written either.
        XCTAssertTrue(contents.contains("[app] invalid invalid=1"))
    }

    func testDiagnosticLogSanitizeLetsStatesAndCodesThrough() {
        XCTAssertEqual(YapDiagnosticLog.sanitize("listening"), "listening")
        XCTAssertEqual(YapDiagnosticLog.sanitize("http_401"), "http_401")
        XCTAssertEqual(YapDiagnosticLog.sanitize("parakeet_local"), "parakeet_local")
        XCTAssertEqual(YapDiagnosticLog.sanitize("0.1.83"), "0.1.83")
        XCTAssertEqual(YapDiagnosticLog.sanitize(""), "-")
        XCTAssertEqual(YapDiagnosticLog.sanitize("a=b\"c"), "a_b_c")
        XCTAssertEqual(YapDiagnosticLog.sanitize("two words"), YapDiagnosticLog.redacted)
        XCTAssertEqual(YapDiagnosticLog.sanitize("line\nbreak"), YapDiagnosticLog.redacted)
        XCTAssertEqual(YapDiagnosticLog.sanitize("bearer"), YapDiagnosticLog.redacted)
        XCTAssertEqual(YapDiagnosticLog.sanitize(String(repeating: "a", count: 60)), YapDiagnosticLog.redacted)
        XCTAssertEqual(YapDiagnosticLog.sanitize("QWxhZGRpbjpvcGVuIHNlc2FtZQ=="), YapDiagnosticLog.redacted)

        let error = NSError(domain: "com.apple.coreaudio.avfaudio", code: -10851, userInfo: [
            NSLocalizedDescriptionKey: "The operation couldn’t be completed."
        ])
        XCTAssertEqual(YapDiagnosticLog.code(for: error), "com.apple.coreaudio.avfaudio:-10851")
        XCTAssertEqual(YapPeerSyncError.server(status: 503, message: "busy").diagnosticCode, "http_503")
        XCTAssertEqual(YapPeerSyncError.unauthorized.diagnosticCode, "http_401")
        XCTAssertEqual(YapPeerSyncError.timedOut.diagnosticCode, "timeout")
    }

    func testDiagnosticLogCutsAnOverlongLine() {
        // Fourteen values of 39 characters: far more than one line holds.
        let value = String(repeating: "ab.", count: 13)
        let fields: KeyValuePairs<String, Any?> = [
            "a": value, "b": value, "c": value, "d": value, "e": value, "f": value, "g": value,
            "h": value, "i": value, "j": value, "k": value, "l": value, "m": value, "n": value
        ]
        let line = YapDiagnosticLog.formatLine(timestamp: "T", subsystem: .app, event: "long", fields: fields)
        XCTAssertLessThanOrEqual(line.utf8.count, YapDiagnosticLog.maxLineBytes + 3)
        XCTAssertTrue(line.hasSuffix("…"))
        XCTAssertFalse(line.contains("\n"))
    }

    func testDiagnosticLogIsARingBufferThatKeepsTheNewestLines() throws {
        let (directory, cleanup) = makeDirectory()
        defer { cleanup() }
        let maxBytes = 8 * 1024
        let log = YapDiagnosticLog(directory: directory, maxBytes: maxBytes)

        for index in 0..<2_000 {
            log.log(.audio, "engine.tick", ["n": index])
        }

        let total = fileSize(log.fileURL) + fileSize(log.rotatedFileURL)
        XCTAssertLessThanOrEqual(total, maxBytes + YapDiagnosticLog.maxLineBytes, "the log never grows past its limit")
        XCTAssertGreaterThan(fileSize(log.rotatedFileURL), 0, "the full file was moved aside, not thrown away")

        let rotated = try String(contentsOf: log.rotatedFileURL, encoding: .utf8)
        let current = (try? String(contentsOf: log.fileURL, encoding: .utf8)) ?? ""
        let lines = (rotated + current).split(separator: "\n")
        XCTAssertTrue(try XCTUnwrap(lines.last).hasSuffix("n=1999"), "the newest line is kept")
        XCTAssertFalse(lines.contains { $0.hasSuffix(" n=0") }, "the oldest lines are the ones dropped")
        // Whole lines only, and in order.
        let numbers = lines.compactMap { $0.split(separator: "=").last.flatMap { Int($0) } }
        XCTAssertEqual(numbers.count, lines.count)
        XCTAssertEqual(numbers, numbers.sorted())
        XCTAssertEqual(numbers, Array((numbers.first ?? 0)...1999))
        XCTAssertEqual(YapDiagnosticLog.defaultMaxBytes, 512 * 1024)
    }

    func testDiagnosticLogCursorOnlyMovesWhenTheBatchIsMarkedSynced() {
        let (directory, cleanup) = makeDirectory()
        defer { cleanup() }
        let log = YapDiagnosticLog(directory: directory)
        XCTAssertTrue(log.pendingBatch().isEmpty)
        XCTAssertNil(log.syncedCursor)

        log.log(.app, "one")
        log.log(.app, "two")

        let first = log.pendingBatch()
        XCTAssertEqual(first.lines.count, 2)
        // The Mac did not answer 200: nothing is marked, so the same lines are sent again.
        XCTAssertEqual(log.pendingBatch(), first)
        XCTAssertNil(log.syncedCursor)

        log.markSynced(first)
        XCTAssertEqual(log.syncedCursor, first.cursor)
        XCTAssertTrue(log.pendingBatch().isEmpty)

        log.log(.app, "three")
        let second = log.pendingBatch()
        XCTAssertEqual(second.lines.count, 1)
        XCTAssertTrue(second.lines[0].hasSuffix("[app] three"))

        // The cursor is on disk: the next launch carries on from it.
        let relaunched = YapDiagnosticLog(directory: directory)
        XCTAssertEqual(relaunched.pendingBatch().lines, second.lines)
        relaunched.markSynced(second)
        XCTAssertTrue(log.pendingBatch().isEmpty)

        // Marking an empty batch changes nothing.
        log.markSynced(.empty)
        XCTAssertEqual(log.syncedCursor, second.cursor)
    }

    func testDiagnosticLogBatchesAreCappedAtFourHundredLinesAndAHundredKilobytes() {
        let (directory, cleanup) = makeDirectory()
        defer { cleanup() }
        let log = YapDiagnosticLog(directory: directory)
        for index in 0..<1_000 {
            log.log(.sync, "tick", ["n": index])
        }

        var seen: [String] = []
        var batches = 0
        while true {
            let batch = log.pendingBatch()
            guard !batch.isEmpty else { break }
            XCTAssertLessThanOrEqual(batch.lines.count, YapDiagnosticLog.maxBatchLines)
            XCTAssertEqual(batch.hasMore, seen.count + batch.lines.count < 1_000)
            seen.append(contentsOf: batch.lines)
            log.markSynced(batch)
            batches += 1
        }
        XCTAssertEqual(batches, 3, "400 + 400 + 200")
        XCTAssertEqual(seen.count, 1_000)
        XCTAssertTrue(seen[0].hasSuffix("n=0"))
        XCTAssertTrue(seen[999].hasSuffix("n=999"))
        XCTAssertEqual(Set(seen).count, 1_000, "no line is sent twice")
        XCTAssertEqual(YapDiagnosticLog.maxBatchLines, 400)
        XCTAssertEqual(YapDiagnosticLog.maxBatchBytes, 100 * 1024)

        // The byte cap counts too.
        let small = log.pendingBatch(maxLines: 400, maxBytes: 10)
        XCTAssertTrue(small.isEmpty)
        log.log(.sync, "a")
        log.log(.sync, "b")
        let capped = log.pendingBatch(maxLines: 400, maxBytes: 10)
        XCTAssertEqual(capped.lines.count, 1, "at least one line always goes, however small the cap")
        XCTAssertTrue(capped.hasMore)
    }

    func testDiagnosticLogCursorSurvivesRotationWithoutLosingOrRepeatingLines() {
        let (directory, cleanup) = makeDirectory()
        defer { cleanup() }
        // Each file holds about 25 of these lines.
        let log = YapDiagnosticLog(directory: directory, maxBytes: 2 * 1024)

        var seen: [String] = []
        func drain() {
            while true {
                let batch = log.pendingBatch(maxLines: 7)
                guard !batch.isEmpty else { return }
                seen.append(contentsOf: batch.lines)
                log.markSynced(batch)
            }
        }

        // Synced a few lines at a time, with a rotation somewhere in between.
        for index in 0..<40 {
            log.log(.keyboard, "tick", ["n": index])
            if index % 3 == 0 { drain() }
        }
        drain()
        XCTAssertGreaterThan(fileSize(log.rotatedFileURL), 0, "the log rotated during the test")

        let numbers = seen.compactMap { $0.split(separator: "=").last.flatMap { Int($0) } }
        XCTAssertEqual(numbers, Array(0..<40))
        XCTAssertTrue(log.pendingBatch().isEmpty)
    }

    func testDiagnosticLogStartsOverWhenItsCursorPointsAtAFileThatIsGone() {
        let (directory, cleanup) = makeDirectory()
        defer { cleanup() }
        let log = YapDiagnosticLog(directory: directory)
        log.log(.app, "kept")
        log.markSynced(YapDiagnosticLogBatch(
            lines: ["x"],
            cursor: YapDiagnosticLogCursor(fileID: 1, offset: 999_999),
            hasMore: false
        ))
        XCTAssertEqual(log.pendingBatch().lines.count, 1, "an unknown cursor sends what is there, it does not skip it")

        log.removeAll()
        XCTAssertTrue(log.pendingBatch().isEmpty)
        XCTAssertNil(log.syncedCursor)
    }

    func testDiagnosticLogIgnoresALineThatIsStillBeingWritten() throws {
        let (directory, cleanup) = makeDirectory()
        defer { cleanup() }
        let log = YapDiagnosticLog(directory: directory)
        log.log(.app, "whole")
        let handle = try FileHandle(forWritingTo: log.fileURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("2027-01-15T08:00:00.000Z [app] half".utf8))
        try handle.close()

        let batch = log.pendingBatch()
        XCTAssertEqual(batch.lines.count, 1)
        log.markSynced(batch)

        let finish = try FileHandle(forWritingTo: log.fileURL)
        try finish.seekToEnd()
        try finish.write(contentsOf: Data("-written\n".utf8))
        try finish.close()
        XCTAssertEqual(log.pendingBatch().lines, ["2027-01-15T08:00:00.000Z [app] half-written"])
    }

    func testDiagnosticLogsRideInTheSyncPayload() throws {
        let lines = [
            "2027-01-15T08:00:00.123Z [keyboard] wake.requested trigger=tap",
            "2027-01-15T08:00:01.004Z [audio] engine.started ms=212"
        ]
        let payload = YapSyncMerger.makePayload(
            deviceId: "dev-1",
            deviceName: "iPhone",
            since: 12,
            snapshot: YapSyncSnapshot(history: [], vocabulary: [], snippets: [], turns: []),
            diagnosticLogs: lines
        )
        XCTAssertEqual(payload.diagnosticLogs, lines)

        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(payload)) as? [String: Any])
        XCTAssertEqual(object["diagnosticLogs"] as? [String], lines)
        XCTAssertEqual(object["deviceId"] as? String, "dev-1")
        XCTAssertEqual(try JSONDecoder().decode(YapSyncPayload.self, from: JSONEncoder().encode(payload)), payload)

        // With nothing to send the key is left out, as it was before this build.
        let quiet = YapSyncPayload(deviceId: "dev-1", deviceName: "iPhone", since: 0)
        let quietObject = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(quiet)) as? [String: Any])
        XCTAssertNil(quietObject["diagnosticLogs"])
        XCTAssertEqual(
            Set(quietObject.keys),
            ["deviceId", "deviceName", "since", "dictations", "vocabulary", "snippets", "ambientTurns"]
        )
        XCTAssertEqual(try JSONDecoder().decode(YapSyncPayload.self, from: JSONEncoder().encode(quiet)).diagnosticLogs, [])
    }

    func testDiagnosticLogUploadRequestMatchesTheMacsLogsEndpoint() throws {
        let upload = YapDiagnosticLogUpload(deviceId: "dev-1", deviceName: "iPhone", lines: ["a", "b"])
        let request = try YapPeerSyncClient.logsHTTPRequest(token: "tok", upload: upload)
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.path, "/v1/logs")
        XCTAssertEqual(request.headers["Authorization"], "Bearer tok")
        // The Mac reads `lines` here (`PhoneSyncLogsRequest`), not `diagnosticLogs`.
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: request.body) as? [String: Any])
        XCTAssertEqual(object["lines"] as? [String], ["a", "b"])
        XCTAssertNil(object["diagnosticLogs"])
        XCTAssertEqual(object["deviceId"] as? String, "dev-1")
        XCTAssertEqual(object["deviceName"] as? String, "iPhone")

        XCTAssertEqual(
            try JSONDecoder().decode(YapDiagnosticLogUploadResponse.self, from: Data(#"{"written":2}"#.utf8)).written,
            2
        )
        XCTAssertEqual(try JSONDecoder().decode(YapDiagnosticLogUploadResponse.self, from: Data("{}".utf8)).written, 0)
    }

    /// Answers every request with one canned response and remembers what it was asked.
    private final class CannedTransport: YapSyncTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [YapHTTPRequest] = []
        let response: YapHTTPResponse

        init(status: Int, body: String) {
            response = YapHTTPResponse(status: status, headers: [:], body: Data(body.utf8))
        }

        var requests: [YapHTTPRequest] {
            lock.lock()
            defer { lock.unlock() }
            return seen
        }

        func send(_ request: YapHTTPRequest, to endpoint: YapSyncEndpoint, timeout: TimeInterval) async throws -> YapHTTPResponse {
            lock.lock()
            seen.append(request)
            lock.unlock()
            return response
        }
    }

    func testLogCursorOnlyAdvancesWhenTheMacAnswers200() async throws {
        let (directory, cleanup) = makeDirectory()
        defer { cleanup() }
        let log = YapDiagnosticLog(directory: directory)
        log.log(.sync, "one")
        log.log(.sync, "two")
        let endpoint = YapSyncEndpoint(host: "mac.local")

        /// What `YapSyncManager` does with a backlog: send it, and mark it only on success.
        func upload(through transport: CannedTransport) async -> Bool {
            let batch = log.pendingBatch()
            let client = YapPeerSyncClient(transport: transport)
            do {
                try await client.uploadLogs(
                    endpoint,
                    token: "tok",
                    upload: YapDiagnosticLogUpload(deviceId: "dev-1", deviceName: "iPhone", lines: batch.lines)
                )
                log.markSynced(batch)
                return true
            } catch {
                return false
            }
        }

        // An older Mac without the endpoint, a revoked pairing, a server error: nothing is marked.
        for (status, body) in [(404, #"{"error":"Not found"}"#), (401, "{}"), (500, "{}"), (204, "")] {
            let uploaded = await upload(through: CannedTransport(status: status, body: body))
            XCTAssertFalse(uploaded, "\(status)")
            XCTAssertNil(log.syncedCursor, "\(status) must not move the cursor")
            XCTAssertEqual(log.pendingBatch().lines.count, 2)
        }

        let mac = CannedTransport(status: 200, body: #"{"written":2}"#)
        let uploaded = await upload(through: mac)
        XCTAssertTrue(uploaded)
        XCTAssertTrue(log.pendingBatch().isEmpty)
        XCTAssertEqual(mac.requests.first?.path, "/v1/logs")
    }

    func testSyncDiagnosticLogsSettingIsOnByDefaultAndSurvivesOlderSettings() throws {
        XCTAssertTrue(YapSettings().syncDiagnosticLogsToMac)

        let old = #"{"privacyLockEnabled":true,"autoSyncEnabled":false}"#
        let decoded = try JSONDecoder().decode(YapSettings.self, from: Data(old.utf8))
        XCTAssertTrue(decoded.syncDiagnosticLogsToMac)
        XCTAssertTrue(decoded.privacyLockEnabled)

        var settings = YapSettings()
        settings.syncDiagnosticLogsToMac = false
        let roundTripped = try JSONDecoder().decode(YapSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertFalse(roundTripped.syncDiagnosticLogsToMac)
    }

    // MARK: - Privacy Lock

    func testTurningPrivacyLockOnStopsReadAloudAndDropsWhatIsOnItsWay() {
        let on = YapPrivacyLock.effects(wasEnabled: false, isEnabled: true)
        XCTAssertTrue(on.changed)
        XCTAssertTrue(on.stopsReadAloud, "a summary being read out has to stop the moment it is hidden")
        XCTAssertTrue(on.discardsPendingSummaries)
        XCTAssertTrue(on.refreshesLiveActivities)

        let off = YapPrivacyLock.effects(wasEnabled: true, isEnabled: false)
        XCTAssertTrue(off.changed)
        XCTAssertFalse(off.stopsReadAloud)
        XCTAssertTrue(off.discardsPendingSummaries, "the locked placeholder must not outlive the lock")
        XCTAssertTrue(off.refreshesLiveActivities)

        XCTAssertEqual(YapPrivacyLock.effects(wasEnabled: true, isEnabled: true), .none)
        XCTAssertEqual(YapPrivacyLock.effects(wasEnabled: false, isEnabled: false), .none)
        XCTAssertEqual(
            YapPrivacyLock.explanation,
            "Hides transcripts, summaries, photos, and meeting audio in Yap, Yap Keyboard, and Live Activities."
        )
    }

    func testSummaryAskedForBeforeTheLockIsNotShownAfterIt() {
        var tickets = YapSummaryTickets()
        let before = tickets.issue()
        XCTAssertTrue(tickets.isCurrent(before))

        // Privacy Lock is switched on while the on-device model is still writing.
        tickets.invalidate()
        XCTAssertFalse(tickets.isCurrent(before), "the summary that comes back now is dropped")

        let after = tickets.issue()
        XCTAssertTrue(tickets.isCurrent(after))
        // A newer request replaces an older one, too.
        let newer = tickets.issue()
        XCTAssertFalse(tickets.isCurrent(after))
        XCTAssertTrue(tickets.isCurrent(newer))
    }

    func testPrivacyLockRedactsSummariesLinesAndCatchUp() {
        let now = Date()
        let turns = YapSharedStore.makeSampleConversation(now: now)
        let engine = YapQuickRecapEngine()

        let open = engine.summarize(turns: turns, window: .fifteenMinutes, now: now, privacyLockEnabled: false)
        XCTAssertFalse(open.bullets.isEmpty)

        let locked = engine.summarize(turns: turns, window: .fifteenMinutes, now: now, privacyLockEnabled: true)
        XCTAssertTrue(locked.isPrivacyLocked)
        XCTAssertTrue(locked.bullets.isEmpty)
        XCTAssertFalse(locked.isEmpty, "locked is not the same as nothing said")
        for turn in turns {
            XCTAssertFalse(locked.shareableText.contains(turn.text))
            XCTAssertFalse(locked.headline.contains(turn.speaker))
        }

        let snapshot = YapLiveSessionSnapshot(
            mode: .ambient,
            startedAt: now,
            turnCount: turns.count,
            latestSpeaker: "Maya",
            latestText: "Let's lock the scope for Friday.",
            privacyLockEnabled: true
        )
        let line = YapLiveActivityLine(snapshot)
        XCTAssertTrue(line.isRedacted)
        XCTAssertNil(line.speaker)
        XCTAssertEqual(line.snippet, YapLiveActivityLine.privacyLockText)

        let catchUp = YapLiveActivityCatchUp(open, privacyLockEnabled: false).redacted(if: true)
        XCTAssertTrue(catchUp.isRedacted)
        XCTAssertEqual(catchUp.bullets, [YapLiveActivityLine.privacyLockText])
    }

    func testVoiceBridgeLiveActivityIsCleanAndNeverLocked() {
        XCTAssertFalse(YapPrivacyLock.appliesToLiveActivity(.voiceBridge))
        for mode in YapLiveSessionMode.allCases where mode != .voiceBridge {
            XCTAssertTrue(YapPrivacyLock.appliesToLiveActivity(mode), "\(mode)")
        }

        // Even if a locked snapshot is handed over, the activity shows no lock text.
        let snapshot = YapLiveSessionSnapshot(
            mode: .voiceBridge,
            startedAt: Date(),
            isListening: false,
            turnCount: 2,
            privacyLockEnabled: true
        )
        let line = YapLiveActivityLine(snapshot)
        XCTAssertFalse(line.isRedacted)
        XCTAssertEqual(line.displayText(mode: .voiceBridge), "Dictate in any app without opening Yap")
        XCTAssertFalse(line.displayText(mode: .voiceBridge).contains("Privacy"))

        XCTAssertEqual(YapLiveSessionMode.voiceBridge.displayName, "Yap Keyboard")
        XCTAssertEqual(YapLiveActivityAction.buttons(for: .voiceBridge), [.stopSession], "no Catch-Up button")
        XCTAssertEqual(YapLiveActivityAction.buttons(for: .voiceBridge, showingCatchUp: true), [.stopSession])
        XCTAssertEqual(YapLiveActivityAction.stopSession.title(for: .voiceBridge), "Turn Off")
        XCTAssertEqual(YapLiveActivityAction.stopSession.symbolName(for: .voiceBridge), "power")
        // Everywhere else it is still Stop.
        XCTAssertEqual(YapLiveActivityAction.stopSession.title(for: .ambient), "Stop")
        XCTAssertEqual(YapLiveActivityAction.stopSession.symbolName(for: .meeting), "stop.fill")
        XCTAssertEqual(YapLiveActivityAction.catchUp.title(for: .ambient), "Catch-Up")
    }

    // MARK: - Keyboard Setup

    func testKeyboardSetupStateFollowsWhatIOSAndTheKeyboardReport() {
        let seen = YapKeyboardSetupStatus(hasFullAccess: true)
        let seenWithoutAccess = YapKeyboardSetupStatus(hasFullAccess: false)

        XCTAssertEqual(YapKeyboardSetupLogic.state(isEnabledInSettings: nil, status: nil), .notAdded)
        XCTAssertEqual(YapKeyboardSetupLogic.state(isEnabledInSettings: false, status: nil), .notAdded)
        XCTAssertEqual(YapKeyboardSetupLogic.state(isEnabledInSettings: true, status: nil), .needsFullAccess)
        XCTAssertEqual(YapKeyboardSetupLogic.state(isEnabledInSettings: true, status: seenWithoutAccess), .needsFullAccess)
        XCTAssertEqual(YapKeyboardSetupLogic.state(isEnabledInSettings: nil, status: seenWithoutAccess), .needsFullAccess)
        XCTAssertEqual(YapKeyboardSetupLogic.state(isEnabledInSettings: true, status: seen), .ready)
        XCTAssertEqual(YapKeyboardSetupLogic.state(isEnabledInSettings: nil, status: seen), .ready)
        // Set up once, then removed from the keyboard list again.
        XCTAssertEqual(YapKeyboardSetupLogic.state(isEnabledInSettings: false, status: seen), .notAdded)
        XCTAssertTrue(YapKeyboardSetupState.ready.isReady)
        XCTAssertFalse(YapKeyboardSetupState.needsFullAccess.isReady)
    }

    func testStoreRemembersWhenTheKeyboardWasLastSeen() {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        XCTAssertNil(store.loadKeyboardSetupStatus())

        let seenAt = Date(timeIntervalSince1970: 1_800_000_000)
        store.saveKeyboardSetupStatus(YapKeyboardSetupStatus(hasFullAccess: true, lastSeenAt: seenAt))
        let loaded = store.loadKeyboardSetupStatus()
        XCTAssertEqual(loaded?.hasFullAccess, true)
        XCTAssertEqual(loaded?.lastSeenAt, seenAt.timeIntervalSince1970)
    }

    // MARK: - Timeline Deletion

    func testDeletedTurnsAreNotBroughtBackByASync() {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        let kept = YapTranscriptTurn(speaker: "Maya", text: "Keep this one.", timestamp: Date(timeIntervalSince1970: 1_800_000_000))
        let gone = YapTranscriptTurn(speaker: "Alex", text: "Delete this one.", timestamp: Date(timeIntervalSince1970: 1_800_000_060))
        store.saveTurns([kept, gone])

        store.deleteTurn(id: gone.id)
        XCTAssertEqual(store.loadTurns().map(\.id), [kept.id])
        XCTAssertEqual(store.loadSyncState().deletedTurnIds, [gone.id])

        // The Mac still has both.
        let remote = [kept, gone].map(YapSyncAmbientTurn.init)
        let merged = YapSyncMerger.mergeTurns(
            store.loadTurns(),
            remote,
            deleted: Set(store.loadSyncState().deletedTurnIds ?? [])
        )
        XCTAssertEqual(merged.map(\.id), [kept.id])
        // Without the tombstone it would have come back.
        XCTAssertEqual(YapSyncMerger.mergeTurns(store.loadTurns(), remote).count, 2)

        store.clearTurns()
        XCTAssertTrue(store.loadTurns().isEmpty)
        XCTAssertEqual(Set(store.loadSyncState().deletedTurnIds ?? []), [kept.id, gone.id])
    }

    func testSyncStateSavedByAnOlderBuildStillDecodesAndTombstonesAreBounded() throws {
        var state = YapSyncState(deviceId: "dev-1", isPaired: true)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(state)) as? [String: Any])
        object.removeValue(forKey: "deletedTurnIds")
        let old = try JSONDecoder().decode(YapSyncState.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertTrue(old.isPaired, "a pairing must survive the update")
        XCTAssertNil(old.deletedTurnIds)

        let first = UUID()
        state.rememberDeletedTurns([first, first])
        XCTAssertEqual(state.deletedTurnIds, [first])
        state.rememberDeletedTurns((0..<(YapSyncState.deletedTurnLimit + 10)).map { _ in UUID() })
        XCTAssertEqual(state.deletedTurnIds?.count, YapSyncState.deletedTurnLimit)
        XCTAssertFalse(state.deletedTurnIds?.contains(first) ?? true, "the oldest are the ones forgotten")
    }

    func testDeletingABookmarkLeavesTheOthers() {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        let first = YapMomentBookmark(offsetSeconds: 10)
        let second = YapMomentBookmark(offsetSeconds: 20)
        store.appendBookmark(first)
        store.appendBookmark(second)
        store.deleteBookmark(id: first.id)
        XCTAssertEqual(store.loadBookmarks().map(\.id), [second.id])
    }

    // MARK: - Speech Models

    func testActiveTierIsTheChosenOneOnlyOnceItIsInstalled() {
        // Studio was chosen but only Parakeet has finished downloading: still Smart.
        XCTAssertEqual(YapModelTier.active(selected: .studio, installed: .smart), .smart)
        // Nothing downloaded yet: Apple's recognizer, whatever was chosen.
        XCTAssertEqual(YapModelTier.active(selected: .smart, installed: .core), .core)
        // Everything is on disk and a lower tier was chosen: that one runs.
        XCTAssertEqual(YapModelTier.active(selected: .core, installed: .studio), .core)
        XCTAssertEqual(YapModelTier.active(selected: .studio, installed: .studio), .studio)
    }

    func testModelRemovalLabelsNameWhatGoesAndHowMuch() {
        let megabyte = YapByteSize.megabyte
        let installed: [YapModelComponent: Int64] = [
            .parakeet: 493 * megabyte,
            .speakers: 14 * megabyte,
            .voiceActivity: 1 * megabyte
        ]
        XCTAssertEqual(YapModelRemoval.available(installedBytes: installed), [.studioExtras, .parakeet])
        XCTAssertEqual(YapModelRemoval.studioExtras.title(installedBytes: installed), "Remove Studio Extras · 15 MB")
        XCTAssertEqual(YapModelRemoval.parakeet.title(installedBytes: installed), "Remove Parakeet · 493 MB")
        XCTAssertEqual(YapModelRemoval.studioExtras.tierAfterRemoval, .smart)
        XCTAssertEqual(YapModelRemoval.parakeet.tierAfterRemoval, .core)
        XCTAssertEqual(YapModelRemoval.studioExtras.components, [.speakers, .voiceActivity])

        XCTAssertEqual(YapModelRemoval.available(installedBytes: [.parakeet: 493 * megabyte]), [.parakeet])
        XCTAssertEqual(YapModelRemoval.available(installedBytes: [:]), [])
        // The first few kilobytes of a download are not offered as "Remove Parakeet · 0 MB".
        XCTAssertEqual(YapModelRemoval.available(installedBytes: [.parakeet: 40_000]), [])
        // What a cancelled download left behind is.
        XCTAssertEqual(
            YapModelRemoval.parakeet.title(installedBytes: [.parakeet: 212 * megabyte]),
            "Remove Parakeet · 212 MB"
        )
    }

    // MARK: - "Away From This Wi-Fi" Field

    func testExtraHostDraftSavesValidAddressesAndKeepsCustomPorts() {
        let port = YapPeerSyncConstants.defaultPort
        func resolve(_ draft: String, host: String = "", port saved: Int = YapPeerSyncConstants.defaultPort, isFinal: Bool = false) -> YapExtraHostDraft.Resolution {
            YapExtraHostDraft.resolve(draft: draft, savedHost: host, savedPort: saved, isFinal: isFinal)
        }

        XCTAssertEqual(resolve("mac.tailnet.ts.net"), .save(host: "mac.tailnet.ts.net", port: port))
        XCTAssertEqual(resolve("mac.tailnet.ts.net:5000"), .save(host: "mac.tailnet.ts.net", port: 5000))
        XCTAssertEqual(resolve("  http://100.64.0.7:5000/  "), .save(host: "100.64.0.7", port: 5000))

        // The field shows a saved host with its custom port, and saving it again changes nothing.
        XCTAssertEqual(YapExtraHostDraft.display(host: "mac.tailnet.ts.net", port: 5000), "mac.tailnet.ts.net:5000")
        XCTAssertEqual(YapExtraHostDraft.display(host: "mac.tailnet.ts.net", port: port), "mac.tailnet.ts.net")
        XCTAssertEqual(YapExtraHostDraft.display(host: "fe80::1", port: 5000), "[fe80::1]:5000")
        XCTAssertEqual(YapExtraHostDraft.display(host: "", port: 5000), "")
        XCTAssertEqual(resolve("mac.tailnet.ts.net:5000", host: "mac.tailnet.ts.net", port: 5000), .keep)
        // The same host typed without its port keeps the custom port instead of resetting it.
        XCTAssertEqual(resolve("mac.tailnet.ts.net", host: "mac.tailnet.ts.net", port: 5000), .keep)
        // An explicit port always wins, the default one included.
        XCTAssertEqual(
            resolve("mac.tailnet.ts.net:\(port)", host: "mac.tailnet.ts.net", port: 5000),
            .save(host: "mac.tailnet.ts.net", port: port)
        )
        // A different host starts on the default port again.
        XCTAssertEqual(resolve("other.ts.net", host: "mac.tailnet.ts.net", port: 5000), .save(host: "other.ts.net", port: port))
    }

    func testExtraHostDraftNeverClearsOnHalfTypedInput() {
        func resolve(_ draft: String, isFinal: Bool) -> YapExtraHostDraft.Resolution {
            YapExtraHostDraft.resolve(draft: draft, savedHost: "mac.tailnet.ts.net", savedPort: 5000, isFinal: isFinal)
        }
        for draft in ["mac studio", "mac.ts.net:", "mac.ts.net:99999", "mac.ts.net:abc", "[fe80::1"] {
            XCTAssertEqual(resolve(draft, isFinal: false), .keep, draft)
            XCTAssertEqual(resolve(draft, isFinal: true), .keep, draft)
        }
        // Emptied while typing is someone starting over; emptied and left is a decision.
        XCTAssertEqual(resolve("", isFinal: false), .keep)
        XCTAssertEqual(resolve("   ", isFinal: true), .clear)
        XCTAssertEqual(
            YapExtraHostDraft.resolve(draft: "", savedHost: "", savedPort: 48391, isFinal: true),
            .keep,
            "nothing saved, nothing to clear"
        )
    }
}
