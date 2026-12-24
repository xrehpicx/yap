import XCTest
@testable import YapCore

/// The Visual Notes widget and the Compute & Sync widget.
///
/// Both are compiled into the widget extension, where no test target reaches. What they
/// are handed is decided in YapCore and tested here as it is: how the text read in a photo
/// is cut down, what Privacy Lock takes out of a snapshot (every photo and its text, every
/// paired computer's name), and how a warm voice bridge turns idle inside one timeline.
/// What the two files say, import and draw with is read from their source: the words
/// exported with a build may not name a product or feature of the platform's maker
/// (ITMS-90626), and a photo may only ever be read as a small thumbnail.
final class YapWidgetsVisualComputeTests: XCTestCase {
    // MARK: - Helpers

    private let now = Date(timeIntervalSince1970: 1_800_000_000) // Friday 2027-01-15 08:00:00 UTC

    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private func makeStore() -> (store: YapSharedStore, cleanUp: () -> Void) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("YapWidgetsVisualComputeTests-\(UUID().uuidString)", isDirectory: true)
        let suiteName = "com.yap.tests.widgets.trackc.\(UUID().uuidString)"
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

    /// Everything a snapshot holds, written out: what a leak would show up in.
    private func contents<T>(of value: T) -> String {
        var text = ""
        dump(value, to: &text)
        return text
    }

    private func photo(
        secondsAgo: TimeInterval = 30,
        kind: YapVisualMomentKind = .whiteboard,
        text: String? = nil,
        caption: String? = nil,
        synced: Bool = false
    ) -> YapVisualMoment {
        YapVisualMoment(
            capturedAt: now.addingTimeInterval(-secondsAgo),
            kind: kind,
            caption: caption,
            ocrText: text,
            syncedToMacAt: synced ? now : nil,
            calendar: utc
        )
    }

    /// What the widget shows for one photo.
    private func preview(
        text: String? = nil,
        caption: String? = nil,
        showRecognizedText: Bool = true
    ) -> String? {
        YapWidgetSnapshotBuilder.visualNotes(
            moments: [photo(text: text, caption: caption)],
            showRecognizedText: showRecognizedText,
            privacyLockEnabled: false
        ).latest?.ocrPreview
    }

    private func computer(
        _ name: String,
        primary: Bool = false,
        computeEnabled: Bool = true,
        speech: String? = "Parakeet TDT v3",
        polish: String? = "Gemma 4 E2B (MLX)"
    ) -> YapPairedMac {
        YapPairedMac(
            macName: name,
            pairedAt: now.addingTimeInterval(primary ? -2_000 : -1_000),
            lastSyncedAt: now.addingTimeInterval(-240),
            capabilities: YapMacComputeCapabilities(enabled: true, macName: name, asrModel: speech, llmModel: polish),
            isPrimarySync: primary,
            computeEnabled: computeEnabled
        )
    }

    private func compute(
        _ computers: [YapPairedMac],
        mode: YapComputeMode = .automatic,
        bridge: YapBridgeStatus? = nil,
        locked: Bool = false,
        at date: Date? = nil
    ) -> YapComputeWidgetSnapshot {
        YapWidgetSnapshotBuilder.compute(
            computers: computers, lastSyncedAt: now.addingTimeInterval(-240),
            computePreference: YapComputePreference(mode: mode), speechEngine: .parakeetLocal, modelTier: .smart,
            bridgeStatus: bridge, privacyLockEnabled: locked, now: date ?? now
        )
    }

    // MARK: - Visual Notes: What Was Read In A Photo

    func testTheTextOfAPhotoIsCutAtAWordAndNeverRunsPastTheLimit() throws {
        let limit = YapVisualNotesWidgetSnapshot.previewLimit
        XCTAssertEqual(limit, 110)
        XCTAssertEqual(YapVisualNotesWidgetSnapshot.previewLines, 2)

        // One long line: cut between two words, with an ellipsis, inside the limit.
        let long = (1...40).map { "word\($0)" }.joined(separator: " ")
        let cut = try XCTUnwrap(preview(text: long + "\nA second line\nA third line"))
        XCTAssertLessThanOrEqual(cut.count, limit)
        XCTAssertTrue(cut.hasSuffix("…"))
        let kept = String(cut.dropLast())
        XCTAssertTrue(long.hasPrefix(kept))
        XCTAssertEqual(long.dropFirst(kept.count).first, " ")
        XCTAssertFalse(kept.hasSuffix(" "))

        // Exactly the limit is left alone; one more character is not.
        let exact = String(repeating: "a", count: 54) + " " + String(repeating: "b", count: 55)
        XCTAssertEqual(exact.count, limit)
        XCTAssertEqual(preview(text: exact), exact)
        XCTAssertEqual(preview(text: exact + "b"), String(repeating: "a", count: 54) + "…")

        // A word longer than the limit has nowhere to be cut but in the middle.
        let unbroken = try XCTUnwrap(preview(text: String(repeating: "x", count: 400)))
        XCTAssertLessThanOrEqual(unbroken.count, limit)
        XCTAssertEqual(unbroken, String(repeating: "x", count: limit - 3) + "…")

        // The most a photo can hold still comes out as one short line.
        let most = (0..<1_200).map { "line \($0)" }.joined(separator: "\n")
        XCTAssertEqual(preview(text: most), "line 0 · line 1")
    }

    func testTheTextOfAPhotoIsItsFirstTwoLinesThatSaySomething() {
        XCTAssertEqual(preview(text: "Launch plan\nShip Friday\nQA sign-off"), "Launch plan · Ship Friday")
        XCTAssertEqual(preview(text: "Launch plan"), "Launch plan")
        // Bullets and numbering are taken off, and a line said twice is said once.
        XCTAssertEqual(preview(text: "• Agenda\n- agenda\n2) Budget\n3. Hiring"), "Agenda · Budget")
        // A line of marks says nothing, and an empty one is not a line.
        XCTAssertEqual(preview(text: "—\n?\n\n   \nReal line\n→ Next step"), "Real line · Next step")
        // The third line is never shown, however short the first two are.
        XCTAssertEqual(preview(text: "A1\nB2\nSecret third line"), "A1 · B2")
    }

    func testAPhotoWithNothingReadInItShowsWhatWasSaidAboutItOrNothing() throws {
        let limit = YapVisualNotesWidgetSnapshot.previewLimit
        XCTAssertEqual(preview(caption: "Roadmap sketch"), "Roadmap sketch")
        // Blank text, and text that is only marks, is nothing read.
        XCTAssertEqual(preview(text: "  \n\t ", caption: "Roadmap sketch"), "Roadmap sketch")
        XCTAssertEqual(preview(text: "•\n—", caption: "Roadmap sketch"), "Roadmap sketch")
        // What was read comes before what was said.
        XCTAssertEqual(preview(text: "Q3 numbers", caption: "Roadmap sketch"), "Q3 numbers")

        // A long caption is brought onto one line and cut at a word.
        let caption = (1...40).map { "note\($0)" }.joined(separator: "\n")
        let clipped = try XCTUnwrap(preview(caption: caption))
        XCTAssertLessThanOrEqual(clipped.count, limit)
        XCTAssertTrue(clipped.hasSuffix("…"))
        XCTAssertFalse(clipped.contains("\n"))
        XCTAssertTrue(clipped.hasPrefix("note1 note2 note3"))

        XCTAssertNil(preview())
        XCTAssertNil(preview(text: "•\n—"))
        XCTAssertNil(preview(caption: "   "))

        // "Show Recognized Text" off: neither what was read nor what was said.
        XCTAssertNil(preview(text: "Launch plan", caption: "Roadmap sketch", showRecognizedText: false))
        let hidden = YapWidgetSnapshotBuilder.visualNotes(
            moments: [photo(text: "Launch plan", caption: "Roadmap sketch")],
            showRecognizedText: false, privacyLockEnabled: false,
            imageURL: { URL(fileURLWithPath: "/visual-moments/\($0.imageFilename)") }
        )
        XCTAssertFalse(contents(of: hidden).contains("Launch plan"))
        XCTAssertFalse(contents(of: hidden).contains("Roadmap"))
        // The photo itself is still shown.
        XCTAssertNotNil(hidden.latest?.imageURL)
    }

    // MARK: - Visual Notes: Photos

    func testVisualNotesNeverHandsAWidgetMoreThanThreePhotos() throws {
        // Seven photos a minute apart, the newest first.
        let all: [YapVisualMoment] = (0..<7).map { (index: Int) -> YapVisualMoment in
            let kind: YapVisualMomentKind = index.isMultiple(of: 2) ? .whiteboard : .slide
            return photo(secondsAgo: TimeInterval(60 * (index + 1)), kind: kind, text: "Board \(index)")
        }
        var asked: [String] = []
        let snapshot = YapWidgetSnapshotBuilder.visualNotes(
            moments: all.shuffled(), privacyLockEnabled: false,
            imageURL: { asked.append($0.imageFilename); return URL(fileURLWithPath: "/visual-moments/\($0.imageFilename)") }
        )
        XCTAssertEqual(YapVisualNotesWidgetSnapshot.momentLimit, 3)
        XCTAssertEqual(snapshot.moments.map(\.id), all.prefix(3).map(\.id))
        XCTAssertEqual(snapshot.totalCount, 7)
        // Only the photos that are shown have their files asked for.
        XCTAssertEqual(asked, all.prefix(3).map(\.imageFilename))
        XCTAssertEqual(snapshot.moments.compactMap(\.imageURL).count, 3)

        // The most the builder gives is the most one timeline entry may decode.
        let loader = code(try source("YapLiveActivity/Widgets/YapWidgetImageLoader.swift"))
        XCTAssertTrue(loader.contains("static let maxThumbnailsPerEntry = \(YapVisualNotesWidgetSnapshot.momentLimit)"))

        // A photo taken in the future, by a clock that was wrong, is still newest first.
        let ahead = photo(secondsAgo: -600, text: "Ahead")
        let withAhead = YapWidgetSnapshotBuilder.visualNotes(moments: all + [ahead], privacyLockEnabled: false)
        XCTAssertEqual(withAhead.latest?.id, ahead.id)
        XCTAssertEqual(YapWidgetFormat.ago(ahead.capturedAt, now: now), "now")
        XCTAssertEqual(YapWidgetFormat.ago(all[0].capturedAt, now: now), "1m ago")
        XCTAssertEqual(YapWidgetFormat.ago(all[0].capturedAt, now: now.addingTimeInterval(2 * 3_600)), "2h ago")
    }

    func testVisualNotesOpensThePhotoItShowsOrTheCamera() {
        let id = UUID()
        XCTAssertEqual(YapWidgetLink.visualNote(id: id).absoluteString, "yap://ambient?section=visuals&id=\(id.uuidString)")
        XCTAssertEqual(YapWidgetLink.visualNote(id: nil).absoluteString, "yap://ambient?section=visuals")
        XCTAssertEqual(YapWidgetLink.camera.absoluteString, "yap://camera")
        XCTAssertEqual(YapWidgetKind.visuals, "com.yap-dictate.ios.widget.visuals")

        // The filter the widget is set to decides which photo is the newest one.
        let board = photo(secondsAgo: 300, kind: .whiteboard, text: "Board")
        let slide = photo(secondsAgo: 200, kind: .slide, text: "Slide", synced: true)
        let view = photo(secondsAgo: 100, kind: .ambientPhoto, caption: "The view")
        let cover = photo(secondsAgo: 50, kind: .dayCover)
        func latest(_ filter: YapWidgetVisualKindFilter) -> UUID? {
            YapWidgetSnapshotBuilder.visualNotes(moments: [board, slide, view, cover], filter: filter, privacyLockEnabled: false)
                .latest?.id
        }
        XCTAssertEqual(latest(.whiteboardsAndSlides), slide.id)
        XCTAssertEqual(latest(.whiteboards), board.id)
        XCTAssertEqual(latest(.slides), slide.id)
        XCTAssertEqual(latest(.all), cover.id)

        let slides = YapWidgetSnapshotBuilder.visualNotes(moments: [board, slide, view, cover], filter: .slides, privacyLockEnabled: false)
        XCTAssertEqual(slides.totalCount, 1)
        XCTAssertEqual(slides.latest?.isSynced, true)
        XCTAssertEqual(slides.latest?.kind.displayLabel, "Slide")

        // Nothing that passes the filter: the empty state, which offers the camera.
        let none = YapWidgetSnapshotBuilder.visualNotes(moments: [view, cover], filter: .whiteboards, privacyLockEnabled: false)
        XCTAssertTrue(none.isEmpty)
        XCTAssertNil(none.latest)
        XCTAssertEqual(none.totalCount, 0)
    }

    func testPrivacyLockKeepsEveryWhiteboardPhotoAndItsTextOutOfTheWidget() throws {
        let (store, cleanUp) = makeStore()
        defer { cleanUp() }
        let board = photo(secondsAgo: 300, kind: .whiteboard, text: "Secret roadmap\nAcquire Initech")
        let slide = photo(secondsAgo: 200, kind: .slide, caption: "Secret pricing slide")
        let view = photo(secondsAgo: 100, kind: .ambientPhoto, caption: "Secret office view")
        for moment in [board, slide, view] {
            XCTAssertTrue(store.addVisualMoment(moment, jpegData: Data([0xFF, 0xD8, 0xFF, 0xD9])))
        }

        let open = YapWidgetSnapshotBuilder.visualNotes(store: store, filter: .all)
        XCTAssertEqual(open.moments.map(\.id), [view.id, slide.id, board.id])
        XCTAssertEqual(open.moments.map(\.imageURL), [view, slide, board].map { store.visualMomentImageURL(for: $0) })
        XCTAssertEqual(open.moments.last?.ocrPreview, "Secret roadmap · Acquire Initech")
        XCTAssertTrue(contents(of: open).contains("Secret"))

        setPrivacyLock(true, in: store)
        XCTAssertTrue(store.loadPrivacyLockEnabled())
        let lockedEmpty = YapVisualNotesWidgetSnapshot(isPrivacyLocked: true)
        for filter in YapWidgetVisualKindFilter.allCases {
            for showText in [true, false] {
                let locked = YapWidgetSnapshotBuilder.visualNotes(store: store, filter: filter, showRecognizedText: showText)
                // Nothing but the fact that it is locked: no photo, no file, no text, no count.
                XCTAssertEqual(locked, lockedEmpty, "\(filter)")
                XCTAssertNil(locked.latest)
                XCTAssertEqual(locked.totalCount, 0)
                // Locked is not empty: the widget shows a lock, not "Snap a Whiteboard".
                XCTAssertFalse(locked.isEmpty)
                let text = contents(of: locked)
                for leak in ["Secret", "Initech", ".jpg", "visual-moments", board.id.uuidString, slide.id.uuidString] {
                    XCTAssertFalse(text.contains(leak), "\(filter): \(leak)")
                }
                // It is still asked for again, so it changes back by itself once unlocked.
                XCTAssertEqual(
                    locked.refreshPlan(now: now),
                    YapWidgetRefreshPlan(entryDates: [now], reloadAfter: now.addingTimeInterval(2 * 3_600))
                )
            }
        }

        // Handed the photos anyway, the builder does not ask for one file.
        var asked = 0
        let handed = YapWidgetSnapshotBuilder.visualNotes(
            moments: [board, slide, view], filter: .all, privacyLockEnabled: true,
            imageURL: { _ in asked += 1; return URL(fileURLWithPath: "/never") }
        )
        XCTAssertEqual(handed, lockedEmpty)
        XCTAssertEqual(asked, 0)

        // The lock hides the photos. It deletes nothing.
        setPrivacyLock(false, in: store)
        XCTAssertEqual(store.loadVisualMoments().count, 3)
        XCTAssertEqual(YapWidgetSnapshotBuilder.visualNotes(store: store, filter: .all), open)
    }

    // MARK: - Compute & Sync: Privacy Lock

    func testPrivacyLockKeepsEveryPairedComputersNameOutOfTheWidget() {
        let studio = computer("Mayank's Studio", primary: true)
        let laptop = computer("Travel Laptop", polish: "Qwen 3 4B")
        let tower = computer("Office Tower", computeEnabled: false, speech: "Whisper Large v3", polish: nil)
        let all = [studio, laptop, tower]
        let secrets = ["Mayank", "Studio", "Laptop", "Tower", "Office", "Parakeet", "Gemma", "Qwen", "Whisper"]
        let lockedNames: Set<String> = ["Paired computer", "Computer 1", "Computer 2"]
        let lockedRoutes: Set<String> = ["Auto", "On-Device", "Automatic", "This Device Only", "Paired computer"]

        for count in 1...3 {
            let computers = Array(all.prefix(count))
            let modes: [YapComputeMode] = [.automatic, .thisDeviceOnly] + computers.map { .specificMac($0.id) }
            for mode in modes {
                let open = compute(computers, mode: mode)
                XCTAssertEqual(open.primaryComputerName, "Mayank's Studio")

                let locked = compute(computers, mode: mode, locked: true)
                let label = "\(count) paired, \(mode)"
                XCTAssertTrue(locked.isPrivacyLocked, label)
                let text = contents(of: locked)
                for secret in secrets {
                    XCTAssertFalse(text.contains(secret), "\(label): \(secret)")
                }
                XCTAssertEqual(locked.primaryComputerName, count == 1 ? "Paired computer" : "\(count) computers", label)
                XCTAssertLessThanOrEqual(locked.computers.count, YapComputeWidgetSnapshot.computerLimit, label)
                XCTAssertTrue(Set(locked.computers.map(\.name)).isSubset(of: lockedNames), label)
                XCTAssertEqual(Set(locked.computers.map(\.modelSummary)), ["Protected"], label)
                XCTAssertTrue(lockedRoutes.contains(locked.routeLabel), "\(label): \(locked.routeLabel)")
                XCTAssertTrue(lockedRoutes.contains(locked.routeTitle), "\(label): \(locked.routeTitle)")
                XCTAssertEqual(locked.activeModelSummary, locked.usesComputer ? "Protected" : "Local engine", label)

                // What is not a name stays as it was: the widget is still of use.
                XCTAssertEqual(locked.pairedCount, open.pairedCount, label)
                XCTAssertEqual(locked.computeMode, open.computeMode, label)
                XCTAssertEqual(locked.usesComputer, open.usesComputer, label)
                XCTAssertEqual(locked.lastSyncedAt, open.lastSyncedAt, label)
                XCTAssertEqual(locked.computers.map(\.isPrimary), open.computers.map(\.isPrimary), label)
                XCTAssertTrue(locked.canToggleComputeRoute, label)
            }
        }

        // A Linux server is listed, and has no badge: nothing is synced with it.
        let rig = YapPairedMac(macName: "Rig", token: "s", lastHost: "10.0.0.9", kind: .linuxServer)
        XCTAssertEqual(compute([rig]).computers.map(\.isPrimary), [false])
        XCTAssertEqual(compute([rig, studio]).computers.map(\.isPrimary), [true, false])

        // With nothing paired there is no name to hide, and this device's model is hidden.
        let alone = compute([], locked: true)
        XCTAssertNil(alone.primaryComputerName)
        XCTAssertEqual(alone.computers, [])
        XCTAssertEqual(alone.routeLabel, "On-Device")
        XCTAssertEqual(alone.activeModelSummary, "Local engine")
        XCTAssertFalse(alone.canToggleComputeRoute)

        // A computer that never gave a name is "Paired computer", locked or not.
        XCTAssertEqual(compute([computer("   ", primary: true)]).primaryComputerName, "Paired computer")
    }

    func testTheRouteCanStillBeSwitchedWithPrivacyLockOnAndStillNamesNoComputer() {
        let (store, cleanUp) = makeStore()
        defer { cleanUp() }
        var sync = store.loadSyncState()
        sync.upsertPairedMac(computer("Mayank's Studio"), makePrimary: true, now: now)
        sync.upsertPairedMac(computer("Travel Laptop"), makePrimary: false, now: now)
        store.saveSyncState(sync)
        setPrivacyLock(true, in: store)

        let automatic = YapWidgetSnapshotBuilder.compute(store: store, now: now)
        XCTAssertTrue(automatic.isPrivacyLocked)
        XCTAssertTrue(automatic.canToggleComputeRoute)
        XCTAssertEqual(automatic.routeLabel, "Auto")
        XCTAssertFalse(automatic.usesComputer, "nothing is sent out while the lock is strict")
        XCTAssertEqual(automatic.activeModelSummary, "Local engine")
        XCTAssertEqual(automatic.primaryComputerName, "2 computers")
        XCTAssertEqual(automatic.computers.map(\.name), ["Computer 1", "Computer 2"])

        // What the button on the widget does.
        XCTAssertEqual(store.toggleWidgetComputeRoute(), .thisDeviceOnly)
        let onDevice = YapWidgetSnapshotBuilder.compute(store: store, now: now)
        XCTAssertFalse(onDevice.usesComputer)
        XCTAssertEqual(onDevice.routeLabel, "On-Device")
        XCTAssertEqual(onDevice.routeTitle, "This Device Only")
        XCTAssertEqual(onDevice.activeModelSummary, "Local engine")
        XCTAssertTrue(onDevice.canToggleComputeRoute)

        XCTAssertEqual(store.toggleWidgetComputeRoute(), .automatic)
        XCTAssertEqual(YapWidgetSnapshotBuilder.compute(store: store, now: now), automatic)

        var settings = store.loadSettings()
        settings.lockAllowsPairedMacs = true
        XCTAssertTrue(store.saveSettings(settings))
        let allowed = YapWidgetSnapshotBuilder.compute(store: store, now: now)
        XCTAssertTrue(allowed.usesComputer)
        XCTAssertEqual(allowed.activeModelSummary, "Protected")

        for snapshot in [automatic, onDevice, allowed] {
            let text = contents(of: snapshot)
            for secret in ["Mayank", "Studio", "Laptop", "Parakeet", "Gemma"] {
                XCTAssertFalse(text.contains(secret), secret)
            }
        }
    }

    // MARK: - Compute & Sync: The Voice Bridge

    func testTheVoiceBridgeGoesFromWarmToIdleInsideOneTimeline() {
        let (store, cleanUp) = makeStore()
        defer { cleanUp() }
        let warmUntil = now.addingTimeInterval(90)
        store.writeBridgeHeartbeat(now: now, warmUntil: warmUntil)

        // What the widget's timeline provider does: one snapshot for each time in the plan.
        let first = YapWidgetSnapshotBuilder.compute(store: store, now: now)
        XCTAssertTrue(first.isBridgeWarm)
        XCTAssertEqual(first.bridgeWarmUntil, warmUntil)
        let plan = first.refreshPlan(now: now)
        XCTAssertEqual(plan, YapWidgetRefreshPlan(entryDates: [now, warmUntil], reloadAfter: warmUntil))

        let entries = plan.entryDates.map { YapWidgetSnapshotBuilder.compute(store: store, now: $0) }
        XCTAssertEqual(entries.first, first)
        // The second entry, for the moment the bridge cools, is idle without Yap running.
        XCTAssertEqual(entries.map(\.isBridgeWarm), [true, false])
        XCTAssertEqual(entries.map(\.bridgeWarmUntil), [warmUntil, nil])
        // Nothing else about it changed in between.
        var cooled = first
        cooled.isBridgeWarm = false
        cooled.bridgeWarmUntil = nil
        XCTAssertEqual(entries.last, cooled)
        // Once idle, it is asked for again in half an hour like any idle widget.
        XCTAssertEqual(
            cooled.refreshPlan(now: warmUntil),
            YapWidgetRefreshPlan(entryDates: [warmUntil], reloadAfter: warmUntil.addingTimeInterval(30 * 60))
        )

        // One second before it cools it is still warm.
        let almost = YapWidgetSnapshotBuilder.compute(
            computers: [], computePreference: YapComputePreference(), speechEngine: .parakeetLocal, modelTier: .smart,
            bridgeStatus: YapBridgeStatus(heartbeatAt: warmUntil.addingTimeInterval(-1), warmUntil: warmUntil),
            privacyLockEnabled: false, now: warmUntil.addingTimeInterval(-1)
        )
        XCTAssertTrue(almost.isBridgeWarm)
        XCTAssertEqual(
            almost.refreshPlan(now: warmUntil.addingTimeInterval(-1)).entryDates,
            [warmUntil.addingTimeInterval(-1), warmUntil]
        )
    }

    func testABridgeThatStoppedAnsweringIsIdleAndPlansOneEntry() {
        let warmUntil = now.addingTimeInterval(90)
        let idlePlan = YapWidgetRefreshPlan(entryDates: [now], reloadAfter: now.addingTimeInterval(30 * 60))
        XCTAssertEqual(YapComputeWidgetSnapshot.idleRefresh, 30 * 60)

        // Never started.
        XCTAssertFalse(compute([]).isBridgeWarm)
        XCTAssertEqual(compute([]).refreshPlan(now: now), idlePlan)
        // Its last sign of life is too old to trust, though its time is not up.
        let stale = compute([], bridge: YapBridgeStatus(
            heartbeatAt: now.addingTimeInterval(-YapBridgeTiming.heartbeatFreshness - 1), warmUntil: warmUntil
        ))
        XCTAssertFalse(stale.isBridgeWarm)
        XCTAssertNil(stale.bridgeWarmUntil)
        XCTAssertEqual(stale.refreshPlan(now: now), idlePlan)
        // Its time is up.
        let over = compute([], bridge: YapBridgeStatus(heartbeatAt: now, warmUntil: now))
        XCTAssertFalse(over.isBridgeWarm)
        XCTAssertEqual(over.refreshPlan(now: now), idlePlan)
        // A sign of life from the future is a clock that changed.
        let future = compute([], bridge: YapBridgeStatus(heartbeatAt: now.addingTimeInterval(30), warmUntil: warmUntil))
        XCTAssertFalse(future.isBridgeWarm)

        // A snapshot that says "warm" with a time already gone plans no second entry.
        let late = YapComputeWidgetSnapshot(isBridgeWarm: true, bridgeWarmUntil: now.addingTimeInterval(-1))
        XCTAssertEqual(late.refreshPlan(now: now), idlePlan)
        XCTAssertEqual(YapComputeWidgetSnapshot(isBridgeWarm: true).refreshPlan(now: now), idlePlan)

        // Warm or idle has nothing to do with what is paired, or with Privacy Lock.
        let warm = YapBridgeStatus(heartbeatAt: now, warmUntil: warmUntil)
        let paired = compute([computer("Mayank's Studio", primary: true)], bridge: warm, locked: true)
        XCTAssertTrue(paired.isBridgeWarm)
        XCTAssertEqual(paired.bridgeWarmUntil, warmUntil)
        XCTAssertEqual(paired.refreshPlan(now: now).entryDates, [now, warmUntil])
        XCTAssertFalse(compute([computer("Mayank's Studio", primary: true)], bridge: warm, locked: true, at: warmUntil).isBridgeWarm)
    }

    func testTheStatusDotIsLiveForAQuarterOfAnHourAfterASync() {
        let snapshot = compute([computer("Mayank's Studio", primary: true)])
        let synced = now.addingTimeInterval(-240)
        XCTAssertEqual(snapshot.lastSyncedAt, synced)
        XCTAssertEqual(YapComputeWidgetSnapshot.recentSync, 15 * 60)
        XCTAssertTrue(snapshot.isRecentlySynced(now: now))
        XCTAssertTrue(snapshot.isRecentlySynced(now: synced.addingTimeInterval(15 * 60 - 1)))
        XCTAssertFalse(snapshot.isRecentlySynced(now: synced.addingTimeInterval(15 * 60)))
        // What the widget writes next to it.
        XCTAssertEqual(YapWidgetFormat.ago(synced, now: now), "4m ago")
        XCTAssertEqual(YapWidgetFormat.ago(synced, now: synced.addingTimeInterval(20)), "now")

        // Nothing paired: nothing has synced, whatever was written down before.
        let alone = compute([])
        XCTAssertNil(alone.lastSyncedAt)
        XCTAssertFalse(alone.isRecentlySynced(now: now))

        XCTAssertEqual(YapWidgetLink.compute.absoluteString, "yap://compute")
        XCTAssertEqual(YapWidgetLink.keyboard.absoluteString, "yap://keyboard")
        XCTAssertEqual(YapWidgetKind.compute, "com.yap-dictate.ios.widget.compute")
    }

    // MARK: - What The Two Files Say, Import And Draw With

    private static let visualNotesFile = "YapVisualNotesWidget.swift"
    private static let computeFile = "YapComputeStatusWidget.swift"
    private static let files = [visualNotesFile, computeFile]

    /// ios/YapCore/Tests/YapCoreTests/<this file> → ios
    private var ios: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private func source(_ path: String) throws -> String {
        try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)
    }

    private func widget(_ name: String) throws -> String {
        try source("YapLiveActivity/Widgets/\(name)")
    }

    /// The source without its comments: they explain, and are not exported with a build.
    private func code(_ source: String) -> String {
        source.components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }

    /// From `opening` to the brace that closes it.
    private func block(in code: String, from opening: String, file: StaticString = #filePath, line: UInt = #line) -> String {
        guard let start = code.range(of: opening) else {
            XCTFail("\(opening) is missing", file: file, line: line)
            return ""
        }
        var depth = 1
        var index = start.upperBound
        while index < code.endIndex {
            if code[index] == "{" { depth += 1 }
            if code[index] == "}" { depth -= 1 }
            if depth == 0 { return String(code[start.lowerBound...index]) }
            index = code.index(after: index)
        }
        XCTFail("\(opening) is never closed", file: file, line: line)
        return ""
    }

    private func count(of needle: String, in text: String) -> Int {
        text.components(separatedBy: needle).count - 1
    }

    /// What is between double quotes: titles, descriptions, labels, symbol names.
    private func stringLiterals(in code: String) -> [String] {
        let regex = try! NSRegularExpression(pattern: #""((?:[^"\\\n]|\\.)*)""#)
        let range = NSRange(code.startIndex..., in: code)
        return regex.matches(in: code, range: range).compactMap { match in
            Range(match.range(at: 1), in: code).map { String(code[$0]) }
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

    func testNoPlatformTrademarksInTheVisualNotesAndComputeWidgets() throws {
        XCTAssertEqual(Self.forbiddenWords.count, 23)
        // The check itself: the two words that got through once, and what is not a name.
        XCTAssertEqual(forbiddenWords(in: "Bridge Standby"), ["StandBy"])
        XCTAssertEqual(forbiddenWords(in: "checkmark.icloud"), ["iCloud"])
        XCTAssertEqual(forbiddenWords(in: "Paired Computer & Route · This Device · Bridge Idle · checkmark.circle"), [])

        for name in Self.files {
            let whole = try widget(name)
            let literals = stringLiterals(in: code(whole))
            XCTAssertGreaterThan(literals.count, 20, name)
            for literal in literals {
                XCTAssertEqual(forbiddenWords(in: literal), [], "\(name): \"\(literal)\"")
            }
            // Stricter than the words in quotes: no name of a type, a case or a parameter
            // either, since those are exported with an intent as well.
            for line in code(whole).components(separatedBy: .newlines) {
                XCTAssertEqual(forbiddenWords(in: line), [], "\(name): \(line)")
            }
        }

        // The words the two widgets take from YapCore instead of writing themselves.
        let shared = [
            YapWidgetPrivacy.lockedTitle, YapWidgetPrivacy.computerLabel, YapWidgetPrivacy.protectedModels,
            YapWidgetPrivacy.localEngine, YapWidgetPrivacy.computersLabel(count: 2), YapWidgetPrivacy.computersLabel(count: 1),
            YapComputeWidgetSnapshot.automaticLabel, YapComputeWidgetSnapshot.onDeviceLabel,
            YapComputeWidgetSnapshot.automaticTitle, YapComputeWidgetSnapshot.onDeviceTitle,
            YapModelTier.smart.displayName, YapWidgetFormat.ago(now.addingTimeInterval(-720), now: now),
            YapWidgetFormat.count(3, "note"),
        ] + YapVisualMomentKind.allCases.flatMap { [$0.displayLabel, $0.symbolName] }
            + YapModelTier.allCases.map(\.displayName)
        for text in shared {
            XCTAssertEqual(forbiddenWords(in: text), [], text)
        }
        // With Privacy Lock on, a snapshot's own words are generic too.
        let locked = compute(
            [computer("Mayank's Studio", primary: true), computer("Travel Laptop")], mode: .automatic, locked: true
        )
        XCTAssertEqual(forbiddenWords(in: contents(of: locked.computers.map(\.name) + [locked.routeLabel, locked.routeTitle])), [])
    }

    func testTheTwoWidgetsImportNothingHeavyAndNeedNothingNewerThanTheyDeclare() throws {
        let allowed: Set<String> = ["AppIntents", "SwiftUI", "WidgetKit", "YapCore"]
        for name in Self.files {
            let whole = try widget(name)
            let imported = Set(whole.components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { $0.hasPrefix("import ") || $0.hasPrefix("@preconcurrency import ") || $0.hasPrefix("@testable import ") }
                .compactMap { $0.components(separatedBy: " ").last })
            XCTAssertEqual(imported, allowed, name)

            // Everything in them is there from the oldest system Yap runs on, so they read
            // the same against either SDK: what is newer is behind the shared views' checks.
            let file = code(whole)
            for newer in ["#available", "@available", "#if ", "widgetAccentedRenderingMode", "MeshGradient(", "ControlWidget"] {
                XCTAssertFalse(file.contains(newer), "\(name): \(newer)")
            }
            // They add a widget each and nothing else: no bundle, no intent that does work.
            for other in ["@main", "WidgetBundle", "StaticConfiguration(", ": AppIntent {", "UIPasteboard"] {
                XCTAssertFalse(file.contains(other), "\(name): \(other)")
            }
            XCTAssertEqual(count(of: "AppIntentConfiguration(", in: file), 1, name)
            XCTAssertEqual(count(of: ": WidgetConfigurationIntent {", in: file), 1, name)
            XCTAssertEqual(count(of: ": AppIntentTimelineProvider {", in: file), 1, name)
            XCTAssertEqual(count(of: ": Widget {", in: file), 1, name)
            // What is said in place of what Privacy Lock hides comes from YapCore.
            XCTAssertFalse(file.contains("\"Locked in Yap\""), name)
            XCTAssertFalse(file.contains("loadSettings"), name)
        }
    }

    func testVisualNotesIsConfiguredAsItsSpecSays() throws {
        let file = code(try widget(Self.visualNotesFile))
        let widget = block(in: file, from: "struct YapVisualNotesWidget: Widget {")
        XCTAssertTrue(widget.contains("static let kind = YapWidgetKind.visuals"))
        XCTAssertTrue(widget.contains("intent: YapVisualNotesConfigIntent.self,"))
        XCTAssertTrue(widget.contains("provider: YapVisualNotesProvider()"))
        XCTAssertTrue(widget.contains(".configurationDisplayName(\"Visual Notes\")"))
        XCTAssertTrue(widget.contains(
            ".description(\"Preview recent whiteboard and slide captures with recognized text, or snap a new note.\")"
        ))
        XCTAssertTrue(widget.contains(
            ".supportedFamilies([.accessoryCircular, .accessoryRectangular, .systemSmall, .systemMedium, .systemLarge])"
        ))
        // The small one is a photo from edge to edge; the rest put their margins back.
        XCTAssertTrue(widget.contains(".contentMarginsDisabled()"))
        XCTAssertTrue(file.contains("@Environment(\\.widgetContentMargins) private var margins"))
        XCTAssertGreaterThanOrEqual(count(of: ".padding(margins)", in: file), 5)

        let intent = block(in: file, from: "struct YapVisualNotesConfigIntent: WidgetConfigurationIntent {")
        XCTAssertTrue(intent.contains("static let title: LocalizedStringResource = \"Configure Visual Notes\""))
        XCTAssertTrue(intent.contains(
            "\"Choose which kinds of visual notes to display and whether extracted text is shown.\""
        ))
        XCTAssertTrue(intent.contains("@Parameter(title: \"Filter\", default: .whiteboardsAndSlides)\n    var kindFilter: YapVisualKindFilterOption"))
        XCTAssertTrue(intent.contains("@Parameter(title: \"Show Recognized Text\", default: true)\n    var showRecognizedText: Bool"))

        let option = block(in: file, from: "enum YapVisualKindFilterOption: String, AppEnum {")
        XCTAssertTrue(option.contains("static let typeDisplayRepresentation: TypeDisplayRepresentation = \"Filter\""))
        for title in [
            ".whiteboardsAndSlides: \"Whiteboards & Slides\",", ".all: \"All Visual Notes\",",
            ".whiteboards: \"Whiteboards Only\",", ".slides: \"Slides Only\",",
        ] {
            XCTAssertTrue(option.contains(title), title)
        }
        // Each choice is the choice of the same name in YapCore, and there is no other.
        for filter in YapWidgetVisualKindFilter.allCases {
            XCTAssertTrue(option.contains("case .\(filter.rawValue): return .\(filter.rawValue)"), filter.rawValue)
            XCTAssertTrue(option.contains("    case \(filter.rawValue)\n"), filter.rawValue)
        }
        XCTAssertEqual(count(of: ": return .", in: option), YapWidgetVisualKindFilter.allCases.count)

        // The snapshot comes from the builder, which is where Privacy Lock is applied; the
        // widget never reads a photo's record or its file itself.
        let provider = block(in: file, from: "struct YapVisualNotesProvider: AppIntentTimelineProvider {")
        XCTAssertTrue(provider.contains("YapWidgetSnapshotBuilder.visualNotes(\n            store: .shared,"))
        XCTAssertTrue(provider.contains("filter: configuration.kindFilter.filter,"))
        XCTAssertTrue(provider.contains("showRecognizedText: configuration.showRecognizedText"))
        XCTAssertTrue(provider.contains("let plan = first.snapshot.refreshPlan(now: now)"))
        XCTAssertTrue(provider.contains("policy: plan.reloadAfter.map { TimelineReloadPolicy.after($0) } ?? .never"))
        for direct in ["loadVisualMoments", "visualMomentImageURL", "visualMomentsDirectory", "FileManager", "imageFilename"] {
            XCTAssertFalse(file.contains(direct), direct)
        }

        // Where a tap goes.
        let destination = block(in: file, from: "private var destination: URL {")
        XCTAssertTrue(destination.contains("if family == .accessoryCircular { return YapWidgetLink.camera }"))
        XCTAssertTrue(destination.contains("if let latest = snapshot.latest { return YapWidgetLink.visualNote(id: latest.id) }"))
        XCTAssertTrue(destination.hasSuffix("return YapWidgetLink.camera\n    }"))
        XCTAssertTrue(file.contains("Link(destination: YapWidgetLink.visualNote(id: earlierRow.id)) {"))
        XCTAssertFalse(file.contains("URL(string:"))
    }

    func testVisualNotesReadsAPhotoOnlyAsAThumbnailAndAtMostThreeOfThem() throws {
        let file = code(try widget(Self.visualNotesFile))
        // One place draws a photo, through the shared view that reads a thumbnail.
        XCTAssertEqual(count(of: "YapWidgetArtworkView(", in: file), 1)
        let photo = block(in: file, from: "private struct YapVisualNotePhoto: View {")
        XCTAssertTrue(photo.contains("YapWidgetArtworkView("))
        XCTAssertTrue(photo.contains("maxPixelSize: maxPixelSize,"))
        // Hidden where the system hides private content, and then not even opened.
        XCTAssertTrue(photo.contains(".privacySensitive()"))
        XCTAssertTrue(photo.contains("fileURL: redactionReasons.isEmpty ? row.imageURL : nil,"))
        XCTAssertEqual(count(of: "imageURL", in: file), 1)
        for whole in [
            "UIImage", "Image(uiImage", "CGImageSource", "Data(contentsOf", "YapWidgetImageLoader.thumbnail",
            "YapWidgetImageLoader.cgThumbnail", "AsyncImage",
        ] {
            XCTAssertFalse(file.contains(whole), whole)
        }

        // The photos an entry draws are cut to what one entry may decode, and nothing
        // reaches into the snapshot's photos past that.
        XCTAssertTrue(file.contains("Array(snapshot.moments.prefix(YapWidgetImageLoader.maxThumbnailsPerEntry))"))
        XCTAssertEqual(count(of: "snapshot.moments", in: file), 1)
        // One in the small and the medium size; the newest and two before it in the large.
        XCTAssertEqual(count(of: "YapVisualNotePhoto(row:", in: file), 5)
        XCTAssertTrue(file.contains("ForEach(earlier.prefix(2)) { earlierRow in"))
        XCTAssertTrue(file.contains("large(latest, earlier: Array(rows.dropFirst()))"))

        // Every size asked for is one the loader allows.
        let regex = try NSRegularExpression(pattern: #"YapVisualNotePhoto\(row: \w+, maxPixelSize: ([\w.]+)\)"#)
        let sizes = regex.matches(in: file, range: NSRange(file.startIndex..., in: file)).compactMap { match in
            Range(match.range(at: 1), in: file).map { String(file[$0]) }
        }
        XCTAssertEqual(sizes.sorted(), [
            "200", "300", "YapWidgetImageLoader.grid", "YapWidgetImageLoader.grid", "YapWidgetImageLoader.grid",
        ])
        for size in sizes.compactMap(Int.init) {
            XCTAssertLessThanOrEqual(size, 360)
        }

        // What was read in a photo is drawn nowhere without being marked private.
        let texts = file.components(separatedBy: "Text(text)").dropFirst()
        XCTAssertEqual(texts.count, 4)
        for text in texts {
            XCTAssertTrue(text.prefix(260).contains(".privacySensitive()"), String(text.prefix(120)))
        }
        // The one place that draws it another way: one line that is the text or the time,
        // and private when it is the text.
        XCTAssertTrue(file.contains(
            "Text(row.ocrPreview ?? ago(row))\n                    .font(.caption2)\n                    .foregroundStyle(.secondary)\n                    .lineLimit(1)\n                    .privacySensitive(row.ocrPreview != nil)"
        ))
        XCTAssertEqual(count(of: "if let text = ", in: file), 4)
        XCTAssertEqual(count(of: "ocrPreview", in: file), 6)
    }

    func testVisualNotesShowsALockAndTheCameraButtonWithPrivacyLockOn() throws {
        let file = code(try widget(Self.visualNotesFile))
        // Locked is asked before anything is drawn from a photo.
        let content = block(in: file, from: "private var content: some View {")
        let lockCheck = try XCTUnwrap(content.range(of: "if snapshot.isPrivacyLocked {"))
        let firstPhoto = try XCTUnwrap(content.range(of: "} else if let latest = rows.first {"))
        XCTAssertLessThan(lockCheck.lowerBound, firstPhoto.lowerBound)

        let locked = block(in: file, from: "private var locked: some View {")
        XCTAssertTrue(locked.contains("YapWidgetLockedView("))
        XCTAssertTrue(locked.contains("YapVisualNotesSnapButton(style: .capsule)"))
        for drawn in ["YapVisualNotePhoto", "ocrPreview", "rows", "latest", "totalCount"] {
            XCTAssertFalse(locked.contains(drawn), drawn)
        }
        let rectangular = block(in: file, from: "private var rectangular: some View {")
        XCTAssertTrue(rectangular.hasPrefix(
            "private var rectangular: some View {\n        if snapshot.isPrivacyLocked {\n            YapWidgetLockedView(detail: \"Tap to snap a note\")"
        ))
        // The round one is a camera button whatever is in Yap.
        let circular = block(in: file, from: "private var circular: some View {")
        XCTAssertTrue(circular.contains("AccessoryWidgetBackground()"))
        XCTAssertTrue(circular.contains("Image(systemName: YapVisualNotesSnapButton.symbol)"))
        XCTAssertFalse(circular.contains("snapshot"))

        // One button, the intent that opens Yap's camera, which carries nothing private.
        XCTAssertEqual(count(of: "Button(intent: YapCaptureVisualNoteIntent()) {", in: file), 1)
        XCTAssertEqual(count(of: "Button(intent:", in: file), 1)
        for other in ["Button(action:", "Button {", "Toggle("] {
            XCTAssertFalse(file.contains(other), other)
        }
        let button = block(in: file, from: "private struct YapVisualNotesSnapButton: View {")
        XCTAssertTrue(button.contains("static let symbol = \"camera.viewfinder\""))
        XCTAssertTrue(button.contains("static let title = \"Snap Note\""))

        // The empty state says how to fill it, and offers the same button.
        let empty = block(in: file, from: "private var empty: some View {")
        XCTAssertTrue(empty.contains("title: \"Snap a Whiteboard\","))
        XCTAssertTrue(empty.contains("detail: \"Capture slides & boards for Quick Catch-Up.\""))
        XCTAssertTrue(empty.contains("YapVisualNotesSnapButton(style: .capsule)"))

        // Light, dark, tinted and clear: the card background, and the photo's own in the
        // small size, where the words go under the photo when there is one color to draw in.
        XCTAssertTrue(file.contains(".yapWidgetArtBackground()"))
        XCTAssertGreaterThanOrEqual(count(of: ".yapWidgetCardBackground()", in: file), 5)
        let small = block(in: file, from: "private func small(_ row: YapWidgetVisualRow) -> some View {")
        XCTAssertTrue(small.contains("if renderingMode == .fullColor {"))
        let scrim = try XCTUnwrap(small.range(of: "YapWidgetScrim()"))
        let tinted = try XCTUnwrap(small.range(of: "} else {"))
        XCTAssertLessThan(scrim.lowerBound, tinted.lowerBound)
        XCTAssertEqual(count(of: "YapWidgetScrim()", in: file), 1)
        XCTAssertTrue(file.contains("\"checkmark.circle\""))
    }

    func testComputeAndSyncIsConfiguredAsItsSpecSays() throws {
        let file = code(try widget(Self.computeFile))
        let widget = block(in: file, from: "struct YapComputeStatusWidget: Widget {")
        XCTAssertTrue(widget.contains("static let kind = YapWidgetKind.compute"))
        XCTAssertTrue(widget.contains("intent: YapComputeConfigIntent.self,"))
        XCTAssertTrue(widget.contains("provider: YapComputeStatusProvider()"))
        XCTAssertTrue(widget.contains(".configurationDisplayName(\"Compute & Sync\")"))
        XCTAssertTrue(widget.contains(
            ".description(\"Monitor paired computers, voice processing route, sync status, and keyboard bridge readiness.\")"
        ))
        XCTAssertTrue(widget.contains(
            ".supportedFamilies([.accessoryInline, .accessoryCircular, .accessoryRectangular, .systemSmall, .systemMedium])"
        ))

        let intent = block(in: file, from: "struct YapComputeConfigIntent: WidgetConfigurationIntent {")
        XCTAssertTrue(intent.contains("static let title: LocalizedStringResource = \"Configure Compute & Sync\""))
        XCTAssertTrue(intent.contains("IntentDescription(\"Choose which connection and engine details appear.\")"))
        XCTAssertTrue(intent.contains("@Parameter(title: \"Focus\", default: .overview)\n    var focus: YapComputeWidgetFocusOption"))
        XCTAssertTrue(intent.contains("@Parameter(title: \"Show Model Names\", default: true)\n    var showModels: Bool"))

        let option = block(in: file, from: "enum YapComputeWidgetFocusOption: String, AppEnum {")
        XCTAssertTrue(option.contains("static let typeDisplayRepresentation: TypeDisplayRepresentation = \"Focus\""))
        for title in [
            ".overview: \"Paired Computer & Route\",", ".keyboardBridge: \"Keyboard Voice Bridge\",",
            ".models: \"Active Speech Models\",",
        ] {
            XCTAssertTrue(option.contains(title), title)
        }

        // A tap opens Compute, or the keyboard's page when the bridge is what it shows.
        XCTAssertTrue(file.contains(
            ".widgetURL(entry.focus == .keyboardBridge ? YapWidgetLink.keyboard : YapWidgetLink.compute)"
        ))
        XCTAssertFalse(file.contains("URL(string:"))
        // One background for every appearance, and no photo anywhere in it.
        XCTAssertEqual(count(of: ".yapWidgetCardBackground()", in: file), 1)
        for picture in ["YapWidgetArtworkView", "YapWidgetImageLoader", "UIImage", "contentMarginsDisabled"] {
            XCTAssertFalse(file.contains(picture), picture)
        }
        XCTAssertTrue(file.contains("AccessoryWidgetBackground()"))
        XCTAssertTrue(file.contains("@Environment(\\.widgetRenderingMode) private var renderingMode"))
    }

    func testComputeAndSyncBuildsEachEntryForItsOwnTimeAndNamesNothingItself() throws {
        let file = code(try widget(Self.computeFile))
        let provider = block(in: file, from: "struct YapComputeStatusProvider: AppIntentTimelineProvider {")
        // The entry for the moment the bridge cools is built for that moment, so it is idle.
        XCTAssertTrue(provider.contains("let plan = first.snapshot.refreshPlan(now: now)"))
        XCTAssertTrue(provider.contains("plan.entryDates.map { $0 == now ? first : entry(for: configuration, at: $0) }"))
        XCTAssertTrue(provider.contains("snapshot: YapWidgetSnapshotBuilder.compute(store: .shared, now: date),"))
        XCTAssertTrue(provider.contains("policy: plan.reloadAfter.map { TimelineReloadPolicy.after($0) } ?? .never"))
        // Before anything is read it names no model.
        XCTAssertTrue(provider.contains("YapComputeWidgetSnapshot(activeModelSummary: YapWidgetPrivacy.localEngine)"))

        // "Warm" and "Idle", and the time a warm bridge has left counted by the system.
        XCTAssertTrue(file.contains("snapshot.isBridgeWarm ? \"Warm\" : \"Idle\""))
        XCTAssertTrue(file.contains("Text(until, style: .relative)"))
        XCTAssertEqual(count(of: "if let until = snapshot.bridgeWarmUntil, snapshot.isBridgeWarm {", in: file), 2)
        XCTAssertTrue(file.contains("return snapshot.isBridgeWarm || snapshot.isRecentlySynced(now: entry.date)"))
        XCTAssertTrue(file.contains("\"Synced \\(YapWidgetFormat.ago($0, now: entry.date))\""))

        // Every name it shows is the snapshot's, which Privacy Lock was applied to: it
        // reads no computer and no setting from the store.
        for direct in [
            "loadSyncState", "loadPairedMacs", "loadComputePreference", "loadBridgeStatus", "macName", "capabilities",
            "YapPairedMac", "saveComputePreference", "toggleWidgetComputeRoute",
        ] {
            XCTAssertFalse(file.contains(direct), direct)
        }
        XCTAssertEqual(count(of: "YapSharedStore", in: file), 0)
        XCTAssertEqual(count(of: "store: .shared", in: file), 1)
        // On the one-line family a locked widget says "Paired", never the name.
        let inline = block(in: file, from: "var inlineTitle: String {")
        XCTAssertTrue(inline.contains("let name = snapshot.isPrivacyLocked\n            ? Self.pairedWord\n"))
        XCTAssertEqual(count(of: "primaryComputerName", in: inline), 1)
        // One computer picked by hand is named by the snapshot's own route label, which
        // reads "Paired computer" when locked.
        XCTAssertTrue(inline.contains("if case .specificMac = snapshot.computeMode { return snapshot.routeLabel }"))
        let lockedChoice = compute(
            [computer("Mayank's Studio", primary: true)], mode: .specificMac(UUID()), locked: true
        )
        XCTAssertFalse(contents(of: lockedChoice).contains("Studio"))
        XCTAssertTrue(file.contains("static let pairedWord = \"Paired\""))

        // The route is switched by the shared intent, in the widget, and only where there
        // is a computer to switch to or away from.
        XCTAssertEqual(count(of: "Button(intent: YapWidgetCycleComputeModeIntent()) {", in: file), 1)
        XCTAssertEqual(count(of: "Button(intent:", in: file), 1)
        for other in ["Button(action:", "Button {", "Toggle(", "Link("] {
            XCTAssertFalse(file.contains(other), other)
        }
        let uses = file.components(separatedBy: "YapComputeRouteButton(snapshot: snapshot, style: .").dropLast()
        XCTAssertEqual(uses.count, 2)
        for use in uses {
            XCTAssertTrue(use.hasSuffix("if snapshot.canToggleComputeRoute {\n                ")
                || use.hasSuffix("if snapshot.canToggleComputeRoute {\n            "), String(use.suffix(80)))
        }
        // The accent marks Automatic and nothing else; green says only "live".
        XCTAssertEqual(count(of: "YapWidgetTheme.accent", in: file), 1)
        XCTAssertEqual(count(of: "Color.green", in: file), 1)
        XCTAssertFalse(file.contains("YapWidgetTheme.recording"))
        XCTAssertFalse(file.contains("Color.red"))
    }
}
