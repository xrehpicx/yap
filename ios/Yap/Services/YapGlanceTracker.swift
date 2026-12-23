import Combine
import UIKit
import YapCore

/// Lane C: which word of a lip-read sentence is looked at, for Glance Repair. It asks for no camera
/// of its own: the lip-reading sheet has one open, and closes it when it goes.
///
/// ARKit's word on where a face looks is a centimetre or two off, and off by about as much each time.
/// So the words are large, the eyes only choose and a tap changes, and a finger put on a word itself
/// shows how far off they are. Nothing of it is saved.
@MainActor
final class YapGlanceTracker: ObservableObject {
    /// The word that is meant.
    @Published private(set) var word: Int?
    /// The eyes are being followed. Without the TrueDepth camera they are not, and the words are there
    /// to be tapped.
    @Published private(set) var isFollowing = false

    /// Where the words are on the screen, by index. A word says so when it moves, and not again for
    /// the next sentence: those of one that was longer stay, and are not counted.
    private var frames: [Int: CGRect] = [:]
    private var smoother = YapGlanceSmoother()
    private var dwell = YapGlanceDwell()
    private var seenAt: TimeInterval = -.infinity

    private static func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

    private static let projection: YapGlanceProjection? = {
        // On an iPad the camera may be on any side.
        guard UIDevice.current.userInterfaceIdiom == .phone else { return nil }
        let screen = UIScreen.main
        // iPhones with three pixels to a point have about 460 of them to an inch, and the others 326.
        let pixelsPerInch = screen.nativeScale > 2.5 ? 460.0 : 326.0
        let points = pixelsPerInch / Double(screen.nativeScale) / 0.0254
        return YapGlanceProjection(pointsPerMeter: points, camera: CGPoint(x: screen.bounds.width / 2, y: 24))
    }()

    func place(_ index: Int, at frame: CGRect) { frames[index] = frame }

    func look(_ ray: YapGlanceRay?, words: Int) {
        let now = Self.now()
        let point = ray.flatMap { Self.projection?.point($0) }.map { smoother.add($0, at: now) }
        if point != nil { seenAt = now }
        // A blink is not the end of it.
        let isFollowing = now - seenAt < 1
        if self.isFollowing != isFollowing { self.isFollowing = isFollowing }
        let places = (0..<words).map { frames[$0] ?? .null }
        let word = dwell.look(at: point, frames: places, now: now)
        if self.word != word { self.word = word }
    }

    /// A finger was put on a word, which the user was looking at to do that.
    func touched(_ index: Int) {
        guard let frame = frames[index] else { return }
        smoother.learn(meant: CGPoint(x: frame.midX, y: frame.midY), at: Self.now())
    }

    /// Another sentence, or none. How far off the eyes are stays known.
    func forget() {
        dwell.forget()
        if word != nil { word = nil }
        if isFollowing { isFollowing = false }
    }
}
