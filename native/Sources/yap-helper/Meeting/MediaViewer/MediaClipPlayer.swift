import AVFoundation
import AVKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Playing a clip

/// One clip and its player. Letting go of it with `close` stops it and frees everything it read.
@MainActor
final class MediaClipPlayback: ObservableObject {
    @Published private(set) var player: AVPlayer?
    /// Seconds into the clip.
    @Published private(set) var time: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var failed = false

    private var observer: Any?
    private var memory: MediaMemoryLoader?
    private var loading: Task<Void, Never>?

    /// Opens a clip from its file, or from memory when it was unlocked: a locked clip is never
    /// written to disk to be played.
    init(url: URL) { open(AVURLAsset(url: url)) }

    init(data: Data, fileExtension: String) {
        let memory = MediaMemoryLoader(data: data, fileExtension: fileExtension)
        self.memory = memory
        open(memory.asset())
    }

    private func open(_ asset: AVURLAsset) {
        let player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
        player.actionAtItemEnd = .pause
        self.player = player
        observer = player.addPeriodicTimeObserver(
            forInterval: CMTime(value: 1, timescale: 20), queue: .main
        ) { [weak self] now in
            MainActor.assumeIsolated { self?.time = now.seconds.isFinite ? now.seconds : 0 }
        }
        loading = Task { [weak self] in
            let length = try? await asset.load(.duration)
            guard let self, !Task.isCancelled else { return }
            if let seconds = length?.seconds, seconds.isFinite, seconds > 0 { self.duration = seconds } else { self.failed = true }
        }
    }

    /// Goes to `seconds` and plays from there.
    func play(from seconds: Double) {
        guard let player else { return }
        let target = CMTime(seconds: min(max(0, seconds), max(0, duration - 0.05)), preferredTimescale: 600)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak player] done in
            if done { player?.play() }
        }
    }

    func pause() { player?.pause() }

    var isPlaying: Bool { player.map { $0.timeControlStatus != .paused } ?? false }

    /// Space: plays or pauses. One that has ended starts again.
    func togglePlayback() {
        guard let player else { return }
        if isPlaying { return player.pause() }
        let now = player.currentTime().seconds
        if duration > 0, now.isFinite, now >= duration - 0.05 { play(from: 0) } else { player.play() }
    }

    func close() {
        loading?.cancel()
        if let observer { player?.removeTimeObserver(observer) }
        observer = nil
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        memory?.clear()
        memory = nil
    }
}

/// Hands AVFoundation a clip that is only in memory.
final class MediaMemoryLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    private let queue = DispatchQueue(label: "yap.media.memory-clip")
    private var data: Data
    private let type: String
    private let url: URL

    init(data: Data, fileExtension: String) {
        self.data = data
        type = (UTType(filenameExtension: fileExtension) ?? .quickTimeMovie).identifier
        // A scheme nothing else answers, so that every byte is asked of this delegate.
        url = URL(string: "yap-memory://clip/\(UUID().uuidString)")!
    }

    func asset() -> AVURLAsset {
        let asset = AVURLAsset(url: url)
        asset.resourceLoader.setDelegate(self, queue: queue)
        return asset
    }

    func clear() { queue.async { self.data = Data() } }

    /// The part of `count` bytes a request may have.
    static func range(offset: Int64, length: Int, toEnd: Bool, count: Int) -> Range<Int>? {
        guard offset >= 0, offset < Int64(count) else { return nil }
        let start = Int(offset)
        return start..<(toEnd ? count : min(count, start + max(0, length)))
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest
    ) -> Bool {
        if let information = request.contentInformationRequest {
            information.contentType = type
            information.contentLength = Int64(data.count)
            information.isByteRangeAccessSupported = true
        }
        if let wanted = request.dataRequest {
            guard let range = Self.range(
                offset: wanted.currentOffset, length: wanted.requestedLength,
                toEnd: wanted.requestsAllDataToEndOfResource, count: data.count)
            else {
                request.finishLoading(with: URLError(.badServerResponse))
                return true
            }
            wanted.respond(with: data.subdata(in: range))
        }
        request.finishLoading()
        return true
    }
}

/// The clip in AVKit's own player, as large as it fits, whatever the window's size.
struct MediaClipView: NSViewRepresentable {
    let player: AVPlayer?

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .floating
        view.videoGravity = .resizeAspect
        view.showsFullScreenToggleButton = false
        // Neither may pull a frame out of the viewer past a redaction or a lock.
        view.allowsPictureInPicturePlayback = false
        view.allowsVideoFrameAnalysis = false
        view.player = player
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player { view.player = player }
    }

    static func dismantleNSView(_ view: AVPlayerView, coordinator: ()) { view.player = nil }
}
