import Foundation
import XCTest
@testable import YapCore

/// Closing the camera must not make the main thread wait for the capture session.
///
/// `StandInSession` waits the way AVFoundation does: starting and stopping take a while, and a
/// preview layer that is taken out, or let go of while it is still in, waits for whatever the
/// session is doing. Measured with the real classes on the iOS 27.3 Simulator, that is up to
/// nine seconds on the thread that does it, before, during and after a start and during a stop.
final class YapCameraCloseTests: XCTestCase {
    private static let queueKey = DispatchSpecificKey<Bool>()

    private func makeQueue() -> DispatchQueue {
        let queue = DispatchQueue(label: "camera-close-tests")
        queue.setSpecific(key: Self.queueKey, value: true)
        return queue
    }

    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        func add(_ line: String) {
            lock.lock()
            lines.append(line)
            lock.unlock()
        }
        var all: [String] {
            lock.lock()
            defer { lock.unlock() }
            return lines
        }
    }

    private final class StandInSession: @unchecked Sendable {
        private let busy = NSLock()
        private let state = NSLock()
        private var running = false
        let log: Log
        let step: TimeInterval

        init(log: Log, step: TimeInterval) {
            self.log = log
            self.step = step
        }

        deinit {
            log.add(DispatchQueue.getSpecific(key: YapCameraCloseTests.queueKey) == true ? "session gone" : "session gone OFF ITS QUEUE")
        }

        private func set(_ value: Bool) {
            state.lock()
            running = value
            state.unlock()
        }

        var isRunning: Bool {
            state.lock()
            defer { state.unlock() }
            return running
        }

        func startRunning() {
            busy.lock()
            Thread.sleep(forTimeInterval: step)
            set(true)
            busy.unlock()
        }

        func stopRunning() {
            busy.lock()
            if isRunning { Thread.sleep(forTimeInterval: step) }
            set(false)
            busy.unlock()
            log.add("stopped")
        }

        /// Whether it had to wait, or would have on a real session.
        func removeLayer() -> Bool {
            let isFree = busy.try()
            if !isFree { busy.lock() }
            defer { busy.unlock() }
            return !isFree || isRunning
        }
    }

    private final class StandInLayer: @unchecked Sendable {
        private var session: StandInSession?
        let log: Log

        init(session: StandInSession) {
            self.session = session
            log = session.log
        }

        func detach() {
            guard let session else { return }
            self.session = nil
            let waited = session.removeLayer()
            log.add((waited ? "detached WAITING" : "detached") + (Thread.isMainThread ? "" : " OFF MAIN"))
        }

        deinit {
            if session != nil { log.add("let go of WHILE ATTACHED") }
            log.add(Thread.isMainThread ? "layer gone" : "layer gone OFF MAIN")
        }
    }

    /// The controller's part in it: the same calls, in the same places.
    private final class StandInController: @unchecked Sendable {
        let session: StandInSession
        let layer: StandInLayer
        let queue: DispatchQueue
        let lifecycle = YapCameraLifecycle()

        init(log: Log, queue: DispatchQueue, step: TimeInterval) {
            session = StandInSession(log: log, step: step)
            layer = StandInLayer(session: session)
            self.queue = queue
        }

        deinit {
            YapCameraSessionShutdown(session: session, preview: layer).run(
                on: queue, stop: { $0.stopRunning() }, detach: { $0.detach() }
            )
        }

        func start() {
            let ticket = lifecycle.start()
            queue.async { [weak self] in
                guard let self, self.lifecycle.isCurrent(ticket) else { return }
                if !self.session.isRunning { self.session.startRunning() }
                guard self.lifecycle.isCurrent(ticket) else {
                    self.session.stopRunning()
                    return
                }
            }
        }

        func stop() {
            lifecycle.stop()
            queue.async { [self] in session.stopRunning() }
        }
    }

    /// Runs the main run loop until `log` has `count` sessions that are gone.
    private func waitUntilGone(_ count: Int, in log: Log, timeout: TimeInterval = 60) {
        let end = Date().addingTimeInterval(timeout)
        while log.all.filter({ $0.hasPrefix("session gone") }).count < count, Date() < end {
            RunLoop.main.run(until: Date().addingTimeInterval(0.002))
        }
        XCTAssertEqual(log.all.filter { $0.hasPrefix("session gone") }.count, count)
    }

    private func assertNothingWaited(_ log: Log, file: StaticString = #filePath, line: UInt = #line) {
        let wrong = log.all.filter { line in ["WAITING", "OFF", "WHILE"].contains { line.contains($0) } }
        XCTAssertEqual(wrong, [], file: file, line: line)
    }

    // MARK: - One After the Other

    @MainActor
    func testTheSessionIsStoppedThenTheLayerTakenOutThenTheSessionLetGoOf() {
        let log = Log()
        let queue = makeQueue()
        autoreleasepool {
            let session = StandInSession(log: log, step: 0.02)
            queue.async { session.startRunning() }
            YapCameraSessionShutdown(session: session, preview: StandInLayer(session: session)).run(
                on: queue, stop: { $0.stopRunning() }, detach: { $0.detach() }
            )
        }
        XCTAssertEqual(log.all.filter { $0 != "stopped" }, [], "Nothing is done before the main thread is free")
        waitUntilGone(1, in: log)
        XCTAssertEqual(log.all, ["stopped", "detached", "layer gone", "session gone"])
    }

    // MARK: - Closing at Every Moment

    /// Closed before, during and after the start, at once and after a while, with the last
    /// reference dropped before or after the stop has run.
    @MainActor
    func testClosingNeverMakesTheMainThreadWait() {
        let step = 0.25
        for delay in [0, 0.05, 0.4] {
            for dropsLate in [false, true] {
                let log = Log()
                var held: StandInController?
                autoreleasepool {
                    let controller = StandInController(log: log, queue: makeQueue(), step: step)
                    controller.start()
                    if delay > 0 { Thread.sleep(forTimeInterval: delay) }
                    let began = ProcessInfo.processInfo.systemUptime
                    controller.stop()
                    if dropsLate { held = controller }
                    XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - began, step / 2)
                }
                if dropsLate {
                    RunLoop.main.run(until: Date().addingTimeInterval(step * 2.5))
                    let began = ProcessInfo.processInfo.systemUptime
                    autoreleasepool { held = nil }
                    XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - began, step / 2)
                }
                XCTAssertNil(held)
                waitUntilGone(1, in: log)
                assertNothingWaited(log)
            }
        }
    }

    /// Let go of without `stop()`: the session is stopped all the same.
    @MainActor
    func testAControllerThatWasNeverStoppedStopsItsSession() {
        let log = Log()
        autoreleasepool {
            let controller = StandInController(log: log, queue: makeQueue(), step: 0.01)
            controller.start()
            controller.queue.sync {}
            XCTAssertTrue(controller.session.isRunning)
        }
        waitUntilGone(1, in: log)
        XCTAssertEqual(log.all, ["stopped", "detached", "layer gone", "session gone"])
    }

    // MARK: - Stress

    /// Opened and closed as fast as it goes, some of them several times over on the same
    /// session, while the main thread keeps running.
    @MainActor
    func testOpeningAndClosingInQuickSuccession() {
        let log = Log()
        let rounds = 300
        for round in 0..<rounds {
            autoreleasepool {
                let controller = StandInController(log: log, queue: makeQueue(), step: 0.001)
                for turn in 0...(round % 3) {
                    controller.start()
                    if (round + turn) % 2 == 0 { usleep(UInt32((round * 137) % 2_500)) }
                    controller.stop()
                }
                // Now and then the last reference goes from another thread.
                if round % 5 == 0 { DispatchQueue.global().async { _ = controller.lifecycle.isWanted } }
            }
            if round % 7 == 0 { RunLoop.main.run(until: Date().addingTimeInterval(0.001)) }
        }
        waitUntilGone(rounds, in: log)
        assertNothingWaited(log)
        XCTAssertEqual(log.all.filter { $0 == "detached" }.count, rounds)
        XCTAssertEqual(log.all.filter { $0 == "layer gone" }.count, rounds)
    }

    func testTheCameraIsWantedOnlyWhileItIsOnScreen() {
        let lifecycle = YapCameraLifecycle()
        XCTAssertFalse(lifecycle.isWanted)
        _ = lifecycle.start()
        XCTAssertTrue(lifecycle.isWanted)
        lifecycle.stop()
        XCTAssertFalse(lifecycle.isWanted)
        _ = lifecycle.start()
        XCTAssertTrue(lifecycle.isWanted)
    }

    // MARK: - The App

    private var ios: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
    }

    private func code(_ path: String) throws -> String {
        try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)
            .components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }

    /// From `opening` to the line that closes it, by its indentation.
    private func block(in code: String, from opening: String) throws -> String {
        let start = try XCTUnwrap(code.range(of: opening), opening)
        let lineStart = code[..<start.lowerBound].lastIndex(of: "\n").map(code.index(after:)) ?? code.startIndex
        let indent = code[lineStart...].prefix { $0 == " " }
        let end = try XCTUnwrap(code.range(of: "\n\(indent)}", range: start.upperBound..<code.endIndex), opening)
        return String(code[start.lowerBound..<end.upperBound])
    }

    /// The preview is in the session from before it is used until after it has stopped, and no
    /// view changes that.
    func testNoViewTouchesTheSessionThroughThePreview() throws {
        let camera = try code("Yap/Views/YapCameraCaptureView.swift")
        XCTAssertEqual(camera.components(separatedBy: "AVCaptureVideoPreviewLayer(").count - 1, 1)
        XCTAssertTrue(try block(in: camera, from: "    override init() {").contains("previewLayer = AVCaptureVideoPreviewLayer(session: session)"))
        XCTAssertEqual(camera.components(separatedBy: ".session = ").count - 1, 1)
        let end = try block(in: camera, from: "    deinit {")
        XCTAssertTrue(end.contains("YapCameraSessionShutdown(session: session, preview: previewLayer).run("))
        XCTAssertTrue(end.contains("detach: { $0.session = nil }"))
        XCTAssertFalse(camera.contains("layerClass"))

        for part in ["private final class YapCameraPreviewUIView: UIView {", "private struct YapCameraPreview: UIViewRepresentable {"] {
            let view = try block(in: camera, from: part)
            for word in ["session", "stopRunning", "queue", ".sync"] {
                XCTAssertFalse(view.contains(word), "\(word) in \(part)")
            }
        }
        XCTAssertFalse(camera.contains(".sync {"))
    }

    func testClosingPublishesNothingAndLetsGoOfTheMicrophone() throws {
        let camera = try code("Yap/Views/YapCameraCaptureView.swift")
        let stop = try block(in: camera, from: "    func stop() {")
        for published in ["state =", "interruption =", "isRecovering ="] {
            XCTAssertFalse(stop.contains(published), published)
        }
        // Not lost when SwiftUI lets go of the controller first.
        XCTAssertFalse(stop.contains("weak self"))
        let stopped = try XCTUnwrap(stop.range(of: "session.stopRunning()"))
        let released = try XCTUnwrap(stop.range(of: "clips.releaseMicrophone(from: session)"))
        XCTAssertLessThan(stopped.lowerBound, released.lowerBound)
        XCTAssertTrue(stop.contains("zoomObservation?.invalidate()"))
        XCTAssertTrue(stop.contains("pressureObservation?.invalidate()"))
        XCTAssertTrue(camera.contains("lifecycle.isWanted && ("))
    }
}
