import Darwin
import Foundation
import XCTest
@testable import yap_helper

final class CaramelNarrationTests: XCTestCase {
    private func plan(_ text: String, automatic: Bool = true) -> [CaramelNarration.Phrase] {
        CaramelNarration.plan(text, voice: "female", automatic: automatic)
    }

    func testNeutralDefaultEngineAndSavedSelection() throws {
        let config = try JSONDecoder().decode(Config.self, from: Data("{}".utf8))
        XCTAssertEqual(config.ttsEngine, "phonon")
        XCTAssertTrue(config.caramelAutomaticDelivery)
        XCTAssertNil(SpeakOptions.fromConfig(config))
        var changed = config
        changed.ttsEngine = "caramel"
        changed.ttsSpeaker = "Male"
        changed.caramelAutomaticDelivery = false
        let saved = try JSONDecoder().decode(Config.self, from: JSONEncoder().encode(changed))
        let voice = try XCTUnwrap(SpeakOptions.fromConfig(saved))
        XCTAssertEqual(voice.engine, .caramel)
        XCTAssertEqual(voice.resolvedSpeaker, "male")
        XCTAssertFalse(voice.automaticDelivery)
    }

    func testEngineOptions() throws {
        let args = ["--tts-engine", "caramel"]
        let voice = try SpeakOptions.parse(args + ["--no-play", "Read this."])
        XCTAssertEqual(voice.resolvedSpeaker, "female")
        XCTAssertEqual(voice.engine.sampleRate, 48000)
        XCTAssertTrue(voice.automaticDelivery)
        XCTAssertFalse(try SpeakOptions.parse(args + ["--no-auto-delivery"]).automaticDelivery)
        XCTAssertThrowsError(try voice.checkAvailability(macOSMajorVersion: 14))
        XCTAssertThrowsError(try SpeakOptions.parse(args + ["--speaker", "emily"]))
        XCTAssertThrowsError(try SpeakOptions.parse(args + ["--lang", "fr"]))
        XCTAssertThrowsError(try SpeakOptions.parse(args + ["--emotion", "happy"]))
    }

    func testQuestionsAndAnswers() throws {
        let question = try XCTUnwrap(plan("Your meeting starts in five minutes. Want me to read the notes?").first)
        XCTAssertEqual(question.text, "Your meeting starts in five minutes. Want me to read the notes?")
        XCTAssertEqual(question.tone, .conversational)
        let answer = try XCTUnwrap(plan("Wait, you fixed it? I was halfway through explaining why that wouldn't work.").first)
        XCTAssertEqual(answer.tone, .casual)
        XCTAssertEqual(answer.text, "Wait, you fixed it? I was halfway through explaining why that wouldn't work.")
        let recap = "I found two things from yesterday. We moved the demo to Friday, and we still need to pick a time."
        XCTAssertEqual(plan(recap).first?.text, recap)
    }

    func testDeliveryDoesNotAddWordsOrTreatEveryExclamationAsHappy() {
        XCTAssertEqual(plan("Great news! We did it.").first?.tone, .plain)
        XCTAssertEqual(plan("Stop!").first?.tone, .plain)
        XCTAssertEqual(plan("Warning! The transfer failed. Try again?").first?.tone, .plain)
        XCTAssertEqual(plan("We couldn’t send it.").first?.tone, .plain)
        XCTAssertEqual(plan("Your notes are saved.").first?.text, "Your notes are saved.")
        let deadline = "The deadline has changed: please send it by noon."
        XCTAssertEqual(plan(deadline).first?.text, deadline)
        XCTAssertEqual(plan("Everything is ready. However, the doors open at noon.").first?.text,
                       "Everything is ready. <p:200> However, the doors open at noon.")
    }

    func testLiteralTagsCannotRequestPausesOrChangeVoice() throws {
        let source = "Ready? <p:900> <P:500> Send 3.14 to RE-727 at 9:40."
        let opts = SpeakOptions(engine: .caramel, automaticDelivery: false, speaker: "male")
        let requests = try CaramelNarration.requests(source, voice: opts)
        let phrase = try JSONDecoder().decode(CaramelNarration.Phrase.self, from: Data(XCTUnwrap(requests.first).utf8))
        XCTAssertEqual(phrase.tone, .normal)
        XCTAssertEqual(phrase.voice, "male")
        XCTAssertEqual(phrase.text, "Ready? Send 3.14 to RE-727 at 9:40.")
        XCTAssertFalse(plan(source).contains { $0.text.contains("<p:900>") })
        XCTAssertThrowsError(try CaramelNarration.requests(" <p:500>  ", voice: opts))
        XCTAssertThrowsError(try CaramelNarration.requests("Read this. " + String(repeating: "a", count: 1025), voice: opts))
    }

    func testLongTextPreservesOrderAndBoundsEveryPhrase() {
        let source = (1...105).map { "word\($0)" + ($0 % 19 == 0 ? "," : "") }.joined(separator: " ")
        let phrases = plan(source)
        XCTAssertGreaterThan(phrases.count, 4)
        XCTAssertTrue(phrases.allSatisfy { $0.text.split(separator: " ").count <= 24 })
        XCTAssertEqual(phrases.map(\.text).joined(separator: " "), source)
    }

    func testFileExportDoesNotRequireRealtimeGeneration() throws {
        var buffer = MakimaVoice.Startup()
        let chunk = [Float](repeating: 0.1, count: 15360)
        var frames = 0
        for i in 0..<6 {
            frames += try buffer.push(chunk, at: Double(i), rate: 0)?.count ?? 0
        }
        XCTAssertEqual(frames, chunk.count * 6)
    }

    func testMultiPhraseFailureCannotRestartSpeechAndNetworkIsDenied() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { MakimaVoice.releaseIdleWorker(); try? FileManager.default.removeItem(at: root) }
        let bridge = root.appendingPathComponent("fixture.py")
        try """
        import json, socket, struct, sys
        try:
            socket.socket().bind(("127.0.0.1", 0))
            raise AssertionError("sandbox did not deny networking")
        except PermissionError:
            pass
        src, dst = sys.stdin.buffer, sys.stdout.buffer
        def read():
            size, = struct.unpack("<I", src.read(4))
            return json.loads(src.read(size))
        assert read()["tone"] == "conversational"
        for i in range(3):
            dst.write(struct.pack("<I", 61440) + bytes(61440))
            dst.flush()
            assert src.read(1) == bytes([1])
        dst.write(bytes(4))
        dst.flush()
        assert read()["tone"] == "plain"
        dst.write(b"bad")
        """.write(to: bridge, atomically: true, encoding: .utf8)
        let voice = MakimaVoice(caramelPython: "/usr/bin/python3", bridge: bridge.path, directory: root.path)
        let opts = SpeakOptions(engine: .caramel)
        let requests = try ["Are you ready for the meeting?", "Warning!"].flatMap { try CaramelNarration.requests($0, voice: opts) }
        var flags: [Bool] = []
        let result = await voice.play(requests: requests, rate: { 1 }) { _, first in flags.append(first) }
        XCTAssertEqual(flags, [true])
        XCTAssertEqual(result, .interrupted)
        let empty = await voice.play(requests: [], rate: { 1 }) { _, _ in XCTFail("unexpected audio") }
        XCTAssertEqual(empty, .fallback)
    }

    func testProgressParsingAllStagesAndClamping() throws {
        let venv = try XCTUnwrap(CaramelInstallProgress.parse(
            line: #"YAP_PROGRESS {"stage":"venv","detail":"Setting up private Python 3.12 runtime…"}"#
        ))
        XCTAssertEqual(venv.stage, .venv)
        XCTAssertEqual(venv.detail, "Setting up private Python 3.12 runtime…")
        XCTAssertNil(venv.fraction)

        let packages = try XCTUnwrap(CaramelInstallProgress.parse(
            line: #"YAP_PROGRESS {"stage":"packages","detail":"Installing local MLX audio packages…"}"# + "\r\n"
        ))
        XCTAssertEqual(packages.stage, .packages)
        XCTAssertEqual(packages.detail, "Installing local MLX audio packages…")

        let download = try XCTUnwrap(CaramelInstallProgress.parse(
            line: #"YAP_PROGRESS {"stage":"download","file":"model.safetensors","fileIndex":8,"fileCount":8,"bytesDownloaded":412000000,"totalBytes":2390224905,"speedBytesPerSec":8400000,"fraction":0.172368,"detail":"Downloading model.safetensors…"}"#
        ))
        XCTAssertEqual(download.stage, .download)
        XCTAssertEqual(download.file, "model.safetensors")
        XCTAssertEqual(download.fileIndex, 8)
        XCTAssertEqual(download.fileCount, 8)
        XCTAssertEqual(download.bytesDownloaded, 412_000_000)
        XCTAssertEqual(download.totalBytes, 2_390_224_905)
        XCTAssertEqual(download.speedBytesPerSec ?? -1, 8_400_000, accuracy: 0.1)
        XCTAssertEqual(download.fraction ?? -1, 0.172368, accuracy: 0.0001)
        XCTAssertEqual(
            CaramelInstaller.formatStatus(for: download),
            "Downloading Caramel-2 · 412 MB / 2.4 GB · 8.4 MB/s"
        )

        let verify = try XCTUnwrap(CaramelInstallProgress.parse(
            line: #"YAP_PROGRESS {"stage":"verify","file":"model.safetensors","detail":"Verifying model.safetensors…","fraction":1.0}"#
        ))
        XCTAssertEqual(verify.stage, .verify)
        XCTAssertEqual(CaramelInstaller.formatStatus(for: verify), "Verifying model.safetensors…")

        let warmup = try XCTUnwrap(CaramelInstallProgress.parse(
            line: #"YAP_PROGRESS {"stage":"warmup","detail":"Verifying Caramel-2 runtime…"}"#
        ))
        XCTAssertEqual(warmup.stage, .warmup)
        XCTAssertEqual(CaramelInstaller.formatStatus(for: warmup), "Verifying Caramel-2 runtime…")

        let ready = try XCTUnwrap(CaramelInstallProgress.parse(
            line: #"YAP_PROGRESS {"stage":"ready","detail":"Caramel-2 is ready."}"#
        ))
        XCTAssertEqual(ready.stage, .ready)

        // Fraction clamping to 0...1 and fallback calculation from bytes.
        let high = try XCTUnwrap(CaramelInstallProgress.parse(line: #"YAP_PROGRESS {"stage":"download","fraction":1.75}"#))
        XCTAssertEqual(high.fraction, 1.0)
        let low = try XCTUnwrap(CaramelInstallProgress.parse(line: #"YAP_PROGRESS {"stage":"download","fraction":-0.4}"#))
        XCTAssertEqual(low.fraction, 0.0)
        let derived = try XCTUnwrap(CaramelInstallProgress.parse(line: #"YAP_PROGRESS {"stage":"download","bytesDownloaded":500,"totalBytes":1000}"#))
        XCTAssertEqual(derived.fraction ?? -1, 0.5, accuracy: 0.0001)

        // Invalid, partial, unknown, or non-progress lines are ignored safely.
        XCTAssertNil(CaramelInstallProgress.parse(line: ""))
        XCTAssertNil(CaramelInstallProgress.parse(line: "Using CPython 3.12"))
        XCTAssertNil(CaramelInstallProgress.parse(line: "YAP_PROGRESS {truncated"))
        XCTAssertNil(CaramelInstallProgress.parse(line: #"YAP_PROGRESS {"stage":"unknown"}"#))
        XCTAssertNil(CaramelInstallProgress.parse(line: "YAP_PROGRESS "))
    }

    func testByteAndSpeedFormattingAndErrorExtraction() {
        XCTAssertEqual(CaramelInstaller.formatBytes(-10), "0 B")
        XCTAssertEqual(CaramelInstaller.formatBytes(512), "512 B")
        XCTAssertEqual(CaramelInstaller.formatBytes(1_500), "2 KB")
        XCTAssertEqual(CaramelInstaller.formatBytes(3_676_772), "3.7 MB")
        XCTAssertEqual(CaramelInstaller.formatBytes(412_000_000), "412 MB")
        XCTAssertEqual(CaramelInstaller.formatBytes(2_390_224_905), "2.4 GB")

        XCTAssertNil(CaramelInstaller.formatSpeed(0))
        XCTAssertNil(CaramelInstaller.formatSpeed(-10))
        XCTAssertNil(CaramelInstaller.formatSpeed(.nan))
        XCTAssertNil(CaramelInstaller.formatSpeed(.infinity))
        XCTAssertEqual(CaramelInstaller.formatSpeed(640), "640 B/s")
        XCTAssertEqual(CaramelInstaller.formatSpeed(42_500), "43 KB/s")
        XCTAssertEqual(CaramelInstaller.formatSpeed(8_400_000), "8.4 MB/s")
        XCTAssertEqual(CaramelInstaller.formatSpeed(1_200_000_000), "1.2 GB/s")

        let curlStderr = "progress 10%\rprogress 20%\r\n\u{001B}[31mcurl: (6) Could not resolve host: huggingface.co\u{001B}[0m\n"
        XCTAssertEqual(
            CaramelInstaller.extractErrorMessage(from: curlStderr),
            "curl: (6) Could not resolve host: huggingface.co"
        )

        let pyStderr = "Traceback (most recent call last):\n  File \"\(Paths.home.path)/script.py\", line 10\nValueError: Caramel download verification failed for model.safetensors\n"
        XCTAssertEqual(
            CaramelInstaller.extractErrorMessage(from: pyStderr),
            "ValueError: Caramel download verification failed for model.safetensors"
        )

        XCTAssertNil(CaramelInstaller.extractErrorMessage(from: "   \r\n\n  "))
    }

    @MainActor
    func testInstallerCancelKillsProcessGroupAndTransitionsCleanly() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("caramel-cancel-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let parentPidFile = dir.appendingPathComponent("parent.pid")
        let childPidFile = dir.appendingPathComponent("child.pid")
        let script = dir.appendingPathComponent("mock-install.sh")
        try """
        #!/bin/sh
        set -eu
        echo $$ > "\(parentPidFile.path)"
        /bin/sleep 60 &
        child=$!
        echo "$child" > "\(childPidFile.path)"
        printf 'YAP_PROGRESS {"stage":"download","file":"model.safetensors","fileIndex":8,"fileCount":8,"bytesDownloaded":240000000,"totalBytes":2400000000,"speedBytesPerSec":5200000,"fraction":0.1}\n'
        wait "$child"
        """.write(to: script, atomically: true, encoding: .utf8)

        let installer = CaramelInstaller(
            initialReady: false,
            makeLaunchConfig: {
                CaramelInstaller.LaunchConfig(
                    executablePath: "/bin/sh",
                    arguments: [script.path],
                    environment: ProcessInfo.processInfo.environment
                )
            },
            checkInstalled: { false }
        )

        installer.install()
        XCTAssertTrue(installer.busy)

        // Wait until the script has spawned its child sleep process and emitted download progress.
        let deadline = Date().addingTimeInterval(5.0)
        while Date() < deadline {
            if FileManager.default.fileExists(atPath: childPidFile.path),
               installer.stage == .download,
               installer.fraction != nil {
                break
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }

        XCTAssertEqual(installer.stage, .download)
        XCTAssertEqual(installer.fraction ?? -1, 0.1, accuracy: 0.001)
        let parentPid = try XCTUnwrap(Int32(String(contentsOf: parentPidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        let childPid = try XCTUnwrap(Int32(String(contentsOf: childPidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        XCTAssertEqual(Darwin.kill(childPid, 0), 0, "Child sleep process should be alive before cancel")

        installer.cancel()
        XCTAssertFalse(installer.busy)
        XCTAssertTrue(installer.cancelled)
        XCTAssertFalse(installer.failed)
        XCTAssertEqual(installer.stage, .idle)
        XCTAssertNil(installer.fraction)

        await installer.waitForCurrentProcessExit()

        // Confirm both parent and child sleep process have exited cleanly.
        let reapDeadline = Date().addingTimeInterval(3.0)
        while Date() < reapDeadline {
            if Darwin.kill(parentPid, 0) != 0 && Darwin.kill(childPid, 0) != 0 {
                break
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertNotEqual(Darwin.kill(parentPid, 0), 0, "Parent script process should be terminated")
        XCTAssertNotEqual(Darwin.kill(childPid, 0), 0, "Child subprocess should be terminated via process group")

        // Ensure late completion callbacks do not overwrite the cancelled state.
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(installer.cancelled)
        XCTAssertFalse(installer.failed)
        XCTAssertFalse(installer.busy)
    }

    @MainActor
    func testInstallerCapturesStderrErrorAndClearsOnRetry() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("caramel-err-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let failFlag = dir.appendingPathComponent("should-fail")
        try "1".write(to: failFlag, atomically: true, encoding: .utf8)
        let readyFlag = dir.appendingPathComponent("ready")
        let script = dir.appendingPathComponent("mock-retry.sh")
        try """
        #!/bin/sh
        set -eu
        printf 'YAP_PROGRESS {"stage":"venv","detail":"Setting up private Python 3.12 runtime…"}\n'
        if [ -f "\(failFlag.path)" ]; then
            echo "curl: (28) Operation timed out" >&2
            exit 28
        fi
        printf 'YAP_PROGRESS {"stage":"download","bytesDownloaded":2400000000,"totalBytes":2400000000,"speedBytesPerSec":12000000,"fraction":1.0}\n'
        printf 'YAP_PROGRESS {"stage":"warmup","detail":"Verifying Caramel-2 runtime…"}\n'
        echo "ok" > "\(readyFlag.path)"
        printf 'YAP_PROGRESS {"stage":"ready","detail":"Caramel-2 is ready."}\n'
        """.write(to: script, atomically: true, encoding: .utf8)

        let installer = CaramelInstaller(
            initialReady: false,
            makeLaunchConfig: {
                CaramelInstaller.LaunchConfig(
                    executablePath: "/bin/sh",
                    arguments: [script.path],
                    environment: ProcessInfo.processInfo.environment
                )
            },
            checkInstalled: { FileManager.default.fileExists(atPath: readyFlag.path) }
        )

        installer.install()
        await installer.waitForCurrentProcessExit()
        // Allow MainActor completion Task to settle.
        let failDeadline = Date().addingTimeInterval(2.0)
        while installer.busy && Date() < failDeadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        XCTAssertFalse(installer.busy)
        XCTAssertTrue(installer.failed)
        XCTAssertFalse(installer.cancelled)
        XCTAssertFalse(installer.ready)
        XCTAssertEqual(installer.errorMessage, "curl: (28) Operation timed out")

        // Now remove failFlag and retry: errorMessage clears and install succeeds.
        try FileManager.default.removeItem(at: failFlag)
        installer.install()
        XCTAssertNil(installer.errorMessage)
        XCTAssertFalse(installer.failed)

        await installer.waitForCurrentProcessExit()
        let okDeadline = Date().addingTimeInterval(2.0)
        while installer.busy && Date() < okDeadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertFalse(installer.busy)
        XCTAssertTrue(installer.ready)
        XCTAssertFalse(installer.failed)
        XCTAssertFalse(installer.cancelled)
        XCTAssertNil(installer.errorMessage)
    }
}
