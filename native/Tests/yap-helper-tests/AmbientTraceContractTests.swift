import Foundation
import XCTest
@testable import yap_helper

/// Holds the Mac to `docs/fixtures/trace-v1.json`. `YapTraceContractTests` holds the iPhone to
/// the same file.
final class AmbientTraceContractTests: XCTestCase {
    private var fixture: [String: Any] = [:]

    override func setUpWithError() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("docs/fixtures/trace-v1.json"))
        fixture = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    // MARK: Reading the fixture

    private func list(_ key: String) throws -> [[String: Any]] {
        let list = try XCTUnwrap(fixture[key] as? [[String: Any]], key)
        XCTAssertFalse(list.isEmpty, key)
        return list
    }

    private func decode<T: Decodable>(_ type: T.Type, _ object: Any) throws -> T {
        try JSONDecoder().decode(type, from: JSONSerialization.data(withJSONObject: object))
    }

    private func encode(_ value: some Encodable) throws -> NSDictionary {
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
        return try XCTUnwrap(object as? NSDictionary)
    }

    private func name(_ entry: [String: Any]) -> String { entry["name"] as? String ?? "" }

    // MARK: Events

    func testGoldenEventsReadAndWriteTheSame() throws {
        for golden in try list("events") {
            let event = try decode(AmbientTraceEvent.self, golden)
            XCTAssertEqual(try encode(event), golden as NSDictionary, event.id)
            XCTAssertEqual(AmbientTraceSanitizer.event(event), event, "cleaning twice changes nothing")
        }
    }

    func testWhatMayNotBeKeptIsCleanedOrRefusedOnReadingAndOnWriting() throws {
        for entry in try list("cleaning") {
            let raw = try XCTUnwrap(entry["in"])
            guard let expected = entry["out"] as? NSDictionary else {
                XCTAssertThrowsError(try decode(AmbientTraceEvent.self, raw), name(entry))
                continue
            }
            XCTAssertEqual(try encode(decode(AmbientTraceEvent.self, raw)), expected, name(entry))
        }
        // An event put together in memory is cleaned on its way out as well.
        let event = AmbientTraceEvent(
            kind: .work, start: 1_798_000_000.9, end: 1_798_000_060.2, rev: 1_798_000_060, expires: 1_798_600_000,
            deviceId: "mac", deviceName: "Mac\nStudio", deviceClass: .mac,
            work: .init(appId: "com.apple.Safari", app: "Safari", title: "Bank", host: "https://www.bank.example/a?b=c"))
        let written = try encode(event)
        XCTAssertEqual(written["deviceName"] as? String, "Mac Studio")
        XCTAssertEqual(written["start"] as? Double, 1_798_000_000)
        let work = try XCTUnwrap(written["work"] as? [String: Any])
        XCTAssertNil(work["title"])
        XCTAssertEqual(work["host"] as? String, "bank.example")
    }

    func testOnlyTheKeysInTheContractAreEverWritten() throws {
        let keys = try XCTUnwrap(fixture["keys"] as? [String: [String]])
        XCTAssertEqual(AmbientTraceEvent.CodingKeys.allCases.map(\.rawValue), keys["event"])
        XCTAssertEqual(AmbientTraceEvent.Work.CodingKeys.allCases.map(\.rawValue), keys["work"])
        XCTAssertEqual(AmbientTraceEvent.Place.CodingKeys.allCases.map(\.rawValue), keys["place"])
        XCTAssertEqual(AmbientTraceEvent.DeviceEvent.CodingKeys.allCases.map(\.rawValue), keys["device"])
        XCTAssertEqual(AmbientTracePlaceName.CodingKeys.allCases.map(\.rawValue), keys["placeName"])
        XCTAssertEqual(AmbientTraceSyncRequest.CodingKeys.allCases.map(\.rawValue), keys["request"])
        XCTAssertEqual(AmbientTraceSyncResponse.CodingKeys.allCases.map(\.rawValue), keys["response"])

        let allowed = Set(keys.values.joined())
        let forbidden = [
            "lat", "lon", "coord", "geo", "cell", "token", "url", "link", "path", "query", "clip", "text", "body", "image",
        ]
        for key in allowed {
            for word in forbidden { XCTAssertFalse(key.lowercased().contains(word), "\(key) reads like \(word)") }
        }
        func check(_ object: Any) {
            if let list = object as? [Any] { list.forEach(check) }
            guard let dictionary = object as? [String: Any] else { return }
            XCTAssertTrue(Set(dictionary.keys).isSubset(of: allowed), "\(Set(dictionary.keys).subtracting(allowed))")
            dictionary.values.forEach(check)
        }
        for golden in try list("events") { check(try encode(decode(AmbientTraceEvent.self, golden))) }
        let wire = try XCTUnwrap(fixture["wire"] as? [String: Any])
        check(try encode(decode(AmbientTraceSyncRequest.self, XCTUnwrap(wire["request"]))))
        check(try encode(decode(AmbientTraceSyncResponse.self, XCTUnwrap(wire["response"]))))
    }

    // MARK: Words

    func testTitlesHostsAndLabels() throws {
        let cleaners: [(String, (String) -> String?)] = [
            ("titles", AmbientTraceSanitizer.title), ("hosts", AmbientTraceSanitizer.host), ("labels", AmbientTraceSanitizer.label),
        ]
        for (key, clean) in cleaners {
            for entry in try list(key) {
                let raw = try XCTUnwrap(entry["in"] as? String)
                let result = clean(raw)
                XCTAssertEqual(result, entry["out"] as? String, "\(key): \(raw)")
                if let result { XCTAssertEqual(clean(result), result, "\(key), twice: \(raw)") }
            }
        }
    }

    func testNothingIsLongerThanItsLimit() throws {
        let long = String(repeating: "wörd ", count: 5_000)
        let event = AmbientTraceEvent(
            kind: .work, start: 1_798_000_000, rev: 1_798_000_000, expires: 1_798_600_000,
            deviceId: String(repeating: "d", count: 900), deviceName: long, deviceClass: .mac,
            work: .init(
                appId: String(repeating: "a", count: 900), app: long, title: long, topic: long, depth: .topic,
                switches: .max))
        let clean = try XCTUnwrap(AmbientTraceSanitizer.event(event))
        XCTAssertLessThanOrEqual(clean.deviceId.count, 64)
        XCTAssertLessThanOrEqual(clean.deviceName.count, 64)
        XCTAssertLessThanOrEqual(try XCTUnwrap(clean.work).appId.count, 128)
        XCTAssertLessThanOrEqual(try XCTUnwrap(clean.work).app.count, 64)
        XCTAssertLessThanOrEqual(try XCTUnwrap(clean.work?.title).count, 120)
        XCTAssertLessThanOrEqual(try XCTUnwrap(clean.work?.topic).count, 80)
        XCTAssertEqual(AmbientTraceSanitizer.event(clean), clean)
        XCTAssertLessThanOrEqual(try XCTUnwrap(AmbientTraceSanitizer.label(long)).count, 48)
        // A letter under a pile of accents is one character, and not a way around the limit.
        XCTAssertNil(AmbientTraceSanitizer.line("e" + String(repeating: "\u{0301}", count: 5_000), limit: 48))
    }

    // MARK: The wire

    func testWireBodiesReadAndWriteTheSame() throws {
        let wire = try XCTUnwrap(fixture["wire"] as? [String: Any])
        let request = try XCTUnwrap(wire["request"] as? NSDictionary)
        XCTAssertEqual(try encode(decode(AmbientTraceSyncRequest.self, request)), request)
        for key in ["response", "lockedResponse"] {
            let response = try XCTUnwrap(wire[key] as? NSDictionary)
            XCTAssertEqual(try encode(decode(AmbientTraceSyncResponse.self, response)), response, key)
        }
    }

    func testOneBadEntryIsDroppedAloneAndALockedReplyHasNoEvents() throws {
        let wire = try XCTUnwrap(fixture["wire"] as? [String: Any])
        var request = try XCTUnwrap(wire["request"] as? [String: Any])
        let events = try XCTUnwrap(request["events"] as? [Any])
        request["events"] = [["nonsense": true], 7] + events
        XCTAssertEqual(try decode(AmbientTraceSyncRequest.self, request).events.count, events.count)

        var response = try XCTUnwrap(wire["response"] as? [String: Any])
        response["locked"] = true
        XCTAssertEqual(try decode(AmbientTraceSyncResponse.self, response).events, [])
        response["v"] = 2
        XCTAssertThrowsError(try decode(AmbientTraceSyncResponse.self, response))
    }

    // MARK: Spans

    func testWorkCoalescesAsInTheFixture() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        for entry in try list("work") {
            var coalescer = AmbientTraceWorkCoalescer(calendar: calendar)
            var spans: [String: AmbientTraceWorkCoalescer.Span] = [:]
            for step in try XCTUnwrap(entry["steps"] as? [[String: Any]]) {
                let at = try XCTUnwrap(step["at"] as? Double)
                let changed: [AmbientTraceWorkCoalescer.Span]
                switch step["do"] as? String {
                case "focus":
                    changed = coalescer.focus(.init(
                        appId: try XCTUnwrap(step["appId"] as? String), app: try XCTUnwrap(step["app"] as? String),
                        title: step["title"] as? String, host: step["host"] as? String), at: at)
                case "close": changed = coalescer.close(at: at, resumable: step["resumable"] as? Bool ?? true)
                case "checkpoint": changed = coalescer.checkpoint(at: at)
                case "topic":
                    changed = coalescer.setTopic(
                        try XCTUnwrap(step["topic"] as? String), of: try XCTUnwrap(coalescer.current?.id))
                default: return XCTFail("unknown step")
                }
                for span in changed { spans[span.id] = span }
            }
            let found = spans.values.sorted { $0.start < $1.start }.map { span in
                var out: [String: Any] = [
                    "app": span.focus.app, "start": span.start, "end": span.end, "switches": span.switches,
                ]
                out["title"] = span.focus.title
                out["host"] = span.focus.host
                out["topic"] = span.topic
                return out as NSDictionary
            }
            XCTAssertEqual(found, entry["spans"] as? [NSDictionary], name(entry))
        }
    }

    func testStaysMergeAsInTheFixture() throws {
        for entry in try list("stays") {
            let events = try decode([AmbientTraceEvent].self, XCTUnwrap(entry["events"]))
            for order in [events, events.reversed()] {
                let found = AmbientTraceCoalescer.stays(order).map { stay in
                    var out: [String: Any] = [
                        "id": stay.id, "label": stay.label, "precision": stay.precision.rawValue, "start": stay.start,
                        "devices": stay.devices, "eventIds": stay.eventIds,
                    ]
                    out["end"] = stay.end
                    out["placeId"] = stay.placeId
                    return out as NSDictionary
                }
                XCTAssertEqual(found, entry["stays"] as? [NSDictionary], name(entry))
            }
        }
    }

    func testContextLinesAsInTheFixture() throws {
        for entry in try list("contexts") {
            let events = try decode([AmbientTraceEvent].self, XCTUnwrap(entry["events"]))
            let from = try XCTUnwrap(entry["from"] as? Double)
            let to = try XCTUnwrap(entry["to"] as? Double)
            XCTAssertEqual(
                AmbientTraceCoalescer.context(from: from, to: to, deviceId: entry["deviceId"] as? String, in: events),
                entry["context"] as? String, name(entry))
            XCTAssertEqual(
                AmbientTraceCoalescer.summary(from: from, to: to, in: events), entry["summary"] as? String, name(entry))
        }
    }

    // MARK: Two devices

    func testForgottenRangesAsInTheFixture() throws {
        for entry in try list("forgotten") {
            let times = try XCTUnwrap(entry["event"] as? [Any])
            let range = try XCTUnwrap(entry["range"] as? [Double])
            var event = try decode(AmbientTraceEvent.self, XCTUnwrap(try list("events").first))
            event.start = try XCTUnwrap(times[0] as? Double)
            event.end = times[1] as? Double
            var forgotten = AmbientTraceForgotten()
            forgotten.add(ranges: [AmbientTraceRange(from: range[0], to: range[1])], at: event.start)
            XCTAssertEqual(forgotten.covers(event), entry["covered"] as? Bool, name(entry))
        }
    }

    func testTheNewestRevisionWinsAndWhatIsForgottenOrOverIsGone() throws {
        let events = try decode([AmbientTraceEvent].self, XCTUnwrap(fixture["events"]))
        var newer = events[0]
        newer.rev += 10
        newer.work?.switches = 9
        let now = events[0].start + 100
        var forgotten = AmbientTraceForgotten()
        for lists in [([newer], events), (events, [newer])] {
            let merged = AmbientTraceMerge.events(lists.0, lists.1, forgotten: forgotten, now: now)
            XCTAssertEqual(merged.count, events.count)
            XCTAssertEqual(merged.first { $0.id == newer.id }?.work?.switches, 9)
        }
        forgotten.add(ids: [newer.id], at: now)
        XCTAssertFalse(AmbientTraceMerge.events(events, forgotten: forgotten, now: now).contains { $0.id == newer.id })
        XCTAssertEqual(AmbientTraceMerge.events(events, forgotten: AmbientTraceForgotten(), now: now + 8 * 86_400), [])

        forgotten.expire(at: now + 44 * 86_400)
        XCTAssertEqual(forgotten.ids.count, 1)
        forgotten.expire(at: now + 45 * 86_400)
        XCTAssertEqual(forgotten.ids.count, 0)
    }

    func testPlacesMergeAndADeletedOneKeepsNoName() throws {
        let office = AmbientTracePlaceName(label: "Office", rev: 1_798_000_000)
        var gone = office
        gone.rev += 1
        gone.deleted = true
        let clean = try XCTUnwrap(AmbientTraceSanitizer.placeName(gone))
        XCTAssertEqual(clean.label, "")
        XCTAssertEqual(AmbientTraceMerge.places([office], [clean], now: 1_798_000_100), [clean])
        XCTAssertEqual(AmbientTraceMerge.places([clean], [office], now: 1_798_000_100), [clean])
        XCTAssertEqual(AmbientTraceMerge.places([clean], [], now: 1_798_000_100 + 46 * 86_400), [])
        var odd = office
        odd.symbol = "House; drop"
        XCTAssertEqual(AmbientTraceSanitizer.placeName(odd)?.symbol, AmbientTraceSanitizer.defaultSymbol)
    }
}
