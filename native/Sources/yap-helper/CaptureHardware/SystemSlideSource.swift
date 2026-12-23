import CoreMedia
import Foundation
import ScreenCaptureKit
import VideoToolbox

/// The system's own window picker. macOS shows it, so Yap needs no Screen Recording permission and
/// sees no window but the one that was chosen.
///
/// Before macOS 15.2 a filter does not say which app its window is of. Nothing could then be left
/// out, so there are no slides there.
@available(macOS 15.2, *)
final class SystemSlideSource: NSObject, SlideSource, SCContentSharingPickerObserver {
    private var waiting: (((window: SlideWindow, open: () -> SlideStream)?) -> Void)?
    private var isShown = false

    func choose(
        leavingOut bundleIDs: [String], then: @escaping ((window: SlideWindow, open: () -> SlideStream)?) -> Void
    ) {
        waiting = then
        let picker = SCContentSharingPicker.shared
        var configuration = SCContentSharingPickerConfiguration()
        configuration.allowedPickerModes = [.singleWindow]
        configuration.excludedBundleIDs = bundleIDs
        // Another window is another choice, asked about from the start.
        configuration.allowsChangingSelectedContent = false
        picker.defaultConfiguration = configuration
        picker.maximumStreamCount = 1
        if !isShown { picker.add(self) }
        isShown = true
        picker.isActive = true
        picker.present(using: .window)
    }

    func close() {
        waiting = nil
        guard isShown else { return }
        isShown = false
        let picker = SCContentSharingPicker.shared
        picker.remove(self)
        picker.isActive = false
    }

    private func answer(_ filter: SCContentFilter?) {
        DispatchQueue.main.async { [self] in
            guard let waiting else { return }
            self.waiting = nil
            guard let filter else { return waiting(nil) }
            let windows = filter.includedWindows
            let isOneWindow = filter.style == .window && windows.count == 1
            let app = isOneWindow ? windows.first?.owningApplication?.bundleIdentifier : nil
            waiting((SlideWindow(bundleID: app), { SystemSlideStream(filter) }))
        }
    }

    func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) { answer(nil) }

    func contentSharingPicker(
        _ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter, for stream: SCStream?
    ) { answer(filter) }

    func contentSharingPickerStartDidFailWithError(_ error: any Error) { answer(nil) }
}

/// One window at one frame a second. Its last frame is held in memory and handed out until the
/// window shows something else: ScreenCaptureKit sends no new one while nothing changes.
@available(macOS 14.0, *)
final class SystemSlideStream: NSObject, SlideStream, SCStreamOutput, SCStreamDelegate {
    static let framesPerSecond: Int32 = 1
    /// Longest edge of a slide, in pixels.
    static let longestEdge: CGFloat = 1920

    private let filter: SCContentFilter
    private let queue = DispatchQueue(label: "com.yap-dictate.slide-stream", qos: .utility)
    private let lock = NSLock()
    private var latest: CGImage?
    private var isStopped = false
    private var stream: SCStream?
    private var onEnd: (() -> Void)?

    init(_ filter: SCContentFilter) { self.filter = filter }

    static func configuration(content: CGSize, scale: CGFloat) -> SCStreamConfiguration {
        let pixels = CGSize(width: max(1, content.width * scale), height: max(1, content.height * scale))
        let fit = min(1, longestEdge / max(pixels.width, pixels.height))
        let configuration = SCStreamConfiguration()
        configuration.width = max(2, Int(pixels.width * fit))
        configuration.height = max(2, Int(pixels.height * fit))
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: framesPerSecond)
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.queueDepth = 3
        configuration.showsCursor = false
        configuration.capturesAudio = false
        return configuration
    }

    func start(onEnd: @escaping () -> Void) {
        self.onEnd = onEnd
        let configuration = Self.configuration(content: filter.contentRect.size, scale: CGFloat(filter.pointPixelScale))
        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        self.stream = stream
        do { try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue) } catch { return ended() }
        stream.startCapture { [weak self] error in
            guard let self else { return }
            if error != nil { return self.ended() }
            // Stopped before it had begun: stopping it then did nothing.
            if self.lock.withLock({ self.isStopped }) { stream.stopCapture { _ in } }
        }
    }

    func stop() {
        lock.withLock {
            isStopped = true
            latest = nil
        }
        onEnd = nil
        guard let stream else { return }
        self.stream = nil
        try? stream.removeStreamOutput(self, type: .screen)
        stream.stopCapture { _ in }
    }

    func frame() -> CGImage? { lock.withLock { latest } }

    private func ended() {
        lock.withLock { latest = nil }
        DispatchQueue.main.async { [weak self] in self?.onEnd?() }
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) { ended() }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, !lock.withLock({ isStopped }) else { return }
        let info = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]]
        let raw = info?.first?[.status] as? Int
        switch raw.flatMap(SCFrameStatus.init(rawValue:)) {
        case .complete:
            var image: CGImage?
            if let buffer = CMSampleBufferGetImageBuffer(sample) {
                VTCreateCGImageFromCVPixelBuffer(buffer, options: nil, imageOut: &image)
            }
            lock.withLock { if !isStopped { latest = image } }
        case .idle:
            break
        default:
            // Hidden, closed or gone blank: what it showed before is not what it shows.
            lock.withLock { latest = nil }
        }
    }
}
