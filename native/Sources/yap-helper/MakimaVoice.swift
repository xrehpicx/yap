import Foundation

/// Local framed audio worker. Only the development bridge uses environment overrides.
struct MakimaVoice: Equatable {
    let python: String
    let bridge: String
    let anchors: String
    private let networkDenied: Bool

    init(caramelPython: String, bridge: String, directory: String) {
        self.python = caramelPython
        self.bridge = bridge
        self.anchors = directory
        self.networkDenied = true
    }

    init?(environment: [String: String] = ProcessInfo.processInfo.environment) {
        guard environment["YAP_MAKIMA_VOICE"] == "1",
              let python = environment["YAP_MAKIMA_PYTHON"], python.hasPrefix("/"),
              let root = environment["YAP_MAKIMA_ROOT"], root.hasPrefix("/"),
              let anchors = environment["YAP_MAKIMA_ANCHORS"], anchors.hasPrefix("/")
        else { return nil }
        let bridge = root + "/lab/lyla/native_bridge.py"
        let files = FileManager.default
        guard files.isExecutableFile(atPath: python), files.isReadableFile(atPath: bridge),
              files.isReadableFile(atPath: anchors) else { return nil }
        self.python = python
        self.bridge = bridge
        self.anchors = anchors
        self.networkDenied = false
    }

    enum Failure: Error { case invalidStream, unavailable, slowStartup }

    static func decode(_ data: Data) throws -> [Float] {
        guard !data.isEmpty, data.count <= 96000, data.count % 4 == 0 else { throw Failure.invalidStream }
        var result = [Float](repeating: 0, count: data.count / 4)
        _ = result.withUnsafeMutableBytes { data.copyBytes(to: $0) }
        guard result.allSatisfy({ $0.isFinite && abs($0) <= 1 }) else { throw Failure.invalidStream }
        return result
    }

    /// Do not commit the first syllable to the audio device until subsequent frames keep up.
    /// This estimates early throughput only. Later stalls are still possible under pressure.
    struct Startup {
        private var samples = [Float]()
        private var first: (time: TimeInterval, count: Int)?
        private var started = false

        mutating func push(_ pcm: [Float], at time: TimeInterval, rate: Float) throws -> [Float]? {
            if started { return pcm }
            samples += pcm
            guard let first else {
                first = (time, pcm.count)
                return nil
            }
            let generated = Double(samples.count - first.count) / 48000
            guard generated >= 0.60 else { return nil }
            if (time - first.time) * Double(rate) > generated {
                // Allow one slow chunk to recover before committing to the fallback.
                guard generated < 1.25 else { throw Failure.slowStartup }
                return nil
            }
            started = true
            return finish()
        }

        mutating func finish() -> [Float]? {
            guard !samples.isEmpty else { return nil }
            defer { samples = [] }
            return samples
        }
    }

    enum Playback: Equatable { case complete, fallback, interrupted, cancelled }

    /// The audio device and the fixture sink use the same startup and failure policy.
    /// Once the first buffer is accepted, restarting in another voice would repeat text.
    func play(_ text: String, rate: () -> Float,
              clock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
              schedule: ([Float], Bool) throws -> Void) async -> Playback {
        await play(requests: [text], rate: rate, clock: clock, schedule: schedule)
    }

    /// Keep a single playback boundary across phrases. A later failure must never
    /// replay an earlier phrase through the fallback voice.
    func play(requests: [String], rate: () -> Float,
              clock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
              schedule: ([Float], Bool) throws -> Void) async -> Playback {
        guard !requests.isEmpty else { return .fallback }
        var startup = Startup()
        var started = false
        func send(_ pcm: [Float]) throws {
            try Task.checkCancellation()
            try schedule(pcm, !started)
            started = true
        }
        do {
            for request in requests {
                try await synthesize(request) { samples in
                    if let ready = try startup.push(samples, at: clock(), rate: rate()) { try send(ready) }
                }
            }
            if let tail = startup.finish() { try send(tail) }
            return .complete
        } catch is CancellationError {
            return .cancelled
        } catch {
            if Task.isCancelled { return .cancelled }
            return started ? .interrupted : .fallback
        }
    }

    /// One exclusive lease at a time. The Python side exits after 30 seconds idle or pipe EOF.
    private final class Worker {
        let voice: MakimaVoice
        let process = Process()
        let input = Pipe(), output = Pipe()
        var returnedAt: TimeInterval = 0

        init(_ voice: MakimaVoice) throws {
            self.voice = voice
            let arguments = ["-I", "-B", voice.bridge, voice.anchors]
            if voice.networkDenied {
                process.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
                process.arguments = ["-p", "(version 1)(allow default)(deny network*)", voice.python] + arguments
            } else {
                process.executableURL = URL(fileURLWithPath: voice.python)
                process.arguments = arguments
            }
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
            try process.run()
        }

        deinit {
            if process.isRunning { process.terminate() }
            try? input.fileHandleForWriting.close()
            try? output.fileHandleForReading.close()
        }
    }

    private static let lock = NSLock()
    private static var idle: Worker?

    static func releaseIdleWorker() {
        lock.withLock { idle = nil }
    }

    private func checkout() throws -> Worker {
        let cached = Self.lock.withLock {
            let previous = Self.idle
            Self.idle = nil
            return previous
        }
        if let cached, cached.voice == self, cached.process.isRunning,
           ProcessInfo.processInfo.systemUptime - cached.returnedAt < 25 { return cached }
        return try Worker(self)
    }

    /// Called from Speaker's detached synthesis task. An interrupted worker is never reused.
    func synthesize(_ text: String, consume: ([Float]) throws -> Void) async throws {
        guard !text.isEmpty, text.utf8.count <= 32768 else { throw Failure.unavailable }
        try Task.checkCancellation()
        let worker = try checkout()
        let process = worker.process, input = worker.input, output = worker.output
        let timer = DispatchSource.makeTimerSource()
        timer.setEventHandler { if process.isRunning { process.terminate() } }
        timer.schedule(deadline: .now() + 30)
        timer.resume()
        defer { timer.cancel() }
        var declined = false
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let header = withUnsafeBytes(of: UInt32(text.utf8.count).littleEndian) { Data($0) }
            try input.fileHandleForWriting.write(contentsOf: header + Data(text.utf8))
            func read(_ size: Int) throws -> Data {
                var data = Data()
                while data.count < size {
                    try Task.checkCancellation()
                    guard let next = try output.fileHandleForReading.read(upToCount: size - data.count),
                          !next.isEmpty else { throw Failure.invalidStream }
                    data.append(next)
                }
                return data
            }
            var frames = 0
            while true {
                let size = try read(4).withUnsafeBytes { Int($0.loadUnaligned(as: UInt32.self)) }
                if size == 0 { break }
                guard !declined, size <= 96000, size % 4 == 0 else { throw Failure.invalidStream }
                let samples = try Self.decode(read(size))
                frames += samples.count
                guard frames <= 48000 * 1800 else { throw Failure.invalidStream }
                timer.schedule(deadline: .now() + 30)
                do {
                    try consume(samples)
                } catch Failure.slowStartup {
                    // A slow startup should not force another cold start on the next request.
                    // Abort just this utterance. Only a clean end marker allows reuse.
                    declined = true
                }
                try Task.checkCancellation()
                try input.fileHandleForWriting.write(contentsOf: Data([declined ? 0 : 1]))
            }
            guard frames > 0 else { throw Failure.unavailable }
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
        try Task.checkCancellation()
        timer.cancel()
        worker.returnedAt = ProcessInfo.processInfo.systemUptime
        Self.lock.withLock { Self.idle = worker }
        if declined { throw Failure.slowStartup }
    }
}
