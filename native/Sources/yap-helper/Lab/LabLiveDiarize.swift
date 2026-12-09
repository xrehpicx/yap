import AVFoundation
import Accelerate
import CoreAudio
@preconcurrency import CoreML
import Darwin
import FluidAudio
import Foundation

// MARK: - Kernel Telemetry (CPU, Wakeups, Footprint)

struct ProcessPowerSample {
    let wallSec: Double
    let userMs: Double
    let sysMs: Double
    let interruptWakeups: Int64
    let idleWakeups: Int64
    let physFootprintMB: Double

    static func now() -> ProcessPowerSample {
        var ru = rusage()
        getrusage(RUSAGE_SELF, &ru)
        let uMs = Double(ru.ru_utime.tv_sec) * 1000.0 + Double(ru.ru_utime.tv_usec) / 1000.0
        let sMs = Double(ru.ru_stime.tv_sec) * 1000.0 + Double(ru.ru_stime.tv_usec) / 1000.0

        var powerInfo = task_power_info_data_t()
        var powerCount = mach_msg_type_number_t(MemoryLayout<task_power_info_data_t>.stride / MemoryLayout<integer_t>.stride)
        var intWake: Int64 = 0
        var idleWake: Int64 = 0
        let krP = withUnsafeMutablePointer(to: &powerInfo) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(powerCount)) {
                task_info(mach_task_self_, task_flavor_t(TASK_POWER_INFO), $0, &powerCount)
            }
        }
        if krP == KERN_SUCCESS {
            intWake = Int64(powerInfo.task_interrupt_wakeups)
            idleWake = Int64(powerInfo.task_platform_idle_wakeups)
        }

        var vmInfo = task_vm_info_data_t()
        var vmCount = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<integer_t>.stride)
        var footprintMB = 0.0
        let krV = withUnsafeMutablePointer(to: &vmInfo) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(vmCount)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &vmCount)
            }
        }
        if krV == KERN_SUCCESS {
            footprintMB = Double(vmInfo.phys_footprint) / 1_048_576.0
        }

        return ProcessPowerSample(
            wallSec: CFAbsoluteTimeGetCurrent(),
            userMs: uMs,
            sysMs: sMs,
            interruptWakeups: intWake,
            idleWakeups: idleWake,
            physFootprintMB: footprintMB
        )
    }

    func delta(since earlier: ProcessPowerSample) -> (wallSec: Double, cpuPct: Double, userMs: Double, sysMs: Double, wakeupsPerSec: Double, idleWakeupsPerSec: Double, footprintMB: Double, footprintDeltaMB: Double) {
        let w = max(1e-6, wallSec - earlier.wallSec)
        let u = userMs - earlier.userMs
        let s = sysMs - earlier.sysMs
        let cpuPct = ((u + s) / (w * 1000.0)) * 100.0
        let wk = Double(interruptWakeups - earlier.interruptWakeups) / w
        let iwk = Double(idleWakeups - earlier.idleWakeups) / w
        return (w, cpuPct, u, s, wk, iwk, physFootprintMB, physFootprintMB - earlier.physFootprintMB)
    }
}

// MARK: - Live Diarization & ASR Benchmark (`yap-helper lab live-diarize`)

enum LabLiveDiarize {
    struct BenchSegment: Codable {
        let speaker: String
        let start: Double
        let end: Double
    }

    struct DiarizerBenchReport: Codable {
        let engine: String
        let compute: String
        let audioPath: String
        let audioSeconds: Double
        let hopSeconds: Double
        let modelLookaheadSeconds: Double
        let loadMs: Double
        let rssBeforeMB: Double
        let rssAfterLoadMB: Double
        let rssPeakMB: Double
        let chunkCount: Int
        let chunkP50Ms: Double
        let chunkP90Ms: Double
        let chunkMaxMs: Double
        let totalComputeSeconds: Double
        let rtfx: Double
        let dutyCyclePct: Double
        let speakerCount: Int
        let segmentCount: Int
        let segments: [BenchSegment]
    }

    private static func parseCompute(_ s: String) -> MLComputeUnits {
        switch s.lowercased() {
        case "cpu": return .cpuOnly
        case "gpu": return .cpuAndGPU
        case "ane": return .cpuAndNeuralEngine
        case "all": return .all
        default: return .cpuAndGPU
        }
    }

    private static func loadAudio16k(path: String, maxSeconds: Double?) throws -> [Float] {
        var samples = try AudioConverter(sampleRate: 16_000).resampleAudioFile(path: path)
        if let maxSeconds, maxSeconds > 0 {
            let cap = Int(maxSeconds * 16_000.0)
            if samples.count > cap {
                samples = Array(samples.prefix(cap))
            }
        }
        return samples
    }

    static func run(_ args: [String]) throws {
        let mode = value(of: "--mode", in: args) ?? "diarizers"
        let sem = DispatchSemaphore(value: 0)
        var capturedError: Error?
        Task.detached {
            do {
                switch mode {
                case "diarizers":
                    try await runDiarizerBench(args)
                case "embedders":
                    try await runEmbedderBench(args)
                case "asr":
                    try await runASRBench(args)
                case "e2e":
                    try await runEndToEndLiveBench(args)
                default:
                    throw NSError(domain: "LabLiveDiarize", code: 1, userInfo: [NSLocalizedDescriptionKey: "unknown --mode \(mode); use diarizers | embedders | asr | e2e"])
                }
            } catch {
                capturedError = error
            }
            sem.signal()
        }
        sem.wait()
        if let capturedError { throw capturedError }
    }

    // MARK: 1. Streaming Diarizer Benchmark

    private static func runDiarizerBench(_ args: [String]) async throws {
        let defaultAudio = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/yap-meeting-eval/suite/composed/meeting_us_indian_6spk.wav").path
        let audioPath = value(of: "--audio", in: args) ?? defaultAudio
        let maxSec = value(of: "--max-sec", in: args).flatMap(Double.init)
        let engine = value(of: "--engine", in: args) ?? "nemotron3-fast"
        let computeStr = value(of: "--compute", in: args) ?? "gpu"
        let compute = parseCompute(computeStr)
        let hopSec = value(of: "--hop-sec", in: args).flatMap(Double.init) ?? 0.5
        let outJSON = value(of: "--out-json", in: args)

        let audio = try loadAudio16k(path: audioPath, maxSeconds: maxSec)
        let audioSec = Double(audio.count) / 16_000.0
        let hopSamples = max(1600, Int((hopSec * 16_000.0).rounded()))

        let rssBefore = ProcessPowerSample.now().physFootprintMB
        var rssAfterLoad = rssBefore
        var rssPeak = rssBefore
        var loadMs = 0.0
        var chunkMs: [Double] = []
        var lookaheadSec = 0.0
        var segments: [BenchSegment] = []

        if engine.hasPrefix("nemotron3-") {
            let presetName = String(engine.dropFirst("nemotron3-".count))
            guard let cfg = Nemotron3Config.preset(named: presetName) else {
                throw NSError(domain: "LabLiveDiarize", code: 2, userInfo: [NSLocalizedDescriptionKey: "unknown nemotron3 preset: \(presetName)"])
            }
            lookaheadSec = cfg.latencySeconds
            let tLoad = CFAbsoluteTimeGetCurrent()
            let models = try await Nemotron3Models.loadFromHuggingFace(config: cfg, computeUnits: compute)
            let diarizer = Nemotron3Diarizer(config: cfg, models: models)
            loadMs = Lab.ms(tLoad)
            rssAfterLoad = ProcessPowerSample.now().physFootprintMB
            rssPeak = max(rssPeak, rssAfterLoad)

            // Warmup one short pass so CoreML specialization doesn't skew p50/p90.
            let warmSamples = [Float](repeating: 0, count: Int(ceil((cfg.latencySeconds + 0.5) * 16_000.0)))
            diarizer.appendAudio(warmSamples)
            _ = try diarizer.processBufferedAudio()
            diarizer.reset()

            var allProbs: [Float] = []
            var totalFrames = 0
            allProbs.reserveCapacity(Int(audioSec * 100.0 + 100) * cfg.numSpeakers)

            var pos = 0
            while pos < audio.count {
                let end = min(audio.count, pos + hopSamples)
                let slice = Array(audio[pos..<end])
                pos = end
                diarizer.appendAudio(slice)
                let t0 = CFAbsoluteTimeGetCurrent()
                let results = try diarizer.processBufferedAudio()
                let elapsed = Lab.ms(t0)
                if !results.isEmpty {
                    let perChunk = elapsed / Double(results.count)
                    for r in results {
                        chunkMs.append(perChunk)
                        allProbs.append(contentsOf: r.probabilities)
                        totalFrames += r.frameCount
                    }
                    rssPeak = max(rssPeak, ProcessPowerSample.now().physFootprintMB)
                }
            }
            let tTail = CFAbsoluteTimeGetCurrent()
            let tail = try diarizer.finishStream()
            let tailMs = Lab.ms(tTail)
            if !tail.isEmpty {
                let perChunk = tailMs / Double(tail.count)
                for r in tail {
                    chunkMs.append(perChunk)
                    allProbs.append(contentsOf: r.probabilities)
                    totalFrames += r.frameCount
                }
            }
            rssPeak = max(rssPeak, ProcessPowerSample.now().physFootprintMB)

            let rawSegs = Nemotron3Diarizer.segments(
                probabilities: allProbs, frameCount: totalFrames, numSpeakers: cfg.numSpeakers,
                threshold: 0.45, frameSeconds: cfg.outputFrameSeconds, minDurationSeconds: 0.2)
            segments = rawSegs.map {
                BenchSegment(
                    speaker: String(format: "SPEAKER_%02d", $0.speakerIndex),
                    start: Double($0.startSeconds),
                    end: Double($0.endSeconds))
            }
        } else if engine.hasPrefix("sortformer-") {
            let variant = String(engine.dropFirst("sortformer-".count))
            let cfg: SortformerConfig
            switch variant {
            case "fast", "fastV2_1": cfg = .fastV2_1
            case "balanced", "balancedV2_1": cfg = .balancedV2_1
            case "efficient", "efficientV2_1": cfg = .efficientV2_1
            default:
                throw NSError(domain: "LabLiveDiarize", code: 3, userInfo: [NSLocalizedDescriptionKey: "unknown sortformer variant: \(variant)"])
            }
            lookaheadSec = Double(cfg.chunkLen + cfg.chunkRightContext) * Double(cfg.frameDurationSeconds)
            let tLoad = CFAbsoluteTimeGetCurrent()
            let models = try await SortformerModels.loadFromHuggingFace(config: cfg, computeUnits: compute)
            let diarizer = SortformerDiarizer(config: cfg)
            diarizer.initialize(models: models)
            loadMs = Lab.ms(tLoad)
            rssAfterLoad = ProcessPowerSample.now().physFootprintMB
            rssPeak = max(rssPeak, rssAfterLoad)

            // Warmup
            let warm = [Float](repeating: 0, count: Int(ceil((lookaheadSec + 0.5) * 16_000.0)))
            diarizer.addAudio(warm)
            _ = try diarizer.process()
            diarizer.reset()

            var pos = 0
            while pos < audio.count {
                let end = min(audio.count, pos + hopSamples)
                let slice = Array(audio[pos..<end])
                pos = end
                diarizer.addAudio(slice)
                let t0 = CFAbsoluteTimeGetCurrent()
                if let _ = try diarizer.process() {
                    chunkMs.append(Lab.ms(t0))
                    rssPeak = max(rssPeak, ProcessPowerSample.now().physFootprintMB)
                }
            }
            let tTail = CFAbsoluteTimeGetCurrent()
            if let _ = try diarizer.finalizeSession() {
                chunkMs.append(Lab.ms(tTail))
            }
            rssPeak = max(rssPeak, ProcessPowerSample.now().physFootprintMB)

            let tl = diarizer.timeline
            for s in 0..<cfg.numSpeakers {
                if let spk = tl.speakers[s] {
                    for seg in spk.finalizedSegments where seg.endTime > seg.startTime {
                        segments.append(BenchSegment(
                            speaker: String(format: "SPEAKER_%02d", s),
                            start: Double(seg.startTime),
                            end: Double(seg.endTime)))
                    }
                }
            }
            segments.sort { $0.start < $1.start }
        } else if engine.hasPrefix("lseend-") {
            let variantStr = String(engine.dropFirst("lseend-".count))
            let variant: LSEENDVariant = (variantStr == "ami") ? .ami : .dihard3
            let tLoad = CFAbsoluteTimeGetCurrent()
            let model = try await LSEENDModel.loadFromHuggingFace(variant: variant, stepSize: .step100ms, computeUnits: compute)
            let diarizer = try LSEENDDiarizer(model: model)
            loadMs = Lab.ms(tLoad)
            lookaheadSec = Double(model.metadata.convDelay + model.metadata.chunkSize) * Double(model.metadata.frameDurationSeconds)
            rssAfterLoad = ProcessPowerSample.now().physFootprintMB
            rssPeak = max(rssPeak, rssAfterLoad)

            // Warmup
            try diarizer.addAudio([Float](repeating: 0, count: 32_000), sourceSampleRate: 16_000)
            _ = try diarizer.process()
            diarizer.reset()

            var pos = 0
            while pos < audio.count {
                let end = min(audio.count, pos + hopSamples)
                let slice = Array(audio[pos..<end])
                pos = end
                try diarizer.addAudio(slice, sourceSampleRate: 16_000)
                let t0 = CFAbsoluteTimeGetCurrent()
                if let _ = try diarizer.process() {
                    chunkMs.append(Lab.ms(t0))
                    rssPeak = max(rssPeak, ProcessPowerSample.now().physFootprintMB)
                }
            }
            let tTail = CFAbsoluteTimeGetCurrent()
            if let _ = try diarizer.finalizeSession() {
                chunkMs.append(Lab.ms(tTail))
            }
            rssPeak = max(rssPeak, ProcessPowerSample.now().physFootprintMB)

            let tl = diarizer.timeline
            let maxSpk = diarizer.numSpeakers ?? 8
            for s in 0..<maxSpk {
                if let spk = tl.speakers[s] {
                    for seg in spk.finalizedSegments where seg.endTime > seg.startTime {
                        segments.append(BenchSegment(
                            speaker: String(format: "SPEAKER_%02d", s),
                            start: Double(seg.startTime),
                            end: Double(seg.endTime)))
                    }
                }
            }
            segments.sort { $0.start < $1.start }
        } else if engine == "pyannote-stream" {
            let chunkSec = max(3.0, value(of: "--chunk-sec", in: args).flatMap(Double.init) ?? 5.0)
            lookaheadSec = chunkSec
            let tLoad = CFAbsoluteTimeGetCurrent()
            let mlCfg = MLModelConfiguration()
            mlCfg.computeUnits = compute
            let models = try await DiarizerModels.downloadIfNeeded(configuration: mlCfg)
            var dCfg = DiarizerConfig.default
            dCfg.chunkDuration = Float(chunkSec)
            dCfg.chunkOverlap = 0.0
            let mgr = DiarizerManager(config: dCfg)
            mgr.initialize(models: models)
            loadMs = Lab.ms(tLoad)
            rssAfterLoad = ProcessPowerSample.now().physFootprintMB
            rssPeak = max(rssPeak, rssAfterLoad)

            let stepSamples = Int(chunkSec * 16_000.0)
            var pos = 0
            while pos < audio.count {
                let end = min(audio.count, pos + stepSamples)
                let slice = Array(audio[pos..<end])
                let offset = Double(pos) / 16_000.0
                pos = end
                guard slice.count >= 16_000 else { break }
                let t0 = CFAbsoluteTimeGetCurrent()
                let res = try mgr.performCompleteDiarization(slice, sampleRate: 16_000, atTime: offset)
                chunkMs.append(Lab.ms(t0))
                rssPeak = max(rssPeak, ProcessPowerSample.now().physFootprintMB)
                for seg in res.segments where seg.endTimeSeconds > seg.startTimeSeconds {
                    segments.append(BenchSegment(
                        speaker: seg.speakerId,
                        start: Double(seg.startTimeSeconds),
                        end: Double(seg.endTimeSeconds)))
                }
            }
        } else {
            throw NSError(domain: "LabLiveDiarize", code: 4, userInfo: [NSLocalizedDescriptionKey: "unknown --engine \(engine)"])
        }

        let totalComputeSec = chunkMs.reduce(0, +) / 1000.0
        let rtfx = totalComputeSec > 0 ? audioSec / totalComputeSec : 0
        let dutyPct = audioSec > 0 ? (totalComputeSec / audioSec) * 100.0 : 0
        let spkCount = Set(segments.map(\.speaker)).count

        let report = DiarizerBenchReport(
            engine: engine,
            compute: computeStr,
            audioPath: audioPath,
            audioSeconds: (audioSec * 100).rounded() / 100,
            hopSeconds: hopSec,
            modelLookaheadSeconds: (lookaheadSec * 100).rounded() / 100,
            loadMs: loadMs,
            rssBeforeMB: (rssBefore * 10).rounded() / 10,
            rssAfterLoadMB: (rssAfterLoad * 10).rounded() / 10,
            rssPeakMB: (rssPeak * 10).rounded() / 10,
            chunkCount: chunkMs.count,
            chunkP50Ms: Lab.median(chunkMs),
            chunkP90Ms: Lab.p90(chunkMs),
            chunkMaxMs: ((chunkMs.max() ?? 0) * 10).rounded() / 10,
            totalComputeSeconds: (totalComputeSec * 1000).rounded() / 1000,
            rtfx: (rtfx * 10).rounded() / 10,
            dutyCyclePct: (dutyPct * 100).rounded() / 100,
            speakerCount: spkCount,
            segmentCount: segments.count,
            segments: segments
        )

        print(String(
            format: "[%@] compute=%@ audio=%.1fs lookahead=%.2fs load=%.0fms rss=%.0f->%.0f(peak %.0f)MB chunks=%d p50=%.1fms p90=%.1fms max=%.1fms total=%.2fs RTFx=%.1fx duty=%.2f%% spk=%d segs=%d",
            report.engine, report.compute, report.audioSeconds, report.modelLookaheadSeconds,
            report.loadMs, report.rssBeforeMB, report.rssAfterLoadMB, report.rssPeakMB,
            report.chunkCount, report.chunkP50Ms, report.chunkP90Ms, report.chunkMaxMs,
            report.totalComputeSeconds, report.rtfx, report.dutyCyclePct, report.speakerCount, report.segmentCount))

        if let outJSON {
            let data = try JSONEncoder().encode(report)
            try data.write(to: URL(fileURLWithPath: outJSON), options: .atomic)
        }
    }

    // MARK: 2. Speaker Embedder Benchmark (WeSpeaker vs CAM++)

    private static func runEmbedderBench(_ args: [String]) async throws {
        let defaultAudio = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/yap-meeting-eval/suite/composed/meeting_us_indian_6spk.wav").path
        let audioPath = value(of: "--audio", in: args) ?? defaultAudio
        let computeStr = value(of: "--compute", in: args) ?? "gpu"
        let compute = parseCompute(computeStr)
        let audio = try loadAudio16k(path: audioPath, maxSeconds: 30.0)
        let durations: [Double] = [1.5, 2.0, 3.0, 5.0]

        // WeSpeaker (256-d, matches voiceprints.json)
        let r0 = ProcessPowerSample.now().physFootprintMB
        let tWLoad = CFAbsoluteTimeGetCurrent()
        let wespeaker = OfflineDiarizerManager(config: .default)
        let mlCfg = MLModelConfiguration()
        mlCfg.computeUnits = compute
        try await wespeaker.prepareModels(configuration: mlCfg)
        let wLoadMs = Lab.ms(tWLoad)
        let r1 = ProcessPowerSample.now().physFootprintMB
        // Warmup
        _ = try await wespeaker.embedSpans(audioSource: ArrayAudioSampleSource(samples: Array(audio.prefix(32_000))), spans: [0.0..<2.0])
        print(String(format: "[WeSpeaker] compute=%@ load=%.0fms rss=%.0f->%.0fMB (+%.0fMB)", computeStr, wLoadMs, r0, r1, r1 - r0))
        for dur in durations {
            let n = min(audio.count, Int(dur * 16_000.0))
            let clip = Array(audio.prefix(n))
            var times: [Double] = []
            for _ in 0..<8 {
                let t0 = CFAbsoluteTimeGetCurrent()
                _ = try await wespeaker.embedSpans(audioSource: ArrayAudioSampleSource(samples: clip), spans: [0.0..<dur])
                times.append(Lab.ms(t0))
            }
            print(String(format: "  WeSpeaker %.1fs span: p50=%.1fms p90=%.1fms", dur, Lab.median(times), Lab.p90(times)))
        }

        // CAM++ (192-d)
        let r2 = ProcessPowerSample.now().physFootprintMB
        let tCLoad = CFAbsoluteTimeGetCurrent()
        let campDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/FluidAudio/Models/campplus")
        if FileManager.default.fileExists(atPath: campDir.path) {
            let campModels = try CampPlusModels.load(from: campDir)
            let camp = CampPlusEmbedder(models: campModels)
            let cLoadMs = Lab.ms(tCLoad)
            let r3 = ProcessPowerSample.now().physFootprintMB
            _ = try await camp.embed(audio: Array(audio.prefix(32_000)))
            print(String(format: "[CAM++] compute=%@ load=%.0fms rss=%.0f->%.0fMB (+%.0fMB)", computeStr, cLoadMs, r2, r3, r3 - r2))
            for dur in durations {
                let n = min(audio.count, Int(dur * 16_000.0))
                let clip = Array(audio.prefix(n))
                var times: [Double] = []
                for _ in 0..<8 {
                    let t0 = CFAbsoluteTimeGetCurrent()
                    _ = try await camp.embed(audio: clip)
                    times.append(Lab.ms(t0))
                }
                print(String(format: "  CAM++     %.1fs span: p50=%.1fms p90=%.1fms", dur, Lab.median(times), Lab.p90(times)))
            }
        }
    }

    // MARK: 3. Off-ANE Live ASR Benchmark

    private static func runASRBench(_ args: [String]) async throws {
        let defaultAudio = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/yap-meeting-eval/suite/composed/meeting_us_indian_6spk.wav").path
        let audioPath = value(of: "--audio", in: args) ?? defaultAudio
        let maxSec = value(of: "--max-sec", in: args).flatMap(Double.init) ?? 30.0
        let computeStr = value(of: "--compute", in: args) ?? "gpu"
        let compute = parseCompute(computeStr)
        let engine = value(of: "--engine", in: args) ?? "labstream"
        let audio = try loadAudio16k(path: audioPath, maxSeconds: maxSec)
        let audioSec = Double(audio.count) / 16_000.0

        let r0 = ProcessPowerSample.now().physFootprintMB
        let tLoad = CFAbsoluteTimeGetCurrent()

        if engine == "labstream" {
            let stream = try LabStream(shape: .init(left: 70, chunk: 7, right: 7), encoderUnits: compute, decoderUnits: .cpuOnly)
            stream.nativeDec = try NativeRNNT(dir: LabStream.modelDir)
            let loadMs = Lab.ms(tLoad)
            let r1 = ProcessPowerSample.now().physFootprintMB
            // Warmup
            stream.append([Float](repeating: 0, count: 32_000))
            try stream.process()
            _ = try stream.finish()
            stream.reset()
            stream.encoderMs.removeAll(); stream.decodeMs.removeAll(); stream.melMs.removeAll()

            let hop = 8_960 // 560ms
            var hopMs: [Double] = []
            var pos = 0
            while pos < audio.count {
                let end = min(audio.count, pos + hop)
                stream.append(Array(audio[pos..<end]))
                pos = end
                let t0 = CFAbsoluteTimeGetCurrent()
                try stream.process()
                hopMs.append(Lab.ms(t0))
            }
            let tFin = CFAbsoluteTimeGetCurrent()
            let text = try stream.finish()
            hopMs.append(Lab.ms(tFin))
            let r2 = ProcessPowerSample.now().physFootprintMB
            let totalSec = hopMs.reduce(0, +) / 1000.0
            print(String(
                format: "[LabStream-70_7_7] compute=%@ audio=%.1fs load=%.0fms rss=%.0f->%.0f(peak %.0f)MB hops=%d p50=%.1fms p90=%.1fms encP50=%.1fms decP50=%.1fms total=%.2fs RTFx=%.1fx duty=%.2f%% words=%d",
                computeStr, audioSec, loadMs, r0, r1, r2, hopMs.count,
                Lab.median(hopMs), Lab.p90(hopMs), Lab.median(stream.encoderMs), Lab.median(stream.decodeMs),
                totalSec, audioSec / max(1e-6, totalSec), (totalSec / audioSec) * 100.0,
                text.split(whereSeparator: \.isWhitespace).count))
        } else if engine == "fluid-mini" || engine == "fluid-pro" {
            let isMini = (engine == "fluid-mini")
            let dir = isMini ? ModelID.fluidMiniDirectory : ModelID.fluidProDirectory
            let cpuCfg = MLModelConfiguration(); cpuCfg.computeUnits = .cpuOnly
            let encCfg = MLModelConfiguration(); encCfg.computeUnits = compute
            let preprocessor = try MLModel(contentsOf: dir.appendingPathComponent("Preprocessor.mlmodelc"), configuration: cpuCfg)
            let encoder = try MLModel(contentsOf: dir.appendingPathComponent("Encoder.mlmodelc"), configuration: encCfg)
            let decoder = try MLModel(contentsOf: dir.appendingPathComponent("Decoder.mlmodelc"), configuration: cpuCfg)
            let joint = try MLModel(contentsOf: dir.appendingPathComponent("JointDecision.mlmodelc"), configuration: cpuCfg)
            let vocabData = try Data(contentsOf: dir.appendingPathComponent("parakeet_v3_vocab.json"))
            let rawVocab = try JSONDecoder().decode([String: String].self, from: vocabData)
            var vocab: [Int: String] = [:]
            for (k, v) in rawVocab { if let id = Int(k) { vocab[id] = v } }
            let models = AsrModels(encoder: encoder, preprocessor: preprocessor, decoder: decoder, joint: joint, configuration: cpuCfg, vocabulary: vocab, version: .v3)
            let mgr = AsrManager(config: .default)
            try await mgr.loadModels(models)
            let loadMs = Lab.ms(tLoad)
            let r1 = ProcessPowerSample.now().physFootprintMB

            // Warmup
            var wState = TdtDecoderState.make(decoderLayers: await mgr.decoderLayerCount)
            _ = try await mgr.transcribe([Float](repeating: 0, count: 32_000), decoderState: &wState)

            let winSec = value(of: "--win-sec", in: args).flatMap(Double.init) ?? 2.0
            let winSamples = Int(winSec * 16_000.0)
            var hopMs: [Double] = []
            var totalWords = 0
            var pos = 0
            while pos < audio.count {
                let end = min(audio.count, pos + winSamples)
                var slice = Array(audio[pos..<end])
                pos = end
                if slice.count < 16_000 { slice.append(contentsOf: [Float](repeating: 0, count: 16_000 - slice.count)) }
                var st = TdtDecoderState.make(decoderLayers: await mgr.decoderLayerCount)
                let t0 = CFAbsoluteTimeGetCurrent()
                let res = try await mgr.transcribe(slice, decoderState: &st)
                hopMs.append(Lab.ms(t0))
                totalWords += res.text.split(whereSeparator: \.isWhitespace).count
            }
            let r2 = ProcessPowerSample.now().physFootprintMB
            let totalSec = hopMs.reduce(0, +) / 1000.0
            print(String(
                format: "[%@] win=%.1fs compute=%@ audio=%.1fs load=%.0fms rss=%.0f->%.0f(peak %.0f)MB calls=%d p50=%.1fms p90=%.1fms total=%.2fs RTFx=%.1fx duty=%.2f%% words=%d",
                engine, winSec, computeStr, audioSec, loadMs, r0, r1, r2, hopMs.count,
                Lab.median(hopMs), Lab.p90(hopMs), totalSec,
                audioSec / max(1e-6, totalSec), (totalSec / audioSec) * 100.0, totalWords))
        }
    }

    // MARK: 4. End-to-End Live Diarized Transcription Benchmark (Sustained Load + Accuracy + Latency)

    private static func runEndToEndLiveBench(_ args: [String]) async throws {
        let defaultAudio = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/yap-meeting-eval/suite/composed/meeting_us_indian_6spk.wav").path
        let audioPath = value(of: "--audio", in: args) ?? defaultAudio
        let micPath = value(of: "--mic", in: args)
        let maxSec = value(of: "--max-sec", in: args).flatMap(Double.init)
        let hopSec = value(of: "--hop-sec", in: args).flatMap(Double.init) ?? 1.5
        let asrCompute = parseCompute(value(of: "--asr-compute", in: args) ?? "gpu")
        let outJSON = value(of: "--out-json", in: args)

        let primaryAudio = try loadAudio16k(path: audioPath, maxSeconds: maxSec)
        let micAudio: [Float]? = try micPath.map { try loadAudio16k(path: $0, maxSeconds: maxSec) }
        let isDual = micAudio != nil
        let audioSec = Double(primaryAudio.count) / 16_000.0
        let hopSamples = max(4_800, Int((hopSec * 16_000.0).rounded()))

        var cfg = LiveMeetingPreviewEngine.Configuration()
        cfg.captureMode = isDual ? .dualChannel : .singleMic
        cfg.localDisplayName = "You"
        cfg.asrComputeUnits = asrCompute

        let pLoadStart = ProcessPowerSample.now()
        let engine = try await LiveMeetingPreviewEngine.load(config: cfg)
        let loadSec = CFAbsoluteTimeGetCurrent() - pLoadStart.wallSec
        let pStart = ProcessPowerSample.now()

        var hopTotalMs: [Double] = []
        var asrMsList: [Double] = []
        var diarMsList: [Double] = []
        var vidMsList: [Double] = []
        var rssPeak = pStart.physFootprintMB
        var labelUpdates = 0
        var lastLabelById: [String: String] = [:]
        var firstEmissionLagSec: [Double] = []

        var pos = 0
        while pos < primaryAudio.count {
            let end = min(primaryAudio.count, pos + hopSamples)
            let chunkStart = Double(pos) / 16_000.0
            let chunkEnd = Double(end) / 16_000.0
            let sysSlice = Array(primaryAudio[pos..<end])
            let t0 = CFAbsoluteTimeGetCurrent()

            let reply = await engine.ingest(
                channel: isDual ? .system : .mic,
                samples16k: sysSlice,
                chunkStartSeconds: chunkStart
            )
            var micReply: LiveMeetingPreviewEngine.ProcessReply? = nil
            if let micAudio, pos < micAudio.count {
                let mEnd = min(micAudio.count, end)
                let mSlice = Array(micAudio[pos..<mEnd])
                micReply = await engine.ingest(
                    channel: .mic,
                    samples16k: mSlice,
                    chunkStartSeconds: chunkStart,
                    systemAudioForBleed: sysSlice
                )
            }
            let elapsed = Lab.ms(t0)
            hopTotalMs.append(elapsed)
            asrMsList.append(reply.asrMs + (micReply?.asrMs ?? 0))
            diarMsList.append(reply.diarizeMs)
            if reply.voiceIDMs > 0 { vidMsList.append(reply.voiceIDMs) }

            for seg in reply.upserted + (micReply?.upserted ?? []) where !seg.isProvisional {
                if let prev = lastLabelById[seg.id] {
                    if prev != seg.speakerLabel { labelUpdates += 1 }
                } else {
                    firstEmissionLagSec.append(max(0, chunkEnd - seg.end))
                }
                lastLabelById[seg.id] = seg.speakerLabel
            }
            rssPeak = max(rssPeak, ProcessPowerSample.now().physFootprintMB)
            pos = end
        }
        _ = await engine.finishAll()
        let pEnd = ProcessPowerSample.now()
        let d = pEnd.delta(since: pStart)
        let totalComputeSec = hopTotalMs.reduce(0, +) / 1000.0
        let equivCpuPct = ((d.userMs + d.sysMs) / (audioSec * 1000.0)) * 100.0
        let stats = engine.diarizerStats
        let finalSegs = engine.currentSegments.filter { !$0.isProvisional }
        let spkLabels = Set(finalSegs.map(\.speakerLabel)).sorted()
        let totalWords = finalSegs.reduce(0) { $0 + $1.text.split(whereSeparator: \.isWhitespace).count }

        print(String(
            format: "[live-e2e] mode=%@ audio=%.1fs hop=%.1fs load=%.2fs rss=%.0f->%.0f(peak %.0f)MB hopP50=%.1fms hopP90=%.1fms asrP50=%.1fms diarP50=%.1fms vidCalls=%d vidP50=%.1fms totalCompute=%.2fs RTFx=%.1fx equivCPU=%.2f%% diarRun=%d diarSkip=%d emitLagP50=%.2fs segs=%d words=%d labelUpgrades=%d speakers=%@",
            isDual ? "dual" : "room", audioSec, hopSec, loadSec,
            pStart.physFootprintMB, pEnd.physFootprintMB, rssPeak,
            Lab.median(hopTotalMs), Lab.p90(hopTotalMs),
            Lab.median(asrMsList), Lab.median(diarMsList),
            vidMsList.count, vidMsList.isEmpty ? 0 : Lab.median(vidMsList),
            totalComputeSec, audioSec / max(1e-6, totalComputeSec), equivCpuPct,
            stats.chunksRun, stats.chunksSkippedSilence,
            firstEmissionLagSec.isEmpty ? 0 : Lab.median(firstEmissionLagSec),
            finalSegs.count, totalWords, labelUpdates, spkLabels.joined(separator: ",")))

        if let outJSON {
            struct E2EOut: Codable {
                let audioSeconds: Double
                let rtfx: Double
                let equivCpuPct: Double
                let rssStartMB: Double
                let rssEndMB: Double
                let rssPeakMB: Double
                let hopP50Ms: Double
                let hopP90Ms: Double
                let emitLagP50Sec: Double
                let diarChunksRun: Int
                let diarChunksSkipped: Int
                let segments: [MeetingSegment]
            }
            let payload = E2EOut(
                audioSeconds: audioSec,
                rtfx: audioSec / max(1e-6, totalComputeSec),
                equivCpuPct: equivCpuPct,
                rssStartMB: pStart.physFootprintMB,
                rssEndMB: pEnd.physFootprintMB,
                rssPeakMB: rssPeak,
                hopP50Ms: Lab.median(hopTotalMs),
                hopP90Ms: Lab.p90(hopTotalMs),
                emitLagP50Sec: firstEmissionLagSec.isEmpty ? 0 : Lab.median(firstEmissionLagSec),
                diarChunksRun: stats.chunksRun,
                diarChunksSkipped: stats.chunksSkippedSilence,
                segments: finalSegs
            )
            let data = try JSONEncoder().encode(payload)
            try data.write(to: URL(fileURLWithPath: outJSON), options: .atomic)
        }
    }
}

// MARK: - Ambient Power & Wakeup Benchmark (`yap-helper lab ambient-power`)

enum LabAmbientPower {
    static func run(_ args: [String]) throws {
        let mode = value(of: "--mode", in: args) ?? "dsp-idle"
        let seconds = value(of: "--seconds", in: args).flatMap(Double.init) ?? 10.0

        switch mode {
        case "dsp-idle", "dsp-fan", "dsp-speech":
            runDSPProfile(mode: mode, seconds: seconds)
        case "opt-idle", "opt-fan", "opt-speech":
            runOptimizedDSPProfile(mode: mode, seconds: seconds)
        case "hw-io":
            let frames = value(of: "--buffer-frames", in: args).flatMap(UInt32.init)
            try runHardwareIOProfile(seconds: seconds, targetBufferFrames: frames)
        case "hw-hal":
            let frames = value(of: "--buffer-frames", in: args).flatMap(UInt32.init) ?? 4096
            try runOptimizedHALProfile(seconds: seconds, targetBufferFrames: frames)
        default:
            throw NSError(domain: "LabAmbientPower", code: 1, userInfo: [NSLocalizedDescriptionKey: "unknown --mode \(mode); use dsp-idle | dsp-fan | dsp-speech | opt-idle | opt-fan | opt-speech | hw-io | hw-hal"])
        }
    }

    /// Replays N seconds of 48 kHz audio through the CURRENT Ambient drain path (resampler + TwoStageSpeechGate +
    /// AmbientRoomAwareness + AmbientSliceStateMachine) at 1x or max speed to measure exact CPU & wakeups.
    private static func runDSPProfile(mode: String, seconds: Double) {
        let sr = 48_000
        let tickSamples48k = 12_288 // 256 ms @ 48 kHz
        let ticks = max(1, Int((seconds / 0.256).rounded()))

        // Pre-generate deterministic 48 kHz test audio so generation doesn't count toward CPU.
        var rng: UInt64 = 0x9E3779B97F4A7C15
        func nextUniform() -> Float {
            rng = rng &* 6364136223846793005 &+ 1442695040888963407
            return Float(Int32(bitPattern: UInt32(truncatingIfNeeded: rng >> 32))) / Float(Int32.max)
        }
        var buffers: [[Float]] = []
        buffers.reserveCapacity(ticks)
        for t in 0..<ticks {
            var buf = [Float](repeating: 0, count: tickSamples48k)
            switch mode {
            case "dsp-idle":
                // Quiet room (~-55 dBFS pink-ish noise, RMS ~0.0018)
                for i in 0..<tickSamples48k { buf[i] = nextUniform() * 0.003 }
            case "dsp-fan":
                // Steady laptop fan / AC hum (peak ~0.06, RMS ~0.02, non-speech)
                for i in 0..<tickSamples48k {
                    let phase = Float(t * tickSamples48k + i) * 2.0 * .pi / Float(sr)
                    buf[i] = 0.025 * sinf(180 * phase) + 0.015 * sinf(360 * phase) + nextUniform() * 0.025
                }
            default:
                // Intermittent modulated speech-like signal (30% duty cycle)
                let talking = (t % 20) < 6
                for i in 0..<tickSamples48k {
                    if talking {
                        let phase = Float(t * tickSamples48k + i) * 2.0 * .pi / Float(sr)
                        let env = 0.5 + 0.5 * sinf(4.5 * phase)
                        buf[i] = env * (0.08 * sinf(220 * phase) + 0.06 * sinf(660 * phase) + 0.04 * sinf(1320 * phase)) + nextUniform() * 0.005
                    } else {
                        buf[i] = nextUniform() * 0.003
                    }
                }
            }
            buffers.append(buf)
        }

        let resampler = StreamingResampler(targetSampleRate: 16_000)
        let gate = TwoStageSpeechGate()
        let awareness = AmbientRoomAwareness()
        let sm = AmbientSliceStateMachine(config: .default, isDualChannel: false)
        var scratch16: [Float] = []
        let chunkN = TwoStageSpeechGate.chunkSamples

        let startSample = ProcessPowerSample.now()
        var cedCalls = 0
        var speechChunks = 0
        for buf in buffers {
            let s16 = resampler.process(buf, sampleRate: Double(sr))
            scratch16.append(contentsOf: s16)
            while scratch16.count >= chunkN {
                let chunk = Array(scratch16.prefix(chunkN))
                scratch16.removeFirst(chunkN)
                let d = gate.analyzeDSP(chunk)
                if d.isSpeech { speechChunks += 1 }
                if awareness.ingestLiveMicChunk(chunk) != nil { cedCalls += 1 }
                _ = sm.ingest(primary: chunk, secondaryMic: nil, stage1Awake: d.stage1Awake, isSpeech: d.isSpeech)
            }
        }
        let endSample = ProcessPowerSample.now()
        let delta = endSample.delta(since: startSample)
        let simulatedRealTimeCpuPct = ((delta.userMs + delta.sysMs) / (seconds * 1000.0)) * 100.0
        print(String(
            format: "[ambient-%@] sim=%.1fs ticks=%d cpuTime=%.1fms (user=%.1f sys=%.1f) equivRT_CPU=%.3f%% rss=%.1fMB (+%.1fMB) speechChunks=%d alerts=%d",
            mode, seconds, ticks, delta.userMs + delta.sysMs, delta.userMs, delta.sysMs,
            simulatedRealTimeCpuPct, delta.footprintMB, delta.footprintDeltaMB, speechChunks, cedCalls))
    }

    /// Opens a real MeetingMicCapture for `seconds` (optionally setting kAudioDevicePropertyBufferFrameSize)
    /// and measures exact kernel interrupt wakeups/sec, CPU %, and RSS!
    private static func runHardwareIOProfile(seconds: Double, targetBufferFrames: UInt32?) throws {
        var devID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &devID) == noErr,
              devID != kAudioObjectUnknown
        else {
            throw NSError(domain: "LabAmbientPower", code: 2, userInfo: [NSLocalizedDescriptionKey: "no default input device"])
        }

        var bufAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSize,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain)
        var origFrames: UInt32 = 512
        var u32Size = UInt32(MemoryLayout<UInt32>.size)
        AudioObjectGetPropertyData(devID, &bufAddr, 0, nil, &u32Size, &origFrames)

        var range = AudioValueRange(mMinimum: 64, mMaximum: 4096)
        var rangeSize = UInt32(MemoryLayout<AudioValueRange>.size)
        var rangeAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSizeRange,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain)
        AudioObjectGetPropertyData(devID, &rangeAddr, 0, nil, &rangeSize, &range)

        var modified = false
        if let target = targetBufferFrames {
            var clamped = UInt32(min(max(Double(target), range.mMinimum), range.mMaximum))
            if AudioObjectSetPropertyData(devID, &bufAddr, 0, nil, u32Size, &clamped) == noErr {
                modified = true
            }
        }
        defer {
            if modified {
                var restore = origFrames
                AudioObjectSetPropertyData(devID, &bufAddr, 0, nil, u32Size, &restore)
            }
        }

        var actualFrames: UInt32 = origFrames
        AudioObjectGetPropertyData(devID, &bufAddr, 0, nil, &u32Size, &actualFrames)

        let ring = SPSCFloatRingBuffer(minCapacity: 16_000 * 16)
        let cap = MeetingMicCapture(ringBuffer: ring, preferredInputDeviceID: devID, tapBufferSize: 4096)
        try cap.start()
        defer { cap.stop() }

        // Settle 1.0 s so engine startup isn't counted.
        Thread.sleep(forTimeInterval: 1.0)
        var scratch: [Float] = []
        _ = ring.drain(into: &scratch)

        let p0 = ProcessPowerSample.now()
        let endWall = CFAbsoluteTimeGetCurrent() + seconds
        var drainedSamples = 0
        while CFAbsoluteTimeGetCurrent() < endWall {
            Thread.sleep(forTimeInterval: 0.256)
            _ = ring.drain(into: &scratch)
            drainedSamples += scratch.count
        }
        let p1 = ProcessPowerSample.now()
        let d = p1.delta(since: p0)
        print(String(
            format: "[ambient-hw-io] origFrames=%u reqFrames=%@ actualFrames=%u range=[%.0f..%.0f] wall=%.2fs CPU=%.3f%% (user=%.1fms sys=%.1fms) wakeups/s=%.1f idleWakeups/s=%.1f rss=%.1fMB drained=%d",
            origFrames, targetBufferFrames.map { "\($0)" } ?? "default", actualFrames,
            range.mMinimum, range.mMaximum, d.wallSec, d.cpuPct, d.userMs, d.sysMs,
            d.wakeupsPerSec, d.idleWakeupsPerSec, d.footprintMB, drainedSamples))
    }

    /// Replays N seconds of 48 kHz audio through the OPTIMIZED AmbientRawPreGate + zero-alloc
    /// circular ring + adaptive .cpuOnly CED-Tiny path (skipping resampling/biquad/CoreML on quiet!).
    private static func runOptimizedDSPProfile(mode: String, seconds: Double) {
        let sr = 48_000
        let blockFrames = 4096 // 85.33 ms @ 48 kHz (matches AUHAL 4096-frame IO)
        let blocks = max(1, Int((seconds / (Double(blockFrames) / Double(sr))).rounded()))

        var rng: UInt64 = 0x9E3779B97F4A7C15
        func nextUniform() -> Float {
            rng = rng &* 6364136223846793005 &+ 1442695040888963407
            return Float(Int32(bitPattern: UInt32(truncatingIfNeeded: rng >> 32))) / Float(Int32.max)
        }
        var buffers: [[Float]] = []
        buffers.reserveCapacity(blocks)
        for b in 0..<blocks {
            var buf = [Float](repeating: 0, count: blockFrames)
            switch mode {
            case "opt-idle":
                for i in 0..<blockFrames { buf[i] = nextUniform() * 0.003 }
            case "opt-fan":
                for i in 0..<blockFrames {
                    let phase = Float(b * blockFrames + i) * 2.0 * .pi / Float(sr)
                    buf[i] = 0.025 * sinf(180 * phase) + 0.015 * sinf(360 * phase) + nextUniform() * 0.025
                }
            default:
                let talking = (b % 60) < 18
                for i in 0..<blockFrames {
                    if talking {
                        let phase = Float(b * blockFrames + i) * 2.0 * .pi / Float(sr)
                        let env = 0.5 + 0.5 * sinf(4.5 * phase)
                        buf[i] = env * (0.08 * sinf(220 * phase) + 0.06 * sinf(660 * phase) + 0.04 * sinf(1320 * phase)) + nextUniform() * 0.005
                    } else {
                        buf[i] = nextUniform() * 0.003
                    }
                }
            }
            buffers.append(buf)
        }

        let preGate = AmbientRawPreGate(sampleRate: Double(sr))
        let resampler = StreamingResampler(targetSampleRate: 16_000)
        let gate = TwoStageSpeechGate()
        let awareness = AmbientRoomAwareness()
        let sm = AmbientSliceStateMachine(config: .default, isDualChannel: false)
        var scratchRaw: [Float] = []
        var scratch16: [Float] = []
        let chunkN = TwoStageSpeechGate.chunkSamples
        var gateOpenBlocks = 0
        var speechChunks = 0
        var simNow = Date()

        let startSample = ProcessPowerSample.now()
        for buf in buffers {
            simNow = simNow.addingTimeInterval(Double(blockFrames) / Double(sr))
            let ev = buf.withUnsafeBufferPointer { preGate.ingest(pointer: $0.baseAddress!, count: buf.count, sampleRate: Double(sr)) }
            if ev.gateOpen {
                gateOpenBlocks += 1
                let n = preGate.drainUnread(into: &scratchRaw)
                if n > 0 {
                    let s16 = resampler.process(scratchRaw, sampleRate: Double(sr))
                    scratch16.append(contentsOf: s16)
                    while scratch16.count >= chunkN {
                        let chunk = Array(scratch16.prefix(chunkN))
                        scratch16.removeFirst(chunkN)
                        let d = gate.analyzeDSP(chunk)
                        if d.isSpeech { speechChunks += 1 }
                        _ = awareness.ingestLiveMicChunk(chunk, now: simNow)
                        _ = sm.ingest(primary: chunk, secondaryMic: nil, stage1Awake: d.stage1Awake, isSpeech: d.isSpeech)
                    }
                }
            }
        }
        awareness.unloadModelIfIdle(now: simNow.addingTimeInterval(120))
        let endSample = ProcessPowerSample.now()
        let delta = endSample.delta(since: startSample)
        let equivCpuPct = ((delta.userMs + delta.sysMs) / (seconds * 1000.0)) * 100.0
        print(String(
            format: "[ambient-%@] sim=%.1fs blocks=%d gateOpen=%d cpuTime=%.2fms (user=%.2f sys=%.2f) equivRT_CPU=%.4f%% rss=%.1fMB (+%.1fMB) speechChunks=%d cedRuns=%d",
            mode, seconds, blocks, gateOpenBlocks, delta.userMs + delta.sysMs, delta.userMs, delta.sysMs,
            equivCpuPct, delta.footprintMB, delta.footprintDeltaMB, speechChunks, awareness.cedInferenceCount))
    }

    /// Runs the real `AmbientHALCapture` (direct AUHAL + 4096-frame IO buffer + zero-timer sleep)
    /// for `seconds` and measures exact kernel wakeups/sec, CPU %, and RSS!
    private static func runOptimizedHALProfile(seconds: Double, targetBufferFrames: UInt32) throws {
        let cap = AmbientHALCapture(preferredInputDeviceID: nil, desiredBufferFrames: targetBufferFrames)
        var wakeEvents = 0
        cap.onGateAwake = { _ in wakeEvents += 1 }
        try cap.start()
        defer { cap.stop() }

        Thread.sleep(forTimeInterval: 1.0)
        let cb0 = cap.currentCallbackCount
        let p0 = ProcessPowerSample.now()
        Thread.sleep(forTimeInterval: seconds)
        let p1 = ProcessPowerSample.now()
        let cb1 = cap.currentCallbackCount
        let d = p1.delta(since: p0)
        let cbPerSec = Double(cb1 - cb0) / d.wallSec
        print(String(
            format: "[ambient-hw-hal] reqFrames=%u actualFrames=%u wall=%.2fs CPU=%.3f%% (user=%.1fms sys=%.1fms) wakeups/s=%.1f idleWakeups/s=%.1f halCallbacks/s=%.1f gateWakes=%d rss=%.1fMB",
            targetBufferFrames, cap.currentActualBufferFrames, d.wallSec, d.cpuPct, d.userMs, d.sysMs,
            d.wakeupsPerSec, d.idleWakeupsPerSec, cbPerSec, wakeEvents, d.footprintMB))
    }
}
