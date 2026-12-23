import CryptoKit
import Foundation
import XCTest
@testable import yap_helper

final class AmbientTraceStoreTests: XCTestCase {
    private var root: URL!
    private var calendar = Calendar(identifier: .gregorian)
    private let clock = TraceClock(1_798_016_400) // 2026-12-23 09:00 UTC
    private var noon: Double { 1_798_016_400 }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("trace-\(UUID().uuidString)", isDirectory: true)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func makeStore(
        vault: Bool = false, days: Int = 7, backend: AmbientVaultKeyBackend = SoftwareVaultBackend(keyId: "test")
    ) -> AmbientTraceStore {
        let clock = clock
        let store = AmbientTraceStore(root: root, backend: backend, keys: TraceTestKey(), calendar: calendar, now: { clock.date })
        store.configure(vaultOn: vault, retentionDays: days)
        store.flush()
        return store
    }

    private func work(
        _ app: String, at start: Double, for seconds: Double = 600, title: String? = nil, device: String = "mac", days: Double = 7
    ) -> AmbientTraceEvent {
        AmbientTraceEvent(
            kind: .work, start: start, end: start + seconds, rev: start + seconds, expires: start + days * 86_400,
            deviceId: device, deviceName: "Mac Studio", deviceClass: .mac,
            work: .init(appId: "app.\(app.lowercased())", app: app, title: title))
    }

    private func place(_ label: String, at start: Double, end: Double? = nil, device: String = "phone") -> AmbientTraceEvent {
        AmbientTraceEvent(
            kind: .place, start: start, end: end, rev: end ?? start, expires: start + 7 * 86_400, deviceId: device,
            deviceName: "iPhone", deviceClass: .iphone, place: .init(label: label, precision: .city, devices: [device]))
    }

    private func write(_ events: [AmbientTraceEvent], to store: AmbientTraceStore) {
        store.write(events)
        store.flush()
    }

    private func files() -> [String: Data] {
        var out: [String: Data] = [:]
        let enumerator = FileManager.default.enumerator(atPath: root.path)
        while let name = enumerator?.nextObject() as? String {
            let url = root.appendingPathComponent(name)
            if let data = try? Data(contentsOf: url) { out[name] = data }
        }
        return out
    }

    private func onDisk() -> String { files().values.map { String(decoding: $0, as: UTF8.self) }.joined(separator: "\n") }

    // MARK: Files

    func testEventsAreInTheirHourAndOnlyThisUserCanReadThem() throws {
        let store = makeStore()
        write([work("Xcode", at: noon - 3_600), work("Safari", at: noon)], to: store)
        let names = files().keys.sorted()
        XCTAssertEqual(names.count, 2)
        XCTAssertTrue(names[0].hasPrefix("2026-12-23/seg-08-"), names[0])
        XCTAssertTrue(names[1].hasPrefix("2026-12-23/seg-09-"), names[1])
        for name in names + ["2026-12-23", ""] {
            let mode = try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent(name).path)[.posixPermissions]
            XCTAssertEqual(mode as? Int, name.contains("seg-") ? 0o600 : 0o700, name)
        }
        // Read again by another launch, which writes files of its own.
        let again = makeStore()
        XCTAssertEqual(again.snapshot().events.compactMap { $0.work?.app }, ["Xcode", "Safari"])
        write([work("Mail", at: noon + 60)], to: again)
        XCTAssertEqual(files().count, 3)
    }

    func testTheNewestLineOfASpanIsTheSpan() {
        let store = makeStore()
        var span = work("Xcode", at: noon, for: 60)
        write([span], to: store)
        span.end = noon + 300
        write([span], to: store)
        XCTAssertEqual(store.snapshot().events.map(\.end), [noon + 300])
        XCTAssertEqual(makeStore().snapshot().events.map(\.end), [noon + 300])
        XCTAssertGreaterThan(store.snapshot().events[0].rev, span.rev, "each write is later than the one before")
    }

    func testNothingIsWrittenBeforeTheSettingsAreKnown() {
        let clock = clock
        let store = AmbientTraceStore(root: root, backend: SoftwareVaultBackend(), calendar: calendar, now: { clock.date })
        write([work("Xcode", at: noon)], to: store)
        XCTAssertEqual(files(), [:])
        XCTAssertEqual(store.snapshot().events, [])
    }

    func testADayHoldsOnlySoMany() {
        let store = makeStore()
        write((0..<(AmbientTraceStore.maxEventsPerDay + 20)).map { work("Xcode", at: noon + Double($0), for: 1) }, to: store)
        XCTAssertEqual(store.snapshot().events.count, AmbientTraceStore.maxEventsPerDay)
        // One that is there already may still grow.
        var first = store.snapshot().events[0]
        first.end = first.start + 50
        write([first], to: store)
        XCTAssertEqual(store.snapshot().events[0].end, first.end)
    }

    // MARK: The vault

    func testWithTheVaultOnNothingReadableIsWrittenOrShown() throws {
        let store = makeStore(vault: true)
        let event = work("Xcode", at: noon, title: "Plan.swift")
        write([event], to: store)
        XCTAssertEqual(store.snapshot().events, [])
        XCTAssertEqual(store.snapshot().locked, ["2026-12-23": 1])
        XCTAssertFalse(onDisk().contains("Xcode"))
        XCTAssertFalse(onDisk().contains("Plan"))
        XCTAssertFalse(onDisk().contains("work"))
        XCTAssertTrue(onDisk().contains(event.id), "the id is in the clear, to forget it by")

        // A finger opens it, and letting go closes it again.
        try store.unlock(day: "2026-12-23", reason: "test")
        XCTAssertEqual(store.snapshot().events.compactMap { $0.work?.title }, ["Plan.swift"])
        XCTAssertEqual(store.snapshot().locked, [:])
        store.relock()
        store.flush()
        XCTAssertEqual(store.snapshot().events, [])
        XCTAssertFalse(onDisk().contains("Plan"))
    }

    func testWritingAsksForNoFingerAndOpeningDoes() throws {
        let asked = TraceCounter()
        let backend = SoftwareVaultBackend(keyId: "test") { _, _ in asked.add() }
        let store = makeStore(vault: true, backend: backend)
        write([work("Xcode", at: noon), work("Safari", at: noon - 3_600)], to: store)
        store.forget(ids: ["nothing"])
        _ = store.snapshot()
        XCTAssertEqual(asked.count, 0)
        try store.unlock(day: "2026-12-23", reason: "test")
        XCTAssertEqual(asked.count, 2)
    }

    func testAnEnclaveThatIsNotThereWritesNothing() {
        struct Missing: AmbientVaultKeyBackend {
            var isHardwareBacked: Bool { true }
            var isAvailable: Bool { false }
            func ensurePublicKey() throws -> (keyId: String, publicKey: P256.KeyAgreement.PublicKey) {
                throw AmbientVaultError.secureEnclaveUnavailable
            }
            func unwrapDEK(envelope: AmbientVaultEnvelope, reason: String, allowAuthReuseSeconds: TimeInterval) throws -> SymmetricKey {
                throw AmbientVaultError.secureEnclaveUnavailable
            }
        }
        let store = makeStore(vault: true, backend: Missing())
        write([work("Xcode", at: noon)], to: store)
        XCTAssertEqual(files().values.reduce(0) { $0 + $1.count }, 0)
        _ = named("Office", tokens: ["t"], in: store)
        store.forget(ids: ["x"])
        XCTAssertNil(files()["places.json"])
        XCTAssertNil(files()["forgotten.json"])
        XCTAssertFalse(onDisk().contains("Office"))
        XCTAssertEqual(store.snapshot().events, [])
    }

    func testSwitchingTheVaultOnSealsWhatWasThere() throws {
        let store = makeStore()
        write([work("Xcode", at: noon, title: "Plan.swift")], to: store)
        XCTAssertTrue(onDisk().contains("Plan"))
        store.configure(vaultOn: true, retentionDays: 7)
        store.flush()
        XCTAssertFalse(onDisk().contains("Plan"))
        XCTAssertEqual(store.snapshot().events, [])
        // Off again: what is sealed stays sealed until it is opened for good.
        store.configure(vaultOn: false, retentionDays: 7)
        store.flush()
        XCTAssertEqual(store.snapshot().events, [])
        XCTAssertEqual(store.snapshot().locked, ["2026-12-23": 1])
        XCTAssertEqual(try store.decryptAll(reason: "test"), 1)
        XCTAssertEqual(store.snapshot().events.compactMap { $0.work?.title }, ["Plan.swift"])
    }

    func testTheMomentsConvertersTakeTheTraceWithThem() throws {
        let backend = SoftwareVaultBackend(keyId: "test")
        let store = makeStore(backend: backend)
        write([work("Xcode", at: noon, title: "Plan.swift")], to: store)
        let sessions = root.appendingPathComponent("sessions", isDirectory: true)
        XCTAssertEqual(try AmbientVault.encryptAllPlaintextAmbientSessions(root: sessions, backend: backend, trace: store), 0)
        XCTAssertFalse(onDisk().contains("Plan"))
        XCTAssertEqual(try AmbientVault.decryptAllEncryptedAmbientSessions(root: sessions, backend: backend, trace: store), 0)
        XCTAssertTrue(onDisk().contains("Plan"))
        XCTAssertEqual(store.snapshot().events.count, 1)
        // A segment whose key was let go of is not written to again.
        write([work("Safari", at: noon + 700)], to: store)
        XCTAssertEqual(store.snapshot().events.count, 2)
    }

    func testASealedLineCannotBeMovedToAnotherEvent() throws {
        let store = makeStore(vault: true)
        let one = work("Xcode", at: noon), two = work("Safari", at: noon + 700)
        write([one, two], to: store)
        let (name, data) = try XCTUnwrap(files().first)
        let swapped = String(decoding: data, as: UTF8.self)
            .replacingOccurrences(of: one.id, with: "x").replacingOccurrences(of: two.id, with: one.id)
            .replacingOccurrences(of: "\nx", with: "\n\(two.id)")
        try Data(swapped.utf8).write(to: root.appendingPathComponent(name))
        try store.unlock(day: "2026-12-23", reason: "test")
        XCTAssertEqual(store.snapshot().events, [])
    }

    private func named(_ label: String, _ policy: AmbientTracePlaceName.Policy = .record, tokens: [String], in store: AmbientTraceStore)
        -> AmbientTracePlaceName
    {
        let name = AmbientTracePlaceName(label: label, policy: policy, rev: 1)
        store.savePlace(name, tokens: tokens)
        return name
    }

    private func text(_ name: String) -> String { files()[name].map { String(decoding: $0, as: UTF8.self) } ?? "" }

    func testTheVaultSealsThePlacesAndWhatWasForgotten() throws {
        let asked = TraceCounter()
        let backend = SoftwareVaultBackend(keyId: "test") { _, _ in asked.add() }
        let store = makeStore(backend: backend)
        let token = String(repeating: "ab", count: 16)
        let office = named("Office", .never, tokens: [token], in: store)
        let gone = work("Xcode", at: noon)
        write([gone], to: store)
        store.forget(ids: [gone.id])
        XCTAssertTrue(text("places.json").contains(token))
        XCTAssertTrue(text("forgotten.json").contains(gone.id))

        store.configure(vaultOn: true, retentionDays: 7)
        store.flush()
        func checkSealed(_ line: UInt = #line) throws {
            for name in ["places.json", "forgotten.json"] {
                XCTAssertTrue(text(name).split(separator: "\n").allSatisfy { $0.hasPrefix("#\t") }, name, line: line)
            }
            // Nor a copy of it under any other name, nor hidden behind the encoding.
            for (name, data) in files() {
                let words = String(decoding: data, as: UTF8.self)
                let inside = words.split(whereSeparator: { "\t\n".contains($0) }).compactMap { Data(base64Encoded: String($0)) }
                    .map { String(decoding: $0, as: UTF8.self) }.joined()
                for secret in [token, "Office", "Studio", "Gym", "never", gone.id] {
                    XCTAssertFalse(words.contains(secret) || inside.contains(secret), "\(name): \(secret)", line: line)
                }
                let mode = try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent(name).path)[.posixPermissions]
                XCTAssertEqual(mode as? Int, 0o600, name, line: line)
            }
        }
        try checkSealed()
        for locked in [store, makeStore(vault: true, backend: backend)] {
            XCTAssertEqual(locked.places, [])
            XCTAssertEqual(locked.snapshot().places, [])
            XCTAssertTrue(locked.snapshot().placesLocked)
            XCTAssertEqual(exchange(locked).places, [])
            XCTAssertEqual(locked.recognised?[office.id]?.policy, .never)
            XCTAssertEqual(locked.recognised?[office.id]?.tokens, [token])
        }
        XCTAssertEqual(asked.count, 0)

        // A change while it is locked asks for no finger either, and counts at once.
        let next = makeStore(vault: true, backend: backend)
        var renamed = office
        (renamed.label, renamed.policy) = ("Studio", .pause)
        next.savePlace(renamed)
        let gym = AmbientTracePlaceName(label: "Gym", rev: noon)
        for _ in 0..<3 {
            _ = try next.exchange(
                AmbientTraceSyncRequest(deviceId: "phone", deviceName: "iPhone", deviceClass: .iphone, places: [gym]),
                deviceId: "phone", macId: "mac", macName: "Mac", keeps: true, keepsDeviceEvents: true)
        }
        next.forget(ids: ["another"])
        XCTAssertEqual(next.recognised?[office.id]?.policy, .pause)
        XCTAssertEqual(asked.count, 0)
        XCTAssertEqual(text("places.json").split(separator: "\n").count, 3, "sent three times, kept once")
        try checkSealed()

        try next.unlockPlaces(reason: "test")
        XCTAssertGreaterThan(asked.count, 0)
        XCTAssertEqual(next.snapshot().places.map(\.label), ["Gym", "Studio"])
        XCTAssertFalse(next.snapshot().placesLocked)
        XCTAssertEqual(next.places.first { $0.name.id == office.id }?.tokens, [token], "what it is recognised by is still there")
        XCTAssertTrue(next.isForgotten(id: gone.id, start: noon, end: nil))
        XCTAssertTrue(next.isForgotten(id: "another", start: noon, end: nil))
        XCTAssertEqual(text("places.json").split(separator: "\n").count, 1)
        XCTAssertEqual(exchange(next).places, [], "unlocked for this screen only")
        try checkSealed()
        next.relock()
        next.flush()
        XCTAssertEqual(next.snapshot().places, [])
        XCTAssertEqual(next.places, [])
        let before = files()
        _ = try next.exchange(
            AmbientTraceSyncRequest(deviceId: "phone", deviceName: "iPhone", deviceClass: .iphone, places: [gym]),
            deviceId: "phone", macId: "mac", macName: "Mac", keeps: true, keepsDeviceEvents: true)
        XCTAssertEqual(files(), before, "nothing new in what it told before")

        // Opened for good, with the vault off.
        next.configure(vaultOn: false, retentionDays: 7)
        next.flush()
        XCTAssertTrue(next.snapshot().placesLocked)
        try next.decryptAll(reason: "test")
        XCTAssertTrue(text("places.json").contains("Studio"))
        XCTAssertTrue(text("forgotten.json").contains(gone.id))
        XCTAssertNil(files()[AmbientTraceRecognition.fileName], "not needed beside places that can be read")
        XCTAssertEqual(Set(makeStore(backend: backend).places.map(\.name.label)), ["Gym", "Studio"])
    }

    /// Both lists readable on disk, as they are with the vault off.
    private func readableLists(_ backend: AmbientVaultKeyBackend) -> (store: AmbientTraceStore, office: AmbientTracePlaceName) {
        let store = makeStore(backend: backend)
        let office = named("Office", .never, tokens: ["t-office"], in: store)
        write([work("Xcode", at: noon, title: "Plan.swift")], to: store)
        store.forget(ids: ["gone"])
        XCTAssertTrue(text("places.json").contains("Office"))
        XCTAssertTrue(text("forgotten.json").contains("gone"))
        return (store, office)
    }

    func testSealingThatFailsIsSaidAndNothingMoreIsKeptUntilItWorks() throws {
        let backend = TraceFailingBackend()
        let (first, office) = readableLists(backend)
        backend.isAvailable = false
        for store in [first, makeStore(vault: true, backend: backend)] {
            store.configure(vaultOn: true, retentionDays: 7)
            store.flush()
            let state = store.snapshot()
            XCTAssertTrue(state.cannotLock)
            XCTAssertFalse(state.placesLocked, "it does not say they are locked")
            XCTAssertEqual(state.events, [])
            XCTAssertEqual(state.places, [])
            XCTAssertEqual(exchange(store).places, [])
            XCTAssertTrue(exchange(store).locked)
            XCTAssertThrowsError(try store.encryptAll()) { XCTAssertEqual($0 as? AmbientVaultError, .secureEnclaveUnavailable) }
            XCTAssertThrowsError(try store.unlockPlaces(reason: "test"))
            XCTAssertThrowsError(try store.unlock(day: "2026-12-23", reason: "test"))
            XCTAssertEqual(store.snapshot().events, [])
            XCTAssertEqual(store.recognised?[office.id]?.policy, .never, "the rule holds all the same")
            // Nothing more is written, readable or not. What is on disk is not lost.
            let before = files()
            write([work("Safari", at: noon + 700)], to: store)
            _ = named("Gym", tokens: ["t-gym"], in: store)
            store.forget(ids: ["later"])
            XCTAssertEqual(files().filter { $0.key.contains(".json") || $0.key.contains("seg-") },
                           before.filter { $0.key.contains(".json") || $0.key.contains("seg-") })
            XCTAssertFalse(onDisk().contains("Gym") || onDisk().contains("later") || onDisk().contains("Safari"))
        }
        // The next thing to write tries again, and takes along what waited.
        backend.isAvailable = true
        write([work("Mail", at: noon + 1_400)], to: first)
        XCTAssertFalse(first.snapshot().cannotLock)
        XCTAssertTrue(first.snapshot().placesLocked)
        for secret in ["Office", "Gym", "t-office", "gone", "later", "Plan", "Xcode", "Mail"] {
            XCTAssertFalse(onDisk().contains(secret), secret)
        }
        try first.unlockPlaces(reason: "test")
        XCTAssertEqual(Set(first.places.map(\.name.label)), ["Office", "Gym"])
        let last = makeStore(vault: true, backend: backend)
        try last.unlockPlaces(reason: "test")
        XCTAssertTrue(last.isForgotten(id: "gone", start: noon, end: nil))
        XCTAssertTrue(last.isForgotten(id: "later", start: noon, end: nil))
    }

    func testOneListThatCannotBeSealedIsSaidAndTheOtherIsSealed() throws {
        for name in ["places.json", "forgotten.json"] {
            tearDownFiles()
            let backend = SoftwareVaultBackend(keyId: "test")
            let (store, _) = readableLists(backend)
            // It cannot be replaced.
            let path = root.appendingPathComponent(name).path, other = name == "places.json" ? "forgotten.json" : "places.json"
            XCTAssertEqual(chflags(path, UInt32(UF_IMMUTABLE)), 0)
            defer { chflags(path, 0) }
            store.configure(vaultOn: true, retentionDays: 7)
            store.flush()
            XCTAssertTrue(store.snapshot().cannotLock, name)
            XCTAssertTrue(text(other).hasPrefix("#\t"), "\(other) is sealed all the same")
            XCTAssertFalse(onDisk().contains("Plan"))
            XCTAssertThrowsError(try store.encryptAll(), name)
            // The moments beside it are sealed, and the failure still gets to whoever asked.
            XCTAssertThrowsError(try AmbientVault.encryptAllPlaintextAmbientSessions(
                root: root.appendingPathComponent("sessions"), backend: backend, trace: store), name)
            XCTAssertEqual(chflags(path, 0), 0)
            XCTAssertNoThrow(try store.encryptAll())
            XCTAssertFalse(store.snapshot().cannotLock)
            XCTAssertTrue(text(name).hasPrefix("#\t"))
        }
    }

    func testADayThatCannotBeSealedIsStillSaidAfterAnotherSettingChanges() throws {
        let backend = SoftwareVaultBackend(keyId: "test")
        let (store, _) = readableLists(backend)
        let path = root.appendingPathComponent(try XCTUnwrap(files().keys.first { $0.contains("seg-") })).path
        XCTAssertEqual(chflags(path, UInt32(UF_IMMUTABLE)), 0)
        defer { chflags(path, 0) }
        for days in [7, 30] {
            store.configure(vaultOn: true, retentionDays: days)
            store.flush()
            XCTAssertTrue(store.snapshot().cannotLock, "\(days)")
        }
        XCTAssertEqual(chflags(path, 0), 0)
        store.configure(vaultOn: true, retentionDays: 7)
        store.flush()
        XCTAssertFalse(store.snapshot().cannotLock)
        XCTAssertFalse(onDisk().contains("Plan"))
    }

    func testWhatCannotBeLookedIntoIsNotTakenForSealed() throws {
        let backend = SoftwareVaultBackend(keyId: "test")
        for kind in ["file", "day", "root", "link"] {
            tearDownFiles()
            let (store, _) = readableLists(backend)
            // Another day, which does not have to wait for the first.
            clock.set(noon + 86_400)
            defer { clock.set(noon) }
            write([work("Safari", at: noon + 86_400, title: "Other.swift")], to: store)
            let segment = try XCTUnwrap(files().keys.first { $0.hasPrefix("2026-12-23/seg-") })
            let path = root.appendingPathComponent(["file": segment, "day": "2026-12-23", "root": "", "link": segment][kind]!).path
            let aside = root.path + "-aside"
            defer { try? FileManager.default.removeItem(atPath: aside) }
            if kind == "link" {
                try FileManager.default.moveItem(atPath: path, toPath: aside)
                try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: aside)
            } else {
                XCTAssertEqual(chmod(path, 0), 0)
            }
            defer { if kind != "link" { chmod(path, 0o700) } }
            for _ in 0..<2 {
                store.configure(vaultOn: true, retentionDays: 7)
                store.flush()
                XCTAssertThrowsError(try store.encryptAll(), kind)
                XCTAssertTrue(store.snapshot().cannotLock, kind)
            }
            // Another launch finds the same.
            XCTAssertTrue(makeStore(vault: true, backend: backend).snapshot().cannotLock, kind)
            if kind != "root" { XCTAssertFalse(onDisk().contains("Other"), kind) }
            if kind == "link" {
                XCTAssertEqual(unlink(path), 0)
                try FileManager.default.moveItem(atPath: aside, toPath: path)
            } else {
                XCTAssertEqual(chmod(path, kind == "file" ? 0o600 : 0o700), 0)
            }
            XCTAssertTrue(onDisk().contains("Plan"), "it was readable all along")
            XCTAssertNoThrow(try store.encryptAll(), kind)
            XCTAssertFalse(store.snapshot().cannotLock, kind)
            XCTAssertFalse(onDisk().contains("Plan") || onDisk().contains("Other"), kind)
        }
    }

    func testAnUnfinishedWriteOfADayGoesOrIsSaid() throws {
        let backend = SoftwareVaultBackend(keyId: "test")
        let (store, _) = readableLists(backend)
        let draft = "2026-12-23/.seg-09-0a1b2c3d.0a1b2c3d.tmp", path = root.appendingPathComponent(draft).path
        try Data("Draft.swift".utf8).write(to: URL(fileURLWithPath: path))
        XCTAssertEqual(chflags(path, UInt32(UF_IMMUTABLE)), 0)
        defer { chflags(path, 0) }
        store.configure(vaultOn: true, retentionDays: 7)
        store.flush()
        XCTAssertTrue(store.snapshot().cannotLock)
        XCTAssertFalse(onDisk().contains("Plan"), "the day beside it is sealed all the same")
        XCTAssertThrowsError(try store.encryptAll())
        XCTAssertEqual(chflags(path, 0), 0)
        XCTAssertNoThrow(try store.encryptAll())
        XCTAssertFalse(store.snapshot().cannotLock)
        XCTAssertNil(files()[draft])
        // Forgetting takes one along as well, vault or not.
        try Data("Draft.swift".utf8).write(to: URL(fileURLWithPath: path))
        store.forgetAll()
        XCTAssertFalse(onDisk().contains("Draft"))
    }

    func testPlacesThatCouldNotBeSavedWhileOpenComeBackWithTheOthers() throws {
        // How it gets to be written after all.
        let ways: [(String, (AmbientTraceStore) throws -> Void)] = [
            ("next event", { $0.write([]) }), ("encrypt", { try $0.encryptAll() }), ("relock", { $0.relock(); $0.prune() }),
            ("setting", { $0.configure(vaultOn: true, retentionDays: 30) }), ("vault off", { $0.configure(vaultOn: false, retentionDays: 7) }),
        ]
        for (way, retry) in ways {
            tearDownFiles()
            let backend = TraceFailingBackend(), store = makeStore(vault: true, backend: backend)
            let office = named("Office", .never, tokens: ["t-office"], in: store)
            _ = named("Gym", tokens: ["t-gym"], in: store)
            try store.unlockPlaces(reason: "test")
            backend.isAvailable = false
            var renamed = office
            renamed.label = "Studio"
            store.savePlace(renamed)
            XCTAssertTrue(store.snapshot().cannotLock, way)
            backend.isAvailable = true
            try retry(store)
            store.flush()
            XCTAssertFalse(store.snapshot().cannotLock, way)

            let next = makeStore(vault: way != "vault off", backend: backend)
            if way != "vault off" { try next.unlockPlaces(reason: "test") }
            XCTAssertEqual(Set(next.places.map(\.name.label)), ["Studio", "Gym"], way)
            XCTAssertEqual(next.places.first { $0.name.id == office.id }?.tokens, ["t-office"], way)
            XCTAssertEqual(next.places.first { $0.name.id == office.id }?.name.policy, .never, way)
        }
    }

    func testSwitchingTheVaultOffAfterItCouldNotSealLosesNothing() throws {
        let backend = TraceFailingBackend()
        let (store, _) = readableLists(backend)
        backend.isAvailable = false
        store.configure(vaultOn: true, retentionDays: 7)
        _ = named("Gym", tokens: ["t-gym"], in: store)
        store.forget(ids: ["later"])
        store.configure(vaultOn: false, retentionDays: 7)
        store.flush()
        XCTAssertFalse(store.snapshot().cannotLock)
        _ = named("Library", tokens: ["t-library"], in: store)
        for store in [store, makeStore(backend: backend)] {
            XCTAssertEqual(Set(store.places.map(\.name.label)), ["Office", "Gym", "Library"])
            XCTAssertEqual(store.places.first { $0.name.label == "Office" }?.tokens, ["t-office"])
            XCTAssertTrue(store.isForgotten(id: "gone", start: noon, end: nil))
            XCTAssertTrue(store.isForgotten(id: "later", start: noon, end: nil))
        }
    }

    func testWithTheVaultOnTheListsAreNeverReadableNotEvenByDecryptingAll() throws {
        let backend = SoftwareVaultBackend(keyId: "test")
        let (store, _) = readableLists(backend)
        // Left behind by a write that was cut short.
        try Data("Office".utf8).write(to: root.appendingPathComponent(".places.json.0a1b2c3d.tmp"))
        store.configure(vaultOn: true, retentionDays: 7)
        store.flush()
        XCTAssertFalse(files().keys.contains { $0.hasSuffix(".tmp") })
        try store.decryptAll(reason: "test")
        for name in ["places.json", "forgotten.json"] {
            XCTAssertTrue(text(name).split(separator: "\n").allSatisfy { $0.hasPrefix("#\t") }, name)
        }
        XCTAssertFalse(onDisk().contains("Office") || onDisk().contains("gone"))
        try store.unlockPlaces(reason: "test")
        XCTAssertEqual(store.places.map(\.name.label), ["Office"])
    }

    func testADamagedListIsNotWrittenOver() throws {
        let broken = "[{\"name\":{\"label\":\"Clin"
        let backend = SoftwareVaultBackend(keyId: "test")
        let (first, _) = readableLists(backend)
        first.flush()
        for name in ["places.json", "forgotten.json"] { try Data(broken.utf8).write(to: root.appendingPathComponent(name)) }
        let store = makeStore(backend: backend)
        _ = named("Gym", tokens: ["t"], in: store)
        store.forget(ids: ["later"])
        for name in ["places.json", "forgotten.json"] { XCTAssertTrue(text(name).contains(broken), name) }
        XCTAssertEqual(makeStore(backend: backend).places.map(\.name.label), ["Gym"])
        // It is sealed like the rest.
        store.configure(vaultOn: true, retentionDays: 7)
        store.flush()
        XCTAssertFalse(store.snapshot().cannotLock)
        XCTAssertFalse(onDisk().contains("Clin"))
    }

    func testAFingerThatIsNotGivenOpensNothing() throws {
        let store = makeStore(vault: true, backend: SoftwareVaultBackend(keyId: "test") { _, _ in throw AmbientVaultError.authenticationCanceled })
        _ = named("Office", tokens: ["t"], in: store)
        let before = files()
        XCTAssertThrowsError(try store.unlockPlaces(reason: "test"))
        XCTAssertThrowsError(try store.decryptAll(reason: "test"))
        XCTAssertEqual(store.snapshot().places, [])
        XCTAssertTrue(store.snapshot().placesLocked)
        XCTAssertEqual(files(), before)
    }

    func testAnEventForgottenBeforeARelaunchDoesNotComeBackFromAnIPhone() throws {
        let backend = SoftwareVaultBackend(keyId: "test")
        let stay = place("Mitte", at: noon, end: noon + 60)
        let first = makeStore(vault: true, backend: backend)
        _ = exchange(first, [stay])
        first.forget(ids: [stay.id])
        // Nobody can tell while it is locked. Once it is not, it goes, also from the disk.
        for opensForGood in [false, true] {
            let store = makeStore(vault: true, backend: backend)
            _ = exchange(store, [stay])
            if opensForGood {
                store.configure(vaultOn: false, retentionDays: 7)
                try store.decryptAll(reason: "test")
            } else {
                try store.unlock(day: "2026-12-23", reason: "test")
            }
            XCTAssertEqual(store.snapshot().events, [])
            XCTAssertFalse(files().filter { $0.key.contains("seg-") }.values.contains { String(decoding: $0, as: UTF8.self).contains(stay.id) })
            XCTAssertEqual(exchange(store).forgotten, [stay.id])
        }
    }

    func testARowCannotBeMovedToTheOtherList() throws {
        let backend = SoftwareVaultBackend(keyId: "test")
        let store = makeStore(vault: true, backend: backend)
        _ = named("Office", tokens: ["t"], in: store)
        store.forget(ids: ["x"])
        try Data(text("forgotten.json").utf8).write(to: root.appendingPathComponent("places.json"))
        let next = makeStore(vault: true, backend: backend)
        try next.unlockPlaces(reason: "test")
        XCTAssertEqual(next.places, [])
    }

    // MARK: Forgetting

    func testOneEventIsForgottenWhileLockedAndStaysForgotten() throws {
        let backend = SoftwareVaultBackend(keyId: "test")
        let store = makeStore(vault: true, backend: backend)
        let one = work("Xcode", at: noon), two = work("Safari", at: noon + 700)
        write([one, two], to: store)
        store.forget(ids: [one.id])
        XCTAssertFalse(files().filter { $0.key.contains("seg-") }.values.contains { String(decoding: $0, as: UTF8.self).contains(one.id) })
        XCTAssertEqual(store.snapshot().locked, ["2026-12-23": 1])
        // Not even its next line brings it back, in this launch or another.
        write([one], to: store)
        let again = makeStore(vault: true, backend: backend)
        write([one], to: again)
        try again.unlock(day: "2026-12-23", reason: "test")
        XCTAssertEqual(again.snapshot().events.map(\.id), [two.id])
    }

    func testAnHourIsForgottenWhileLocked() throws {
        let store = makeStore(vault: true)
        let before = work("Mail", at: noon - 7_200, for: 60), across = work("Xcode", at: noon - 600, for: 1_200)
        let inside = work("Safari", at: noon + 900), after = work("Notes", at: noon + 3_700, for: 60)
        clock.set(noon + 7_200)
        write([before, across, inside, after], to: store)
        store.forget(AmbientTraceRange(from: noon, to: noon + 3_600))
        let left = onDisk()
        XCTAssertFalse(files().keys.contains { $0.contains("seg-09-") })
        XCTAssertFalse(left.contains(across.id), "what reaches into the hour goes with it")
        try store.unlock(day: "2026-12-23", reason: "test")
        XCTAssertEqual(store.snapshot().events.map(\.id), [before.id, after.id])
    }

    func testForgettingUpToNowLeavesRoomForWhatComesNext() {
        let store = makeStore()
        clock.set(noon + 600)
        write([work("Xcode", at: noon)], to: store)
        store.forget(AmbientTraceRange(from: noon, to: noon + 3_600))
        XCTAssertEqual(store.snapshot().events, [])
        clock.set(noon + 700)
        write([work("Safari", at: noon + 601, for: 60)], to: store)
        XCTAssertEqual(store.snapshot().events.compactMap { $0.work?.app }, ["Safari"])
        store.forgetAll()
        XCTAssertEqual(store.snapshot().events, [])
        XCTAssertFalse(files().keys.contains { $0.contains("seg-") })
    }

    // MARK: Retention

    func testDaysAndEventsGoWhenTheirTimeIsUp() {
        let store = makeStore(days: 30)
        write([work("Xcode", at: noon, days: 30), work("Safari", at: noon, days: 7)], to: store)
        clock.set(noon + 8 * 86_400)
        store.prune()
        XCTAssertEqual(store.snapshot().events.compactMap { $0.work?.app }, ["Xcode"])
        XCTAssertFalse(onDisk().contains("Safari"))
        store.configure(vaultOn: false, retentionDays: 7)
        store.flush()
        XCTAssertEqual(store.snapshot().events, [])
        XCTAssertEqual(files(), [:])
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("2026-12-23").path))
    }

    func testLockedEventsHaveTheirTimeToo() {
        let store = makeStore(vault: true, days: 30)
        write([work("Xcode", at: noon, days: 30), work("Safari", at: noon, days: 7)], to: store)
        clock.set(noon + 8 * 86_400)
        store.prune()
        XCTAssertEqual(store.snapshot().locked, ["2026-12-23": 1])
    }

    func testSessionWritesNotOneByte() {
        let store = makeStore(days: 0)
        write([work("Xcode", at: noon), place("Mitte", at: noon)], to: store)
        store.forget(ids: ["x"])
        XCTAssertEqual(store.snapshot().events.count, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        XCTAssertEqual(makeStore(days: 0).snapshot().events, [], "and nothing is there after a relaunch")
    }

    func testGoingToSessionRemovesWhatWasWritten() {
        let store = makeStore()
        write([work("Xcode", at: noon)], to: store)
        store.configure(vaultOn: false, retentionDays: 0)
        store.flush()
        XCTAssertFalse(files().keys.contains { $0.contains("seg-") })
        XCTAssertEqual(store.snapshot().events.count, 1, "it is there until Yap quits")
    }

    // MARK: Places

    func testAPlacesTokensStayInItsOwnFile() throws {
        let store = makeStore()
        let office = AmbientTracePlaceName(label: "Office", rev: 1)
        let token = String(repeating: "ab", count: 16)
        store.savePlace(office, tokens: [token])
        var renamed = office
        renamed.label = "Studio"
        store.savePlace(renamed)
        XCTAssertEqual(store.places.map(\.tokens), [[token]])
        let request = AmbientTraceSyncRequest(deviceId: "phone", deviceName: "iPhone", deviceClass: .iphone)
        let response = try store.exchange(
            request, deviceId: "phone", macId: "mac", macName: "Mac", keeps: true, keepsDeviceEvents: true)
        XCTAssertEqual(response.places.map(\.label), ["Studio"])
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(response), as: UTF8.self).contains(token))
        var gone = renamed
        gone.deleted = true
        store.savePlace(gone)
        XCTAssertFalse(onDisk().contains(token))
        XCTAssertFalse(onDisk().contains("Studio"))
        XCTAssertEqual(store.snapshot().places, [])
    }

    // MARK: Sync

    private func exchange(
        _ store: AmbientTraceStore, _ events: [AmbientTraceEvent] = [], cursor: Double = 0, forgotten: [String] = [],
        ranges: [AmbientTraceRange] = [], keeps: Bool = true, keepsDeviceEvents: Bool = true
    ) -> AmbientTraceSyncResponse {
        do {
            return try send(
                store, events, cursor: cursor, forgotten: forgotten, ranges: ranges, keeps: keeps, keepsDeviceEvents: keepsDeviceEvents)
        } catch {
            XCTFail("\(error)")
            return AmbientTraceSyncResponse(macId: "", macName: "")
        }
    }

    @discardableResult
    private func send(
        _ store: AmbientTraceStore, _ events: [AmbientTraceEvent] = [], cursor: Double = 0, forgotten: [String] = [],
        ranges: [AmbientTraceRange] = [], places: [AmbientTracePlaceName] = [], keeps: Bool = true, keepsDeviceEvents: Bool = true
    ) throws -> AmbientTraceSyncResponse {
        try store.exchange(
            AmbientTraceSyncRequest(
                deviceId: "phone", deviceName: "iPhone", deviceClass: .iphone, cursor: cursor, events: events,
                forgotten: forgotten, forgottenRanges: ranges, places: places),
            deviceId: "phone", macId: "mac", macName: "Mac Studio", keeps: keeps, keepsDeviceEvents: keepsDeviceEvents)
    }

    func testOnlyWhatChangedSinceTheCursorIsSentAndOnlyWhatIsThisMacs() {
        let store = makeStore()
        write([work("Xcode", at: noon), work("Safari", at: noon + 700)], to: store)
        let first = exchange(store, [place("Mitte", at: noon)])
        XCTAssertEqual(first.events.compactMap { $0.work?.app }, ["Xcode", "Safari"])
        XCTAssertFalse(first.more)
        XCTAssertEqual(store.snapshot().events.count, 3)
        XCTAssertEqual(exchange(store, cursor: first.cursor).events, [])
        write([work("Mail", at: noon + 1_400)], to: store)
        XCTAssertEqual(exchange(store, cursor: first.cursor).events.compactMap { $0.work?.app }, ["Mail"])
    }

    func testALongListComesInPagesThatFit() throws {
        let store = makeStore()
        let title = String(repeating: "Quarterly planning ", count: 6)
        write((0..<700).map { work("Xcode", at: noon + Double($0) * 20, for: 10, title: "\(title)\($0 % 100)") }, to: store)
        var seen: Set<String> = [], cursor = 0.0, pages = 0
        while true {
            let page = exchange(store, cursor: cursor)
            XCTAssertLessThanOrEqual(try JSONEncoder().encode(page).count, AmbientTraceSyncRequest.maxBodyBytes)
            XCTAssertTrue(seen.isDisjoint(with: page.events.map(\.id)))
            seen.formUnion(page.events.map(\.id))
            XCTAssertGreaterThan(page.cursor, cursor)
            cursor = page.cursor
            pages += 1
            guard page.more, pages < 20 else { break }
        }
        XCTAssertEqual(seen.count, 700)
        XCTAssertGreaterThan(pages, 1)
    }

    func testAnIPhoneSpeaksOnlyForItself() {
        let store = makeStore()
        _ = exchange(store, [work("Xcode", at: noon, device: "phone"), place("Mitte", at: noon, device: "another")])
        XCTAssertEqual(store.snapshot().events, [])
        let snap = AmbientTraceEvent(
            kind: .device, start: noon, end: noon, rev: noon, expires: noon + 86_400, deviceId: "phone", deviceName: "iPhone",
            deviceClass: .iphone, device: .init(type: .snap))
        _ = exchange(store, [snap], keepsDeviceEvents: false)
        _ = exchange(store, [snap], keeps: false)
        XCTAssertEqual(store.snapshot().events, [])
        _ = exchange(store, [snap])
        XCTAssertEqual(store.snapshot().events.count, 1)
    }

    func testWhatCouldNotBeKeptIsRefusedAndTakenWhenItIsSentAgain() throws {
        let backend = TraceFailingBackend()
        let (store, _) = readableLists(backend)
        backend.isAvailable = false
        store.configure(vaultOn: true, retentionDays: 7)
        let one = place("Mitte", at: noon, end: noon + 60), two = place("Wedding", at: noon + 100, end: noon + 200)
        let old = place("Pankow", at: noon - 30 * 86_400, end: noon - 30 * 86_400 + 60)
        for _ in 0..<2 { XCTAssertThrowsError(try send(store, [one, two], forgotten: ["later"])) }
        XCTAssertTrue(store.isForgotten(id: "later", start: noon, end: nil), "forgetting does not wait")
        // What is not for keeping anyway is no reason to have it sent again, and neither is Trace being off.
        XCTAssertNoThrow(try send(store, [old]))
        XCTAssertNoThrow(try send(store, [one], keeps: false))
        XCTAssertNoThrow(try send(store))
        backend.isAvailable = true
        XCTAssertTrue(try send(store, [one, two]).locked)
        try store.unlock(day: "2026-12-23", reason: "test")
        XCTAssertEqual(store.snapshot().events.compactMap { $0.place?.label }, ["Mitte", "Wedding"])
    }

    func testWhatWasKeptOfABatchIsNotWrittenTwice() throws {
        for vault in [false, true] {
            tearDownFiles()
            let backend = SoftwareVaultBackend(keyId: "test"), store = makeStore(vault: vault, backend: backend)
            let today = place("Mitte", at: noon, end: noon + 60)
            let yesterday = place("Wedding", at: noon - 86_400, end: noon - 86_340)
            // Something in the way of the second one's day.
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try Data().write(to: root.appendingPathComponent("2026-12-22"), options: .withoutOverwriting)
            for _ in 0..<3 { XCTAssertThrowsError(try send(store, [today, yesterday])) }
            func lines(_ id: String) -> Int { onDisk().components(separatedBy: id).count - 1 }
            let once = lines(today.id)
            XCTAssertEqual(once, vault ? 1 : 2, "one line, where the id is in the event as well when it is readable")
            try FileManager.default.removeItem(at: root.appendingPathComponent("2026-12-22"))
            // Also by another launch.
            let next = makeStore(vault: vault, backend: backend)
            _ = try send(next, [today, yesterday])
            XCTAssertEqual(lines(today.id), once)
            XCTAssertEqual(lines(yesterday.id), once)
            // What changed since is news.
            var longer = today
            (longer.end, longer.rev) = (noon + 90, noon + 90)
            _ = try send(next, [longer])
            XCTAssertEqual(lines(today.id), 2 * once)
        }
    }

    func testPlacesAreNotToldWhileTraceIsOff() {
        let store = makeStore()
        _ = named("Office", tokens: ["t"], in: store)
        XCTAssertEqual(exchange(store).places.map(\.label), ["Office"])
        XCTAssertEqual(exchange(store, keeps: false).places, [])
    }

    func testForgettingReachesAcrossAlsoWhileOffOrLocked() {
        for (vault, keeps) in [(false, true), (false, false), (true, true)] {
            let store = makeStore(vault: vault)
            let one = work("Xcode", at: noon), two = work("Safari", at: noon + 700)
            write([one, two], to: store)
            let response = exchange(store, forgotten: [one.id], ranges: [.init(from: noon + 650, to: noon + 800)], keeps: keeps)
            XCTAssertEqual(response.forgotten, [one.id])
            XCTAssertEqual(response.forgottenRanges.count, 1)
            XCTAssertFalse(files().keys.contains { $0.contains("seg-") }, "vault \(vault), keeps \(keeps)")
            store.forgetAll()
            tearDownFiles()
        }
    }

    private func tearDownFiles() { try? FileManager.default.removeItem(at: root) }

    func testLockedAndSessionSendNoEvents() {
        let locked = makeStore(vault: true)
        write([work("Xcode", at: noon)], to: locked)
        let response = exchange(locked, [place("Mitte", at: noon)], cursor: 5)
        XCTAssertTrue(response.locked)
        XCTAssertEqual(response.events, [])
        XCTAssertEqual(response.cursor, 5)
        XCTAssertEqual(locked.snapshot().locked, ["2026-12-23": 2], "what the iPhone sent is sealed as well")
        XCTAssertFalse(onDisk().contains("Mitte"))
        tearDownFiles()
        let session = makeStore(days: 0)
        write([work("Xcode", at: noon)], to: session)
        XCTAssertEqual(exchange(session).events, [])
    }
}

/// `POST /v1/trace` as the server answers it.
final class PhoneSyncTraceTests: XCTestCase {
    private var root: URL!
    private let now = 1_798_016_400.0

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("trace-sync-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func rig(
        vault: Bool, enabled: Bool = true, hasTrace: Bool = true, backend: AmbientVaultKeyBackend = SoftwareVaultBackend(),
        states: TraceStates? = nil
    ) throws
        -> (engine: PhoneSyncEngine, store: AmbientTraceStore, headers: [String: String])
    {
        let now = now
        let store = AmbientTraceStore(
            root: root.appendingPathComponent("trace"), backend: backend, keys: TraceTestKey(),
            now: { Date(timeIntervalSince1970: now) })
        store.configure(vaultOn: vault, retentionDays: 7)
        var host = PhoneSyncEngine.Host(readConfig: { Config() }, applyConfig: { _ in })
        host.historyURL = root.appendingPathComponent("history.jsonl")
        host.macName = { "Mac Studio" }
        host.macId = { "mac" }
        host.now = { Date(timeIntervalSince1970: now) }
        if hasTrace {
            host.trace = PhoneSyncTraceHost(
                store: store,
                state: { states?.next() ?? .init(enabled: enabled, keepsDeviceEvents: true, vaultLocked: vault) })
        }
        let devices = PhoneSyncDeviceStore(url: root.appendingPathComponent("devices.json"))
        let token = try devices.pair(deviceId: "phone", deviceName: "iPhone", now: Date(timeIntervalSince1970: now))
        let engine = PhoneSyncEngine(
            host: host, devices: devices, stateURL: root.appendingPathComponent("state.json"),
            diagnosticLog: PhoneSyncDiagnosticLog(url: root.appendingPathComponent("iphone.log")))
        store.write([AmbientTraceEvent(
            kind: .work, start: now - 600, end: now, rev: now, expires: now + 86_400, deviceId: "mac", deviceName: "Mac Studio",
            deviceClass: .mac, work: .init(appId: "com.apple.dt.Xcode", app: "Xcode", title: "Plan.swift"))])
        store.flush()
        return (engine, store, ["authorization": "Bearer \(token)"])
    }

    private func body(_ events: [AmbientTraceEvent] = []) throws -> Data {
        try JSONEncoder().encode(AmbientTraceSyncRequest(
            deviceId: "phone", deviceName: "iPhone", deviceClass: .iphone, cursor: 5, events: events))
    }

    private func post(_ engine: PhoneSyncEngine, _ headers: [String: String], _ body: Data) async -> PhoneSyncHTTPResponse {
        await engine.respond(
            to: PhoneSyncHTTPRequest(method: "POST", path: "/v1/trace", headers: headers, body: body),
            connection: PhoneSyncConnectionInfo(localHost: nil, port: 1, tailscaleHost: nil))
    }

    func testAPairedIPhoneGetsTheSpansAndNobodyElseDoes() async throws {
        let rig = try rig(vault: false)
        let response = await post(rig.engine, rig.headers, try body())
        XCTAssertEqual(response.status, 200)
        let answer = try JSONDecoder().decode(AmbientTraceSyncResponse.self, from: response.body)
        XCTAssertEqual(answer.events.compactMap { $0.work?.title }, ["Plan.swift"])
        XCTAssertFalse(answer.locked)

        let stranger = await post(rig.engine, [:], try body())
        XCTAssertEqual(stranger.status, 401)
        XCTAssertTrue(PhoneSyncEngine.needsPairedDevice("/v1/trace"))
        XCTAssertEqual(
            rig.engine.refusalBeforeBody(for: PhoneSyncHTTPRequest(method: "POST", path: "/v1/trace"))?.status, 401)
        let page = await post(rig.engine, rig.headers.merging(["origin": "https://example.com"]) { $1 }, try body())
        XCTAssertEqual(page.status, 403)
    }

    func testWithTheVaultOnTheReplyHasNoSpans() async throws {
        let rig = try rig(vault: true)
        let response = await post(rig.engine, rig.headers, try body())
        XCTAssertEqual(response.status, 200)
        let text = String(decoding: response.body, as: UTF8.self)
        XCTAssertFalse(text.contains("Xcode"))
        XCTAssertFalse(text.contains("Plan"))
        let answer = try JSONDecoder().decode(AmbientTraceSyncResponse.self, from: response.body)
        XCTAssertTrue(answer.locked)
        XCTAssertEqual(answer.events, [])
    }

    func testASwitchThatIsFlippedMeanwhileTakesEverythingOutOfTheReply() async throws {
        let on = PhoneSyncTraceHost.State(enabled: true, keepsDeviceEvents: true, vaultLocked: false)
        var locked = on, off = on
        (locked.vaultLocked, off.enabled) = (true, false)
        for (before, after, isEmpty) in [(on, on, false), (on, locked, true), (locked, on, true), (on, off, true), (off, off, true), (off, on, true)] {
            try? FileManager.default.removeItem(at: root.appendingPathComponent("trace"))
            let rig = try rig(vault: false, states: TraceStates([before, after]))
            rig.store.savePlace(AmbientTracePlaceName(label: "Office", rev: 1), tokens: ["t"])
            let response = await post(rig.engine, rig.headers, try body())
            XCTAssertEqual(response.status, 200)
            let answer = try JSONDecoder().decode(AmbientTraceSyncResponse.self, from: response.body)
            XCTAssertEqual(answer.places.isEmpty, isEmpty)
            XCTAssertEqual(answer.events.isEmpty, isEmpty)
            XCTAssertEqual(String(decoding: response.body, as: UTF8.self).contains("Office"), !isEmpty)
            XCTAssertEqual(answer.locked, before.vaultLocked || after.vaultLocked)
            if isEmpty { XCTAssertEqual(answer.cursor, 5) }
        }
    }

    func testAMacThatCannotSealWhatItWasSentDoesNotSayItHasIt() async throws {
        let backend = TraceFailingBackend()
        let rig = try rig(vault: true, backend: backend)
        let stay = AmbientTraceEvent(
            kind: .place, start: now - 600, end: now, rev: now, expires: now + 86_400, deviceId: "phone", deviceName: "iPhone",
            deviceClass: .iphone, place: .init(label: "Mitte", precision: .city, devices: ["phone"]))
        backend.isAvailable = false
        // The hour it is in has a key already; another launch has none.
        let next = try self.rig(vault: true, backend: backend)
        let refused = await post(next.engine, next.headers, try body([stay]))
        XCTAssertEqual(refused.status, 503)
        XCTAssertFalse(String(decoding: refused.body, as: UTF8.self).contains("Mitte"))
        backend.isAvailable = true
        let taken = await post(next.engine, next.headers, try body([stay]))
        XCTAssertEqual(taken.status, 200)
        XCTAssertTrue(try JSONDecoder().decode(AmbientTraceSyncResponse.self, from: taken.body).locked)
        let store = next.store
        try store.unlock(day: store.dayName(Date(timeIntervalSince1970: stay.start)), reason: "test")
        XCTAssertTrue(store.snapshot().events.contains { $0.id == stay.id })
        withExtendedLifetime(rig.store) {}
    }

    func testTooLargeOffOrAbsent() async throws {
        let on = try rig(vault: false)
        XCTAssertEqual(
            on.engine.contentsLimit(for: PhoneSyncHTTPRequest(method: "POST", path: "/v1/trace", headers: on.headers)), 256 * 1024)
        let large = await post(on.engine, on.headers, Data(repeating: 0x20, count: 256 * 1024 + 1))
        XCTAssertEqual(large.status, 413)
        let nonsense = await post(on.engine, on.headers, Data("nope".utf8))
        XCTAssertEqual(nonsense.status, 400)

        try FileManager.default.removeItem(at: root.appendingPathComponent("trace"))
        let off = try rig(vault: false, enabled: false)
        let quiet = await post(off.engine, off.headers, try body())
        XCTAssertEqual(try JSONDecoder().decode(AmbientTraceSyncResponse.self, from: quiet.body).events, [])
        let absent = try rig(vault: false, hasTrace: false)
        let missing = await post(absent.engine, absent.headers, try body())
        XCTAssertEqual(missing.status, 404)
    }

    func testCapabilitiesSayWhetherThereIsATrace() throws {
        var inventory = PhoneSyncParityInventory()
        XCTAssertFalse(PhoneSyncParityCapabilities(inventory: inventory, state: PhoneSyncParityState()).ambientTrace.available)
        inventory.traceEnabled = true
        let feature = PhoneSyncParityCapabilities(inventory: inventory, state: PhoneSyncParityState()).ambientTrace
        XCTAssertTrue(feature.available)
        XCTAssertEqual(feature.endpoint, "/v1/trace")
    }
}

/// What the app says its switches are, one answer after the other.
final class TraceStates: @unchecked Sendable {
    private let lock = NSLock()
    private var left: [PhoneSyncTraceHost.State]

    init(_ states: [PhoneSyncTraceHost.State]) { left = states }

    func next() -> PhoneSyncTraceHost.State { lock.withLock { left.count > 1 ? left.removeFirst() : left[0] } }
}

/// A Secure Enclave that comes and goes.
final class TraceFailingBackend: AmbientVaultKeyBackend, @unchecked Sendable {
    private let real = SoftwareVaultBackend(keyId: "test")
    private let lock = NSLock()
    private var available = true
    var isAvailable: Bool {
        get { lock.withLock { available } }
        set { lock.withLock { available = newValue } }
    }
    var isHardwareBacked: Bool { false }

    func ensurePublicKey() throws -> (keyId: String, publicKey: P256.KeyAgreement.PublicKey) {
        guard isAvailable else { throw AmbientVaultError.secureEnclaveUnavailable }
        return try real.ensurePublicKey()
    }

    func unwrapDEK(envelope: AmbientVaultEnvelope, reason: String, allowAuthReuseSeconds: TimeInterval) throws -> SymmetricKey {
        try real.unwrapDEK(envelope: envelope, reason: reason, allowAuthReuseSeconds: allowAuthReuseSeconds)
    }
}

struct TraceTestKey: AmbientTraceKeyProvider {
    var byte: UInt8 = 7
    func key() -> SymmetricKey { SymmetricKey(data: Data(repeating: byte, count: 32)) }
}

final class TraceClock: @unchecked Sendable {
    private let lock = NSLock()
    private var seconds: Double

    init(_ seconds: Double) { self.seconds = seconds }

    var date: Date { lock.withLock { Date(timeIntervalSince1970: seconds) } }
    func set(_ next: Double) { lock.withLock { seconds = next } }
    func advance(_ by: Double) { lock.withLock { seconds += by } }
}

final class TraceCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    var count: Int { lock.withLock { value } }
    func add() { lock.withLock { value += 1 } }
}
