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
    /// It stays when its author is away. Off for a new one: what somebody brings to a group goes when they go.
    public var keepsInGroup = false
    /// Others may look at it and not keep it: in a snapshot there is only its outline.
    public var isViewOnly = true
    /// Not in a snapshot at all, not even as an outline.
    public var hidesFromSnapshots = false

    init(author: String, title: String, content: Content, surface: YapSpaceSurface, place: YapSpaceTransform, now: Date) {
        id = UUID()
        self.author = author
        createdAt = now
        changedAt = now
        revision = 1
        self.title = title
        self.content = content
        self.surface = surface
        self.place = place
    }

    /// What it is called where there is no picture of it.
    public var name: String { title.isEmpty ? content.kind : title }

    var isValid: Bool {
        content.isValid && title == YapperName.name(title) && (1...1_000_000).contains(revision) && changedAt >= createdAt.addingTimeInterval(-1)
    }

    /// The place of a pin that was removed. Nothing that was in it.
    func removed(now: Date) -> YapSpacePin {
        var pin = self
        (pin.title, pin.content, pin.isRemoved, pin.keepsInGroup) = ("", .preset(.caret), true, true)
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
