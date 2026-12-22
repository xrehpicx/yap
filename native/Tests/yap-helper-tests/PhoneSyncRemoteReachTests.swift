import ApplicationServices
import Foundation
import XCTest

@testable import yap_helper

/// Reach: `GET /v1/remote/selection`, the text selected on this Mac.
final class PhoneSyncRemoteReachTests: XCTestCase {
    private var tmp: URL!
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private let connection = PhoneSyncConnectionInfo(localHost: "192.168.1.20", port: 48391)
    private let evil = "https://evil.example"
    private let responseKeys: Set<String> = [
        "ok", "text", "sourceMacName", "charCount", "truncated", "capturedAt", "reason",
    ]

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-remote-reach-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmp)
    }

    // MARK: - Fixtures

    /// Stands in for this Mac: its config, and what has focus on it. Main thread only, except
    /// between requests, when nothing else runs.
    private final class FakeMac: @unchecked Sendable {
        var config = Config()
        var vaultLocked = false
        var unlocked = true
        var trusted = true
        var front: PhoneSyncPasteApp? = PhoneSyncPasteApp(name: "TextEdit", bundleID: "com.apple.TextEdit", pid: 4242)
        var focus: PhoneSyncPasteElement? = PhoneSyncPasteElement(role: "AXTextArea")
        var guards: PhoneSyncSelectionGuards? = PhoneSyncSelectionGuards()
        /// Run as the selected text is read, on the main thread.
        var onRead: (() -> Void)?
        var selected: String?
        /// Answers for the element in place of `selected`, through the code that asks a real one.
        var element: FakeElement?
        /// Looks at the focused element until the app has described itself.
        var settlesAfter = 0
        private(set) var trustAsks = 0
        private(set) var looks = 0
        /// How often the selected text itself was read.
        private(set) var reads = 0

        func environment() -> PhoneSyncSelectionEnvironment {
            PhoneSyncSelectionEnvironment(
                sessionUnlocked: { self.unlocked },
                accessibilityTrusted: {
                    self.trustAsks += 1
                    return self.trusted
                },
                frontmostApp: { self.front },
                focusedElement: { _ in
                    self.looks += 1
                    if self.looks <= self.settlesAfter {
                        return PhoneSyncSelectionElement(
                            focus: PhoneSyncPasteElement(settling: true), selectedText: { nil })
                    }
                    guard let focus = self.focus else { return nil }
                    return PhoneSyncSelectionElement(
                        focus: focus, guards: self.guards,
                        selectedText: {
                            self.reads += 1
                            self.onRead?()
                            if let element = self.element {
                                return try ScreenContext.selectedPrefix(
                                    element.reader(), maxLength: PhoneSyncSelection.maxFetch)
                            }
                            return self.selected.map { ScreenContext.SelectionPrefix(text: $0, clipped: false) }
                        })
                })
        }
    }

    /// An element of another app. What it was asked is kept in order.
    private final class FakeElement {
        var attributes: [String: CFTypeRef] = [:]
        /// `AXStringForRange`, if it has it.
        var string: ((CFRange) -> String)?
        var markerLength: Int?
        var markerText: String?
        /// The question it does not answer, and how that fails.
        var hangsOn: String?
        var failure = AXError.cannotComplete
        private(set) var asked: [String] = []
        private(set) var ranges: [CFRange] = []

        func select(_ location: Int, _ length: Int) {
            var range = CFRange(location: location, length: length)
            attributes[kAXSelectedTextRangeAttribute] = AXValueCreate(.cfRange, &range)
        }

        func reader() -> ScreenContext.SelectionReader {
            func answer(_ name: String, _ value: () -> CFTypeRef?) -> ScreenContext.SelectionReader.Answer {
                asked.append(name)
                if name == hangsOn { return (failure, nil) }
                return value().map { (.success, $0) } ?? (.attributeUnsupported, nil)
            }
            return ScreenContext.SelectionReader(
                attribute: { name in answer(name) { self.attributes[name] } },
                parameterized: { name, parameter in
                    answer(name) {
                        switch name {
                        case kAXStringForRangeParameterizedAttribute:
                            guard let string = self.string else { return nil }
                            var range = CFRange()
                            AXValueGetValue(parameter as! AXValue, .cfRange, &range)
                            self.ranges.append(range)
                            return string(range) as CFString
                        case "AXLengthForTextMarkerRange": return self.markerLength.map { $0 as CFNumber }
                        case "AXStringForTextMarkerRange": return self.markerText.map { $0 as CFString }
                        default: return nil
                        }
                    }
                })
        }
    }

    private func makeRig(_ name: String = "rig", supplied: Bool = true) -> (engine: PhoneSyncEngine, mac: FakeMac) {
        let mac = FakeMac()
        let dir = tmp.appendingPathComponent(name, isDirectory: true)
        let now = t0
        var host = PhoneSyncEngine.Host(
            readConfig: { mac.config },
            applyConfig: { mac.config = $0 },
            historyURL: dir.appendingPathComponent("history.jsonl"),
            macName: { "Raj’s MacBook Pro" },
            macId: { "5F1C0A7E-3B2D-5C4E-9A6F-0D1E2B3C4A5F" },
            fallbackHost: { "192.168.1.20" },
            now: { now })
        host.pasteSettleDelay = 0
        host.remote.session = { PhoneSyncRemoteSession(vaultLocked: mac.vaultLocked) }
        if supplied { host.selectionEnvironment = mac.environment() }
        let engine = PhoneSyncEngine(
            host: host, devices: PhoneSyncDeviceStore(url: dir.appendingPathComponent("devices.json")),
            stateURL: dir.appendingPathComponent("state.json"),
            diagnosticLog: PhoneSyncDiagnosticLog(url: dir.appendingPathComponent("iphone.log")))
        return (engine, mac)
    }

    private func pair(_ engine: PhoneSyncEngine) -> String {
        try! engine.devices.pair(deviceId: "IPHONE-1", deviceName: "Raj’s iPhone", now: t0)
    }

    private func ask(
        _ engine: PhoneSyncEngine, token: String?, method: String = "GET", origin: String? = nil
    ) async -> PhoneSyncHTTPResponse {
        var headers: [String: String] = [:]
        if let token { headers["authorization"] = "Bearer \(token)" }
        if let origin { headers["origin"] = origin }
        return await engine.respond(
            to: PhoneSyncHTTPRequest(method: method, path: PhoneSyncRemoteRoute.selection, headers: headers),
            connection: connection)
    }

    private func object(_ response: PhoneSyncHTTPResponse) throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: response.body) as? [String: Any])
    }

    /// Asks as the paired iPhone, and checks what is true of every reply.
    private func reach(
        _ engine: PhoneSyncEngine, token: String, line: UInt = #line
    ) async throws -> PhoneSyncRemoteSelectionResponse {
        let response = await ask(engine, token: token)
        XCTAssertEqual(response.status, 200, line: line)
        XCTAssertEqual(response.cacheControl, "no-store", line: line)
        XCTAssertEqual(Set(try object(response).keys), responseKeys, line: line)
        let reply = try JSONDecoder().decode(PhoneSyncRemoteSelectionResponse.self, from: response.body)
        XCTAssertEqual(reply.sourceMacName, "Raj’s MacBook Pro", line: line)
        XCTAssertEqual(reply.capturedAt, 1_800_000_000, line: line)
        XCTAssertEqual(reply.ok, reply.text != nil, line: line)
        XCTAssertEqual(reply.ok, reply.reason == nil, line: line)
        XCTAssertEqual(reply.charCount, reply.text?.count ?? 0, line: line)
        return reply
    }

    private func assertDeclined(
        _ engine: PhoneSyncEngine, token: String, _ reason: PhoneSyncSelectionDecline, _ what: String = "",
        line: UInt = #line
    ) async throws {
        let reply = try await reach(engine, token: token, line: line)
        XCTAssertNil(reply.text, what, line: line)
        XCTAssertFalse(reply.truncated, what, line: line)
        XCTAssertEqual(reply.reason, reason.rawValue, what, line: line)
    }

    // MARK: - Who may ask

    func testReachNeedsAPairedIPhoneAndRefusesBrowsers() async throws {
        let (engine, mac) = makeRig()
        let token = pair(engine)
        mac.selected = "the quarterly numbers"
        XCTAssertEqual(PhoneSyncRemoteRoute.selection, "/v1/remote/selection")
        XCTAssertTrue(PhoneSyncRemoteRoute.isRemote(PhoneSyncRemoteRoute.selection))
        XCTAssertTrue(PhoneSyncEngine.needsPairedDevice(PhoneSyncRemoteRoute.selection))

        for forged in [nil, PhoneSyncCrypto.makeToken(), "not-a-token"] {
            let refused = await ask(engine, token: forged)
            XCTAssertEqual(refused.status, 401)
            XCTAssertEqual(refused.headers["WWW-Authenticate"], "Bearer")
            XCTAssertEqual(try object(refused) as? [String: String], ["error": "Unauthorized"])
        }
        // A web page, even one that got hold of a good token.
        for pageToken in [token, nil] {
            let page = await ask(engine, token: pageToken, origin: evil)
            XCTAssertEqual(page.status, 403)
            XCTAssertEqual(try object(page) as? [String: String], ["error": "Forbidden"])
        }
        let posted = await ask(engine, token: token, method: "POST")
        XCTAssertEqual(posted.status, 405)
        XCTAssertEqual(posted.headers["Allow"], "GET")
        // Refused by the server from the headers alone, too.
        func head(_ headers: [String: String]) -> PhoneSyncHTTPRequest {
            PhoneSyncHTTPRequest(method: "GET", path: PhoneSyncRemoteRoute.selection, headers: headers)
        }
        XCTAssertEqual(engine.refusalBeforeBody(for: head([:]))?.status, 401)
        XCTAssertEqual(
            engine.refusalBeforeBody(for: head(["authorization": "Bearer \(token)", "origin": evil]))?.status, 403)
        XCTAssertNil(engine.refusalBeforeBody(for: head(["authorization": "Bearer \(token)"])))
        XCTAssertEqual(mac.trustAsks + mac.looks + mac.reads, 0, "none of them had this Mac look at anything")

        let allowed = try await reach(engine, token: token)
        XCTAssertEqual(allowed.text, "the quarterly numbers")
        engine.devices.unpair(deviceId: "IPHONE-1")
        let unpaired = await ask(engine, token: token)
        XCTAssertEqual(unpaired.status, 401)
        XCTAssertEqual(mac.reads, 1)
    }

    // MARK: - What is sent

    func testReachSendsTheSelectionTrimmed() async throws {
        let (engine, mac) = makeRig()
        let token = pair(engine)
        mac.selected = " \n\t First line\r\n  second\u{1B}[31m 👩‍👩‍👧 line \u{FFFC}\n\n"
        let raw = await ask(engine, token: token)
        XCTAssertTrue(String(decoding: raw.body, as: UTF8.self).contains(#""reason":null"#))
        let reply = try await reach(engine, token: token)
        XCTAssertEqual(reply.text, "First line\n  second[31m 👩‍👩‍👧 line")
        XCTAssertFalse(reply.truncated)
    }

    /// Nothing in the file can touch the clipboard, press a key, or put up a permission prompt.
    func testReachHasNoWayToTheClipboardOrAPrompt() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/yap-helper").standardizedFileURL
        let code = try ["PhoneSyncSelection.swift", "PhoneSyncSecrets.swift"]
            .map { try String(contentsOf: sources.appendingPathComponent($0), encoding: .utf8) }
            .joined(separator: "\n").split(separator: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
        XCTAssertTrue(code.contains("AXIsProcessTrusted()"))
        for word in ["Pasteboard", "CGEvent", "AXIsProcessTrustedWithOptions", "Inserter"] {
            XCTAssertFalse(code.contains(word), word)
        }
    }

    func testReachCapsAt500Characters() async throws {
        let (engine, mac) = makeRig()
        let token = pair(engine)
        mac.selected = "  " + String(repeating: "a", count: 500) + "\n"
        let exact = try await reach(engine, token: token)
        XCTAssertEqual(exact.charCount, 500)
        XCTAssertFalse(exact.truncated, "only blank edges were left out")

        mac.selected = String(repeating: "a", count: 501)
        let over = try await reach(engine, token: token)
        XCTAssertEqual(over.text, String(repeating: "a", count: 500))
        XCTAssertEqual(over.charCount, 500)
        XCTAssertTrue(over.truncated)

        // Never half an emoji.
        mac.selected = String(repeating: "👩‍👩‍👧", count: 600)
        let family = try await reach(engine, token: token)
        XCTAssertTrue(family.truncated)
        XCTAssertLessThanOrEqual(family.charCount, 500)
        XCTAssertEqual(family.text, String(repeating: "👩‍👩‍👧", count: family.charCount))

        // One character can carry any number of marks.
        mac.selected = "start " + String(repeating: "a" + String(repeating: "\u{0301}", count: 500), count: 100)
        let marks = try await reach(engine, token: token)
        XCTAssertTrue(marks.truncated)
        XCTAssertLessThanOrEqual(try XCTUnwrap(marks.text).utf8.count, PhoneSyncSelection.maxBytes)
    }

    // MARK: - How much is read

    func testReachFetchesOnlyTheStartOfAHugeSelection() async throws {
        let (engine, mac) = makeRig()
        let token = pair(engine)
        let element = FakeElement()
        element.select(1_200, 5_000_000)
        element.string = { String(repeating: "a", count: $0.length) }
        element.attributes[kAXSelectedTextAttribute] = "all five megabytes" as CFString
        mac.element = element
        let reply = try await reach(engine, token: token)
        XCTAssertEqual(reply.text, String(repeating: "a", count: 500))
        XCTAssertTrue(reply.truncated)
        XCTAssertEqual(element.ranges.map(\.location), [1_200])
        XCTAssertEqual(element.ranges.map(\.length), [PhoneSyncSelection.maxFetch])
        XCTAssertLessThanOrEqual(PhoneSyncSelection.maxFetch, 2_500)
        XCTAssertFalse(element.asked.contains(kAXSelectedTextAttribute))

        // A short one is read as it is.
        element.select(3, 12)
        let short = try await reach(engine, token: token)
        XCTAssertEqual(short.charCount, 12)
        XCTAssertFalse(short.truncated)
        XCTAssertEqual(element.ranges.last?.length, 12)

        // Only a caret: nothing more is asked.
        element.select(3, 0)
        let before = element.asked.count
        try await assertDeclined(engine, token: token, .empty)
        XCTAssertEqual(element.asked[before...], [kAXSubroleAttribute, kAXSelectedTextRangeAttribute])
    }

    /// Blank space can push the end of what was fetched into what would be sent.
    func testReachNeverSendsASecretCutByTheFetch() async throws {
        let (engine, mac) = makeRig()
        let token = pair(engine)
        let element = FakeElement()
        let start = "Ship it on Thursday. " + String(repeating: "x", count: 200) + " 4111 1111 1111 1111"
        let document = String(repeating: "\n", count: PhoneSyncSelection.maxFetch - start.count + 6) + start
        element.select(0, 5_000_000)
        element.string = { (document as NSString).substring(with: NSRange(location: $0.location, length: $0.length)) }
        mac.element = element
        try await assertDeclined(engine, token: token, .sensitiveText)
    }

    /// A read that ends inside a card number, with enough blank space before the last digits to use
    /// up the tail that is held back. Astra R4: the first 12 digits were sent.
    func testReachRefusesACardCutByTheFetchHoweverItIsSpaced() async throws {
        let (engine, mac) = makeRig()
        let token = pair(engine)
        let limit = PhoneSyncSelection.maxFetch
        let blank = String(repeating: " ", count: 400)
        // What is before the edge, and what is after it.
        let cuts = [
            ("4111 1111 1111" + blank, "1111"), ("4111 1111 1111" + blank + "1", "111"),
            ("4111 1111 1111" + blank + "11", "11"), ("4111 1111 1111" + blank + "111", "1"),
            ("4111-1111-1111" + String(repeating: "-", count: 400) + "11", "11"),
            ("4111\n1111\n1111" + String(repeating: "\n", count: 400) + "1", "111"),
            ("4111 1111 1111" + String(repeating: "\u{200B}", count: 400) + "11", "11"),
            ("411111111111" + blank + "111", "1"), ("4111 1111" + blank + "11", "11 1111"),
            ("3782 822463" + blank + "10", "005"), ("call 415 555 0123 4111 1111 1111" + blank + "1", "111"),
            // The edge runs through a digit that takes two units.
            ("4111 1111 1111" + blank + "1\u{1D7CF}", "\u{1D7CF}\u{1D7CF}"),
        ]
        for (before, after) in cuts {
            // One more unit before it puts the edge inside that digit.
            let shift = before.hasSuffix("\u{1D7CF}") ? 1 : 0
            let lead = "Ship it on Thursday. "
            let filler = String(repeating: "word ", count: 600)
                .prefix(limit + shift - lead.utf16.count - before.utf16.count - 1) + " "
            let document = (lead + filler + before + after + " and more" + blank) as NSString
            let what = "\(before.suffix(3).debugDescription) | \(after)"

            // By range, by marker, and whole: each is cut at the same place.
            let ranged = FakeElement()
            ranged.select(0, 5_000_000)
            ranged.string = { document.substring(with: NSRange(location: $0.location, length: $0.length)) }
            let marked = FakeElement()
            marked.attributes["AXSelectedTextMarkerRange"] = "marker" as CFString
            marked.markerLength = document.length
            marked.markerText = document as String
            let whole = FakeElement()
            whole.attributes[kAXNumberOfCharactersAttribute] = document.length as CFNumber
            whole.attributes[kAXSelectedTextAttribute] = document
            for element in [ranged, marked, whole] {
                let read = try XCTUnwrap(try ScreenContext.selectedPrefix(element.reader(), maxLength: limit), what)
                XCTAssertTrue(read.clipped, what)
                XCTAssertEqual(read.text.utf16.count, limit, what)
                XCTAssertEqual(PhoneSyncSelection.outcome(for: read), .declined(.sensitiveText), what)
                mac.element = element
                try await assertDeclined(engine, token: token, .sensitiveText, what)
            }
            // With little before it, the digits are in the part that would be sent.
            let edge = ScreenContext.SelectionPrefix(text: "Card: " + before, clipped: true)
            XCTAssertEqual(PhoneSyncSelection.outcome(for: edge), .declined(.sensitiveText), before)
        }
    }

    /// The tail held back from a clipped read is measured in what can be seen, not in padding.
    func testReachHoldsBackTheVisibleEndOfAClippedRead() {
        let blank = String(repeating: " \u{200B}\n", count: 300)
        let prose = String(repeating: "word ", count: 60)
        func sent(_ text: String) -> String? {
            guard case .text(let sent, truncated: true) = PhoneSyncSelection.outcome(for: .init(text: text, clipped: true))
            else { return nil }
            return sent
        }
        // The other half of the code, or of the number, was never read.
        for end in ["Your verification code is 123" + blank + "4", "SSN 078-05" + blank + "1", "4111 1" + blank + "1"] {
            let text = sent(prose + end)
            XCTAssertEqual(text?.hasPrefix("word word"), true, end)
            XCTAssertEqual(text?.contains(where: \.isNumber), false, end)
        }
        // What the hold leaves behind is looked at again: on its own this is a code.
        XCTAssertEqual(
            PhoneSyncSelection.outcome(for: .init(text: "482913 " + String(repeating: "x", count: 199), clipped: true)),
            .declined(.sensitiveText))
        // Numbers at the edge that no card starts with.
        for end in ["in 2026", "10 20 30 40 50 60 70 80", "1800000000", "4111 1111 1111 and"] {
            XCTAssertNotNil(sent(prose + prose + end), end)
        }
    }

    func testReachReadsTheWholeSelectionOnlyWithoutRanges() async throws {
        let (engine, mac) = makeRig()
        let token = pair(engine)
        // No range at all, then a range that cannot be turned into text.
        for hasRange in [false, true] {
            let element = FakeElement()
            if hasRange { element.select(0, 9_000) }
            element.attributes[kAXSelectedTextAttribute] = String(repeating: "b", count: 9_000) as CFString
            element.attributes[kAXNumberOfCharactersAttribute] = 100_000 as CFNumber
            mac.element = element
            let reply = try await reach(engine, token: token)
            XCTAssertEqual(reply.text, String(repeating: "b", count: 500))
            XCTAssertTrue(reply.truncated)

            // In a document that is huge, says nothing of its size or says it is empty.
            for size in [100_001, 5_000_000, 0, -1, nil] {
                element.attributes[kAXNumberOfCharactersAttribute] = size.map { $0 as CFNumber }
                let before = element.asked.count
                try await assertDeclined(engine, token: token, .empty, "\(String(describing: size))")
                XCTAssertEqual(element.asked.last, kAXNumberOfCharactersAttribute)
                XCTAssertFalse(element.asked[before...].contains(kAXSelectedTextAttribute))
            }

            // Known to be huge itself, and with no way to read less of it.
            element.attributes[kAXNumberOfCharactersAttribute] = 100_000 as CFNumber
            element.select(0, 5_000_000)
            let before = element.asked.count
            try await assertDeclined(engine, token: token, .empty)
            XCTAssertFalse(element.asked[before...].contains(kAXSelectedTextAttribute))
        }

        // A web page.
        let page = FakeElement()
        page.attributes["AXSelectedTextMarkerRange"] = "markers" as CFString
        page.markerLength = 13
        page.markerText = "from the page"
        mac.element = page
        let reply = try await reach(engine, token: token)
        XCTAssertEqual(reply.text, "from the page")
        XCTAssertFalse(reply.truncated)
        // Nor is the other way in tried, though it would answer.
        page.attributes[kAXNumberOfCharactersAttribute] = 13 as CFNumber
        page.attributes[kAXSelectedTextAttribute] = "from the page" as CFString
        for length in [100_001, 5_000_000, 0, -1, nil] {
            page.markerLength = length
            let before = page.asked.count
            try await assertDeclined(engine, token: token, .empty, "\(String(describing: length))")
            XCTAssertEqual(page.asked.last, "AXLengthForTextMarkerRange")
            XCTAssertFalse(page.asked[before...].contains("AXStringForTextMarkerRange"))
            XCTAssertFalse(page.asked[before...].contains(kAXSelectedTextAttribute))
        }

        // The longest that is read, and markers that give no text.
        page.markerLength = 100_000
        page.markerText = String(repeating: "c", count: 100_000)
        let long = try await reach(engine, token: token)
        XCTAssertEqual(long.text, String(repeating: "c", count: 500))
        XCTAssertTrue(long.truncated)
        page.markerText = nil
        let other = try await reach(engine, token: token)
        XCTAssertEqual(other.text, "from the page")
    }

    func testReachAsksAHungAppNothingMore() async throws {
        let (engine, mac) = makeRig()
        let token = pair(engine)
        for question in [
            kAXSubroleAttribute, kAXSelectedTextRangeAttribute, kAXStringForRangeParameterizedAttribute,
            "AXSelectedTextMarkerRange", "AXLengthForTextMarkerRange", "AXStringForTextMarkerRange",
            kAXNumberOfCharactersAttribute, kAXSelectedTextAttribute,
        ] {
            let element = FakeElement()
            element.attributes[kAXNumberOfCharactersAttribute] = 5 as CFNumber
            if question.hasSuffix("ForTextMarkerRange") {
                element.attributes["AXSelectedTextMarkerRange"] = "markers" as CFString
                element.markerLength = 5
            }
            if question == kAXStringForRangeParameterizedAttribute { element.select(0, 5) }
            element.string = { _ in "hello" }
            element.hangsOn = question
            mac.element = element
            try await assertDeclined(engine, token: token, .secureField, question)
            XCTAssertEqual(element.asked.last, question)
        }
        let secure = FakeElement()
        secure.attributes[kAXSubroleAttribute] = "AXSecureTextField" as CFString
        secure.select(0, 5)
        mac.element = secure
        try await assertDeclined(engine, token: token, .secureField, "it became a password field")
        XCTAssertEqual(secure.asked, [kAXSubroleAttribute])
    }

    /// Astra R7: only a timeout stopped the fallbacks. After any other failure the next way in was
    /// tried, and a timeout was reported as nothing being selected.
    func testReachRefusesWhenAnyQuestionAboutTheSelectionFails() async throws {
        let (engine, mac) = makeRig()
        let token = pair(engine)
        /// An element that gets as far as `question`, and would give up the text if asked past it.
        func element(_ question: String, _ error: AXError) -> FakeElement {
            let element = FakeElement()
            element.attributes[kAXNumberOfCharactersAttribute] = 5 as CFNumber
            element.attributes[kAXSelectedTextAttribute] = "hello" as CFString
            if question.hasSuffix("ForTextMarkerRange") {
                element.attributes["AXSelectedTextMarkerRange"] = "markers" as CFString
                element.markerLength = 5
                element.markerText = "hello"
            }
            if question == kAXStringForRangeParameterizedAttribute { element.select(0, 5) }
            element.string = { _ in "hello" }
            element.hangsOn = question
            element.failure = error
            return element
        }
        let questions = [
            kAXSelectedTextRangeAttribute, kAXStringForRangeParameterizedAttribute, "AXSelectedTextMarkerRange",
            "AXLengthForTextMarkerRange", "AXStringForTextMarkerRange", kAXNumberOfCharactersAttribute,
            kAXSelectedTextAttribute,
        ]
        let hard: [AXError] = [
            .cannotComplete, .failure, .invalidUIElement, .apiDisabled, .illegalArgument, .notEnoughPrecision,
        ]
        for question in questions {
            for error in hard {
                let failing = element(question, error)
                mac.element = failing
                try await assertDeclined(engine, token: token, .secureField, "\(question) \(error.rawValue)")
                XCTAssertEqual(failing.asked.last, question, "and nothing more is asked")
            }
            // That it has no such thing is an answer, and the next way in is tried.
            for error in [AXError.noValue, .attributeUnsupported, .parameterizedAttributeUnsupported, .notImplemented] {
                mac.element = element(question, error)
                let reply = try await reach(engine, token: token)
                let isLastWayIn = [
                    "AXLengthForTextMarkerRange", kAXNumberOfCharactersAttribute, kAXSelectedTextAttribute,
                ].contains(question)
                XCTAssertEqual(reply.text, isLastWayIn ? nil : "hello", "\(question) \(error.rawValue)")
                XCTAssertEqual(reply.reason, isLastWayIn ? "empty" : nil, "\(question) \(error.rawValue)")
            }
        }

        // Nor is it reported as empty when the app was still describing itself.
        mac.focus = PhoneSyncPasteElement(role: "AXTextArea", settling: true)
        mac.element = element(kAXSelectedTextRangeAttribute, .cannotComplete)
        try await assertDeclined(engine, token: token, .secureField, "settling")
        mac.guards = nil
        try await assertDeclined(engine, token: token, .secureField, "settling, and would not say what it is in")
    }

    func testReachWithNothingSelected() async throws {
        let (engine, mac) = makeRig()
        let token = pair(engine)
        for nothing in [nil, "", " \n\t ", "\u{FFFC}"] {
            mac.selected = nothing
            try await assertDeclined(engine, token: token, .empty)
        }
        mac.focus = nil
        try await assertDeclined(engine, token: token, .empty, "nothing has focus")
        mac.front = nil
        try await assertDeclined(engine, token: token, .empty, "no app in front")
        let raw = await ask(engine, token: token)
        XCTAssertTrue(String(decoding: raw.body, as: UTF8.self).contains(#""text":null"#))
    }

    func testReachWaitsForAnAppStillDescribingItself() async throws {
        let (engine, mac) = makeRig()
        let token = pair(engine)
        mac.selected = "found it"
        mac.settlesAfter = 2
        let reply = try await reach(engine, token: token)
        XCTAssertEqual(reply.text, "found it")
        XCTAssertEqual(mac.looks, 3)

        let (other, slow) = makeRig("slow")
        slow.settlesAfter = .max
        try await assertDeclined(other, token: pair(other), .empty)
        XCTAssertEqual(slow.looks, PhoneSyncProtocol.pasteSettleAttempts, "and not for ever")
    }

    // MARK: - What is never read

    func testReachNeverReadsASecureField() async throws {
        let (engine, mac) = makeRig()
        let token = pair(engine)
        mac.selected = "correct horse battery staple"
        let secure: [(what: String, focus: PhoneSyncPasteElement)] = [
            ("role", .init(role: "AXSecureTextField")),
            ("subrole", .init(role: "AXTextField", subrole: "AXSecureTextField")),
            ("a password role", .init(role: "AXPasswordField")),
            ("secure keyboard entry", .init(role: "AXTextField", secureInput: true)),
            ("an element that will not say", .init(role: nil)),
        ]
        for field in secure {
            mac.focus = field.focus
            try await assertDeclined(engine, token: token, .secureField, field.what)
        }
        mac.focus = PhoneSyncPasteElement(role: "AXStaticText")
        mac.guards?.kinds = ["AXStaticText", "AXGroup", "AXSecureTextField"]
        try await assertDeclined(engine, token: token, .secureField, "inside a password field")
        mac.guards?.kinds = ["AXStaticText", "AXGroup"]
        mac.guards?.protected = true
        try await assertDeclined(engine, token: token, .secureField, "protected content")
        XCTAssertEqual(mac.reads, 0, "the text was not even read")

        mac.guards?.protected = false
        let reply = try await reach(engine, token: token)
        XCTAssertEqual(reply.text, "correct horse battery staple")
    }

    /// Astra R6: a parent that could not be asked passed for one that is not a password field.
    func testReachReadsNothingWhenAQuestionAboutTheFieldFails() async throws {
        let (engine, mac) = makeRig()
        let token = pair(engine)
        mac.selected = "correct horse battery staple"
        // Two elements to tell apart. Nothing is asked of either process.
        let field = AXUIElementCreateApplication(1)
        let parent = AXUIElementCreateApplication(2)
        typealias Answer = ScreenContext.SelectionReader.Answer
        /// The guards as read from `field`, with these answers in place of the usual ones. Keys are
        /// `field.` or `parent.` and an attribute.
        func guards(_ changes: [String: Answer], drop: Bool = false) -> PhoneSyncSelectionGuards? {
            var answers: [String: Answer] = [
                "field.\(kAXSubroleAttribute)": (.attributeUnsupported, nil), "field.AXProtectedContent": (.noValue, nil),
                "field.\(kAXParentAttribute)": (.success, parent),
                "parent.\(kAXRoleAttribute)": (.success, "AXGroup" as CFString),
                "parent.\(kAXSubroleAttribute)": (.noValue, nil), "parent.AXProtectedContent": (.attributeUnsupported, nil),
                "field.\(kAXRoleAttribute)": (.success, "AXTextArea" as CFString), "field.\(kAXTitleAttribute)": (.noValue, nil),
                "parent.\(kAXTitleAttribute)": (.success, "Notes" as CFString), "parent.\(kAXParentAttribute)": (.noValue, nil),
            ]
            answers.merge(changes) { $1 }
            return PhoneSyncSelectionGuards.read(field) { element, names in
                let found = names.map { answers[(CFEqual(element, parent) ? "parent." : "field.") + $0] ?? (.failure, nil) }
                return drop ? found.dropLast() : found
            }
        }
        func assertRead(_ guards: PhoneSyncSelectionGuards?, _ what: String, line: UInt = #line) async throws {
            mac.guards = guards
            let reply = try await reach(engine, token: token, line: line)
            XCTAssertEqual(reply.text, "correct horse battery staple", what, line: line)
        }
        try await assertRead(guards([:]), "an ordinary field")
        for none in [AXError.noValue, .attributeUnsupported] {
            try await assertRead(guards(["field.\(kAXParentAttribute)": (none, nil)]), "it has no parent")
            try await assertRead(guards(["parent.\(kAXRoleAttribute)": (none, nil)]), "its parent has no role")
        }

        let reads = mac.reads
        let questions = [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, "AXProtectedContent", kAXParentAttribute]
        let ofField = questions.map { "field." + $0 }
        let ofParent = questions.map { "parent." + $0 }
        let errors: [AXError] = [.cannotComplete, .apiDisabled, .failure, .invalidUIElement, .notImplemented, .illegalArgument]
        for error in errors {
            // All that was asked of one of them, as when it times out, and each question alone.
            for failed in [ofField, ofParent] + (ofField + ofParent).map({ [$0] }) {
                mac.guards = guards(Dictionary(uniqueKeysWithValues: failed.map { ($0, (error, nil)) }))
                XCTAssertNil(mac.guards, "\(error.rawValue) \(failed)")
                try await assertDeclined(engine, token: token, .secureField, "\(error.rawValue) \(failed)")
            }
        }
        let unusable: [(String, PhoneSyncSelectionGuards?)] = [
            ("a parent that is no element", guards(["field.\(kAXParentAttribute)": (.success, "?" as CFString)])),
            ("an answer without a value", guards(["parent.\(kAXRoleAttribute)": (.success, nil)])),
            ("an answer short", guards([:], drop: true)),
            ("a password field around it", guards(["parent.\(kAXSubroleAttribute)": (.success, "AXSecureTextField" as CFString)])),
            ("a password field", guards(["field.\(kAXSubroleAttribute)": (.success, "AXSecureTextField" as CFString)])),
            ("protected", guards(["parent.AXProtectedContent": (.success, kCFBooleanTrue)])),
        ]
        for (what, guards) in unusable {
            mac.guards = guards
            try await assertDeclined(engine, token: token, .secureField, what)
        }
        XCTAssertEqual(mac.reads, reads, "the text was not even read")

        // As the real call reports it, for a process that does not exist.
        let nobody = AXUIElementCreateApplication(99_999_999)
        let answers = ScreenContext.answers(nobody, [kAXRoleAttribute, kAXSubroleAttribute])
        XCTAssertEqual(answers.count, 2)
        XCTAssertFalse(answers.contains(where: ScreenContext.isAnswered))
        XCTAssertNil(PhoneSyncSelectionGuards.read(nobody, ask: ScreenContext.answers))

        // The last look before the text is read fails closed as well.
        let failing = ScreenContext.SelectionReader(
            attribute: { $0 == kAXSubroleAttribute ? (.failure, nil) : (.success, "hello" as CFString) },
            parameterized: { _, _ in (.success, "hello" as CFString) })
        XCTAssertThrowsError(try ScreenContext.selectedPrefix(failing, maxLength: 10))
    }

    /// Astra R7: only the parent was looked at, so a group inside a password field hid the field.
    func testReachLooksAtEverythingTheFieldIsIn() async throws {
        let (engine, mac) = makeRig()
        let token = pair(engine)
        mac.selected = "correct horse battery staple"
        typealias Answer = ScreenContext.SelectionReader.Answer
        // Elements to tell apart, the field first and each in the next. No process is asked.
        let chain = (1...200).map { AXUIElementCreateApplication(pid_t($0)) }
        var asked: [Int] = []
        /// The guards of the first of `depth` elements, with these answers in place of the usual ones.
        func guards(_ depth: Int, _ changes: [Int: [String: Answer]] = [:]) -> PhoneSyncSelectionGuards? {
            asked = []
            return PhoneSyncSelectionGuards.read(chain[0]) { element, names in
                let index = chain.firstIndex { CFEqual($0, element) } ?? -1
                asked.append(index)
                return names.map { name -> Answer in
                    if let changed = changes[index]?[name] { return changed }
                    switch name {
                    case kAXRoleAttribute: return (.success, "AXGroup" as CFString)
                    case kAXParentAttribute: return index + 1 < depth ? (.success, chain[index + 1]) : (.noValue, nil)
                    default: return (.attributeUnsupported, nil)
                    }
                }
            }
        }
        func assertRead(_ guards: PhoneSyncSelectionGuards?, _ what: String, line: UInt = #line) async throws {
            mac.guards = guards
            let reply = try await reach(engine, token: token, line: line)
            XCTAssertEqual(reply.text, "correct horse battery staple", what, line: line)
        }
        // Web pages nest deeply.
        for depth in [1, 2, 3, 17, 40] {
            try await assertRead(guards(depth), "\(depth) deep")
            XCTAssertEqual(asked, Array(0..<depth), "each was asked once")
        }
        for none in [AXError.noValue, .attributeUnsupported] {
            try await assertRead(guards(3, [2: [kAXParentAttribute: (none, nil)]]), "the top has no parent")
        }

        let reads = mac.reads
        func assertRefused(_ guards: PhoneSyncSelectionGuards?, _ what: String, line: UInt = #line) async throws {
            mac.guards = guards
            try await assertDeclined(engine, token: token, .secureField, what, line: line)
        }
        let secure: [(String, CFTypeRef)] = [
            (kAXRoleAttribute, "AXSecureTextField" as CFString), (kAXSubroleAttribute, "AXSecureTextField" as CFString),
            (kAXRoleAttribute, "AXPasswordField" as CFString), (kAXTitleAttribute, "Password" as CFString),
            (kAXTitleAttribute, "Secure entry" as CFString), ("AXProtectedContent", kCFBooleanTrue),
        ]
        let errors: [AXError] = [.cannotComplete, .failure, .invalidUIElement, .apiDisabled, .illegalArgument]
        for place in [1, 2, 3, 9, 16, 30] {
            for (name, value) in secure {
                try await assertRefused(guards(32, [place: [name: (.success, value)]]), "\(name) \(value) at \(place)")
            }
            for error in errors {
                let everything = [
                    kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, "AXProtectedContent", kAXParentAttribute,
                ]
                let failures = Dictionary(uniqueKeysWithValues: everything.map { ($0, (error, nil) as Answer) })
                try await assertRefused(guards(32, [place: failures]), "\(error.rawValue) at \(place)")
                for name in everything {
                    try await assertRefused(guards(32, [place: [name: (error, nil)]]), "\(name) \(error.rawValue) at \(place)")
                }
            }
        }
        try await assertRefused(guards(4, [2: [kAXParentAttribute: (.success, "?" as CFString)]]), "a parent that is no element")
        // More than is looked at: what is above that is not known.
        try await assertRefused(guards(200), "no end to it")
        XCTAssertLessThan(asked.count, 100)
        XCTAssertEqual(mac.reads, reads, "the text was not even read")

        // Elements that are in each other: there is no top to get to, and it is not looked for twice.
        for top in 0...3 {
            try await assertRefused(guards(4, [3: [kAXParentAttribute: (.success, chain[top])]]), "a ring")
            XCTAssertEqual(asked, [0, 1, 2, 3])
        }
        XCTAssertEqual(mac.reads, reads)
        // An app is in nothing, whatever it says to that.
        try await assertRead(
            guards(9, [
                2: [
                    kAXRoleAttribute: (.success, kAXApplicationRole as CFString), kAXParentAttribute: (.failure, nil),
                ],
            ]), "the app")
        XCTAssertEqual(asked, [0, 1, 2])
    }

    func testReachWithoutAccessibilityLooksAtNothing() async throws {
        let (engine, mac) = makeRig()
        let token = pair(engine)
        mac.selected = "hello"
        mac.trusted = false
        try await assertDeclined(engine, token: token, .noAccessibility)
        XCTAssertEqual(mac.looks, 0)
    }

    func testReachNeverReadsAPasswordManagerOrAnExcludedApp() async throws {
        let (engine, mac) = makeRig()
        let token = pair(engine)
        mac.selected = "hello"
        let blocked = [
            "com.1password.1password", "com.1password.1password.helper", "com.agilebits.onepassword7",
            "com.apple.keychainaccess", "com.apple.Passwords", "com.bitwarden.desktop", "com.dashlane.Dashlane",
            "com.dashlane.dashlanephonefinal", "org.keepassxc.keepassxc", "com.apple.SecurityAgent",
            "com.lastpass.LastPass", "me.proton.pass.electron",
        ]
        for id in blocked {
            mac.front = PhoneSyncPasteApp(name: nil, bundleID: id, pid: 7)
            try await assertDeclined(engine, token: token, .blockedApp, id)
        }
        for name in ["1Password", "Keychain Access", "Passwords", "Bitwarden", "Dashlane", "KeePassXC"] {
            mac.front = PhoneSyncPasteApp(name: name, bundleID: nil, pid: 7)
            try await assertDeclined(engine, token: token, .blockedApp, name)
        }
        XCTAssertEqual(mac.looks, 0, "their windows were not looked at")

        // Quick access, floating over another app.
        mac.front = PhoneSyncPasteApp(name: "Notes", bundleID: "com.apple.Notes", pid: 8)
        mac.focus?.owner = PhoneSyncPasteApp(name: "1Password", bundleID: "com.1password.1password", pid: 9)
        try await assertDeclined(engine, token: token, .blockedApp)
        mac.focus?.owner = nil

        mac.config.ambientExcludedApps = ["com.apple.notes"]
        try await assertDeclined(engine, token: token, .blockedApp, "excluded by the user")
        XCTAssertEqual(mac.reads, 0)
        mac.config.ambientExcludedApps = []
        let reply = try await reach(engine, token: token)
        XCTAssertEqual(reply.text, "hello")
    }

    func testReachRespectsTheLockTheSwitchesAndTheVault() async throws {
        let (engine, mac) = makeRig()
        let token = pair(engine)
        mac.selected = "hello"
        mac.unlocked = false
        try await assertDeclined(engine, token: token, .screenLocked)
        mac.unlocked = true
        mac.config.paused = true
        try await assertDeclined(engine, token: token, .paused)
        mac.config.paused = false
        mac.config.screenContext = false
        try await assertDeclined(engine, token: token, .disabled)
        mac.config.screenContext = true
        XCTAssertEqual(mac.looks, 0)

        // The vault keeps what Yap shows of it, and has no say over another app.
        mac.vaultLocked = true
        let elsewhere = try await reach(engine, token: token)
        XCTAssertEqual(elsewhere.text, "hello")
        let reads = mac.reads
        let yap = PhoneSyncPasteApp(name: "Yap", bundleID: "sh.yap", pid: getpid())
        mac.front = yap
        try await assertDeclined(engine, token: token, .vaultLocked)
        mac.vaultLocked = false
        mac.config.ambientEncryptWithSecureEnclave = true
        try await assertDeclined(engine, token: token, .vaultLocked)
        mac.front = PhoneSyncPasteApp(name: "Notes", bundleID: "com.apple.Notes", pid: 8)
        mac.focus?.owner = yap
        try await assertDeclined(engine, token: token, .vaultLocked, "Yap's own floating panel")
        XCTAssertEqual(mac.reads, reads)
        mac.config.ambientEncryptWithSecureEnclave = false
        let open = try await reach(engine, token: token)
        XCTAssertEqual(open.text, "hello")
    }

    func testAMacThatWasGivenNothingToReadSendsNothing() async throws {
        let (engine, _) = makeRig(supplied: false)
        try await assertDeclined(engine, token: pair(engine), .screenLocked)
    }

    // MARK: - Secrets

    /// Put together here, so that no scanner takes a made-up key in this file for a real one.
    private let secrets: [String] = [
        "sk-" + "abcdefghijklmnop", "export KEY=sk-" + "proj-Ab12Cd34Ef56", "sk_" + "live_abcdefgh12345678",
        "ghp_" + "abcdefghijklmnopqrstuvwxyz0123456789", "github_pat_" + "11ABCDEFG0abcdef",
        "xoxb-" + "123456789012-abcdef", "AKIA" + "IOSFODNN7EXAMPLE", "AIza" + "SyA1234567890abcdefghijklmnopqrstu",
        "eyJ" + "hbGciOiJIUzI1NiJ9.eyJzdWIiOiIxIn0.c2lnbmF0dXJl",
        "Authorization: Bearer " + "0123456789abcdef0123456789abcdef",
        "-----BEGIN " + "OPENSSH PRIVATE KEY-----\nb3BlbnNzaA==", "b3BlbnNzaA==\n-----END " + "RSA PRIVATE KEY-----",
        "password: hunter2", "Password: letmein", "API_KEY=\"a1b2c3d4\"", "postgres://admin:letmein@db.example/app",
        "DB_PASSWORD=secret", "export API_SECRET_KEY=abc", "STRIPE_TOKEN=abc", "AUTH_PASS=abc", "db_pwd: abc",
        "PRIVATE_KEY = abc", "DB_PASSWORD_PROD=abc", "{\"clientSecret\": \"abc\"}", "env['AUTH_KEY'] = 'abc'",
        "Bearer shorttok", "curl -H 'authorization: bearer abc'", "Basic dXNlcjpw", "Authorization: Token abc",
    ]
    private let messages = [
        "Your verification code is 123456", "OTP: 482910", "passcode 9941", "2FA code 123 456",
        "security code is 847291", "YOUR VERIFICATION CODE IS:\n\n123456\n\nIt expires in 10 minutes.",
        "123456 is your Acme verification code.", "G-482913 is your Google code", "Enter code 4821 to sign in",
        "Your one-time password for Acme is 48291034", "Your code is 482-913", "PIN: 4821",
        "Code: 123456", "Google code: 123456", "G-123456", "PIN: 4829", "Use G-123456 to continue", "code 123456",
        "CODE - 4829", "Code\n\n123 456", "code=\"123456\"", "Code123456", "Backup codes: 1234 5678", "pin number is 4829",
        "Your verification code is 123\n456", "Your verification code is 123 \r\n\t\u{00A0} 456", "Code: 123 -\n 456",
        "Your verification code is\u{2028}1\n2\n3\n4\n5\n6", "123\n\n456 is your Acme code",
        "123456 is your PIN", "4829 Acme login code", "123456 code", "error code 5021",
    ]
    private let codes = ["1234", "123456", "12345678", " 482913\n", "123 456", "123-456", "1 2 3 4 5 6", "G-482913", "١٢٣٤٥٦", "123\n   456"]
    private let cards = [
        "4111111111111111", "4111 1111 1111 1111", "4111-1111-1111-1111", "378282246310005", "3782 822463 10005",
        "Card 5555 5555 5555 4444 exp 12/29", "call 415 555 0123 4111 1111 1111 1111", "4111\u{00A0}1111\u{2013}1111 1111",
        "41111111\u{200B}11111111", "6011111111111117", "6304 0000 0000 0000 00",
        "4111\n1111\n1111\n1111", "Card:\r\n4111 1111\r\n1111 1111", "3782\t822463\n10005",
        "4111 1111\n    1111 1111", "4111\n\n\t\t\u{3000}\u{00A0}  1111\r\n\r\n1111 \u{200B} \u{2029} 1111",
        "4111 1111\n    - 1111 1111", "4111 1111" + String(repeating: " ", count: 1_500) + "1111 1111",
    ]

    func testReachRefusesSecretsCodesAndCards() async throws {
        let (engine, mac) = makeRig()
        let token = pair(engine)
        for secret in secrets + codes + messages + cards {
            mac.selected = secret
            try await assertDeclined(engine, token: token, .sensitiveText, secret)
        }
        // One the cut runs through: its first half is not sent either.
        mac.selected = String(repeating: "word ", count: 98) + "sk-" + String(repeating: "x1", count: 20)
        try await assertDeclined(engine, token: token, .sensitiveText)
        mac.selected = String(repeating: "word ", count: 98) + "4111 1111 1111 1111"
        try await assertDeclined(engine, token: token, .sensitiveText)
    }

    /// Astra R5: a vertical tab was deleted before the filter looked, which joined `OTP` to its code.
    func testReachRefusesASecretWhateverIsBetweenItsParts() async throws {
        let spaces: [ClosedRange<UInt32>] = [
            0x09...0x0D, 0x20...0x20, 0x85...0x85, 0xA0...0xA0, 0x1680...0x1680, 0x2000...0x200A, 0x2028...0x2029,
            0x202F...0x202F, 0x205F...0x205F, 0x3000...0x3000,
        ]
        let whitespace = spaces.flatMap { $0 }.compactMap(Unicode.Scalar.init)
        XCTAssertEqual(whitespace.count, 25)
        XCTAssertEqual(
            Set(whitespace), Set((0...0x10FFFF).compactMap(Unicode.Scalar.init).filter(\.properties.isWhitespace)),
            "every whitespace character there is")
        // Characters that cannot be seen, and an image, are left out of what is sent or looked at.
        let unseen: [Unicode.Scalar] = ["\u{0}", "\u{1B}", "\u{7F}", "\u{9F}", "\u{AD}", "\u{200B}", "\u{FEFF}", "\u{FFFC}"]
        // One list, as XCTest stops reporting a line that fails again and again.
        var leaks: [String] = []
        for scalar in whitespace + unseen {
            let gaps = ["\(scalar)", "\(scalar)\(scalar)"]
            for text in gaps.flatMap({ ["OTP\($0)482910", "Bearer\($0)sample123456token", "4111\($0)1111\($0)1111\($0)1111"] }) {
                for clipped in [false, true]
                where PhoneSyncSelection.outcome(for: .init(text: text, clipped: clipped)) != .declined(.sensitiveText) {
                    leaks.append("\(text.prefix(3)) U+\(String(scalar.value, radix: 16, uppercase: true)) clipped \(clipped)")
                }
            }
        }
        XCTAssertEqual(leaks, [])

        let (engine, mac) = makeRig()
        let token = pair(engine)
        for secret in ["OTP\u{B}482910", "Bearer\u{B}sample123456token"] {
            mac.selected = secret
            try await assertDeclined(engine, token: token, .sensitiveText)
        }
        // Words stay apart, and line breaks and tabs stay what they are.
        mac.selected = "one\u{B}two\u{C}three\u{85}four\r\nfive\tsix"
        let reply = try await reach(engine, token: token)
        XCTAssertEqual(reply.text, "one two three four\nfive\tsix")
    }

    /// Astra R6: an escape inside `OTP` and another after it hid the word from both ways of looking.
    func testReachRefusesASecretWithInvisibleCharactersAnywhereInIt() async throws {
        let split = [
            "O\u{1B}TP\u{1B}482910", "Be\u{1B}arer\u{1B}token", "pa\u{B}ssword: hunter2", "DB_PASS\u{200B}WORD\u{FEFF}=\u{AD}x",
            "O\u{200B}T\u{200B}P\u{200B}4\u{200B}8\u{200B}2\u{200B}9", "s\u{AD}k-abc\u{1B}defgh", "Co\u{C}de\u{85}4829",
        ]
        let unseen = ["\u{0}", "\u{B}", "\u{C}", "\u{1B}", "\u{7F}", "\u{85}", "\u{AD}", "\u{34F}", "\u{200B}", "\u{2060}", "\u{3164}", "\u{FEFF}", "\u{FFFC}"]
        var leaks: [String] = []
        func check(_ text: String) {
            for clipped in [false, true]
            where PhoneSyncSelection.outcome(for: .init(text: text, clipped: clipped)) != .declined(.sensitiveText) {
                leaks.append("\(text.debugDescription) clipped \(clipped)")
            }
        }
        split.forEach(check)
        for secret in (secrets + codes + messages + cards) where secret.count < 100 {
            let scalars = Array(secret.unicodeScalars)
            for mark in unseen {
                // Between all of its characters, and then at each place in it alone.
                check(scalars.map { "\($0)" }.joined(separator: mark))
                guard ["\u{B}", "\u{1B}", "\u{200B}"].contains(mark) else { continue }
                for place in scalars.indices.dropFirst() {
                    check(scalars[..<place].map { "\($0)" }.joined() + mark + scalars[place...].map { "\($0)" }.joined())
                }
            }
        }
        XCTAssertEqual(leaks.count, 0, leaks.prefix(20).joined(separator: "\n"))

        let (engine, mac) = makeRig()
        let token = pair(engine)
        for secret in split {
            mac.selected = secret
            try await assertDeclined(engine, token: token, .sensitiveText, secret.debugDescription)
        }
        // Harmless text with them in it is still sent.
        mac.selected = "co\u{AD}operate \u{200B}on 👩‍👩‍👧 Thursday"
        let reply = try await reach(engine, token: token)
        XCTAssertNotNil(reply.text)
    }

    /// Astra R7: an accent, or a tab, inside a word hid it.
    func testReachRefusesASecretWithAccentsOrATabInAWord() async throws {
        let split = [
            "pa\u{301}ssword: demo", "O\u{301}TP: 482910", "pa\tssword: demo", "41111111\u{301}11111111",
            // The same accent as one character, marks of the other two kinds, and more than one.
            "p\u{E1}ssword: demo", "\u{D3}TP: 482910", "pa\u{20DD}ssword: demo", "pa\u{903}ssword: demo",
            "p\u{301}\u{302}a\u{303}ssword\u{304}:\u{305} demo", "OTP\u{301}482910", "OTP\u{E9}482910", "4\u{301}8\u{301}2\u{301}9",
            "to\u{212A}en=x", "pa\u{1E9B}sword: demo", "\u{FF50}assword\u{FF1A}demo", "Code\u{FF1A}482910",
            "pass\nword: demo", "pass\r\n    word: demo", "pa\u{A0}ssword: demo", "O\tT\tP\t482910", "Be\tarer\tdemo",
        ]
        var leaks: [String] = []
        func check(_ text: String) {
            for clipped in [false, true]
            where PhoneSyncSelection.outcome(for: .init(text: text, clipped: clipped)) != .declined(.sensitiveText) {
                leaks.append("\(text.debugDescription) clipped \(clipped)")
            }
        }
        split.forEach(check)
        for secret in (secrets + codes + messages + cards) where secret.count < 100 {
            let scalars = Array(secret.unicodeScalars)
            for mark in ["\u{301}", "\u{903}", "\u{20DD}"] {
                check(scalars.map { "\($0)" }.joined(separator: mark))
                for place in scalars.indices.dropFirst() {
                    check(scalars[..<place].map { "\($0)" }.joined() + mark + scalars[place...].map { "\($0)" }.joined())
                }
            }
            for gap in ["\t", "\t\t", "\n", "\u{2003}"] {
                for place in scalars.indices.dropFirst()
                where scalars[place - 1].properties.isAlphabetic && scalars[place].properties.isAlphabetic {
                    check(scalars[..<place].map { "\($0)" }.joined() + gap + scalars[place...].map { "\($0)" }.joined())
                }
            }
        }
        // Half of a code at the edge of what was read, with spaces that carry marks before the rest.
        let edge = String(repeating: "word ", count: 60) + "Your code is 123" + String(repeating: " \u{301}", count: 300) + "4"
        if case .text(let sent, _) = PhoneSyncSelection.outcome(for: .init(text: edge, clipped: true)), sent.contains("123") {
            leaks.append("the first half of a code")
        }
        XCTAssertEqual(leaks.count, 0, leaks.prefix(20).joined(separator: "\n"))

        let (engine, mac) = makeRig()
        let token = pair(engine)
        for secret in split {
            mac.selected = secret
            try await assertDeclined(engine, token: token, .sensitiveText, secret.debugDescription)
        }
        // Accents, scripts written with marks, emoji and tables are sent as they are.
        for text in [
            "Crème brûlée à la carte, déjà vu", "Cre\u{300}me bru\u{302}le\u{301}e a\u{300} la carte", "हिन्दी में लिखा गया है",
            "Tiếng Việt có dấu", "👩‍👩‍👧 1️⃣ Plan\t2️⃣ Build", "Name\tCity\tAge\nAsha\tPune\t34\nMaya\tDelhi\t29",
            "Q1\t12\t45\t78\t90\t33\t21\t56\t78", "4111\t1111\t1111\t1112", "Notes\n\tFirst point\n\tSecond point",
        ] {
            mac.selected = text
            let reply = try await reach(engine, token: token)
            XCTAssertEqual(reply.text.map { Array($0.unicodeScalars) }, Array(text.unicodeScalars), text.debugDescription)
        }
    }

    /// Astra R6: 2,500 characters of `pwd-` took 139 ms. Measured in this thread's own processor time,
    /// which other work on the Mac does not add to, and at its best of several.
    func testReachSearchesAnyTextInTimeThatGrowsWithItsLength() {
        func cost(_ text: String) -> Double {
            (0..<4).map { _ in
                let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                _ = PhoneSyncSecrets.isSensitive(text)
                return Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1_000_000
            }.min() ?? .infinity
        }
        func repeated(_ unit: String, _ length: Int) -> String {
            String(decoding: Array(String(repeating: unit, count: length / unit.utf16.count + 1).utf16.prefix(length)), as: UTF16.self)
        }
        let limit = PhoneSyncSelection.maxFetch
        XCTAssertFalse(PhoneSyncSecrets.isSensitive(repeated("pwd-", limit)))
        XCTAssertLessThan(cost(repeated("pwd-", limit)), 5)
        XCTAssertTrue(PhoneSyncSecrets.isSensitive(repeated("pwd-", limit) + "=x"))

        let units = [
            "pwd-", "pwd_", "password", "password_", "token\"", "\"", "-", "a-", "a:", "a://b:", "auth-", "auth-----", "otp ",
            "code ", "code 123 ", "one-", "g-1", "sk-", "1 ", "1-", "12 ", "123 ", "999 ", "4111 ", "4111-", "1\u{1B}",
            "4111\u{1B}", "p\u{1B}", "123456789 is your ", "word ", "é", "٣", "\u{301}", "\u{301}\u{323}", "p\u{301}",
            "p\t", "pwd\t", "1\u{301}", "4111\u{301}", "code\t", "ṩ",
        ]
        for unit in units {
            // Tests are built without optimization, which makes this some ten times slower than Yap is.
            XCTAssertLessThan(cost(repeated(unit, limit)), 25, unit.debugDescription)
            // Four times the text: 4 times the work, where squared would be 16.
            XCTAssertLessThan(cost(repeated(unit, limit * 4)), max(1, cost(repeated(unit, limit))) * 10, unit.debugDescription)
        }
    }

    /// The main thread only reads: it hands on even a secret unjudged. Then it is held from the moment
    /// the text has been read until the iPhone has its answer, so nothing after that can need it.
    func testReachSearchesForSecretsAwayFromTheMainThread() async throws {
        let (engine, mac) = makeRig()
        let token = pair(engine)
        mac.selected = "OTP 482910"
        let reading = await MainActor.run {
            PhoneSyncSelection.read(config: mac.config, vaultLocked: false, environment: mac.environment())
        }
        XCTAssertEqual(reading, .selection(.init(text: "OTP 482910", clipped: false), settling: false))
        for (selected, reason) in [("quarterly numbers", nil), ("OTP 482910", "sensitiveText")] {
            let answered = DispatchSemaphore(value: 0)
            let released = expectation(description: "the main thread was let go by the answer")
            mac.selected = selected
            mac.onRead = {
                DispatchQueue.main.async {
                    if answered.wait(timeout: .now() + 60) == .success { released.fulfill() }
                }
            }
            let reply = try await reach(engine, token: token)
            answered.signal()
            XCTAssertEqual(reply.reason, reason)
            await fulfillment(of: [released], timeout: 60)
        }
    }

    func testReachSendsWhatOnlyLooksALittleLikeASecret() async throws {
        let (engine, mac) = makeRig()
        let token = pair(engine)
        let harmless = [
            "The beta ships Thursday.", "task-force and risk-based planning", "123", "123456789", "in 2026", "$1,234.56",
            "4111111111111112", "4111 1111 1111 1112", "1800000000000", "10 20 30 40 50 60 70 80 90 12 14 16",
            "Forgot your password?", "https://yap.example/docs?page=2", "hey Jude",
            "30ccfd9a8703a2cd942912d1986604d7d9d89a00", "max_tokens = 4096", "compass: north", "bypass = on",
            "error code E5021", "Clean up the code. 2026 can wait", "opcode 5021", "Code review for 12 files", "Pin the 2026 roadmap", "Review the security code today", "4111\n1111\n1111\n1112",
            "4111 1111\n    1111 1112", "Chapter 12\n\n    34 pages",
        ]
        for text in harmless {
            mac.selected = text
            let reply = try await reach(engine, token: token)
            XCTAssertEqual(reply.text, text)
        }
    }

    // MARK: - The log

    /// Everything `Log.info` wrote to stderr while `body` ran.
    private func capturingLog(_ body: () async throws -> Void) async throws -> String {
        let url = tmp.appendingPathComponent("stderr.log")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        fflush(stderr)
        let saved = dup(STDERR_FILENO)
        let descriptor = open(url.path, O_WRONLY | O_APPEND)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        dup2(descriptor, STDERR_FILENO)
        close(descriptor)
        defer {
            fflush(stderr)
            dup2(saved, STDERR_FILENO)
            close(saved)
        }
        // The log is written in order on one queue, so what an earlier test logged and is only now
        // written comes before this line, and once the last one is there, so is the rest.
        let start = "log-start-\(UUID().uuidString)"
        Log.info(start)
        try await body()
        let sentinel = "log-sentinel-\(UUID().uuidString)"
        Log.info(sentinel)
        for _ in 0..<500 {
            let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            if text.contains(sentinel), let began = text.range(of: start) { return String(text[began.upperBound...]) }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("the log never caught up")
        return ""
    }

    func testReachLogsACountOrAReasonAndNeverAWord() async throws {
        let (engine, mac) = makeRig()
        let token = pair(engine)
        let secret = "ghp_" + "abcdefghijklmnopqrstuvwxyz0123456789"
        let log = try await capturingLog {
            mac.selected = "quarterly numbers"
            _ = try await self.reach(engine, token: token)
            mac.selected = secret
            _ = try await self.reach(engine, token: token)
            mac.focus = PhoneSyncPasteElement(role: "AXSecureTextField")
            _ = try await self.reach(engine, token: token)
            mac.front = PhoneSyncPasteApp(name: "Bitwarden", bundleID: "com.bitwarden.desktop", pid: 7)
            _ = try await self.reach(engine, token: token)
            _ = await self.ask(engine, token: nil)
        }
        let marker = "phone sync: remote selection "
        let lines = log.split(separator: "\n").compactMap { line in
            line.range(of: marker).map { String(line[$0.upperBound...]) }
        }
        XCTAssertEqual(lines, ["(17 chars)", "(sensitiveText)", "(secureField)", "(blockedApp)"])
        for word in ["quarterly", "numbers", secret, "ghp_", token, "TextEdit", "itwarden", "Raj"] {
            XCTAssertFalse(log.contains(word), "“\(word)” reached the log")
        }
    }

    // MARK: - Over the wire

    func testReachOverLoopback() async throws {
        let (engine, mac) = makeRig()
        let token = pair(engine)
        mac.selected = "The beta ships Thursday."
        let server = YapPhoneSyncServer(
            engine: engine, preferredPort: 0, advertise: false, requestTimeout: 15,
            addresses: { PhoneSyncNetwork.Addresses(lan: ["192.168.1.20"], tailscale: nil) })
        server.start()
        defer { server.stop() }
        for _ in 0..<400 where server.status.port == nil || !server.status.isRunning {
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        let port = try XCTUnwrap(server.status.port)
        func get(_ headers: [String: String]) async throws -> (status: Int, body: Data) {
            var request = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/v1/remote/selection")))
            request.timeoutInterval = 10
            for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
            let session = URLSession(configuration: .ephemeral)
            defer { session.finishTasksAndInvalidate() }
            let (data, response) = try await session.data(for: request)
            return (try XCTUnwrap(response as? HTTPURLResponse).statusCode, data)
        }
        let anonymous = try await get([:])
        XCTAssertEqual(anonymous.status, 401)
        let page = try await get(["Authorization": "Bearer \(token)", "Origin": evil])
        XCTAssertEqual(page.status, 403)
        XCTAssertEqual(mac.looks, 0)
        let answered = try await get(["Authorization": "Bearer \(token)"])
        XCTAssertEqual(answered.status, 200)
        let reply = try JSONDecoder().decode(PhoneSyncRemoteSelectionResponse.self, from: answered.body)
        XCTAssertEqual(reply, PhoneSyncRemoteSelectionResponse(
            ok: true, text: "The beta ships Thursday.", sourceMacName: "Raj’s MacBook Pro", charCount: 24,
            truncated: false, capturedAt: 1_800_000_000, reason: nil))
    }
}
