import Foundation

/// Transcribes one audio file at a time in a process of its own, with the same command as
/// `yap transcribe`: a long recording then never holds up a dictation, and its memory goes back to
/// macOS when it is done. What was said comes back through a pipe and is never logged.
final class MacFileTranscriber {
    enum Failure: Error, Equatable {
        case busy, cannotStart, failed, empty
        /// A link, not a plain file, or one of Yap's own.
        case notAllowed
        /// Something was locked or forgotten meanwhile.
        case locked
    }

    private struct Answer: Decodable { let text: String }

    private let executable: URL?
    private let ownFolders: [URL]
    private var process: Process?

    /// Nothing below `ownFolders` is transcribed: recordings, clips and sealed sessions are there.
    init(executable: URL? = Bundle.main.executableURL, ownFolders: [URL] = [Paths.support]) {
        self.executable = executable
        self.ownFolders = ownFolders
    }

    var isBusy: Bool { process != nil }

    /// The file, opened once and looked at open: what was checked is what is transcribed, whatever
    /// stands under its name by then. Nil when it may not be.
    static func open(_ file: URL, outside ownFolders: [URL]) -> FileHandle? {
        guard let descriptor = NoFollowFile.openRegular(at: file) else { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        guard let path = NoFollowFile.path(of: descriptor) else { return nil }
        // A slice of Ambient waits for its transcript in the temporary folder.
        guard !path.split(separator: "/").contains(where: { $0.hasPrefix("yap-ambient-") }) else { return nil }
        for own in ownFolders {
            let folder = Darwin.open(own.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            // One that was never made has nothing in it.
            guard folder >= 0 else {
                if errno == ENOENT { continue }
                return nil
            }
            defer { close(folder) }
            guard let root = NoFollowFile.path(of: folder), !path.hasPrefix(root.hasSuffix("/") ? root : root + "/") else { return nil }
        }
        return handle
    }

    /// `completion` is called once, on the main thread, and never with a text once `pass` was taken
    /// back. Main thread.
    func transcribe(_ file: URL, pass: MacPrivacyPass, completion: @escaping (Result<String, Failure>) -> Void) {
        guard process == nil else { return completion(.failure(.busy)) }
        guard pass.isValid else { return completion(.failure(.locked)) }
        guard let executable else { return completion(.failure(.cannotStart)) }
        guard let source = Self.open(file, outside: ownFolders) else { return completion(.failure(.notAllowed)) }
        let child = Process(), output = Pipe()
        child.executableURL = executable
        // Handed over open. By name, another file could be there when the child looks.
        child.arguments = ["transcribe", "/dev/fd/0", "--no-polish"]
        child.standardInput = source
        child.standardOutput = output
        // It says there how loading goes. Nobody reads that here.
        child.standardError = FileHandle.nullDevice
        do { try child.run() } catch { return completion(.failure(.cannotStart)) }
        process = child
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let data = output.fileHandleForReading.readDataToEndOfFile()
            child.waitUntilExit()
            let result = Self.result(data, status: child.terminationStatus)
            DispatchQueue.main.async {
                if self?.process === child { self?.process = nil }
                completion(pass.isValid ? result : .failure(.locked))
            }
        }
    }

    static func result(_ data: Data, status: Int32) -> Result<String, Failure> {
        guard status == 0, let answer = try? JSONDecoder().decode(Answer.self, from: data) else { return .failure(.failed) }
        let text = answer.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? .failure(.empty) : .success(text)
    }

    func cancel() {
        process?.terminate()
    }
}
