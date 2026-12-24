import AVFoundation
import CoreImage
import Foundation
import SwiftUI
import UIKit
import Vision
import YapCore

/// What Apple Vision makes of a photo, on this iPhone: how good it looks, whether it is a picture of
/// something useful, how the faces in it came out, and whether the lens was dirty. What follows from
/// that is `YapKeeper`'s and `YapLensSmudgePolicy`'s to say.
///
/// In the app alone, as all of Vision is. Scores are kept in memory until Privacy Lock comes on or
/// Yap is closed, and never written down.
@MainActor
final class YapPhotoKeeperService {
    static let shared = YapPhotoKeeperService()

    /// Large enough to judge a picture by, and small enough to read a day of them.
    private static let pixels = 768

    /// By file. A photo that is covered or laid flat gets another file, and so another score. `nil`
    /// for one that could not be looked at, which is not tried again.
    private var scores: [String: YapKeeperScore?] = [:]
    /// Goes up with the lock, so that a score made across it is not kept.
    private var generation = 0

    /// The photo to suggest as the cover of the day these are from. `nil` before iOS 18, under
    /// Privacy Lock, and when there is none worth suggesting.
    func coverCandidate(among moments: [YapVisualMoment], isPrivacyLocked: @MainActor () -> Bool) async -> YapVisualMoment? {
        guard #available(iOS 18.0, *), !isPrivacyLocked(), !moments.contains(where: \.useAsDayCover) else { return nil }
        let started = generation
        for moment in moments where YapKeeper.isEligible(moment) && scores[moment.imageFilename] == nil {
            guard !Task.isCancelled, !isPrivacyLocked() else { return nil }
            let image = await YapVisualImageLoader.shared.image(filename: moment.imageFilename, maxPixel: Self.pixels)
            let score: YapKeeperScore? = if let picture = image?.cgImage { await Self.score(picture) } else { nil }
            // Cancelled in the middle, it says nothing about the photo.
            guard !Task.isCancelled, generation == started, !isPrivacyLocked() else { return nil }
            scores[moment.imageFilename] = .some(score)
        }
        return YapKeeper.coverCandidate(among: moments, scores: scores.compactMapValues { $0 }, isPrivacyLocked: isPrivacyLocked())
    }

    /// Privacy Lock came on.
    func forget() {
        generation += 1
        scores = [:]
    }

    @available(iOS 18.0, *)
    nonisolated private static func score(_ image: CGImage) async -> YapKeeperScore? {
        guard let look = try? await CalculateImageAestheticsScoresRequest().perform(on: image) else { return nil }
        // Without the faces there is still the picture.
        let faces = (try? await DetectFaceCaptureQualityRequest().perform(on: image)) ?? []
        return YapKeeperScore(
            aesthetics: Double(look.overallScore), isUtility: look.isUtility,
            faceQualities: faces.compactMap { $0.captureQuality.map { Double($0.score) } }
        )
    }

    /// How sure Vision is that the lens was dirty, 0 to 1. `nil` before iOS 26 and when it cannot tell.
    nonisolated static func smudge(in image: CGImage) async -> Double? {
        guard #available(iOS 26.0, *) else { return nil }
        return (try? await DetectLensSmudgeRequest().perform(on: image)).map { Double($0.confidence) }
    }
}

// MARK: - Wipe Your Lens

/// Looks at a frame of the viewfinder now and then for a smudge, and says so when it is time. The
/// photo Scan keeps is looked at too: its scanner gives nobody its frames.
///
/// Nothing is looked at under Privacy Lock, during a clip, or before iOS 26. The saved lock is read
/// again before a picture is made of a frame, before Vision sees it, and before anything is said of it.
@MainActor
final class YapLensSmudgeWatcher: ObservableObject {
    @Published private(set) var isShowing = false

    private var policy = YapLensSmudgePolicy()
    private weak var tap: YapCameraFrameTap?
    private static let tapKey = "lens-smudge"
    /// Goes up when what is under way is not to be heard of any more.
    private var generation = 0
    private var hiding: Task<Void, Never>?

    private static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    /// `nil` stops it. What is on the screen stays its few seconds.
    ///
    /// - Parameter isPrivacyLocked: the saved lock, and on when it cannot be read. Asked on any thread.
    func watch(_ frames: YapCameraFrameTap?, isPrivacyLocked: @escaping @Sendable () -> Bool) {
        guard #available(iOS 26.0, *), frames !== tap else { return }
        tap?.listen(Self.tapKey, nil)
        tap = frames
        generation += 1
        guard let frames else { return }
        let started = generation
        let sampler = Sampler()
        frames.listen(Self.tapKey) { [weak self] frame in
            sampler.sample(frame, isPrivacyLocked: isPrivacyLocked) { [weak self] picture in
                Task.detached(priority: .utility) {
                    defer { sampler.isDone() }
                    guard !isPrivacyLocked(), let confidence = await YapPhotoKeeperService.smudge(in: picture) else { return }
                    await self?.saw(confidence, started: started, isPrivacyLocked: isPrivacyLocked)
                }
            }
        }
    }

    /// Scan kept this photo.
    func see(photo: Data, isPrivacyLocked: @escaping @Sendable () -> Bool) {
        // Before the photo is read: there is nobody to look at it on an older iOS.
        guard #available(iOS 26.0, *), !isPrivacyLocked() else { return }
        generation += 1
        let started = generation
        Task { [weak self] in
            let confidence = await Task.detached(priority: .utility) { () -> Double? in
                guard let picture = YapVisualImageProcessor.decode(photo, maxPixel: 1_600), !isPrivacyLocked() else { return nil }
                return await YapPhotoKeeperService.smudge(in: picture)
            }.value
            guard let self, let confidence, self.generation == started else { return }
            guard !isPrivacyLocked() else {
                self.purge()
                return
            }
            self.policy.seePhoto(confidence: confidence, at: Self.now)
            self.show()
        }
    }

    /// Privacy Lock came on, or the camera is gone.
    func purge() {
        tap?.listen(Self.tapKey, nil)
        tap = nil
        generation += 1
        policy = YapLensSmudgePolicy()
        show()
    }

    private func saw(_ confidence: Double, started: Int, isPrivacyLocked: @Sendable () -> Bool) {
        guard generation == started else { return }
        guard !isPrivacyLocked() else {
            purge()
            return
        }
        policy.see(confidence: confidence, at: Self.now)
        show()
    }

    private func show() {
        guard isShowing != policy.isShowing else { return }
        isShowing = policy.isShowing
        hiding?.cancel()
        guard isShowing else { return }
        AccessibilityNotification.Announcement(YapLensSmudgePolicy.hint).post()
        // Frames may have stopped coming by then. Another smudged photo in the meantime has its own few
        // seconds: the time left is looked at again, and not only once.
        hiding = Task { [weak self] in
            while let left = self?.policy.hidesAt.map({ max(0.05, $0 - Self.now) }) {
                try? await Task.sleep(for: .seconds(left))
                guard !Task.isCancelled else { return }
                self?.policy.tick(at: Self.now)
            }
            self?.show()
        }
    }

    /// Makes a picture of a frame when it is time for one, and only of one at a time. On the camera's own
    /// queue nothing is done but to see whether it is: reading the saved lock and copying the frame take
    /// longer than a frame is shown. It is let go of as soon as it is copied.
    private final class Sampler: @unchecked Sendable {
        private let queue = DispatchQueue(label: "com.yap-dictate.ios.camera.lens", qos: .utility)
        private let lock = NSLock()
        private var isBusy = false
        private var last: TimeInterval = 0
        /// Only touched on `queue`, which it is made on as well.
        private lazy var context = CIContext(options: [.cacheIntermediates: false])

        func sample(
            _ frame: CMSampleBuffer, isPrivacyLocked: @escaping @Sendable () -> Bool, then: @escaping @Sendable (CGImage) -> Void
        ) {
            let now = ProcessInfo.processInfo.systemUptime
            let isDue = lock.withLock { () -> Bool in
                guard !isBusy, now - last >= YapLensSmudgePolicy.interval else { return false }
                last = now
                isBusy = true
                return true
            }
            guard isDue else { return }
            // Nobody writes in a frame the camera has given out.
            nonisolated(unsafe) let frame = frame
            queue.async {
                if let picture = autoreleasepool(invoking: { self.picture(of: frame, isPrivacyLocked: isPrivacyLocked) }) {
                    then(picture)
                } else {
                    self.isDone()
                }
            }
        }

        private func picture(of frame: CMSampleBuffer, isPrivacyLocked: () -> Bool) -> CGImage? {
            // A warm iPhone has better things to do.
            guard ProcessInfo.processInfo.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue, !isPrivacyLocked(),
                  let buffer = CMSampleBufferGetImageBuffer(frame) else { return nil }
            let image = CIImage(cvPixelBuffer: buffer)
            return context.createCGImage(image, from: image.extent)
        }

        func isDone() {
            lock.withLock { isBusy = false }
        }
    }
}
