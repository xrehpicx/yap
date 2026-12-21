import Foundation

/// Gives idle secondary models back when macOS runs short of memory, instead of holding them for
/// the rest of their 60 to 120 s idle windows while the system swaps.
///
/// Only models that reload on demand and that no take needs are listed: the recognizer, the text
/// cleanup models and the polish engine stay loaded, so pressure never slows a take or changes
/// its text.
final class IdleModelReclaimer: @unchecked Sendable {
    static let shared = IdleModelReclaimer()

    private let evictions: [@Sendable () async -> Void]
    private let priority: DictationPriority
    private var source: DispatchSourceMemoryPressure?

    init(
        evictions: [@Sendable () async -> Void] = IdleModelReclaimer.secondaryModels,
        priority: DictationPriority = .shared
    ) {
        self.evictions = evictions
        self.priority = priority
    }

    static let secondaryModels: [@Sendable () async -> Void] = [
        { await MeetingEmotionAnalyzer.shared.evictNow() },
        { await MeetingEmotionAnalyzer.offANE.evictNow() },
        { await DictationSpeakerVerifier.shared.evictNow() },
        { await MeetingSpeakerEmbedder.shared.evictNow() },
        { LocalImageGenerator.clearDecodedImageCache() },
    ]

    /// Main thread, once at launch.
    func start() {
        guard source == nil else { return }
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical], queue: .global(qos: .utility))
        source.setEventHandler { [weak self] in
            Task { await self?.reclaim() }
        }
        self.source = source
        source.resume()
    }

    /// A model in use stays alive until its caller is done with it; only the cached reference goes.
    func reclaim() async {
        await priority.waitUntilIdle(settle: 0)
        for evict in evictions { await evict() }
    }
}
