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

private final class Switch: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    private var count: UInt64 = 0

    var isOn: Bool {
        get { lock.withLock { value } }
        set {
            lock.withLock {
                value = newValue
                if newValue { count += 1 }
            }
        }
    }

    /// As the app has it: how often it was on, and nil while it is.
    var unlockedGeneration: UInt64? { lock.withLock { value ? nil : count } }
}

/// Privacy Lock that comes on by the time it is looked at for the so-manieth time.
private final class Countdown: @unchecked Sendable {
    private let lock = NSLock()
    private var left = Int.max

    /// Somebody has been told that it is on.
    var isTold: Bool { lock.withLock { left == 0 } }
    func start(_ count: Int) { lock.withLock { left = count } }
    func isOver() -> Bool {
        lock.withLock {
            if left > 0 { left -= 1 }
            return left == 0
        }
    }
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
    private var meanwhile: (@Sendable () -> Void)?
    private var refusesEvents = false

    func answer(
        _ responses: [YapTraceSyncResponse], status: Int = 200, refusesEvents: Bool = false, meanwhile: (@Sendable () -> Void)? = nil
    ) {
        self.refusesEvents = refusesEvents
        self.responses = responses
        self.status = status
        self.meanwhile = meanwhile
    }

    func send(_ request: YapHTTPRequest, to endpoint: YapSyncEndpoint, timeout: TimeInterval) async throws -> YapHTTPResponse {
        XCTAssertEqual(request.path, "/v1/trace")
        XCTAssertEqual(request.headers["Authorization"], "Bearer token")
        largest = max(largest, request.body.count)
        requests.append(try JSONDecoder().decode(YapTraceSyncRequest.self, from: request.body))
        meanwhile?()
        if refusesEvents, requests.last?.events.isEmpty == false { return YapHTTPResponse(status: 503, body: Data("{}".utf8)) }
        guard status == 200 else { return YapHTTPResponse(status: status, body: Data("{}".utf8)) }
        let answer = responses.isEmpty ? YapTraceSyncResponse(macId: "mac", macName: "Mac Studio") : responses.removeFirst()
        return YapHTTPResponse(status: 200, body: try JSONEncoder().encode(answer))
    }
}

final class YapTraceTests: XCTestCase {
    private var root: URL!
    private var clock: Clock!
    /// Privacy Lock as the app's settings have it saved.
    private var saved: Switch!
    private var calendar = Calendar(identifier: .gregorian)
    private let nine = 1_798_016_400.0 // 2026-12-23 09:00 UTC
    private let phone = YapTraceIdentity(id: "phone", name: "iPhone", deviceClass: .iphone)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("yap-trace-\(UUID().uuidString)", isDirectory: true)
        clock = Clock(nine)
        saved = Switch()
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func makeStore(isOn: Bool = true, days: Int = 7, places: Bool = true) -> YapTraceStore {
        let store = again()
        store.update {
            $0.isOn = isOn
            $0.retentionDays = days
            $0.places = places
        }
        return store
    }

    private func again() -> YapTraceStore {
        let clock = clock!, saved = saved!
        return YapTraceStore(root: root, calendar: calendar, unlockedGeneration: { saved.unlockedGeneration }, now: { clock.date })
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

    /// All but the mark that visits are listened to, which has nothing in it.
    private func files() -> [String: String] {
        var out: [String: String] = [:]
        let enumerator = FileManager.default.enumerator(atPath: root.path)
        while let name = enumerator?.nextObject() as? String {
            if name == "visits/.on" { continue }
            if let text = try? String(contentsOf: root.appendingPathComponent(name), encoding: .utf8) { out[name] = text }
        }
        return out
    }

    /// Everything there is, folders and the mark as well, with what changes when a file is written again
    /// as it was or something comes and goes in a folder.
    private func disk() -> [String: String] {
        var out: [String: String] = [:]
        for name in [""] + (FileManager.default.enumerator(atPath: root.path)?.allObjects as? [String] ?? []) {
            var info = stat()
            let url = root.appendingPathComponent(name)
            XCTAssertEqual(lstat(url.path, &info), 0, name)
            let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            out[name] = "\(info.st_ino) \(info.st_mode) \(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec) \(text)"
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
        let source = try String(contentsOf: sources.appendingPathComponent("YapTrace/YapTraceStore.swift"), encoding: .utf8)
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

    // MARK: Files

    private func mode(_ path: String) throws -> Int {
        try XCTUnwrap(FileManager.default.attributesOfItem(atPath: root.appendingPathComponent(path).path)[.posixPermissions] as? Int)
    }

    /// One of every file there is.
    private func filled() -> YapTraceStore {
        let store = makeStore()
        store.write([place("Mitte", 0)])
        store.open()
        store.write([place("Wedding", 100, 200)])
        _ = named("Office", in: store)
        store.forget(ids: ["x"])
        store.hold(YapTraceVisit(name: .unnamed, tokens: ["t"], arrived: clock.date))
        XCTAssertEqual(Set(files().keys.map { $0.split(separator: "/")[0] }), [
            "settings.json", "places.json", "forgotten.json", "days", "visits",
        ])
        return store
    }

    func testEveryFileIsForThisUserAloneAndClosedWhileTheIPhoneIsLocked() throws {
        let old = umask(0)
        defer { umask(old) }
        // A folder from before, open to others.
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        _ = filled()
        for name in files().keys {
            XCTAssertEqual(try mode(name), 0o600, name)
            let file = open(root.appendingPathComponent(name).path, O_RDONLY)
            defer { close(file) }
            // A Mac's disk may have no classes. One that has them says which this is.
            let protection = fcntl(file, F_GETPROTECTIONCLASS)
            if protection > 0 { XCTAssertEqual(protection, YapTraceFolder.completeUnlessOpen, name) }
        }
        for folder in ["", "days", "visits"] { XCTAssertEqual(try mode(folder), 0o700, folder) }
        XCTAssertEqual(YapTraceFolder.completeUnlessOpen, 2)
        // Nothing gets round the one way to the disk.
        let sources = sources.appendingPathComponent("YapTrace")
        for case let name as String in try XCTUnwrap(FileManager.default.enumerator(atPath: sources.path)) {
            let source = try String(contentsOf: sources.appendingPathComponent(name), encoding: .utf8)
            for call in ["Data(contentsOf", ".write(to:", "FileManager.default.createDirectory", "UntilFirstUser", ".createFile("] {
                XCTAssertFalse(source.contains(call), "\(name): \(call)")
            }
        }
    }

    func testALinkInTheirPlaceIsNeitherReadNorWrittenThrough() throws {
        let store = filled()
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("yap-outside-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outside) }
        let on = Data(#"{"isOn":true,"places":true,"retentionDays":30}"#.utf8)
        let target = outside.appendingPathComponent("settings.json")
        try on.write(to: target)
        let link = root.appendingPathComponent("settings.json")
        try FileManager.default.removeItem(at: link)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let next = again()
        XCTAssertFalse(next.settings.isOn, "not read through a link")
        next.update { $0.isOn = false }
        XCTAssertEqual(try Data(contentsOf: target), on, "nor written")
        store.update { $0.retentionDays = 7 }
        store.update { $0.retentionDays = 30 }
        XCTAssertEqual(try Data(contentsOf: target), on)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), target.path)

        // The same for a folder in it, and for the folder itself.
        let folder = YapTraceFolder(root: root)
        try FileManager.default.removeItem(at: root.appendingPathComponent("days"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("days"), withDestinationURL: outside)
        XCTAssertThrowsError(try folder.write(on, to: "days/2026-12-23.json"))
        XCTAssertEqual(folder.read("days/settings.json"), .unreadable)
        XCTAssertEqual(folder.names(in: "days"), [])
        folder.remove("days")
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.path), "only the link goes")
        let door = outside.appendingPathComponent("Trace")
        try FileManager.default.createSymbolicLink(at: door, withDestinationURL: root)
        XCTAssertThrowsError(try YapTraceFolder(root: door).write(on, to: "a.json"))
        XCTAssertThrowsError(try YapTraceFolder(root: door.appendingPathComponent("deeper")).write(on, to: "a.json"))
        XCTAssertEqual(YapTraceFolder(root: door).read("places.json"), .unreadable)
        for name in ["../a.json", "days/../../a.json", "", "/a.json", "a/b/c.json"] {
            XCTAssertThrowsError(try folder.write(on, to: name), name)
        }
    }

    func testWhatCannotBeReadIsNotTakenForEmptyOrWrittenOver() throws {
        _ = filled()
        let before = files()
        func all(_ mode: Int) throws {
            for name in before.keys {
                try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: root.appendingPathComponent(name).path)
            }
        }
        // As with the iPhone locked.
        try all(0)
        let store = again()
        XCTAssertFalse(store.isReadable)
        store.open()
        store.update { $0.isOn = false }
        store.savePlace(YapTracePlaceName(label: "Gym", rev: 1), tokens: ["g"])
        store.forget(ids: ["y"])
        store.forgetAll()
        try all(0o600)
        XCTAssertEqual(files(), before)
        store.open()
        XCTAssertEqual(store.allEvents.count, 2)
        XCTAssertEqual(store.places.map(\.name.label), ["Office"])
        XCTAssertTrue(store.settings.isOn)
    }

    func testAVisitThatWakesYapWithTheIPhoneLockedIsToldApartLater() throws {
        let first = makeStore()
        let clinic = named("Clinic", .never, in: first)
        _ = named("Office", in: first)
        let running = monitor(first, Visits())
        for name in ["settings.json", "places.json"] {
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: root.appendingPathComponent(name).path)
        }
        let store = again(), visits = Visits()
        XCTAssertTrue(store.awaitsVisits)
        let monitor = monitor(store, visits)
        XCTAssertTrue(visits.isRunning)
        clock.advance(20_000)
        visits.onVisit?(.init(
            name: .unnamed, tokens: ["t-Office"], arrived: Date(timeIntervalSince1970: nine + 60),
            left: Date(timeIntervalSince1970: nine + 9_000)))
        visits.onVisit?(.init(name: .unnamed, tokens: ["t-Clinic"], arrived: Date(timeIntervalSince1970: nine + 10_000)))
        XCTAssertFalse(files().keys.contains { $0.hasPrefix("inbox/") })
        for name in ["settings.json", "places.json"] {
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: root.appendingPathComponent(name).path)
        }
        store.open()
        monitor.catchUp()
        XCTAssertEqual(store.allEvents.map { $0.place?.label }, ["Office"])
        XCTAssertEqual(store.allEvents.map(\.end), [nine + 9_000])
        XCTAssertEqual(monitor.policy, .never)
        XCTAssertFalse(files().filter { $0.key != "places.json" }.values.contains { $0.contains(clinic) || $0.contains("Clinic") })
        XCTAssertFalse(files().keys.contains { $0.hasPrefix("visits/") })
        // Nothing waits for another launch once visits are not listened to, or in `session`.
        store.update { $0.retentionDays = 0 }
        monitor.apply()
        XCTAssertFalse(store.listensToVisits)
        withExtendedLifetime(running) {}
    }

    func testAFileThatOthersMayReadIsMadePrivateBeforeItIsRead() throws {
        _ = filled()
        let names = files().keys.sorted()
        XCTAssertGreaterThanOrEqual(names.count, 5)
        for name in names {
            let path = root.appendingPathComponent(name).path
            for wide in [0o644, 0o660, 0o604, 0o777] {
                try FileManager.default.setAttributes([.posixPermissions: wide], ofItemAtPath: path)
                let file = open(path, O_RDWR)
                // `completeUntilFirstUserAuthentication`, as the first version had it.
                let hasClasses = fcntl(file, F_SETPROTECTIONCLASS, 3) == 0 && fcntl(file, F_GETPROTECTIONCLASS) == 3
                close(file)
                guard case .data(let data) = YapTraceFolder(root: root).read(name) else { return XCTFail(name) }
                XCTAssertFalse(data.isEmpty)
                XCTAssertEqual(try mode(name), 0o600, name)
                if hasClasses {
                    let file = open(path, O_RDONLY)
                    XCTAssertEqual(fcntl(file, F_GETPROTECTIONCLASS), YapTraceFolder.completeUnlessOpen, name)
                    close(file)
                }
            }
        }
        for folder in ["", "days"] {
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.appendingPathComponent(folder).path)
        }
        _ = YapTraceFolder(root: root).names(in: "days")
        for folder in ["", "days"] { XCTAssertEqual(try mode(folder), 0o700, folder) }
    }

    func testAFileThatCannotBeKeptPrivateOrProtectedIsNotRead() throws {
        _ = filled()
        let before = files(), places = root.appendingPathComponent("places.json").path
        // One whose mode cannot be changed.
        XCTAssertEqual(chmod(places, 0o644), 0)
        XCTAssertEqual(chflags(places, UInt32(UF_IMMUTABLE)), 0)
        XCTAssertEqual(YapTraceFolder(root: root).read("places.json"), .unreadable)
        let store = again()
        store.open()
        XCTAssertEqual(store.places, [])
        XCTAssertFalse(store.isReadable)
        XCTAssertFalse(store.isDamaged)
        XCTAssertEqual(chflags(places, 0), 0)
        XCTAssertEqual(YapTraceFolder(root: root).read("places.json"), .data(Data(try XCTUnwrap(before["places.json"]).utf8)))

        // One whose protection cannot be. Nothing is written without it either, and nothing is left.
        var folder = YapTraceFolder(root: root)
        folder.protect = { _ in throw YapTraceFolder.Failure(code: EPERM) }
        for name in before.keys { XCTAssertEqual(folder.read(name), .unreadable, name) }
        XCTAssertThrowsError(try folder.write(Data("[]".utf8), to: "places.json"))
        XCTAssertEqual(files(), before)

        // One with another name elsewhere is no file of ours, and stays as it is.
        let other = FileManager.default.temporaryDirectory.appendingPathComponent("yap-other-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: other) }
        try Data("{}".utf8).write(to: other)
        XCTAssertEqual(chmod(other.path, 0o644), 0)
        try FileManager.default.linkItem(at: other, to: root.appendingPathComponent("sync.json"))
        XCTAssertEqual(YapTraceFolder(root: root).read("sync.json"), .unreadable)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: other.path)[.posixPermissions] as? Int, 0o644)
    }

    /// As with the iPhone locked, or a file whose protection cannot be put right any more.
    private func setReadable(_ isReadable: Bool, _ names: some Sequence<String>) throws {
        for name in names {
            try FileManager.default.setAttributes(
                [.posixPermissions: isReadable ? 0o600 : 0], ofItemAtPath: root.appendingPathComponent(name).path)
        }
    }

    func testAFileThatCanNoLongerBeReadIsNeitherWrittenOverNorRemoved() async throws {
        let store = filled()
        let mac = Mac()
        await mac.answer([YapTraceSyncResponse(macId: "mac", macName: "Mac", cursor: nine + 90, events: [work("Xcode", 0, 90)])])
        _ = await exchange(store, mac)
        let names = files().keys.filter { !$0.hasPrefix("visits/") }, before = files()
        XCTAssertEqual(Set(names), ["settings.json", "places.json", "forgotten.json", "sync.json", "days/2026-12-23.json"])
        try setReadable(false, names)
        // Everything that writes or removes.
        store.update { $0.showsWorkInAll = true }
        _ = named("Gym", in: store)
        store.setCurrentStay(place("Mitte", 0))
        store.write([place("Spandau", 300, 400)])
        await mac.answer([YapTraceSyncResponse(
            macId: "mac", macName: "Mac", cursor: nine + 500, events: [work("Safari", 100, 500)], forgotten: ["y"])])
        _ = await exchange(store, mac)
        store.prune()
        let forgotten = try XCTUnwrap(store.allEvents.first { $0.place?.label == "Wedding" })
        store.forget(ids: [forgotten.id])
        try setReadable(true, names)
        for name in names { XCTAssertEqual(files()[name], before[name], name) }

        // Yap ends here. What this iPhone noted waited beside its day, and the Mac is asked again.
        let killed = again()
        killed.open()
        XCTAssertTrue(killed.allEvents.contains { $0.place?.label == "Spandau" })
        XCTAssertEqual(killed.request(for: "paired", identity: phone)?.body.cursor, nine + 90)

        // Or it goes on, and what was refused is written now that it can be seen what is there.
        store.open()
        let next = again()
        next.open()
        XCTAssertTrue(next.settings.showsWorkInAll)
        XCTAssertEqual(Set(next.places.map(\.name.label)), ["Office", "Gym"])
        XCTAssertEqual(next.currentStay?.place?.label, "Mitte")
        XCTAssertEqual(Set(next.allEvents.compactMap { $0.place?.label }), ["Mitte", "Spandau"])
        XCTAssertEqual(Set(next.allEvents.compactMap { $0.work?.app }), ["Xcode", "Safari"])
        XCTAssertEqual(next.request(for: "paired", identity: phone)?.body.cursor, nine + 500)
        XCTAssertFalse(files().values.contains { $0.contains("Wedding") })
    }

    func testADayThatCannotBeReadIsNotRemovedWithItsLastEvent() throws {
        let store = makeStore()
        store.open()
        let one = place("Mitte", 0, 60)
        store.write([one])
        let day = "days/2026-12-23.json", before = files()[day]
        XCTAssertNotNil(before)
        try setReadable(false, [day])
        store.forget(ids: [one.id])
        XCTAssertEqual(store.allEvents, [])
        try setReadable(true, [day])
        XCTAssertEqual(files()[day], before)
        // Forgotten all the same, also by another launch, and gone from the disk once it can be.
        let next = again()
        next.open()
        XCTAssertEqual(next.allEvents, [])
        XCTAssertNil(files()[day])
    }

    /// Read before the iPhone was locked, everything is in memory and nothing can be saved.
    func testAVisitWithTheIPhoneLockedSinceSurvivesYapBeingEnded() throws {
        for isEnded in [false, true] {
            try? FileManager.default.removeItem(at: root)
            clock = Clock(nine)
            let store = makeStore(), visits = Visits(), monitor = monitor(store, visits)
            _ = named("Home", in: store)
            _ = named("Gym", .pause, in: store)
            _ = named("Office", in: store)
            store.open()
            func visit(_ label: String, from: Double, to: Double? = nil) {
                visits.onVisit?(.init(
                    name: .named(store.places.first { $0.name.label == label }!.name.id), tokens: ["t-\(label)"],
                    arrived: Date(timeIntervalSince1970: nine + from), left: to.map { Date(timeIntervalSince1970: nine + $0) }))
            }
            visit("Home", from: 10)
            let names = files().keys.filter { $0.hasSuffix(".json") }, before = files()
            try setReadable(false, names)
            clock.advance(1_000)
            visit("Home", from: 10, to: 900)
            clock.advance(100)
            visit("Gym", from: 1_050)
            XCTAssertEqual(monitor.policy, .pause, "a rule does not wait")
            clock.advance(1_000)
            visit("Gym", from: 1_050, to: 2_000)
            XCTAssertEqual(monitor.policy, .record)
            clock.advance(200)
            visit("Office", from: 2_200)
            try setReadable(true, names)
            for name in names { XCTAssertEqual(files()[name], before[name], name) }

            let next = isEnded ? again() : store
            next.open()
            let last = isEnded ? self.monitor(next, Visits()) : monitor
            last.catchUp()
            XCTAssertEqual(next.allEvents.map { $0.place?.label }, ["Home", "Office"], "\(isEnded)")
            XCTAssertEqual(next.allEvents.map(\.end), [nine + 900, nil], "\(isEnded)")
            XCTAssertEqual(next.currentStay?.place?.label, "Office", "\(isEnded)")
            XCTAssertFalse(files().keys.contains { $0.hasPrefix("visits/") })
        }
    }

    /// One old day, one old visit, one old event in the inbox.
    private func aged() throws -> YapTraceStore {
        let store = makeStore()
        store.open()
        store.write([place("Mitte", 0, 60)])
        store.setListensToVisits(true)
        store.hold(YapTraceVisit(name: .unnamed, tokens: ["t"], arrived: clock.date))
        let event = try JSONEncoder().encode(place("Wedding", 100, 200))
        try YapTraceFolder(root: root).write(event, to: "inbox/one.json")
        clock.advance(20 * 86_400)
        return store
    }

    private let oldDay = "days/2026-12-23.json"
    private let broken = Data("[{\"label\":\"Mit".utf8)

    func testNothingUnreadableOrDamagedGoesForBeingOld() throws {
        for isDamaged in [false, true] {
            try? FileManager.default.removeItem(at: root)
            clock = Clock(nine)
            let running = try aged()
            let names = files().keys.filter { $0.contains("/") }
            XCTAssertEqual(names.count, 3)
            if isDamaged { for name in names { try YapTraceFolder(root: root).write(broken, to: name) } }
            let before = files()
            if !isDamaged { try setReadable(false, names) }
            for store in [running, again()] {
                store.prune()
                store.open()
                store.update { $0.showsWorkInAll.toggle() }
                store.prune()
                // It holds nothing up either.
                store.write([place("Pankow", 20 * 86_400 - 60, 20 * 86_400 - 30)])
                XCTAssertEqual(store.allEvents.map { $0.place?.label }, ["Pankow"], "damaged \(isDamaged)")
                XCTAssertNotNil(store.request(for: "m", identity: phone))
                XCTAssertEqual(store.isDamaged, isDamaged)
                store.forget(ids: store.allEvents.map(\.id))
            }
            if !isDamaged { try setReadable(true, names) }
            for name in names { XCTAssertEqual(files()[name], before[name], "\(name), damaged \(isDamaged)") }

            // Once it can be seen what it is, or somebody asks.
            let next = again()
            next.open()
            if isDamaged {
                XCTAssertEqual(Set(files().keys).intersection(names).count, 3)
                next.removeDamaged()
            }
            XCTAssertNil(files()[oldDay])
            XCTAssertFalse(files().keys.contains { $0.hasPrefix("inbox/") })
        }
    }

    func testADayThatIsKeptForLongerAfterAllIsReadBeforeAnythingIsWritten() throws {
        let store = makeStore()
        store.open()
        var long = place("Mitte", 0, 60)
        long.expires = nine + 30 * 86_400
        store.write([long])
        clock.advance(20 * 86_400)
        try setReadable(false, [oldDay])
        store.prune()
        store.update { $0.retentionDays = 30 }
        XCTAssertEqual(store.allEvents, [])
        try setReadable(true, [oldDay])
        // Another event of that day, before anybody has looked at it again.
        var other = place("Wedding", 100, 200)
        other.expires = long.expires
        store.write([other])
        XCTAssertTrue(files()[oldDay]?.contains("Mitte") == true)
        store.open()
        XCTAssertEqual(store.allEvents.map { $0.place?.label }, ["Mitte", "Wedding"])
        let next = again()
        next.open()
        XCTAssertEqual(next.allEvents.map { $0.place?.label }, ["Mitte", "Wedding"])
    }

    func testNothingGoesForBeingOldUnderPrivacyLock() throws {
        let store = try aged()
        let before = files()
        saved.isOn = true
        // One that nobody told, one that somebody told, and one that starts with it.
        let told = again()
        told.setPrivacyLocked(true)
        for store in [store, told, again()] {
            store.prune()
            store.open()
            store.update { $0.showsWorkInAll.toggle() }
            store.update { $0.retentionDays = $0.retentionDays == 7 ? 30 : 7 }
            store.update { $0.retentionDays = 7 }
            XCTAssertEqual(files().filter { $0.key.contains("/") }, before.filter { $0.key.contains("/") })
        }
        // What is asked for still goes, and takes nothing else with it.
        store.forget(ids: ["x"])
        store.forgetMac("m")
        XCTAssertTrue(files()[oldDay]?.contains("Mitte") == true)
        saved.isOn = false
        store.setPrivacyLocked(false)
        store.open()
        XCTAssertFalse(files().keys.contains { $0.contains("/") })
    }

    func testPrivacyLockComingOnWhilePruningRemovesNothing() throws {
        for count in 1...6 {
            try? FileManager.default.removeItem(at: root)
            clock = Clock(nine)
            _ = try aged()
            // Still in its time, so it goes only by mistake.
            try YapTraceFolder(root: root).write(
                JSONEncoder().encode([place("Pankow", 19 * 86_400, 19 * 86_400 + 60)]), to: "days/2027-01-11.json")
            let countdown = Countdown(), clock = clock!
            let store = YapTraceStore(root: root, calendar: calendar, unlockedGeneration: { countdown.isOver() ? nil : 0 }, now: { clock.date })
            countdown.start(count)
            store.open()
            store.prune()
            XCTAssertTrue(files()["days/2027-01-11.json"]?.contains("Pankow") == true, "\(count)")
            if count == 1 { XCTAssertNotNil(files()[oldDay]) }
        }
    }

    private func store(lock: @escaping @Sendable () -> Bool) -> YapTraceStore { store(generation: { lock() ? nil : 0 }) }

    private func store(generation: @escaping @Sendable () -> UInt64?) -> YapTraceStore {
        let clock = clock!
        return YapTraceStore(root: root, calendar: calendar, unlockedGeneration: generation, now: { clock.date })
    }

    func testPrivacyLockComingOnWhileTheInboxIsFiledLeavesItThere() throws {
        _ = makeStore()
        let folder = YapTraceFolder(root: root)
        for (name, label) in [("one", "Wedding"), ("two", "Pankow")] {
            try folder.write(JSONEncoder().encode(place(label, 100, 200)), to: "inbox/\(name).json")
        }
        // It comes on once their day is written, which is right before they go.
        let store = store(lock: { if case .data = folder.read("days/2026-12-23.json") { true } else { false } })
        store.open()
        XCTAssertNotNil(files()["days/2026-12-23.json"])
        XCTAssertEqual(files().keys.filter { $0.hasPrefix("inbox/") }.count, 2)
        // Filed again after it, they are there once.
        let next = again()
        next.open()
        XCTAssertEqual(next.allEvents.compactMap { $0.place?.label }.sorted(), ["Pankow", "Wedding"])
        XCTAssertFalse(files().keys.contains { $0.hasPrefix("inbox/") })
    }

    /// A day still in its time by its name, with something in it that is not.
    func testPrivacyLockComingOnWhileDaysAreSavedLeavesWhatIsOld() throws {
        let day = "days/2026-12-23.json"
        for isEmptied in [true, false] {
            var kept = 0, gone = 0
            for count in 1...12 {
                try? FileManager.default.removeItem(at: root)
                clock = Clock(nine)
                let first = makeStore()
                first.open()
                first.write([place("Mitte", 0, 60)] + (isEmptied ? [] : [place("Pankow", 10_800, 10_860)]))
                let before = files()[day], countdown = Countdown()
                let store = store(lock: { countdown.isOver() })
                store.open()
                store.setCurrentStay(place("Spandau", 7 * 86_400))
                clock.advance(7 * 86_400 + 3_600)
                countdown.start(count)
                store.prune()
                guard countdown.isTold else {
                    XCTAssertFalse(files()[day]?.contains("Mitte") == true)
                    gone += 1
                    continue
                }
                kept += 1
                XCTAssertEqual(files()[day], before, "\(count)")
                // The end of the stay waits with the places.
                store.prune()
                XCTAssertTrue(store.isPrivacyLocked)
                XCTAssertEqual(files()[day], before, "\(count)")
                // Asked for, it goes under the lock as well.
                if count == 2 {
                    store.forget(YapTraceRange(from: nine - 10, to: nine + 70))
                    XCTAssertFalse(files().values.contains { $0.contains("Mitte") })
                }
                let next = again()
                next.open()
                next.prune()
                XCTAssertFalse(files()[day]?.contains("Mitte") == true, "\(count)")
                XCTAssertEqual(files()[day] == nil, isEmptied)
            }
            XCTAssertGreaterThan(kept, 2)
            XCTAssertGreaterThan(gone, 0)
        }
    }

    /// The days as they are when somebody is first told that Privacy Lock is on.
    private final class DaysAtTheLock: @unchecked Sendable {
        private let lock = NSLock()
        private var days: [String: String]?
        var found: [String: String]? { lock.withLock { days } }
        func note(_ now: [String: String]) { lock.withLock { if days == nil { days = now } } }
    }

    /// However late it comes on, no day is written or removed once anybody was told, and nothing that
    /// was there is lost.
    func testNoDayChangesOnceThePrivacyLockIsOn() throws {
        func days() -> [String: String] { files().filter { $0.key.hasPrefix("days/") } }
        func snap(_ ref: String, _ at: Double) -> YapTraceDeviceEvents.Made {
            .init(type: .snap, ref: ref, start: nine + at, end: nine + at)
        }
        let day = 86_400.0, folder = YapTraceFolder(root: root)
        let actions: [(String, (YapTraceStore) throws -> Void)] = [
            ("filing", { store in
                for (id, at) in [("one", 0), ("two", day), ("three", 2 * day)] {
                    try folder.write(JSONEncoder().encode(self.place(id, at + 7_200, at + 7_260)), to: "inbox/\(id).json")
                }
                store.open()
            }),
            ("recording", { $0.write([self.place("one", 7_200, 7_260), self.place("two", day + 7_200, day + 7_260)]) }),
            ("pruning", { store in
                self.clock.advance(7 * day + 3_600)
                store.prune()
            }),
            ("an item that is gone", { $0.reconcile([snap("old", 1), snap("new", 60)], identity: self.phone) }),
            ("a Mac's answer", { store in
                let request = YapTraceSyncRequest(deviceId: "phone", deviceName: "iPhone", deviceClass: .iphone, cursor: 0)
                store.apply(
                    YapTraceSyncResponse(
                        macId: "mac", macName: "Mac Studio", cursor: 1, events: [self.work("Xcode", 60, 600)],
                        forgottenRanges: [YapTraceRange(from: self.nine - 1, to: self.nine + 61)]),
                    to: request, mac: "paired")
            }),
        ]
        for (name, action) in actions {
            var kept = 0, changed = 0
            for count in 1...60 {
                try? FileManager.default.removeItem(at: root)
                clock = Clock(nine)
                let first = makeStore()
                first.open()
                first.write([place("Mitte", 0, 60), place("Pankow", 10_800, 10_860), place("Wedding", day, day + 60)])
                first.reconcile([snap("old", 1), snap("gone", 30)], identity: phone)
                let before = days(), countdown = Countdown(), atTheLock = DaysAtTheLock()
                let store = store(lock: {
                    guard countdown.isOver() else { return false }
                    atTheLock.note(days())
                    return true
                })
                if name != "filing" { store.open() }
                countdown.start(count)
                try action(store)
                guard let found = atTheLock.found else {
                    XCTAssertNotEqual(days(), before, name)
                    changed += 1
                    break
                }
                kept += 1
                XCTAssertEqual(days(), found, "\(name) \(count)")
                // Neither does it by looking again, or by being told.
                store.prune()
                store.open()
                store.setPrivacyLocked(true)
                XCTAssertEqual(days(), found, "\(name) \(count)")
                if name == "filing" {
                    let next = again()
                    next.open()
                    XCTAssertEqual(
                        next.allEvents.compactMap { $0.place?.label }.sorted(),
                        ["Mitte", "Pankow", "Wedding", "one", "three", "two"], "\(count)")
                }
                // Asked for, it goes all the same.
                clock.advance(3_600)
                store.forget(YapTraceRange(from: nine - 10, to: nine + 70))
                XCTAssertFalse(days().values.contains { $0.contains("Mitte") }, "\(name) \(count)")
                XCTAssertTrue(days().values.contains { $0.contains("Wedding") }, "\(name) \(count)")
            }
            XCTAssertGreaterThan(kept, 1, name)
            XCTAssertEqual(changed, 1, name)
        }
    }

    func testAStayEndsWithTheLockAlsoWhenYapEndsUnderIt() throws {
        for isEnded in [false, true] {
            try? FileManager.default.removeItem(at: root)
            clock = Clock(nine)
            saved.isOn = false
            let store = makeStore()
            store.open()
            let office = named("Office", in: store), visits = Visits(), monitor = monitor(store, visits)
            visits.onVisit?(.init(name: .named(office), tokens: ["t"], arrived: clock.date))
            let request = try XCTUnwrap(store.request(for: "m", identity: phone)?.body)
            XCTAssertEqual(request.events.count, 1)
            store.apply(
                YapTraceSyncResponse(
                    macId: "mac", macName: "Mac Studio", cursor: 1),
                to: request, mac: "m")
            clock.advance(600)
            let before = disk()
            XCTAssertNotNil(before["places.json"])
            saved.isOn = true
            store.setPrivacyLocked(true)
            XCTAssertNil(store.currentStay)
            clock.advance(600)
            let next = isEnded ? again() : store
            XCTAssertEqual(disk(), before)
            saved.isOn = false
            next.setPrivacyLocked(false)
            next.open()
            // When the lock came on is written nowhere, and whether it was the first one since cannot be
            // told: all that is known is when the stay was noted.
            let end = nine
            XCTAssertEqual(next.allEvents.map(\.end), [end])
            XCTAssertNil(next.currentStay)
            XCTAssertEqual(next.request(for: "m", identity: phone)?.body.events.map(\.end), [end], "a Mac is told as well")
            withExtendedLifetime(monitor) {}
        }
    }

    /// It came on and went off again, and Yap ended before Trace was told of either.
    func testNoStayGoesOnAcrossALockThatNobodySaw() throws {
        let snaps = [("under", 1_200.0), ("after", 3_700)].map {
            YapTraceDeviceEvents.Made(type: .snap, ref: $0.0, start: nine + $0.1, end: nine + $0.1)
        }
        for way in ["opened", "left", "left before it could be read", "arrived elsewhere", "same launch", "no number"] {
            try? FileManager.default.removeItem(at: root)
            clock = Clock(nine)
            saved = Switch()
            let store = makeStore()
            store.open()
            let office = named("Office", in: store), visits = Visits(), monitor = monitor(store, visits)
            let arrived = clock.date
            visits.onVisit?(.init(name: .named(office), tokens: ["t-Office"], arrived: arrived))
            if way == "no number" {
                // As an earlier Yap had it, with the lock never on.
                let url = root.appendingPathComponent("places.json")
                let text = try String(contentsOf: url, encoding: .utf8)
                XCTAssertTrue(text.contains(#""currentLockGeneration":0,"#))
                try Data(text.replacingOccurrences(of: #""currentLockGeneration":0,"#, with: "").utf8).write(to: url)
            }
            let before = disk()
            clock.advance(600)
            if way != "no number" { saved.isOn = true }
            clock.advance(1_800)
            saved.isOn = false
            XCTAssertEqual(disk(), before, "\(way): nobody saw it, and nothing was written for it")
            clock.advance(1_200)

            let next = way == "same launch" ? store : again(), later = Visits()
            let last = way == "same launch" ? monitor : self.monitor(next, later)
            XCTAssertNil(next.currentStay, way)
            let leaving = YapTraceVisit(name: .named(office), tokens: ["t-Office"], arrived: arrived, left: clock.date)
            switch way {
            case "left": later.onVisit?(leaving)
            case "left before it could be read": next.hold(leaving)
            case "arrived elsewhere": later.onVisit?(.init(name: .unnamed, tokens: ["b"], arrived: clock.date))
            case "same launch": visits.onVisit?(leaving)
            default: break
            }
            next.open()
            last.catchUp()
            XCTAssertNil(way == "arrived elsewhere" ? nil : next.currentStay, way)
            clock.advance(200)
            next.reconcile(snaps, identity: phone)
            let stays = next.allEvents.filter { $0.place?.label == "Office" }
            XCTAssertEqual(stays.map(\.start), [nine], way)
            XCTAssertEqual(stays.map(\.end), [nine], "\(way): over when it was last noted")
            XCTAssertEqual(next.allEvents.compactMap { $0.device?.ref }, way == "no number" ? ["under", "after"] : ["after"], way)
            // Once and for all, and what comes now is noted as ever.
            let since = next.settings.since
            clock.advance(100)
            let third = again(), more = Visits(), another = self.monitor(third, more)
            third.open()
            XCTAssertEqual(third.settings.since, since, way)
            more.onVisit?(.init(name: .area("Mitte", isCity: false), tokens: ["c"], arrived: clock.date))
            clock.advance(100)
            more.onVisit?(.init(name: .area("Mitte", isCity: false), tokens: ["c"], arrived: clock.date - 100, left: clock.date))
            XCTAssertEqual(third.allEvents.last?.place?.label, "Mitte", way)
            XCTAssertEqual(third.allEvents.last?.end, clock.date.timeIntervalSince1970, way)
            withExtendedLifetime(another) {}
        }
    }

    /// One lock came and went with nobody there, and the next one was seen: the stay is not told as going
    /// on until that one.
    func testAStayFromBeforeALockThatNobodySawIsNotOverOnlyWithTheNextOne() throws {
        for way in ["told", "looked", "no number", "cannot be read", "only cannot be read"] {
            try? FileManager.default.removeItem(at: root)
            clock = Clock(nine)
            saved = Switch()
            let isUnreadable = Switch(), saved = saved!
            var store = store(generation: { isUnreadable.isOn ? nil : saved.unlockedGeneration })
            store.update { ($0.isOn, $0.places) = (true, true) }
            store.open()
            let stay = place("Mitte", 0)
            store.write([stay])
            store.setCurrentStay(stay)
            if way == "no number" {
                let url = root.appendingPathComponent("places.json")
                let text = try String(contentsOf: url, encoding: .utf8)
                XCTAssertTrue(text.contains(#""currentLockGeneration":0,"#))
                try Data(text.replacingOccurrences(of: #""currentLockGeneration":0,"#, with: "").utf8).write(to: url)
                store = again()
            } else if way != "only cannot be read" {
                clock.advance(600)
                saved.isOn = true
                clock.advance(600)
                saved.isOn = false
            }
            clock.advance(1_200)
            // Nothing has looked since, and now one is seen.
            let before = disk(), seen = clock.date.timeIntervalSince1970
            let next = way.contains("cannot be read") ? isUnreadable : saved
            next.isOn = true
            if way == "told" { store.setPrivacyLocked(true) } else { XCTAssertTrue(store.isPrivacyLocked) }
            XCTAssertEqual(disk(), before, way)
            clock.advance(600)
            next.isOn = false
            store.setPrivacyLocked(false)
            store.open()
            XCTAssertNil(store.currentStay, way)
            // Settings that could not be read for a moment are no lock: until then it did go on.
            XCTAssertEqual(store.allEvents.map(\.end), [way == "only cannot be read" ? seen : nine], way)
        }
    }

    /// As an earlier Yap left them: whether a lock was on between them cannot be told.
    func testVisitsThatSayNothingOfTheLockAreNotJoined() throws {
        // The second is of the same stay, and says when it began or does not.
        for (arrived, again) in [(nil, 0.0), (nil, nil), (-540.0, -540.0)] as [(Double?, Double?)] {
            for hasLock in [true, false] {
                let what = "\(String(describing: arrived)) \(String(describing: again)) \(hasLock)"
                try? FileManager.default.removeItem(at: root)
                clock = Clock(nine)
                saved = Switch()
                let store = makeStore()
                store.open()
                func at(_ seconds: Double?) -> Date? { seconds.map { Date(timeIntervalSince1970: nine + 600 + $0) } }
                clock.advance(600)
                store.hold(.init(name: .area("Mitte", isCity: false), tokens: ["a"], arrived: at(arrived)))
                clock.advance(600)
                if hasLock { saved.isOn = true }
                clock.advance(600)
                saved.isOn = false
                clock.advance(1_200)
                store.hold(.init(name: .area("Mitte", isCity: false), tokens: ["a"], arrived: at(again), left: clock.date - 10))
                let folder = root.appendingPathComponent("visits")
                let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".json") }
                XCTAssertEqual(names.count, 2)
                for name in names + ["../settings.json"] {
                    let url = folder.appendingPathComponent(name).standardizedFileURL
                    var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
                    XCTAssertNotNil(object.removeValue(forKey: "lockGeneration"), name)
                    object["lockGenerationBefore"] = nil
                    try JSONSerialization.data(withJSONObject: object).write(to: url)
                }
                clock.advance(600)
                let next = self.again(), monitor = monitor(next, Visits())
                next.open()
                monitor.catchUp()
                XCTAssertNil(next.currentStay, what)
                XCTAssertFalse(next.allEvents.contains { $0.end != nine + 600 }, "\(what): \(next.allEvents.map(\.end))")
                XCTAssertEqual(next.allEvents.count, arrived == nil ? 1 : 0, what)
                XCTAssertFalse(files().keys.contains { $0.hasPrefix("visits/") }, what)
            }
        }
    }

    /// The first to look since a lock that nobody saw, and it comes on again right then.
    func testTheLockComingBackOnAsAnUnseenOneIsNoticedWritesNothing() {
        let store = makeStore()
        store.open()
        store.write([place("Mitte", 0, 60)])
        saved.isOn = true
        saved.isOn = false
        let clock = clock!, saved = saved!, isArmed = Switch(), before = disk()
        let next = YapTraceStore(
            root: root, calendar: calendar, unlockedGeneration: { saved.unlockedGeneration },
            now: {
                if isArmed.isOn { saved.isOn = true }
                return clock.date
            })
        isArmed.isOn = true
        XCTAssertFalse(saved.isOn)
        XCTAssertTrue(next.isPrivacyLocked)
        XCTAssertTrue(saved.isOn)
        XCTAssertEqual(next.allEvents, [])
        XCTAssertEqual(disk(), before)
    }

    /// At launch the places could not be read, so `open` is the first to find the stay.
    func testOpeningEndsAStayFromBeforeALockThatNobodySaw() throws {
        let store = makeStore()
        store.open()
        let stay = place("Mitte", 0)
        store.write([stay])
        store.setCurrentStay(stay)
        saved.isOn = true
        saved.isOn = false
        clock.advance(600)
        try setReadable(false, ["places.json"])
        let next = again()
        try setReadable(true, ["places.json"])
        next.open()
        XCTAssertFalse(files()["places.json"]?.contains("Mitte") == true, "before anybody asks for it")
        XCTAssertEqual(next.allEvents.map(\.end), [nine])
    }

    /// Visits that waited, some from before locks that nobody saw and some from after. With the iPhone
    /// locked the settings cannot be read, so the first to hear of the locks is the next launch.
    func testVisitsThatWaitDoNotReachAcrossALockThatNobodySaw() throws {
        for (locks, isReadable) in [(1, true), (1, false), (2, true), (2, false)] {
            let what = "\(locks) \(isReadable)"
            try? FileManager.default.removeItem(at: root)
            clock = Clock(nine)
            saved = Switch()
            var store = makeStore()
            store.open()
            _ = named("Office", in: store)
            if !isReadable {
                try setReadable(false, ["settings.json", "places.json"])
                store = again()
            }
            func at(_ seconds: Double) -> Date { Date(timeIntervalSince1970: nine + seconds) }
            func hold(_ label: String, _ time: Double, from: Double, to: Double? = nil) {
                clock.advance(nine + time - clock.date.timeIntervalSince1970)
                store.hold(.init(name: .area(label, isCity: false), tokens: [label], arrived: at(from), left: to.map(at)))
            }
            hold("Mitte", 600, from: 60, to: 540)
            hold("Pankow", 700, from: 650)
            saved.isOn = true
            saved.isOn = false
            // It was there all the time, and the lock was on and off in between.
            hold("Pankow", 3_000, from: 650, to: 2_990)
            hold("Wedding", 4_000, from: 3_100)
            hold("Wedding", 5_000, from: 3_100, to: 4_900)
            if locks == 2 {
                saved.isOn = true
                saved.isOn = false
            }
            hold("Spandau", 6_000, from: 5_900)
            clock.advance(1_000)
            if !isReadable { try setReadable(true, ["settings.json", "places.json"]) }
            let next = again(), monitor = monitor(next, Visits())
            next.open()
            monitor.catchUp()
            // Since when things could be noted is known for the lock before, and not for the one before that.
            let first = locks == 2 && isReadable ? [] : ["Mitte 60.0 540.0"]
            // Spandau is from after the last one, which was off by the time it was told of.
            let last = locks == 2 ? "Spandau 6000.0 nil" : "Spandau 5900.0 nil"
            XCTAssertEqual(
                next.allEvents.map { "\($0.place?.label ?? "") \($0.start - nine) \($0.end.map { "\($0 - nine)" } ?? "nil")" },
                first + ["Pankow 650.0 700.0", "Wedding 3100.0 4900.0", last], what)
            XCTAssertEqual(next.currentStay?.place?.label, "Spandau", "\(what): the lock was not on since")
            XCTAssertFalse(files().keys.contains { $0.hasPrefix("visits/") })
        }
    }

    /// A visit from before a lock is being filed when the lock comes on, or Yap ends: the stay is over
    /// when it was told of, and not only now.
    func testAVisitFromBeforeALockIsNeverAStayThatGoesOnAfterIt() throws {
        for isLockedAgain in [true, false] {
            var cut = 0
            for count in 1...60 {
                try? FileManager.default.removeItem(at: root)
                clock = Clock(nine)
                saved = Switch()
                let first = makeStore()
                first.open()
                clock.advance(600)
                first.hold(.init(name: .area("Mitte", isCity: false), tokens: ["a"], arrived: clock.date - 540))
                saved.isOn = true
                saved.isOn = false
                clock.advance(3_000)
                // Under the lock nothing on disk changes, so this is also how it is when Yap ends there.
                let countdown = Countdown(), saved = saved!
                let store = store(generation: { countdown.isOver() ? nil : saved.unlockedGeneration })
                countdown.start(count)
                store.open()
                monitor(store, Visits()).catchUp()
                guard countdown.isTold else { break }
                cut += 1
                if isLockedAgain {
                    saved.isOn = true
                    saved.isOn = false
                }
                clock.advance(600)
                let next = again(), visits = Visits(), monitor = monitor(next, visits)
                next.open()
                monitor.catchUp()
                let leaving = YapTraceVisit(
                    name: .area("Mitte", isCity: false), tokens: ["a"], arrived: Date(timeIntervalSince1970: nine + 60), left: clock.date)
                visits.onVisit?(leaving)
                XCTAssertNil(next.currentStay)
                // It was there after the lock as well, and that is another stay.
                let after = next.allEvents.filter { $0.start >= nine + 3_600 }, before = next.allEvents.filter { $0.start < nine + 3_600 }
                XCTAssertLessThanOrEqual(after.count, isLockedAgain ? 0 : 1, "\(isLockedAgain) \(count)")
                XCTAssertLessThanOrEqual(before.count, 1, "\(isLockedAgain) \(count)")
                XCTAssertFalse(before.contains { $0.end != nine + 600 }, "\(isLockedAgain) \(count)")
                if !isLockedAgain { XCTAssertEqual(before.map(\.start), [nine + 60], "\(count)") }
            }
            XCTAssertGreaterThan(cut, 10)
            XCTAssertLessThan(cut, 60)
        }
    }

    /// The service has nothing but this to go by.
    func testTheAppsLockCountGoesUpWithTheLockAndIsTheSameOtherwise() throws {
        let suite = "yap-trace-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let shared = YapSharedStore(
            customContainerURL: root.appendingPathComponent("group", isDirectory: true), customDefaults: defaults,
            enableDarwinNotifications: false)
        var settings = shared.loadSettings()
        let first = settings.privacyLockGeneration
        settings.autoSyncEnabled.toggle()
        XCTAssertTrue(shared.saveSettings(settings))
        XCTAssertEqual(shared.loadSettings().privacyLockGeneration, first)
        settings.privacyLockEnabled = true
        XCTAssertTrue(shared.saveSettings(settings))
        settings.privacyLockEnabled = false
        XCTAssertTrue(shared.saveSettings(settings))
        XCTAssertNotEqual(shared.loadSettings().privacyLockGeneration, first)
    }

    /// Settings that could not be written wait like everything else. Only somebody changing them is let
    /// through.
    func testSettingsThatCouldNotBeWrittenWaitForThePrivacyLock() throws {
        for isTold in [false, true] {
            try? FileManager.default.removeItem(at: root)
            clock = Clock(nine)
            saved = Switch()
            let store = makeStore()
            store.open()
            store.write([place("Mitte", 0, 60)])
            store.setCurrentStay(place("Pankow", 100))
            try setReadable(false, ["settings.json"])
            store.update { $0.neighborhoodNames = true }
            try setReadable(true, ["settings.json"])
            XCTAssertFalse(files()["settings.json"]?.contains(#""neighborhoodNames":true"#) == true)
            clock.advance(600)
            saved.isOn = true
            if isTold { store.setPrivacyLocked(true) }
            let before = disk()
            for _ in 0..<2 {
                store.open()
                store.prune()
                store.removeDamaged()
                XCTAssertEqual(disk(), before, "\(isTold)")
            }
            store.update { $0.showsWorkInAll = true }
            XCTAssertTrue(files()["settings.json"]?.contains(#""showsWorkInAll":true"#) == true, "somebody asked")
            saved.isOn = false
            store.setPrivacyLocked(false)
            store.open()
            XCTAssertTrue(again().settings.neighborhoodNames)
        }
        // And without anything but its going off, also when the lock comes on in the middle of `open`.
        for count in 1...12 {
            try? FileManager.default.removeItem(at: root)
            clock = Clock(nine)
            let countdown = Countdown(), atTheLock = DaysAtTheLock(), disk = disk
            let store = store(lock: {
                guard countdown.isOver() else { return false }
                atTheLock.note(disk())
                return true
            })
            store.update { $0.isOn = true }
            store.open()
            try setReadable(false, ["settings.json"])
            store.update { $0.neighborhoodNames = true }
            try setReadable(true, ["settings.json"])
            countdown.start(count)
            store.open()
            if let found = atTheLock.found { XCTAssertEqual(self.disk(), found, "\(count)") }
            countdown.start(.max)
            store.setPrivacyLocked(false)
            store.open()
            XCTAssertTrue(again().settings.neighborhoodNames, "\(count)")
        }
    }

    /// Whoever is the first to see it, and with a stay going on.
    func testPrivacyLockComingOnWritesNothingAtAll() throws {
        let snap = YapTraceDeviceEvents.Made(type: .snap, ref: "snap", start: nine + 300, end: nine + 300)
        let ways: [(String, (YapTraceStore, Visits) -> Void)] = [
            ("told", { store, _ in store.setPrivacyLocked(true) }),
            ("asked", { store, _ in XCTAssertTrue(store.isPrivacyLocked) }),
            ("read", { store, _ in XCTAssertEqual(store.allEvents, []) }),
            ("opened", { store, _ in store.open() }),
            ("pruned", { store, _ in store.prune() }),
            ("written", { store, _ in store.write([self.place("Pankow", 300, 400)]) }),
            ("made", { store, _ in store.reconcile([snap], identity: self.phone) }),
            ("sent", { store, _ in XCTAssertNil(store.request(for: "m", identity: self.phone)) }),
            ("left", { _, visits in visits.onVisit?(.init(name: .unnamed, tokens: ["a"], arrived: self.clock.date)) }),
        ]
        for (name, look) in ways {
            try? FileManager.default.removeItem(at: root)
            clock = Clock(nine)
            saved.isOn = false
            let store = makeStore()
            store.open()
            let office = named("Office", in: store), visits = Visits(), monitor = monitor(store, visits)
            monitor.apply()
            visits.onVisit?(.init(name: .named(office), tokens: ["t"], arrived: clock.date))
            XCTAssertNotNil(store.currentStay)
            let before = disk()
            XCTAssertTrue(Set(["", "settings.json", "places.json", "days", oldDay, "visits/.on"]).isSubset(of: before.keys), name)
            clock.advance(600)
            saved.isOn = true
            look(store, visits)
            XCTAssertNil(store.currentStay, name)
            XCTAssertEqual(disk(), before, name)
            // Nor later on.
            clock.advance(600)
            store.setPrivacyLocked(true)
            monitor.apply()
            store.open()
            store.prune()
            XCTAssertEqual(disk(), before, name)
            saved.isOn = false
            store.setPrivacyLocked(false)
            store.open()
            XCTAssertEqual(store.allEvents.map(\.end), [nine], name)
        }
    }

    /// However late it comes on in the middle of something, nothing on disk is different after anybody was
    /// told: no day, no place, no setting, no visit.
    func testNothingOnDiskChangesOnceThePrivacyLockIsOn() throws {
        let area = YapTraceVisit.Name.area("Mitte", isCity: false)
        let actions: [(String, (YapTraceStore, YapPlacesMonitor, Visits) -> Void)] = [
            ("it going off", { store, _, _ in store.setPrivacyLocked(false) }),
            ("arriving", { _, _, visits in visits.onVisit?(.init(name: area, tokens: ["a"], arrived: self.clock.date)) }),
            ("filing visits", { _, monitor, _ in monitor.catchUp() }),
            ("naming", { store, _, _ in store.savePlace(YapTracePlaceName(label: "Gym", rev: 1), tokens: ["g"]) }),
            ("a Mac's answer", { store, _, _ in
                let request = YapTraceSyncRequest(deviceId: "phone", deviceName: "iPhone", deviceClass: .iphone, cursor: 0)
                store.apply(
                    YapTraceSyncResponse(
                        macId: "mac", macName: "Mac Studio", cursor: 1, events: [self.work("Xcode", 60, 600)],
                        forgottenRanges: [YapTraceRange(from: self.nine - 1, to: self.nine + 61)],
                        places: [YapTracePlaceName(label: "Library", rev: self.nine)]),
                    to: request, mac: "paired")
            }),
        ]
        for (name, action) in actions {
            var cut = 0
            for count in 1...60 {
                try? FileManager.default.removeItem(at: root)
                clock = Clock(nine)
                let countdown = Countdown(), atTheLock = DaysAtTheLock(), disk = disk
                let store = store(lock: {
                    guard countdown.isOver() else { return false }
                    atTheLock.note(disk())
                    return true
                })
                store.update { ($0.isOn, $0.places) = (true, true) }
                store.open()
                let office = named("Office", in: store), visits = Visits(), monitor = monitor(store, visits)
                monitor.catchUp()
                visits.onVisit?(.init(name: .named(office), tokens: ["t"], arrived: clock.date))
                XCTAssertNotNil(store.currentStay)
                clock.advance(600)
                if name == "it going off" { store.setPrivacyLocked(true) }
                if name == "filing visits" {
                    store.hold(.init(name: area, tokens: ["a"], arrived: clock.date, left: clock.date + 60))
                    store.hold(.init(name: .unnamed, tokens: ["b"], arrived: clock.date + 120))
                }
                clock.advance(600)
                countdown.start(count)
                action(store, monitor, visits)
                guard let found = atTheLock.found else { break }
                cut += 1
                XCTAssertEqual(self.disk(), found, "\(name) \(count)")
                XCTAssertTrue(store.isPrivacyLocked)
                XCTAssertEqual(self.disk(), found, "\(name) \(count)")
            }
            XCTAssertGreaterThan(cut, 1, name)
            XCTAssertLessThan(cut, 60, name)
        }
    }

    /// What waits in the inbox is none of the business of forgetting something else.
    func testForgettingUnderPrivacyLockWritesNothingElse() throws {
        let day = 86_400.0, folder = YapTraceFolder(root: root), clinic = "days/2026-12-24.json"
        let asks: [(String, (YapTraceStore, String) -> Void)] = [
            ("an event", { store, id in store.forget(ids: [id]) }),
            ("a stretch", { store, _ in store.forget(YapTraceRange(from: self.nine - 10, to: self.nine + 70)) }),
            ("a Mac", { store, _ in store.forgetMac("m") }),
        ]
        for (name, ask) in asks {
            for seenBy in ["nobody", "the store", "a new launch"] {
                let what = "\(name), \(seenBy)"
                try? FileManager.default.removeItem(at: root)
                clock = Clock(nine)
                saved.isOn = false
                let first = makeStore()
                first.open()
                var gone = place("Mitte", 0, 60)
                if name == "a Mac" {
                    gone = work("Mitte", 0, 60)
                    let request = try XCTUnwrap(first.request(for: "m", identity: phone)?.body)
                    first.apply(
                        YapTraceSyncResponse(macId: "mac", macName: "Mac Studio", cursor: 1, events: [gone]), to: request, mac: "m")
                }
                first.write([place("Pankow", 10_800, 10_860), place("Wedding", day, day + 60)] + (name == "a Mac" ? [] : [gone]))
                // One for the same day, one for a day there is, one for a day there is not.
                for (id, at) in [("same", 7_200), ("other", day + 7_200), ("none", 2 * day)] {
                    try folder.write(JSONEncoder().encode(place(id, at, at + 60)), to: "inbox/\(id).json")
                }
                clock.advance(3 * day)
                saved.isOn = true
                let store = seenBy == "a new launch" ? again() : first
                if seenBy == "the store" { store.setPrivacyLocked(true) }
                let before = disk()
                ask(store, gone.id)
                let after = disk()
                XCTAssertFalse(files().values.contains { $0.contains("Mitte") }, what)
                XCTAssertTrue(files()[oldDay]?.contains("Pankow") == true, what)
                XCTAssertFalse(files()[oldDay]?.contains("same") == true, what)
                XCTAssertNotNil(before[clinic])
                // Only the day it was in, and the list of what was forgotten or whom.
                let changed = Set(before.keys).union(after.keys).filter { before[$0] != after[$0] }
                XCTAssertEqual(Set(changed), ["", "days", oldDay, name == "a Mac" ? "sync.json" : "forgotten.json"], what)

                // Off again, what waited is filed.
                saved.isOn = false
                store.setPrivacyLocked(false)
                store.open()
                XCTAssertEqual(
                    store.allEvents.compactMap { $0.place?.label }, ["same", "Pankow", "Wedding", "other", "none"], what)
                XCTAssertFalse(files().keys.contains { $0.hasPrefix("inbox/") }, what)
            }
        }
    }

    func testForgettingUnderPrivacyLockTakesWhatWaitsToo() throws {
        _ = makeStore()
        let folder = YapTraceFolder(root: root), gone = place("Mitte", 0, 60)
        try folder.write(JSONEncoder().encode(gone), to: "inbox/one.json")
        try folder.write(JSONEncoder().encode(place("Pankow", 100, 200)), to: "inbox/two.json")
        let before = files()
        saved.isOn = true
        again().forget(ids: [gone.id])
        XCTAssertNil(files()["inbox/one.json"])
        XCTAssertEqual(files()["inbox/two.json"], before["inbox/two.json"])
        XCTAssertFalse(files().keys.contains { $0.hasPrefix("days/") })
    }

    /// Whenever it comes on while something is being forgotten, nothing gets into a day after it.
    func testPrivacyLockComingOnWhileForgettingWritesNothingElse() throws {
        var told = 0
        for count in 1...30 {
            try? FileManager.default.removeItem(at: root)
            clock = Clock(nine)
            let first = makeStore()
            first.open()
            let gone = place("Mitte", 0, 60)
            first.write([gone, place("Pankow", 10_800, 10_860)])
            let countdown = Countdown(), atTheLock = DaysAtTheLock(), list = files
            let store = store(lock: {
                guard countdown.isOver() else { return false }
                atTheLock.note(list().filter { $0.key.hasPrefix("days/") })
                return true
            })
            store.open()
            try YapTraceFolder(root: root).write(JSONEncoder().encode(place("same", 7_200, 7_260)), to: "inbox/one.json")
            countdown.start(count)
            store.forget(ids: [gone.id])
            XCTAssertFalse(files().values.contains { $0.contains("Mitte") }, "\(count)")
            XCTAssertTrue(files()[oldDay]?.contains("Pankow") == true, "\(count)")
            guard let found = atTheLock.found else { continue }
            told += 1
            XCTAssertEqual(files()[oldDay]?.contains("same"), found[oldDay]?.contains("same"), "\(count)")
            XCTAssertTrue(files().values.contains { $0.contains("same") }, "\(count)")
        }
        XCTAssertGreaterThan(told, 3)
    }

    func testTheEndOfAStayIsNotLostWhenTheLockComesBackOn() throws {
        var cut = 0
        for count in 1...12 {
            try? FileManager.default.removeItem(at: root)
            clock = Clock(nine)
            let countdown = Countdown(), store = store(lock: { countdown.isOver() })
            store.update { ($0.isOn, $0.places) = (true, true) }
            store.open()
            let stay = place("Mitte", 0)
            store.write([stay])
            store.setCurrentStay(stay)
            clock.advance(600)
            // Told before it is saved.
            let before = files().filter { $0.key.hasPrefix("days/") }
            XCTAssertEqual(before.count, 1)
            store.setPrivacyLocked(true)
            XCTAssertEqual(files().filter { $0.key.hasPrefix("days/") }, before)
            clock.advance(600)
            countdown.start(count)
            store.setPrivacyLocked(false)
            store.open()
            if countdown.isTold { cut += 1 }
            clock.advance(600)
            store.setPrivacyLocked(true)
            countdown.start(.max)
            store.setPrivacyLocked(false)
            store.open()
            XCTAssertEqual(store.allEvents.map(\.end), [nine + 600], "\(count)")
            XCTAssertNil(store.currentStay)
        }
        XCTAssertGreaterThan(cut, 2)
    }

    func testGoingToSessionLeavesWhatCannotBeReadOrIsDamaged() async throws {
        for isDamaged in [false, true] {
            try? FileManager.default.removeItem(at: root)
            let store = filled()
            _ = await exchange(store, Mac())
            let event = try JSONEncoder().encode(place("Wedding", 100, 200))
            try YapTraceFolder(root: root).write(event, to: "inbox/one.json")
            let names = files().keys.filter { !["settings.json", "places.json"].contains($0) }
            XCTAssertEqual(Set(names.map { $0.split(separator: "/")[0] }), ["days", "inbox", "visits", "forgotten.json", "sync.json"])
            if isDamaged { for name in names { try YapTraceFolder(root: root).write(broken, to: name) } }
            let before = files()
            if !isDamaged { try setReadable(false, names) }
            store.update { $0.retentionDays = 0 }
            store.open()
            XCTAssertFalse(store.listensToVisits, "also with something left in the folder")
            XCTAssertFalse(again().listensToVisits)
            if !isDamaged { try setReadable(true, names) }
            for name in names { XCTAssertEqual(files()[name], before[name], "\(name), damaged \(isDamaged)") }
            // It goes once it can be read, or when somebody asks.
            store.open()
            if isDamaged {
                XCTAssertTrue(store.isDamaged)
                for name in names { XCTAssertEqual(files()[name], before[name], name) }
                store.removeDamaged()
                store.open()
            }
            XCTAssertEqual(files().keys.sorted(), ["places.json", "settings.json"], "damaged \(isDamaged)")
            store.update { $0.retentionDays = 7 }
            store.setListensToVisits(true)
            XCTAssertTrue(store.listensToVisits)
        }
    }

    func testGoingToSessionUnderPrivacyLockRemovesNothingUntilItIsOff() throws {
        for isForgotten in [false, true] {
            try? FileManager.default.removeItem(at: root)
            clock = Clock(nine)
            saved.isOn = false
            let store = filled(), before = files()
            clock.advance(600)
            saved.isOn = true
            // Nobody told the store: it has to look for itself.
            store.update { $0.retentionDays = 0 }
            for (name, text) in before where name.contains("/") || name == "forgotten.json" { XCTAssertEqual(files()[name], text, name) }
            XCTAssertFalse(store.listensToVisits)
            XCTAssertEqual(store.allEvents, [])
            if isForgotten {
                store.forgetAll()
                XCTAssertFalse(files().values.contains { $0.contains("Mitte") }, "asked for, it goes at once")
                store.update { $0.retentionDays = 7 }
            }
            saved.isOn = false
            store.setPrivacyLocked(false)
            store.open()
            XCTAssertEqual(store.allEvents, [])
            XCTAssertFalse(files().values.contains { $0.contains("Mitte") })
            if !isForgotten { XCTAssertEqual(files().keys.sorted(), ["places.json", "settings.json"]) }
        }
    }

    func testSwitchingPlacesOffLeavesAVisitThatCannotBeRead() throws {
        for isLocked in [false, true] {
            try? FileManager.default.removeItem(at: root)
            clock = Clock(nine)
            saved.isOn = false
            let store = filled()
            store.hold(YapTraceVisit(name: .unnamed, tokens: ["second"], arrived: clock.date))
            let visits = files().filter { $0.key.hasPrefix("visits/") }
            let stuck = try XCTUnwrap(visits.keys.min())
            try setReadable(false, [stuck])
            saved.isOn = isLocked
            store.update { $0.places = false }
            XCTAssertFalse(store.listensToVisits)
            try setReadable(true, [stuck])
            XCTAssertEqual(files()[stuck], visits[stuck])
            XCTAssertEqual(files().keys.filter { visits.keys.contains($0) }.count, isLocked ? 2 : 1)
            saved.isOn = false
            store.setPrivacyLocked(false)
            store.open()
            XCTAssertFalse(files().keys.contains { $0.hasPrefix("visits/") })
        }
    }

    /// Whether a launch with the iPhone locked would listen to visits.
    private func listensWhenLocked() throws -> Bool {
        let names = ["settings.json", "places.json"].filter { files()[$0] != nil }
        try setReadable(false, names)
        defer { try? setReadable(true, names) }
        let visits = Visits(), monitor = monitor(again(), visits)
        return withExtendedLifetime(monitor) { visits.isRunning }
    }

    func testVisitsAreListenedToWithTheIPhoneLockedOnlyWhereItSaysSo() throws {
        let visits = root.appendingPathComponent("visits"), mark = visits.appendingPathComponent(".on")
        func setMode(_ mode: Int, _ url: URL) throws {
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        }
        let store = makeStore()
        _ = named("Office", in: store)
        XCTAssertFalse(try listensWhenLocked(), "nobody has listened yet")
        store.hold(YapTraceVisit(name: .unnamed, tokens: ["t"], arrived: clock.date))
        XCTAssertFalse(try listensWhenLocked(), "a visit that waits is no leave to listen")

        // The mark cannot be made.
        try setMode(0o500, visits)
        store.setListensToVisits(true)
        XCTAssertFalse(store.listensToVisits)
        XCTAssertFalse(try listensWhenLocked())
        try setMode(0o700, visits)
        store.setListensToVisits(true)
        XCTAssertTrue(try listensWhenLocked())

        // It is not as it was made.
        try setMode(0, mark)
        XCTAssertFalse(try listensWhenLocked())
        try setMode(0o600, mark)
        try Data("x".utf8).write(to: mark)
        XCTAssertFalse(try listensWhenLocked())
        try FileManager.default.removeItem(at: mark)
        XCTAssertFalse(try listensWhenLocked())
        try FileManager.default.createSymbolicLink(at: mark, withDestinationURL: root.appendingPathComponent("settings.json"))
        XCTAssertFalse(try listensWhenLocked())
        try FileManager.default.removeItem(at: mark)
        try FileManager.default.createDirectory(at: mark, withIntermediateDirectories: false)
        XCTAssertFalse(try listensWhenLocked())
    }

    /// It can be neither removed nor changed then, so it must not count, or it would for good.
    func testAMarkThatIsKeptFromBeingRemovedIsNone() throws {
        let mark = root.appendingPathComponent("visits/.on"), folder = YapTraceFolder(root: root)
        defer { chflags(mark.path, 0) }
        for flag in [UF_IMMUTABLE, UF_APPEND] {
            let store = makeStore()
            _ = named("Office", in: store)
            store.setListensToVisits(true)
            XCTAssertTrue(folder.isMarked("visits/.on"))
            XCTAssertTrue(try listensWhenLocked())
            XCTAssertEqual(chflags(mark.path, UInt32(flag)), 0)
            XCTAssertFalse(folder.isMarked("visits/.on"))
            XCTAssertFalse(try listensWhenLocked())
            store.update { $0.places = false }
            XCTAssertTrue(FileManager.default.fileExists(atPath: mark.path))
            XCTAssertEqual(try mode("visits/.on"), 0o600, "it is as it was")
            XCTAssertFalse(store.listensToVisits)
            XCTAssertFalse(try listensWhenLocked())
            // It goes as soon as it can.
            XCTAssertEqual(chflags(mark.path, 0), 0)
            store.open()
            XCTAssertFalse(FileManager.default.fileExists(atPath: mark.path))
        }
    }

    func testTakingTheMarkAwaySaysWhetherThereIsNone() throws {
        let folder = YapTraceFolder(root: root)
        XCTAssertTrue(folder.unmark("visits/.on"))
        try folder.write(Data(), to: "visits/.on")
        XCTAssertTrue(folder.isMarked("visits/.on"))
        XCTAssertTrue(folder.unmark("visits/.on"))
        XCTAssertFalse(folder.isMarked("visits/.on"))
    }

    /// Leave was taken away in the iPhone's Settings: Places is still on, and nobody listens.
    func testWithoutLeaveTheMarkGoesAlsoWhenAVisitHasToStay() throws {
        let store = filled(), visits = Visits(), monitor = monitor(store, visits)
        store.hold(YapTraceVisit(name: .unnamed, tokens: ["t"], arrived: clock.date))
        XCTAssertTrue(store.listensToVisits)
        let waiting = files().keys.filter { $0.hasPrefix("visits/") }
        XCTAssertFalse(waiting.isEmpty)
        try setReadable(false, waiting)
        visits.access = .denied
        monitor.apply()
        XCTAssertFalse(store.listensToVisits)
        XCTAssertFalse(try listensWhenLocked())
        try setReadable(true, waiting)
        XCTAssertEqual(files().keys.filter { $0.hasPrefix("visits/") }, waiting)
    }

    func testNothingThatFailsKeepsVisitsListenedToOncePlacesIsOff() throws {
        let visits = root.appendingPathComponent("visits")
        for failure in ["none", "folder", "settings", "privacy lock"] {
            try? FileManager.default.removeItem(at: root)
            clock = Clock(nine)
            saved.isOn = false
            let store = filled()
            store.setListensToVisits(true)
            XCTAssertTrue(try listensWhenLocked(), failure)
            switch failure {
            // Nothing in it can be added or removed.
            case "folder": try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: visits.path)
            // It still says that Places is on.
            case "settings": try setReadable(false, ["settings.json"])
            case "privacy lock": saved.isOn = true
            default: break
            }
            store.update { $0.places = false }
            XCTAssertFalse(store.listensToVisits, failure)
            saved.isOn = false
            XCTAssertFalse(try listensWhenLocked(), failure)
            if failure == "folder" { try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: visits.path) }
            // On again, it is said again.
            try setReadable(true, ["settings.json"])
            store.setPrivacyLocked(false)
            store.update { $0.places = true }
            store.setListensToVisits(true)
            XCTAssertTrue(try listensWhenLocked(), failure)
        }
    }

    // MARK: Damage

    func testADamagedFileIsNeitherTakenForEmptyNorWrittenOver() throws {
        let broken = Data(#"{"places":[{"name":{"label":"Off"#.utf8)
        for kind in ["settings.json", "places.json", "forgotten.json", "sync.json", "days", "inbox", "visits"] {
            try? FileManager.default.removeItem(at: root)
            clock = Clock(nine)
            _ = filled()
            let folder = YapTraceFolder(root: root)
            try folder.write(Data("{}".utf8), to: "sync.json")
            try folder.write(Data("{}".utf8), to: "inbox/one.json")
            let name = try XCTUnwrap(files().keys.first { $0 == kind || $0.hasPrefix(kind + "/") }, kind)
            for left in files().keys where left == "inbox/one.json" && kind != "inbox" { folder.remove(left) }
            try folder.write(broken, to: name)
            let before = files()

            clock.advance(600)
            let store = again(), visits = Visits(), monitor = monitor(store, visits)
            store.open()
            monitor.catchUp()
            XCTAssertTrue(store.isDamaged, kind)
            // Everything that writes.
            store.update { $0.showsWorkInAll = true }
            store.savePlace(YapTracePlaceName(label: "Gym", rev: 1), tokens: ["g"])
            store.write([place("Spandau", 300, 400)])
            store.reconcile([.init(type: .snap, ref: "snap", start: nine + 500, end: nine + 500)], identity: phone)
            store.forget(ids: ["y"])
            visits.onVisit?(.init(name: .unnamed, tokens: ["a"], arrived: clock.date))
            store.prune()
            store.forgetMac("m")
            XCTAssertEqual(files()[name], before[name], "\(kind) is as it was")
            if !["inbox", "visits"].contains(kind) {
                XCTAssertNil(store.request(for: "m", identity: phone), kind)
                XCTAssertFalse(store.allEvents.contains { $0.device != nil }, kind)
            }
            // Where nobody knows the rules, nobody listens.
            if ["settings.json", "places.json"].contains(kind) {
                XCTAssertFalse(visits.isRunning, kind)
                XCTAssertFalse(store.awaitsVisits, kind)
            }

            // Another launch says the same. Asked to, it goes, and Trace works again.
            let next = again()
            next.open()
            if ["inbox", "visits"].contains(kind) { self.monitor(next, Visits()).catchUp() }
            XCTAssertTrue(next.isDamaged, kind)
            next.removeDamaged()
            XCTAssertFalse(next.isDamaged, kind)
            XCTAssertFalse(files().values.contains(String(decoding: broken, as: UTF8.self)), kind)
            XCTAssertEqual(next.settings.isOn, kind != "settings.json")
            XCTAssertEqual(next.places.contains { $0.name.label == "Office" }, kind != "places.json", kind)
            next.update { $0.isOn = true }
            next.write([place("Pankow", 700, 800)])
            XCTAssertTrue(next.allEvents.contains { $0.place?.label == "Pankow" }, kind)
            XCTAssertTrue(files().contains { $0.key.hasPrefix("days/") && $0.value.contains("Pankow") }, kind)
        }
    }

    func testAFileDamagedWhileYapRunsIsNotWrittenOverEither() throws {
        let store = filled()
        let broken = Data("{\"isOn\":tr".utf8)
        let names = files().keys.filter { !$0.hasPrefix("visits/") }
        for name in names { try YapTraceFolder(root: root).write(broken, to: name) }
        store.update { $0.showsWorkInAll = true }
        _ = named("Gym", in: store)
        store.write([place("Spandau", 300, 400)])
        store.forget(ids: ["y"])
        for name in names { XCTAssertEqual(files()[name], String(decoding: broken, as: UTF8.self), name) }
        // What was read before is still there, and is saved once the way is free.
        store.removeDamaged()
        let next = again()
        next.open()
        XCTAssertFalse(next.isDamaged)
        XCTAssertTrue(next.settings.isOn)
        XCTAssertEqual(next.places.map(\.name.label), ["Office", "Gym"])
        XCTAssertEqual(next.allEvents.map { $0.place?.label }, ["Mitte", "Wedding", "Spandau"])
    }

    func testForgettingAllTakesWhatIsDamagedAndLeavesThePlaces() throws {
        for isLocked in [false, true] {
            try? FileManager.default.removeItem(at: root)
            saved.isOn = false
            _ = filled()
            let folder = YapTraceFolder(root: root), broken = Data("[{\"label\":\"Mitte".utf8)
            for name in ["days/2026-12-23.json", "forgotten.json", "places.json"] { try folder.write(broken, to: name) }
            clock.advance(600)
            saved.isOn = isLocked
            let store = again()
            store.forgetAll()
            XCTAssertEqual(files().filter { $0.value.contains("Mitte") }.map(\.key), ["places.json"], "locked \(isLocked)")
            XCTAssertFalse(files().keys.contains { $0.hasPrefix("visits/") })
            XCTAssertEqual(store.allEvents, [])
        }
    }

    func testAFileThatIsNotThereStartsEmpty() {
        let store = makeStore()
        store.open()
        XCTAssertFalse(store.isDamaged)
        XCTAssertTrue(store.isReadable)
        store.write([place("Mitte", 0, 60)])
        XCTAssertEqual(store.allEvents.count, 1)
    }

    // MARK: Privacy Lock

    func testVisitsThatWaitAreNotTouchedUnderPrivacyLock() throws {
        let store = makeStore()
        let clinic = named("Clinic", .never, in: store)
        _ = named("Office", in: store)
        store.setListensToVisits(true)
        clock.advance(600)
        store.hold(.init(
            name: .unnamed, tokens: ["t-Office"], arrived: Date(timeIntervalSince1970: nine + 60),
            left: Date(timeIntervalSince1970: nine + 500)))
        store.hold(.init(name: .unnamed, tokens: ["x"], arrived: Date(timeIntervalSince1970: nine + 550)))
        store.hold(.init(name: .unnamed, tokens: ["t-Clinic"], arrived: Date(timeIntervalSince1970: nine + 590)))
        let before = files()
        XCTAssertEqual(before.keys.filter { $0.hasPrefix("visits/") }.count, 3)

        // Saved as on, whether or not anybody has told the store, in this launch or the next.
        saved.isOn = true
        clock.advance(100)
        let told = again()
        told.setPrivacyLocked(true)
        for store in [store, told, again()] {
            store.fileHeldVisits { _ in XCTFail("read under Privacy Lock") }
            let visits = Visits(), monitor = monitor(store, visits)
            store.open()
            monitor.catchUp()
            store.prune()
            XCTAssertFalse(visits.isRunning)
            XCTAssertEqual(files(), before)
        }

        // Off again, they are filed for the time before it came on, and for none after that.
        clock.advance(3_000)
        saved.isOn = false
        store.setPrivacyLocked(false)
        store.open()
        let visits = Visits(), monitor = monitor(store, visits)
        monitor.catchUp()
        XCTAssertFalse(files().keys.contains { $0.hasPrefix("visits/") })
        XCTAssertEqual(store.allEvents.map { $0.place?.label }, ["Office", YapPlacesMonitor.unnamed])
        XCTAssertEqual(store.allEvents.map(\.start), [nine + 60, nine + 550])
        XCTAssertEqual(store.allEvents.map(\.end), [nine + 500, nine + 590])
        XCTAssertNil(store.currentStay)
        XCTAssertEqual(monitor.policy, .never, "still at the clinic, as far as anybody knows")
        XCTAssertFalse(files().filter { $0.key != "places.json" }.values.contains { $0.contains(clinic) })
    }

    func testAStayThatWaitedEndsWhenItWasLastToldOfAndNotUnderTheLock() {
        let store = makeStore()
        store.setListensToVisits(true)
        clock.advance(600)
        let arrived = Date(timeIntervalSince1970: nine + 60)
        store.hold(.init(name: .unnamed, tokens: ["x"], arrived: arrived))
        saved.isOn = true
        store.setPrivacyLocked(true)
        clock.advance(3_000)
        saved.isOn = false
        store.setPrivacyLocked(false)
        // Told of since: it was left while the lock was on, which is nobody's business.
        clock.advance(100)
        store.hold(.init(name: .unnamed, tokens: ["x"], arrived: arrived, left: Date(timeIntervalSince1970: nine + 2_000)))
        store.open()
        let monitor = monitor(store, Visits())
        monitor.catchUp()
        XCTAssertEqual(store.allEvents.map(\.start), [nine + 60])
        XCTAssertEqual(store.allEvents.map(\.end), [nine + 600])
        XCTAssertNil(store.currentStay)
    }

    /// Whenever it comes on, a visit was filed and removed, or it is still there. The one it came on for
    /// may be both, and is filed again.
    func testPrivacyLockComingOnWhileVisitsAreFiledLosesNone() throws {
        var filed: Set<Int> = []
        for count in 1...12 {
            try? FileManager.default.removeItem(at: root)
            let countdown = Countdown(), clock = clock!
            let store = YapTraceStore(root: root, calendar: calendar, unlockedGeneration: { countdown.isOver() ? nil : 0 }, now: { clock.date })
            store.update { ($0.isOn, $0.places) = (true, true) }
            for index in 0..<3 { store.hold(.init(name: .unnamed, tokens: ["\(index)"])) }
            countdown.start(count)
            var seen: [String] = []
            store.fileHeldVisits { seen += $0.visit.tokens }
            let left = files().filter { $0.key.hasPrefix("visits/") }.values
            for token in ["0", "1", "2"] {
                let isLeft = left.contains { $0.contains("[\"\(token)\"]") }
                XCTAssertTrue(isLeft || seen.contains(token), "\(count)")
                if isLeft, seen.contains(token) { XCTAssertEqual(token, seen.last, "\(count)") }
            }
            filed.insert(seen.count)
        }
        XCTAssertEqual(filed, [0, 1, 2, 3])
    }

    /// The same with what notes them: one that was not noted because the lock came on is filed after it.
    func testAVisitThatThePrivacyLockCutShortIsFiledAfterIt() throws {
        var cut = 0
        for isOpen in [true, false] {
            for count in 1...40 {
                try? FileManager.default.removeItem(at: root)
                clock = Clock(nine)
                func events() -> [String: String] { files().filter { $0.key.hasPrefix("days/") || $0.key.hasPrefix("inbox/") } }
                let countdown = Countdown(), atTheLock = DaysAtTheLock()
                let store = store(lock: {
                    guard countdown.isOver() else { return false }
                    atTheLock.note(events())
                    return true
                })
                store.update { ($0.isOn, $0.places) = (true, true) }
                if isOpen { store.open() }
                store.hold(.init(name: .area("Mitte", isCity: false), tokens: ["a"], arrived: clock.date, left: clock.date + 600))
                store.hold(.init(name: .area("Pankow", isCity: false), tokens: ["b"], arrived: clock.date + 1_200, left: clock.date + 1_800))
                clock.advance(3_600)
                let monitor = monitor(store, Visits())
                countdown.start(count)
                monitor.catchUp()
                let isCut = countdown.isTold
                if isCut { XCTAssertEqual(events(), atTheLock.found, "\(isOpen) \(count)") }
                store.setPrivacyLocked(true)
                countdown.start(.max)
                store.setPrivacyLocked(false)
                store.open()
                monitor.catchUp()
                XCTAssertEqual(store.allEvents.compactMap { $0.place?.label }, ["Mitte", "Pankow"], "\(isOpen) \(count)")
                XCTAssertFalse(files().keys.contains { $0.hasPrefix("visits/") })
                if isCut { cut += 1 }
            }
        }
        XCTAssertGreaterThan(cut, 10)
    }

    /// An arrival that it came on for, waiting or just told of, is one stay that ended with it.
    func testAnArrivalThatThePrivacyLockCutShortIsOneStayAndEnds() throws {
        for isHeld in [true, false] {
            var cut = 0
            for count in 1...40 {
                try? FileManager.default.removeItem(at: root)
                clock = Clock(nine)
                let countdown = Countdown(), store = store(lock: { countdown.isOver() })
                store.update { ($0.isOn, $0.places) = (true, true) }
                store.open()
                let visits = Visits(), monitor = monitor(store, visits)
                monitor.catchUp()
                let arrival = YapTraceVisit(name: .area("Mitte", isCity: false), tokens: ["a"], arrived: clock.date)
                if isHeld { store.hold(arrival) }
                countdown.start(count)
                if isHeld { monitor.catchUp() } else { visits.onVisit?(arrival) }
                guard countdown.isTold else { continue }
                cut += 1
                store.setPrivacyLocked(true)
                monitor.apply()
                clock.advance(600)
                countdown.start(.max)
                store.setPrivacyLocked(false)
                store.open()
                monitor.catchUp()
                let what = "\(isHeld) \(count)"
                XCTAssertLessThanOrEqual(store.allEvents.count, 1, what)
                if isHeld { XCTAssertEqual(store.allEvents.count, 1, what) }
                XCTAssertFalse(store.allEvents.contains { $0.end != nine }, what)
                XCTAssertNil(store.currentStay, what)
            }
            XCTAssertGreaterThan(cut, 5)
        }
    }

    func testPrivacyLockComingOnInTheMiddleOfAVisitLeavesTheDaysAndTheVisit() {
        let store = makeStore()
        store.open()
        store.write([place("Mitte", 0, 60)])
        store.hold(.init(name: .unnamed, tokens: ["a"], arrived: clock.date))
        let before = files()
        store.fileHeldVisits { _ in
            saved.isOn = true
            store.write([place("Pankow", 100, 200)])
        }
        XCTAssertEqual(files(), before)
        XCTAssertTrue(store.isPrivacyLocked)
        XCTAssertEqual(files(), before)
    }

    func testPrivacyLockEmptiesMemoryAndStopsEveryWrite() throws {
        let store = makeStore()
        store.open()
        let office = named("Office", in: store)
        let visits = Visits(), monitor = monitor(store, visits)
        visits.onVisit?(.init(name: .named(office), tokens: ["t"], arrived: Date(timeIntervalSince1970: nine)))
        clock.advance(600)
        saved.isOn = true
        store.setPrivacyLocked(true)
        monitor.apply()
        XCTAssertEqual(store.allEvents, [])
        XCTAssertEqual(store.places, [])
        XCTAssertNil(store.currentStay)
        XCTAssertFalse(visits.isRunning)
        XCTAssertFalse(store.awaitsVisits)

        // Not one byte, whoever asks.
        let before = files()
        let snap = YapTraceDeviceEvents.Made(type: .snap, ref: "snap", start: nine + 700, end: nine + 700)
        func everything(_ store: YapTraceStore, _ monitor: YapPlacesMonitor, _ visits: Visits) {
            store.open()
            store.write([place("Mitte", 700)])
            store.reconcile([snap], identity: phone)
            store.savePlace(YapTracePlaceName(label: "Gym", rev: 1), tokens: ["g"])
            store.setCurrentStay(place("Mitte", 700))
            store.setQuiet(from: nine)
            store.hold(YapTraceVisit(name: .unnamed, tokens: ["t"]))
            monitor.apply()
            monitor.catchUp()
            visits.onVisit?(.init(name: .named(office), tokens: ["t"], arrived: Date(timeIntervalSince1970: nine + 700)))
            visits.here = .init(name: .unnamed, tokens: ["a"])
            monitor.nameHere(YapTracePlaceName(label: "Gym", rev: 1)) { XCTAssertFalse($0) }
            store.prune()
            XCTAssertNil(store.request(for: "m", identity: phone))
            XCTAssertFalse(visits.isRunning)
            XCTAssertEqual(visits.asked, 0)
            XCTAssertEqual(store.allEvents, [])
            XCTAssertEqual(store.places, [])
            XCTAssertEqual(files(), before)
        }
        clock.advance(200)
        everything(store, monitor, visits)
        // Started with the lock on already: the saved settings say so before anybody else does.
        let later = Visits(), next = again()
        everything(next, self.monitor(next, later), later)

        // Off: what there was is back, and nothing is ever noted about the time between.
        clock.advance(200)
        saved.isOn = false
        store.setPrivacyLocked(false)
        store.open()
        monitor.catchUp()
        XCTAssertTrue(visits.isRunning)
        store.reconcile([snap], identity: phone)
        XCTAssertEqual(store.allEvents.map { $0.place?.label }, ["Office"])
        XCTAssertEqual(store.allEvents.map(\.end), [nine], "over when it was last noted")
        XCTAssertEqual(store.places.map(\.name.label), ["Office"])
        store.reconcile([snap, .init(type: .snap, ref: "after", start: nine + 1_001, end: nine + 1_001)], identity: phone)
        XCTAssertEqual(store.allEvents.compactMap { $0.device?.ref }, ["after"])
    }

    func testTheSavedLockCountsBeforeAnybodyTellsTheStore() {
        let store = makeStore()
        store.open()
        store.write([place("Mitte", 0, 600)])
        let visits = Visits(), monitor = monitor(store, visits)
        saved.isOn = true
        let before = files()
        visits.onVisit?(.init(name: .unnamed, tokens: ["a"], arrived: clock.date))
        store.write([place("Wedding", 700, 800)])
        XCTAssertEqual(files().filter { $0.key.contains("/") }, before.filter { $0.key.contains("/") })
        XCTAssertEqual(store.allEvents, [])
        XCTAssertTrue(store.isPrivacyLocked)
        XCTAssertFalse(visits.isRunning)
        // Told that it is off while it is saved as on: it is on.
        store.setPrivacyLocked(false)
        XCTAssertTrue(store.isPrivacyLocked)
        withExtendedLifetime(monitor) {}
    }

    func testForgettingWorksUnderPrivacyLock() {
        let store = makeStore()
        store.open()
        store.write([place("Mitte", 0, 600)])
        let office = named("Office", in: store)
        saved.isOn = true
        store.setPrivacyLocked(true)
        clock.advance(700)
        store.forgetAll()
        XCTAssertFalse(files().values.contains { $0.contains("Mitte") })
        XCTAssertEqual(store.allEvents, [])
        saved.isOn = false
        store.setPrivacyLocked(false)
        store.open()
        XCTAssertEqual(store.allEvents, [])
        XCTAssertEqual(store.places.map(\.name.id), [office], "named places stay")
        XCTAssertEqual(store.request(for: "m", identity: phone)?.body.forgottenRanges.count, 1)
    }

    func testPrivacyLockComingOnDuringASyncTakesNothingInAndAsksNoMore() async {
        let store = makeStore()
        store.open()
        store.write([place("Mitte", 0, 600)])
        let mac = Mac(), saved = saved!
        await mac.answer(
            [YapTraceSyncResponse(macId: "mac", macName: "Mac", cursor: nine + 700, events: [work("Xcode", 0, 700)], more: true)],
            meanwhile: {
                saved.isOn = true
                store.setPrivacyLocked(true)
            })
        _ = await exchange(store, mac)
        var asked = await mac.requests.count
        XCTAssertEqual(asked, 1)
        XCTAssertFalse(files().values.contains { $0.contains("Xcode") })
        let locked = await exchange(store, mac)
        XCTAssertEqual(locked, .nothingToDo)
        asked = await mac.requests.count
        XCTAssertEqual(asked, 1)
        saved.isOn = false
        store.setPrivacyLocked(false)
        store.open()
        _ = await exchange(store, mac)
        let last = await mac.requests.last
        XCTAssertEqual(last?.cursor, 0, "nothing was counted as taken in")
        XCTAssertEqual(last?.events.count, 1)
    }

    func testLeavingAPausePlaceUnderPrivacyLockDoesNotBringAmbientBack() {
        var pause = YapPlacePause()
        XCTAssertFalse(pause.arrived(at: .never, isListening: true))
        XCTAssertFalse(pause.arrived(at: .pause, isListening: false))
        XCTAssertFalse(pause.opened(at: .record, isPrivacyLocked: false, isListening: false), "it was off before")
        XCTAssertTrue(pause.arrived(at: .pause, isListening: true))
        XCTAssertFalse(pause.opened(at: .pause, isPrivacyLocked: false, isListening: false), "still there")
        for _ in 0..<3 {
            XCTAssertFalse(pause.opened(at: .record, isPrivacyLocked: true, isListening: false))
            XCTAssertTrue(pause.isPending)
        }
        XCTAssertTrue(pause.opened(at: .record, isPrivacyLocked: false, isListening: false))
        XCTAssertFalse(pause.opened(at: .record, isPrivacyLocked: false, isListening: false), "once")
    }

    func testAPausePlaceIsStillOneAfterThePrivacyLock() {
        let store = makeStore()
        store.open()
        let home = named("Home", .pause, in: store)
        let visits = Visits(), monitor = monitor(store, visits)
        var policies: [YapTracePlaceName.Policy] = []
        monitor.onPolicy = { policies.append($0) }
        visits.onVisit?(.init(name: .named(home), tokens: ["t"], arrived: clock.date))
        saved.isOn = true
        store.setPrivacyLocked(true)
        monitor.apply()
        saved.isOn = false
        store.setPrivacyLocked(false)
        monitor.catchUp()
        XCTAssertEqual(monitor.policy, .pause)
        XCTAssertEqual(policies, [.pause], "nobody heard of it being left")
    }

    /// The service cannot be made here. What it does first is read from its source.
    func testTheServiceFollowsPrivacyLockBeforeAnythingElse() throws {
        let app = sources.deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: app.appendingPathComponent("Yap/Services/YapTraceService.swift"), encoding: .utf8)
        func body(_ name: String) throws -> Substring {
            let start = try XCTUnwrap(source.range(of: "func \(name)"), name).lowerBound
            return source[start...].components(separatedBy: "\n    }\n")[0][...]
        }
        XCTAssertTrue(source.contains("return saved.privacyLockEnabled ? nil : saved.privacyLockGeneration"))
        let start = try body("start(app")
        let lock = try XCTUnwrap(start.range(of: "$settings.map(\\.privacyLockEnabled)"))
        XCTAssertLessThan(lock.lowerBound, try XCTUnwrap(start.range(of: "startPlacesIfOn()")).lowerBound)
        for (name, guarded) in [
            ("becameActive", "isPrivacyLocked: store.isPrivacyLocked, isListening"), ("startPlacesIfOn", "!store.isPrivacyLocked"),
            ("nameHere", "!store.isPrivacyLocked"), ("sync(", "guard !store.isPrivacyLocked"),
            ("letGo", "exchanges.values.forEach { $0.cancel() }"), ("start(app", "!self.store.isPrivacyLocked"),
        ] {
            XCTAssertTrue(try body(name).contains(guarded), name)
        }
        XCTAssertEqual(source.components(separatedBy: "toggleAmbientListening()").count, 3, "off on arriving, on in becameActive")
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
        await YapTraceSyncClient(standIn: mac).exchange(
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
        // 503 is what a Mac says that could not keep what it was sent.
        for status in [500, 503] {
            await mac.answer([], status: status)
            guard case .failed = await exchange(store, mac) else { return XCTFail("a \(status) is a failure") }
            XCTAssertEqual(store.request(for: "paired", identity: phone)?.body.events.count, 1, "\(status)")
        }
        await mac.answer([])
        let sent = await exchange(store, mac)
        XCTAssertEqual(sent, .done(sent: 1, received: 0, isLocked: false))
        XCTAssertEqual(store.request(for: "paired", identity: phone)?.body.events.count, 0)
    }

    func testAMacThatCannotKeepWhatItIsSentIsStillHeardSayingItIsLocked() async {
        let store = makeStore()
        store.open()
        let mac = Mac()
        await mac.answer([YapTraceSyncResponse(macId: "mac", macName: "Mac", cursor: nine + 700, events: [work("Xcode", 0, 700)])])
        _ = await exchange(store, mac)
        store.write([place("Mitte", 0, 600)])
        await mac.answer([YapTraceSyncResponse(macId: "mac", macName: "Mac", locked: true)], refusesEvents: true)
        guard case .failed(.server(status: 503, _)) = await exchange(store, mac) else { return XCTFail("it was not kept") }
        XCTAssertEqual(store.allEvents.map(\.kind), [.place], "what the Mac told goes")
        XCTAssertEqual(store.request(for: "paired", identity: phone)?.body.events.count, 1, "and this is still to be sent")
        let requests = await mac.requests
        XCTAssertEqual(requests.map(\.events.count), [0, 1, 0])
    }

    func testAfterARefusalTheMacIsAskedWithNothingOfTheTrace() async {
        let store = makeStore()
        store.open()
        _ = named("Office", in: store)
        store.write([place("Mitte", 0, 600)])
        let gone = place("Wedding", 700, 800).id
        store.forget(ids: [gone])
        store.forget(YapTraceRange(from: nine - 200, to: nine - 100))
        let mac = Mac()
        await mac.answer([], refusesEvents: true)
        guard case .failed(.server(status: 503, _)) = await exchange(store, mac) else { return XCTFail("it was not kept") }
        let requests = await mac.requests
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests[0].places.map(\.label), ["Office"])
        XCTAssertEqual(requests[0].forgotten, [gone])
        XCTAssertEqual(requests[0].forgottenRanges.count, 1)
        XCTAssertEqual(requests[1], YapTraceSyncRequest(deviceId: phone.id, deviceName: phone.name, deviceClass: phone.deviceClass))
    }

    func testPrivacyLockComingOnBeforeTheSecondQuestionStopsIt() async {
        for isTold in [false, true] {
            saved.isOn = false
            try? FileManager.default.removeItem(at: root)
            let store = makeStore(), saved = saved!, mac = Mac()
            store.open()
            _ = named("Office", in: store)
            store.write([place("Mitte", 0, 600)])
            store.forget(ids: ["x"])
            // Saved only, or the store told as well. The task is not cancelled in either.
            await mac.answer([], refusesEvents: true, meanwhile: {
                saved.isOn = true
                if isTold { store.setPrivacyLocked(true) }
            })
            guard case .failed(.server(status: 503, _)) = await exchange(store, mac) else { return XCTFail("it was not kept") }
            let requests = await mac.requests
            XCTAssertEqual(requests.map(\.events.count), [1], "told \(isTold)")
        }
    }

    /// However late it comes on, nothing goes once anybody was told.
    func testPrivacyLockComingOnWhileTheSecondQuestionIsMadeStopsIt() async {
        var asked: Set<Int> = []
        for count in 1...12 {
            try? FileManager.default.removeItem(at: root)
            let first = makeStore()
            first.open()
            first.write([place("Mitte", 0, 600)])
            let countdown = Countdown(), sentUnderLock = Switch(), mac = Mac()
            let store = store(lock: { countdown.isOver() })
            store.open()
            await mac.answer([], refusesEvents: true, meanwhile: { [isSecond = Switch()] in
                if isSecond.isOn {
                    if countdown.isTold { sentUnderLock.isOn = true }
                    countdown.start(.max)
                } else {
                    isSecond.isOn = true
                    countdown.start(count)
                }
            })
            _ = await exchange(store, mac)
            XCTAssertFalse(sentUnderLock.isOn, "\(count)")
            asked.insert(await mac.requests.count)
        }
        XCTAssertEqual(asked, [1, 2])
    }

    func testTheLockIsLookedAtAgainBetweenMakingTheSecondQuestionAndSendingIt() async {
        final class Looks: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            func add() { lock.withLock { count += 1 } }
            func take() -> Int { lock.withLock { defer { count = 0 }; return count } }
        }
        final class Taken: @unchecked Sendable { var counts: [Int] = [] }
        let looks = Looks(), taken = Taken(), mac = Mac()
        let store = store(lock: {
            looks.add()
            return false
        })
        store.update { $0.isOn = true }
        store.open()
        store.write([place("Mitte", 0, 600)])
        _ = looks.take()
        XCTAssertNotNil(store.request(for: "paired", identity: phone))
        let toMakeOne = looks.take()
        await mac.answer([], refusesEvents: true, meanwhile: { taken.counts.append(looks.take()) })
        _ = await exchange(store, mac)
        XCTAssertEqual(taken.counts.count, 2)
        XCTAssertGreaterThan(taken.counts.last ?? 0, toMakeOne)
    }

    func testARequestIsNotMadeOnceThePrivacyLockIsOn() {
        var made: Set<Bool> = []
        for count in 1...6 {
            try? FileManager.default.removeItem(at: root)
            let first = makeStore()
            first.open()
            first.write([place("Mitte", 0, 600)])
            let countdown = Countdown(), store = store(lock: { countdown.isOver() })
            store.open()
            countdown.start(count)
            let request = store.request(for: "paired", identity: phone)
            XCTAssertEqual(request == nil, countdown.isTold, "\(count)")
            made.insert(request != nil)
        }
        XCTAssertEqual(made, [true, false])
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

    /// Everything that goes out over the wire, and a Mac that answers as it is told to.
    private final class Wire: YapSyncTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var kept: [YapHTTPRequest] = []
        let answer: @Sendable (YapHTTPRequest) -> YapHTTPResponse
        var requests: [YapHTTPRequest] { lock.withLock { kept } }

        init(answer: @escaping @Sendable (YapHTTPRequest) -> YapHTTPResponse) { self.answer = answer }

        func send(_ request: YapHTTPRequest, to endpoint: YapSyncEndpoint, timeout: TimeInterval) async throws -> YapHTTPResponse {
            lock.withLock { kept.append(request) }
            return answer(request)
        }
    }

    private struct Pins: YapE2EEPinStoring {
        struct Broken: Error {}
        var pinned: Bool? = false
        func hasPin(_ id: UUID) throws -> Bool {
            guard let pinned else { throw Broken() }
            return pinned
        }
        func savePin(_ id: UUID) throws { if pinned == nil { throw Broken() } }
    }

    func testATraceIsNeverSentInTheClear() async throws {
        let store = makeStore()
        store.open()
        store.write([place("Mitte", 0, 600)])
        _ = named("Office", in: store)
        let answer = try JSONEncoder().encode(YapTraceSyncResponse(macId: "mac", macName: "Mac"))
        // A Mac from before encryption, one that says yes to anything, one that says it can and
        // does not, and one that turns it away.
        let macs: [@Sendable (YapHTTPRequest) -> YapHTTPResponse] = [
            { YapHTTPResponse(status: $0.path == "/v1/trace" ? 200 : 404, body: answer) },
            { _ in YapHTTPResponse(status: 200, body: answer) },
            { _ in YapHTTPResponse(status: 404, headers: ["x-yap-e2ee": "2"]) },
            { _ in YapHTTPResponse(status: 401) },
        ]
        for (index, mac) in macs.enumerated() {
            for pinned in [false, true, nil] {
                for endpoint in [endpoint, YapSyncEndpoint(host: "mac.tailnet.ts.net", port: 8_080)] {
                    let wire = Wire(answer: mac)
                    // The transport everything else uses, which would send to such a Mac in the clear.
                    let transport = YapPhoneSyncE2EETransport(base: wire, pins: Pins(pinned: pinned))
                    let outcome = await YapTraceSyncClient(sealing: transport).exchange(
                        store: store, mac: "paired", endpoint: endpoint, token: "token", identity: phone)
                    guard case .failed = outcome else { return XCTFail("mac \(index), pinned \(String(describing: pinned)): \(outcome)") }
                    XCTAssertFalse(wire.requests.contains { $0.path == "/v1/trace" }, "\(index)")
                    for request in wire.requests {
                        let sent = String(decoding: request.serialized(hostHeader: "mac"), as: UTF8.self)
                        for word in ["Bearer", "Mitte", "Office", "phone"] { XCTAssertFalse(sent.contains(word), "\(index): \(word)") }
                    }
                }
            }
        }
        // It is still there for a Mac that can.
        XCTAssertEqual(store.request(for: "paired", identity: phone)?.body.events.count, 1)
        // Without a token there is nothing to seal with, and nothing goes out.
        let wire = Wire(answer: macs[1])
        let strict = YapPhoneSyncE2EETransport(base: wire, pins: Pins()).requiringEncryption
        do {
            _ = try await strict.send(YapHTTPRequest(method: "POST", path: "/v1/trace"), to: endpoint, timeout: 1)
            XCTFail("sent without a key")
        } catch {}
        XCTAssertEqual(wire.requests.count, 0)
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
