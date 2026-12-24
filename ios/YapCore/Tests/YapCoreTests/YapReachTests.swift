import XCTest
@testable import YapCore

/// Reach on this iPhone: `GET /v1/remote/selection`, the text selected on a paired Mac.
final class YapReachTests: XCTestCase {
    private final class Mac: YapSyncTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var _requests: [YapHTTPRequest] = []
        var requests: [YapHTTPRequest] { lock.withLock { _requests } }
        let answer: @Sendable () -> YapHTTPResponse

        init(_ body: String, status: Int = 200, then: @escaping @Sendable () -> Void = {}) {
            answer = {
                then()
                return YapHTTPResponse(status: status, body: Data(body.utf8))
            }
        }

        func send(_ request: YapHTTPRequest, to endpoint: YapSyncEndpoint, timeout: TimeInterval) async throws -> YapHTTPResponse {
            lock.withLock { _requests.append(request) }
            return answer()
        }
    }

    private final class Lock: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Bool
        init(_ value: Bool) { self.value = value }
        var isOn: Bool {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    private let now = Date(timeIntervalSince1970: 1_766_200_000)
    private var studio: YapPairedMac {
        YapPairedMac(id: UUID(), macName: "Mac Studio", token: "studio-token", lastHost: "192.168.1.20")
    }

    /// As `PhoneSyncRemoteSelectionResponse` writes it: seconds since 1970, and `null` for what is not there.
    private func body(_ text: String?, reason: String? = nil, truncated: Bool = false, at: Double = 1_766_200_000) throws -> String {
        let object: [String: Any] = [
            "ok": text != nil, "text": text ?? NSNull(), "sourceMacName": "Studio", "charCount": text?.count ?? 0,
            "truncated": truncated, "capturedAt": at, "reason": reason ?? NSNull(),
        ]
        return String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }

    func testTheSelectionIsAskedForAndRead() async throws {
        // The Mac's clock is an hour off. The text is no older for it.
        let mac = Mac(try body("Ship the beta", truncated: true, at: 1_766_203_600)), now = now
        let outcome = try await YapRemoteMacAPI(transport: mac).fetchSelection(on: studio, now: { now }, isPrivacyLocked: { false })
        guard case .selection(let payload) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(payload.text, "Ship the beta")
        XCTAssertEqual(payload.sourceMacName, "Studio")
        XCTAssertEqual(payload.capturedAt, now)
        XCTAssertTrue(payload.isTruncated)
        XCTAssertFalse(payload.isExpired(now: now + 119))
        XCTAssertTrue(payload.isExpired(now: now + 120))
        XCTAssertEqual(mac.requests.map(\.method), ["GET"])
        XCTAssertEqual(mac.requests.map(\.path), ["/v1/remote/selection"])
        XCTAssertEqual(mac.requests.first?.headers["Authorization"], "Bearer studio-token")
        XCTAssertEqual(mac.requests.first?.body, Data())

        let long = Mac(try body(String(repeating: "a", count: 4_000)))
        guard case .selection(let cut) = try await YapRemoteMacAPI(transport: long).fetchSelection(on: studio, isPrivacyLocked: { false })
        else { return XCTFail("nothing") }
        XCTAssertEqual(cut.charCount, YapReachSelectionPayload.maximumCharacters)
        XCTAssertTrue(cut.isTruncated)
    }

    func testAMacThatDeclinesSaysWhy() async throws {
        for (reason, expected) in [
            ("empty", YapReachSelectionDecline.empty), ("secureField", .secureField), ("noAccessibility", .noAccessibility),
            ("blockedApp", .blockedApp), ("sensitiveText", .sensitiveText), ("screenLocked", .screenLocked), ("paused", .paused),
            ("disabled", .disabled), ("vaultLocked", .vaultLocked), ("somethingNew", .other),
        ] {
            let api = YapRemoteMacAPI(transport: Mac(try body(nil, reason: reason)))
            let outcome = try await api.fetchSelection(on: studio, isPrivacyLocked: { false })
            XCTAssertEqual(outcome, .declined(expected), reason)
        }
        let blank = try await YapRemoteMacAPI(transport: Mac(try body(" \n"))).fetchSelection(on: studio, isPrivacyLocked: { false })
        XCTAssertEqual(blank, .declined(.empty))
    }

    func testAMacThatCannotIsAFailure() async throws {
        for (status, text, failure) in [
            (404, "{}", YapComputeFailure.unsupported), (401, "{}", .unauthorized), (200, "not json", .badResponse),
        ] {
            do {
                _ = try await YapRemoteMacAPI(transport: Mac(text, status: status)).fetchSelection(on: studio, isPrivacyLocked: { false })
                XCTFail("\(status)")
            } catch {
                XCTAssertEqual(error as? YapComputeFailure, failure, "\(status)")
            }
        }
    }

    func testUnderPrivacyLockTheMacIsNotAskedAndAnAnswerIsNotRead() async throws {
        let asked = Mac(try body("Ship the beta"))
        let locked = try await YapRemoteMacAPI(transport: asked).fetchSelection(on: studio, isPrivacyLocked: { true })
        XCTAssertEqual(locked, .privacyLocked)
        XCTAssertTrue(asked.requests.isEmpty)

        // It comes on while the Mac answers.
        let lock = Lock(false), late = Mac(try body("Ship the beta"), then: { lock.isOn = true })
        let outcome = try await YapRemoteMacAPI(transport: late).fetchSelection(on: studio, isPrivacyLocked: { lock.isOn })
        XCTAssertEqual(outcome, .privacyLocked)
        XCTAssertEqual(late.requests.count, 1)
        for outcome in [outcome, .declined(.sensitiveText)] { XCTAssertFalse(outcome.logValue.contains("Ship")) }
    }

    // MARK: - Never in the Clear

    private struct NoPins: YapE2EEPinStoring {
        func hasPin(_ id: UUID) throws -> Bool { false }
        func savePin(_ id: UUID) throws {}
    }

    /// A Mac that is not known to encrypt, on the same Wi-Fi: everything else may go to it as it
    /// always did, and what is selected on it is not asked for.
    func testTheSelectionIsNeverAskedForInTheClear() async throws {
        let old = Mac("{}", status: 404)
        let api = YapRemoteMacAPI(transport: YapPhoneSyncE2EETransport(base: old, pins: NoPins()))
        do {
            _ = try await api.fetchSelection(on: studio, isPrivacyLocked: { false })
            XCTFail("asked")
        } catch {
            XCTAssertEqual(error as? YapComputeFailure, YapMacComputeAPI.failure(for: YapPhoneSyncE2EETransport.noLongerSealed))
        }
        XCTAssertEqual(Set(old.requests.map(\.path)), [YapPhoneSyncE2EE.helloPath])
        XCTAssertFalse(old.requests.contains { $0.headers["Authorization"]?.contains("studio-token") == true })
        // The same Mac, and something that may.
        _ = try? await api.fetchRemoteStatus(from: studio)
        XCTAssertTrue(old.requests.contains { $0.path.hasPrefix(YapRemoteMacAPI.statusPath) })
    }

    /// The sync manager: the lock as it is saved, and the store cleared with it.
    func testTheAppGoesByTheSavedLockAndClearsWhatIsKept() throws {
        var ios = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { ios.deleteLastPathComponent() }
        let text = try String(contentsOf: ios.appendingPathComponent("Yap/Services/YapSyncManager.swift"), encoding: .utf8)
        func body(_ start: String) throws -> Substring {
            let rest = text[try XCTUnwrap(text.range(of: start), start).upperBound...]
            return rest.prefix(upTo: try XCTUnwrap(rest.range(of: "\n    }\n"), start).lowerBound)
        }
        let fetch = try body("func fetchSelection(from macID: UUID? = nil)")
        let clear = try XCTUnwrap(fetch.range(of: "kept.clear()"))
        let gate = try XCTUnwrap(fetch.range(of: "guard isPrivacyLocked != true, !isLocked() else { return .privacyLocked }"))
        let ask = try XCTUnwrap(fetch.range(of: "remoteAPI.fetchSelection("))
        let again = try XCTUnwrap(fetch.range(of: "guard lockCount == locks, isPrivacyLocked != true, !isLocked()"))
        let save = try XCTUnwrap(fetch.range(of: "kept.save("))
        XCTAssertEqual([clear, gate, ask, again, save].map(\.lowerBound), [clear, gate, ask, again, save].map(\.lowerBound).sorted())
        // What the log says is what came of it, also when the lock came on meanwhile.
        let logged = try XCTUnwrap(fetch.range(of: "[\"answer\": outcome.logValue]"))
        XCTAssertLessThan(again.upperBound, logged.lowerBound)
        XCTAssertTrue(fetch[again.upperBound..<logged.lowerBound].contains("YapReachSelectionOutcome.privacyLocked.logValue"))
        XCTAssertTrue(fetch.contains("store.loadPrivacyLockEnabled() || store.isPrivacyLockOnOrUnknown"))
        XCTAssertTrue(try body("func setPrivacyLocked(_ isLocked: Bool) {").contains("YapVoiceMagicStorage.clearAll(in: store)"))
    }
}
