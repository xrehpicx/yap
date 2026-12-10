import Darwin
import Foundation
import YapMLXCore

// yap-mlx: Yap's on-device MLX language model helper. See `CLIOptions.usage`.

setvbuf(stdout, nil, _IOLBF, 0)

func emit(_ line: String) {
    FileHandle.standardOutput.write(Data((line + "\n").utf8))
}

func fail(_ message: String, code: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data("yap-mlx: \(message)\n".utf8))
    exit(code)
}

let options: CLIOptions
do {
    options = try CLIOptions.parse(Array(CommandLine.arguments.dropFirst()))
} catch {
    FileHandle.standardError.write(Data("yap-mlx: \(error)\n\n\(CLIOptions.usage)\n".utf8))
    exit(64)
}
if options.showHelp {
    print(CLIOptions.usage)
    exit(0)
}
if options.showVersion {
    print("yap-mlx \(CLIOptions.version)")
    exit(0)
}

if let parent = options.parentPID {
    if kill(parent, 0) != 0 && errno == ESRCH { exit(0) }
    let source = DispatchSource.makeProcessSource(identifier: parent, eventMask: .exit, queue: .main)
    source.setEventHandler { exit(0) }
    source.resume()
    ParentWatch.source = source
}

enum ParentWatch {
    nonisolated(unsafe) static var source: DispatchSourceProcess?
}

/// MLX looks for `mlx.metallib` beside the executable first, then `Resources/mlx.metallib`, then a
/// SwiftPM `mlx-swift_Cmlx.bundle`. Check up front so a broken bundle fails with a clear message
/// instead of a C++ abort on the first GPU call.
func metallibAvailable() -> Bool {
    let fm = FileManager.default
    let exe = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])).resolvingSymlinksInPath()
    let dir = exe.deletingLastPathComponent()
    var candidates = [
        dir.appendingPathComponent("mlx.metallib"),
        dir.appendingPathComponent("Resources/mlx.metallib"),
        dir.appendingPathComponent("mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib"),
        dir.appendingPathComponent("mlx-swift_Cmlx.bundle/default.metallib"),
    ]
    if let resources = Bundle.main.resourceURL {
        candidates.append(resources.appendingPathComponent("mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib"))
    }
    return candidates.contains { fm.fileExists(atPath: $0.path) }
}

if options.musicStatus {
    let status = SA3Downloader(cacheDir: options.musicCacheDir).status
    emit(String(decoding: status.jsonData, as: UTF8.self))
    exit(0)
}

if options.deleteMusic {
    let downloader = SA3Downloader(cacheDir: options.musicCacheDir)
    do {
        try downloader.deleteCache()
        emit(String(decoding: downloader.status.jsonData, as: UTF8.self))
        exit(0)
    } catch {
        fail("failed to delete music cache: \(error.localizedDescription)", code: 1)
    }
}

if options.imageStatus {
    let status = Flux2Downloader(cacheDir: options.imageCacheDir).status
    emit(String(decoding: status.jsonData, as: UTF8.self))
    exit(0)
}

if options.deleteImage {
    let downloader = Flux2Downloader(cacheDir: options.imageCacheDir)
    do {
        try downloader.deleteCache()
        emit(String(decoding: downloader.status.jsonData, as: UTF8.self))
        exit(0)
    } catch {
        fail("failed to delete image cache: \(error.localizedDescription)", code: 1)
    }
}

if options.downloadImage {
    let cacheDir = options.imageCacheDir
    Task {
        let downloader = Flux2Downloader(cacheDir: cacheDir)
        let throttle = Throttle(interval: 0.25)
        let modelID = Flux2BundlePaths.defaultRepoID
        do {
            let root = try await downloader.ensureDownloaded { done, total in
                if throttle.shouldEmit(final: done >= total) {
                    emit(DownloadEvent.progress(model: modelID, completedBytes: done, totalBytes: total).jsonLine)
                }
            }
            emit(DownloadEvent.done(model: modelID, path: root.path).jsonLine)
            exit(0)
        } catch {
            emit(DownloadEvent.failed(model: modelID, message: error.localizedDescription).jsonLine)
            exit(1)
        }
    }
    dispatchMain()
}

if options.downloadMusic {
    let cacheDir = options.musicCacheDir
    Task {
        let downloader = SA3Downloader(cacheDir: cacheDir)
        let throttle = Throttle(interval: 0.25)
        let modelID = SA3BundlePaths.defaultRepoID
        do {
            let paths = try await downloader.ensureDownloaded { done, total in
                if throttle.shouldEmit(final: done >= total) {
                    emit(DownloadEvent.progress(model: modelID, completedBytes: done, totalBytes: total).jsonLine)
                }
            }
            emit(DownloadEvent.done(model: modelID, path: paths.root.path).jsonLine)
            exit(0)
        } catch {
            emit(DownloadEvent.failed(model: modelID, message: error.localizedDescription).jsonLine)
            exit(1)
        }
    }
    dispatchMain()
}

if options.downloadOnly {
    let model = options.model
    Task {
        let downloader = HubDownloader(cacheDir: options.cacheDir)
        let throttle = Throttle(interval: 0.25)
        do {
            let url = try await downloader.download(
                id: model, revision: nil, matching: ["*.safetensors", "*.json", "*.jinja"], useLatest: false
            ) { progress in
                let total = progress.totalUnitCount
                let done = progress.completedUnitCount
                if throttle.shouldEmit(final: done >= total) {
                    emit(DownloadEvent.progress(model: model, completedBytes: done, totalBytes: total).jsonLine)
                }
            }
            emit(DownloadEvent.done(model: model, path: url.path).jsonLine)
            exit(0)
        } catch {
            emit(DownloadEvent.failed(model: model, message: error.localizedDescription).jsonLine)
            exit(1)
        }
    }
    dispatchMain()
}

guard metallibAvailable() else {
    fail("mlx.metallib not found next to the executable; rebuild with scripts/build-native.mjs", code: 3)
}

if let prompt = options.generateMusicPrompt {
    let outputURL = options.outputPath ?? URL(fileURLWithPath: "/tmp/sa3-output.wav")
    let request = MusicGenerationRequest(
        prompt: prompt,
        seconds: options.musicSeconds,
        seed: options.musicSeed,
        steps: options.musicSteps,
        cfgScale: options.musicCFGScale)
    let musicCacheDir = options.musicCacheDir
    Task {
        let engine = SA3MusicEngine(cacheDir: musicCacheDir)
        do {
            let result = try await engine.generate(request)
            let parent = outputURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            try result.wavData.write(to: outputURL, options: .atomic)
            let durationRounded = (result.durationSeconds * 1000.0).rounded() / 1000.0
            let rmsRounded = (result.rmsDB * 100.0).rounded() / 100.0
            let peakRounded = (result.peakLinear * 10000.0).rounded() / 10000.0
            let genRounded = (result.generationSeconds * 1000.0).rounded() / 1000.0
            let payload: [String: Any] = [
                "status": "ok",
                "output": outputURL.path,
                "duration_seconds": durationRounded,
                "rms_db": rmsRounded,
                "peak_linear": peakRounded,
                "gen_seconds": genRounded,
                "seed": result.seed,
                "bytes": result.wavData.count,
            ]
            let summary = ChatAPI.json(payload)
            emit(String(decoding: summary, as: UTF8.self))
            exit(0)
        } catch {
            fail("music generation failed: \(error.localizedDescription)", code: 1)
        }
    }
    dispatchMain()
}

if options.serveImage {
    signal(SIGPIPE, SIG_IGN)
    for sig in [SIGTERM, SIGINT] {
        signal(sig, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        source.setEventHandler { exit(0) }
        source.resume()
        ServeImageSignals.all.append(source)
    }

    let downloader = Flux2Downloader(cacheDir: options.imageCacheDir)
    guard let resolvedModelDir = downloader.resolveExistingModelDir(overridePath: options.imageModelPath?.path) else {
        fail("FLUX.2-Klein-4B-4bit model directory not found", code: 1)
    }

    Task {
        let pipeline: Flux2WarmPipeline
        do {
            pipeline = try await Flux2WarmPipeline.load(modelDir: resolvedModelDir)
        } catch {
            fail("failed to load FLUX.2-Klein-4B-4bit: \(error.localizedDescription)", code: 1)
        }

        let loadRounded = (pipeline.loadSeconds * 1000.0).rounded() / 1000.0
        emit(String(decoding: ChatAPI.json([
            "ready": true,
            "load_seconds": loadRounded,
        ]), as: UTF8.self))

        await Task.detached(priority: .userInitiated) {
            while let rawLine = readLine(strippingNewline: true) {
                let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                if line.isEmpty { continue }
                do {
                    let req = try ImageServeRequest.decodeLine(line)
                    if req.quit {
                        exit(0)
                    }
                    let result = try pipeline.render(req)
                    let payload: [String: Any] = [
                        "ok": true,
                        "seconds": (result.generationSeconds * 1000.0).rounded() / 1000.0,
                        "peak_gb": (result.peakMemoryGB * 100.0).rounded() / 100.0,
                        "seed": result.seed,
                        "sanitized_prompt": result.sanitizedPrompt,
                        "output": result.savedPath ?? req.output,
                    ]
                    emit(String(decoding: ChatAPI.json(payload), as: UTF8.self))
                } catch {
                    let payload: [String: Any] = [
                        "ok": false,
                        "error": error.localizedDescription,
                    ]
                    emit(String(decoding: ChatAPI.json(payload), as: UTF8.self))
                }
            }
            exit(0)
        }.value
    }
    dispatchMain()
}

enum ServeImageSignals {
    nonisolated(unsafe) static var all: [DispatchSourceSignal] = []
}

if options.generateImage, let prompt = options.imagePrompt {
    let outputURL = options.outputPath ?? URL(fileURLWithPath: "/tmp/flux2-output.png")
    let request = ImageGenerationRequest(
        prompt: prompt,
        width: options.imageWidth,
        height: options.imageHeight,
        steps: options.imageSteps,
        seed: options.imageSeed,
        modelPath: options.imageModelPath?.path,
        outputPath: outputURL.path,
        responseFormat: "path")
    let imageCacheDir = options.imageCacheDir
    Task {
        let engine = Flux2ImageEngine(cacheDir: imageCacheDir)
        do {
            let result = try await engine.generate(request)
            let payload: [String: Any] = [
                "status": "ok",
                "output": result.savedPath ?? outputURL.path,
                "width": result.width,
                "height": result.height,
                "steps": result.steps,
                "seed": result.seed,
                "gen_seconds": (result.generationSeconds * 1000.0).rounded() / 1000.0,
                "peak_mem_gb": (result.peakMemoryGB * 100.0).rounded() / 100.0,
                "bytes": result.pngData.count,
                "sanitized_prompt": result.sanitizedPrompt,
            ]
            emit(String(decoding: ChatAPI.json(payload), as: UTF8.self))
            exit(0)
        } catch {
            fail("image generation failed: \(error.localizedDescription)", code: 1)
        }
    }
    dispatchMain()
}

let activity = ActivityTracker()
let engine = MLXEngine(modelID: options.model, cacheDir: options.cacheDir)
let musicEngine = SA3MusicEngine(cacheDir: options.musicCacheDir)
let imageEngine = Flux2ImageEngine(cacheDir: options.imageCacheDir)
let server = LoopbackServer(engine: engine, musicEngine: musicEngine, imageEngine: imageEngine, activity: activity)

signal(SIGPIPE, SIG_IGN)
for sig in [SIGTERM, SIGINT] {
    signal(sig, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    source.setEventHandler { exit(0) }
    source.resume()
    SignalSources.all.append(source)
}

enum SignalSources {
    nonisolated(unsafe) static var all: [DispatchSourceSignal] = []
}

Task {
    do {
        let port = try await server.start(port: options.port)
        emit("READY 127.0.0.1:\(port)")
    } catch {
        fail("could not listen on 127.0.0.1:\(options.port): \(error)", code: 2)
    }
    guard options.idleTimeout > 0 else { return }
    let check = min(15, max(1, options.idleTimeout / 4))
    while true {
        try? await Task.sleep(for: .seconds(check))
        if activity.isIdle(for: options.idleTimeout) {
            FileHandle.standardError.write(Data("yap-mlx: idle for \(Int(options.idleTimeout)) s, exiting\n".utf8))
            await engine.unload()
            exit(0)
        }
    }
}

dispatchMain()

/// Rate-limits progress lines to a few per second (always lets the final one through).
final class Throttle: @unchecked Sendable {
    private let lock = NSLock()
    private let interval: TimeInterval
    private var last = Date.distantPast

    init(interval: TimeInterval) { self.interval = interval }

    func shouldEmit(final: Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let now = Date()
        guard final || now.timeIntervalSince(last) >= interval else { return false }
        last = now
        return true
    }
}
