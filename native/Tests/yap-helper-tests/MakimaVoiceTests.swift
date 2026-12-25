import FluidAudio
import Foundation
import XCTest
@testable import yap_helper

final class MakimaVoiceTests: XCTestCase {
    func testOffAndMissingAssets() {
        XCTAssertNil(MakimaVoice(environment: [:]))
        XCTAssertNil(MakimaVoice(environment: ["YAP_MAKIMA_VOICE": "1", "YAP_MAKIMA_ROOT": "/missing",
                                              "YAP_MAKIMA_PYTHON": "/missing", "YAP_MAKIMA_ANCHORS": "/missing"]))
    }

    func testRejectInvalidPCM() {
        for data in [Data(), Data([1]), Data(count: 96004), [Float.nan].withUnsafeBytes { Data($0) },
                     [Float(1.2)].withUnsafeBytes { Data($0) }] {
            XCTAssertThrowsError(try MakimaVoice.decode(data))
        }
    }

    func testStartupPreservesSamplesAndRejectsSlowStreamBeforePlayback() throws {
        var startup = MakimaVoice.Startup()
        let chunk = [Float](repeating: 0.1, count: 15360)
        XCTAssertNil(try startup.push([0.3], at: 1, rate: 1))
        XCTAssertNil(try startup.push(chunk, at: 1.1, rate: 1))
        XCTAssertEqual(try startup.push(chunk, at: 1.3, rate: 1), [0.3] + chunk + chunk)
        XCTAssertEqual(try startup.push(chunk, at: 1.4, rate: 1), chunk)
        XCTAssertNil(startup.finish())
        var slow = MakimaVoice.Startup()
        for i in 0..<4 { XCTAssertNil(try slow.push(chunk, at: Double(i), rate: 1)) }
        XCTAssertThrowsError(try slow.push(chunk, at: 4, rate: 1))
        var short = MakimaVoice.Startup()
        XCTAssertNil(try short.push([0.2], at: 1, rate: 1))
        XCTAssertEqual(short.finish(), [0.2])
    }

    private func fixture(_ script: String) throws -> MakimaVoice {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let dir = root.appendingPathComponent("lab/lyla")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock {
            MakimaVoice.releaseIdleWorker()
            try FileManager.default.removeItem(at: root)
        }
        let bridge = dir.appendingPathComponent("native_bridge.py")
        try script.write(to: bridge, atomically: true, encoding: .utf8)
        return try XCTUnwrap(MakimaVoice(environment: [
            "YAP_MAKIMA_VOICE": "1", "YAP_MAKIMA_ROOT": root.path, "YAP_MAKIMA_PYTHON": "/usr/bin/python3",
            "YAP_MAKIMA_ANCHORS": bridge.path]))
    }

    private func streamFixture(_ ending: String) throws -> MakimaVoice {
        try fixture("""
        import sys, struct, time
        size, = struct.unpack("<I", sys.stdin.buffer.read(4))
        text = sys.stdin.buffer.read(size)
        out = sys.stdout.buffer
        for i in range(4):
            out.write(struct.pack("<I", 61440) + struct.pack("<f", i * 0.125) * 15360)
            out.flush()
            assert sys.stdin.buffer.read(1) == bytes([1])
        \(ending)
        """)
    }

    func testPlaybackPolicyBeforeAndAfterFirstBuffer() async throws {
        for (ending, expected) in [("out.write(struct.pack('<I', 0))", MakimaVoice.Playback.complete),
                                  ("out.write(struct.pack('<I', 1000000))", .interrupted),
                                  ("out.write(b'x')", .interrupted)] {
            let voice = try streamFixture(ending)
            var buffers = [[Float]](), flags = [Bool]()
            let outcome = await voice.play("fixture", rate: { 1 }, clock: { 0 }) { pcm, first in
                buffers.append(pcm)
                flags.append(first)
            }
            XCTAssertEqual(outcome, expected)
            XCTAssertEqual(flags, [true, false])
            XCTAssertEqual(buffers.flatMap { $0 }, (0...3).flatMap {
                [Float](repeating: Float($0) * 0.125, count: 15360)
            })
        }
        for error in ["0", "1", "96004"] {
            let voice = try fixture("import struct, sys; sys.stdout.buffer.write(struct.pack('<I', \(error)))")
            let outcome = await voice.play("fixture", rate: { 1 }) { _, _ in XCTFail("unexpected PCM") }
            XCTAssertEqual(outcome, .fallback)
        }
    }

    func testSlowStartupDeclinesOnlyThisUtteranceAndReusesWarmWorker() async throws {
        let voice = try fixture("""
        import sys, struct
        source, out = sys.stdin.buffer, sys.stdout.buffer
        for request in (b"first", b"second"):
            size, = struct.unpack("<I", source.read(4))
            assert source.read(size) == request
            if request == b"first":
                for i in range(5):
                    out.write(struct.pack("<I", 61440) + bytes(61440))
                    out.flush()
                    assert source.read(1) == bytes([0 if i == 4 else 1])
            else:
                out.write(struct.pack("<If", 4, 0.75))
                out.flush()
                assert source.read(1) == bytes([1])
            out.write(struct.pack("<I", 0))
            out.flush()
        """)
        var tick = 0.0
        let first = await voice.play("first", rate: { 1 }, clock: { tick += 1; return tick }) { _, _ in
            XCTFail("slow audio was scheduled")
        }
        XCTAssertEqual(first, .fallback)
        var samples = [Float]()
        let second = await voice.play("second", rate: { 1 }) { pcm, _ in samples += pcm }
        XCTAssertEqual(second, .complete)
        XCTAssertEqual(samples, [0.75])
    }

    func testDeclinedWorkerCannotLeakTrailingFramesIntoNextRequest() async throws {
        let voice = try fixture("""
        import sys, struct
        source, out = sys.stdin.buffer, sys.stdout.buffer
        size, = struct.unpack("<I", source.read(4))
        if source.read(size) == b"first":
            out.write(struct.pack("<If", 4, 0.5))
            out.flush()
            assert source.read(1) == bytes([0])
            # A broken worker sends more audio after the decline.
            out.write(struct.pack("<IfI", 4, -0.5, 0))
            out.flush()
            source.read(1)
        else:
            out.write(struct.pack("<If", 4, 0.25))
            out.flush()
            assert source.read(1) == bytes([1])
            out.write(bytes(4))
            out.flush()
        """)
        do {
            try await voice.synthesize("first") { _ in throw MakimaVoice.Failure.slowStartup }
            XCTFail("late PCM was accepted")
        } catch MakimaVoice.Failure.invalidStream {}
        var samples = [Float]()
        try await voice.synthesize("retry") { samples += $0 }
        XCTAssertEqual(samples, [0.25])
    }

    func testCancellationUnblocksWorkerReadAndDoesNotTriggerFallback() async throws {
        let started = expectation(description: "audio ready")
        let voice = try streamFixture("time.sleep(5)")
        let task = Task {
            await voice.play("fixture", rate: { 1 }, clock: { 0 }) { _, first in
                if first { started.fulfill() }
            }
        }
        await fulfillment(of: [started], timeout: 2)
        task.cancel()
        let outcome = await task.value
        XCTAssertEqual(outcome, .cancelled)
    }

    @available(macOS 15.0, *)
    func testMissingLocalFallbackLeavesEmptyCacheAlone() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let manager = PocketTtsSmallManager(model: .phonon31m)
        do {
            try await Speaker.loadLocalPhonon(manager, roots: .custom(baseDirectory: base))
            XCTFail("empty cache accepted")
        } catch {
            XCTAssertFalse(FileManager.default.fileExists(atPath: base.path))
        }
    }

    @available(macOS 15.0, *)
    func testLocalFallbackRendersInMemoryWhenExplicitlyRequested() async throws {
        guard ProcessInfo.processInfo.environment["MAKIMA_TEST_LOCAL_PHONON"] == "1" else {
            throw XCTSkip("optional offline Phonon pack probe")
        }
        let manager = PocketTtsSmallManager(model: .phonon31m)
        try await Speaker.loadLocalPhonon(manager, roots: .live)
        let pcm = try await manager.synthesizeSamples(text: "The preview is ready.", voice: "en_us_Everly", seed: 42)
        XCTAssertGreaterThan(pcm.count, 12000)
        XCTAssertTrue(pcm.allSatisfy(\.isFinite))
        XCTAssertTrue(pcm.contains(where: { abs($0) > 0.01 }))
    }

    @available(macOS 15.0, *)
    func testFormattedScreenRendersThroughInstalledVoice() async throws {
        guard ProcessInfo.processInfo.environment["MAKIMA_TEST_LOCAL_PHONON"] == "1" else {
            throw XCTSkip("optional offline screen narration probe")
        }
        let manager = PocketTtsSmallManager(model: .phonon31m)
        try await Speaker.loadLocalPhonon(manager, roots: .live)
        let text = SpeechFormatter.cleanScreen("## **Update**\n• Latency fell from 122ms → 11ms.\n• [Details](https://example.com)")
        XCTAssertEqual(text, "Update. Latency fell from 122 milliseconds to 11 milliseconds. Details")
        let session = try await manager.makeSession(voice: "en_us_Everly")
        for chunk in SpeechFormatter.chunkForTTS(text) { session.enqueue(chunk) }
        session.finish()
        var samples = 0
        var audible = false
        for try await frame in session.frames {
            XCTAssertTrue(frame.samples.allSatisfy(\.isFinite))
            samples += frame.samples.count
            audible = audible || frame.samples.contains { abs($0) > 0.01 }
        }
        XCTAssertGreaterThan(samples, 12000)
        XCTAssertTrue(audible)
    }

    func testPipeAndFailureBeforeFirstAudio() async throws {
        let voice = try fixture("""
        import sys, struct
        for i in range(3):
            size, = struct.unpack("<I", sys.stdin.buffer.read(4))
            if sys.stdin.buffer.read(size) != "exact [flow] $HOME".encode():
                sys.exit(1)
            sys.stdout.buffer.write(struct.pack("<Iff", 8, 0.125 * (i+1), -0.5))
            sys.stdout.buffer.flush()
            assert sys.stdin.buffer.read(1) == bytes([1])
            sys.stdout.buffer.write(struct.pack("<I", 0))
            sys.stdout.buffer.flush()
        """)
        var samples = [Float]()
        try await voice.synthesize("exact [flow] $HOME") { samples += $0 }
        try await voice.synthesize("exact [flow] $HOME") { samples += $0 }
        XCTAssertEqual(samples, [0.125, -0.5, 0.25, -0.5])
        do {
            try await voice.synthesize("unavailable") { _ in XCTFail("unexpected PCM") }
            XCTFail("Expected failure for fallback")
        } catch is MakimaVoice.Failure {}
    }
}
