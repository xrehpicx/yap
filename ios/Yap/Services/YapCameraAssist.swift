import AVFoundation
import Combine
import CoreImage
import SwiftUI
import YapCore
import YapVision

// What helps with a photo before it is taken, and the long exposure: focusing by hand with the loupe,
// peaking and zebras. The camera has one of these beside `YapCameraCraft`, which is about what the photo
// becomes. All of it is off until it is asked for.

@MainActor
final class YapCameraAssist: ObservableObject {
    @AppStorage("yap.camera.peaking") var showsPeaks = false
    @AppStorage("yap.camera.zebras") var showsZebras = false
    /// The loupe comes up while the focus is turned.
    @AppStorage("yap.camera.loupe") var usesLoupe = true

    /// Off again each time the camera is opened, as the focus is the camera's.
    @Published var exposure = YapLongExposureLength.off
    @Published private(set) var focus = YapFocusControl()
    @Published private(set) var isLoupeUp = false

    private var lowering: Task<Void, Never>?

    var picture: YapFocusAssist { YapFocusAssist(showsPeaks: showsPeaks, showsZebras: showsZebras) }

    /// For the mark on the button at the top.
    var isAnythingOn: Bool { picture.isAnything || focus.isManual || exposure != .off }

    /// - Parameter lens: where the lens is now.
    /// - Returns: what the camera is to be told.
    func toggleFocus(isAvailable: Bool, lens: Double?) -> YapFocusControl.Command? {
        lowerLoupe()
        return focus.toggle(isAvailable: isAvailable, lens: lens)
    }

    func turnFocus(to position: Double) -> YapFocusControl.Command? {
        guard focus.isManual else { return nil }
        lowering?.cancel()
        if usesLoupe, !isLoupeUp { isLoupeUp = true }
        return focus.turn(to: position)
    }

    /// The finger is off the wheel: a moment more to look, and the loupe goes.
    func restFocus() {
        lowering?.cancel()
        lowering = Task { [weak self] in
            guard (try? await Task.sleep(for: .seconds(YapFocusLoupe.linger))) != nil else { return }
            self?.lowerLoupe()
        }
    }

    func toggleLoupe() {
        usesLoupe.toggle()
        lowerLoupe()
    }

    /// The camera has the lens again, and knows it: it was closed or turned round.
    func forgetFocus() {
        lowerLoupe()
        if focus.isManual { focus = YapFocusControl() }
    }

    /// The camera is closed, or Privacy Lock came on.
    func close() {
        forgetFocus()
        if exposure != .off { exposure = .off }
    }

    private func lowerLoupe() {
        lowering?.cancel()
        if isLoupeUp { isLoupeUp = false }
    }
}

// MARK: - A Long Exposure

/// One that is being taken.
struct YapLongExposureShot {
    let engine: YapLongExposureEngine
    let length: YapLongExposureLength
    let startedAt = Date()

    /// From the press until the last frame.
    var duration: TimeInterval { YapLongExposurePolicy.settleTime + length.seconds }
    /// By then it is over, whether there were frames or not.
    var deadline: TimeInterval { duration + YapLongExposurePolicy.grace }
}

/// What the camera leaves alone while the shutter is open. On the session queue, with the camera locked for
/// configuration.
enum YapCameraStillness {
    static func hold(_ device: AVCaptureDevice) {
        if device.isRampingVideoZoom { device.cancelVideoZoomRamp() }
        if device.isWhiteBalanceModeSupported(.locked) { device.whiteBalanceMode = .locked }
        if device.focusMode != .locked, device.isFocusModeSupported(.locked) { device.focusMode = .locked }
        // Another lens would be another picture.
        if device.activePrimaryConstituentDeviceSwitchingBehavior != .unsupported {
            device.setPrimaryConstituentDeviceSwitchingBehavior(.locked, restrictedSwitchingBehaviorConditions: [])
        }
        let format = device.activeFormat, frame = device.activeVideoMinFrameDuration
        // Several lenses as one camera can only be held where they are, and so is one that does not say how
        // far its frames are apart: open for longer than that, the shutter would leave hardly any.
        guard device.isExposureModeSupported(.custom), frame.isNumeric, let longest = YapLongExposurePolicy.longestShutter(
            frameDuration: frame.seconds, sensorLongest: format.maxExposureDuration.seconds
        ), let shutter = YapLongExposurePolicy.shutter(
            duration: device.exposureDuration.seconds, iso: Double(device.iso), minimumISO: Double(format.minISO), longestDuration: longest
        ) else {
            if device.isExposureModeSupported(.locked) { device.exposureMode = .locked }
            return
        }
        // iOS ends Yap for a number that is only a little outside.
        let duration = CMTime(seconds: shutter.duration, preferredTimescale: 1_000_000_000)
        device.setExposureModeCustom(
            duration: CMTimeMaximum(format.minExposureDuration, CMTimeMinimum(format.maxExposureDuration, duration)),
            iso: min(format.maxISO, max(format.minISO, Float(shutter.iso))), completionHandler: nil)
    }

    /// - Parameter keepsFocus: the lens is where the user put it.
    static func release(_ device: AVCaptureDevice, keepsFocus: Bool) {
        if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { device.whiteBalanceMode = .continuousAutoWhiteBalance }
        if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
        if !keepsFocus, device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
        if device.activePrimaryConstituentDeviceSwitchingBehavior != .unsupported {
            device.setPrimaryConstituentDeviceSwitchingBehavior(.auto, restrictedSwitchingBehaviorConditions: [])
        }
    }
}

// MARK: - In the Viewfinder

/// The long exposure as it grows, in place of the live picture, with the film recipe it will have.
struct YapExposureStage: YapViewfinderStage {
    let engine: YapLongExposureEngine
    let film: YapFilmStage?

    func draw(_ frame: CIImage) -> CIImage {
        let grown = engine.preview
        // Asked after the picture: once it has ended or was called off this is clear, and draws no live frame
        // where the exposure was.
        guard !engine.hasEnded else { return CIImage(color: .clear).cropped(to: frame.extent) }
        // Before the first frame there is only the live one.
        let picture = grown ?? frame
        return film?.draw(picture) ?? picture
    }
}

/// Peaking and zebras, clear everywhere else.
struct YapAssistStage: YapViewfinderStage {
    let assist: YapFocusAssist
    let interval: TimeInterval

    func draw(_ frame: CIImage) -> CIImage { YapFocusAssistPicture.draw(assist, over: frame) }
}

/// The middle of the picture, larger. Never with zebras, which would cover what is being focused on.
struct YapLoupeStage: YapViewfinderStage {
    let viewport: YapFramelineViewport
    let assist: YapFocusAssist
    let interval: TimeInterval

    func draw(_ frame: CIImage) -> CIImage {
        guard let side = YapFocusLoupe.side(
            frameWidth: frame.extent.width, frameHeight: frame.extent.height, viewportWidth: viewport.width, viewportHeight: viewport.height
        ) else { return frame }
        let middle = YapFocusAssistPicture.middle(of: frame, side: side)
        return assist.isAnything ? YapFocusAssistPicture.draw(assist, over: middle).composited(over: middle) : middle
    }
}
