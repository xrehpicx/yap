import XCTest
@testable import YapCore

/// The camera's lenses, Undo after the shutter, taking a photo back from the Mac, and
/// where a photo goes when the iPhone and the Mac are both recording.
///
/// The cameras themselves are in the app and in the locked camera extension, which are
/// not part of this package. What they decide is in YapCore and is tested for what it
/// does; how they are wired to it is checked by reading their source, as the earlier
/// builds' tests do.
final class YapCameraLensAndSyncTests: XCTestCase {
    // MARK: - Reading the Sources

    private var ios: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // YapCoreTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // YapCore
            .deletingLastPathComponent() // ios
    }

    private func source(_ path: String) throws -> String {
        try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)
    }

    /// The source without its comments.
    private func code(_ source: String) -> String {
        source.components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }

    /// From `opening` to the brace that closes it.
    private func block(
        in code: String,
        from opening: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> String {
        guard let start = code.range(of: opening) else {
            XCTFail("\(opening) is missing", file: file, line: line)
            return ""
        }
        var depth = 1
        var index = start.upperBound
        while index < code.endIndex {
            switch code[index] {
            case "{": depth += 1
            case "}":
                depth -= 1
                if depth == 0 { return String(code[start.lowerBound...index]) }
            default: break
            }
            index = code.index(after: index)
        }
        XCTFail("\(opening) is never closed", file: file, line: line)
        return ""
    }

    // MARK: - Helpers

    /// Answers each address from a script and records what was sent where.
    private final class ScriptedTransport: YapSyncTransport, @unchecked Sendable {
        struct Call {
            var request: YapHTTPRequest
            var endpoint: YapSyncEndpoint
            var timeout: TimeInterval
        }

        private let lock = NSLock()
        private var recorded: [Call] = []
        private let script: @Sendable (YapSyncEndpoint) throws -> YapHTTPResponse

        init(script: @escaping @Sendable (YapSyncEndpoint) throws -> YapHTTPResponse) {
            self.script = script
        }

        var calls: [Call] {
            lock.withLock { recorded }
        }

        func send(_ request: YapHTTPRequest, to endpoint: YapSyncEndpoint, timeout: TimeInterval) async throws -> YapHTTPResponse {
            lock.withLock {
                recorded.append(Call(request: request, endpoint: endpoint, timeout: timeout))
            }
            return try script(endpoint)
        }
    }

    private func stops(
        ultraWide: Bool, switchOvers: [Double], min: Double = 1, max: Double
    ) -> [YapCameraLensOption] {
        YapCameraLensPlanner.options(
            hasUltraWide: ultraWide, switchOverZoomFactors: switchOvers, minZoom: min, maxZoom: max
        )
    }

    // MARK: - The Stops of Each Camera

    func testAProCameraOffersItsUltraWideItsMainLensATwoTimesCropAndItsTelephoto() {
        // Ultra-wide, wide and a 3× telephoto. The device counts from the ultra-wide:
        // the main lens starts at 2.0 and the telephoto at 6.0.
        let three = stops(ultraWide: true, switchOvers: [2, 6], max: 123.75)
        XCTAssertEqual(three.map(\.label), ["0.5", "1", "2", "3"])
        XCTAssertEqual(three.map(\.displayFactor), [0.5, 1, 2, 3])
        XCTAssertEqual(three.map(\.rawZoomFactor), [1, 2, 4, 6])
        XCTAssertEqual(three.map(\.id), ["0.5", "1", "2", "3"])

        // The same with a 5× telephoto, which starts at 10.0.
        let five = stops(ultraWide: true, switchOvers: [2, 10], max: 123.75)
        XCTAssertEqual(five.map(\.label), ["0.5", "1", "2", "5"])
        XCTAssertEqual(five.map(\.rawZoomFactor), [1, 2, 4, 10])

        // It opens on the main lens, never on the ultra-wide the device counts from.
        for switchOvers in [[2.0, 6.0], [2.0, 10.0]] {
            let opensOn = YapCameraLensPlanner.defaultZoomFactor(
                hasUltraWide: true, switchOverZoomFactors: switchOvers, minZoom: 1, maxZoom: 123.75
            )
            XCTAssertEqual(opensOn, 2)
            XCTAssertEqual(YapCameraLensPlanner.displayFactor(forRawZoom: opensOn, wideRawFactor: 2), 1)
        }
    }

    func testACameraWithAnUltraWideAndNoTelephotoOffersHalfOneAndTwo() {
        let dualWide = stops(ultraWide: true, switchOvers: [2], max: 12)
        XCTAssertEqual(dualWide.map(\.label), ["0.5", "1", "2"])
        XCTAssertEqual(dualWide.map(\.rawZoomFactor), [1, 2, 4])
        XCTAssertEqual(
            YapCameraLensPlanner.defaultZoomFactor(hasUltraWide: true, switchOverZoomFactors: [2], minZoom: 1, maxZoom: 12),
            2
        )
        // A device that names no switch-over is taken to change lens at 2.0, as they do.
        XCTAssertEqual(YapCameraLensPlanner.wideRawFactor(hasUltraWide: true, switchOverZoomFactors: []), 2)
        XCTAssertEqual(stops(ultraWide: true, switchOvers: [], max: 12).map(\.label), ["0.5", "1", "2"])
    }

    func testACameraWithATelephotoAndNoUltraWideCountsFromItsMainLens() {
        // Wide and a 2× telephoto: the telephoto is the 2×, and no crop is put beside it.
        let dual = stops(ultraWide: false, switchOvers: [2], max: 16)
        XCTAssertEqual(dual.map(\.label), ["1", "2"])
        XCTAssertEqual(dual.map(\.rawZoomFactor), [1, 2])
        XCTAssertEqual(
            YapCameraLensPlanner.defaultZoomFactor(hasUltraWide: false, switchOverZoomFactors: [2], minZoom: 1, maxZoom: 16),
            1
        )
        // A 2.5× telephoto keeps its own name, beside the 2× crop.
        let longer = stops(ultraWide: false, switchOvers: [2.5], max: 16)
        XCTAssertEqual(longer.map(\.label), ["1", "2", "2.5"])
        XCTAssertEqual(longer.map(\.rawZoomFactor), [1, 2, 2.5])
    }

    func testASingleLensOffersOneAndTwoAndNothingItCannotReach() {
        let single = stops(ultraWide: false, switchOvers: [], max: 16)
        XCTAssertEqual(single.map(\.label), ["1", "2"])
        XCTAssertEqual(single.map(\.rawZoomFactor), [1, 2])
        XCTAssertEqual(
            YapCameraLensPlanner.defaultZoomFactor(hasUltraWide: false, switchOverZoomFactors: [], minZoom: 1, maxZoom: 16),
            1
        )
        // A camera that cannot zoom to 2× has one stop, and so no picker.
        XCTAssertEqual(stops(ultraWide: false, switchOvers: [], max: 1.5).map(\.label), ["1"])
        // A telephoto past what the device allows is not offered.
        XCTAssertEqual(stops(ultraWide: true, switchOvers: [2, 10], max: 8).map(\.label), ["0.5", "1", "2"])
        // Numbers that are not numbers ask for nothing but 1×.
        XCTAssertEqual(stops(ultraWide: false, switchOvers: [.nan], min: .nan, max: .infinity).map(\.label), ["1"])
    }

    func testTwoStopsNeverSitOnTopOfEachOtherAndARealLensWinsOverACrop() {
        // A telephoto at 2.2× is named 2, and is the one kept: the 2× crop gives way.
        let close = stops(ultraWide: true, switchOvers: [2, 4.4], max: 60)
        XCTAssertEqual(close.map(\.label), ["0.5", "1", "2"])
        XCTAssertEqual(close.last?.rawZoomFactor, 4.4)
        // Sorted, widest first, whatever order the device names its lenses in.
        let unsorted = stops(ultraWide: true, switchOvers: [2, 10, 6], max: 123.75)
        XCTAssertEqual(unsorted.map(\.label), ["0.5", "1", "2", "3", "5"])
        for options in [close, unsorted] {
            for (wider, longer) in zip(options, options.dropFirst()) {
                XCTAssertGreaterThanOrEqual(
                    longer.displayFactor - wider.displayFactor, YapCameraLensPlanner.minimumStopSpacing
                )
            }
        }
    }

    // MARK: - What the Picker Says

    func testTheSelectedStopSaysTheZoomAndTheOthersABareNumber() {
        XCTAssertEqual(YapCameraLensPlanner.formattedZoom(1.0, isSelected: true), "1×")
        XCTAssertEqual(YapCameraLensPlanner.formattedZoom(0.5, isSelected: true), "0.5×")
        XCTAssertEqual(YapCameraLensPlanner.formattedZoom(1.4, isSelected: true), "1.4×")
        XCTAssertEqual(YapCameraLensPlanner.formattedZoom(3.0, isSelected: true), "3×")
        XCTAssertEqual(YapCameraLensPlanner.formattedZoom(10.0, isSelected: true), "10×")
        // To a tenth, and a whole number has no decimal.
        XCTAssertEqual(YapCameraLensPlanner.formattedZoom(1.04, isSelected: true), "1×")
        XCTAssertEqual(YapCameraLensPlanner.formattedZoom(1.96, isSelected: true), "2×")
        XCTAssertEqual(YapCameraLensPlanner.formattedZoom(0.5, isSelected: false), ".5")
        XCTAssertEqual(YapCameraLensPlanner.formattedZoom(1.0, isSelected: false), "1")
        XCTAssertEqual(YapCameraLensPlanner.formattedZoom(2.0, isSelected: false), "2")
        XCTAssertEqual(YapCameraLensPlanner.formattedZoom(2.5, isSelected: false), "2.5")
        XCTAssertEqual(YapCameraLensPlanner.formattedZoom(5.0, isSelected: false), "5")

        XCTAssertEqual(YapCameraLensPlanner.displayFactor(forRawZoom: 1, wideRawFactor: 2), 0.5)
        XCTAssertEqual(YapCameraLensPlanner.displayFactor(forRawZoom: 2.8, wideRawFactor: 2), 1.4, accuracy: 0.0001)
        XCTAssertEqual(YapCameraLensPlanner.displayFactor(forRawZoom: 3, wideRawFactor: 1), 3)
        // Nothing to divide by: 1×.
        XCTAssertEqual(YapCameraLensPlanner.displayFactor(forRawZoom: 3, wideRawFactor: 0), 1)
    }

    func testTheActiveStopIsTheLongestLensTheZoomHasReached() {
        let options = stops(ultraWide: true, switchOvers: [2, 6], max: 123.75)
        func active(_ raw: Double) -> String? {
            YapCameraLensPlanner.activeLensID(forRawZoom: raw, options: options)
        }
        XCTAssertEqual(active(1), "0.5")
        XCTAssertEqual(active(1.6), "0.5")
        XCTAssertEqual(active(2), "1")
        // Pinched to 1.4×: still the main lens.
        XCTAssertEqual(active(2.8), "1")
        XCTAssertEqual(active(4), "2")
        // A glide that stops a hair short of the stop is on it.
        XCTAssertEqual(active(3.99), "2")
        XCTAssertEqual(active(6), "3")
        XCTAssertEqual(active(20), "3")
        // Below the widest, or not a number: the widest.
        XCTAssertEqual(active(0.4), "0.5")
        XCTAssertEqual(active(.nan), "0.5")
        XCTAssertNil(YapCameraLensPlanner.activeLensID(forRawZoom: 2, options: []))
    }

    func testACamerasZoomSetupNamesItsStopsItsLimitsAndWhatEachStopSays() {
        let pro = YapCameraZoomSetup(hasUltraWide: true, switchOverZoomFactors: [2, 6], minZoom: 1, maxZoom: 123.75)
        XCTAssertEqual(pro.options.map(\.label), ["0.5", "1", "2", "3"])
        XCTAssertEqual(pro.wideRawFactor, 2)
        XCTAssertEqual(pro.defaultRawFactor, 2)
        XCTAssertEqual(pro.minRawFactor, 1)
        // A pinch stops at ten times the main lens, far short of what the device allows.
        XCTAssertEqual(pro.maxPinchRawFactor, 20)
        XCTAssertEqual(pro.clamped(100), 20)
        XCTAssertEqual(pro.clamped(0.2), 1)
        XCTAssertEqual(pro.clamped(.nan), 1)

        func titles(_ raw: Double) -> [String] {
            pro.options.map { pro.title(for: $0, rawZoom: raw) }
        }
        // As it opens: 1× is selected.
        XCTAssertEqual(titles(pro.defaultRawFactor), [".5", "1×", "2", "3"])
        XCTAssertEqual(titles(1), ["0.5×", "1", "2", "3"])
        // Pinched between two stops, the one it is on says where.
        XCTAssertEqual(titles(2.8), [".5", "1.4×", "2", "3"])
        XCTAssertEqual(titles(1.4), ["0.7×", "1", "2", "3"])
        XCTAssertEqual(titles(4), [".5", "1", "2×", "3"])
        XCTAssertEqual(titles(6), [".5", "1", "2", "3×"])
        XCTAssertEqual(titles(20), [".5", "1", "2", "10×"])

        // The device allows less than ten times: that is the limit.
        let dualWide = YapCameraZoomSetup(hasUltraWide: true, switchOverZoomFactors: [2], minZoom: 1, maxZoom: 12)
        XCTAssertEqual(dualWide.maxPinchRawFactor, 12)
        XCTAssertEqual(YapCameraLensPlanner.maxPinchZoomFactor(wideRawFactor: 1, minZoom: 1, maxZoom: 16), 10)

        // The front camera: no picker, and it opens where it is.
        let front = YapCameraZoomSetup(
            hasUltraWide: false, switchOverZoomFactors: [], minZoom: 1, maxZoom: 16, showsLensPicker: false
        )
        XCTAssertTrue(front.options.isEmpty)
        XCTAssertEqual(front.defaultRawFactor, 1)
        XCTAssertNil(front.activeLensID(forRawZoom: 1))
        XCTAssertTrue(YapCameraZoomSetup.none.options.isEmpty)
        XCTAssertEqual(YapCameraZoomSetup.none.maxPinchRawFactor, 1)
    }

    /// ARKit's camera has one lens on most iPhones, and its 1× is the first thing it can be set to.
    func testSpacesZoomsWithinWhatItsCameraAndItsLimitAllow() {
        let single = YapSpaceZoomRange(hasUltraWide: false, switchOverZoomFactors: [], minZoom: 1, maxZoom: 123, limit: 5)
        XCTAssertEqual(single.stops, [1, 1.5, 2, 3])
        XCTAssertEqual([single.unitFactor, single.minDisplay, single.maxDisplay], [1, 1, 5])
        XCTAssertEqual(single.factor(for: 40), 5)
        XCTAssertEqual(single.factor(for: 0.2), 1)
        XCTAssertEqual(single.factor(for: .nan), 1)

        // With an ultra-wide the device counts from that, and a scan goes no further than 3×.
        let double = YapSpaceZoomRange(hasUltraWide: true, switchOverZoomFactors: [2, 6], minZoom: 1, maxZoom: 60, limit: 3)
        XCTAssertEqual(double.stops, [0.5, 1, 2, 3])
        XCTAssertEqual([double.unitFactor, double.minDisplay, double.maxDisplay], [2, 0.5, 3])
        XCTAssertEqual(double.factor(for: 1), 2)
        XCTAssertEqual(double.factor(for: 9), 6)

        // A telephoto alone is no ultra-wide.
        XCTAssertEqual(YapSpaceZoomRange(hasUltraWide: false, switchOverZoomFactors: [2], minZoom: 1, maxZoom: 10, limit: 5).unitFactor, 1)
        // Only what can be reached is offered, and nothing where there is nothing to choose.
        XCTAssertEqual(YapSpaceZoomRange(hasUltraWide: false, switchOverZoomFactors: [], minZoom: 1, maxZoom: 2, limit: 5).stops, [1, 1.5, 2])
        XCTAssertFalse(YapSpaceZoomRange.none.canZoom)
        XCTAssertFalse(YapSpaceZoomRange(hasUltraWide: false, switchOverZoomFactors: [], minZoom: .nan, maxZoom: .infinity, limit: 5).canZoom)
    }

    func testTheStopOfASpaceSaysTheZoomAsItIs() {
        let range = YapSpaceZoomRange(hasUltraWide: false, switchOverZoomFactors: [], minZoom: 1, maxZoom: 16, limit: 5)
        let titles = { (zoom: Double) in range.stops.map { range.title(for: $0, at: zoom) } }
        XCTAssertEqual(titles(1), ["1×", "1.5×", "2×", "3×"])
        XCTAssertEqual(titles(1.4), ["1.4×", "1.5×", "2×", "3×"])
        XCTAssertEqual(titles(4.2), ["1×", "1.5×", "2×", "4.2×"])
        XCTAssertEqual(range.activeStop(at: 1.4), 1)
        XCTAssertEqual(range.activeStop(at: 1.5), 1.5)
    }

    // MARK: - Taking a Photo Back From the Mac

    func testDeleteAsksTheMacForOnePhotoByItsID() async throws {
        let id = try XCTUnwrap(UUID(uuidString: "0F1E2D3C-4B5A-4978-8695-A4B3C2D1E0F9"))
        let request = YapVisualMediaClient.deleteRequest(token: "tok-123", id: id)
        XCTAssertEqual(request.method, "DELETE")
        XCTAssertEqual(request.path, "/v1/media/0F1E2D3C-4B5A-4978-8695-A4B3C2D1E0F9")
        XCTAssertEqual(request.headers, ["Authorization": "Bearer tok-123"])
        XCTAssertTrue(request.body.isEmpty)
        let wire = String(decoding: request.serialized(hostHeader: "studio.local:48391"), as: UTF8.self)
        XCTAssertTrue(wire.hasPrefix("DELETE /v1/media/0F1E2D3C-4B5A-4978-8695-A4B3C2D1E0F9 HTTP/1.1\r\n"))
        XCTAssertTrue(wire.contains("\r\nAuthorization: Bearer tok-123\r\n"))
        XCTAssertTrue(wire.contains("\r\nContent-Length: 0\r\n"))

        let mac = YapSyncEndpoint(host: "studio.local", port: 48_391)
        let transport = ScriptedTransport { _ in YapHTTPResponse(status: 204) }
        let deleted = await YapVisualMediaClient(transport: transport, timeout: 20)
            .delete(id: id, candidates: [mac], token: "tok-123")
        XCTAssertTrue(deleted)
        XCTAssertEqual(transport.calls.count, 1)
        XCTAssertEqual(transport.calls.first?.request, request)
        XCTAssertEqual(transport.calls.first?.endpoint, mac)
        // A removal does not get the twenty seconds a photo does.
        XCTAssertEqual(transport.calls.first?.timeout, 8)
    }

    func testOnlyAnAnswerThatSaysThePhotoIsGoneCountsAsDeleted() async {
        let mac = YapSyncEndpoint(host: "studio.local", port: 48_391)
        // Removed, or never there.
        for status in [200, 204, 404] {
            let transport = ScriptedTransport { _ in YapHTTPResponse(status: status) }
            let deleted = await YapVisualMediaClient(transport: transport).delete(id: UUID(), candidates: [mac], token: "tok")
            XCTAssertTrue(deleted, "\(status)")
            XCTAssertTrue(YapVisualMediaClient.isDeleted(YapHTTPResponse(status: status)), "\(status)")
        }
        // A Mac that does not allow it (405), a token it refuses, a Mac that is busy: its
        // copy stays, and nothing is asked twice.
        for status in [405, 401, 403, 423, 500, 503] {
            let transport = ScriptedTransport { _ in YapHTTPResponse(status: status) }
            let deleted = await YapVisualMediaClient(transport: transport).delete(id: UUID(), candidates: [mac], token: "tok")
            XCTAssertFalse(deleted, "\(status)")
            XCTAssertEqual(transport.calls.count, 1, "\(status)")
        }

        // What the log is told keeps the three apart. "Not there" is all a 404 says: a
        // Mac without this route answers it too, and still has its copy.
        XCTAssertEqual(YapVisualMediaClient.deleteOutcome(for: YapHTTPResponse(status: 200)), .removed)
        XCTAssertEqual(YapVisualMediaClient.deleteOutcome(for: YapHTTPResponse(status: 204)), .removed)
        XCTAssertEqual(YapVisualMediaClient.deleteOutcome(for: YapHTTPResponse(status: 404)), .notFound)
        XCTAssertEqual(YapVisualMediaClient.deleteOutcome(for: YapHTTPResponse(status: 405)), .refused(status: 405))
        XCTAssertEqual(
            [YapMediaDeleteOutcome.removed, .notFound, .refused(status: 405), .unreachable].map(\.diagnosticName),
            ["removed", "not_found", "http_405", "unreachable"]
        )
        XCTAssertEqual(
            [YapMediaDeleteOutcome.removed, .notFound, .refused(status: 405), .unreachable].map(\.isGone),
            [true, true, false, false]
        )
        let dead = ScriptedTransport { _ in throw YapPeerSyncError.timedOut }
        let outcome = await YapVisualMediaClient(transport: dead).deleteOutcome(id: UUID(), candidates: [mac], token: "tok")
        XCTAssertEqual(outcome, .unreachable)
    }

    func testDeleteTriesTheNextAddressOnlyWhenOneCannotBeReachedAndNeverThrows() async {
        let away = YapSyncEndpoint(host: "10.0.0.9", port: 48_391)
        let home = YapSyncEndpoint(host: "studio.local", port: 48_391)
        let never = YapSyncEndpoint(host: "unused.local", port: 48_391)

        let transport = ScriptedTransport { endpoint in
            if endpoint == away { throw YapPeerSyncError.unreachable("down") }
            return YapHTTPResponse(status: 200)
        }
        let deleted = await YapVisualMediaClient(transport: transport).delete(id: UUID(), candidates: [away, home, never], token: "tok")
        XCTAssertTrue(deleted)
        XCTAssertEqual(transport.calls.map(\.endpoint), [away, home])

        // The Mac answered 405 at the first address: the other is the same Mac.
        let old = ScriptedTransport { _ in YapHTTPResponse(status: 405) }
        let refused = await YapVisualMediaClient(transport: old).delete(id: UUID(), candidates: [away, home], token: "tok")
        XCTAssertFalse(refused)
        XCTAssertEqual(old.calls.count, 1)

        // Nothing answers: not deleted, and no error either.
        let dead = ScriptedTransport { _ in throw YapPeerSyncError.timedOut }
        let unreachable = await YapVisualMediaClient(transport: dead).delete(id: UUID(), candidates: [away, home], token: "tok")
        XCTAssertFalse(unreachable)
        XCTAssertEqual(dead.calls.count, 2)

        // An answer that was not one, or anything else going wrong, ends it there.
        let garbled = ScriptedTransport { _ in throw YapPeerSyncError.badResponse }
        let broken = await YapVisualMediaClient(transport: garbled).delete(id: UUID(), candidates: [away, home], token: "tok")
        XCTAssertFalse(broken)
        XCTAssertEqual(garbled.calls.count, 1)
        let cancelled = ScriptedTransport { _ in throw CancellationError() }
        let stopped = await YapVisualMediaClient(transport: cancelled).delete(id: UUID(), candidates: [away, home], token: "tok")
        XCTAssertFalse(stopped)
        XCTAssertEqual(cancelled.calls.count, 1)

        // No address, or no token: nothing is sent.
        let quiet = ScriptedTransport { _ in YapHTTPResponse(status: 200) }
        let nowhere = await YapVisualMediaClient(transport: quiet).delete(id: UUID(), candidates: [], token: "tok")
        XCTAssertFalse(nowhere)
        let unpaired = await YapVisualMediaClient(transport: quiet).delete(id: UUID(), candidates: [home], token: "")
        XCTAssertFalse(unpaired)
        XCTAssertTrue(quiet.calls.isEmpty)
    }

    func testAPhotoIsTakenBackOnlyWhenTheMacMayHaveItAndPhotosMayLeave() {
        // Nothing about a photo leaves under Privacy Lock, or with photo sync off.
        XCTAssertTrue(YapVisualMediaRemoval.isAllowed(privacyLockEnabled: false, mediaSyncEnabled: true))
        XCTAssertFalse(YapVisualMediaRemoval.isAllowed(privacyLockEnabled: true, mediaSyncEnabled: true))
        XCTAssertFalse(YapVisualMediaRemoval.isAllowed(privacyLockEnabled: false, mediaSyncEnabled: false))
        XCTAssertFalse(YapVisualMediaRemoval.isAllowed(privacyLockEnabled: true, mediaSyncEnabled: false))

        // Just taken, never sent: Undo costs no request.
        let fresh = YapVisualMoment(kind: .whiteboard)
        XCTAssertFalse(YapVisualMediaRemoval.macMayHave(fresh, wasSent: false))
        XCTAssertEqual(YapVisualMediaRemoval.ids(for: fresh), [fresh.id])

        // An upload was started and its answer never came: the Mac may have it.
        XCTAssertTrue(YapVisualMediaRemoval.macMayHave(fresh, wasSent: true))

        // The Mac saved it.
        var synced = fresh
        synced.syncedToMacAt = Date()
        XCTAssertTrue(YapVisualMediaRemoval.macMayHave(synced, wasSent: false))

        // Saved, then captioned: this version has not gone, the one before is on the Mac.
        // Both ids are asked for, the version first.
        var edited = synced
        edited.macReceipt = YapMediaReceipt(attachedTo: "meeting")
        edited.needsUploadAgain()
        XCTAssertFalse(edited.isSyncedToMac)
        XCTAssertNotEqual(edited.uploadId, edited.id)
        XCTAssertTrue(YapVisualMediaRemoval.macMayHave(edited, wasSent: false))
        XCTAssertEqual(YapVisualMediaRemoval.ids(for: edited), [edited.uploadId, edited.id])
    }

    // MARK: - Where a Photo Goes

    func testThePlaceAPhotoGoesIsNamedForEveryMixOfIPhoneAndMacRecording() {
        func label(meeting: Bool, ambient: Bool, mac: YapRemoteMacSessionMode?) -> String? {
            YapCaptureDestination.label(
                localMeetingTitle: meeting ? "Design Review" : nil,
                isLocalAmbient: ambient,
                remoteMacMode: mac,
                remoteMacTitle: "Studio"
            )
        }
        // Nothing is being recorded anywhere: "Saved" stands alone.
        XCTAssertNil(label(meeting: false, ambient: false, mac: nil))
        XCTAssertNil(label(meeting: false, ambient: false, mac: .idle))

        // One recording.
        XCTAssertEqual(label(meeting: true, ambient: false, mac: nil), "Meeting")
        XCTAssertEqual(label(meeting: false, ambient: true, mac: nil), "Ambient")
        XCTAssertEqual(label(meeting: false, ambient: false, mac: .meeting), "Mac Meeting")
        XCTAssertEqual(label(meeting: false, ambient: false, mac: .ambient), "Mac Ambient")

        // Two on this iPhone.
        XCTAssertEqual(label(meeting: true, ambient: true, mac: nil), "Meeting & Ambient")
        XCTAssertEqual(label(meeting: true, ambient: true, mac: .idle), "Meeting & Ambient")

        // This iPhone and the Mac: the iPhone's own first.
        XCTAssertEqual(label(meeting: true, ambient: false, mac: .ambient), "Meeting & Mac Ambient")
        XCTAssertEqual(label(meeting: true, ambient: false, mac: .meeting), "Meeting & Mac Meeting")
        XCTAssertEqual(label(meeting: false, ambient: true, mac: .meeting), "Ambient & Mac Meeting")
        XCTAssertEqual(label(meeting: false, ambient: true, mac: .ambient), "Ambient & Mac Ambient")

        // All three: two are named, the meeting here and what the Mac is doing.
        XCTAssertEqual(label(meeting: true, ambient: true, mac: .ambient), "Meeting & Mac Ambient")
        XCTAssertEqual(label(meeting: true, ambient: true, mac: .meeting), "Meeting & Mac Meeting")

        // A meeting that has no title yet is a meeting all the same.
        XCTAssertEqual(
            YapCaptureDestination.label(localMeetingTitle: "", isLocalAmbient: false, remoteMacMode: nil),
            "Meeting"
        )
        // A cover is a picture for Vibes, whatever is being recorded. The other kinds go
        // where the recording is.
        let busy = YapCaptureDestination(localMeetingTitle: "Standup", isLocalAmbient: true, remoteMacMode: .meeting)
        XCTAssertEqual(busy.label(for: .dayCover), "Vibes Cover")
        XCTAssertEqual(YapCaptureDestination().label(for: .dayCover), "Vibes Cover")
        for kind in [YapVisualMomentKind.whiteboard, .slide, .ambientPhoto] {
            XCTAssertEqual(busy.label(for: kind), "Meeting & Mac Meeting")
        }
    }

    func testTheCameraSaysWhatIsBeingRecordedHereAndOnTheMac() {
        // Ambient on this iPhone alone has no pill, as before.
        XCTAssertNil(YapCaptureDestination(isLocalAmbient: true).statusTitle)
        XCTAssertNil(YapCaptureDestination(isLocalAmbient: true, remoteMacMode: .idle).statusAccessibilityLabel)

        let here = YapCaptureDestination(localMeetingTitle: "Design Review")
        XCTAssertEqual(here.statusTitle, "Design Review")
        XCTAssertEqual(here.statusAccessibilityLabel, "Recording Design Review")
        XCTAssertTrue(here.isMeetingUnderWay)
        XCTAssertEqual(YapCaptureDestination(localMeetingTitle: "  ").statusTitle, "Meeting")
        XCTAssertEqual(YapCaptureDestination(localMeetingTitle: "").statusAccessibilityLabel, "Recording meeting")

        // The Mac's meeting shows with nothing recording here, and opens on Whiteboard.
        let mac = YapCaptureDestination(isLocalAmbient: true, remoteMacMode: .meeting, remoteMacTitle: "Studio")
        XCTAssertEqual(mac.statusTitle, "Mac Meeting")
        XCTAssertEqual(mac.statusAccessibilityLabel, "Meeting on Studio")
        XCTAssertTrue(mac.isMeetingUnderWay)
        XCTAssertFalse(mac.hasLocalMeeting)

        let listening = YapCaptureDestination(remoteMacMode: .ambient)
        XCTAssertEqual(listening.statusTitle, "Mac Ambient")
        XCTAssertEqual(listening.statusAccessibilityLabel, "Ambient on your Mac")
        XCTAssertFalse(listening.isMeetingUnderWay)

        // Both at once.
        let both = YapCaptureDestination(localMeetingTitle: "Standup", remoteMacMode: .ambient, remoteMacTitle: "Studio")
        XCTAssertEqual(both.statusTitle, "Standup · Mac Ambient")
        XCTAssertEqual(both.statusAccessibilityLabel, "Recording Standup, Ambient on Studio")
    }

    func testUndoStaysUpLongEnoughToReachAndAPhotoWaitsBeforeItGoes() {
        XCTAssertEqual(YapCaptureUndo.savedDuration, 4)
        XCTAssertEqual(YapCaptureUndo.undoneDuration, 1.8)
        XCTAssertEqual(YapCaptureUndo.savedDuration(voiceOverRunning: false), 4)
        XCTAssertGreaterThan(YapCaptureUndo.savedDuration(voiceOverRunning: true), 6)
        // A photo goes nowhere while the pill is up (`YapCaptureHold`), so Undo and Lock never
        // have anything to take back.
        XCTAssertGreaterThanOrEqual(YapCaptureUndo.uploadDelay, YapCaptureUndo.savedDuration)
    }

    // MARK: - How the Cameras Are Wired

    func testYapsCameraUsesEveryBackLensOpensOnOneTimesAndNeverTouchesAudio() throws {
        let camera = code(try source("Yap/Views/YapCameraCaptureView.swift"))

        // Ambient Listening and a meeting record through the audio session, and the camera
        // leaves it exactly as it is. A clip's sound is `YapClipRecorder`'s alone.
        XCTAssertTrue(camera.contains("session.automaticallyConfiguresApplicationAudioSession = false"))
        XCTAssertFalse(camera.contains(".audio"))
        XCTAssertFalse(camera.contains("AVAudioSession"))
        XCTAssertFalse(camera.contains("AVCaptureAudioDataOutput"))
        XCTAssertEqual(camera.components(separatedBy: "session.addInput(").count - 1, 1)

        // The best back camera there is, in this order.
        XCTAssertTrue(camera.contains(
            ".builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera, .builtInWideAngleCamera"
        ))
        XCTAssertTrue(camera.contains("position == .back ? backCameras : [.builtInWideAngleCamera]"))
        let setup = block(in: camera, from: "private static func zoomSetup(for device: AVCaptureDevice, position: AVCaptureDevice.Position) -> YapCameraZoomSetup {")
        XCTAssertTrue(setup.contains("$0.deviceType == .builtInUltraWideCamera"))
        XCTAssertTrue(setup.contains("device.virtualDeviceSwitchOverVideoZoomFactors.map(\\.doubleValue)"))
        // The front camera has no picker.
        XCTAssertTrue(setup.contains("showsLensPicker: position == .back"))

        // 1× is set once the session has settled on its format, which is when the
        // configuration is committed: before that, committing would put the zoom back.
        let configure = block(in: camera, from: "private func configure(position: AVCaptureDevice.Position) -> State? {")
        let connected = try XCTUnwrap(configure.range(of: "connect(device)"))
        let zoomed = try XCTUnwrap(configure.range(of: "setZoom(zoom, on: device)"))
        XCTAssertLessThan(connected.lowerBound, zoomed.lowerBound)
        XCTAssertTrue(configure.contains("let zoom = CGFloat(setup.defaultRawFactor)"))
        XCTAssertFalse(configure.contains("beginConfiguration"))
        let connect = block(in: camera, from: "private func connect(_ device: AVCaptureDevice) -> State? {")
        XCTAssertTrue(connect.contains("session.beginConfiguration()\n        defer { session.commitConfiguration() }"))
        // And it is on 1× before the camera is published as running.
        let run = block(in: camera, from: "private func configureAndRun(_ ticket: Int) {")
        let started = try XCTUnwrap(run.range(of: "self.session.startRunning()"))
        let restored = try XCTUnwrap(run.range(of: "self.restoreZoomAfterStart()"))
        let published = try XCTUnwrap(run.range(of: "self.publish(self.session.isRunning ? .running : .failed, for: ticket)"))
        XCTAssertLessThan(started.lowerBound, restored.lowerBound)
        XCTAssertLessThan(restored.lowerBound, published.lowerBound)

        // A stop glides, a pinch follows the fingers, and both stay inside the limits.
        let select = block(in: camera, from: "func selectLens(_ option: YapCameraLensOption) {")
        XCTAssertTrue(select.contains("device.cancelVideoZoomRamp()"))
        XCTAssertTrue(select.contains("device.ramp(toVideoZoomFactor: clamped, withRate: 12)"))
        XCTAssertTrue(select.contains("try? device.lockForConfiguration()"))
        let pinch = block(in: camera, from: "func setPinchZoom(rawFactor: CGFloat) {")
        XCTAssertTrue(pinch.contains("min(max(rawFactor, minRawZoom), max(minRawZoom, maxPinchRawZoom))"))
        XCTAssertTrue(camera.contains("addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:))))"))
        XCTAssertTrue(camera.contains("onPinchZoom?(zoomAtPinchStart * pinch.scale)"))

        // The decks are given the back camera's stops and none for the front camera's, and
        // every housing puts each of them where it can be pressed.
        XCTAssertTrue(camera.contains("lenses: camera.position == .back ? camera.lensOptions : []"))
        XCTAssertTrue(camera.contains("selectLens: { camera.selectLens($0) }"))
        XCTAssertTrue(camera.contains("zoom: { camera.setPinchZoom(rawFactor: CGFloat($0)) }"))
        let decks = code(try source("Yap/Views/YapCameraDecks.swift"))
        XCTAssertTrue(decks.contains(".accessibilityIdentifier(\"camera_lens_dial\")"))
        XCTAssertEqual(decks.components(separatedBy: ".accessibilityIdentifier(\"camera_lens_picker\")").count - 1, 2)
        XCTAssertEqual(decks.components(separatedBy: ".yapCameraLens(option, isActive:").count - 1, 3)
        // Those are Classic's. The themes have theirs from the two wrappers that name them.
        let kit = code(try source("Yap/Views/YapCameraThemeKit.swift"))
        XCTAssertEqual(kit.components(separatedBy: ".yapCameraLens(option, isActive:").count - 1, 2)
        for housing in ["Plate", "LightMeter", "Grid", "Glass", "DataBack", "Heritage", "Reel"] {
            let deck = code(try source("Yap/Views/YapCamera\(housing)Deck.swift"))
            XCTAssertTrue(deck.contains("YapCameraZoomControl(") || deck.contains("YapCameraLensKey("), housing)
            XCTAssertFalse(deck.contains("actions.selectLens("), housing)
        }
    }

    func testAClipTakesTheMicrophoneOnlyWhenNothingElseInYapHasIt() throws {
        let camera = code(try source("Yap/Views/YapCameraCaptureView.swift"))
        XCTAssertTrue(camera.contains("camera.clips.isMicrophoneInUse = { YapVisualCaptureService.shared.isMicrophoneInUse }"))

        let clips = code(try source("Yap/Services/YapClipRecorder.swift"))
        // Until it has been told otherwise, the microphone is taken.
        XCTAssertTrue(clips.contains("var isMicrophoneInUse: () -> Bool = { true }"))
        // The audio session is set up in one place, which is only reached for sound.
        XCTAssertEqual(clips.components(separatedBy: "setCategory(").count - 1, 1)
        XCTAssertEqual(clips.components(separatedBy: "setActive(true").count - 1, 1)
        let attach = block(in: clips, from: "func attach(to session: AVCaptureSession, track: YapClipAudio.Track) -> YapClipAudio.Track? {")
        let silent = try XCTUnwrap(attach.range(of: "guard track == .sound else {"))
        let sound = try XCTUnwrap(attach.range(of: "addMicrophone(to: session)"))
        XCTAssertLessThan(silent.lowerBound, sound.lowerBound)
        // Switched off again only if nothing has started listening since.
        let release = block(in: clips, from: "private func releaseAudioSession() {")
        let asked = try XCTUnwrap(release.range(of: "YapClipAudio.releasesAudioSession("))
        let off = try XCTUnwrap(release.range(of: "self.deactivateAudioSession(claim)"))
        XCTAssertLessThan(asked.lowerBound, off.lowerBound)
        // Not on the main thread, which it can hold up for seconds: in turn with the engine's
        // starts, and not under an engine that has started meanwhile.
        XCTAssertFalse(clips.contains("setActive(false"))
        // `YapAudioSessionClaimsTests` has what the claims do.
        XCTAssertTrue(camera.contains("camera.clips.deactivateAudioSession = { [speech = model.speechService] in speech.releaseAudioSession($0) }"))

        // Asked once more as a clip begins: something may have started listening since the
        // camera was set to Video.
        let start = block(in: camera, from: "func startRecording(_ completion: @escaping (YapRecordedClip?) -> Void) {")
        let planned = try XCTUnwrap(start.range(of: "let track = clips.plannedTrack()"))
        let released = try XCTUnwrap(start.range(of: "self.clips.releaseMicrophone(from: self.session)"))
        let begun = try XCTUnwrap(start.range(of: "self.clips.start("))
        XCTAssertLessThan(planned.lowerBound, released.lowerBound)
        XCTAssertLessThan(released.lowerBound, begun.lowerBound)

        // Everything in Yap that listens counts.
        let service = code(try source("Yap/Services/YapVisualCaptureService.swift"))
        let inUse = block(in: service, from: "var isMicrophoneInUse: Bool {")
        for listener in ["isAmbientListening", "activeMeeting != nil", "isDictating", "islandDictation != nil", "captioningID != nil", "isEngineHot", "isAmbientCapturing"] {
            XCTAssertTrue(inUse.contains(listener), listener)
        }
        // A clip is the meeting's it was begun in.
        XCTAssertTrue(camera.contains("let meetingId = model.activeMeeting?.id\n        YapHaptics.camera(feel.transport)"))
        XCTAssertTrue(camera.contains("visual.capture(clip: clip, kind: kind, meetingId: meetingId, look: look, permit: permit)"))
    }

    func testTheShutterSavesAtOnceAndASmallPillOffersUndo() throws {
        let camera = code(try source("Yap/Views/YapCameraCaptureView.swift"))

        // Nothing covers the viewfinder any more.
        XCTAssertFalse(camera.contains("YapCaptureReviewCard"))
        XCTAssertFalse(camera.contains("camera_review"))
        XCTAssertFalse(camera.contains("reviewID"))

        // Saved as the shutter is pressed, with where it went.
        let save = block(in: camera, from: "private func save(_ photoData: Data, flattensPage: Bool, look: YapCaptureLook) {")
        XCTAssertTrue(save.contains("photoData: photoData, kind: kind, flattensPage: flattensPage, look: look, undoFor: seconds"))
        XCTAssertTrue(save.contains("visual.captureDestinationLabel(for: kind)"))
        XCTAssertTrue(save.contains(".saved(id: moment.id, destination: destination)"))

        // The pill: thumbnail, "Saved to Ambient", Undo, Lock.
        let pill = block(in: camera, from: "private struct YapCaptureUndoPill: View {")
        XCTAssertTrue(pill.contains("YapVisualThumbnail(moment: moment, side: 38, cornerRadius: 9)"))
        XCTAssertTrue(pill.contains("Text(\"Saved to \\(destination)\")"))
        XCTAssertTrue(camera.contains("private static let ordinaryPlace = \"Ambient\""))
        XCTAssertTrue(pill.contains("key(\"Undo\", filled: true)"))
        XCTAssertTrue(pill.contains("key(\"Lock\", filled: false)"))
        XCTAssertTrue(pill.contains(".accessibilityIdentifier(\"camera_lock_button\")"))
        XCTAssertTrue(pill.contains(".accessibilityIdentifier(\"camera_undo_button\")"))
        // Its thumbnail opens the photo, where the caption, the cover switch, the text
        // and Delete are.
        XCTAssertTrue(camera.contains("onOpen: { open(saved.moment) }"))
        XCTAssertTrue(camera.contains(".yapMediaViewer($viewing.viewerRequest(\"camera\") { .single($0.id) }, model: model)"))
        let detail = code(try source("Yap/Views/YapMomentInspector.swift"))
        XCTAssertTrue(detail.contains("model.visual.toggleVoiceCaption(for: moment)"))
        XCTAssertTrue(detail.contains(".accessibilityIdentifier(\"visual_detail_voice_caption\")"))
        XCTAssertTrue(detail.contains(".accessibilityIdentifier(\"visual_detail_cover_toggle\")"))
        XCTAssertTrue(code(try source("Yap/Views/YapMediaViewerChrome.swift")).contains(".accessibilityIdentifier(\"visual_detail_delete\")"))

        // It goes away by itself, and the next photo or Undo cancels that.
        let show = block(in: camera, from: "private func show(_ notice: YapCaptureNotice, for seconds: TimeInterval) {")
        XCTAssertTrue(show.contains("noticeDismissal?.cancel()"))
        XCTAssertTrue(show.contains("dismissNotice(after: seconds)"))
        let dismissal = block(in: camera, from: "private func dismissNotice(after seconds: TimeInterval) {")
        XCTAssertTrue(dismissal.contains("noticeDismissal?.cancel()"))
        XCTAssertTrue(dismissal.contains("guard !Task.isCancelled, self.notice == notice else { return }"))
        let undo = block(in: camera, from: "private func undo(_ moment: YapVisualMoment) {")
        let cancelled = try XCTUnwrap(undo.range(of: "noticeDismissal?.cancel()"))
        let undone = try XCTUnwrap(undo.range(of: "visual.undoCapture(moment)"))
        XCTAssertLessThan(cancelled.lowerBound, undone.lowerBound)
        XCTAssertTrue(undo.contains("YapHaptics.medium()"))
        XCTAssertTrue(undo.contains("show(.undone, for: YapCaptureUndo.undoneDuration)"))

        // The viewfinder stays clear of a floating Mac/meeting status pill (the destination
        // already rides on the "Saved" pill), and the camera never reads the Mac's session itself.
        XCTAssertFalse(camera.contains("camera_recording_pill"))
        XCTAssertFalse(camera.contains("remoteMacSession"))
    }

    func testUndoDeletesHereCallsOffTheCopyToPhotosAndTakesThePhotoBackFromTheMac() throws {
        let service = code(try source("Yap/Services/YapVisualCaptureService.swift"))

        // A whiteboard while a meeting is recorded here or on the Mac, and the Mac is named
        // as a place a photo goes, only when the photo will go there. One predicate
        // decides for both, and it is the only thing that reads the Mac's session.
        let effective = block(in: service, from: "var effectiveRemoteSession: YapRemoteMacSession? {")
        XCTAssertTrue(effective.contains("YapCaptureDestination.effectiveRemoteSession("))
        XCTAssertTrue(effective.contains("app.remoteMacSession,"))
        XCTAssertTrue(effective.contains("primaryMacID: app.sync.state.primaryMac?.id"))
        XCTAssertTrue(effective.contains("privacyLockEnabled: app.settings.privacyLockEnabled"))
        XCTAssertTrue(effective.contains("mediaSyncEnabled: app.settings.syncVisualMediaToMac"))
        XCTAssertEqual(service.components(separatedBy: "remoteMacSession").count - 1, 1)
        let destination = block(in: service, from: "var captureDestination: YapCaptureDestination {")
        XCTAssertTrue(destination.contains("remoteSession: effectiveRemoteSession"))
        let kind = block(in: service, from: "var defaultKind: YapVisualMomentKind {")
        XCTAssertTrue(kind.contains("captureDestination.isMeetingUnderWay ? .whiteboard : .ambientPhoto"))
        let label = block(in: service, from: "func captureDestinationLabel(for kind: YapVisualMomentKind) -> String? {")
        XCTAssertTrue(label.contains("captureDestination.label(for: kind)"))

        let undo = block(in: service, from: "func undoCapture(_ moment: YapVisualMoment) -> Bool {")
        XCTAssertTrue(undo.contains("guard remove(moment) else { return false }"))
        let calledOff = block(in: service, from: "private func cancelPhotoSave(of id: UUID) {")
        XCTAssertTrue(calledOff.contains("momentPhotoSaves.callOff(id)"))
        XCTAssertTrue(calledOff.contains("photoSaveTasks.removeValue(forKey: ticket)?.cancel()"))
        // Deleting is what takes it back from the Mac, so Delete anywhere does too. A
        // caption being dictated for the photo is dropped first.
        let delete = block(in: service, from: "private func remove(_ moment: YapVisualMoment) -> Bool {")
        XCTAssertTrue(delete.contains("cancelVoiceCaption()"))
        XCTAssertTrue(delete.contains("cancelPhotoSave(of: moment.id)"))
        // Which writes down that the Mac is to be asked before the photo goes.
        let removed = try XCTUnwrap(delete.range(
            of: "guard store.deleteVisualMoment(current, takingBackFrom: mediaSync.macs(thatMayHave: current)) else {"
        ))
        let takenBack = try XCTUnwrap(delete.range(of: "mediaSync.deleteRemote(moment: current)"))
        XCTAssertLessThan(removed.lowerBound, takenBack.lowerBound)

        // A new photo goes after its wait, read or not, and not before its pill is gone.
        XCTAssertTrue(service.contains("static let uploadDelayAfterCapture: TimeInterval = YapCaptureUndo.uploadDelay"))
        XCTAssertEqual(
            service.components(separatedBy: "mediaSync.uploadPendingSoon(after: Self.uploadDelayAfterCapture, reason: .afterCapture)").count - 1,
            2
        )
        XCTAssertFalse(service.contains("uploadPendingSoon(reason: .afterCapture)"))

        let sync = code(try source("Yap/Services/YapVisualMediaSync.swift"))
        let remote = block(in: sync, from: "func deleteRemote(moment: YapVisualMoment) {")
        let mayHave = block(in: sync, from: "func macs(thatMayHave moment: YapVisualMoment) -> Set<UUID> {")
        XCTAssertTrue(mayHave.contains("YapVisualMediaRemoval.macMayHave(moment, wasSent: !macs.isEmpty)"))
        // Written down whatever the lock and the switch say, and on its way or not:
        // neither is asked before the deletion is on disk, and nothing returns early on
        // them.
        for text in [remote, mayHave] {
            XCTAssertFalse(text.contains("isAllowed"))
        }
        for policy in ["isPrivacyLockEnabled()", "isMediaSyncEnabled()"] {
            XCTAssertFalse(mayHave.contains(policy))
            XCTAssertFalse(delete.contains(policy))
        }
        XCTAssertEqual(remote.components(separatedBy: "return").count - 1, 1, "only when nothing waits")
        XCTAssertTrue(remote.contains("guard !queue.ids(forMoment: moment.id).isEmpty else { return }"))
        XCTAssertTrue(remote.contains("takeBackPending()"))

        // The upload of a photo deleted on its way: the version that went joins what
        // waits, before the pass looks at the pairing, the lock or what the Mac said.
        let pass = block(in: sync, from: "private func uploadPending() async {")
        let uploaded = try XCTUnwrap(pass.range(of: "inFlight = nil"))
        let afterwards = try XCTUnwrap(pass.range(of: "$0.uploadEnded(for: moment, macID: mac.macID)"))
        let stale = try XCTUnwrap(pass.range(of: "guard planner.isCurrent(pairing) else {"))
        XCTAssertLessThan(uploaded.lowerBound, afterwards.lowerBound)
        XCTAssertLessThan(afterwards.lowerBound, stale.lowerBound)

        // To the Primary Sync Mac under its own token, as a photo is sent. The lock, the
        // switch and the upload under way are read again for every request, and an id
        // leaves the queue only inside `takeBackNext`, on the Mac's answer.
        let drain = block(in: sync, from: "private func takeBackWhatIsWaiting() async {")
        XCTAssertTrue(drain.contains("primaryMacAccess("))
        XCTAssertTrue(drain.contains("planner.isCurrent(pairing)"))
        let loop = block(in: drain, from: "while !Task.isCancelled, planner.isCurrent(pairing) {")
        XCTAssertTrue(loop.contains("client.takeBackNext("))
        XCTAssertTrue(loop.contains("privacyLockEnabled: isPrivacyLockEnabled()"))
        XCTAssertTrue(loop.contains("mediaSyncEnabled: isMediaSyncEnabled()"))
        XCTAssertTrue(loop.contains("inFlightMomentID: inFlightUploadMomentID"))
        XCTAssertFalse(sync.contains("queue.settle("))
        XCTAssertFalse(sync.contains("removedWhileInFlight"))
        XCTAssertFalse(sync.contains("tokens.loadToken"))

        // Everything that lets a photo go lets a deleted one be taken back: a sync that
        // went through, the lock coming off, the switch going back on, Yap starting.
        let soon = block(in: sync, from: "func uploadPendingSoon(after delay: TimeInterval = 4, reason: Reason) {")
        let drained = try XCTUnwrap(soon.range(of: "takeBackPending()"))
        let admitted = try XCTUnwrap(soon.range(of: "planner.admit("))
        XCTAssertLessThan(drained.lowerBound, admitted.lowerBound)
        let attach = block(in: service, from: "func attach(to app: YapAppModel) {")
        XCTAssertTrue(attach.contains(".map(\\.syncVisualMediaToMac)"))
        XCTAssertEqual(attach.components(separatedBy: "mediaSync.takeBackPending()").count - 1, 2)
        // Privacy Lock calls a removal back like an upload, and loses none of them.
        let paused = block(in: sync, from: "func pauseForPrivacyLock() {")
        XCTAssertTrue(paused.contains("removalPass?.cancel()"))
        XCTAssertFalse(paused.contains("updatePendingMediaRemovals"))
    }

    // MARK: - A Mac's Session That Counts

    private func session(
        _ mode: YapRemoteMacSessionMode, on mac: UUID, named name: String = "Studio", stale: Bool = false
    ) -> YapRemoteMacSession {
        YapRemoteMacSession(
            macID: mac,
            macName: name,
            status: YapRemoteMacStatus(macName: name, mode: mode, startedAt: mode.isActive ? 1_000 : nil),
            isStale: stale
        )
    }

    func testTheMacCountsOnlyWhenAPhotoTakenNowReachesWhatItIsRecording() {
        let primary = UUID()
        let meeting = session(.meeting, on: primary)

        // Recording, heard from just now, the primary, unlocked, photos synced.
        XCTAssertEqual(
            YapCaptureDestination.effectiveRemoteSession(
                meeting, primaryMacID: primary, privacyLockEnabled: false, mediaSyncEnabled: true
            ),
            meeting
        )
        let ambient = session(.ambient, on: primary)
        XCTAssertEqual(
            YapCaptureDestination.effectiveRemoteSession(
                ambient, primaryMacID: primary, privacyLockEnabled: false, mediaSyncEnabled: true
            ),
            ambient
        )

        // Each of these alone takes the Mac out.
        func effective(
            _ session: YapRemoteMacSession?, primary id: UUID? = primary, locked: Bool = false, synced: Bool = true
        ) -> YapRemoteMacSession? {
            YapCaptureDestination.effectiveRemoteSession(
                session, primaryMacID: id, privacyLockEnabled: locked, mediaSyncEnabled: synced
            )
        }
        XCTAssertNil(effective(nil), "no session")
        XCTAssertNil(effective(session(.idle, on: primary)), "idle")
        XCTAssertNil(effective(session(.meeting, on: primary, stale: true)), "stale after a failed poll")
        XCTAssertNil(effective(session(.ambient, on: primary, stale: true)), "stale Ambient")
        XCTAssertNil(effective(meeting, locked: true), "Privacy Lock")
        XCTAssertNil(effective(meeting, synced: false), "photo sync off")
        XCTAssertNil(effective(meeting, primary: UUID()), "a Mac that is not the primary")
        XCTAssertNil(effective(meeting, primary: nil), "no primary Mac")
        XCTAssertNil(effective(session(.meeting, on: primary, stale: true), locked: true, synced: false))
    }

    func testAMacThatDoesNotCountLeavesThePillTheLabelAndTheModeAsIfItWereNotThere() {
        let primary = UUID()
        let meeting = session(.meeting, on: primary)
        struct Case {
            var name: String
            var session: YapRemoteMacSession
            var primary: UUID?
            var locked = false
            var synced = true
        }
        let dropped: [Case] = [
            Case(name: "stale", session: session(.meeting, on: primary, stale: true), primary: primary),
            Case(name: "locked", session: meeting, primary: primary, locked: true),
            Case(name: "sync off", session: meeting, primary: primary, synced: false),
            Case(name: "not primary", session: meeting, primary: UUID()),
        ]
        for item in dropped {
            let remote = YapCaptureDestination.effectiveRemoteSession(
                item.session, primaryMacID: item.primary,
                privacyLockEnabled: item.locked, mediaSyncEnabled: item.synced
            )
            // Nothing recording here: no pill, no line under "Saved", and a moment, not a
            // whiteboard.
            let idle = YapCaptureDestination(localMeetingTitle: nil, isLocalAmbient: false, remoteSession: remote)
            XCTAssertNil(idle.statusTitle, item.name)
            XCTAssertNil(idle.statusAccessibilityLabel, item.name)
            XCTAssertNil(idle.label(for: .ambientPhoto), item.name)
            XCTAssertFalse(idle.isMeetingUnderWay, item.name)
            XCTAssertNil(idle.remoteMacMode, item.name)

            // Ambient here: what this iPhone does, and nothing about the Mac.
            let listening = YapCaptureDestination(localMeetingTitle: nil, isLocalAmbient: true, remoteSession: remote)
            XCTAssertEqual(listening.label(for: .ambientPhoto), "Ambient", item.name)
            XCTAssertNil(listening.statusTitle, item.name)
            XCTAssertFalse(listening.isMeetingUnderWay, item.name)

            // A meeting here is still a meeting, by its own title alone.
            let here = YapCaptureDestination(localMeetingTitle: "Standup", isLocalAmbient: true, remoteSession: remote)
            XCTAssertEqual(here.statusTitle, "Standup", item.name)
            XCTAssertEqual(here.statusAccessibilityLabel, "Recording Standup", item.name)
            XCTAssertEqual(here.label(for: .whiteboard), "Meeting & Ambient", item.name)
            XCTAssertTrue(here.isMeetingUnderWay, item.name)
        }

        // The same session when it counts: named everywhere, and the camera opens on
        // Whiteboard.
        let remote = YapCaptureDestination.effectiveRemoteSession(
            meeting, primaryMacID: primary, privacyLockEnabled: false, mediaSyncEnabled: true
        )
        let live = YapCaptureDestination(localMeetingTitle: nil, isLocalAmbient: true, remoteSession: remote)
        XCTAssertEqual(live.statusTitle, "Mac Meeting")
        XCTAssertEqual(live.statusAccessibilityLabel, "Meeting on Studio")
        XCTAssertEqual(live.label(for: .whiteboard), "Ambient & Mac Meeting")
        XCTAssertTrue(live.isMeetingUnderWay)
    }

    // MARK: - A Deletion Waits Until the Mac Has Said the Photo Is Gone

    private func makeStore() -> (YapSharedStore, () -> Void) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("YapCameraLensAndSyncTests-\(UUID().uuidString)", isDirectory: true)
        let suiteName = "com.yap.tests.removal.\(UUID().uuidString)"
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

    private let studio = YapSyncEndpoint(host: "studio.local", port: 48_391)

    private func access(_ mac: UUID) -> YapPrimaryMacAccess {
        YapPrimaryMacAccess(macID: mac, token: "tok", candidates: [studio])
    }

    /// The ids the Mac was asked to drop, in order.
    private func deleted(_ transport: ScriptedTransport) -> [String] {
        transport.calls.map { call in
            XCTAssertEqual(call.request.method, "DELETE")
            return String(call.request.path.dropFirst("/v1/media/".count))
        }
    }

    func testAPhotoUndoneWhileItIsOnItsWayUnderPrivacyLockIsTakenBackOnceTheLockIsOff() async {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        let mac = UUID()
        let transport = ScriptedTransport { _ in YapHTTPResponse(status: 204) }
        let client = YapVisualMediaClient(transport: transport)

        // The upload starts. Privacy Lock comes on while it runs, and then Undo.
        let sent = YapVisualMoment(kind: .whiteboard)
        store.updatePendingMediaRemovals { $0.record(sent, macID: mac) }
        XCTAssertEqual(store.loadPendingMediaRemovals().ids(forMoment: sent.id), [sent.id])

        // Locked and still on its way: nothing is asked, and nothing is forgotten.
        let early = await client.takeBackNext(
            from: store, mac: access(mac), privacyLockEnabled: true, mediaSyncEnabled: true,
            inFlightMomentID: sent.id
        )
        XCTAssertNil(early)

        // The upload ends, and the Mac saved it. Still locked.
        XCTAssertTrue(store.updatePendingMediaRemovals { $0.uploadEnded(for: sent, macID: mac) })
        let locked = await client.takeBackNext(
            from: store, mac: access(mac), privacyLockEnabled: true, mediaSyncEnabled: true,
            inFlightMomentID: nil
        )
        XCTAssertNil(locked)
        XCTAssertTrue(transport.calls.isEmpty)
        XCTAssertEqual(store.loadPendingMediaRemovals().entries.count, 1)

        // The lock comes off: the Mac is asked, and only its answer clears the photo.
        let attempt = await client.takeBackNext(
            from: store, mac: access(mac), privacyLockEnabled: false, mediaSyncEnabled: true,
            inFlightMomentID: nil
        )
        XCTAssertEqual(attempt?.outcome, .removed)
        XCTAssertEqual(attempt?.id, sent.id)
        XCTAssertEqual(attempt?.idsLeft, 0)
        XCTAssertEqual(attempt?.photosLeft, 0)
        XCTAssertEqual(deleted(transport), [YapSyncID.string(from: sent.id)])
        XCTAssertEqual(transport.calls.first?.request.headers["Authorization"], "Bearer tok")
        XCTAssertTrue(store.loadPendingMediaRemovals().isEmpty)

        // Nothing is left to ask for.
        let done = await client.takeBackNext(
            from: store, mac: access(mac), privacyLockEnabled: false, mediaSyncEnabled: true,
            inFlightMomentID: nil
        )
        XCTAssertNil(done)
        XCTAssertEqual(transport.calls.count, 1)
    }

    func testAPhotoUndoneWithPhotoSyncSwitchedOffMidUploadIsTakenBackWhenItIsBackOn() async {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        let mac = UUID()
        let transport = ScriptedTransport { _ in YapHTTPResponse(status: 200) }
        let client = YapVisualMediaClient(transport: transport)

        // The version on its way was sent under its own id: the photo was captioned once.
        var sent = YapVisualMoment(kind: .slide)
        sent.needsUploadAgain()
        XCTAssertNotEqual(sent.uploadId, sent.id)
        // Captioned again while that version is out, the switch goes off, then Undo: the
        // record that is deleted names another version than the one the Mac is saving.
        var removed = sent
        removed.needsUploadAgain()
        store.updatePendingMediaRemovals { $0.record(removed, macID: mac) }

        let off = await client.takeBackNext(
            from: store, mac: access(mac), privacyLockEnabled: false, mediaSyncEnabled: false,
            inFlightMomentID: sent.id
        )
        XCTAssertNil(off)

        // The upload ends: the version that went is taken back too, with nothing asked of
        // the switch to write that down.
        XCTAssertTrue(store.updatePendingMediaRemovals { $0.uploadEnded(for: sent, macID: mac) })
        XCTAssertEqual(
            store.loadPendingMediaRemovals().ids(forMoment: sent.id),
            [removed.uploadId, removed.id, sent.uploadId]
        )
        let stillOff = await client.takeBackNext(
            from: store, mac: access(mac), privacyLockEnabled: false, mediaSyncEnabled: false,
            inFlightMomentID: nil
        )
        XCTAssertNil(stillOff)
        XCTAssertTrue(transport.calls.isEmpty)

        // Switched back on, after Yap was closed and opened again: the queue is on disk.
        let reopened = YapSharedStore(customContainerURL: store.containerURL, enableDarwinNotifications: false)
        var left = 3
        while let attempt = await client.takeBackNext(
            from: reopened, mac: access(mac), privacyLockEnabled: false, mediaSyncEnabled: true,
            inFlightMomentID: nil
        ) {
            left -= 1
            XCTAssertEqual(attempt.outcome, .removed)
            XCTAssertEqual(attempt.idsLeft, left)
        }
        XCTAssertEqual(left, 0)
        XCTAssertEqual(
            deleted(transport),
            [removed.uploadId, removed.id, sent.uploadId].map(YapSyncID.string(from:))
        )
        XCTAssertTrue(reopened.loadPendingMediaRemovals().isEmpty)
        XCTAssertTrue(store.loadPendingMediaRemovals().isEmpty)
    }

    func testOnlyTheMacSayingAPhotoIsGoneTakesItOffTheListOfWhatWaits() async {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        let mac = UUID()
        var synced = YapVisualMoment(kind: .whiteboard)
        synced.syncedToMacAt = Date()
        store.updatePendingMediaRemovals { $0.record(synced, macID: mac) }

        func ask(_ transport: ScriptedTransport, cancelled: Bool = false) async -> YapMediaRemovalAttempt? {
            await YapVisualMediaClient(transport: transport).takeBackNext(
                from: store, mac: access(mac), privacyLockEnabled: false, mediaSyncEnabled: true,
                inFlightMomentID: nil, isCancelled: { cancelled }
            )
        }

        // Out of reach: kept, and the pass stops.
        let dead = await ask(ScriptedTransport { _ in throw YapPeerSyncError.timedOut })
        XCTAssertEqual(dead?.outcome, .unreachable)
        XCTAssertEqual(dead?.step, .stop)
        XCTAssertEqual(dead?.idsLeft, 1)

        // Refused, by a Mac that cannot take photos back, a token it no longer takes, or
        // one that is busy: kept.
        for status in [405, 401, 403, 500, 503] {
            let refused = await ask(ScriptedTransport { _ in YapHTTPResponse(status: status) })
            XCTAssertEqual(refused?.outcome, .refused(status: status))
            XCTAssertEqual(refused?.step, .stop)
            XCTAssertEqual(refused?.photosLeft, 1, "\(status)")
        }
        XCTAssertEqual(store.loadPendingMediaRemovals().ids(forMoment: synced.id), [synced.id])

        // Called off while it was out (Privacy Lock came on): not counted as a refusal.
        let calledOff = await ask(ScriptedTransport { _ in YapHTTPResponse(status: 500) }, cancelled: true)
        XCTAssertEqual(calledOff?.outcome, .unreachable)
        XCTAssertEqual(calledOff?.photosLeft, 1)
        // An answer that says it is gone is true, called off or not.
        let gone = await ask(ScriptedTransport { _ in YapHTTPResponse(status: 404) }, cancelled: true)
        XCTAssertEqual(gone?.outcome, .notFound)
        XCTAssertEqual(gone?.step, .carryOn)
        XCTAssertEqual(gone?.photosLeft, 0)
        XCTAssertTrue(store.loadPendingMediaRemovals().isEmpty)
    }

    func testWhatWaitsIsKeptByMacOldestFirstAndNeverAskedOfAnotherMac() {
        let studioMac = UUID()
        let laptop = UUID()
        var queue = YapVisualMediaRemovalQueue()
        let first = YapVisualMoment(kind: .whiteboard)
        let second = YapVisualMoment(kind: .ambientPhoto)
        let elsewhere = YapVisualMoment(kind: .slide)
        queue.record(first, macID: studioMac)
        queue.record(elsewhere, macID: laptop)
        queue.record(second, macID: studioMac)
        // Said twice, kept once.
        queue.record(first, macID: studioMac)
        XCTAssertEqual(queue.entries.count, 3)
        XCTAssertEqual(
            queue.entries.map(\.kind),
            [YapVisualMomentKind.whiteboard, .slide, .ambientPhoto].map(\.rawValue)
        )

        func next(primary: UUID?, locked: Bool = false, synced: Bool = true, inFlight: UUID? = nil) -> UUID? {
            queue.next(
                primaryMacID: primary, privacyLockEnabled: locked, mediaSyncEnabled: synced,
                inFlightMomentID: inFlight
            )?.momentID
        }
        XCTAssertEqual(next(primary: studioMac), first.id)
        XCTAssertEqual(next(primary: laptop), elsewhere.id)
        XCTAssertNil(next(primary: UUID()))
        XCTAssertNil(next(primary: nil))
        XCTAssertNil(next(primary: studioMac, locked: true))
        XCTAssertNil(next(primary: studioMac, synced: false))
        // The one still on its way is passed over, not waited for.
        XCTAssertEqual(next(primary: studioMac, inFlight: first.id), second.id)
        XCTAssertNil(next(primary: laptop, inFlight: elsewhere.id))

        // An upload that ends for a photo that is not waiting changes nothing.
        XCTAssertFalse(queue.uploadEnded(for: YapVisualMoment(kind: .slide), macID: studioMac))
        XCTAssertFalse(queue.uploadEnded(for: first, macID: laptop))
        XCTAssertEqual(queue.entries.count, 3)

        // A Mac that refuses one photo does not keep the next from being asked for.
        XCTAssertEqual(queue.settle(.refused(status: 405), id: first.id, momentID: first.id, macID: studioMac), .stop)
        XCTAssertEqual(next(primary: studioMac), second.id)
        XCTAssertEqual(queue.ids(forMoment: first.id), [first.id])
        // Out of reach leaves the order as it is.
        XCTAssertEqual(queue.settle(.unreachable, id: second.id, momentID: second.id, macID: studioMac), .stop)
        XCTAssertEqual(next(primary: studioMac), second.id)
        XCTAssertEqual(queue.settle(.removed, id: second.id, momentID: second.id, macID: studioMac), .carryOn)
        XCTAssertEqual(next(primary: studioMac), first.id)

        // The laptop is unpaired: it cannot answer, and what waited for it goes.
        XCTAssertEqual(queue.prune(pairedMacIDs: [studioMac]), 1)
        XCTAssertEqual(queue.entries.map(\.momentID), [first.id])
        XCTAssertEqual(queue.prune(pairedMacIDs: [studioMac]), 0)

        // Longer after each refusal in a row, and never past an hour.
        XCTAssertEqual(YapVisualMediaRemovalQueue.refusalDelay(after: 1), 60)
        XCTAssertEqual(YapVisualMediaRemovalQueue.refusalDelay(after: 2), 300)
        XCTAssertEqual(YapVisualMediaRemovalQueue.refusalDelay(after: 99), 3600)

        // No more than fit: the one waiting longest goes.
        var full = YapVisualMediaRemovalQueue()
        let all = (0...YapVisualMediaRemovalQueue.limit).map { _ in YapVisualMoment(kind: .ambientPhoto) }
        all.forEach { full.record($0, macID: studioMac) }
        XCTAssertEqual(full.entries.count, YapVisualMediaRemovalQueue.limit)
        XCTAssertEqual(full.entries.first?.momentID, all[1].id)
        XCTAssertEqual(full.entries.last?.momentID, all.last?.id)
    }

    func testAPhotoSnappedInAMeetingShowsOnItsLivePage() throws {
        let live = code(try source("Yap/Views/LiveMeetingView.swift"))
        let strip = block(in: live, from: "private func photoStrip(for meeting: YapMeetingSession) -> some View {")
        // Its own photos, and none of them under Privacy Lock.
        XCTAssertTrue(strip.contains("isPrivacyLocked ? [] : visual.moments.filter { $0.meetingId == meeting.id }"))
        XCTAssertTrue(strip.contains("if !photos.isEmpty {"))
        XCTAssertTrue(strip.contains("YapDeckLegend(\"Attachments\""))
        XCTAssertTrue(strip.contains("YapDeckLegend(\"\\(photos.count)\""))
        XCTAssertTrue(strip.contains("viewingPhoto = moment"))
        XCTAssertTrue(strip.contains("YapLiveMeetingVisualTile("))
        XCTAssertTrue(live.contains(".yapMediaViewer($viewingPhoto.viewerRequest(\"live\") { moment in"))
        // Under what the tabs show, and over the transport.
        let workspace = block(in: live, from: "private func workspace(_ meeting: YapMeetingSession) -> some View {")
        let tabs = try XCTUnwrap(workspace.range(of: ".accessibilityIdentifier(\"live_meeting_tabs\")"))
        let photos = try XCTUnwrap(workspace.range(of: "photoStrip(for: meeting)"))
        let content = try XCTUnwrap(workspace.range(of: "switch tab {"))
        let transport = try XCTUnwrap(workspace.range(of: "transport(marks: marks"))
        XCTAssertLessThan(tabs.lowerBound, content.lowerBound)
        XCTAssertLessThan(content.lowerBound, photos.lowerBound)
        XCTAssertLessThan(photos.lowerBound, transport.lowerBound)
    }

    func testTheLockedCameraHasTheSameLensesAndUndoAndStillReachesNothing() throws {
        let locked = code(try source("YapLockedCameraCapture/YapLockedCameraCaptureExtension.swift"))

        // The same back cameras and the same planner, opening on 1×.
        XCTAssertTrue(locked.contains(
            ".builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera, .builtInWideAngleCamera"
        ))
        XCTAssertTrue(locked.contains("YapCameraZoomSetup("))
        let configure = block(in: locked, from: "private func configure() -> Bool {")
        let connected = try XCTUnwrap(configure.range(of: "connect(device)"))
        let zoomed = try XCTUnwrap(configure.range(of: "setZoom(zoom, on: device)"))
        XCTAssertLessThan(connected.lowerBound, zoomed.lowerBound)
        XCTAssertTrue(configure.contains("let zoom = CGFloat(setup.defaultRawFactor)"))
        XCTAssertTrue(locked.contains("device.ramp(toVideoZoomFactor: clamped, withRate: 12)"))
        XCTAssertTrue(locked.contains("UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:)))"))
        // The housings have the lenses, as in Yap's own camera.
        XCTAssertTrue(locked.contains("selectLens: { camera.selectLens($0) }"))
        XCTAssertTrue(locked.contains("lenses: camera.isBackCamera ? camera.zoomSetup.options : []"))

        // Photos only here too.
        XCTAssertTrue(locked.contains("session.automaticallyConfiguresApplicationAudioSession = false"))
        XCTAssertFalse(locked.contains(".audio"))
        XCTAssertEqual(locked.components(separatedBy: "session.addInput(").count - 1, 1)

        // Undo removes the one file that was just written, and the count goes back down.
        let undo = block(in: locked, from: "func undoLastSave() -> Bool {")
        XCTAssertTrue(undo.contains("savedCount = max(0, savedCount - 1)"))
        XCTAssertTrue(undo.contains("contentURL.appendingPathComponent(saved.fileName)"))
        XCTAssertTrue(undo.contains("try? FileManager.default.removeItem(at: url)"))
        XCTAssertTrue(locked.contains(".accessibilityIdentifier(\"locked_camera_undo_button\")"))
        XCTAssertTrue(locked.contains("YapCaptureUndo.savedDuration("))

        // It still reaches neither the shared container nor the network, and imports
        // nothing new.
        for banned in [
            "YapSharedStore", "group.com.yap", "UserDefaults", "URLSession", "NWConnection",
            "YapVisualMediaClient", "import Vision", "import Photos", "import Network", "import ImageIO"
        ] {
            XCTAssertFalse(locked.contains(banned), banned)
        }
        let imports = locked.components(separatedBy: .newlines).filter { $0.hasPrefix("import ") }
        XCTAssertEqual(imports, [
            "import AVFoundation", "import AVKit", "import ExtensionKit", "import LockedCameraCapture",
            "import SwiftUI", "import UIKit", "import YapCore"
        ])
        let entitlements = try XCTUnwrap(
            try PropertyListSerialization.propertyList(
                from: Data(contentsOf: ios.appendingPathComponent("YapLockedCameraCapture/YapLockedCameraCapture.entitlements")),
                format: nil
            ) as? [String: Any]
        )
        XCTAssertTrue(entitlements.isEmpty, "the locked camera has no entitlements at all")

        // What the cameras decide with is plain Foundation, fit for any extension.
        for file in ["YapCameraLensPlanner.swift", "YapCaptureDestination.swift"] {
            let core = code(try source("YapCore/Sources/YapCore/\(file)"))
            let coreImports = core.components(separatedBy: .newlines).filter { $0.hasPrefix("import ") }
            XCTAssertEqual(coreImports, ["import Foundation"], file)
        }
    }
}
