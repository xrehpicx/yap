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

let activity = ActivityTracker()
let engine = MLXEngine(modelID: options.model, cacheDir: options.cacheDir)
let server = LoopbackServer(engine: engine, activity: activity)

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
