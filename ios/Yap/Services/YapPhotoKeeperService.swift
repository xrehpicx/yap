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
/// Nothing is looked at under Privacy Lock, during a clip, or before iOS 26.
@MainActor
final class YapLensSmudgeWatcher: ObservableObject {
    @Published private(set) var isShowing = false

    private var policy = YapLensSmudgePolicy()
    private weak var tap: YapCameraFrameTap?
    /// Goes up when what is under way is not to be heard of any more.
    private var generation = 0
    private var hiding: Task<Void, Never>?

    private static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    /// `nil` stops it. What is on the screen stays its few seconds.
    func watch(_ frames: YapCameraFrameTap?) {
        guard #available(iOS 26.0, *), frames !== tap else { return }
        tap?.listen(nil)
        tap = frames
        generation += 1
        guard let frames else { return }
        let started = generation
        let sampler = Sampler()
        frames.listen { [weak self] frame in
            guard let picture = sampler.picture(of: frame) else { return }
            Task.detached(priority: .utility) {
                let confidence = await YapPhotoKeeperService.smudge(in: picture)
                sampler.isDone()
                guard let confidence else { return }
                await self?.saw(confidence, started: started)
            }
        }
    }

    /// Scan kept this photo.
    func see(photo: Data) {
        generation += 1
        let started = generation
        Task { [weak self] in
            let confidence = await Task.detached(priority: .utility) { () -> Double? in
                guard let picture = YapVisualImageProcessor.decode(photo, maxPixel: 1_600) else { return nil }
                return await YapPhotoKeeperService.smudge(in: picture)
            }.value
            guard let self, let confidence, self.generation == started else { return }
            self.policy.seePhoto(confidence: confidence, at: Self.now)
            self.show()
        }
    }

    /// Privacy Lock came on, or the camera is gone.
    func purge() {
        watch(nil)
        generation += 1
        policy = YapLensSmudgePolicy()
        show()
    }

    private func saw(_ confidence: Double, started: Int) {
        guard generation == started else { return }
        policy.see(confidence: confidence, at: Self.now)
        show()
    }

    private func show() {
        guard isShowing != policy.isShowing else { return }
        isShowing = policy.isShowing
        hiding?.cancel()
        guard isShowing else { return }
        AccessibilityNotification.Announcement(YapLensSmudgePolicy.hint).post()
        // Frames may have stopped coming by then.
        hiding = Task { [weak self] in
            try? await Task.sleep(for: .seconds(YapLensSmudgePolicy.shownFor))
            guard !Task.isCancelled, let self else { return }
            self.policy.tick(at: Self.now)
            self.show()
        }
    }

    /// On the camera's own queue. A frame is copied before this returns: one that is held on to holds
    /// up the camera.
    private final class Sampler: @unchecked Sendable {
        private let lock = NSLock()
        private var isBusy = false
        private var last: TimeInterval = 0
        private let context = CIContext(options: [.cacheIntermediates: false])

        func picture(of frame: CMSampleBuffer) -> CGImage? {
            let now = ProcessInfo.processInfo.systemUptime
            let isDue = lock.withLock { () -> Bool in
                guard !isBusy, now - last >= YapLensSmudgePolicy.interval else { return false }
                last = now
                isBusy = true
                return true
            }
            guard isDue else { return nil }
            // A warm iPhone has better things to do.
            guard ProcessInfo.processInfo.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue,
                  let buffer = CMSampleBufferGetImageBuffer(frame) else {
                isDone()
                return nil
            }
            let image = CIImage(cvPixelBuffer: buffer)
            guard let picture = context.createCGImage(image, from: image.extent) else {
                isDone()
                return nil
            }
            return picture
        }

        func isDone() {
            lock.withLock { isBusy = false }
        }
    }
}
