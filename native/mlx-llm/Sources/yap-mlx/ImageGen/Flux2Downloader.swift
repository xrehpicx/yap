import Foundation
import YapMLXCore

/// Downloads `mlx-community/FLUX.2-Klein-4B-4bit` (~4.6 GB, Apache 2.0) into
/// `~/Library/Application Support/yap/models/flux2-klein-4b-4bit/` with atomic `.part` renames
/// and resumable byte-level progress. Also reuses an existing complete HF Hub snapshot when present.
struct Flux2Downloader: Sendable {
    let paths: Flux2BundlePaths
    let repoID: String
    let revision: String

    init(
        cacheDir: URL = Flux2BundlePaths.defaultCacheDir,
        repoID: String = Flux2BundlePaths.defaultRepoID,
        revision: String = "main"
    ) {
        self.paths = Flux2BundlePaths(root: cacheDir)
        self.repoID = repoID
        self.revision = revision
    }

    var isCached: Bool { paths.isCached() }
    var status: ImageModelStatus { paths.status() }

    func deleteCache() throws {
        try paths.deleteCache()
    }

    /// Resolves the ready model directory without downloading, returning `nil` if not yet downloaded.
    func resolveExistingModelDir(overridePath: String? = nil) -> URL? {
        if let overridePath, !overridePath.isEmpty {
            let expanded = (overridePath as NSString).expandingTildeInPath
            let url = URL(fileURLWithPath: expanded, isDirectory: true)
            let candidate = Flux2BundlePaths(root: url)
            if candidate.isCachedLocally() {
                return url
            }
            return nil
        }
        return paths.resolvedRoot(allowHuggingFaceFallback: true)
    }

    /// Ensures all FLUX.2-Klein-4B-4bit files exist on disk (or reuses an existing complete HF snapshot).
    func ensureDownloaded(
        progressHandler: (@Sendable (_ completedBytes: Int64, _ totalBytes: Int64) -> Void)? = nil
    ) async throws -> URL {
        let fm = FileManager.default
        let totalBytes = Flux2BundlePaths.expectedTotalBytes

        if let existing = paths.resolvedRoot(allowHuggingFaceFallback: true, fileManager: fm) {
            progressHandler?(totalBytes, totalBytes)
            return existing
        }

        try fm.createDirectory(at: paths.root, withIntermediateDirectories: true)

        let tracker = Flux2ByteProgress(total: totalBytes) { done, total in
            progressHandler?(done, total)
        }

        for spec in Flux2BundlePaths.requiredComponents {
            try Task.checkCancellation()
            let destination = paths.root.appendingPathComponent(spec.relativePath)

            if let attrs = try? fm.attributesOfItem(atPath: destination.path),
               let size = attrs[.size] as? NSNumber,
               size.int64Value == spec.expectedBytes
            {
                tracker.finish(file: spec.relativePath, bytes: spec.expectedBytes)
                continue
            }

            try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)

            var components = URLComponents(url: HubDownloader.endpoint, resolvingAgainstBaseURL: false)!
            components.path = "/\(repoID)/resolve/\(revision)/\(spec.relativePath)"
            guard let url = components.url else {
                throw Flux2Error.downloadFailed("Invalid download URL for \(spec.relativePath)")
            }

            try await Flux2AtomicFileDownload.fetch(url, to: destination) { written in
                tracker.update(file: spec.relativePath, bytes: min(written, spec.expectedBytes))
            }
            tracker.finish(file: spec.relativePath, bytes: spec.expectedBytes)
        }

        return paths.root
    }
}

private final class Flux2ByteProgress: @unchecked Sendable {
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

private final class Flux2AtomicFileDownload: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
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
        let delegate = Flux2AtomicFileDownload(destination: destination, onProgress: onProgress)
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
            moveError = Flux2Error.downloadFailed("HTTP \(http.statusCode) downloading \(destination.lastPathComponent)")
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
