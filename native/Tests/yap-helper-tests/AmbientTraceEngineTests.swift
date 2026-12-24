import AppKit
import CryptoKit
import Foundation
import XCTest
@testable import yap_helper

/// A Mac made of answers, with a clock that runs what it was asked to do later.
private final class TraceMac {
    let clock = TraceClock(1_798_016_400)
    var front: PhoneSyncPasteApp? = PhoneSyncPasteApp(name: "Xcode", bundleID: "com.apple.dt.Xcode", pid: 100)
    var window = AmbientTraceWindow(title: "yap", document: "file:///Users/maya/yap/Plan.swift", focus: .init(role: "AXTextArea"))
    var text: [String] = []
    var browsers: Set<String> = []
    var muted = false
    var allowed = true
    var secure = false
    var idle: Double = 0
    var mayRead = true
    var windowReads = 0
    var textReads = 0
    var observed: pid_t?
    /// Runs just before the answer about a window or its text is handed over.
    var meanwhile: (() -> Void)?
    private(set) var changed: (() -> Void)?
    private(set) var input: (() -> Void)?
    private var due: [(id: Int, at: Double, every: Double?, body: () -> Void)] = []
    private var lastID = 0

    var pending: Int { due.count }
    var timers: Int { due.filter { $0.every != nil }.count }

    private func add(_ seconds: Double, every: Double?, _ body: @escaping () -> Void) -> () -> Void {
        lastID += 1
        let id = lastID
        due.append((id, clock.date.timeIntervalSince1970 + seconds, every, body))
        return { [weak self] in self?.due.removeAll { $0.id == id } }
    }

    func advance(_ seconds: Double) {
        let end = clock.date.timeIntervalSince1970 + seconds
        while let next = due.filter({ $0.at <= end }).min(by: { ($0.at, $0.id) < ($1.at, $1.id) }) {
            clock.set(max(next.at, clock.date.timeIntervalSince1970))
            if let every = next.every, let index = due.firstIndex(where: { $0.id == next.id }) {
                due[index].at += every
            } else {
                due.removeAll { $0.id == next.id }
            }
            next.body()
        }
        clock.set(end)
    }

    var environment: AmbientTraceEnvironment {
        AmbientTraceEnvironment(
            now: { self.clock.date }, frontmost: { self.front },
            window: { _ in
                self.windowReads += 1
                return self.window
            },
            visibleText: { _ in
                self.textReads += 1
                return self.text
            },
            isBrowser: { self.browsers.contains($0) }, ambientMuted: { self.muted }, allowed: { self.allowed },
            secureInput: { self.secure }, idleSeconds: { self.idle }, mayReadText: { self.mayRead },
            offMain: { work, done in
                let answer = work()
                self.meanwhile?()
                done(answer)
            },
            after: { self.add($0, every: nil, $1) }, every: { seconds, _, body in self.add(seconds, every: seconds, body) },
            onNextInput: { body in
                self.input = body
                return { self.input = nil }
            },
            observe: { pid, changed in
                self.observed = pid
                self.changed = changed
                return {
                    self.observed = nil
                    self.changed = nil
                }
            })
    }
}

final class AmbientTraceEngineTests: XCTestCase {
    private var root: URL!
    private var mac: TraceMac!
    private var store: AmbientTraceStore!
    private let identity = AmbientTraceEngine.Identity(id: "mac", name: "Mac Studio", deviceClass: .mac)

    override func setUp() {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("trace-engine-\(UUID().uuidString)", isDirectory: true)
        mac = TraceMac()
        let clock = mac.clock
        store = AmbientTraceStore(root: root, backend: SoftwareVaultBackend(), now: { clock.date })
        store.configure(vaultOn: false, retentionDays: 7)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func on(_ change: (inout Config) -> Void = { _ in }) -> Config {
        var config = Config()
        config.traceEnabled = true
        change(&config)
        return config
    }

    private func engine(_ config: Config? = nil, rules: [AmbientTraceBrowserRule] = []) -> AmbientTraceEngine {
        let engine = AmbientTraceEngine(environment: mac.environment, store: store, identity: identity, rules: rules)
        engine.apply(config ?? on())
        return engine
    }

    private var events: [AmbientTraceEvent] {
        store.flush()
        return store.snapshot().events
    }

    private var bytesOnDisk: Int {
        store.flush()
        let enumerator = FileManager.default.enumerator(atPath: root.path)
        var count = 0
        while let name = enumerator?.nextObject() as? String {
            count += (try? Data(contentsOf: root.appendingPathComponent(name)).count) ?? 0
        }
        return count
    }

    // MARK: Off unless asked

    func testEverySwitchIsOffToBeginWith() throws {
        for config in [Config(), try JSONDecoder().decode(Config.self, from: Data("{}".utf8))] {
            XCTAssertFalse(config.traceEnabled)
            XCTAssertFalse(config.tracePlaces)
            XCTAssertFalse(config.traceNeighborhoodNames)
            XCTAssertEqual(config.traceRetentionDays, 7)
        }
        let engine = engine(Config())
        engine.appActivated()
        mac.advance(600)
        engine.stop()
        XCTAssertEqual(mac.windowReads, 0)
        XCTAssertNil(mac.observed)
        XCTAssertEqual(mac.pending, 0)
        XCTAssertEqual(bytesOnDisk, 0)
    }

    // MARK: Spans

    func testWorkIsNotedByItsDocument() {
        let engine = engine()
        mac.advance(120)
        mac.front = PhoneSyncPasteApp(name: "Notes", bundleID: "com.apple.Notes", pid: 200)
        mac.window = AmbientTraceWindow(title: "Groceries", focus: nil)
        engine.appActivated()
        mac.advance(60)
        engine.stop()
        XCTAssertEqual(events.compactMap { $0.work?.app }, ["Xcode", "Notes"])
        XCTAssertEqual(events.compactMap { $0.work?.title }, ["Plan.swift", "Groceries"])
        XCTAssertEqual(events.map { ($0.end ?? 0) - $0.start }, [120, 60])
        XCTAssertEqual(events[0].expires, events[0].start + 7 * 86_400)
    }

    func testAWindowThatChangesItsTitleAllTheTimeIsLookedAtOnceASecondAtMost() {
        let engine = engine()
        for _ in 0..<100 {
            mac.changed?()
            mac.advance(0.1)
        }
        engine.stop()
        XCTAssertLessThanOrEqual(mac.windowReads, 12)
        XCTAssertEqual(events.count, 1)
    }

    func testTheTimerRunsOnlyWhileASpanIsOpenAndAsksNothingOfTheApp() {
        let engine = engine(on { $0.traceTopics = false })
        XCTAssertEqual(mac.timers, 1)
        let reads = mac.windowReads
        mac.advance(240)
        XCTAssertEqual(mac.windowReads, reads)
        engine.suspend()
        XCTAssertEqual(mac.pending, 0, "nothing wakes this Mac with no span open")
        XCTAssertNil(mac.observed)
        engine.resume()
        XCTAssertEqual(mac.timers, 1)
    }

    func testWalkingAwayEndsTheSpanWhenItWasLastTouchedAndComingBackStartsAnother() throws {
        let engine = engine(on { $0.traceTopics = false })
        mac.advance(890)
        mac.idle = 300
        mac.advance(20)
        XCTAssertEqual(mac.timers, 0)
        XCTAssertEqual(try XCTUnwrap(events.first?.end), 1_798_016_400 + 900 - 300)
        mac.idle = 0
        mac.advance(600)
        try XCTUnwrap(mac.input)()
        mac.advance(60)
        engine.stop()
        XCTAssertEqual(events.count, 2)
    }

    func testTheOpenSpanIsWrittenDownEveryFiveMinutes() {
        let engine = engine(on { $0.traceTopics = false })
        mac.advance(310)
        XCTAssertGreaterThanOrEqual(events.first.map { ($0.end ?? 0) - $0.start } ?? 0, 270)
        withExtendedLifetime(engine) {}
    }

    // MARK: The gate

    /// Every rule: with it in force from the start not one byte is written, the app is asked nothing
    /// it need not be, and coming on in the middle it ends the span there.
    func testNotOneByteIsWrittenForAnyGateRule() {
        struct Rule {
            var refusal: AmbientTraceGate.Refusal
            var name: String
            var asksTheApp = false
            var config: (inout Config) -> Void = { _ in }
            var apply: (TraceMac) -> Void = { _ in }
            var rules: [AmbientTraceBrowserRule] = []
        }
        func app(_ name: String, _ id: String?) -> (TraceMac) -> Void {
            { $0.front = PhoneSyncPasteApp(name: name, bundleID: id, pid: 300) }
        }
        let rules: [Rule] = [
            Rule(refusal: .paused, name: "Yap off", config: { $0.paused = true }),
            Rule(refusal: .paused, name: "Trace paused", config: { $0.tracePausedUntil = 1_798_016_400 + 86_400 }),
            Rule(refusal: .ambientMuted, name: "Ambient muted", apply: { $0.muted = true }),
            Rule(refusal: .notAllowed, name: "screen locked", apply: { $0.allowed = false }),
            Rule(refusal: .secureInput, name: "secure input", apply: { $0.secure = true }),
            Rule(refusal: .blockedApp, name: "1Password", apply: app("1Password", "com.1password.1password")),
            Rule(refusal: .blockedApp, name: "Passwords", apply: app("Passwords", "com.apple.Passwords")),
            Rule(refusal: .blockedApp, name: "a Bitwarden helper", apply: app("Helper", "com.8bit.bitwarden.desktop.helper")),
            Rule(refusal: .blockedApp, name: "no identifier", apply: app("Thing", nil)),
            Rule(refusal: .blockedApp, name: "left out of Ambient", config: { $0.ambientExcludedApps = ["com.apple.dt.Xcode"] }),
            Rule(refusal: .blockedApp, name: "left out of Trace", config: { $0.traceExcludedApps = ["com.apple.dt.xcode"] }),
            Rule(refusal: .yap, name: "Yap", apply: { $0.front = PhoneSyncPasteApp(name: "Yap", bundleID: "x", pid: getpid()) }),
            Rule(refusal: .privateWindow, name: "Incognito", asksTheApp: true, apply: {
                app("Google Chrome", "com.google.Chrome")($0)
                $0.window = AmbientTraceWindow(title: "Bank - Google Chrome (Incognito)", document: "https://bank.example/a")
            }, rules: [.chrome]),
            Rule(refusal: .blockedApp, name: "an excluded site", asksTheApp: true, config: { $0.traceExcludedHosts = ["bank.example"] }, apply: {
                app("Google Chrome", "com.google.Chrome")($0)
                $0.window = AmbientTraceWindow(title: "Bank - Google Chrome", document: "https://www.bank.example/a")
            }, rules: [.chrome]),
            Rule(refusal: .secureField, name: "a password field", asksTheApp: true, apply: {
                $0.window.focus = .init(role: "AXTextField", subrole: "AXSecureTextField")
            }),
            Rule(refusal: .secureField, name: "protected content", asksTheApp: true, apply: {
                $0.window.focus = .init(role: "AXTextField", protected: true)
            }),
            Rule(refusal: .secureField, name: "a field called one", asksTheApp: true, apply: {
                $0.window.focus = .init(role: "AXTextField", labels: [nil, "One-time code"])
            }),
            Rule(refusal: .unreadable, name: "no answer", asksTheApp: true, apply: { $0.window.isAnswered = false }),
        ]
        XCTAssertEqual(Set(rules.map(\.refusal)), Set(AmbientTraceGate.Refusal.allCases))
        for rule in rules {
            // From the start.
            setUp()
            rule.apply(mac)
            var engine = engine(on(rule.config), rules: rule.rules)
            mac.advance(400)
            engine.appActivated()
            mac.advance(400)
            engine.stop()
            XCTAssertEqual(bytesOnDisk, 0, rule.name)
            XCTAssertEqual(events, [], rule.name)
            XCTAssertEqual(mac.textReads, 0, rule.name)
            if !rule.asksTheApp { XCTAssertEqual(mac.windowReads, 0, rule.name) }

            // In the middle.
            setUp()
            engine = self.engine(on(), rules: rule.rules)
            mac.advance(100)
            let until = mac.clock.date.timeIntervalSince1970
            rule.apply(mac)
            engine.apply(on(rule.config))
            engine.appActivated()
            mac.advance(400)
            engine.stop()
            XCTAssertEqual(events.count, 1, rule.name)
            XCTAssertEqual(events.first?.end, until, rule.name)
            XCTAssertEqual(events.first?.work?.app, "Xcode", rule.name)
        }
    }

    func testTimeSpentWhereNothingMayBeNotedIsNeverInsideASpan() {
        let engine = engine()
        mac.advance(60)
        let xcode = mac.front
        mac.front = PhoneSyncPasteApp(name: "1Password", bundleID: "com.1password.1password", pid: 300)
        engine.appActivated()
        mac.advance(4)
        mac.front = xcode
        engine.appActivated()
        mac.advance(60)
        engine.stop()
        XCTAssertEqual(events.count, 2)
        XCTAssertEqual((events[1].start) - (events[0].end ?? 0), 4)
        XCTAssertEqual(events.map { $0.work?.switches }, [0, 0])
    }

    func testAnythingComingOnWhileTheWindowIsBeingReadCounts() {
        mac.meanwhile = { [unowned mac] in mac?.secure = true }
        let engine = engine()
        mac.advance(120)
        engine.stop()
        XCTAssertEqual(bytesOnDisk, 0)
    }

    func testAPauseEndsByItself() {
        let engine = engine(on { $0.tracePausedUntil = 1_798_016_400 + 900 })
        XCTAssertTrue(engine.isPaused)
        mac.advance(960)
        XCTAssertFalse(engine.isPaused)
        engine.stop()
        XCTAssertEqual(events.map(\.start), [Double(1_798_016_400 + 900)])
    }

    func testAPlaceThatPausesPauses() {
        let engine = engine()
        mac.advance(60)
        engine.setPausedByPlace(true)
        mac.advance(600)
        engine.setPausedByPlace(false)
        mac.advance(60)
        engine.stop()
        XCTAssertEqual(events.map { ($0.end ?? 0) - $0.start }, [60, 60])
    }

    // MARK: Browsers

    func testABrowserNobodyTriedIsOnlyItsName() {
        for (id, isListed) in [("com.apple.Safari", true), ("com.example.newbrowser", false)] {
            setUp()
            if !isListed { mac.browsers = [id] }
            mac.front = PhoneSyncPasteApp(name: "Browser", bundleID: id, pid: 400)
            mac.window = AmbientTraceWindow(title: "My bank", document: "https://bank.example/account?id=7")
            mac.text = ["Kubernetes Kubernetes"]
            let engine = engine(on(), rules: AmbientTraceBrowserRule.tested)
            mac.advance(120)
            engine.stop()
            XCTAssertEqual(events.count, 1, id)
            XCTAssertEqual(events.first?.work?.app, "Browser")
            XCTAssertNil(events.first?.work?.title)
            XCTAssertNil(events.first?.work?.host)
            XCTAssertNil(events.first?.work?.topic)
            XCTAssertEqual(mac.textReads, 0, "a page is never read when it could be a private one")
        }
        XCTAssertEqual(AmbientTraceBrowserRule.tested.map(\.bundleID), [], "each one here was tried by hand")
    }

    func testABrowserThatWasTriedHasItsSiteAndNothingElseOfTheAddress() {
        mac.front = PhoneSyncPasteApp(name: "Google Chrome", bundleID: "com.google.Chrome", pid: 400)
        mac.window = AmbientTraceWindow(title: "Pull 3 - Google Chrome - Maya", document: "https://www.github.com/yap/pull/3?token=abc")
        let engine = engine(on { $0.traceTopics = false }, rules: [.chrome])
        mac.advance(60)
        engine.apply(on { $0.traceTopics = false; $0.traceWebsiteNames = false })
        mac.advance(60)
        engine.stop()
        XCTAssertEqual(events.map { $0.work?.host }, ["github.com", nil])
        XCTAssertEqual(events.map { $0.work?.title }, [nil, nil])
    }

    func testAnIncognitoWindowIsToldInAnyLanguage() {
        let rule = AmbientTraceBrowserRule.chrome
        XCTAssertTrue(rule.isOrdinary("News - Google Chrome"))
        XCTAssertTrue(rule.isOrdinary("News - Google Chrome - Maya"))
        for title in [
            "News - Google Chrome (Incognito)", "News - Google Chrome (Inkognito)", "News - Google Chrome（シークレット）",
            "About - Google Chrome - Google Chrome (Incognito)", "News", "",
        ] {
            XCTAssertFalse(rule.isOrdinary(title), title)
        }
    }

    // MARK: A topic

    func testATopicIsReadOnceAfterHalfAMinute() {
        mac.text = ["Kubernetes rollout for AVPlayer", "AVPlayer again, and Kubernetes", "maya@example.com maya@example.com", "Password: hunter2 hunter2"]
        let engine = engine()
        mac.advance(29)
        XCTAssertEqual(mac.textReads, 0)
        mac.changed?()
        mac.advance(2)
        XCTAssertEqual(mac.textReads, 1, "a change of focus in the same window does not start over")
        mac.advance(300)
        engine.stop()
        XCTAssertEqual(mac.textReads, 1)
        let topic = events.first?.work?.topic ?? ""
        XCTAssertTrue(topic.contains("AVPlayer"), topic)
        XCTAssertFalse(topic.contains("maya"))
        XCTAssertFalse(topic.contains("hunter2"))
        XCTAssertLessThanOrEqual(topic.components(separatedBy: ", ").count, 3)
        XCTAssertEqual(events.first?.work?.depth, .topic)
    }

    func testStrictNeverReadsAWindow() {
        mac.text = ["AVPlayer AVPlayer"]
        let engine = engine(on { $0.traceTopics = false })
        mac.advance(600)
        engine.stop()
        XCTAssertEqual(mac.textReads, 0)
        XCTAssertEqual(events.first?.work?.depth, .metadata)
        XCTAssertNil(events.first?.work?.topic)
    }

    func testNoTopicOnALowBatteryOrWhenAPasswordFieldComesUp() {
        mac.text = ["AVPlayer AVPlayer"]
        mac.mayRead = false
        var engine = engine()
        mac.advance(60)
        engine.stop()
        XCTAssertEqual(mac.textReads, 0)

        setUp()
        mac.text = ["AVPlayer AVPlayer"]
        engine = self.engine()
        mac.meanwhile = { [unowned mac] in
            if mac?.textReads == 1 { mac?.window.focus = .init(role: "AXTextField", subrole: "AXSecureTextField") }
        }
        mac.advance(20)
        mac.window.focus = .init(role: "AXTextField", subrole: "AXSecureTextField")
        mac.advance(40)
        engine.stop()
        XCTAssertEqual(mac.textReads, 0, "asked again right before reading")
        XCTAssertNil(events.first?.work?.topic)
    }

    // MARK: Forgetting

    func testWhatIsInFrontIsForgottenAndDoesNotComeBack() throws {
        let engine = engine()
        mac.advance(310)
        let id = try XCTUnwrap(events.first?.id)
        store.forget(ids: [id])
        engine.forgetIfForgotten()
        let from = mac.clock.date.timeIntervalSince1970
        mac.advance(400)
        engine.stop()
        XCTAssertFalse(events.contains { $0.id == id })
        XCTAssertEqual(events.map(\.start), [from])
    }

    func testForgettingTheHourKeepsWhatComesAfterIt() {
        let engine = engine()
        mac.advance(310)
        let now = mac.clock.date.timeIntervalSince1970
        store.forget(AmbientTraceRange(from: now - 3_600, to: now + 3_600))
        engine.forgetIfForgotten()
        XCTAssertEqual(events, [])
        mac.advance(120)
        engine.stop()
        XCTAssertEqual(events.count, 1)
        XCTAssertGreaterThanOrEqual(events.first?.start ?? 0, now)
    }
}

final class AmbientTracePlacesTests: XCTestCase {
    private var root: URL!
    private let clock = TraceClock(1_798_016_400)
    private var store: AmbientTraceStore!
    private var answer: YapPlaceResolver.Answer?
    private var asked = 0
    private var portable = true
    private var later: [(seconds: Double, body: () -> Void)] = []
    private var network: (() -> Void)?
    private let identity = AmbientTraceEngine.Identity(id: "book", name: "MacBook Pro", deviceClass: .macPortable)

    override func setUp() {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("trace-places-\(UUID().uuidString)", isDirectory: true)
        let clock = clock
        store = AmbientTraceStore(root: root, backend: backend, keys: TraceTestKey(), now: { clock.date })
        store.configure(vaultOn: false, retentionDays: 7)
    }

    private let backend = SoftwareVaultBackend()

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    // MARK: With the vault on

    /// Another launch, with the vault on and nobody at the sensor.
    private func relaunch(keys: AmbientTraceKeyProvider = TraceTestKey()) {
        let clock = clock
        store.configure(vaultOn: true, retentionDays: 7)
        store.flush()
        store = AmbientTraceStore(root: root, backend: backend, keys: keys, now: { clock.date })
        store.configure(vaultOn: true, retentionDays: 7)
    }

    func testAPlaceKeepsItsRuleWhileItsNameIsLocked() throws {
        let clinic = named("Clinic", .never, tokens: ["c"]), office = named("Office", tokens: ["o"])
        relaunch()
        XCTAssertEqual(store.places, [])
        answer = .init(name: .named(clinic), tokens: ["c"])
        var policies: [AmbientTracePlaceName.Policy] = []
        let places = places()
        places.onPolicy = { policies.append($0) }
        XCTAssertEqual(asked, 1)
        XCTAssertEqual(store.snapshot().locked, [:], "not even that something was there")
        answer = .init(name: .named(office), tokens: ["o"])
        places.didWake()
        later.removeLast().body()
        XCTAssertEqual(policies, [.record])
        XCTAssertEqual(store.snapshot().locked.values.reduce(0, +), 1)
        XCTAssertEqual(stays, [])
        // Its name is put in once it may be read.
        try store.unlock(day: store.dayName(clock.date), reason: "test")
        XCTAssertEqual(store.snapshot().events.map { $0.place?.label }, ["Office"])
    }

    func testNothingIsNotedWhenNobodyKnowsWhereNothingMayBe() throws {
        let office = named("Office", tokens: ["o"])
        for damage in 0..<3 {
            store.configure(vaultOn: true, retentionDays: 7)
            store.flush()
            let file = root.appendingPathComponent(AmbientTraceRecognition.fileName)
            let kept = try Data(contentsOf: file)
            if damage == 0 { try FileManager.default.removeItem(at: file) }
            if damage == 1 { try Data("nonsense".utf8).write(to: file) }
            relaunchKeeping(keys: damage == 2 ? TraceTestKey(byte: 9) : TraceTestKey())
            XCTAssertNil(store.recognised)
            asked = 0
            answer = .init(name: .named(office), tokens: ["o"])
            var policies: [AmbientTracePlaceName.Policy] = []
            let places = places { $0.tracePlaces = false }
            places.onPolicy = { policies.append($0) }
            var config = Config()
            (config.traceEnabled, config.tracePlaces) = (true, true)
            places.apply(config)
            XCTAssertEqual(policies, [.never])
            XCTAssertEqual(asked, 0)
            try store.unlockPlaces(reason: "test")
            places.placesWereOpened()
            XCTAssertEqual(policies, [.never, .record])
            XCTAssertEqual(asked, 1)
            store.relock()
            store.flush()
            try kept.write(to: file)
        }
    }

    private func relaunchKeeping(keys: AmbientTraceKeyProvider) {
        let clock = clock
        store = AmbientTraceStore(root: root, backend: backend, keys: keys, now: { clock.date })
        store.configure(vaultOn: true, retentionDays: 7)
        store.flush()
    }

    private func places(_ change: (inout Config) -> Void = { _ in }) -> AmbientTracePlaces {
        var config = Config()
        config.traceEnabled = true
        config.tracePlaces = true
        change(&config)
        let clock = clock
        let places = AmbientTracePlaces(
            environment: .init(
                now: { clock.date }, isPortable: { self.portable },
                whereAmI: { _, _, done in
                    self.asked += 1
                    done(self.answer)
                },
                after: { seconds, body in
                    self.later.append((seconds, body))
                    let count = self.later.count
                    return { if self.later.count == count { self.later.removeLast() } }
                },
                observeNetwork: { changed in
                    self.network = changed
                    return { self.network = nil }
                }),
            store: store, identity: identity)
        places.apply(config)
        return places
    }

    private var stays: [AmbientTraceEvent] {
        store.flush()
        return store.snapshot().events
    }

    private func named(_ label: String, _ policy: AmbientTracePlaceName.Policy = .record, tokens: [String] = ["t"]) -> String {
        let name = AmbientTracePlaceName(label: label, policy: policy, rev: 1)
        store.savePlace(name, tokens: tokens)
        return name.id
    }

    func testADesktopMacAndASwitchThatIsOffAskNothing() {
        portable = false
        let desktop = places()
        desktop.didWake()
        network?()
        desktop.nameHere(AmbientTracePlaceName(label: "Desk", rev: 1)) { XCTAssertFalse($0) }
        portable = true
        places { $0.tracePlaces = false }.didWake()
        places { $0.traceEnabled = false }.didWake()
        XCTAssertEqual(asked, 0)
        XCTAssertEqual(later.count, 0)
        XCTAssertNil(network)
        XCTAssertEqual(stays, [])
    }

    func testAChangeOfNetworkIsAskedAboutOnceItHasSettled() {
        let places = places()
        XCTAssertEqual(asked, 1)
        network?()
        network?()
        XCTAssertEqual(asked, 1)
        XCTAssertEqual(later.map(\.seconds), [90])
        later.removeLast().body()
        XCTAssertEqual(asked, 2)
        withExtendedLifetime(places) {}
    }

    func testArrivingStayingAndLeaving() {
        answer = .init(name: .named(named("Office")), tokens: ["t"])
        let places = places()
        XCTAssertEqual(stays.map { $0.place?.label }, ["Office"])
        XCTAssertNil(stays[0].end)
        clock.advance(3_600)
        places.willSleep()
        XCTAssertEqual(stays[0].end, stays[0].start + 3_600)
        // Awake within half an hour at the same place: still there.
        clock.advance(1_200)
        places.didWake()
        later.removeLast().body()
        XCTAssertEqual(stays.count, 1)
        XCTAssertNil(stays[0].end)
        clock.advance(600)
        answer = .init(name: .area("Mitte", isCity: false), tokens: ["u"])
        places.didWake()
        later.removeLast().body()
        XCTAssertEqual(stays.map { $0.place?.label }, ["Office", "Mitte"])
        XCTAssertEqual(stays.map { $0.place?.precision }, [.named, .neighborhood])
        XCTAssertNotNil(stays[0].end)
    }

    func testAPlaceThatIsNeverRecordedLeavesNothingAndOnePausesUntilItIsLeft() {
        answer = .init(name: .named(named("Clinic", .never)), tokens: ["t"])
        var policies: [AmbientTracePlaceName.Policy] = []
        let places = places()
        places.onPolicy = { policies.append($0) }
        XCTAssertEqual(stays, [])
        answer = .init(name: .named(named("Home", .pause)), tokens: ["v"])
        places.didWake()
        later.removeLast().body()
        XCTAssertEqual(policies, [.pause])
        XCTAssertEqual(stays, [])
        answer = .init(name: .unnamed, tokens: ["w"])
        places.didWake()
        later.removeLast().body()
        XCTAssertEqual(policies, [.pause, .record])
        XCTAssertEqual(stays.map { $0.place?.label }, ["Somewhere new"])
        let enumerator = FileManager.default.enumerator(atPath: root.path)
        while let name = enumerator?.nextObject() as? String {
            guard name.contains("seg-") || name.contains("forgotten") else { continue }
            let text = (try? String(contentsOf: root.appendingPathComponent(name), encoding: .utf8)) ?? ""
            XCTAssertFalse(text.contains("Clinic"), name)
        }
    }

    func testNamingWhereThisMacIsNamesTheStay() {
        answer = .init(name: .unnamed, tokens: ["a", "b"])
        let places = places()
        clock.advance(60)
        var worked = false
        places.nameHere(AmbientTracePlaceName(label: "Library", rev: 1)) { worked = $0 }
        XCTAssertTrue(worked)
        XCTAssertEqual(store.places.map(\.tokens), [["a", "b"]])
        XCTAssertEqual(stays.last?.place?.label, "Library")
        XCTAssertEqual(stays.last?.place?.precision, .named)
        answer = nil
        places.nameHere(AmbientTracePlaceName(label: "Nowhere", rev: 1)) { XCTAssertFalse($0) }
        XCTAssertEqual(store.places.count, 1)
    }

    func testAPairedIPhonesPlaceIsTakenOverWhileItIsFresh() {
        let id = named("Office", tokens: [])
        let phone = AmbientTraceEvent(
            kind: .place, start: 1_798_016_000, rev: 1_798_016_000, expires: 1_798_600_000, deviceId: "phone", deviceName: "iPhone",
            deviceClass: .iphone, place: .init(placeId: id, label: "Office", precision: .named, devices: ["phone"]))
        answer = .init(name: .unnamed, tokens: ["a"])
        let places = places()
        clock.advance(11 * 60)
        places.adopt(from: [phone])
        XCTAssertEqual(store.places.map(\.tokens), [[]], "too long ago to be the same place for sure")
        places.didWake()
        later.removeLast().body()
        var left = phone
        left.end = 1_798_016_100
        places.adopt(from: [left])
        XCTAssertEqual(store.places.map(\.tokens), [[]], "it is not there any more")
        places.adopt(from: [phone])
        XCTAssertEqual(store.places.map(\.tokens), [["a"]])
        XCTAssertEqual(stays.last?.place?.placeId, id)
    }

    func testTheGeocoderIsOnlyEverAskedAboutTheBlurredPosition() throws {
        let blurred = try XCTUnwrap(YapPlaceResolver.blurred(latitude: 52.520008, longitude: 13.404954))
        XCTAssertEqual(blurred.0, 52.52, accuracy: 1e-9)
        XCTAssertEqual(blurred.1, 13.40, accuracy: 1e-9)
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/yap-helper/Trace")
        let source = try String(contentsOf: folder.appendingPathComponent("YapPlaceResolver.swift"), encoding: .utf8)
        XCTAssertEqual(source.components(separatedBy: "reverseGeocodeLocation(").count, 2)
        XCTAssertTrue(source.contains("reverseGeocodeLocation(CLLocation(latitude: blurred.0, longitude: blurred.1))"))
        for call in ["startUpdatingLocation", "startMonitoring", "allowsBackgroundLocationUpdates", "requestAlways", "thoroughfare", "postalCode"] {
            XCTAssertFalse(source.contains(call), call)
        }
        // Without reading the field being typed into, and with a cap on both.
        let engine = try String(contentsOf: folder.appendingPathComponent("AmbientTraceEngine.swift"), encoding: .utf8)
        XCTAssertEqual(engine.components(separatedBy: "ScreenContext.visibleText(").count, 2)
        XCTAssertTrue(engine.contains("includeFocusedField: false"))
        XCTAssertEqual(AmbientTraceTopic.maxCharacters, 8_000)
        XCTAssertEqual(AmbientTraceTopic.budget, 0.15)
    }
}

final class AmbientTraceLedgerTests: XCTestCase {
    private var calendar = Calendar(identifier: .gregorian)
    private let nine = 1_798_016_400.0

    override func setUpWithError() throws { calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC")) }

    private func work(_ app: String, _ from: Double, _ to: Double) -> AmbientTraceEvent {
        AmbientTraceEvent(
            kind: .work, start: nine + from, end: nine + to, rev: 1_798_020_000, expires: 1_798_600_000, deviceId: "mac",
            deviceName: "Mac", deviceClass: .mac, work: .init(appId: app, app: app))
    }

    private func stay(_ label: String, _ from: Double, _ to: Double?) -> AmbientTraceEvent {
        AmbientTraceEvent(
            kind: .place, start: nine + from, end: to.map { nine + $0 }, rev: 1_798_020_000, expires: 1_798_600_000, deviceId: "phone",
            deviceName: "iPhone", deviceClass: .iphone, place: .init(label: label, precision: .city, devices: ["phone"]))
    }

    func testRowsAreUnderThePlaceTheyWereAtNewestFirst() {
        let sections = AmbientTraceCoalescer.sections([
            stay("Home", -7_200, -3_600), stay("Gym", -3_000, -1_800), stay("Office", 0, nil),
            work("Mail", -7_000, -6_900), work("Xcode", 60, 600), work("Safari", 700, 900), work("Maps", -1_000, -900),
        ])
        XCTAssertEqual(sections.map { $0.stay?.label }, ["Office", nil, "Gym", "Home"])
        XCTAssertEqual(sections.map { $0.rows.compactMap { $0.work?.app } }, [["Safari", "Xcode"], ["Maps"], [], ["Mail"]])
        XCTAssertEqual(Set(sections.map(\.id)).count, sections.count)
    }

    func testAnHourIsOneCardAndOnlyInAll() {
        let hours = AmbientTraceLedger.hours([work("Xcode", 0, 5_400), work("Safari", 600, 700)], calendar: calendar)
        XCTAssertEqual(hours.map(\.parts), [["Xcode 1h", "Safari 1m"], ["Xcode 30m"]])
        XCTAssertEqual(AmbientLedgerSections.cards(items: [], kind: .all, trace: hours) { _ in [] }.count, 2)
        for kind in AmbientLedgerKind.allCases where kind != .all {
            XCTAssertEqual(AmbientLedgerSections.cards(items: [], kind: kind, trace: hours) { _ in [] }, [], kind.title)
        }
    }

    func testASearchNamesATimeAndTheRestIsLookedFor() throws {
        let events = [stay("Coffee Shop", 0, 3_600), work("Xcode", 600, 900)]
        let found = try XCTUnwrap(AmbientTraceCoalescer.search("what did we say about redaction at the coffee shop", in: events))
        XCTAssertEqual(found.rest, "redaction")
        XCTAssertEqual(found.spans, [nine...(nine + 3_600)])
        XCTAssertEqual(AmbientTraceCoalescer.search("coffee xcode", in: events)?.spans.count, 1)
        XCTAssertNil(AmbientTraceCoalescer.search("redaction", in: events))
    }
}
