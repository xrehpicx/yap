import Foundation

// Natural: a photo with less done to it. How it is taken is settled for each one, as the shutter is
// pressed, from what the camera can do at that moment.
//
//   processed   iOS still develops the photo, but fast: it does not merge several exposures into one.
//               Every camera can do this.
//   sensor      what the sensor saw, developed by Yap, which adds next to no sharpening. iOS allows it
//               only without any zoom, and ends Yap for asking when it does not.
//
// The user is told neither. It says Natural either way.

/// What the camera says of itself as the shutter is pressed.
public struct YapNaturalOpticsConditions: Equatable, Sendable {
    /// The raw formats on offer that are the sensor's own, in the camera's order.
    public var bayerFormats: [UInt32]
    /// As the device counts it: 1 is its widest lens.
    public var rawZoom: Double
    public var scaleAndCrop: Double
    public var isZooming: Bool
    /// Memory Yap can still take before iOS ends it.
    public var freeBytes: UInt64
    /// The longer side of the photo that would be taken.
    public var photoLongEdge: Int

    public init(bayerFormats: [UInt32], rawZoom: Double, scaleAndCrop: Double, isZooming: Bool = false, freeBytes: UInt64, photoLongEdge: Int) {
        self.bayerFormats = bayerFormats
        self.rawZoom = rawZoom
        self.scaleAndCrop = scaleAndCrop
        self.isZooming = isZooming
        self.freeBytes = freeBytes
        self.photoLongEdge = photoLongEdge
    }
}

public enum YapNaturalOpticsPlan: Equatable, Sendable {
    /// Natural is off: the photo is the camera's as ever.
    case standard
    case processed
    /// With the camera's own file beside it, in case this cannot be developed.
    case sensor(format: UInt32)

    public static let label = "Natural"
    /// Developing takes a good part of this.
    public static let minimumFreeBytes: UInt64 = 300 * 1_024 * 1_024
    /// About twelve megapixels.
    public static let maximumLongEdge = 4_300

    public static func plan(isOn: Bool, _ conditions: YapNaturalOpticsConditions) -> YapNaturalOpticsPlan {
        guard isOn else { return .standard }
        // Exactly 1, both of them: iOS does not go by nearly.
        guard let format = conditions.bayerFormats.first, conditions.rawZoom == 1, conditions.scaleAndCrop == 1,
              !conditions.isZooming, conditions.freeBytes >= minimumFreeBytes,
              (1...maximumLongEdge).contains(conditions.photoLongEdge) else { return .processed }
        return .sensor(format: format)
    }

    public var isNatural: Bool { self != .standard }

    /// How what the sensor saw is developed.
    public enum Develop {
        /// None of the lift iOS gives the middle tones by itself.
        public static let boostAmount: Float = 0
        public static let sharpnessAmount: Float = 0.1
    }

    /// What every Natural photo is drawn with, whichever way it was taken: slightly deeper shadows and
    /// quieter colours. Black, white and every grey keep to themselves.
    public static let grade: YapFilmGrade = {
        let side = YapCubeLUT.storedSide, last = Double(side - 1)
        func curve(_ index: Int) -> Double {
            let value = Double(index) / last
            return value + 0.07 * 2 * value * (1 - value) * (2 * value - 1)
        }
        var table: [Float] = []
        table.reserveCapacity(side * side * side * 4)
        for blue in 0..<side {
            for green in 0..<side {
                for red in 0..<side {
                    let (r, g, b) = (curve(red), curve(green), curve(blue))
                    let grey = 0.2126 * r + 0.7152 * g + 0.0722 * b
                    for channel in [r, g, b] { table.append(Float(min(1, max(0, grey + (channel - grey) * 0.94)))) }
                    table.append(1)
                }
            }
        }
        return YapFilmGrade(side: side, table: table.withUnsafeBufferPointer { Data(buffer: $0) }, grain: 0)
    }()
}
