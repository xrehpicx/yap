import AVFoundation
import Combine
import UIKit
import YapCore

// The QR code in the viewfinder: found by the camera itself, offered above the deck, and forgotten
// once it is out of the picture. Nothing of it is saved, synced or logged, whether Privacy Lock is on
// or not.

/// Hears of every QR code the camera sees. AVFoundation finds them, on the frames it has anyway.
///
/// It is the last thing the session is given, and one that will not take it is left as it is: photos,
/// clips and the page's edge come first.
final class YapQRCodeWatcher: NSObject, AVCaptureMetadataOutputObjectsDelegate, @unchecked Sendable {
    /// On a queue of its own, with the time the frame was taken (`now`'s clock). The bounds are the
    /// camera's, and not the viewfinder's.
    var onSee: (([YapQRCodeSighting], TimeInterval) -> Void)?

    private let output = AVCaptureMetadataOutput()
    private let queue = DispatchQueue(label: "com.yap-dictate.ios.camera.codes", qos: .userInitiated)
    private let lock = NSLock()
    private var paused = true
    private var enabled = false
    private weak var session: AVCaptureSession?
    /// When every code was last forgotten, on `now`'s clock.
    private var purgeCutoffHostTime: TimeInterval?
    /// How many times codes were forgotten with `queue` not yet through what waited on it then.
    private var pendingDrains = 0
    // Only touched on `queue`.
    private var lastCodes: [String] = []
    private var lastTold: TimeInterval = 0

    /// What is found is dropped: a clip is being recorded, or something is over the viewfinder. The
    /// session is not touched for this, so that a clip never has to wait for it.
    var isPaused: Bool {
        get { lock.withLock { paused } }
        set { lock.withLock { paused = newValue } }
    }

    /// The switch in Settings. Off, the camera looks for nothing. Read as the session is set up.
    var isEnabled: Bool {
        get { lock.withLock { enabled } }
        set { lock.withLock { enabled = newValue } }
    }

    /// The iPhone's own clock. Frames are put on it, and what they are compared with is read from it.
    static var now: TimeInterval { CMClockGetTime(CMClockGetHostTimeClock()).seconds }

    /// When something in a frame was taken. The session may keep another clock, such as the
    /// microphone's, or none yet. `nil` when it cannot be told.
    private func taken(_ time: CMTime, on clock: CMClock?) -> TimeInterval? {
        guard time.isNumeric, let clock else { return nil }
        let taken = CMSyncConvertTime(time, from: clock, to: CMClockGetHostTimeClock())
        return taken.isNumeric ? taken.seconds : nil
    }

    /// Lets go of the codes of the last frame, and of every frame from before now. Returns that `now`,
    /// for the tracker to go by the same one.
    func forget() -> TimeInterval {
        // Read under the lock, as the time of a frame is: a frame that did not hear of this is earlier.
        let cutoff = lock.withLock {
            let now = Self.now
            purgeCutoffHostTime = now
            pendingDrains += 1
            return now
        }
        // The queue is serial, so whatever waited on it has been through once this runs.
        queue.async {
            self.lastCodes = []
            self.lock.withLock { self.pendingDrains -= 1 }
        }
        return cutoff
    }

    /// Inside a configuration, on the session queue, each time the session is given a camera.
    func attach(to session: AVCaptureSession) {
        if !session.outputs.contains(output) {
            guard isEnabled, session.canAddOutput(output) else { return }
            session.addOutput(output)
            output.setMetadataObjectsDelegate(self, queue: queue)
        }
        lock.withLock { self.session = session }
        // Asking for a type that this camera does not have is an exception.
        output.metadataObjectTypes = isEnabled && output.availableMetadataObjectTypes.contains(.qr) ? [.qr] : []
    }

    func metadataOutput(
        _ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject], from connection: AVCaptureConnection
    ) {
        let (isPaused, now, cutoff, isDrained, session) = lock.withLock {
            (paused, Self.now, purgeCutoffHostTime, pendingDrains == 0, self.session)
        }
        guard !isPaused else { return }
        // The frame may have waited here while every code was forgotten, so each code counts from when it
        // was taken, and one from before that is left out. Without a code there is nothing to offer.
        let clock = session?.synchronizationClock
        var frame = now
        var sightings: [YapQRCodeSighting] = []
        var isAnyDropped = false
        for object in metadataObjects {
            guard let code = object as? AVMetadataMachineReadableCodeObject, let text = code.stringValue else { continue }
            guard let time = YapQRCodeFrameTime.resolve(
                captured: taken(code.time, on: clock), now: now, cutoff: cutoff, isDrained: isDrained
            ) else {
                isAnyDropped = true
                continue
            }
            frame = min(frame, time)
            let box = code.bounds
            sightings.append(YapQRCodeSighting(payload: text, bounds: YapQRCodeBounds(
                x: Double(box.minX), y: Double(box.minY), width: Double(box.width), height: Double(box.height)
            )))
        }
        // Not the same as a picture without a code.
        guard !sightings.isEmpty || !isAnyDropped else { return }
        // The same codes a few times a second are enough to follow them.
        let codes = sightings.map(\.payload)
        guard codes != lastCodes || now - lastTold >= 0.08 else { return }
        lastCodes = codes
        lastTold = now
        onSee?(sightings, frame)
    }
}

/// Where the code is in the viewfinder. Apart from the code, so that following it draws the four
/// corners again and not the whole camera.
final class YapQRCodeOutline: ObservableObject {
    @Published fileprivate(set) var frame: CGRect?
}

/// The code that is offered just now. Main thread only.
final class YapLiveQRCode: ObservableObject {
    struct Offer: Equatable {
        let payload: String
        let action: YapQRCodeAction
    }

    @Published private(set) var offer: Offer?
    /// The payment whose apps are listed in place of the pill.
    @Published private(set) var choosing: YapUPIPayload?
    let outline = YapQRCodeOutline()
    let watcher = YapQRCodeWatcher()
    /// From the camera's bounds to the viewfinder's points.
    var frameInViewfinder: (CGRect) -> CGRect = { _ in .zero }

    private var tracker = YapQRCodeTracker()
    private var isExpiryPending = false

    init() {
        tracker.suppress(true, at: Self.now)
        watcher.onSee = { [weak self] sightings, time in
            DispatchQueue.main.async { self?.see(sightings, at: time) }
        }
    }

    private static var now: TimeInterval { YapQRCodeWatcher.now }

    /// Codes are offered. Off, the one that is shown goes at once, and so does the list of apps.
    func setActive(_ isActive: Bool) {
        guard tracker.isSuppressed == isActive else { return }
        watcher.isPaused = !isActive
        // Either way: what was taken under whatever lay over the viewfinder is not offered later.
        tracker.suppress(!isActive, at: watcher.forget())
        publish()
        #if DEBUG && targetEnvironment(simulator)
        showSample()
        #endif
    }

    /// Forgets every code, and closes the list of apps. A code that is still in the picture is read
    /// anew.
    func purge() {
        tracker.purge(at: watcher.forget())
        publish()
    }

    func dismiss() {
        tracker.dismiss(at: Self.now)
        publish()
    }

    /// The pill was held down: the payment apps for it.
    func choose() {
        tracker.choose()
        publish()
    }

    func endChoice() {
        tracker.endChoice()
        publish()
    }

    private func see(_ sightings: [YapQRCodeSighting], at time: TimeInterval) {
        tracker.see(sightings, at: time)
        publish()
    }

    private func publish() {
        let shown = tracker.shown
        let next = shown.map { Offer(payload: $0.payload, action: $0.action) }
        if next != offer { offer = next }
        if tracker.choosing != choosing { choosing = tracker.choosing }
        let frame = shown?.bounds
            .map { frameInViewfinder(CGRect(x: $0.x, y: $0.y, width: $0.width, height: $0.height)) }
            .flatMap { $0.isNull || $0.isInfinite || $0.isEmpty || $0.minX.isNaN || $0.minY.isNaN ? nil : $0.integral }
        if frame != outline.frame { outline.frame = frame }
        scheduleExpiry()
    }

    /// The camera says nothing more once a code is out of the picture.
    private func scheduleExpiry() {
        guard !isExpiryPending, let next = tracker.nextExpiry else { return }
        isExpiryPending = true
        let wait = max(0.02, next - Self.now)
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self else { return }
            self.isExpiryPending = false
            self.tracker.expire(at: Self.now)
            self.publish()
        }
    }

    #if DEBUG && targetEnvironment(simulator)
    /// The Simulator has no camera. `-YapSampleQR "upi://pay?pa=cafe@okaxis"` holds a code up to it.
    private func showSample() {
        guard !tracker.isSuppressed, let text = UserDefaults.standard.string(forKey: "YapSampleQR") else { return }
        see([YapQRCodeSighting(payload: text, bounds: YapQRCodeBounds(x: 0.3, y: 0.3, width: 0.4, height: 0.19))], at: Self.now)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in self?.showSample() }
    }
    #endif
}
