import CryptoKit
import Foundation
import XCTest
@testable import YapCore
@testable import YapTrace

private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var seconds: Double

    init(_ seconds: Double) { self.seconds = seconds }

    var date: Date { lock.withLock { Date(timeIntervalSince1970: seconds) } }
    func advance(_ by: Double) { lock.withLock { seconds += by } }
}

private final class Visits: YapPlaceSource {
    var access: YapPlaceAccess = .always
    var anchors: () -> [String: [String]] = { [:] }
    var namesAreas: () -> Bool = { false }
    var onVisit: ((YapTraceVisit) -> Void)?
    var onAccessChange: (() -> Void)?
    var isRunning = false
    var asked = 0
    var here: YapTraceVisit?

    func start() { isRunning = true }
    func stop() { isRunning = false }
    func requestAccess() { asked += 1 }
    func whereAmI(_ done: @escaping (YapTraceVisit?) -> Void) {
        asked += 1
        done(here)
    }
}

private actor Mac: YapSyncTransport {
    var status = 200
    var responses: [YapTraceSyncResponse] = []
    private(set) var requests: [YapTraceSyncRequest] = []
    private(set) var largest = 0

    func answer(_ responses: [YapTraceSyncResponse], status: Int = 200) {
        self.responses = responses
        self.status = status
    }

    func send(_ request: YapHTTPRequest, to endpoint: YapSyncEndpoint, timeout: TimeInterval) async throws -> YapHTTPResponse {
        XCTAssertEqual(request.path, "/v1/trace")
        XCTAssertEqual(request.headers["Authorization"], "Bearer token")
        largest = max(largest, request.body.count)
        requests.append(try JSONDecoder().decode(YapTraceSyncRequest.self, from: request.body))
        guard status == 200 else { return YapHTTPResponse(status: status, body: Data("{}".utf8)) }
        let answer = responses.isEmpty ? YapTraceSyncResponse(macId: "mac", macName: "Mac Studio") : responses.removeFirst()
        return YapHTTPResponse(status: 200, body: try JSONEncoder().encode(answer))
    }
}

final class YapTraceTests: XCTestCase {
    private var root: URL!
    private var clock: Clock!
    private var calendar = Calendar(identifier: .gregorian)
    private let nine = 1_798_016_400.0 // 2026-12-23 09:00 UTC
    private let phone = YapTraceIdentity(id: "phone", name: "iPhone", deviceClass: .iphone)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("yap-trace-\(UUID().uuidString)", isDirectory: true)
        clock = Clock(nine)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func makeStore(isOn: Bool = true, days: Int = 7, places: Bool = true) -> YapTraceStore {
        let clock = clock!
        let store = YapTraceStore(root: root, calendar: calendar, now: { clock.date })
        store.update {
            $0.isOn = isOn
            $0.retentionDays = days
            $0.places = places
        }
        return store
    }

    private func again() -> YapTraceStore {
        let clock = clock!
        return YapTraceStore(root: root, calendar: calendar, now: { clock.date })
    }

    private func place(_ label: String, _ from: Double, _ to: Double? = nil) -> YapTraceEvent {
        YapTraceEvent(
            kind: .place, start: nine + from, end: to.map { nine + $0 }, rev: nine, expires: nine + from + 7 * 86_400,
            deviceId: "phone", deviceName: "iPhone", deviceClass: .iphone,
            place: .init(label: label, precision: .city, devices: ["phone"]))
    }

    private func work(_ app: String, _ from: Double, _ to: Double, title: String? = nil, rev: Double? = nil) -> YapTraceEvent {
        YapTraceEvent(
            kind: .work, start: nine + from, end: nine + to, rev: rev ?? nine + to, expires: nine + from + 7 * 86_400, deviceId: "mac",
            deviceName: "Mac Studio", deviceClass: .mac, work: .init(appId: "app.\(app)", app: app, title: title))
    }

    private func files() -> [String: String] {
        var out: [String: String] = [:]
        let enumerator = FileManager.default.enumerator(atPath: root.path)
        while let name = enumerator?.nextObject() as? String {
            if let text = try? String(contentsOf: root.appendingPathComponent(name), encoding: .utf8) { out[name] = text }
        }
        return out
    }

    // MARK: Store

    func testEverythingIsOffToBeginWith() throws {
        for settings in [YapTraceSettings(), try JSONDecoder().decode(YapTraceSettings.self, from: Data("{}".utf8))] {
            XCTAssertFalse(settings.isOn)
            XCTAssertFalse(settings.places)
            XCTAssertFalse(settings.neighborhoodNames)
            XCTAssertEqual(settings.retentionDays, 7)
        }
        let store = again()
        store.write([place("Mitte", 0)])
        XCTAssertEqual(store.allEvents, [])
        XCTAssertEqual(files(), [:])
    }

    func testAVisitWhileLockedWaitsInTheInboxUntilTheDaysAreOpened() {
        let store = makeStore()
        store.write([place("Mitte", 0)])
        XCTAssertEqual(files().keys.filter { $0.hasPrefix("inbox/") }.count, 1)
        XCTAssertTrue(files().keys.filter { $0.hasPrefix("days/") }.isEmpty)
        // Another launch, with somebody looking.
        let next = again()
        XCTAssertEqual(next.allEvents, [])
        next.open()
        XCTAssertEqual(next.allEvents.map { $0.place?.label }, ["Mitte"])
        XCTAssertTrue(files().keys.filter { $0.hasPrefix("inbox/") }.isEmpty)
        XCTAssertEqual(files().keys.filter { $0.hasPrefix("days/") }, ["days/2026-12-23.json"])
        let last = again()
        last.open()
        XCTAssertEqual(last.allEvents.count, 1)
    }

    func testItIsInTheAppsOwnContainerAndInNoBackup() throws {
        let defaultRoot = YapTraceStore.defaultRoot.path
        XCTAssertTrue(defaultRoot.hasSuffix("Application Support/Trace"), defaultRoot)
        let store = makeStore()
        store.write([place("Mitte", 0)])
        XCTAssertEqual(try root.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        // Each file with the protection its use allows, and none of it near the App Group.
        let source = try String(contentsOf: sources.appendingPathComponent("YapTrace/YapTraceStore.swift"), encoding: .utf8)
        for line in [
            #""inbox/\(clean.id).json", .completeFileProtectionUnlessOpen"#, #""days/\(name)", .completeFileProtection)"#,
            #""places.json", .completeFileProtectionUntilFirstUserAuthentication"#, #""forgotten.json", .completeFileProtection)"#,
        ] {
            XCTAssertTrue(source.contains(line), line)
        }
        for word in ["YapSharedStore", "forSecurityApplicationGroupIdentifier", "UserDefaults"] {
            XCTAssertFalse(source.contains(word), word)
        }
    }

    private var sources: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
    }

    func testSessionWritesNoEventAndSendsNone() {
        let store = makeStore(days: 0)
        store.open()
        store.write([place("Mitte", 0)])
        store.forget(ids: ["x"])
        XCTAssertEqual(store.allEvents.count, 1)
        XCTAssertEqual(files().keys.sorted(), ["settings.json"])
        XCTAssertNil(store.request(for: "m", identity: phone))
        let next = again()
        next.open()
        XCTAssertEqual(next.allEvents, [])
    }

    func testGoingToSessionRemovesWhatWasWritten() {
        let store = makeStore()
        store.open()
        store.write([place("Mitte", 0)])
        store.update { $0.retentionDays = 0 }
        XCTAssertFalse(files().keys.contains { $0.contains("/") })
        XCTAssertEqual(store.allEvents.count, 1)
    }

    func testRetentionAndForgetting() {
        let store = makeStore()
        store.open()
        let one = place("Mitte", 0, 600), two = place("Wedding", 4_000, 4_600)
        clock.advance(7_200)
        store.write([one, two])
        store.forget(ids: [one.id])
        store.write([one])
        XCTAssertEqual(store.allEvents.map(\.id), [two.id])
        store.forget(YapTraceRange(from: nine + 3_600, to: nine + 90_000))
        XCTAssertEqual(store.allEvents, [])
        XCTAssertFalse(files().values.contains { $0.contains("Wedding") })
        // What comes after the forgotten time is kept again.
        clock.advance(100)
        store.write([place("Spandau", 7_250)])
        XCTAssertEqual(store.allEvents.map { $0.place?.label }, ["Spandau"])
        clock.advance(8 * 86_400)
        store.prune()
        XCTAssertEqual(store.allEvents, [])
        XCTAssertFalse(files().keys.contains { $0.hasPrefix("days/") })
    }

    // MARK: Places

    private func monitor(_ store: YapTraceStore, _ visits: Visits) -> YapPlacesMonitor {
        let clock = clock!, phone = phone
        let monitor = YapPlacesMonitor(store: store, source: visits, now: { clock.date }, identity: { phone })
        monitor.apply()
        return monitor
    }

    private func named(_ label: String, _ policy: YapTracePlaceName.Policy = .record, in store: YapTraceStore) -> String {
        let name = YapTracePlaceName(label: label, policy: policy, rev: 1)
        store.savePlace(name, tokens: ["t-\(label)"])
        return name.id
    }

    func testArrivingAndLeavingIsOneEventAlsoAcrossLaunches() {
        let store = makeStore()
        let office = named("Office", in: store)
        let visits = Visits()
        var monitor = monitor(store, visits)
        clock.advance(300)
        visits.onVisit?(.init(name: .named(office), tokens: ["t"], arrived: Date(timeIntervalSince1970: nine + 60)))
        XCTAssertEqual(store.currentStay?.place?.label, "Office")
        // iOS starts Yap again for the departure, with the iPhone locked.
        clock.advance(30_000)
        let next = again(), later = Visits()
        monitor = self.monitor(next, later)
        later.onVisit?(.init(
            name: .named(office), tokens: ["t"], arrived: Date(timeIntervalSince1970: nine + 60),
            left: Date(timeIntervalSince1970: nine + 30_000)))
        XCTAssertNil(next.currentStay)
        next.open()
        XCTAssertEqual(next.allEvents.count, 1)
        XCTAssertEqual(next.allEvents.first?.start, nine + 60)
        XCTAssertEqual(next.allEvents.first?.end, nine + 30_000)
        XCTAssertEqual(next.allEvents.first?.place?.precision, .named)
        withExtendedLifetime(monitor) {}
    }

    func testArrivingSomewhereElseEndsTheStayBefore() {
        let store = makeStore()
        store.open()
        let visits = Visits()
        let monitor = monitor(store, visits)
        clock.advance(100)
        visits.onVisit?(.init(name: .area("Mitte", isCity: false), tokens: ["a"], arrived: Date(timeIntervalSince1970: nine + 60)))
        clock.advance(5_000)
        visits.onVisit?(.init(name: .unnamed, tokens: ["b"], arrived: Date(timeIntervalSince1970: nine + 4_000)))
        XCTAssertEqual(store.allEvents.map { $0.place?.label }, ["Mitte", "Somewhere new"])
        XCTAssertEqual(store.allEvents.map(\.end), [nine + 4_000, nil])
        withExtendedLifetime(monitor) {}
    }

    func testAPlaceThatIsNeverRecordedLeavesNoTraceAndPausingIsSaid() {
        let store = makeStore()
        store.open()
        let clinic = named("Clinic", .never, in: store), home = named("Home", .pause, in: store)
        let visits = Visits()
        let monitor = monitor(store, visits)
        var policies: [YapTracePlaceName.Policy] = []
        monitor.onPolicy = { policies.append($0) }
        clock.advance(600)
        visits.onVisit?(.init(name: .named(clinic), tokens: ["t"], arrived: Date(timeIntervalSince1970: nine + 60)))
        visits.onVisit?(.init(name: .named(home), tokens: ["u"], arrived: Date(timeIntervalSince1970: nine + 500)))
        XCTAssertEqual(store.allEvents, [])
        XCTAssertNil(store.currentStay)
        XCTAssertFalse(files().filter { $0.key.contains("/") }.values.contains { $0.contains("Clinic") || $0.contains("Home") })
        visits.onVisit?(.init(
            name: .named(home), tokens: ["u"], arrived: Date(timeIntervalSince1970: nine + 500),
            left: Date(timeIntervalSince1970: nine + 600)))
        XCTAssertEqual(policies, [.never, .pause, .record])
        XCTAssertEqual(store.allEvents, [])
        // What was made there is not noted either, not even once it was left.
        clock.advance(1_000)
        func snap(_ ref: String, _ at: Double) -> YapTraceDeviceEvents.Made {
            .init(type: .snap, ref: ref, start: nine + at, end: nine + at)
        }
        store.reconcile([snap("before", 30), snap("clinic", 200), snap("home", 550), snap("after", 900)], identity: phone)
        XCTAssertEqual(store.allEvents.compactMap { $0.device?.ref }, ["before", "after"])
    }

    func testSwitchingPlacesOffEndsTheStay() {
        let store = makeStore()
        store.open()
        let visits = Visits()
        let monitor = monitor(store, visits)
        visits.onVisit?(.init(name: .unnamed, tokens: ["a"], arrived: Date(timeIntervalSince1970: nine)))
        clock.advance(500)
        store.update { $0.places = false }
        monitor.apply()
        XCTAssertEqual(store.allEvents.map(\.end), [nine + 500])
        XCTAssertNil(store.currentStay)
    }

    func testVisitsAreOnlyListenedToWithPlacesOnAndLeaveGiven() {
        let store = makeStore(places: false)
        let visits = Visits()
        let monitor = monitor(store, visits)
        XCTAssertFalse(visits.isRunning)
        visits.onVisit?(.init(name: .unnamed, tokens: ["a"]))
        XCTAssertNil(store.currentStay)
        store.update { $0.places = true }
        visits.access = .denied
        monitor.apply()
        XCTAssertFalse(visits.isRunning)
        visits.access = .whileUsing
        visits.onAccessChange?()
        XCTAssertTrue(visits.isRunning)
        store.update { $0.isOn = false }
        monitor.apply()
        XCTAssertFalse(visits.isRunning)
        XCTAssertEqual(visits.asked, 0)
    }

    func testNamingWhereThisIPhoneIs() {
        let store = makeStore()
        store.open()
        let visits = Visits()
        let monitor = monitor(store, visits)
        monitor.nameHere(YapTracePlaceName(label: "Nowhere", rev: 1)) { XCTAssertFalse($0) }
        visits.here = .init(name: .unnamed, tokens: ["a", "b"])
        monitor.nameHere(YapTracePlaceName(label: "Library", rev: 1)) { XCTAssertTrue($0) }
        XCTAssertEqual(store.places.map(\.tokens), [["a", "b"]])
        XCTAssertEqual(store.currentStay?.place?.label, "Library")
        XCTAssertEqual(visits.anchors().values.map { $0 }, [["a", "b"]])
    }

    /// What the resolver may ask of iOS and of Apple Maps, read from its source: it cannot be run here.
    func testTheResolverListensToVisitsOnlyAndBlursWhatLeavesTheIPhone() throws {
        let source = try String(contentsOf: sources.appendingPathComponent("YapTrace/YapPlaceResolver.swift"), encoding: .utf8)
        XCTAssertEqual(source.components(separatedBy: "startMonitoringVisits()").count, 2)
        // Once, for Name Where I Am Now.
        XCTAssertEqual(source.components(separatedBy: "requestLocation()").count, 2)
        for call in [
            "startUpdatingLocation", "startMonitoringSignificant", "startMonitoring(for", "allowsBackgroundLocationUpdates",
            "liveUpdates", "thoroughfare", "postalCode", "areasOfInterest",
        ] {
            XCTAssertFalse(source.contains(call), call)
        }
        XCTAssertEqual(source.components(separatedBy: "reverseGeocodeLocation(").count, 2)
        XCTAssertTrue(source.contains("reverseGeocodeLocation(CLLocation(latitude: blurred.0, longitude: blurred.1))"))
        XCTAssertEqual(YapPlaceResolver.worstAccuracy, 250)
        let blurred = try XCTUnwrap(YapPlaceResolver.blurred(latitude: -33.868820, longitude: 151.209290))
        XCTAssertEqual(blurred.0, -33.87, accuracy: 1e-9)
        XCTAssertEqual(blurred.1, 151.21, accuracy: 1e-9)
    }

    // MARK: What this iPhone made

    func testWhatWasMadeIsReferencesOnly() throws {
        let at = Date(timeIntervalSince1970: nine + 100)
        let secret = "The merger closes on Friday"
        let made = YapTraceDeviceEvents.made(
            history: [
                YapDictationItem(rawText: secret, formattedText: secret, createdAt: at, durationSeconds: 5),
                YapDictationItem(rawText: secret, formattedText: secret, createdAt: at.addingTimeInterval(60)),
                YapDictationItem(rawText: secret, formattedText: secret, createdAt: at.addingTimeInterval(900)),
                YapDictationItem(rawText: secret, formattedText: secret, createdAt: at, source: .mac),
            ],
            turns: [
                YapTranscriptTurn(speaker: "Maya", text: secret, timestamp: at),
                YapTranscriptTurn(speaker: "Maya", text: secret, timestamp: at, origin: .mac),
            ],
            meetings: [YapMeetingSession(title: secret, startedAt: at, endedAt: at.addingTimeInterval(60))])
        XCTAssertEqual(made.map(\.type), [.dictation, .dictation, .episode, .meeting])
        XCTAssertEqual(made.map(\.count), [2, 1, nil, nil])
        XCTAssertEqual(made.first?.words, 10)
        let store = makeStore()
        store.open()
        store.reconcile(made, identity: phone)
        XCTAssertEqual(store.allEvents.count, 4)
        for (name, text) in files() {
            XCTAssertFalse(text.contains("merger") || text.contains("Maya"), name)
        }
    }

    func testAnItemThatIsDeletedIsForgottenAndOneFromBeforeIsNeverNoted() {
        clock.advance(1_000)
        let store = makeStore()
        store.open()
        func made(_ ref: String, _ at: Double) -> YapTraceDeviceEvents.Made {
            .init(type: .snap, ref: ref, start: nine + at, end: nine + at)
        }
        clock.advance(5_000)
        let before = made("before", 500), one = made("one", 2_000), two = made("two", 3_000), three = made("three", 4_000)
        store.reconcile([before, one, two, three], identity: phone)
        XCTAssertEqual(store.allEvents.compactMap { $0.device?.ref }, ["one", "two", "three"])
        let ids = store.allEvents.map(\.id)
        store.reconcile([before, one, two, three], identity: phone)
        XCTAssertEqual(store.allEvents.map(\.id), ids)
        // Two was deleted. One only went off the end of a list that is so long and no longer.
        store.reconcile([three], identity: phone)
        XCTAssertEqual(store.allEvents.compactMap { $0.device?.ref }, ["one", "two", "three"])
        store.reconcile([one, three], identity: phone)
        XCTAssertEqual(store.allEvents.compactMap { $0.device?.ref }, ["one", "three"])
        // Forgotten here, it is not noted again.
        store.forget(ids: [store.allEvents[1].id])
        store.reconcile([one, three], identity: phone)
        XCTAssertEqual(store.allEvents.compactMap { $0.device?.ref }, ["one"])
        store.update { $0.deviceEvents = false }
        store.reconcile([one, three, made("four", 4_500)], identity: phone)
        XCTAssertEqual(store.allEvents.count, 1)
    }

    // MARK: Sync

    private let endpoint = YapSyncEndpoint(host: "192.168.1.2", port: 8_080)

    private func exchange(_ store: YapTraceStore, _ mac: Mac) async -> YapTraceSyncClient.Outcome {
        await YapTraceSyncClient(transport: mac).exchange(
            store: store, mac: "paired", endpoint: endpoint, token: "token", identity: phone)
    }

    func testBothSidesEndUpWithBoth() async {
        let store = makeStore()
        store.open()
        store.write([place("Mitte", 0, 600)])
        let mac = Mac()
        await mac.answer([
            YapTraceSyncResponse(macId: "mac", macName: "Mac", cursor: nine + 700, events: [work("Xcode", 0, 700)], more: true),
            YapTraceSyncResponse(macId: "mac", macName: "Mac", cursor: nine + 900, events: [work("Safari", 700, 900)]),
        ])
        let first = await exchange(store, mac)
        XCTAssertEqual(first, .done(sent: 1, received: 2, isLocked: false))
        XCTAssertEqual(Set(store.allEvents.compactMap { $0.work?.app }), ["Xcode", "Safari"])
        let second = await exchange(store, mac)
        XCTAssertEqual(second, .done(sent: 0, received: 0, isLocked: false))
        let requests = await mac.requests
        XCTAssertEqual(requests.map(\.cursor), [0, nine + 700, nine + 900])
        XCTAssertEqual(requests.map(\.events.count), [1, 0, 0])
    }

    func testALongListIsSentInPiecesTheMacTakes() async {
        let store = makeStore()
        store.open()
        clock.advance(80_000)
        store.write((0..<1_200).map { place("Somewhere with quite a long name \($0)", Double($0) * 60, Double($0) * 60 + 30) })
        let mac = Mac()
        let outcome = await exchange(store, mac)
        XCTAssertEqual(outcome, .done(sent: 1_200, received: 0, isLocked: false))
        let largest = await mac.largest, requests = await mac.requests
        XCTAssertLessThanOrEqual(largest, YapTraceSyncRequest.maxBodyBytes)
        XCTAssertEqual(Set(requests.flatMap(\.events).map(\.id)).count, 1_200)
    }

    func testAnOlderMacIsLeftAloneAndAFailureLosesNothing() async {
        let store = makeStore()
        store.open()
        store.write([place("Mitte", 0, 600)])
        let mac = Mac()
        await mac.answer([], status: 404)
        let missing = await exchange(store, mac)
        XCTAssertEqual(missing, .notSupported)
        await mac.answer([], status: 500)
        guard case .failed = await exchange(store, mac) else { return XCTFail("a 500 is a failure") }
        await mac.answer([])
        let sent = await exchange(store, mac)
        XCTAssertEqual(sent, .done(sent: 1, received: 0, isLocked: false))
    }

    func testAMacThatLocksTakesBackWhatItTold() async {
        let store = makeStore()
        store.open()
        store.write([place("Mitte", 0, 600)])
        let mac = Mac()
        await mac.answer([YapTraceSyncResponse(macId: "mac", macName: "Mac", cursor: nine + 700, events: [work("Xcode", 0, 700)])])
        _ = await exchange(store, mac)
        await mac.answer([YapTraceSyncResponse(macId: "mac", macName: "Mac", cursor: nine + 700, locked: true)])
        let outcome = await exchange(store, mac)
        XCTAssertEqual(outcome, .done(sent: 0, received: 0, isLocked: true))
        XCTAssertEqual(store.allEvents.map(\.kind), [.place])
        XCTAssertFalse(files().values.contains { $0.contains("Xcode") })
        // Told again from the start once it is unlocked.
        _ = await exchange(store, mac)
        let last = await mac.requests.last
        XCTAssertEqual(last?.cursor, 0)
    }

    func testForgettingAndPlacesGoBothWaysAndTokensDoNot() async throws {
        let store = makeStore()
        store.open()
        let office = named("Office", in: store)
        let stay = place("Mitte", 0, 600), other = place("Wedding", 700, 900)
        store.write([stay, other])
        store.forget(ids: [other.id])
        let mac = Mac()
        let gym = YapTracePlaceName(label: "Gym", rev: nine)
        await mac.answer([YapTraceSyncResponse(macId: "mac", macName: "Mac", forgotten: [stay.id], places: [gym])])
        _ = await exchange(store, mac)
        XCTAssertEqual(store.allEvents, [])
        XCTAssertEqual(Set(store.places.map(\.name.label)), ["Office", "Gym"])
        XCTAssertEqual(store.places.first { $0.name.id == office }?.tokens, ["t-Office"])
        let request = await mac.requests[0]
        XCTAssertEqual(request.forgotten, [other.id])
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(request), as: UTF8.self).contains("t-Office"))
    }

    func testAnUnpairedMacsSpansGoAndAMacSpeaksOnlyForItself() async {
        let store = makeStore()
        store.open()
        let mac = Mac()
        await mac.answer([YapTraceSyncResponse(
            macId: "mac", macName: "Mac", cursor: nine + 700, events: [work("Xcode", 0, 700), place("Mitte", 0)])])
        _ = await exchange(store, mac)
        XCTAssertEqual(store.allEvents.compactMap { $0.work?.app }, ["Xcode"])
        store.forgetMac("paired")
        XCTAssertEqual(store.allEvents, [])
    }

    // MARK: The timeline

    private func snapshot(locked: Bool, work showsWork: Bool = false) -> YapAmbientTimelineSnapshot {
        let calendar = Calendar.current
        let day = calendar.startOfDay(for: Date(timeIntervalSince1970: nine)).timeIntervalSince1970
        func at(_ hour: Double) -> Date { Date(timeIntervalSince1970: day + hour * 3_600) }
        let turns = [
            YapTranscriptTurn(speaker: "Maya", text: "We should talk about redaction today", timestamp: at(10)),
            YapTranscriptTurn(speaker: "Maya", text: "And here about something else entirely", timestamp: at(16)),
        ]
        var stay = place("Office", 0), span = self.work("Xcode", 0, 1, title: "MediaViewer.swift")
        (stay.start, stay.end) = (day + 9 * 3_600, day + 14 * 3_600)
        (span.start, span.end) = (day + 9.5 * 3_600, day + 11 * 3_600)
        var snapshot = YapAmbientTimelineSnapshot()
        snapshot.update(days: YapAmbientTimeline.days(turns: turns))
        snapshot.update(trace: YapAmbientTimeline.traceByDay([stay, span], isPrivacyLocked: locked, showsWorkInAll: showsWork))
        return snapshot
    }

    private func names(_ rows: [YapAmbientTimelineRow]) -> [String] {
        rows.map { row in
            switch row {
            case .item(let item): return item.isQuiet ? "quiet" : "moment"
            case .gap: return "gap"
            case .trace(.arrived(let stay)): return "arrived \(stay.label)"
            case .trace(.left(let stay, _)): return "left \(stay.label)"
            case .trace(.place(let stay, _)): return "at \(stay.label)"
            case .trace(.work(let event)): return event.work?.app ?? ""
            }
        }
    }

    func testTheDayHasArrivalsAndTheActivityListHasTheRest() throws {
        let day = YapVibesDates.dayKey(for: Date(timeIntervalSince1970: nine), calendar: .current)
        var snapshot = snapshot(locked: false)
        XCTAssertEqual(names(snapshot.rows(on: day)), ["moment", "left Office", "quiet", "moment", "arrived Office"])
        XCTAssertEqual(names(snapshot.rows(on: day, filter: .activity)), ["at Office", "Xcode"])
        XCTAssertEqual(snapshot.activityCount(on: day), 1)
        let moments = snapshot.day(day).episodes
        XCTAssertEqual(moments.map { snapshot.context(of: $0.id, on: day) }, [nil, "While at Office · Xcode · MediaViewer.swift"])
        XCTAssertEqual(names(self.snapshot(locked: false, work: true).rows(on: day)).filter { $0 == "Xcode" }.count, 1)

        snapshot.search(for: "what did we say at the office")
        XCTAssertEqual(snapshot.found?.flatMap(\.rows).count, 1)
        snapshot.search(for: "redaction xcode")
        XCTAssertEqual(snapshot.found?.flatMap(\.rows).count, 1)
        snapshot.search(for: "else xcode")
        XCTAssertEqual(snapshot.found?.flatMap(\.rows).count, 0)
    }

    func testPrivacyLockLeavesNothingOfIt() {
        let day = YapVibesDates.dayKey(for: Date(timeIntervalSince1970: nine), calendar: .current)
        var snapshot = snapshot(locked: true)
        func check() {
            XCTAssertFalse(snapshot.hasTrace)
            XCTAssertEqual(names(snapshot.rows(on: day)), ["moment", "quiet", "moment"])
            XCTAssertEqual(snapshot.rows(on: day, filter: .activity), [])
            XCTAssertEqual(snapshot.activityCount(on: day), 0)
            XCTAssertTrue(snapshot.day(day).episodes.allSatisfy { snapshot.context(of: $0.id, on: day) == nil })
        }
        check()
        // Coming on later takes away what was there, with the day if it had nothing else.
        snapshot = self.snapshot(locked: false)
        snapshot.update(trace: YapAmbientTimeline.traceByDay([place("Office", 0)], isPrivacyLocked: true))
        check()
        snapshot = YapAmbientTimelineSnapshot()
        snapshot.update(trace: YapAmbientTimeline.traceByDay([place("Office", 0, 60)], isPrivacyLocked: false))
        XCTAssertEqual(snapshot.dayKeys.count, 1)
        snapshot.update(trace: [:])
        XCTAssertEqual(snapshot.dayKeys, [])
    }

    /// The pages get events only through `traceByDay`, and the lock is the first thing they ask.
    func testTheAppShowsNoEventAroundTheLock() throws {
        let app = sources.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Yap")
        func text(_ path: String) throws -> String { try String(contentsOf: app.appendingPathComponent(path), encoding: .utf8) }
        XCTAssertTrue(try text("Services/YapEditorialLibraryModel.swift").contains("$0, isPrivacyLocked: $2"))
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(atPath: app.path))
        for case let name as String in enumerator where name.hasSuffix(".swift") {
            let source = try text(name)
            if !["Services/YapTraceService.swift", "Services/YapEditorialLibraryModel.swift"].contains(name) {
                XCTAssertFalse(source.contains("trace.events") || source.contains("trace.$events"), name)
            }
        }
        let places = try text("Views/TracePlacesView.swift")
        let lock = try XCTUnwrap(places.range(of: "if model.settings.privacyLockEnabled {"))
        let list = try XCTUnwrap(places.range(of: "ForEach(trace.places)"))
        XCTAssertLessThan(lock.lowerBound, list.lowerBound)
        // Nor does any of it reach a widget, a Live Activity or the App Group.
        for folder in ["YapLiveActivity", "YapKeyboard", "YapLockedCameraCapture", "Shared"] {
            let url = app.deletingLastPathComponent().appendingPathComponent(folder)
            let files = try XCTUnwrap(FileManager.default.enumerator(atPath: url.path))
            for case let name as String in files where name.hasSuffix(".swift") {
                let source = try String(contentsOf: url.appendingPathComponent(name), encoding: .utf8)
                XCTAssertFalse(source.contains("YapTrace"), name)
            }
        }
    }
}
