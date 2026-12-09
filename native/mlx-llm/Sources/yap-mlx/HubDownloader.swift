import Foundation
import MLXLMCommon
import YapMLXCore

/// Downloads Hugging Face snapshots into Yap's own cache (`<cache-dir>/<org>/<name>/`) with byte-level
/// progress, and serves later loads straight from disk (fully offline once `.yap-complete` exists).
struct HubDownloader: MLXLMCommon.Downloader {
    let cacheDir: URL

    static var endpoint: URL {
        if let raw = ProcessInfo.processInfo.environment["HF_ENDPOINT"], let url = URL(string: raw) { return url }
        return URL(string: "https://huggingface.co")!
    }

    struct RemoteFile: Decodable {
        let type: String
        let path: String
        let size: Int64?
        let lfs: LFS?

        struct LFS: Decodable { let size: Int64? }

        var byteCount: Int64 { lfs?.size ?? size ?? 0 }
    }

    enum DownloadError: LocalizedError {
        case invalidRepoID(String)
        case http(Int, String)
        case unsafePath(String)
        case noFiles(String)

        var errorDescription: String? {
            switch self {
            case .invalidRepoID(let id): return "Invalid model id \(id)"
            case .http(let status, let what): return "HTTP \(status) downloading \(what)"
            case .unsafePath(let path): return "Refusing unsafe file path \(path)"
            case .noFiles(let id): return "No model files found for \(id)"
            }
        }
    }

    func download(
        id: String,
        revision: String?,
        matching patterns: [String],
        useLatest: Bool,
        progressHandler: @Sendable @escaping (Progress) -> Void
    ) async throws -> URL {
        guard CLIOptions.isValidRepoID(id) else { throw DownloadError.invalidRepoID(id) }
        let directory = ModelCacheLayout.directory(for: id, in: cacheDir)
        let marker = directory.appendingPathComponent(ModelCacheLayout.completeMarker)
        let fm = FileManager.default
        if !useLatest, fm.fileExists(atPath: marker.path) {
            let progress = Progress(totalUnitCount: 1)
            progress.completedUnitCount = 1
            progressHandler(progress)
            return directory
        }

        let revision = revision ?? "main"
        let files = try await listFiles(id: id, revision: revision)
            .filter { $0.type == "file" && SnapshotPatterns.matches($0.path, patterns: patterns) }
        guard !files.isEmpty else { throw DownloadError.noFiles(id) }
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)

        let total = max(1, files.reduce(Int64(0)) { $0 + $1.byteCount })
        let tracker = ByteProgress(total: total, handler: progressHandler)
        for file in files {
            try Task.checkCancellation()
            guard !file.path.hasPrefix("/"), !file.path.split(separator: "/").contains("..") else {
                throw DownloadError.unsafePath(file.path)
            }
            let destination = directory.appendingPathComponent(file.path)
            if let attrs = try? fm.attributesOfItem(atPath: destination.path),
                let size = attrs[.size] as? NSNumber, file.byteCount > 0, size.int64Value == file.byteCount
            {
                tracker.finish(file: file.path, bytes: file.byteCount)
                continue
            }
            try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            var components = URLComponents(url: Self.endpoint, resolvingAgainstBaseURL: false)!
            components.path = "/\(id)/resolve/\(revision)/\(file.path)"
            guard let url = components.url else { throw DownloadError.unsafePath(file.path) }
            try await FileDownload.fetch(url, to: destination) { written in
                tracker.update(file: file.path, bytes: written)
            }
            tracker.finish(file: file.path, bytes: file.byteCount)
        }
        let manifest: [String: Any] = [
            "id": id, "revision": revision, "files": files.map(\.path), "bytes": total,
            "downloaded": ISO8601DateFormatter().string(from: Date()),
        ]
        try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys])
            .write(to: marker, options: .atomic)
        return directory
    }

    private func listFiles(id: String, revision: String) async throws -> [RemoteFile] {
        var components = URLComponents(url: Self.endpoint, resolvingAgainstBaseURL: false)!
        components.path = "/api/models/\(id)/tree/\(revision)"
        components.queryItems = [URLQueryItem(name: "recursive", value: "true")]
        var request = URLRequest(url: components.url!)
        request.timeoutInterval = 30
        Self.authorize(&request)
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw DownloadError.http(http.statusCode, "\(id) file list")
        }
        return try JSONDecoder().decode([RemoteFile].self, from: data)
    }

    static func authorize(_ request: inout URLRequest) {
        let env = ProcessInfo.processInfo.environment
        if let token = env["HF_TOKEN"] ?? env["HUGGING_FACE_HUB_TOKEN"], !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
    }
}

/// Aggregates per-file byte counts into one `Progress` for the whole snapshot.
final class ByteProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var perFile: [String: Int64] = [:]
    private let total: Int64
    private let handler: @Sendable (Progress) -> Void

    init(total: Int64, handler: @escaping @Sendable (Progress) -> Void) {
        self.total = total
        self.handler = handler
    }

    func update(file: String, bytes: Int64) {
        lock.lock()
        perFile[file] = bytes
        let done = perFile.values.reduce(0, +)
        lock.unlock()
        let progress = Progress(totalUnitCount: total)
        progress.completedUnitCount = min(total, done)
        handler(progress)
    }

    func finish(file: String, bytes: Int64) {
        update(file: file, bytes: bytes)
    }
}

/// One file download with `didWriteData` progress, written atomically to its destination.
final class FileDownload: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let destination: URL
    private let onProgress: @Sendable (Int64) -> Void
    private var continuation: CheckedContinuation<Void, Error>?
    private var moveError: Error?
    private let lock = NSLock()

    private init(destination: URL, onProgress: @escaping @Sendable (Int64) -> Void) {
        self.destination = destination
        self.onProgress = onProgress
    }

    static func fetch(_ url: URL, to destination: URL, onProgress: @escaping @Sendable (Int64) -> Void) async throws {
        let delegate = FileDownload(destination: destination, onProgress: onProgress)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 6 * 60 * 60
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: url)
        HubDownloader.authorize(&request)
        let task = session.downloadTask(with: request)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                delegate.lock.lock()
                delegate.continuation = continuation
                delegate.lock.unlock()
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    private func complete(_ result: Result<Void, Error>) {
        lock.lock()
        let c = continuation
        continuation = nil
        lock.unlock()
        c?.resume(with: result)
    }

    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64
    ) {
        onProgress(totalBytesWritten)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            moveError = HubDownloader.DownloadError.http(http.statusCode, destination.lastPathComponent)
            return
        }
        do {
            let fm = FileManager.default
            let partial = destination.appendingPathExtension("partial")
            try? fm.removeItem(at: partial)
            try fm.moveItem(at: location, to: partial)
            if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
            try fm.moveItem(at: partial, to: destination)
        } catch {
            moveError = error
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            complete(.failure(error))
        } else if let moveError {
            complete(.failure(moveError))
        } else {
            complete(.success(()))
        }
    }
}
