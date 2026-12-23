import Foundation

/// Transcribes one audio file at a time in a process of its own, with the same command as
/// `yap transcribe`: a long recording then never holds up a dictation, and its memory goes back to
/// macOS when it is done. What was said comes back through a pipe and is never logged.
final class MacFileTranscriber {
    enum Failure: Error, Equatable { case busy, cannotStart, failed, empty }

    private struct Answer: Decodable { let text: String }

    private let executable: URL?
    private var process: Process?

    init(executable: URL? = Bundle.main.executableURL) {
        self.executable = executable
    }

    var isBusy: Bool { process != nil }

    /// `completion` is called once, on the main thread. Main thread.
    func transcribe(_ file: URL, completion: @escaping (Result<String, Failure>) -> Void) {
        guard process == nil else { return completion(.failure(.busy)) }
        guard let executable, file.isFileURL, file.path.hasPrefix("/") else { return completion(.failure(.cannotStart)) }
        let child = Process(), output = Pipe()
        child.executableURL = executable
        child.arguments = ["transcribe", file.path, "--no-polish"]
        child.standardInput = FileHandle.nullDevice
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
                completion(result)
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
