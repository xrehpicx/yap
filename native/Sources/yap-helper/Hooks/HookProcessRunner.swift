import Darwin
import Foundation

struct HookProcessRequest: Sendable {
    var command: String
    var workingDirectory: String
    var environment: [String: String]
    var stdin: Data
    var timeoutSeconds: Double
    /// Grace period between `SIGTERM` and `SIGKILL` to the whole process group.
    var killGraceSeconds: Double = 2
    /// Max bytes kept from stdout / stderr.
    var snippetBytes: Int = 2048
    /// Max bytes kept from the end of stdout for the response line.
    var tailBytes: Int = 8192
}

struct HookProcessResult: Equatable, Sendable {
    var exitCode: Int32?
    var terminatingSignal: Int32?
    var timedOut: Bool
    var durationMs: Int
    var stdout: String
    var stderr: String
    var stdoutTruncated: Bool
    var launchError: String?
    /// The last `HookProcessRequest.tailBytes` of stdout, where a `{"yap": 1, …}` response lives.
    var stdoutTail: String = ""
}

protocol HookProcessRunning: Sendable {
    /// Blocks until the command exits or is killed. Never call on the main thread.
    func run(_ request: HookProcessRequest) -> HookProcessResult
}

/// Runs hook commands with `posix_spawn` (not `Process`):
/// - the child leads its own process group (`POSIX_SPAWN_SETPGROUP`), so a timeout can kill every
///   grandchild with `kill(-pgid, …)`;
/// - when the private `responsibility_spawnattrs_setdisclaim` exists, the child disclaims Yap's TCC
///   responsibility so it does not inherit Yap's Microphone / Accessibility grants;
/// - stdin comes from a temp file and stdout/stderr go to temp files (mode 0600), so there are no
///   pipes to deadlock on, no `SIGPIPE`, and a backgrounded grandchild can never hang the reader;
/// - only fds 0–2 are inherited (`POSIX_SPAWN_CLOEXEC_DEFAULT`), and signal dispositions/mask are
///   reset so the child does not inherit Yap's ignored `SIGPIPE`.
struct PosixHookProcessRunner: HookProcessRunning {
    static let shared = PosixHookProcessRunner()

    private typealias DisclaimFn = @convention(c) (UnsafeMutablePointer<posix_spawnattr_t?>, Int32) -> Int32

    private static let disclaim: DisclaimFn? = {
        guard let handle = dlopen(nil, RTLD_NOW),
              let sym = dlsym(handle, "responsibility_spawnattrs_setdisclaim")
        else { return nil }
        return unsafeBitCast(sym, to: DisclaimFn.self)
    }()

    static var canDisclaimResponsibility: Bool { disclaim != nil }

    static var scratchDirectory: URL {
        URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true).appendingPathComponent("yap-hooks", isDirectory: true)
    }

    func run(_ request: HookProcessRequest) -> HookProcessResult {
        let started = DispatchTime.now()
        func elapsedMs() -> Int { Int((DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1_000_000) }
        func failure(_ message: String) -> HookProcessResult {
            HookProcessResult(
                exitCode: nil, terminatingSignal: nil, timedOut: false, durationMs: elapsedMs(), stdout: "",
                stderr: "", stdoutTruncated: false, launchError: message)
        }

        let dir = Self.scratchDirectory
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let runId = UUID().uuidString
        let inPath = dir.appendingPathComponent("\(runId).in").path
        let outPath = dir.appendingPathComponent("\(runId).out").path
        let errPath = dir.appendingPathComponent("\(runId).err").path
        defer {
            unlink(inPath)
            unlink(outPath)
            unlink(errPath)
        }
        do {
            try AtomicFileWriter.write(request.stdin, to: URL(fileURLWithPath: inPath), mode: 0o600)
        } catch {
            return failure("could not stage stdin: \(error.localizedDescription)")
        }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, inPath, O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, outPath, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        posix_spawn_file_actions_addopen(&actions, 2, errPath, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        var isDir: ObjCBool = false
        let cwd = FileManager.default.fileExists(atPath: request.workingDirectory, isDirectory: &isDir) && isDir.boolValue
            ? request.workingDirectory : Paths.home.path
        posix_spawn_file_actions_addchdir_np(&actions, cwd)

        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        let flags = Int32(POSIX_SPAWN_SETPGROUP) | Int32(POSIX_SPAWN_SETSIGDEF) | Int32(POSIX_SPAWN_SETSIGMASK)
            | Int32(POSIX_SPAWN_CLOEXEC_DEFAULT)
        posix_spawnattr_setflags(&attr, Int16(truncatingIfNeeded: flags))
        posix_spawnattr_setpgroup(&attr, 0)
        var defaults = sigset_t()
        sigemptyset(&defaults)
        for sig in [SIGPIPE, SIGINT, SIGTERM, SIGHUP, SIGQUIT, SIGUSR1, SIGUSR2, SIGCHLD] { sigaddset(&defaults, sig) }
        posix_spawnattr_setsigdefault(&attr, &defaults)
        var emptyMask = sigset_t()
        sigemptyset(&emptyMask)
        posix_spawnattr_setsigmask(&attr, &emptyMask)
        if let disclaim = Self.disclaim {
            _ = disclaim(&attr, 1)
        }

        let argv: [String] = ["/bin/sh", "-c", request.command]
        let envp: [String] = request.environment.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
        var pid: pid_t = 0
        let spawnStatus = withCStrings(argv) { cArgv in
            withCStrings(envp) { cEnv in
                posix_spawn(&pid, "/bin/sh", &actions, &attr, cArgv, cEnv)
            }
        }
        guard spawnStatus == 0 else {
            return failure("posix_spawn failed: \(String(cString: strerror(spawnStatus)))")
        }

        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(max(0.05, request.timeoutSeconds) * 1_000_000_000)
        var status: Int32 = 0
        var reaped = false
        var timedOut = false
        var pollNs: UInt64 = 2_000_000
        while true {
            let r = waitpid(pid, &status, WNOHANG)
            if r == pid {
                reaped = true
                break
            }
            if r < 0 && errno != EINTR { break }
            if DispatchTime.now().uptimeNanoseconds >= deadline {
                timedOut = true
                break
            }
            usleep(useconds_t(pollNs / 1000))
            pollNs = min(pollNs * 2, 100_000_000)
        }
        if timedOut {
            kill(-pid, SIGTERM)
            kill(pid, SIGTERM)
            let graceDeadline = DispatchTime.now().uptimeNanoseconds + UInt64(request.killGraceSeconds * 1_000_000_000)
            while DispatchTime.now().uptimeNanoseconds < graceDeadline {
                if waitpid(pid, &status, WNOHANG) == pid {
                    reaped = true
                    break
                }
                usleep(20_000)
            }
            // Whatever is left in the group (including backgrounded grandchildren) goes now.
            kill(-pid, SIGKILL)
            if !reaped {
                kill(pid, SIGKILL)
                while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
                reaped = true
            }
        }

        var exitCode: Int32?
        var termSignal: Int32?
        if reaped {
            let low = status & 0x7f
            if low == 0 {
                exitCode = (status >> 8) & 0xff
            } else if low != 0x7f {
                termSignal = low
            }
        }
        let (out, outTruncated) = Self.readSnippet(outPath, limit: request.snippetBytes, fromEnd: false)
        let (err, _) = Self.readSnippet(errPath, limit: request.snippetBytes, fromEnd: true)
        let tail = outTruncated ? Self.readSnippet(outPath, limit: request.tailBytes, fromEnd: true).0 : out
        return HookProcessResult(
            exitCode: exitCode, terminatingSignal: termSignal, timedOut: timedOut, durationMs: elapsedMs(),
            stdout: out, stderr: err, stdoutTruncated: outTruncated, launchError: nil, stdoutTail: tail)
    }

    /// Reads at most `limit` bytes (head or tail) and trims to a whole UTF-8 boundary.
    static func readSnippet(_ path: String, limit: Int, fromEnd: Bool) -> (String, Bool) {
        guard let handle = FileHandle(forReadingAtPath: path) else { return ("", false) }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let truncated = size > UInt64(limit)
        let start: UInt64 = fromEnd && truncated ? size - UInt64(limit) : 0
        try? handle.seek(toOffset: start)
        let data = (try? handle.read(upToCount: limit)) ?? Data()
        var text = String(decoding: data, as: UTF8.self)
        // Drop a replacement char produced by a cut multi-byte sequence at either edge.
        while text.hasSuffix("\u{FFFD}") { text.removeLast() }
        while text.hasPrefix("\u{FFFD}") { text.removeFirst() }
        if truncated { text = fromEnd ? "…" + text : text + "…" }
        return (text, truncated)
    }
}

/// Builds a NULL-terminated C string array valid for the duration of `body`.
private func withCStrings<R>(_ strings: [String], _ body: (UnsafePointer<UnsafeMutablePointer<CChar>?>) -> R) -> R {
    var pointers: [UnsafeMutablePointer<CChar>?] = strings.map { strdup($0) }
    pointers.append(nil)
    defer { for p in pointers { free(p) } }
    return pointers.withUnsafeBufferPointer { body($0.baseAddress!) }
}
