import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import YapCore

/// Takes one long exposure from the frames it is shown, and is over after that.
///
/// It says how it ended exactly once. Under Privacy Lock it ends with nothing: the lock is asked before
/// each frame is looked at, before what it adds is shown, before the photo is made, and again once it is.
/// Called off, it lets go of the picture at once, whatever it is in the middle of.
public final class YapLongExposureEngine: @unchecked Sendable {
    public enum Ending: Equatable, Sendable {
        /// - Parameter isShort: the iPhone moved too much for the whole of it.
        case photo(Data, isShort: Bool)
        /// Not one frame came, or none could be used.
        case nothing
        case cancelled
    }

    private let angle: CGFloat
    private let isLocked: @Sendable () -> Bool
    private let now: @Sendable () -> TimeInterval
    private let queue = DispatchQueue(label: "com.yap-dictate.ios.camera.exposure", qos: .userInitiated)

    private let lock = NSLock()
    private var run: YapLongExposureRun
    private var isBusy = false
    private var isOver = false
    private var shown: CVPixelBuffer?
    /// Let go of once it is called, with whatever it holds on to.
    private var onEnd: ((Ending) -> Void)?
    // Only touched on `queue`.
    private var stack: YapLongExposureStack?

    /// - Parameter angle: what the frames have to be turned by to be upright, clockwise.
    /// - Parameter isLocked: the saved lock, and on when it cannot be read. Asked on any thread.
    /// - Parameter onEnd: on any thread.
    public init(
        length: YapLongExposureLength, pressure: YapCameraPressure, angle: CGFloat, isLocked: @escaping @Sendable () -> Bool,
        now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }, onEnd: @escaping (Ending) -> Void
    ) {
        self.angle = angle
        self.isLocked = isLocked
        self.now = now
        self.onEnd = onEnd
        run = YapLongExposureRun(length: length, pressure: pressure, now: now())
    }

    /// What there is of the picture, as the frames lie. `nil` before the first frame and once it is over.
    public var preview: CIImage? { lock.withLock { shown }.map { CIImage(cvPixelBuffer: $0) } }

    /// It has ended, one way or another: there is nothing of it to show any more.
    public var hasEnded: Bool { lock.withLock { isOver } }

    /// How many frames are in the picture, and how many were left out.
    public var frames: (kept: Int, dropped: Int) { lock.withLock { (run.kept, run.dropped) } }

    /// On the camera's queue, which does not wait for this. One frame is looked at at a time, and what comes
    /// meanwhile is left.
    public func see(_ frame: CVPixelBuffer) {
        let time = now()
        let isWanted = lock.withLock { () -> Bool in
            guard !isOver, !isBusy, run.wants(frameAt: time) else { return false }
            isBusy = true
            return true
        }
        guard isWanted else { return }
        queue.async { [self] in
            autoreleasepool { add(frame) }
            lock.withLock { isBusy = false }
        }
    }

    /// No more frames are waited for: it ends with those there are.
    public func finish() {
        queue.async { [self] in complete() }
    }

    /// Nothing is kept of it, and nothing of it is shown from here on.
    public func cancel() {
        end(.cancelled)
    }

    // MARK: On the Queue

    private func add(_ frame: CVPixelBuffer) {
        guard !lock.withLock({ isOver }) else { return }
        guard !isLocked() else { return end(.cancelled) }
        if stack == nil { stack = YapLongExposureStack(like: frame) }
        guard let stack else { return end(.nothing) }
        let isKept = stack.add(frame)
        let preview = isKept ? stack.preview() : nil
        // The lock can have come on while it was added.
        guard !isLocked() else { return end(.cancelled) }
        let isLast = lock.withLock { () -> Bool in
            run.took(isKept: isKept)
            // Called off while this one was added.
            if !isOver, let preview { shown = preview }
            return run.isOver(at: now())
        }
        if isLast { complete() }
    }

    private func complete() {
        guard !lock.withLock({ isOver }) else { return }
        guard !isLocked() else { return end(.cancelled) }
        guard let photo = autoreleasepool(invoking: { stack?.photo(turnedBy: angle) }) else { return end(.nothing) }
        // It takes a moment, and the lock can have come on in it.
        guard !isLocked() else { return end(.cancelled) }
        end(.photo(photo, isShort: lock.withLock { run.isShort }))
    }

    private func end(_ ending: Ending) {
        let tell = lock.withLock { () -> ((Ending) -> Void)? in
            guard !isOver else { return nil }
            isOver = true
            shown = nil
            defer { onEnd = nil }
            return onEnd
        }
        guard let tell else { return }
        // The average goes as soon as nothing is being drawn into it.
        queue.async { [self] in stack = nil }
        tell(ending)
    }
}
