import AVFoundation
import AppKit
@preconcurrency import CoreML
import FluidAudio
import Foundation

// R&D lab: `yap-helper lab <cmd>`. Real-time take simulation + micro benchmarks.

enum Lab {
    struct Clip {
        let id: String
        let ref: String
        let samples: [Float]
    }

    static func loadManifest(_ path: String, limit: Int? = nil, only: String? = nil) throws -> [Clip] {
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let rows = try JSONSerialization.jsonObject(with: data) as! [[String: Any]]
        var clips: [Clip] = []
        for row in rows {
            let id = row["id"] as! String
            if let only, !only.split(separator: ",").contains(Substring(id)) { continue }
            let s = try AudioConverter().resampleAudioFile(path: row["wav"] as! String)
            clips.append(Clip(id: id, ref: row["ref"] as! String, samples: s))
            if let limit, clips.count >= limit { break }
        }
        return clips
    }

    // MARK: WER

    static func normWords(_ s: String) -> [String] {
        let lowered = s.lowercased().replacingOccurrences(of: "-", with: " ")
        let cleaned = lowered.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) || $0 == " " || $0 == "'" ? Character($0) : " " }
        return String(cleaned).split(separator: " ").map(String.init)
    }

    static func editDistance<T: Equatable>(_ a: [T], _ b: [T]) -> Int {
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var prev = Array(0...b.count)
        var cur = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            cur[0] = i
            for j in 1...b.count {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            swap(&prev, &cur)
        }
        return prev[b.count]
    }

    // MARK: VAD (same rule as Recorder)

    final class VAD {
        var noiseFloor: Float = .infinity
        var peak: Float = 0
        var frames = 0
        var lastSpeechSample = -1
        var heard = false
        func feed(_ block: ArraySlice<Float>, endSample: Int) -> Bool {
            var ss: Float = 0
            for x in block { ss += x * x }
            let rms = (ss / Float(block.count)).squareRoot()
            frames += 1
            if frames <= 5 { noiseFloor = min(noiseFloor, rms) } else if rms < noiseFloor * 2 { noiseFloor = noiseFloor * 0.9 + rms * 0.1 }
            if rms > peak { peak = rms }
            let thr = Recorder.speechThreshold(noiseFloor: noiseFloor, peakRMS: peak)
            if rms >= thr {
                heard = true
                lastSpeechSample = endSample
                return true
            }
            return false
        }
        func silenceMs(at sample: Int) -> Double? { heard ? Double(sample - lastSpeechSample) / 16 : nil }
    }

    static func speechEnd(_ s: [Float]) -> Int {
        let v = VAD()
        var i = 0
        while i + 341 <= s.count {
            _ = v.feed(s[i..<(i + 341)], endSample: i + 341)
            i += 341
        }
        return max(v.lastSpeechSample, 0)
    }

    static func ms(_ t0: CFAbsoluteTime) -> Double { ((CFAbsoluteTimeGetCurrent() - t0) * 10000).rounded() / 10 }

    static func format(_ raw: String) -> String {
        Dictation.text(from: raw, format: true, screen: nil)
    }

    // MARK: e2e

    /// Simulates real takes in real time and measures key-up → text-ready for:
    ///  BASE  = current main (adaptive tail 50–150 ms, then finish + format)
    ///  NOTAIL= skip the tail when ≥100 ms silence already observed at key-up
    ///  SPEC  = speculative flush + format during the held silence; key-up just reads the result
    static func e2e(_ args: [String]) throws {
        let manifest = value(of: "--manifest", in: args) ?? "/tmp/yap-lab/manifest.json"
        let lagMs = Double(value(of: "--lag", in: args) ?? "150")!
        let specSilenceMs = Double(value(of: "--spec-silence", in: args) ?? "60")!
        let noise = Float(value(of: "--noise", in: args) ?? "0.002")!
        let shapeArg = (value(of: "--shape", in: args) ?? "70,7,7").split(separator: ",").map { Int($0)! }
        let shape = LabStream.Shape(left: shapeArg[0], chunk: shapeArg[1], right: shapeArg[2])
        let clips = try loadManifest(manifest, limit: value(of: "--limit", in: args).map { Int($0)! }, only: value(of: "--only", in: args))
        let speed = Double(value(of: "--speed", in: args) ?? "1")!
        let noFormat = args.contains("--no-format")
        let localPolish = args.contains("--local-polish")
        let mlxModelArg = value(of: "--mlx-model", in: args)
        let specExtra = Int(value(of: "--spec-extra", in: args) ?? "0")! * 16

        if localPolish {
            if let mlxModelArg, let choice = LocalLLMModelChoice(rawValue: mlxModelArg) {
                SpeechRewriter.setPreferredModel(choice)
            }
            let sem = DispatchSemaphore(value: 0)
            var ready = false
            Task {
                ready = await DictationRewriter.warmUp()
                sem.signal()
            }
            sem.wait()
            Log.info("lab: local-polish LLM ready=\(ready) backend=\(SpeechRewriter.currentBackend?.label ?? "none")")
            guard ready else { fail("lab: --local-polish requested but SpeechRewriter failed to start") }
        }

        func runFinalize(_ raw: String, priority: String? = nil, group: String? = nil, seq: Int? = nil, draftHint: String? = nil) -> String {
            if noFormat { return raw }
            guard localPolish else { return format(raw) }
            let sem = DispatchSemaphore(value: 0)
            var out = raw
            Task {
                out = await Dictation.finalizeDetailed(
                    from: raw, format: true, localPolish: true, screen: nil,
                    llmPriority: priority, llmGroup: group, llmSeq: seq, llmDraftHint: draftHint
                ).text
                sem.signal()
            }
            sem.wait()
            return out
        }

        DisfluencyCleaner.shared.warmUp()
        Vocabulary.warmUp()
        let t0 = CFAbsoluteTimeGetCurrent()
        let eng = try LabStream(shape: shape)
        if args.contains("--native") { eng.nativeDec = try NativeRNNT(dir: LabStream.modelDir) }
        Log.info("lab: loaded \(shape.suffix) in \(ms(t0)) ms")
        // warm
        eng.append([Float](repeating: 0, count: 32000)); try eng.process(); _ = try eng.speculativeFinish(); _ = try eng.finish(); eng.reset()
        _ = format("warm up the formatter please")

        let engineQ = DispatchQueue(label: "lab.engine", qos: .userInitiated)
        var rng = SystemRandomNumberGenerator()
        func gauss() -> Float {
            let u1 = Float.random(in: 1e-7..<1, using: &rng), u2 = Float.random(in: 0..<1, using: &rng)
            return (-2 * log(u1)).squareRoot() * cos(2 * .pi * u2)
        }

        var rows: [[String: Any]] = []
        for clip in clips {
            let end = speechEnd(clip.samples)
            let keyUp = end + Int(lagMs * 16)
            // Audio as the mic sees it: clip (trimmed/padded) + noise floor, plus 200 ms post-key-up for the tail.
            var audio = [Float](repeating: 0, count: keyUp + 3200)
            for i in 0..<audio.count {
                audio[i] = (i < clip.samples.count && i < keyUp ? clip.samples[i] : 0) + noise * gauss()
            }
            eng.reset()
            eng.encoderMs.removeAll()
            eng.decodeMs.removeAll()
            let vad = VAD()

            // Speculation bookkeeping using the real `SpeculativePolisher` (latest-wins +
            // cancellation + single-flight memo — zero serial queue pileup!).
            let polisher = SpeculativePolisher()
            let takeID = UInt64(rows.count + 1)
            let takeCtx = TakePolishContext(
                take: rows.count + 1, format: !noFormat, localPolish: localPolish, enableITN: false,
                bundleIdentifier: nil, inlineCode: false, learned: .empty, voiceCommands: [])
            let resetSem = DispatchSemaphore(value: 0)
            Task { await polisher.beginTake(takeID); resetSem.signal() }
            resetSem.wait()

            final class Spec: @unchecked Sendable {
                var coveredSample = -1
                var raw: String?
                var text: String?
                var activeKey: PolishRequestKey?
                var count = 0
                var lastSpeechAtSpec = -2
            }
            let spec = Spec()
            let lock = NSLock()
            var lastSpeech = -1

            let block = 341
            let startWall = CFAbsoluteTimeGetCurrent()
            var i = 0
            // Feed in real time up to key-up.
            while i < keyUp {
                let n = min(block, keyUp - i)
                let due = startWall + Double(i + n) / 16000 / speed
                let now = CFAbsoluteTimeGetCurrent()
                if due > now { usleep(useconds_t((due - now) * 1e6)) }
                let chunk = Array(audio[i..<(i + n)])
                let isSpeech = vad.feed(chunk[...], endSample: i + n)
                if isSpeech { lock.lock(); lastSpeech = i + n; lock.unlock() }
                let silence = vad.silenceMs(at: i + n) ?? 0
                let endSample = i + n
                engineQ.async {
                    eng.append(chunk)
                    try? eng.process()
                    lock.lock(); let ls = lastSpeech; lock.unlock()
                    if spec.lastSpeechAtSpec >= 0, ls > spec.lastSpeechAtSpec {
                        spec.lastSpeechAtSpec = -2
                        Task.detached(priority: .userInitiated) {
                            await polisher.cancelInFlightSpeculative()
                        }
                    }
                    if localPolish, silence < specSilenceMs {
                        let committed = eng.text.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !committed.isEmpty {
                            Task.detached(priority: .utility) {
                                await polisher.warmMidSpeech(
                                    takeID: takeID, committedText: committed, context: takeCtx,
                                    screen: nil, screenVersion: 0)
                            }
                        }
                    }
                    if silence >= specSilenceMs, spec.lastSpeechAtSpec != ls {
                        // Speculate: final flush as if the take ended now.
                        spec.lastSpeechAtSpec = ls
                        spec.coveredSample = endSample
                        spec.count += 1
                        let raw = (try? eng.speculativeFinish(padSamples: specExtra > 0 ? 2560 + specExtra : LabStream.finalPadSamples)) ?? ""
                        if spec.raw == raw, spec.text != nil {
                            return
                        }
                        spec.raw = raw
                        spec.text = nil
                        let key = PolishRequestKey(takeID: takeID, raw: raw, context: takeCtx, screenVersion: 0)
                        spec.activeKey = key
                        if let cached = polisher.cachedResult(for: key) {
                            spec.text = cached.output.text
                            return
                        }
                        Task.detached(priority: .userInitiated) {
                            await polisher.submitSpeculative(key: key, context: takeCtx, screen: nil) { completedKey, entry in
                                engineQ.async {
                                    if spec.activeKey == completedKey {
                                        spec.text = entry.output.text
                                    }
                                }
                            }
                        }
                    }
                }
                i += n
            }
            // ---- KEY-UP ----
            let kuWall = CFAbsoluteTimeGetCurrent()
            let silenceAtKeyUp = vad.silenceMs(at: keyUp) ?? 0

            // SPEC: check synchronous 0 ms memo first; if still in-flight, join the exact same task!
            var specMs = -1.0
            var specText: String?
            var specRaw: String?
            engineQ.sync {
                lock.lock(); let ls = lastSpeech; lock.unlock()
                if let raw = spec.raw, spec.lastSpeechAtSpec == ls {
                    specRaw = raw
                    if let t = spec.text {
                        specText = t
                    } else if let key = spec.activeKey, let cached = polisher.cachedResult(for: key) {
                        specText = cached.output.text
                    }
                }
            }
            if specText == nil, let raw = specRaw {
                let key = PolishRequestKey(takeID: takeID, raw: raw, context: takeCtx, screenVersion: 0)
                let sem = DispatchSemaphore(value: 0)
                var joinedText: String?
                Task {
                    joinedText = await polisher.resolveFinal(key: key, context: takeCtx, screen: nil).output.text
                    sem.signal()
                }
                sem.wait()
                specText = joinedText
            }
            if specText != nil { specMs = ms(kuWall) }

            // NOTAIL: finish now (on a snapshot) + format.
            var notailMs = -1.0
            var notailText = ""
            var notailRaw = ""
            let snap = engineQ.sync { eng.snapshot() }
            if silenceAtKeyUp >= 100 {
                let t = CFAbsoluteTimeGetCurrent()
                notailRaw = try engineQ.sync { try eng.finish() }
                notailText = runFinalize(notailRaw, priority: "final")
                notailMs = ms(t)
                engineQ.sync { eng.restore(snap) }
            }

            // BASE: adaptive tail (simulated time), feed tail audio, then finish + format.
            var tail = 50.0
            var s = keyUp
            while true {
                // tail rule: ≥50 ms and ≥100 ms silence, poll 15 ms, cap 150 ms
                let sil = vad.silenceMs(at: s) ?? 0
                if tail >= 50 && sil >= 100 { break }
                if tail >= 150 { break }
                tail = min(150, tail + 15)
                let target = keyUp + Int(tail * 16)
                while s < target { _ = vad.feed(audio[s..<min(s + block, audio.count)], endSample: min(s + block, audio.count)); s += block }
            }
            let tailSamples = keyUp + Int(tail * 16)
            let tb = CFAbsoluteTimeGetCurrent()
            let baseRaw: String = try engineQ.sync {
                eng.append(Array(audio[keyUp..<min(tailSamples, audio.count)]))
                try eng.process()
                return try eng.finish()
            }
            let baseText = runFinalize(baseRaw, priority: "final")
            let baseCompute = ms(tb)
            let baseMs = tail + baseCompute

            let refW = normWords(clip.ref)
            func wer(_ t: String) -> Double { Double(editDistance(normWords(t), refW)) / Double(max(1, refW.count)) }
            var row: [String: Any] = [
                "id": clip.id, "words": refW.count, "silenceAtKeyUpMs": silenceAtKeyUp.rounded(),
                "baseMs": baseMs, "baseTailMs": tail, "baseComputeMs": baseCompute, "baseWER": wer(baseText),
                "baseRawWER": wer(baseRaw), "specCount": spec.count, "text": baseText,
                "encMsMedian": median(eng.encoderMs),
                "decMsMedian": median(eng.decodeMs),
            ]
            if notailMs >= 0 { row["notailMs"] = notailMs; row["notailWER"] = wer(notailText) }
            if let specText, let specRaw {
                row["specMs"] = specMs
                row["specWER"] = wer(specText)
                row["specMatchesBase"] = specText == baseText
                row["specRawMatchesBase"] = specRaw == baseRaw
                if specText != baseText { row["specText"] = specText; row["specRaw"] = specRaw; row["baseRaw"] = baseRaw }
            }
            rows.append(row)
            let line = try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys])
            FileHandle.standardOutput.write(line + Data("\n".utf8))
            _ = kuWall
        }
        if localPolish {
            let sem = DispatchSemaphore(value: 0)
            Task {
                await SpeechRewriter.shared.shutdown()
                sem.signal()
            }
            sem.wait()
        }
    }

    /// Native Accelerate RNNT vs Core ML RNNT: same tokens? how fast?
    static func rnntCheck(_ args: [String]) throws {
        let clips = try loadManifest(value(of: "--manifest", in: args) ?? "/tmp/yap-lab/manifest.json", limit: value(of: "--limit", in: args).map { Int($0)! })
        let shapeArg = (value(of: "--shape", in: args) ?? "70,7,7").split(separator: ",").map { Int($0)! }
        let shape = LabStream.Shape(left: shapeArg[0], chunk: shapeArg[1], right: shapeArg[2])
        let a = try LabStream(shape: shape)
        let b = try LabStream(shape: shape)
        b.nativeDec = try NativeRNNT(dir: LabStream.modelDir)
        var same = 0
        var decA: [Double] = [], decB: [Double] = [], encA: [Double] = [], finA: [Double] = [], finB: [Double] = []
        for clip in clips {
            var outs: [String] = []
            for (k, e) in [a, b].enumerated() {
                e.reset(); e.decodeMs.removeAll(); e.encoderMs.removeAll()
                var i = 0
                while i < clip.samples.count { let n = min(5120, clip.samples.count - i); e.append(Array(clip.samples[i..<(i + n)])); try e.process(); i += n }
                let t = CFAbsoluteTimeGetCurrent()
                outs.append(try e.finish())
                if k == 0 { finA.append(ms(t)); decA += e.decodeMs; encA += e.encoderMs } else { finB.append(ms(t)); decB += e.decodeMs }
            }
            if outs[0] == outs[1] { same += 1 } else { print("DIFF", clip.id, "\n  coreml:", outs[0], "\n  native:", outs[1]) }
        }
        print("identical \(same)/\(clips.count)")
        print("per-window decode ms  coreml median \(median(decA)) p90 \(p90(decA)) | native median \(median(decB)) p90 \(p90(decB))")
        print("encoder ms median \(median(encA)) p90 \(p90(encA))")
        print("finish() ms  coreml median \(median(finA)) | native median \(median(finB))")
    }

    static func p90(_ a: [Double]) -> Double {
        guard !a.isEmpty else { return -1 }
        let s = a.sorted()
        return (s[Int(Double(s.count) * 0.9)] * 10).rounded() / 10
    }

    static func median(_ a: [Double]) -> Double {
        guard !a.isEmpty else { return -1 }
        let s = a.sorted()
        return (s[s.count / 2] * 10).rounded() / 10
    }
}

extension LabStream {
    struct Snapshot {
        let samples: [Float]
        let globalStart: Int
        let consumed: Int
        let decoded: Int
        let state: DecState
        let text: String
    }
}

func labMain(_ args: [String]) -> Never {
    let cmd = args.first ?? ""
    let rest = Array(args.dropFirst())
    do {
        switch cmd {
        case "e2e": try Lab.e2e(rest)
        case "paste": LabPaste.run(rest)
        case "format": try LabFormat.run(rest)
        case "livetype": try LabLiveType.run(rest)
        case "rnnt": try Lab.rnntCheck(rest)
        case "audio": LabAudio.run(rest)
        case "live-diarize": try LabLiveDiarize.run(rest)
        case "ambient-power": try LabAmbientPower.run(rest)
        default: fail("lab: e2e | paste | format | livetype | rnnt | audio | live-diarize | ambient-power")
        }
    } catch {
        fail("lab: \(error)")
    }
    exit(0)
}
