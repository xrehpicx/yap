import AVFoundation
import CoreMedia
import Foundation
import Speech

/// Apple's on-device SpeechAnalyzer (macOS 26+) as a streaming dictation engine: real-time feed,
/// then key-up → finalize. Measures key-up cost and WER.
@available(macOS 26.0, *)
enum LabApple {
    static func run(_ args: [String]) {
        let sem = DispatchSemaphore(value: 0)
        Task.detached {
            do { try await bench(args) } catch { FileHandle.standardError.write(Data("apple: \(error)\n".utf8)) }
            sem.signal()
        }
        sem.wait()
    }

    final class Box<T>: @unchecked Sendable {
        var v: T
        init(_ v: T) { self.v = v }
    }

    static func bench(_ args: [String]) async throws {
        let manifest = value(of: "--manifest", in: args) ?? "/tmp/yap-lab/manifest.json"
        let clips = try Lab.loadManifest(manifest, limit: value(of: "--limit", in: args).map { Int($0)! }, only: value(of: "--only", in: args))
        let kind = value(of: "--kind", in: args) ?? "speech"
        let lagMs = Double(value(of: "--lag", in: args) ?? "150")!
        let speed = Double(value(of: "--speed", in: args) ?? "1")!
        let locale = Locale(identifier: "en_US")

        func makeModule() -> (any SpeechModule, () -> AsyncThrowingStream<(String, Bool), Error>) {
            if kind == "dictation" {
                let t = DictationTranscriber(locale: locale, preset: .progressiveShortDictation)
                return (t, {
                    AsyncThrowingStream { c in
                        Task { do { for try await r in t.results { c.yield((String(r.text.characters), r.isFinal)) }; c.finish() } catch { c.finish(throwing: error) } }
                    }
                })
            } else {
                let t = SpeechTranscriber(
                    locale: locale, transcriptionOptions: [], reportingOptions: [.volatileResults, .fastResults], attributeOptions: [])
                return (t, {
                    AsyncThrowingStream { c in
                        Task { do { for try await r in t.results { c.yield((String(r.text.characters), r.isFinal)) }; c.finish() } catch { c.finish(throwing: error) } }
                    }
                })
            }
        }

        // Assets
        let (probe, _) = makeModule()
        let status = await AssetInventory.status(forModules: [probe])
        Log.info("apple: asset status \(status)")
        if status != .installed {
            if let req = try await AssetInventory.assetInstallationRequest(supporting: [probe]) {
                Log.info("apple: downloading assets…")
                try await req.downloadAndInstall()
            }
        }

        for clip in clips {
            let (module, resultsFactory) = makeModule()
            let fmt = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module])!
            let analyzer = SpeechAnalyzer(modules: [module])
            let tPrep = CFAbsoluteTimeGetCurrent()
            try await analyzer.prepareToAnalyze(in: fmt)
            let prepMs = Lab.ms(tPrep)
            let (stream, cont) = AsyncStream<AnalyzerInput>.makeStream()
            let finals = Box<[String]>([])
            let volatile = Box<String>("")
            let lock = NSLock()
            let results = resultsFactory()
            let collector = Task {
                for try await (text, isFinal) in results {
                    lock.lock()
                    if isFinal { finals.v.append(text); volatile.v = "" } else { volatile.v = text }
                    lock.unlock()
                }
            }
            try await analyzer.start(inputSequence: stream)

            let end = Lab.speechEnd(clip.samples)
            let keyUp = min(end + Int(lagMs * 16), clip.samples.count)
            let src = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
            let conv = AVAudioConverter(from: src, to: fmt)
            let start = CFAbsoluteTimeGetCurrent()
            var i = 0
            while i < keyUp {
                let n = min(341, keyUp - i)
                let due = start + Double(i + n) / 16000 / speed
                let now = CFAbsoluteTimeGetCurrent()
                if due > now { try await Task.sleep(nanoseconds: UInt64((due - now) * 1e9)) }
                let b = AVAudioPCMBuffer(pcmFormat: src, frameCapacity: AVAudioFrameCount(n))!
                b.frameLength = AVAudioFrameCount(n)
                for k in 0..<n { b.floatChannelData![0][k] = clip.samples[i + k] }
                if let conv, fmt != src {
                    let out = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(Double(n) * fmt.sampleRate / 16000 + 64))!
                    var fed = false
                    var err: NSError?
                    _ = conv.convert(to: out, error: &err) { _, st in
                        if fed { st.pointee = .noDataNow; return nil }
                        fed = true
                        st.pointee = .haveData
                        return b
                    }
                    cont.yield(AnalyzerInput(buffer: out))
                } else {
                    cont.yield(AnalyzerInput(buffer: b))
                }
                i += n
            }
            // KEY-UP
            let ku = CFAbsoluteTimeGetCurrent()
            lock.lock()
            let atKeyUp = (finals.v + [volatile.v]).joined()
            lock.unlock()
            cont.finish()
            try await analyzer.finalizeAndFinishThroughEndOfInput()
            _ = try? await collector.value
            let finalMs = Lab.ms(ku)
            let text = finals.v.joined().trimmingCharacters(in: .whitespaces)
            let refW = Lab.normWords(clip.ref)
            func wer(_ t: String) -> Double { Double(Lab.editDistance(Lab.normWords(t), refW)) / Double(max(1, refW.count)) }
            let row: [String: Any] = [
                "id": clip.id, "kind": kind, "keyUpToFinalMs": finalMs, "prepareMs": prepMs, "wer": wer(text),
                "volatileAtKeyUpWER": wer(atKeyUp), "text": text,
            ]
            let line = try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys])
            FileHandle.standardOutput.write(line + Data("\n".utf8))
        }
    }
}
