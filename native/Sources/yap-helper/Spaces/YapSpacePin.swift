import Foundation
#if canImport(YapCore)
import YapCore
#endif

/// Three-dimensional stickers that every Yap can build by itself, so nothing has to be sent for them.
public enum YapSpacePreset: String, Codable, CaseIterable, Sendable, Identifiable {
    case caret, star, heart, flag, bulb, arrow, bell, gift

    public var id: String { rawValue }
    public var label: String { rawValue.capitalized }

    public var symbol: String {
        switch self {
        case .caret: return "character.cursor.ibeam"
        case .star: return "star.fill"
        case .heart: return "heart.fill"
        case .flag: return "flag.fill"
        case .bulb: return "lightbulb.fill"
        case .arrow: return "arrow.down"
        case .bell: return "bell.fill"
        case .gift: return "gift.fill"
        }
    }

    public var rgb: UInt32 {
        switch self {
        case .caret: return 0xFF5A1F
        case .star, .bulb: return 0xD9A21B
        case .heart: return 0xC94F6D
        case .flag: return 0x3B7DD8
        case .arrow: return 0x4F9D5B
        case .bell: return 0x2F9C95
        case .gift: return 0x6B5BD2
        }
    }
}

/// Visual customization for any pin in a Space: paper/typography/layout for Notes,
/// frames for Photos & Videos, die-cut outlines for Cut-Out Stickers, and color/finish for 3D Stickers.
public struct YapSpacePinStyle: Codable, Equatable, Hashable, Sendable {
    public enum Paper: String, Codable, CaseIterable, Sendable, Identifiable {
        case cream, sticky, blush, mint, sky, charcoal, glass, blueprint

        public var id: String { rawValue }

        public var label: String {
            switch self {
            case .cream: return "Cream"
            case .sticky: return "Sticky"
            case .blush: return "Blush"
            case .mint: return "Mint"
            case .sky: return "Sky"
            case .charcoal: return "Charcoal"
            case .glass: return "Glass"
            case .blueprint: return "Blueprint"
            }
        }

        public var backgroundRGB: UInt32 {
            switch self {
            case .cream: return 0xFBF7EE
            case .sticky: return 0xFFF3A1
            case .blush: return 0xFDE4E6
            case .mint: return 0xE3F4EA
            case .sky: return 0xE3F0FC
            case .charcoal: return 0x1A1B1F
            case .glass: return 0x1E222A
            case .blueprint: return 0x173B66
            }
        }

        public var inkRGB: UInt32 {
            switch self {
            case .charcoal, .glass, .blueprint: return 0xF6F4EE
            default: return 0x141414
            }
        }

        public var secondaryInkRGB: UInt32 {
            switch self {
            case .charcoal: return 0xA8A6A0
            case .glass: return 0xD0D6E0
            case .blueprint: return 0xA8CCF0
            default: return 0x6E5B45
            }
        }

        public var lineRGB: UInt32 {
            switch self {
            case .charcoal: return 0x32343D
            case .glass: return 0xFFFFFF
            case .blueprint: return 0x356AA3
            case .sticky: return 0xE7D473
            case .blush: return 0xECC6CA
            case .mint: return 0xC2E0CE
            case .sky: return 0xC2D9EE
            case .cream: return 0xE6DCC8
            }
        }

        public var isDark: Bool {
            switch self {
            case .charcoal, .glass, .blueprint: return true
            default: return false
            }
        }

        public var isTranslucent: Bool { self == .glass }
    }

    public enum FontStyle: String, Codable, CaseIterable, Sendable, Identifiable {
        case sans, serif, mono, handwritten, rounded

        public var id: String { rawValue }

        public var label: String {
            switch self {
            case .sans: return "Sans"
            case .serif: return "Serif"
            case .mono: return "Mono"
            case .handwritten: return "Script"
            case .rounded: return "Rounded"
            }
        }
    }

    public enum Alignment: String, Codable, CaseIterable, Sendable, Identifiable {
        case leading, center, trailing

        public var id: String { rawValue }

        public var label: String {
            switch self {
            case .leading: return "Left"
            case .center: return "Center"
            case .trailing: return "Right"
            }
        }

        public var symbol: String {
            switch self {
            case .leading: return "text.alignleft"
            case .center: return "text.aligncenter"
            case .trailing: return "text.alignright"
            }
        }
    }

    public enum Decoration: String, Codable, CaseIterable, Sendable, Identifiable {
        case stripe, ruled, grid, header, clean

        public var id: String { rawValue }

        public var label: String {
            switch self {
            case .stripe: return "Stripe"
            case .ruled: return "Ruled"
            case .grid: return "Grid"
            case .header: return "Header"
            case .clean: return "Clean"
            }
        }

        public var symbol: String {
            switch self {
            case .stripe: return "sidebar.left"
            case .ruled: return "list.dash"
            case .grid: return "grid"
            case .header: return "rectangle.topthird.inset.filled"
            case .clean: return "rectangle"
            }
        }
    }

    public enum Aspect: String, Codable, CaseIterable, Sendable, Identifiable {
        case wide, square, tall, banner

        public var id: String { rawValue }

        public var label: String {
            switch self {
            case .wide: return "Card"
            case .square: return "Square"
            case .tall: return "Poster"
            case .banner: return "Sign"
            }
        }

        public var symbol: String {
            switch self {
            case .wide: return "rectangle"
            case .square: return "square"
            case .tall: return "rectangle.portrait"
            case .banner: return "rectangle.ratio.16.to.9"
            }
        }

        /// Size in metres at scale 1.0.
        public var noteSize: SIMD2<Float> {
            switch self {
            case .wide: return [0.50, 0.32]
            case .square: return [0.40, 0.40]
            case .tall: return [0.38, 0.50]
            case .banner: return [0.66, 0.25]
            }
        }

        /// Canvas pixel dimensions for crisp CoreGraphics note rendering.
        public var pixelSize: (width: Int, height: Int) {
            switch self {
            case .wide: return (1_000, 640)
            case .square: return (860, 860)
            case .tall: return (780, 1_020)
            case .banner: return (1_200, 460)
            }
        }
    }

    public enum MediaFrame: String, Codable, CaseIterable, Sendable, Identifiable {
        case none, polaroid, gallery, darkFrame, glass

        public var id: String { rawValue }

        public var label: String {
            switch self {
            case .none: return "None"
            case .polaroid: return "Polaroid"
            case .gallery: return "Gallery"
            case .darkFrame: return "Matte Dark"
            case .glass: return "Glass"
            }
        }

        public var symbol: String {
            switch self {
            case .none: return "rectangle.dashed"
            case .polaroid: return "photo.artframe"
            case .gallery: return "rectangle.inset.filled"
            case .darkFrame: return "square.inset.filled"
            case .glass: return "sparkles.rectangle.stack"
            }
        }
    }

    public enum ObjectFinish: String, Codable, CaseIterable, Sendable, Identifiable {
        case matte, glossy, metallic, glow

        public var id: String { rawValue }

        public var label: String {
            switch self {
            case .matte: return "Matte"
            case .glossy: return "Glossy"
            case .metallic: return "Metal"
            case .glow: return "Glow"
            }
        }
    }

    public struct Swatch: Equatable, Hashable, Sendable, Identifiable {
        public let name: String
        public let rgb: UInt32
        public var id: UInt32 { rgb }
    }

    public static let swatches: [Swatch] = [
        .init(name: "Yap Orange", rgb: 0xFF5A1F),
        .init(name: "Amber", rgb: 0xD9A21B),
        .init(name: "Coral", rgb: 0xE04F5F),
        .init(name: "Rose", rgb: 0xC94F6D),
        .init(name: "Violet", rgb: 0x6B5BD2),
        .init(name: "Cobalt", rgb: 0x3B7DD8),
        .init(name: "Teal", rgb: 0x2F9C95),
        .init(name: "Forest", rgb: 0x4F9D5B),
        .init(name: "Graphite", rgb: 0x3A3A3F),
        .init(name: "Chalk", rgb: 0xF5F2EB)
    ]

    public static let textScaleRange: ClosedRange<Float> = 0.65...1.6

    public var paper: Paper
    public var font: FontStyle
    public var alignment: Alignment
    public var decoration: Decoration
    public var aspect: Aspect
    public var textScale: Float
    public var accent: UInt32?
    public var frame: MediaFrame
    public var finish: ObjectFinish
    public var stickerBorder: Bool

    public init(
        paper: Paper = .cream,
        font: FontStyle = .sans,
        alignment: Alignment = .leading,
        decoration: Decoration = .stripe,
        aspect: Aspect = .wide,
        textScale: Float = 1.0,
        accent: UInt32? = nil,
        frame: MediaFrame = .none,
        finish: ObjectFinish = .matte,
        stickerBorder: Bool = false
    ) {
        self.paper = paper
        self.font = font
        self.alignment = alignment
        self.decoration = decoration
        self.aspect = aspect
        self.textScale = textScale.isFinite ? min(max(textScale, Self.textScaleRange.lowerBound), Self.textScaleRange.upperBound) : 1.0
        self.accent = accent.map { $0 & 0xFFFFFF }
        self.frame = frame
        self.finish = finish
        self.stickerBorder = stickerBorder
    }

    private enum CodingKeys: String, CodingKey {
        case paper, font, alignment, decoration, aspect, textScale, accent, frame, finish, stickerBorder
    }

    public init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        let paper = (try? box.decodeIfPresent(String.self, forKey: .paper)).flatMap(Paper.init(rawValue:)) ?? .cream
        let font = (try? box.decodeIfPresent(String.self, forKey: .font)).flatMap(FontStyle.init(rawValue:)) ?? .sans
        let alignment = (try? box.decodeIfPresent(String.self, forKey: .alignment)).flatMap(Alignment.init(rawValue:)) ?? .leading
        let decoration = (try? box.decodeIfPresent(String.self, forKey: .decoration)).flatMap(Decoration.init(rawValue:)) ?? .stripe
        let aspect = (try? box.decodeIfPresent(String.self, forKey: .aspect)).flatMap(Aspect.init(rawValue:)) ?? .wide
        let textScale = (try? box.decodeIfPresent(Float.self, forKey: .textScale)) ?? 1.0
        let accent = try? box.decodeIfPresent(UInt32.self, forKey: .accent)
        let frame = (try? box.decodeIfPresent(String.self, forKey: .frame)).flatMap(MediaFrame.init(rawValue:)) ?? .none
        let finish = (try? box.decodeIfPresent(String.self, forKey: .finish)).flatMap(ObjectFinish.init(rawValue:)) ?? .matte
        let stickerBorder = (try? box.decodeIfPresent(Bool.self, forKey: .stickerBorder)) ?? false
        self.init(
            paper: paper, font: font, alignment: alignment, decoration: decoration, aspect: aspect,
            textScale: textScale, accent: accent, frame: frame, finish: finish, stickerBorder: stickerBorder)
    }

    public func encode(to encoder: Encoder) throws {
        var box = encoder.container(keyedBy: CodingKeys.self)
        if paper != .cream { try box.encode(paper, forKey: .paper) }
        if font != .sans { try box.encode(font, forKey: .font) }
        if alignment != .leading { try box.encode(alignment, forKey: .alignment) }
        if decoration != .stripe { try box.encode(decoration, forKey: .decoration) }
        if aspect != .wide { try box.encode(aspect, forKey: .aspect) }
        if abs(textScale - 1.0) > 0.001 { try box.encode(textScale, forKey: .textScale) }
        if let accent { try box.encode(accent & 0xFFFFFF, forKey: .accent) }
        if frame != .none { try box.encode(frame, forKey: .frame) }
        if finish != .matte { try box.encode(finish, forKey: .finish) }
        if stickerBorder { try box.encode(stickerBorder, forKey: .stickerBorder) }
    }

    public var isDefault: Bool { self == YapSpacePinStyle() }
    public var resolvedAccent: UInt32 { accent ?? 0xFF5A1F }
    var isValid: Bool { textScale.isFinite && Self.textScaleRange.contains(textScale) }
}

public struct YapSpacePin: Codable, Equatable, Identifiable, Sendable, YapperSecret {
    public enum Content: Codable, Equatable, Sendable {
        case note(String)
        case image(YapSpaceAsset)
        /// Cut out: it has no frame and no white behind it.
        case sticker(YapSpaceAsset)
        case video(YapSpaceAsset, loops: Bool)
        /// `.usdz` or `.reality`.
        case model(YapSpaceAsset)
        case preset(YapSpacePreset)

        public var asset: YapSpaceAsset? {
            switch self {
            case .image(let asset), .sticker(let asset), .video(let asset, _), .model(let asset): return asset
            case .note, .preset: return nil
            }
        }

        public var kind: String {
            switch self {
            case .note: return "Note"
            case .image: return "Photo"
            case .sticker: return "Sticker"
            case .video: return "Video"
            case .model: return "3D Object"
            case .preset(let preset): return preset.label
            }
        }

        public var symbol: String {
            switch self {
            case .note: return "text.alignleft"
            case .image: return "photo"
            case .sticker: return "face.smiling"
            case .video: return "play.rectangle"
            case .model: return "cube"
            case .preset(let preset): return preset.symbol
            }
        }

        /// How wide and high it is at a scale of one, in metres.
        public var size: SIMD2<Float> {
            switch self {
            case .note: return [0.5, 0.32]
            case .image: return [0.6, 0.45]
            case .sticker: return [0.3, 0.3]
            case .video: return [0.8, 0.45]
            case .model, .preset: return [0.3, 0.3]
            }
        }

        var isValid: Bool {
            switch self {
            case .note(let text): return !text.isEmpty && text.count <= YapSpacePin.noteLimit
            case .image(let asset): return asset.isValid && asset.format.isPicture
            case .sticker(let asset): return asset.isValid && asset.format == .png
            case .video(let asset, _): return asset.isValid && asset.format.isVideo
            case .model(let asset): return asset.isValid && asset.format.isModel
            case .preset: return true
            }
        }
    }

    public static let noteLimit = 500

    public let id: UUID
    /// A Yapper ID.
    public let author: String
    public let createdAt: Date
    public internal(set) var changedAt: Date
    public internal(set) var revision: Int
    /// Only the place of it is left, so that it does not come back from another device.
    public internal(set) var isRemoved = false

    public var title: String
    public var content: Content
    public var surface: YapSpaceSurface
    public var place: YapSpaceTransform
    /// Optional visual styling (paper, font, layout, color, frame, material finish). Nil preserves classic defaults.
    public var style: YapSpacePinStyle?
    /// It stays when its author is away. Off for a new one: what somebody brings to a group goes when they go.
    public var keepsInGroup = false
    /// Others may look at it and not keep it: in a snapshot there is only its outline.
    public var isViewOnly = true
    /// Not in a snapshot at all, not even as an outline.
    public var hidesFromSnapshots = false

    init(
        author: String, title: String, content: Content, surface: YapSpaceSurface, place: YapSpaceTransform,
        style: YapSpacePinStyle? = nil, now: Date
    ) {
        id = UUID()
        self.author = author
        createdAt = now
        changedAt = now
        revision = 1
        self.title = title
        self.content = content
        self.surface = surface
        self.place = place
        self.style = style?.isDefault == true ? nil : style
    }

    /// Physical width & height in metres at scale 1.0, accounting for note aspect ratio and media frames.
    public var displaySize: SIMD2<Float> {
        Self.displaySize(for: content, style: style)
    }

    public static func displaySize(for content: Content, style: YapSpacePinStyle?) -> SIMD2<Float> {
        switch content {
        case .note:
            return (style?.aspect ?? .wide).noteSize
        case .image, .video:
            let base = content.size
            if style?.frame == .polaroid { return [base.x + 0.05, base.y + 0.11] }
            if style?.frame != nil && style?.frame != .none { return [base.x + 0.04, base.y + 0.04] }
            return base
        default:
            return content.size
        }
    }

    /// What it is called where there is no picture of it.
    public var name: String { title.isEmpty ? content.kind : title }

    var isValid: Bool {
        content.isValid && (style?.isValid ?? true) && title == YapperName.name(title)
            && (1...1_000_000).contains(revision) && changedAt >= createdAt.addingTimeInterval(-1)
    }

    /// The place of a pin that was removed. Nothing that was in it.
    func removed(now: Date) -> YapSpacePin {
        var pin = self
        (pin.title, pin.content, pin.style, pin.isRemoved, pin.keepsInGroup) = ("", .preset(.caret), nil, true, true)
        pin.changedAt = now
        pin.revision += 1
        return pin
    }
}

/// Who is in a Space now, by what their devices say again and again. Whoever has said nothing for a while is away.
public struct YapSpacePresence: Equatable, Sendable {
    public static let lifetime: TimeInterval = 90
    /// How often a device says that its person is there.
    public static let pace: TimeInterval = 30
    private var seen: [String: Date] = [:]

    public init() {}

    public mutating func saw(_ author: String, at date: Date) { seen[author] = max(seen[author] ?? .distantPast, date) }
    public mutating func left(_ author: String) { seen[author] = nil }

    public func isHere(_ author: String, now: Date) -> Bool {
        guard let last = seen[author] else { return false }
        let ago = now.timeIntervalSince(last)
        // A date to come does not keep anybody here for longer.
        return ago < Self.lifetime && ago > -Self.lifetime
    }

    public func here(now: Date) -> Set<String> { Set(seen.keys.filter { isHere($0, now: now) }) }
    public mutating func tidy(now: Date) { seen = seen.filter { isHere($0.key, now: now) } }
}

public enum YapSpacePinRules {
    /// Whether a pin is there for this person now.
    ///
    /// In a group what somebody brought is gone while they are away, unless they chose "Keep in group". In a
    /// personal dimension everything is one's own, and what is public stays until it is taken down.
    public static func isShown(_ pin: YapSpacePin, access: YapDimensionAccess, me: String?, present: YapSpacePresence, now: Date) -> Bool {
        guard !pin.isRemoved else { return false }
        guard access == .group else { return true }
        return pin.author == me || pin.keepsInGroup || present.isHere(pin.author, now: now)
    }

    /// Whether this device may write it down. One that goes when its author goes was never anybody else's to keep.
    static func isKept(_ pin: YapSpacePin, access: YapDimensionAccess, me: String?) -> Bool {
        access != .group || pin.author == me || pin.keepsInGroup || pin.isRemoved
    }
}
