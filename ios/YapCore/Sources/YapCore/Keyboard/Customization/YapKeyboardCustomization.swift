import Foundation

/// Everything the Customization Studio changes about Yap Keyboard, in one value kept with the
/// rest of its preferences.
///
/// The default is the keyboard as it was before there was a studio: nothing here moves,
/// colors, sounds or does anything until the user asks for it. Decoding is tolerant at every
/// level, so what a later build adds, or one choice that cannot be read, costs only itself.
public struct YapKeyboardCustomization: Codable, Equatable, Sendable {
    public static let `default` = YapKeyboardCustomization()

    /// How the keycaps are made.
    public var craft: YapKeycapCraftConfig
    /// Where the keys are.
    public var layout: YapKeyLayoutOptions
    /// The bar over them.
    public var commandBar: YapCommandBarLayout
    public var gestures: YapGestureMapConfig
    public var spaceLeader: YapSpaceLeaderConfig
    /// What the keys sound and feel like.
    public var switchVoice: YapKeySwitchVoiceConfig
    public var fields: YapFieldProfileConfig
    /// Voice and keys together.
    public var fusion: YapVoiceFusionConfig
    /// Typing without talking and without looking. Not part of the studio, which leaves it alone.
    public var silent: YapSilentTypingConfig

    public init(
        craft: YapKeycapCraftConfig = .default,
        layout: YapKeyLayoutOptions = .default,
        commandBar: YapCommandBarLayout = .default,
        gestures: YapGestureMapConfig = .default,
        spaceLeader: YapSpaceLeaderConfig = .default,
        switchVoice: YapKeySwitchVoiceConfig = .default,
        fields: YapFieldProfileConfig = .default,
        fusion: YapVoiceFusionConfig = .default,
        silent: YapSilentTypingConfig = .default
    ) {
        self.craft = craft
        self.layout = layout
        self.commandBar = commandBar
        self.gestures = gestures
        self.spaceLeader = spaceLeader
        self.switchVoice = switchVoice
        self.fields = fields
        self.fusion = fusion
        self.silent = silent
    }

    private enum CodingKeys: String, CodingKey {
        case craft, layout, commandBar, gestures, spaceLeader, switchVoice, fields, fusion, silent
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Self.default
        craft = c.value(.craft, or: d.craft)
        layout = c.value(.layout, or: d.layout)
        commandBar = c.value(.commandBar, or: d.commandBar)
        gestures = c.value(.gestures, or: d.gestures)
        spaceLeader = c.value(.spaceLeader, or: d.spaceLeader)
        switchVoice = c.value(.switchVoice, or: d.switchVoice)
        fields = c.value(.fields, or: d.fields)
        fusion = c.value(.fusion, or: d.fusion)
        silent = c.value(.silent, or: d.silent)
    }

    /// Nothing the studio itself sets has been changed.
    public var isStudioUntouched: Bool {
        var studio = self
        studio.silent = Self.default.silent
        return studio == Self.default
    }

    /// The studio put back as it came. Silent & Fast Typing has a page and a reset of its own.
    public var resettingStudio: YapKeyboardCustomization {
        YapKeyboardCustomization(silent: silent)
    }

    /// What `YapKeyLayoutRequest.options` is given: the layout, with the gap between keycaps
    /// from the craft and the weights of the keys that are missed.
    ///
    /// - Parameter accuracy: leaves the touch areas as they are when `nil`.
    public func layoutOptions(accuracy: YapKeyAccuracyHistory? = nil) -> YapKeyLayoutOptions {
        var options = layout
        if let gap = craft.seams.keyGap { options.keyGap = gap }
        if let accuracy { options.keySizeBias = YapKeySizeBias.weights(from: accuracy) }
        return options
    }
}
