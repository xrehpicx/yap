import Foundation

// A film recipe: a colour table from a `.cube` file, how much of it, and a little grain, warmth and
// contrast. It is put into the photo as it is taken, before Yap keeps it (`YapFilmDeveloper`), and so
// not over anything that is there to be read (`YapFilmRecipe.isBypassed`).
//
// Day Look is something else (`YapDayLook`): it is only ever drawn over a photo, also over one that
// was taken with a recipe, and has no grain.

public struct YapFilmRecipe: Codable, Equatable, Identifiable, Sendable {
    public static let strengthBounds = 0.0...1.0
    public static let grainBounds = 0.0...1.0
    public static let halationBounds = 0.0...1.0
    public static let pushPullBounds = -2.0...3.0
    public static let tweakBounds = -1.0...1.0
    public static let maxNameLength = 40

    public let id: UUID
    /// What the user calls it. Nothing that is not to be seen, and never in the log.
    public private(set) var name: String
    /// The table's own file, which Yap named: `<UUID>.yapcube`.
    public let cubeFileName: String
    public var strength: Double { didSet { strength = Self.bounded(strength, Self.strengthBounds, else: 1) } }
    public var grain: Double { didSet { grain = Self.bounded(grain, Self.grainBounds, else: 0) } }
    /// Warm crimson glow around bright specular highlights, as on tungsten cinema emulsions.
    public var halation: Double { didSet { halation = Self.bounded(halation, Self.halationBounds, else: 0) } }
    /// Push (+) or pull (-) development in stops (−2 to +3).
    public var pushPull: Double { didSet { pushPull = Self.bounded(pushPull, Self.pushPullBounds, else: 0) } }
    /// Cool below zero, warm above.
    public var warmth: Double { didSet { warmth = Self.bounded(warmth, Self.tweakBounds, else: 0) } }
    public var contrast: Double { didSet { contrast = Self.bounded(contrast, Self.tweakBounds, else: 0) } }

    /// `nil` for a file that is not named as Yap names them.
    public init?(
        id: UUID = UUID(), name: String, cubeFileName: String,
        strength: Double = 1, grain: Double = 0, halation: Double = 0, pushPull: Double = 0,
        warmth: Double = 0, contrast: Double = 0
    ) {
        guard Self.isCubeFileName(cubeFileName) else { return nil }
        self.id = id
        self.name = Self.cleaned(name)
        self.cubeFileName = cubeFileName
        self.strength = Self.bounded(strength, Self.strengthBounds, else: 1)
        self.grain = Self.bounded(grain, Self.grainBounds, else: 0)
        self.halation = Self.bounded(halation, Self.halationBounds, else: 0)
        self.pushPull = Self.bounded(pushPull, Self.pushPullBounds, else: 0)
        self.warmth = Self.bounded(warmth, Self.tweakBounds, else: 0)
        self.contrast = Self.bounded(contrast, Self.tweakBounds, else: 0)
    }

    private enum CodingKeys: String, CodingKey { case id, name, cubeFileName, strength, grain, halation, pushPull, warmth, contrast }

    /// Every number is held to its bounds again, and the file to its name: this was on disk.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        func number(_ key: CodingKeys, else other: Double) -> Double { (try? values.decode(Double.self, forKey: key)) ?? other }
        guard let recipe = YapFilmRecipe(
            id: try values.decode(UUID.self, forKey: .id), name: (try? values.decode(String.self, forKey: .name)) ?? "",
            cubeFileName: try values.decode(String.self, forKey: .cubeFileName), strength: number(.strength, else: 1),
            grain: number(.grain, else: 0), halation: number(.halation, else: 0), pushPull: number(.pushPull, else: 0),
            warmth: number(.warmth, else: 0), contrast: number(.contrast, else: 0)
        ) else {
            throw DecodingError.dataCorruptedError(forKey: .cubeFileName, in: values, debugDescription: "not a table's file")
        }
        self = recipe
    }

    private static func bounded(_ value: Double, _ bounds: ClosedRange<Double>, else other: Double) -> Double {
        value.isFinite ? min(bounds.upperBound, max(bounds.lowerBound, value)) : other
    }

    // MARK: Names

    public static func cubeFileName(for id: UUID) -> String { "\(id.uuidString).yapcube" }

    /// Only what `cubeFileName(for:)` makes: no folder, no dots and nothing after it.
    public static func isCubeFileName(_ name: String) -> Bool {
        name.range(
            of: #"\A[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}\.yapcube\z"#, options: .regularExpression
        ) != nil
    }

    /// A name from a file, on one line and without what cannot be seen: control characters, and the
    /// ones that turn the text round them the other way.
    public static func cleaned(_ name: String) -> String {
        var kept = String.UnicodeScalarView()
        // One letter can carry any number of marks, so these are counted and not letters.
        for scalar in name.unicodeScalars.prefix(1_024) {
            switch scalar.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator, .spaceSeparator: kept.append(" ")
            case .format, .surrogate, .privateUse, .unassigned: continue
            default: kept.append(scalar)
            }
        }
        let words = String(kept).split(separator: " ").joined(separator: " ")
        let short = String(String.UnicodeScalarView(words.unicodeScalars.prefix(maxNameLength)))
            .trimmingCharacters(in: .whitespaces)
        return short.isEmpty ? "Film" : short
    }

    // MARK: What It Does

    /// Nothing that is there to be read is taken with a recipe, by the rule Day Look has. It cannot be
    /// taken out of the photo again.
    ///
    /// - Parameter kind: what the photo is taken as.
    /// - Parameter hasPage: there is a page's edge on the screen.
    public static func isBypassed(kind: YapVisualMomentKind, hasPage: Bool) -> Bool {
        YapLookBypass.isDocument(kind: kind.rawValue, hasPage: hasPage)
    }

    /// The recipe over `table`, as one table of red, green, blue and alpha for the filter.
    public func grade(_ table: YapCubeLUT) -> YapFilmGrade {
        let side = table.side, last = Float(side - 1)
        let strength = Float(strength), warm = Float(warmth) * 0.08
        let push = Float(pushPull)
        // Pushing film (+EV) raises gain and deepens midtone contrast; pulling (-EV) softens highlights and opens shadows.
        let exposureGain = powf(2.0, push * 0.42)
        let curve = Float(contrast) * 0.5 + (push > 0 ? push * 0.09 : push * 0.06)
        var graded = [Float](repeating: 1, count: side * side * side * 4)
        table.values.withUnsafeBufferPointer { film in
            graded.withUnsafeMutableBufferPointer { out in
                var from = 0, to = 0
                for blue in 0..<side {
                    for green in 0..<side {
                        for red in 0..<side {
                            func channel(_ plain: Int, _ offset: Int) -> Float {
                                let start = Float(plain) / last
                                var mixed = start + (film[from + offset] - start) * strength
                                if push != 0 {
                                    // Soft-shoulder filmic push/pull in pseudo-linear light.
                                    let lin = powf(max(0, mixed), 2.2) * exposureGain
                                    let shoulder = lin / (1.0 + max(0, lin - 0.85) * 0.55)
                                    mixed = powf(min(1, max(0, shoulder)), 1.0 / 2.2)
                                }
                                // Darker below the middle and lighter above it, and neither at the ends.
                                return mixed + curve * 2 * mixed * (1 - mixed) * (2 * mixed - 1)
                            }
                            let r = channel(red, 0), g = channel(green, 1), b = channel(blue, 2)
                            let grey = 0.2126 * r + 0.7152 * g + 0.0722 * b
                            let shift = warm * 4 * grey * (1 - grey)
                            out[to] = min(1, max(0, r + shift))
                            out[to + 1] = min(1, max(0, g))
                            out[to + 2] = min(1, max(0, b - shift))
                            from += 3
                            to += 4
                        }
                    }
                }
            }
        }
        return YapFilmGrade(
            side: side,
            table: graded.withUnsafeBufferPointer { Data(buffer: $0) },
            grain: grain,
            halation: halation
        )
    }
}

/// A recipe as it is drawn.
public struct YapFilmGrade: Equatable, Sendable {
    public let side: Int
    /// Four numbers to a colour, for `CIColorCubeWithColorSpace`.
    public let table: Data
    /// `0...1` of `YapFilmGrain`'s most.
    public let grain: Double
    /// `0...1` highlight halation glow strength.
    public let halation: Double

    public init(side: Int, table: Data, grain: Double, halation: Double = 0) {
        self.side = side
        self.table = table
        self.grain = grain
        self.halation = halation
    }
}

/// The grain, in the pixels of the photo that is kept. Finer grain, or more of it, would push a photo
/// over the 1 MB Yap keeps, and it would be made softer to fit.
public enum YapFilmGrain {
    /// How far the noise is spread out, in pixels.
    public static let radius = 0.8
    /// How far from grey the noise goes, before it is spread out, at the most there is.
    public static let maxAmount = 0.9
}

/// Who gets to see the recipes. The one that is chosen goes on being used under Privacy Lock; what
/// they are called, the page with them and new files are for when it is off.
public enum YapFilmRecipeAccess {
    /// The saved settings say that the lock is off. Missing or unreadable ones count as locked.
    public static func isOpen(_ store: YapSharedStore) -> Bool { store.isPrivacyLockConfirmedOff() }

    /// What may be shown of `recipes`.
    public static func shown(_ recipes: [YapFilmRecipe], isOpen: Bool) -> [YapFilmRecipe] { isOpen ? recipes : [] }
}
