import Foundation

// Curated built-in film stocks, film rebates, Camera Kits, and viewfinder EV compensation math.
// Strictly Foundation-only so all Optics math runs identically in host unit tests and app targets.

// MARK: - Built-in Film Stocks

/// A built-in, datasheet-inspired film emulsion generated deterministically into a 3D `YapCubeLUT`.
/// Zero external assets or network calls; ships ready to shoot on first launch alongside imported `.cube` files.
public struct YapBuiltInFilmStock: Identifiable, Equatable, Sendable {
    public struct Swatch: Equatable, Sendable {
        public let r: Double, g: Double, b: Double
        public init(_ r: Double, _ g: Double, _ b: Double) { self.r = r; self.g = g; self.b = b }
    }

    public let id: UUID
    public let code: String
    public let name: String
    public let subtitle: String
    public let isoLabel: String
    public let isMonochrome: Bool
    /// Accent colors for the visual film-strip chip (top shadow tone, bottom highlight tone).
    public let swatchLow: Swatch
    public let swatchHigh: Swatch
    /// Default aesthetic parameters when first chosen.
    public let defaultGrain: Double
    public let defaultHalation: Double
    public let defaultContrast: Double
    public let defaultWarmth: Double

    // Sensitometric parameters (internal to procedural 3D LUT synthesis)
    let toe: Float
    let shoulder: Float
    let contrast: Float
    let saturation: Float
    let shadowTint: (Float, Float, Float)
    let midTint: (Float, Float, Float)
    let highlightTint: (Float, Float, Float)
    let channelMatrix: ((Float, Float, Float), (Float, Float, Float), (Float, Float, Float))
    let bwWeights: (Float, Float, Float)

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }

    /// Stable recipe representation for this built-in stock with optional user tweaks.
    public func makeRecipe(
        strength: Double = 1.0,
        grain: Double? = nil,
        halation: Double? = nil,
        pushPull: Double = 0.0,
        warmth: Double? = nil,
        contrast: Double? = nil
    ) -> YapFilmRecipe {
        YapFilmRecipe(
            id: id,
            name: name,
            cubeFileName: YapFilmRecipe.cubeFileName(for: id),
            strength: strength,
            grain: grain ?? defaultGrain,
            halation: halation ?? defaultHalation,
            pushPull: pushPull,
            warmth: warmth ?? defaultWarmth,
            contrast: contrast ?? defaultContrast
        )!
    }

    /// Synthesizes a 3D color LUT (`side^3` RGB triplets) in ~1 ms.
    public func lut(side: Int = 17) -> YapCubeLUT {
        let clampedSide = max(2, min(33, side))
        let last = Float(clampedSide - 1)
        var values = [Float](repeating: 0, count: clampedSide * clampedSide * clampedSide * 3)
        var idx = 0
        for bIdx in 0..<clampedSide {
            let bIn = Float(bIdx) / last
            for gIdx in 0..<clampedSide {
                let gIn = Float(gIdx) / last
                for rIdx in 0..<clampedSide {
                    let rIn = Float(rIdx) / last
                    let (rOut, gOut, bOut) = transform(r: rIn, g: gIn, b: bIn)
                    values[idx] = rOut
                    values[idx + 1] = gOut
                    values[idx + 2] = bOut
                    idx += 3
                }
            }
        }
        return YapCubeLUT(side: clampedSide, values: values)!
    }

    private func transform(r: Float, g: Float, b: Float) -> (Float, Float, Float) {
        // 1. Filmic H&D tone curve (toe lift + midtone S-curve + smooth highlight roll-off)
        func hdCurve(_ x: Float) -> Float {
            let lifted = toe + x * (1.0 - toe)
            let centered = lifted - 0.5
            let curved = 0.5 + centered * (1.0 + contrast * (1.0 - 4.0 * centered * centered))
            let rolled = curved > 0.72
                ? 0.72 + (curved - 0.72) * (1.0 - shoulder * ((curved - 0.72) / 0.28))
                : curved
            return min(1.0, max(0.0, rolled))
        }

        var cr = hdCurve(r), cg = hdCurve(g), cb = hdCurve(b)

        // 2. Color matrix (emulsion dye crosstalk)
        let mr = channelMatrix.0.0 * cr + channelMatrix.0.1 * cg + channelMatrix.0.2 * cb
        let mg = channelMatrix.1.0 * cr + channelMatrix.1.1 * cg + channelMatrix.1.2 * cb
        let mb = channelMatrix.2.0 * cr + channelMatrix.2.1 * cg + channelMatrix.2.2 * cb
        cr = mr; cg = mg; cb = mb

        // 3. Saturation or Monochrome spectral filter
        let luma = 0.2126 * cr + 0.7152 * cg + 0.0722 * cb
        if isMonochrome {
            let mono = min(1, max(0, bwWeights.0 * cr + bwWeights.1 * cg + bwWeights.2 * cb))
            cr = mono; cg = mono; cb = mono
        } else {
            cr = luma + (cr - luma) * saturation
            cg = luma + (cg - luma) * saturation
            cb = luma + (cb - luma) * saturation
        }

        // 4. Three-zone split toning (shadows / midtones / highlights)
        let wLow = max(0, 1.0 - luma * 2.0)
        let wHigh = max(0, (luma - 0.5) * 2.0)
        let wMid = max(0, 1.0 - wLow - wHigh)

        cr += shadowTint.0 * wLow + midTint.0 * wMid + highlightTint.0 * wHigh
        cg += shadowTint.1 * wLow + midTint.1 * wMid + highlightTint.1 * wHigh
        cb += shadowTint.2 * wLow + midTint.2 * wMid + highlightTint.2 * wHigh

        return (min(1, max(0, cr)), min(1, max(0, cg)), min(1, max(0, cb)))
    }

    // MARK: - Curated Catalog (9 Distinct Stocks)

    public static let all: [YapBuiltInFilmStock] = [
        // 1. Portra 400 — Warm skin tones, gentle rolled highlights, subtle teal shadows
        YapBuiltInFilmStock(
            id: UUID(uuidString: "A1000001-4F11-4A01-9001-000000000001")!,
            code: "P400", name: "Portra 400", subtitle: "Warm skin & soft highlights", isoLabel: "ISO 400",
            isMonochrome: false,
            swatchLow: Swatch(0.22, 0.28, 0.27), swatchHigh: Swatch(0.95, 0.80, 0.64),
            defaultGrain: 0.22, defaultHalation: 0.12, defaultContrast: 0.0, defaultWarmth: 0.0,
            toe: 0.045, shoulder: 0.24, contrast: 0.12, saturation: 0.94,
            shadowTint: (-0.015, 0.012, 0.016),
            midTint: (0.022, 0.008, -0.014),
            highlightTint: (0.030, 0.014, -0.022),
            channelMatrix: ((1.03, 0.01, -0.02), (0.01, 1.00, -0.01), (-0.01, 0.02, 0.97)),
            bwWeights: (0.3, 0.59, 0.11)
        ),
        // 2. Gold 200 — Nostalgic golden daylight amber & warm consumer punch
        YapBuiltInFilmStock(
            id: UUID(uuidString: "A1000001-4F11-4A01-9001-000000000002")!,
            code: "G200", name: "Gold 200", subtitle: "Sunny golden nostalgia", isoLabel: "ISO 200",
            isMonochrome: false,
            swatchLow: Swatch(0.30, 0.22, 0.14), swatchHigh: Swatch(0.98, 0.82, 0.42),
            defaultGrain: 0.28, defaultHalation: 0.16, defaultContrast: 0.0, defaultWarmth: 0.0,
            toe: 0.032, shoulder: 0.18, contrast: 0.24, saturation: 1.12,
            shadowTint: (0.014, 0.002, -0.018),
            midTint: (0.034, 0.012, -0.030),
            highlightTint: (0.042, 0.026, -0.042),
            channelMatrix: ((1.06, 0.02, -0.03), (0.02, 1.01, -0.02), (-0.02, 0.01, 0.94)),
            bwWeights: (0.3, 0.59, 0.11)
        ),
        // 3. CineStill 800T — Tungsten cinema teal shadows + vivid crimson halation
        YapBuiltInFilmStock(
            id: UUID(uuidString: "A1000001-4F11-4A01-9001-000000000003")!,
            code: "800T", name: "CineStill 800T", subtitle: "Tungsten night & red halation", isoLabel: "ISO 800",
            isMonochrome: false,
            swatchLow: Swatch(0.08, 0.24, 0.32), swatchHigh: Swatch(0.95, 0.34, 0.28),
            defaultGrain: 0.34, defaultHalation: 0.68, defaultContrast: 0.0, defaultWarmth: 0.0,
            toe: 0.038, shoulder: 0.16, contrast: 0.30, saturation: 1.08,
            shadowTint: (-0.032, 0.018, 0.044),
            midTint: (-0.018, 0.006, 0.024),
            highlightTint: (0.032, -0.004, -0.018),
            channelMatrix: ((1.02, -0.02, 0.00), (-0.01, 1.02, 0.02), (0.00, 0.03, 1.04)),
            bwWeights: (0.3, 0.59, 0.11)
        ),
        // 4. Tri-X 400 — Classic punchy street monochrome with silver bite
        YapBuiltInFilmStock(
            id: UUID(uuidString: "A1000001-4F11-4A01-9001-000000000004")!,
            code: "TX400", name: "Tri-X 400", subtitle: "Punchy classic street B&W", isoLabel: "ISO 400",
            isMonochrome: true,
            swatchLow: Swatch(0.09, 0.09, 0.10), swatchHigh: Swatch(0.92, 0.91, 0.89),
            defaultGrain: 0.44, defaultHalation: 0.08, defaultContrast: 0.0, defaultWarmth: 0.0,
            toe: 0.015, shoulder: 0.14, contrast: 0.48, saturation: 0.0,
            shadowTint: (-0.008, -0.008, -0.006),
            midTint: (0.004, 0.004, 0.002),
            highlightTint: (0.012, 0.010, 0.006),
            channelMatrix: ((1, 0, 0), (0, 1, 0), (0, 0, 1)),
            bwWeights: (0.36, 0.54, 0.10)
        ),
        // 5. HP5 Soft — Wide-latitude documentary monochrome with silky grays
        YapBuiltInFilmStock(
            id: UUID(uuidString: "A1000001-4F11-4A01-9001-000000000005")!,
            code: "HP5", name: "HP5 Soft", subtitle: "Silky documentary monochrome", isoLabel: "ISO 400",
            isMonochrome: true,
            swatchLow: Swatch(0.20, 0.21, 0.22), swatchHigh: Swatch(0.84, 0.85, 0.86),
            defaultGrain: 0.30, defaultHalation: 0.0, defaultContrast: 0.0, defaultWarmth: 0.0,
            toe: 0.068, shoulder: 0.26, contrast: 0.14, saturation: 0.0,
            shadowTint: (0.004, 0.006, 0.010),
            midTint: (0.008, 0.008, 0.008),
            highlightTint: (-0.006, -0.006, -0.004),
            channelMatrix: ((1, 0, 0), (0, 1, 0), (0, 0, 1)),
            bwWeights: (0.28, 0.60, 0.12)
        ),
        // 6. Velvia 50 — Vivid slide chrome, deep emerald & vibrant sunset magenta
        YapBuiltInFilmStock(
            id: UUID(uuidString: "A1000001-4F11-4A01-9001-000000000006")!,
            code: "RVP50", name: "Velvia 50", subtitle: "Vivid slide-film color", isoLabel: "ISO 50",
            isMonochrome: false,
            swatchLow: Swatch(0.08, 0.30, 0.22), swatchHigh: Swatch(0.94, 0.38, 0.56),
            defaultGrain: 0.10, defaultHalation: 0.05, defaultContrast: 0.0, defaultWarmth: 0.0,
            toe: 0.008, shoulder: 0.10, contrast: 0.38, saturation: 1.34,
            shadowTint: (-0.014, 0.008, 0.014),
            midTint: (0.010, -0.008, 0.010),
            highlightTint: (0.018, -0.006, 0.012),
            channelMatrix: ((1.06, -0.03, 0.00), (-0.02, 1.07, -0.03), (0.01, -0.02, 1.05)),
            bwWeights: (0.3, 0.59, 0.11)
        ),
        // 7. Kodachrome 64 — Archival warm crimson, slate shadows, iconic density
        YapBuiltInFilmStock(
            id: UUID(uuidString: "A1000001-4F11-4A01-9001-000000000007")!,
            code: "KR64", name: "Kodachrome 64", subtitle: "Archival reds & slate depth", isoLabel: "ISO 64",
            isMonochrome: false,
            swatchLow: Swatch(0.16, 0.20, 0.26), swatchHigh: Swatch(0.86, 0.36, 0.24),
            defaultGrain: 0.16, defaultHalation: 0.08, defaultContrast: 0.0, defaultWarmth: 0.0,
            toe: 0.020, shoulder: 0.20, contrast: 0.34, saturation: 1.06,
            shadowTint: (-0.014, -0.006, 0.016),
            midTint: (0.020, 0.004, -0.012),
            highlightTint: (0.024, 0.014, -0.020),
            channelMatrix: ((1.08, -0.02, -0.02), (0.01, 0.99, 0.00), (-0.02, 0.02, 0.96)),
            bwWeights: (0.3, 0.59, 0.11)
        ),
        // 8. Ektar 100 — Ultra-fine modern punch, crisp azure & bold scarlet
        YapBuiltInFilmStock(
            id: UUID(uuidString: "A1000001-4F11-4A01-9001-000000000008")!,
            code: "EK100", name: "Ektar 100", subtitle: "Crisp fine-grain punch", isoLabel: "ISO 100",
            isMonochrome: false,
            swatchLow: Swatch(0.10, 0.26, 0.44), swatchHigh: Swatch(0.96, 0.44, 0.28),
            defaultGrain: 0.08, defaultHalation: 0.06, defaultContrast: 0.0, defaultWarmth: 0.0,
            toe: 0.018, shoulder: 0.12, contrast: 0.32, saturation: 1.24,
            shadowTint: (-0.018, 0.004, 0.022),
            midTint: (0.016, 0.002, -0.008),
            highlightTint: (0.022, 0.008, -0.012),
            channelMatrix: ((1.05, -0.02, -0.01), (-0.01, 1.02, 0.00), (-0.01, 0.01, 1.04)),
            bwWeights: (0.3, 0.59, 0.11)
        ),
        // 9. Superia 400 — Japanese street green-tinted shadows & airy pastel mids
        YapBuiltInFilmStock(
            id: UUID(uuidString: "A1000001-4F11-4A01-9001-000000000009")!,
            code: "S400", name: "Superia 400", subtitle: "Cool green shadows & Tokyo air", isoLabel: "ISO 400",
            isMonochrome: false,
            swatchLow: Swatch(0.12, 0.28, 0.20), swatchHigh: Swatch(0.84, 0.90, 0.86),
            defaultGrain: 0.26, defaultHalation: 0.10, defaultContrast: 0.0, defaultWarmth: 0.0,
            toe: 0.052, shoulder: 0.22, contrast: 0.18, saturation: 0.98,
            shadowTint: (-0.024, 0.030, 0.008),
            midTint: (-0.008, 0.014, 0.004),
            highlightTint: (0.014, 0.012, -0.006),
            channelMatrix: ((0.98, 0.02, 0.00), (-0.01, 1.04, -0.01), (0.00, 0.02, 1.00)),
            bwWeights: (0.3, 0.59, 0.11)
        ),
    ]

    public static func stock(id: UUID) -> YapBuiltInFilmStock? {
        all.first { $0.id == id }
    }

    public static func stock(idString: String) -> YapBuiltInFilmStock? {
        guard let uuid = UUID(uuidString: idString) else { return nil }
        return stock(id: uuid)
    }
}

// MARK: - Film Rebate & Date Stamp

/// Optional archival border or quartz date stamp applied at capture time (bypassed on documents).
public enum YapFilmRebateStyle: String, Codable, CaseIterable, Identifiable, Sendable {
    case none
    case film35
    case medium120
    case dateStamp

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .none: return "Clean"
        case .film35: return "35mm"
        case .medium120: return "120"
        case .dateStamp: return "Date"
        }
    }

    public var symbol: String {
        switch self {
        case .none: return "rectangle"
        case .film35: return "film"
        case .medium120: return "square.dashed"
        case .dateStamp: return "calendar"
        }
    }

    /// Formats a classic quartz data-back stamp like `'26 12 26`.
    public static func quartzDateString(_ date: Date, calendar: Calendar = .current) -> String {
        let comps = calendar.dateComponents([.year, .month, .day], from: date)
        let yy = (comps.year ?? 2026) % 100
        let mm = comps.month ?? 1
        let dd = comps.day ?? 1
        return String(format: "'%02d %02d %02d", yy, mm, dd)
    }
}

// MARK: - Camera Kits ("My Camera")

/// One-tap personal camera presets pairing housing theme, film stock, aspect ratio, rebate, and Natural optics.
public struct YapCameraKit: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let subtitle: String
    public let theme: YapCameraThemeID
    public let stockID: UUID?
    public let ratio: YapCameraAspectRatio
    public let rebate: YapFilmRebateStyle
    public let isNatural: Bool

    public static let all: [YapCameraKit] = [
        YapCameraKit(
            id: "everyday", name: "Everyday", subtitle: "Clean minimal glass",
            theme: .glass, stockID: nil, ratio: .native, rebate: .none, isNatural: false
        ),
        YapCameraKit(
            id: "leica-street", name: "Street B&W", subtitle: "Tri-X · 3:2 · 35mm",
            theme: .heritage, stockID: YapBuiltInFilmStock.all[3].id, ratio: .film35, rebate: .film35, isNatural: true
        ),
        YapCameraKit(
            id: "golden-hour", name: "Golden Hour", subtitle: "Portra 400 · 3:2 · Date",
            theme: .lightMeter, stockID: YapBuiltInFilmStock.all[0].id, ratio: .film35, rebate: .dateStamp, isNatural: true
        ),
        YapCameraKit(
            id: "midnight-cinema", name: "Night Cinema", subtitle: "800T · XPan · Halation",
            theme: .reel, stockID: YapBuiltInFilmStock.all[2].id, ratio: .panorama, rebate: .none, isNatural: false
        ),
        YapCameraKit(
            id: "tokyo-pocket", name: "Pocket Point", subtitle: "Superia · 4:3 · Date",
            theme: .dataBack, stockID: YapBuiltInFilmStock.all[8].id, ratio: .native, rebate: .dateStamp, isNatural: false
        ),
        YapCameraKit(
            id: "medium-slide", name: "Medium Format", subtitle: "Velvia · 1:1 · 120",
            theme: .plate, stockID: YapBuiltInFilmStock.all[5].id, ratio: .square, rebate: .medium120, isNatural: true
        ),
    ]
}

// MARK: - Exposure Compensation Policy

/// Pure math for vertical viewfinder drag EV compensation (−2.0 to +2.0 stops, 0.1 EV detents).
public enum YapExposureCompensationPolicy {
    public static let range: ClosedRange<Double> = -2.0...2.0
    public static let step: Double = 0.1
    public static let pointsPerStop: Double = 85.0
    public static let activationDeadzone: Double = 14.0

    public static func clamped(_ ev: Double, deviceMin: Double = -2.0, deviceMax: Double = 2.0) -> Double {
        guard ev.isFinite else { return 0 }
        let lo = max(range.lowerBound, deviceMin)
        let hi = min(range.upperBound, deviceMax)
        guard lo <= hi else { return 0 }
        let quantized = (ev / step).rounded() * step
        let clamped = min(hi, max(lo, quantized))
        return abs(clamped) < 0.05 ? 0 : clamped
    }

    /// Maps a vertical drag delta (negative = dragging up = brighter) to a new quantized EV value.
    public static func adjusted(from startEV: Double, verticalTranslation: Double, deviceMin: Double = -2.0, deviceMax: Double = 2.0) -> Double {
        let raw = startEV - (verticalTranslation / pointsPerStop)
        return clamped(raw, deviceMin: deviceMin, deviceMax: deviceMax)
    }

    public static func label(for ev: Double) -> String {
        let q = clamped(ev)
        if q == 0 { return "0.0 EV" }
        return String(format: "%+.1f EV", q)
    }
}
