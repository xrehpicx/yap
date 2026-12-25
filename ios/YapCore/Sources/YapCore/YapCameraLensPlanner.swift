import Foundation

// The lens picker of Yap's cameras: which stops to offer (0.5×, 1×, 2×, 3× or 5×), which
// zoom the camera opens on, and what the picker says while the zoom is somewhere between.
//
// A back camera made of several lenses is one device to AVFoundation, and its zoom factor
// counts from the widest lens: on an iPhone with an ultra-wide, a zoom factor of 1.0 is the
// ultra-wide (0.5× to the user) and the main lens starts where the device switches over to
// it, usually at 2.0. Nothing here touches AVFoundation, so all of it can be unit tested:
// the cameras hand in what the device says about itself and get the stops back.

/// One stop in the lens picker.
public struct YapCameraLensOption: Identifiable, Equatable, Hashable, Sendable {
    public var id: String
    /// What the user calls it: 0.5, 1, 2, 3, 5.
    public var displayFactor: Double
    /// The device's zoom factor for it (`AVCaptureDevice.videoZoomFactor`).
    public var rawZoomFactor: Double
    /// `"0.5"`, `"1"`, `"2"`, `"3"`, `"5"`.
    public var label: String

    public init(id: String, displayFactor: Double, rawZoomFactor: Double, label: String) {
        self.id = id
        self.displayFactor = displayFactor
        self.rawZoomFactor = rawZoomFactor
        self.label = label
    }

    public init(displayFactor: Double, rawZoomFactor: Double) {
        let label = YapCameraLensPlanner.stopLabel(displayFactor)
        self.init(id: label, displayFactor: displayFactor, rawZoomFactor: rawZoomFactor, label: label)
    }
}

/// Everything a camera needs to know about one device's zoom: the stops, where it opens,
/// and how far a pinch may go. Made once from what the device says about itself.
public struct YapCameraZoomSetup: Equatable, Sendable {
    /// The stops in the picker. Empty when no picker is shown: the front camera.
    public var options: [YapCameraLensOption]
    /// The device zoom factor that is 1× to the user.
    public var wideRawFactor: Double
    /// The device zoom factor the camera opens on. Always 1×.
    public var defaultRawFactor: Double
    public var minRawFactor: Double
    /// As far as a pinch zooms in.
    public var maxPinchRawFactor: Double

    /// A camera nothing is known about yet: no stops, and no zoom.
    public static let none = YapCameraZoomSetup(
        hasUltraWide: false, switchOverZoomFactors: [], minZoom: 1, maxZoom: 1, showsLensPicker: false
    )

    public init(
        hasUltraWide: Bool,
        switchOverZoomFactors: [Double],
        minZoom: Double,
        maxZoom: Double,
        showsLensPicker: Bool = true
    ) {
        let low = minZoom.isFinite && minZoom > 0 ? minZoom : 1.0
        options = showsLensPicker
            ? YapCameraLensPlanner.options(
                hasUltraWide: hasUltraWide, switchOverZoomFactors: switchOverZoomFactors,
                minZoom: minZoom, maxZoom: maxZoom
            )
            : []
        defaultRawFactor = YapCameraLensPlanner.defaultZoomFactor(
            hasUltraWide: hasUltraWide, switchOverZoomFactors: switchOverZoomFactors,
            minZoom: minZoom, maxZoom: maxZoom
        )
        // 1× is where the camera opens: the main lens, kept inside what the device allows.
        wideRawFactor = defaultRawFactor
        minRawFactor = low
        maxPinchRawFactor = YapCameraLensPlanner.maxPinchZoomFactor(
            wideRawFactor: wideRawFactor, minZoom: minZoom, maxZoom: maxZoom
        )
    }

    /// A zoom asked for by a pinch or a stop, kept inside what the camera allows.
    public func clamped(_ raw: Double) -> Double {
        YapCameraLensPlanner.clampedZoom(raw, minZoom: minRawFactor, maxZoom: maxPinchRawFactor)
    }

    /// The stop the zoom is on.
    public func activeLensID(forRawZoom raw: Double) -> String? {
        YapCameraLensPlanner.activeLensID(forRawZoom: raw, options: options)
    }

    /// What `option` says in the picker with the zoom at `raw`: the live zoom on the stop
    /// that is selected (`1.4×`), its own number on the others (`.5`, `2`).
    public func title(for option: YapCameraLensOption, rawZoom raw: Double) -> String {
        guard option.id == activeLensID(forRawZoom: raw) else {
            return YapCameraLensPlanner.formattedZoom(option.displayFactor, isSelected: false)
        }
        // Exactly on the stop, it says the stop's own name: a lens at 2.9× is "3×".
        let onStop = abs(raw - option.rawZoomFactor) <= option.rawZoomFactor * 0.01
        let display = onStop
            ? option.displayFactor
            : YapCameraLensPlanner.displayFactor(forRawZoom: raw, wideRawFactor: wideRawFactor)
        return YapCameraLensPlanner.formattedZoom(display, isSelected: true)
    }

    /// The zoom as the user counts it, for a readout: on a stop its own number, and between two what
    /// it is by now. A camera with one lens is on 1×.
    public func displayFactor(forRawZoom raw: Double) -> Double {
        guard !options.isEmpty else { return 1 }
        return options.first { abs(raw - $0.rawZoomFactor) <= $0.rawZoomFactor * 0.01 }?.displayFactor
            ?? YapCameraLensPlanner.displayFactor(forRawZoom: raw, wideRawFactor: wideRawFactor)
    }
}

public enum YapCameraLensPlanner {
    /// A 2× crop this close to a real lens is that lens.
    public static let coveredByLensTolerance = 0.15
    /// Stops closer together than this are one stop.
    public static let minimumStopSpacing = 0.25
    /// A pinch goes no further than this, so the picture stays crisp.
    public static let maximumPinchDisplayZoom = 10.0

    /// The device zoom factor of the main lens, which is 1× to the user: where the device
    /// switches from the ultra-wide to it, or 1.0 on a camera without an ultra-wide.
    public static func wideRawFactor(hasUltraWide: Bool, switchOverZoomFactors: [Double]) -> Double {
        guard hasUltraWide else { return 1.0 }
        let first = switchOverZoomFactors.first ?? 2.0
        return first.isFinite && first > 0 ? first : 2.0
    }

    /// The stops to offer, widest first.
    ///
    /// - Parameters:
    ///   - hasUltraWide: the device has an ultra-wide lens, so its zoom counts from it.
    ///   - switchOverZoomFactors: where the device changes lens, in its own zoom factors
    ///     (`virtualDeviceSwitchOverVideoZoomFactors`). Empty for a single lens.
    ///   - minZoom / maxZoom: what the device can be set to.
    public static func options(
        hasUltraWide: Bool,
        switchOverZoomFactors: [Double],
        minZoom: Double,
        maxZoom: Double
    ) -> [YapCameraLensOption] {
        let minZoom = minZoom.isFinite && minZoom > 0 ? minZoom : 1.0
        let maxZoom = max(minZoom, maxZoom.isFinite ? maxZoom : minZoom)
        let wide = wideRawFactor(hasUltraWide: hasUltraWide, switchOverZoomFactors: switchOverZoomFactors)
        let switchOvers = switchOverZoomFactors.filter { $0.isFinite && $0 > 0 }.sorted()
        // Each stop with how much it counts when two are too close to keep both: the main
        // lens most, then a real lens, then a crop.
        var stops: [(option: YapCameraLensOption, weight: Int)] = []

        // The ultra-wide.
        if hasUltraWide, minZoom < wide {
            let raw = max(minZoom, 1.0)
            stops.append((YapCameraLensOption(displayFactor: cleanStop(raw / wide), rawZoomFactor: raw), 2))
        }

        // The main lens, always.
        stops.append((YapCameraLensOption(displayFactor: 1.0, rawZoomFactor: clamp(wide, minZoom, maxZoom)), 3))

        // Every lens past the main one: a telephoto at 2×, 2.5×, 3× or 5×.
        let telephotos = switchOvers.filter { $0 > wide * 1.01 && $0 <= maxZoom }
        // 2×, cut out of the middle of the main lens, unless a real lens is there already.
        let twice = wide * 2.0
        let isCovered = telephotos.contains { abs($0 / wide - 2.0) <= coveredByLensTolerance }
        if twice <= maxZoom, !isCovered {
            stops.append((YapCameraLensOption(displayFactor: 2.0, rawZoomFactor: twice), 1))
        }
        for raw in telephotos {
            stops.append((YapCameraLensOption(displayFactor: cleanStop(raw / wide), rawZoomFactor: raw), 2))
        }

        // Widest first, and no two on top of each other.
        stops.sort {
            $0.option.displayFactor != $1.option.displayFactor
                ? $0.option.displayFactor < $1.option.displayFactor
                : $0.weight > $1.weight
        }
        var kept: [(option: YapCameraLensOption, weight: Int)] = []
        for stop in stops {
            if let last = kept.last, stop.option.displayFactor - last.option.displayFactor < minimumStopSpacing {
                if stop.weight > last.weight {
                    kept[kept.count - 1] = stop
                }
                continue
            }
            kept.append(stop)
        }
        return kept.map(\.option)
    }

    /// The zoom the camera opens on: the main lens, 1×. Never the ultra-wide.
    public static func defaultZoomFactor(
        hasUltraWide: Bool,
        switchOverZoomFactors: [Double],
        minZoom: Double,
        maxZoom: Double
    ) -> Double {
        let minZoom = minZoom.isFinite && minZoom > 0 ? minZoom : 1.0
        let maxZoom = max(minZoom, maxZoom.isFinite ? maxZoom : minZoom)
        let wide = wideRawFactor(hasUltraWide: hasUltraWide, switchOverZoomFactors: switchOverZoomFactors)
        return clamp(wide, minZoom, maxZoom)
    }

    /// How far a pinch may zoom in, as a device zoom factor: ten times the main lens, and
    /// never past what the device can do.
    public static func maxPinchZoomFactor(wideRawFactor: Double, minZoom: Double, maxZoom: Double) -> Double {
        let minZoom = minZoom.isFinite && minZoom > 0 ? minZoom : 1.0
        let maxZoom = max(minZoom, maxZoom.isFinite ? maxZoom : minZoom)
        let wide = wideRawFactor.isFinite && wideRawFactor > 0 ? wideRawFactor : 1.0
        return clamp(wide * maximumPinchDisplayZoom, minZoom, maxZoom)
    }

    /// A zoom asked for by a pinch, kept inside what the camera allows.
    public static func clampedZoom(_ raw: Double, minZoom: Double, maxZoom: Double) -> Double {
        guard raw.isFinite else { return minZoom }
        return clamp(raw, minZoom, max(minZoom, maxZoom))
    }

    /// What the user calls a device zoom factor: 2.0 on a camera whose main lens starts at
    /// 2.0 is 1×.
    public static func displayFactor(forRawZoom raw: Double, wideRawFactor: Double) -> Double {
        guard wideRawFactor.isFinite, wideRawFactor > 0, raw.isFinite else { return 1.0 }
        return raw / wideRawFactor
    }

    /// The text on a stop in the picker. The selected one says where the zoom is right
    /// now, with the sign (`1×`, `0.5×`, `1.4×`); the others are a bare number, and a
    /// half is written as Camera writes it (`.5`, `2`).
    public static func formattedZoom(_ displayFactor: Double, isSelected: Bool) -> String {
        let number = stopLabel(displayFactor)
        if isSelected {
            return number + "×"
        }
        return number.hasPrefix("0.") ? String(number.dropFirst()) : number
    }

    /// The stop the zoom is on: the longest lens that has been reached. Zoomed to 1.4× the
    /// camera is still on the main lens, and that is the stop that says `1.4×`.
    public static func activeLensID(forRawZoom raw: Double, options: [YapCameraLensOption]) -> String? {
        guard let first = options.first else { return nil }
        guard raw.isFinite else { return first.id }
        var active = first
        for option in options where option.rawZoomFactor <= raw * 1.01 {
            if option.rawZoomFactor >= active.rawZoomFactor {
                active = option
            }
        }
        return active.id
    }

    // MARK: Numbers

    /// A lens named as lenses are: to the nearest half (2.5, 3, 5), and anything under one
    /// to the nearest tenth (0.5).
    static func cleanStop(_ displayFactor: Double) -> Double {
        guard displayFactor.isFinite, displayFactor > 0 else { return 1.0 }
        if displayFactor < 1 {
            return max(0.1, (displayFactor * 10).rounded() / 10)
        }
        return (displayFactor * 2).rounded() / 2
    }

    /// One decimal, and none when it is a whole number: `0.5`, `1`, `1.4`, `10`.
    static func stopLabel(_ displayFactor: Double) -> String {
        guard displayFactor.isFinite else { return "1" }
        let tenths = (max(0, displayFactor) * 10).rounded()
        if tenths.truncatingRemainder(dividingBy: 10) == 0 {
            return String(Int(tenths / 10))
        }
        return "\(Int(tenths / 10)).\(Int(tenths.truncatingRemainder(dividingBy: 10)))"
    }

    private static func clamp(_ value: Double, _ low: Double, _ high: Double) -> Double {
        min(max(value, low), max(low, high))
    }
}

/// How far the camera of Spaces zooms, and the stops it offers, all as the user counts them: 1× is the main lens.
/// ARKit looks through one camera, so the stops are crops of it unless that camera has an ultra-wide too.
public struct YapSpaceZoomRange: Equatable, Sendable {
    /// The device zoom factor that is 1× to the user.
    public let unitFactor: Double
    public let minDisplay: Double
    public let maxDisplay: Double
    /// Widest first.
    public let stops: [Double]

    /// A camera that cannot be zoomed, or none.
    public static let none = YapSpaceZoomRange(hasUltraWide: false, switchOverZoomFactors: [], minZoom: 1, maxZoom: 1, limit: 1)

    /// - Parameters:
    ///   - switchOverZoomFactors / minZoom / maxZoom: what the device says about itself, in its own zoom factors.
    ///   - limit: as far as it may be zoomed in, as the user counts it. A room is found again by what is in the picture.
    public init(hasUltraWide: Bool, switchOverZoomFactors: [Double], minZoom: Double, maxZoom: Double, limit: Double) {
        let low = minZoom.isFinite && minZoom > 0 ? minZoom : 1.0
        let high = maxZoom.isFinite ? max(low, maxZoom) : low
        let wide = YapCameraLensPlanner.wideRawFactor(hasUltraWide: hasUltraWide, switchOverZoomFactors: switchOverZoomFactors)
        let unit = min(max(wide, low), high)
        let widest = low / unit
        let closest = max(1.0, min(high / unit, limit))
        let wanted: [Double] = widest <= 0.6 ? [0.5, 1.0, 2.0, 3.0] : [1.0, 1.5, 2.0, 3.0]
        unitFactor = unit
        minDisplay = widest
        maxDisplay = closest
        stops = wanted.filter { stop in stop >= widest - 0.1 && stop <= closest + 0.01 }
    }

    /// There is something to choose between.
    public var canZoom: Bool { stops.count > 1 }

    public func clamped(_ display: Double) -> Double {
        guard display.isFinite else { return 1 }
        return min(max(display, minDisplay), maxDisplay)
    }

    /// What the device is set to for a zoom as the user counts it.
    public func factor(for display: Double) -> Double { clamped(display) * unitFactor }

    /// The stop the zoom is on: the longest that has been reached.
    public func activeStop(at display: Double) -> Double? {
        stops.last { stop in stop <= display * 1.01 } ?? stops.first
    }

    /// What `stop` says: the zoom as it is right now on the one it is on (`1.4×`), its own on the others.
    public func title(for stop: Double, at display: Double) -> String {
        let shown = stop == activeStop(at: display) ? display : stop
        return YapCameraLensPlanner.formattedZoom(shown, isSelected: true)
    }
}
