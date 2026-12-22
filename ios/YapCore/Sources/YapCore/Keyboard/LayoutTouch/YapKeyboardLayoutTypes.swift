import CoreGraphics
import Foundation

// The value types Yap Keyboard's ABC deck is described with: which field it is typing into,
// which keys are on screen and where, and where a callout or a row of alternates goes.
// Nothing here knows about UIKit. Raw values match UIKit's, so the extension converts with
// `init(uiKeyboardTypeRawValue:)` and friends.

// MARK: - Field traits

/// `UIKeyboardType`, case for case and raw value for raw value.
public enum YapKeyboardType: Int, CaseIterable, Codable, Hashable, Sendable {
    case `default` = 0
    case asciiCapable = 1
    case numbersAndPunctuation = 2
    case URL = 3
    case numberPad = 4
    case phonePad = 5
    case namePhonePad = 6
    case emailAddress = 7
    case decimalPad = 8
    case twitter = 9
    case webSearch = 10
    case asciiCapableNumberPad = 11

    /// An unknown raw value falls back to `.default`.
    public init(uiKeyboardTypeRawValue rawValue: Int) {
        self = YapKeyboardType(rawValue: rawValue) ?? .default
    }

    /// The 3×4 keypads. `.namePhonePad` is not one: it falls back to the letter deck.
    public var isKeypad: Bool {
        switch self {
        case .numberPad, .asciiCapableNumberPad, .decimalPad, .phonePad: return true
        default: return false
        }
    }

    /// The layer the deck opens on for this kind of field.
    public var initialLayer: YapKeyboardLayer {
        if isKeypad { return .numberPad }
        return self == .numbersAndPunctuation ? .numbers : .letters
    }

    /// The layers this kind of field can show.
    public var availableLayers: [YapKeyboardLayer] {
        isKeypad ? [.numberPad] : [.letters, .numbers, .symbols]
    }

    /// `layer` if this kind of field can show it, the initial layer otherwise.
    public func resolvedLayer(_ layer: YapKeyboardLayer?) -> YapKeyboardLayer {
        guard let layer, availableLayers.contains(layer) else { return initialLayer }
        return layer
    }

    /// A URL field has no Space key. The keypads have none either.
    public var hasSpaceKey: Bool {
        !isKeypad && self != .URL
    }

    /// Whether the bottom row may carry a Mic key when the host asks for one. Yap's own
    /// keyboard does not ask: its microphone is on the bar over the keys, in every field.
    public var allowsMicKey: Bool {
        switch self {
        case .default, .asciiCapable, .webSearch: return true
        default: return false
        }
    }

    /// Whether Space, Return and an apostrophe send the numbers and symbols layers back to
    /// letters. Every deck with letters does, a field that opens on numbers included: only
    /// its first layer differs. The keypads have no letters to go back to.
    public var returnsToLettersAutomatically: Bool {
        !isKeypad
    }

    /// What Return is in a field that asks for nothing in particular: a URL field goes and
    /// a web search searches.
    public var defaultReturnKeyType: YapReturnKeyType {
        switch self {
        case .URL: return .go
        case .webSearch: return .search
        default: return .default
        }
    }

    /// Whether a touch near a key boundary may be nudged by what letter is likely next.
    /// Off wherever the text is not ordinary prose.
    public var allowsAdaptiveHitboxes: Bool {
        switch self {
        case .default, .asciiCapable, .webSearch, .twitter: return true
        default: return false
        }
    }
}

/// `UIReturnKeyType`, case for case and raw value for raw value.
public enum YapReturnKeyType: Int, CaseIterable, Codable, Hashable, Sendable {
    case `default` = 0
    case go = 1
    case google = 2
    case join = 3
    case next = 4
    case route = 5
    case search = 6
    case send = 7
    case yahoo = 8
    case done = 9
    case emergencyCall = 10
    case `continue` = 11

    /// An unknown raw value falls back to `.default`.
    public init(uiReturnKeyTypeRawValue rawValue: Int) {
        self = YapReturnKeyType(rawValue: rawValue) ?? .default
    }

    /// The type Return is drawn as in a field of `keyboardType`. Only `.default` gives way
    /// to what the field's keyboard type implies; anything the field asked for stands.
    public func resolved(for keyboardType: YapKeyboardType) -> YapReturnKeyType {
        self == .default ? keyboardType.defaultReturnKeyType : self
    }

    /// What the key says. `compact` is a deck too narrow for "Emergency Call".
    public func label(compact: Bool) -> String {
        switch self {
        case .default: return "return"
        case .go: return "Go"
        case .google, .search, .yahoo: return "Search"
        case .join: return "Join"
        case .next: return "Next"
        case .route: return "Route"
        case .send: return "Send"
        case .done: return "Done"
        case .continue: return "Continue"
        case .emergencyCall: return compact ? "Call" : "Emergency Call"
        }
    }

    /// The key's fill while it is enabled. Emergency Call stays a plain function key so it
    /// reads the same in every app.
    public var fill: YapReturnKeyFill {
        switch self {
        case .default, .next, .emergencyCall: return .functionKey
        case .go, .google, .join, .route, .search, .send, .yahoo, .done, .continue: return .systemBlue
        }
    }
}

public enum YapReturnKeyFill: String, Codable, Hashable, Sendable {
    /// The same fill as Shift and Delete.
    case functionKey
    /// System blue with a white label.
    case systemBlue
}

/// Everything the Return key needs to draw itself and to decide whether it does anything.
public struct YapReturnKeyState: Equatable, Hashable, Sendable {
    /// Label opacity of a disabled Return.
    public static let disabledLabelOpacity: Double = 0.35

    /// The type the key is drawn as: the field's own, or what its keyboard type implies
    /// when the field asked for `.default`.
    public var type: YapReturnKeyType
    public var label: String
    public var fill: YapReturnKeyFill
    public var isEnabled: Bool
    public var labelOpacity: Double

    public init(
        type: YapReturnKeyType = .default,
        keyboardType: YapKeyboardType = .default,
        isEnabled: Bool = true,
        compact: Bool = false
    ) {
        let resolved = type.resolved(for: keyboardType)
        self.type = resolved
        self.label = resolved.label(compact: compact)
        self.isEnabled = isEnabled
        // A disabled Return drops its blue so it does not look pressable.
        self.fill = isEnabled ? resolved.fill : .functionKey
        self.labelOpacity = isEnabled ? 1 : Self.disabledLabelOpacity
    }

    /// Whether Return does anything: with `enablesReturnKeyAutomatically`, only once the
    /// field has text. Pass false for `hasText` only when the local shadow and the host
    /// proxy both say the field is empty.
    public static func isEnabled(enablesReturnKeyAutomatically: Bool, hasText: Bool) -> Bool {
        !enablesReturnKeyAutomatically || hasText
    }

    public static func resolve(
        type: YapReturnKeyType,
        keyboardType: YapKeyboardType = .default,
        enablesReturnKeyAutomatically: Bool,
        shadowHasText: Bool,
        proxyHasText: Bool,
        compact: Bool
    ) -> YapReturnKeyState {
        YapReturnKeyState(
            type: type,
            keyboardType: keyboardType,
            isEnabled: isEnabled(
                enablesReturnKeyAutomatically: enablesReturnKeyAutomatically,
                hasText: shadowHasText || proxyHasText
            ),
            compact: compact
        )
    }
}

public enum YapKeyboardLayer: String, CaseIterable, Codable, Hashable, Sendable {
    /// `ABC`.
    case letters
    /// `123`.
    case numbers
    /// `#+=`.
    case symbols
    /// The 3×4 keypad of the number, decimal and phone pads.
    case numberPad
}

/// `UIKeyboardAppearance`, raw value for raw value (`.alert` is `.dark`).
public enum YapKeyboardAppearanceMode: Int, CaseIterable, Codable, Hashable, Sendable {
    case `default` = 0
    case dark = 1
    case light = 2

    /// An unknown raw value falls back to `.default`.
    public init(uiKeyboardAppearanceRawValue rawValue: Int) {
        self = YapKeyboardAppearanceMode(rawValue: rawValue) ?? .default
    }

    /// The field's own appearance wins. The app's colour scheme only decides for `.default`.
    public func isDark(fallbackIsDark: Bool) -> Bool {
        switch self {
        case .dark: return true
        case .light: return false
        case .default: return fallbackIsDark
        }
    }
}

// MARK: - Keys

/// Names one key within a layout. Unique within a `YapKeyLayoutSnapshot`.
public struct YapKeyID: Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: String

    public init(_ rawValue: String) {
        self.rawValue = rawValue
    }

    public var description: String { rawValue }

    /// A key in the letter, number or symbol rows that types `output`: `.character("q")`.
    public static func character(_ output: String) -> YapKeyID {
        YapKeyID("key:" + output)
    }

    /// A typing key in the bottom row (`.`, `/`, `.com`, `@`, `#`), named apart from the
    /// row above so the numbers layer can have a `.` in both.
    public static func bottomRow(_ output: String) -> YapKeyID {
        YapKeyID("bottom:" + output)
    }

    public static let shift = YapKeyID("fn:shift")
    public static let delete = YapKeyID("fn:delete")
    /// The bottom-row `123` / `ABC` key.
    public static let layerToggle = YapKeyID("fn:layer")
    /// The `#+=` / `123` key at the left of the third row of the numbers and symbols layers.
    public static let symbolToggle = YapKeyID("fn:symbols")
    public static let globe = YapKeyID("fn:globe")
    public static let mic = YapKeyID("fn:mic")
    public static let space = YapKeyID("fn:space")
    public static let `return` = YapKeyID("fn:return")
    /// The empty bottom-left cell of a number pad.
    public static let blank = YapKeyID("fn:blank")
}

public enum YapKeyRole: Hashable, Sendable {
    /// Types its `output`.
    case character
    case shift
    case delete
    /// Shows `target` while held or after a tap.
    case layerToggle(target: YapKeyboardLayer)
    case globe
    case mic
    case space
    case `return`
    /// Draws nothing and does nothing, but still owns its part of the deck.
    case blank

    public var isCharacter: Bool {
        self == .character
    }

    public var isLayerToggle: Bool {
        if case .layerToggle = self { return true }
        return false
    }
}

/// Which edges of the deck a key's touch area reaches.
public struct YapKeyEdgeFlags: OptionSet, Hashable, Sendable {
    public let rawValue: Int

    public init(rawValue: Int) {
        self.rawValue = rawValue
    }

    public static let left = YapKeyEdgeFlags(rawValue: 1 << 0)
    public static let right = YapKeyEdgeFlags(rawValue: 1 << 1)
    public static let top = YapKeyEdgeFlags(rawValue: 1 << 2)
    public static let bottom = YapKeyEdgeFlags(rawValue: 1 << 3)
}

public struct YapKeySpec: Equatable, Sendable {
    public var id: YapKeyID
    /// What the keycap shows. Function keys carry a name (`shift`, `delete`, `globe`, `mic`,
    /// `space`) for the surface to turn into a symbol.
    public var label: String
    /// What the keycap shows while Shift is on, when that differs.
    public var shiftedLabel: String?
    /// The small letters under a keypad digit (`ABC` under `2`).
    public var secondaryLabel: String?
    /// What the key types, unshifted. Nil for keys that type nothing.
    public var output: String?
    public var role: YapKeyRole
    /// Where the keycap is drawn.
    public var visualFrame: CGRect
    /// Where a touch counts as this key. Hit frames tile the deck with no gaps.
    public var hitFrame: CGRect
    public var edgeFlags: YapKeyEdgeFlags
    /// What a long press offers, base character first. Empty when there is nothing to offer.
    public var alternates: [String]
    /// Which of `alternates` is selected when the row opens.
    public var defaultAlternateIndex: Int
    /// Row from the top, column from the left.
    public var row: Int
    public var column: Int
    /// False for a disabled Return and for a blank cell.
    public var isEnabled: Bool

    public init(
        id: YapKeyID,
        label: String,
        shiftedLabel: String? = nil,
        secondaryLabel: String? = nil,
        output: String? = nil,
        role: YapKeyRole,
        visualFrame: CGRect,
        hitFrame: CGRect,
        edgeFlags: YapKeyEdgeFlags = [],
        alternates: [String] = [],
        defaultAlternateIndex: Int = 0,
        row: Int = 0,
        column: Int = 0,
        isEnabled: Bool = true
    ) {
        self.id = id
        self.label = label
        self.shiftedLabel = shiftedLabel
        self.secondaryLabel = secondaryLabel
        self.output = output
        self.role = role
        self.visualFrame = visualFrame
        self.hitFrame = hitFrame
        self.edgeFlags = edgeFlags
        self.alternates = alternates
        self.defaultAlternateIndex = defaultAlternateIndex
        self.row = row
        self.column = column
        self.isEnabled = isEnabled
    }

    /// A key that types one letter: the only kind Shift changes.
    public var isLetter: Bool {
        guard role == .character, let output, output.count == 1, let character = output.first else { return false }
        return character.isLetter
    }

    public var hasAlternates: Bool {
        alternates.count > 1
    }

    /// What the keycap shows.
    public func label(shifted: Bool) -> String {
        shifted ? (shiftedLabel ?? label) : label
    }

    /// What the key types. Only letters change with Shift.
    public func output(shifted: Bool) -> String? {
        guard let output else { return nil }
        return shifted && isLetter ? YapKeyAlternates.uppercased(output) : output
    }

    /// The long-press row, uppercased for a letter while Shift is on.
    public func alternates(shifted: Bool) -> [String] {
        shifted && isLetter ? alternates.map(YapKeyAlternates.uppercased) : alternates
    }
}

// MARK: - Layout

/// The measurements one deck is laid out with.
public struct YapKeyboardMetrics: Equatable, Sendable {
    public enum WidthClass: String, Sendable {
        /// Portrait, up to 380 pt wide.
        case compactPortrait
        /// Portrait, 381 to 427 pt wide.
        case standardPortrait
        /// Portrait, 428 pt and wider.
        case largePortrait
        case compactLandscape
    }

    public var widthClass: WidthClass
    public var accessoryBarHeight: CGFloat
    /// Space between the accessory bar and the top row of keys.
    public var topReserve: CGFloat
    public var keyHeight: CGFloat
    public var rowGap: CGFloat
    public var keyGap: CGFloat
    /// Space between the deck's side and the outermost keycap of a full row.
    public var sideGutter: CGFloat
    /// The wider gap between Shift and `Z`, and between `M` and Delete.
    public var widenedGutter: CGFloat
    /// Space under the bottom row. Not in the spec's tables; fixed here for Build 8.
    public var bottomReserve: CGFloat

    public init(
        widthClass: WidthClass,
        accessoryBarHeight: CGFloat,
        topReserve: CGFloat,
        keyHeight: CGFloat,
        rowGap: CGFloat,
        keyGap: CGFloat,
        sideGutter: CGFloat,
        widenedGutter: CGFloat,
        bottomReserve: CGFloat
    ) {
        self.widthClass = widthClass
        self.accessoryBarHeight = accessoryBarHeight
        self.topReserve = topReserve
        self.keyHeight = keyHeight
        self.rowGap = rowGap
        self.keyGap = keyGap
        self.sideGutter = sideGutter
        self.widenedGutter = widenedGutter
        self.bottomReserve = bottomReserve
    }

    /// Space between two letter keys of a standard portrait deck: 20 px at 3x, which is
    /// what the system keyboard leaves on iOS 27. A letter key is then 98 to 99 px wide.
    public static let standardPortraitKeyGap: CGFloat = 20.0 / 3.0

    /// The strip over the keys on a portrait iPhone, and the space under it.
    ///
    /// Room for the suggestions to stand in: a 34 pt capsule with 5 pt of air over it and
    /// under it, and 6 pt more before the top row. The bar was 30 pt with 1 pt under it for
    /// a while, which put the keyboard's rim level with the system's and squeezed three
    /// words between that rim and the letters.
    ///
    /// The four rows match the system keyboard's key for key, as measured on an iPhone 16
    /// Pro on iOS 27. The glass sheet comes up 19 pt further than the system's, because the
    /// system puts about 17 pt of its own over a keyboard's view.
    public static let portraitAccessoryBarHeight: CGFloat = 44
    public static let portraitTopReserve: CGFloat = 6
    /// How far up into the bar a touch still belongs to the top row of keys: a thumb that
    /// lands just over a key means the key, not the suggestion above it. 8 pt in all with
    /// the reserve, and still under the capsules the suggestions are drawn in.
    public static let portraitTopRowReach: CGFloat = 2

    /// The measurements for a deck `availableWidth` wide.
    public static func resolve(availableWidth: CGFloat, isCompactLandscape: Bool) -> YapKeyboardMetrics {
        if isCompactLandscape {
            return YapKeyboardMetrics(
                widthClass: .compactLandscape, accessoryBarHeight: 38, topReserve: 5, keyHeight: 34,
                rowGap: 7, keyGap: 6, sideGutter: 3, widenedGutter: 12, bottomReserve: 3
            )
        }
        let bar = portraitAccessoryBarHeight
        let top = portraitTopReserve
        if availableWidth <= 380 {
            // These widths include iPhones with a Home button, where the bottom row would
            // otherwise sit on the edge of the screen.
            return YapKeyboardMetrics(
                widthClass: .compactPortrait, accessoryBarHeight: bar, topReserve: top, keyHeight: 42,
                rowGap: 11, keyGap: 6, sideGutter: 3, widenedGutter: 12, bottomReserve: 3
            )
        }
        // From here up every iPhone has the system's own strip under the keyboard, with
        // Globe and the microphone in it. The system keyboard's bottom row reaches a little
        // into that strip; a keyboard's own view ends where it starts, so the bottom row
        // goes right to the view's edge and nothing is left under it.
        if availableWidth < 428 {
            return YapKeyboardMetrics(
                widthClass: .standardPortrait, accessoryBarHeight: bar, topReserve: top, keyHeight: 43,
                rowGap: 11, keyGap: standardPortraitKeyGap, sideGutter: availableWidth < 400 ? 3.5 : 4,
                widenedGutter: 14, bottomReserve: 0
            )
        }
        return YapKeyboardMetrics(
            widthClass: .largePortrait, accessoryBarHeight: bar, topReserve: top, keyHeight: 45,
            rowGap: 12, keyGap: 7, sideGutter: 4, widenedGutter: 14, bottomReserve: 0
        )
    }

    /// Height of the four rows and the gaps between them.
    public var rowsHeight: CGFloat {
        4 * keyHeight + 3 * rowGap
    }

    /// Height of the whole keyboard: accessory bar, reserve, rows and bottom reserve.
    public var naturalHeight: CGFloat {
        accessoryBarHeight + topReserve + rowsHeight + bottomReserve
    }

    /// Too narrow for "Emergency Call" on Return.
    public var isCompact: Bool {
        widthClass == .compactPortrait
    }

    /// The same measurements squeezed vertically, for a host that gives less height.
    func scaledVertically(by factor: CGFloat) -> YapKeyboardMetrics {
        var scaled = self
        scaled.accessoryBarHeight *= factor
        scaled.topReserve *= factor
        scaled.keyHeight *= factor
        scaled.rowGap *= factor
        scaled.bottomReserve *= factor
        return scaled
    }
}

/// What the layout engine is asked for. Everything comes from the keyboard view's own
/// bounds and the field's traits, never from the screen.
public struct YapKeyLayoutRequest: Equatable, Hashable, Sendable {
    /// `view.bounds.width`.
    public var availableWidth: CGFloat
    /// `view.bounds.height`, or nil to lay out at the natural height.
    public var availableHeight: CGFloat?
    /// The compact-height landscape deck of an iPhone on its side.
    public var isCompactLandscape: Bool
    /// The host's side insets. Only used in compact landscape.
    public var safeAreaLeft: CGFloat
    public var safeAreaRight: CGFloat
    public var keyboardType: YapKeyboardType
    /// Nil for the field's initial layer.
    public var layer: YapKeyboardLayer?
    public var returnKeyType: YapReturnKeyType
    public var returnKeyEnabled: Bool
    /// `needsInputModeSwitchKey`.
    public var showsGlobe: Bool
    public var showsMic: Bool
    /// The locale's decimal separator, for the decimal pad.
    public var decimalSeparator: String

    public init(
        availableWidth: CGFloat,
        availableHeight: CGFloat? = nil,
        isCompactLandscape: Bool = false,
        safeAreaLeft: CGFloat = 0,
        safeAreaRight: CGFloat = 0,
        keyboardType: YapKeyboardType = .default,
        layer: YapKeyboardLayer? = nil,
        returnKeyType: YapReturnKeyType = .default,
        returnKeyEnabled: Bool = true,
        showsGlobe: Bool = false,
        showsMic: Bool = false,
        decimalSeparator: String = "."
    ) {
        self.availableWidth = availableWidth
        self.availableHeight = availableHeight
        self.isCompactLandscape = isCompactLandscape
        self.safeAreaLeft = safeAreaLeft
        self.safeAreaRight = safeAreaRight
        self.keyboardType = keyboardType
        self.layer = layer
        self.returnKeyType = returnKeyType
        self.returnKeyEnabled = returnKeyEnabled
        self.showsGlobe = showsGlobe
        self.showsMic = showsMic
        self.decimalSeparator = decimalSeparator
    }

    /// Whether two requests put the same keys in the same places. Return's label and
    /// whether it is enabled do not move anything.
    public func hasSameGeometry(as other: YapKeyLayoutRequest) -> Bool {
        var a = self
        var b = other
        a.returnKeyType = .default
        b.returnKeyType = .default
        a.returnKeyEnabled = true
        b.returnKeyEnabled = true
        a.layer = keyboardType.resolvedLayer(layer)
        b.layer = other.keyboardType.resolvedLayer(other.layer)
        return a == b
    }
}

/// One laid-out deck, in the keyboard view's coordinates: the accessory bar starts at
/// `y = 0` and the keys sit under it.
public struct YapKeyLayoutSnapshot: Equatable, Sendable {
    public let request: YapKeyLayoutRequest
    public let metrics: YapKeyboardMetrics
    public let layer: YapKeyboardLayer
    public let size: CGSize
    public let accessoryBarFrame: CGRect
    /// The touch plane: everything under the accessory bar.
    public let deckFrame: CGRect
    public let keys: [YapKeySpec]
    /// Key ids, top row first, left to right.
    public let rows: [[YapKeyID]]
    public let returnKey: YapReturnKeyState
    /// The host gave under 100 pt: only the accessory bar is shown and there are no keys.
    public let isCollapsed: Bool
    private let indexByID: [YapKeyID: Int]
    /// Indices into `keys` for all letter keys, precomputed once per layout snapshot.
    public let letterKeyIndices: [Int]

    public init(
        request: YapKeyLayoutRequest,
        metrics: YapKeyboardMetrics,
        layer: YapKeyboardLayer,
        size: CGSize,
        accessoryBarFrame: CGRect,
        deckFrame: CGRect,
        keys: [YapKeySpec],
        returnKey: YapReturnKeyState,
        isCollapsed: Bool
    ) {
        self.request = request
        self.metrics = metrics
        self.layer = layer
        self.size = size
        self.accessoryBarFrame = accessoryBarFrame
        self.deckFrame = deckFrame
        self.keys = keys
        self.returnKey = returnKey
        self.isCollapsed = isCollapsed
        var index: [YapKeyID: Int] = Dictionary(minimumCapacity: keys.count)
        var rows: [[YapKeyID]] = []
        var letterIndices: [Int] = []
        letterIndices.reserveCapacity(26)
        for (offset, key) in keys.enumerated() {
            index[key.id] = offset
            while rows.count <= key.row { rows.append([]) }
            rows[key.row].append(key.id)
            if key.isLetter {
                letterIndices.append(offset)
            }
        }
        self.indexByID = index
        self.rows = rows
        self.letterKeyIndices = letterIndices
    }

    public var keyboardType: YapKeyboardType { request.keyboardType }
    public var deckTop: CGFloat { deckFrame.minY }
    /// Where the keys' touch plane starts: the deck's top, and in portrait the last few
    /// points of the bar over it as well, which belong to the top row of keys.
    public var touchTop: CGFloat {
        guard !isCollapsed else { return deckFrame.minY }
        return deckFrame.minY - (isLandscape ? 0 : YapKeyboardMetrics.portraitTopRowReach)
    }
    public var deckBottom: CGFloat { deckFrame.maxY }
    public var isLandscape: Bool { metrics.widthClass == .compactLandscape }

    public func key(_ id: YapKeyID) -> YapKeySpec? {
        indexByID[id].map { keys[$0] }
    }

    /// The first key that types `output`, in the letter rows before the bottom row.
    public func key(typing output: String) -> YapKeySpec? {
        keys.first { $0.role == .character && $0.output == output }
    }

    /// The first key with this role.
    public func key(role: YapKeyRole) -> YapKeySpec? {
        keys.first { $0.role == role }
    }

    public func keys(inRow row: Int) -> [YapKeySpec] {
        keys.filter { $0.row == row }
    }

    /// `point` pulled inside the deck, so a touch on the bezel or just above the top row
    /// still lands on an edge key.
    public func clampedToDeck(_ point: CGPoint) -> CGPoint {
        guard deckFrame.width > 0, deckFrame.height > 0 else { return point }
        let inset: CGFloat = 0.001
        return CGPoint(
            x: min(max(point.x, deckFrame.minX), deckFrame.maxX - inset),
            y: min(max(point.y, deckFrame.minY), deckFrame.maxY - inset)
        )
    }

    /// The key whose touch area holds `point`. Every point of the deck belongs to one key;
    /// points outside it are pulled to the nearest edge first.
    public func hitKey(at point: CGPoint) -> YapKeySpec? {
        guard !keys.isEmpty else { return nil }
        let clamped = clampedToDeck(point)
        if let key = keys.first(where: { $0.hitFrame.contains(clamped) }) {
            return key
        }
        // Two neighbouring frames can differ by a rounding step at their shared edge.
        return keys.min { Self.distance(from: clamped, to: $0.hitFrame) < Self.distance(from: clamped, to: $1.hitFrame) }
    }

    /// The key whose drawn cap holds `point`, if any.
    public func visualKey(at point: CGPoint) -> YapKeySpec? {
        keys.first { $0.visualFrame.contains(point) }
    }

    /// How far `point` is from `rect`; zero inside it.
    public static func distance(from point: CGPoint, to rect: CGRect) -> CGFloat {
        distanceSquared(from: point, to: rect).squareRoot()
    }

    /// Squared distance from `point` to `rect`; zero inside it.
    @inline(__always)
    public static func distanceSquared(from point: CGPoint, to rect: CGRect) -> CGFloat {
        let dx = max(rect.minX - point.x, 0, point.x - rect.maxX)
        let dy = max(rect.minY - point.y, 0, point.y - rect.maxY)
        return dx * dx + dy * dy
    }
}

// MARK: - Callout and alternates

/// Where the bubble over a pressed character key goes.
public struct YapCalloutGeometry: Equatable, Sendable {
    public var keyID: YapKeyID
    /// The pressed keycap.
    public var keyFrame: CGRect
    /// The bubble. Always inside the keyboard view, at least 2 pt from its top.
    public var bubbleFrame: CGRect
    public var glyphPointSize: CGFloat
    public var cornerRadius: CGFloat
    /// The bubble was shortened to fit over the accessory bar.
    public var isTopRow: Bool

    public init(
        keyID: YapKeyID,
        keyFrame: CGRect,
        bubbleFrame: CGRect,
        glyphPointSize: CGFloat,
        cornerRadius: CGFloat,
        isTopRow: Bool
    ) {
        self.keyID = keyID
        self.keyFrame = keyFrame
        self.bubbleFrame = bubbleFrame
        self.glyphPointSize = glyphPointSize
        self.cornerRadius = cornerRadius
        self.isTopRow = isTopRow
    }

    /// Bubble and keycap together, for a callout drawn with a neck.
    public var unionFrame: CGRect {
        bubbleFrame.union(keyFrame)
    }
}

/// Where the row of alternates over a long-pressed key goes, and which cell a finger is on.
public struct YapAlternateRibbonGeometry: Equatable, Sendable {
    public var keyID: YapKeyID
    public var keyFrame: CGRect
    public var frame: CGRect
    /// What each cell types, left to right.
    public var items: [String]
    public var cellFrames: [CGRect]
    /// The cell selected when the row opens. It sits over the pressed key.
    public var defaultIndex: Int
    /// The row grows to the right of the pressed key (a key in the left half) or to the left.
    public var expandsRight: Bool
    public var cornerRadius: CGFloat
    /// How far above or below the row a finger may wander and still select.
    public var verticalTolerance: CGFloat
    /// How far past either end a finger may go before it has left the row.
    public var cancelMargin: CGFloat

    public init(
        keyID: YapKeyID,
        keyFrame: CGRect,
        frame: CGRect,
        items: [String],
        cellFrames: [CGRect],
        defaultIndex: Int,
        expandsRight: Bool,
        cornerRadius: CGFloat,
        verticalTolerance: CGFloat,
        cancelMargin: CGFloat
    ) {
        self.keyID = keyID
        self.keyFrame = keyFrame
        self.frame = frame
        self.items = items
        self.cellFrames = cellFrames
        self.defaultIndex = defaultIndex
        self.expandsRight = expandsRight
        self.cornerRadius = cornerRadius
        self.verticalTolerance = verticalTolerance
        self.cancelMargin = cancelMargin
    }

    /// The cell under a finger at `point`, or nil once the finger has left the row.
    public func selectedIndex(at point: CGPoint) -> Int? {
        guard !cellFrames.isEmpty else { return nil }
        guard point.y >= frame.minY - verticalTolerance, point.y <= frame.maxY + verticalTolerance else { return nil }
        guard point.x >= frame.minX - cancelMargin, point.x <= frame.maxX + cancelMargin else { return nil }
        if point.x < frame.minX { return 0 }
        if point.x >= frame.maxX { return cellFrames.count - 1 }
        if let index = cellFrames.firstIndex(where: { point.x >= $0.minX && point.x < $0.maxX }) {
            return index
        }
        return cellFrames.indices.min { abs(cellFrames[$0].midX - point.x) < abs(cellFrames[$1].midX - point.x) }
    }
}
