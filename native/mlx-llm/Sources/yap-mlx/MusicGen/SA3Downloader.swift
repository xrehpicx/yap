import Foundation
import YapMLXCore

/// Downloads ONLY the 3 text-to-music safetensors (~1.05 GB total) from
/// `aufklarer/Stable-Audio-3-DiT-Small-Music-MLX-4bit` (`same_s_encoder` is skipped).
/// Writes each file to `<dest>.part` and atomically renames to `<dest>` on completion.
struct SA3Downloader: Sendable {
    let paths: SA3BundlePaths
    let repoID: String
    let revision: String

    init(
        cacheDir: URL = SA3BundlePaths.defaultCacheDir,
        repoID: String = SA3BundlePaths.defaultRepoID,
        revision: String = "main"
    ) {
        self.paths = SA3BundlePaths(root: cacheDir)
        self.repoID = repoID
        self.revision = revision
    }

    var isCached: Bool { paths.isCached() }
    var cachedSizeBytes: Int64 { paths.cachedSizeBytes() }
    var status: MusicModelStatus { paths.status() }

    func deleteCache() throws {
        try paths.deleteCache()
    }

    /// Ensures all 3 text-to-music safetensors exist in `paths.root`, downloading any missing or
    /// mismatched files with byte-level progress reporting.
    func ensureDownloaded(
        progressHandler: (@Sendable (_ completedBytes: Int64, _ totalBytes: Int64) -> Void)? = nil
    ) async throws -> SA3BundlePaths {
        let fm = FileManager.default
        let totalBytes = SA3BundlePaths.expectedTotalBytes

        if paths.isCached(fileManager: fm) {
            progressHandler?(totalBytes, totalBytes)
            return paths
        }

        try fm.createDirectory(at: paths.root, withIntermediateDirectories: true)

        let tracker = SA3ByteProgress(total: totalBytes) { done, total in
            progressHandler?(done, total)
        }

        for spec in SA3BundlePaths.requiredComponents {
            try Task.checkCancellation()
            let destination = paths.root.appendingPathComponent(spec.relativePath)

            // Skip files already completely downloaded (supports resuming interrupted downloads).
            if let attrs = try? fm.attributesOfItem(atPath: destination.path),
               let size = attrs[.size] as? NSNumber,
               size.int64Value == spec.expectedBytes
            {
                tracker.finish(file: spec.relativePath, bytes: spec.expectedBytes)
                continue
            }

            try fm.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true)

            var components = URLComponents(url: HubDownloader.endpoint, resolvingAgainstBaseURL: false)!
            components.path = "/\(repoID)/resolve/\(revision)/\(spec.relativePath)"
            guard let url = components.url else {
                throw SA3Error.downloadFailed("Invalid download URL for \(spec.relativePath)")
            }

            try await SA3AtomicFileDownload.fetch(url, to: destination) { written in
                tracker.update(file: spec.relativePath, bytes: min(written, spec.expectedBytes))
            }
            tracker.finish(file: spec.relativePath, bytes: spec.expectedBytes)
        }

        return paths
    }
}

private final class SA3ByteProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var perFile: [String: Int64] = [:]
    private let total: Int64
    private let handler: @Sendable (Int64, Int64) -> Void

    init(total: Int64, handler: @escaping @Sendable (Int64, Int64) -> Void) {
        self.total = max(1, total)
        self.handler = handler
    }

    func update(file: String, bytes: Int64) {
        lock.lock()
        perFile[file] = bytes
        let done = min(total, perFile.values.reduce(0, +))
        lock.unlock()
        handler(done, total)
    }

    func finish(file: String, bytes: Int64) {
        update(file: file, bytes: bytes)
    }
}

/// Streams a single file to `<destination>.part` and atomically renames to `<destination>` on HTTP 2xx.
private final class SA3AtomicFileDownload: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let destination: URL
    private let onProgress: @Sendable (Int64) -> Void
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var moveError: Error?

    private init(destination: URL, onProgress: @escaping @Sendable (Int64) -> Void) {
        self.destination = destination
        self.onProgress = onProgress
    }

    static func fetch(
        _ url: URL,
        to destination: URL,
        onProgress: @escaping @Sendable (Int64) -> Void
    ) async throws {
        let delegate = SA3AtomicFileDownload(destination: destination, onProgress: onProgress)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 6 * 60 * 60
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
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
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        onProgress(totalBytesWritten)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            moveError = SA3Error.downloadFailed("HTTP \(http.statusCode) downloading \(destination.lastPathComponent)")
            return
        }
        do {
            let fm = FileManager.default
            let partURL = destination.appendingPathExtension("part")
            try? fm.removeItem(at: partURL)
            try fm.moveItem(at: location, to: partURL)
            if fm.fileExists(atPath: destination.path) {
                try fm.removeItem(at: destination)
            }
            try fm.moveItem(at: partURL, to: destination)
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
