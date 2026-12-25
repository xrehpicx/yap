import AVFoundation
import FluidAudio
import XCTest
@testable import yap_helper

/// Run MAKIMA_REPLAY_AMBIENT=1 scripts/eval-makima.sh only with permission to process
/// the local Ambient store. No coordinator, user rules, AX, playback or hooks.
/// Print counts only, including for errors. Never attach transcripts to XCTest.
final class MakimaReplayTests: XCTestCase {
    private static let rules = [
        "open the calendar", "launch Safari", "open notes", "close mail", "show dashboard",
        "start recording", "stop recording", "enable focus mode", "disable focus mode",
        "take a screenshot", "start a meeting", "lock the screen", "mute microphone",
        "turn on do not disturb", "pause music", "play music", "run the tests", "open settings",
        "create a reminder", "set a timer for five minutes", "raise the volume", "lower the volume",
        "display meeting notes", "search for project atlas"
    ].enumerated().map {
        MakimaMatchRule(id: String($0.offset), phrase: $0.element, semantic: true, threshold: 0.90)
    }

    // Deliberately poor, conversational trigger choices. This control uses
    // exact-only rules and whole saved turns. Never print which ones fired.
    private static let control = [
        "sounds good", "thank you", "got it", "all right", "good morning", "one second",
        "try again", "here we go", "hold on", "just a second", "give me a minute", "go ahead"
    ].enumerated().map {
        MakimaMatchRule(id: String($0.offset), phrase: $0.element, semantic: false, threshold: 1)
    }

    private struct Counts {
        var total = 0, wakes = 0, builtIns = 0, admissible = 0, supported = 0
        var rawExact = 0, rawSemantic = 0
        var forcedExact = 0, forcedSemantic = 0

        mutating func check(_ input: String) {
            let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return }
            total += 1
            if text.range(of: #"^hey[ ,]+makima[ ,.!?:]+"#, options: [.regularExpression, .caseInsensitive]) != nil {
                wakes += 1
            }
            if MakimaIntent(text) != nil { builtIns += 1 }
            if let hit = MakimaMatcher.match(text, rules: rules) {
                if hit.score == 1 { rawExact += 1 } else { rawSemantic += 1 }
            }
            if MakimaMatcher.normalizedPhrase(text) != nil { admissible += 1 }
            if MakimaMatcher.supportsSemantic(text) { supported += 1 }
            if let result = MakimaMatcher.match("Hey Makima, " + text, rules: rules) {
                if result.score == 1 { forcedExact += 1 } else { forcedSemantic += 1 }
            }
        }

        var report: String {
            "nonempty=\(total) wakes=\(wakes) builtIns=\(builtIns) rawExact=\(rawExact) rawSemantic=\(rawSemantic) validBare=\(admissible) " +
            "supportedBare=\(supported) forcedExact=\(forcedExact) forcedSemantic=\(forcedSemantic)"
        }
    }

    /// Require a completed single-mic Ambient recording in both metadata files.
    /// Exclude the entire episode if any transcript turn is redacted.
    private struct Summary: Decodable {
        let id: String
        let isAmbient, isEncrypted, isCollaborative: Bool
        let status: MeetingSessionStatus
        let captureMode: MeetingCaptureMode
    }

    private struct Archive {
        let folder: URL
        let audio: URL
        let stamp: [Date]
        let controlHits: Int

        static func snapshot(_ folder: URL) -> [Date]? {
            guard folder.resolvingSymlinksInPath().path == folder.standardizedFileURL.path,
                  let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path),
                  !names.contains(where: { $0.hasSuffix(".yapenc") || ["vault.json", "recording.lock", "sys.m4a"].contains($0) })
            else { return nil }
            var dates = [Date]()
            for (file, maxMB) in [("summary.json", 4), ("transcript.json", 32), ("audio.m4a", 128)] {
                let url = folder.appendingPathComponent(file)
                guard let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey,
                                                                    .fileSizeKey, .contentModificationDateKey]),
                      info.isRegularFile == true, info.isSymbolicLink == false, let size = info.fileSize,
                      size > 0, size <= maxMB * 1_048_576, let date = info.contentModificationDate else { return nil }
                dates.append(date)
            }
            return dates
        }

        init?(_ dir: URL, segments: inout Counts, fragments: inout Counts) {
            guard let before = Self.snapshot(dir),
                  let data = try? Data(contentsOf: dir.appendingPathComponent("summary.json")),
                  let summary = try? JSONDecoder().decode(Summary.self, from: data),
                  summary.isAmbient, !summary.isEncrypted, !summary.isCollaborative,
                  summary.status == .completed, summary.captureMode == .singleMic, summary.id == dir.lastPathComponent,
                  let doc = MeetingStore.loadTranscript(in: dir), doc.id == summary.id,
                  doc.status == .completed, doc.isAmbient, doc.captureMode == .singleMic,
                  doc.collab == nil, doc.pauseEvents.isEmpty,
                  !doc.segments.contains(where: {
                      $0.isPeerMuted || $0.isProvisional || $0.speakerId.hasPrefix("MUTED") || $0.channel == .system
                  }), before == Self.snapshot(dir) else { return nil }
            folder = dir
            audio = dir.appendingPathComponent("audio.m4a")
            stamp = before
            var hits = 0
            for segment in doc.segments {
                segments.check(segment.text)
                if MakimaMatcher.match(segment.text, rules: control) != nil { hits += 1 }
                // A separate stress test for a speech gate ending at punctuation.
                for part in segment.text.split(whereSeparator: { ".!?".contains($0) }) {
                    fragments.check(String(part))
                }
            }
            controlHits = hits
        }
    }

    private func report(_ counts: String) {
        FileHandle.standardOutput.write(Data(("MAKIMA_REPLAY " + counts + "\n").utf8))
    }

    func testSavedAmbient() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["MAKIMA_REPLAY_AMBIENT"] == "1" else { throw XCTSkip("private audio replay is opt-in") }
        guard ModelID.fluidPro.isCached else { return XCTFail("requires cached Fluid Speech Pro") }
        let hours = Int(env["MAKIMA_REPLAY_HOURS"] ?? "") ?? 8
        let seconds = Int(env["MAKIMA_REPLAY_WALL_SECONDS"] ?? "") ?? 900
        guard (1...48).contains(hours), (30...1800).contains(seconds) else { return XCTFail("invalid replay limits") }
        let prior = AppLogger.minimumLevel
        AppLogger.minimumLevel = .fault
        defer { AppLogger.minimumLevel = prior }
        guard let dirs = try? FileManager.default.contentsOfDirectory(
            at: MeetingStore.rootDirectory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        else { return XCTFail("local store unavailable") }
        guard Self.rules.allSatisfy({ rule in
            MakimaMatcher.supportsSemantic(rule.phrase) &&
                MakimaMatcher.match(rule.phrase, rules: Self.rules)?.id == rule.id &&
                MakimaMatcher.match("Hey Makeema, " + rule.phrase, rules: Self.rules)?.id == rule.id
        }), Self.control.allSatisfy({ MakimaMatcher.match($0.phrase, rules: Self.control)?.id == $0.id }) else {
            return XCTFail("invalid test bank")
        }
        let start = ProcessInfo.processInfo.systemUptime
        let deadline = start + Double(seconds)
        var segments = Counts(), fragments = Counts(), recognized = Counts()
        var archives = [Archive]()
        for dir in dirs.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }).prefix(512) {
            guard ProcessInfo.processInfo.systemUptime < deadline else { break }
            if let archive = autoreleasepool(invoking: { Archive(dir, segments: &segments, fragments: &fragments) }) {
                archives.append(archive)
            }
        }
        report("rules=\(Self.rules.count) eligible=\(archives.count) segments " + segments.report)
        report("conversationalControl rules=\(Self.control.count) hits=\(archives.reduce(0) { $0 + $1.controlHits })")
        report("punctuationFragments " + fragments.report)
        guard !archives.isEmpty else { return XCTFail("no eligible episodes") }

        let model = Transcriber(model: .fluidPro)
        do { try await model.load() } catch { return XCTFail("local model failed to load") }
        let size = TwoStageSpeechGate.chunkSamples
        let maxChunks = hours * 3600 * 16_000 / size
        var chunks = 0, speech = 0, takes = 0, takeSamples = 0, failures = 0
        var visited = 0, complete = 0, skipped = 0, readErrors = 0, changed = 0
        var nextReport = 3600 * 16_000 / size
        func progress(_ stage: String) {
            let elapsed = Int(ProcessInfo.processInfo.systemUptime - start)
            report("\(stage) wallSeconds=\(elapsed) opened=\(visited) complete=\(complete) skipped=\(skipped) " +
                   "readErrors=\(readErrors) changed=\(changed) chunks=\(chunks) seconds=\(Double(chunks * size) / 16000) speechChunks=\(speech) " +
                   "takes=\(takes) takeSeconds=\(Double(takeSamples) / 16000) failures=\(failures) " + recognized.report)
        }

        episodes: for archive in archives {
            guard Archive.snapshot(archive.folder) == archive.stamp else { changed += 1; continue }
            guard let file = try? AVAudioFile(forReading: archive.audio, commonFormat: .pcmFormatFloat32,
                                               interleaved: false),
                  file.processingFormat.sampleRate == 16_000, file.processingFormat.channelCount == 1,
                  let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(size * 16)),
                  let channel = buffer.floatChannelData?[0] else { skipped += 1; continue }
            let detector = TwoStageSpeechGate()
            var gate = MakimaUtterance()
            visited += 1
            var blocks = 0
            while true {
                guard !Task.isCancelled, chunks < maxChunks, ProcessInfo.processInfo.systemUptime < deadline else {
                    break episodes
                }
                if blocks.isMultiple(of: 4), Archive.snapshot(archive.folder) != archive.stamp {
                    changed += 1
                    continue episodes
                }
                blocks += 1
                do { try file.read(into: buffer, frameCount: buffer.frameCapacity) }
                catch { readErrors += 1; continue episodes }
                let count = Int(buffer.frameLength)
                for offset in stride(from: 0, through: count - size, by: size) {
                    if chunks == maxChunks { break episodes }
                    let chunk = Array(UnsafeBufferPointer(start: channel + offset, count: size))
                    let isSpeech = detector.analyzeDSP(chunk).isSpeech
                    chunks += 1
                    if isSpeech { speech += 1 }
                    if let take = gate.feed(chunk, speech: isSpeech) {
                        takes += 1
                        takeSamples += take.count
                        do { recognized.check(try await model.transcribe(take)) }
                        catch { failures += 1 }
                    }
                    if chunks >= nextReport {
                        progress("progress")
                        nextReport += 3600 * 16_000 / size
                    }
                }
                if count < Int(buffer.frameCapacity) { complete += 1; break }
            }
        }
        progress("final")
        XCTAssertGreaterThan(chunks, 0)
        XCTAssertGreaterThan(recognized.total, 0)
        XCTAssertEqual(failures, 0)
    }
}
