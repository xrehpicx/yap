import Foundation

/// Settings for what Yap does with macOS itself, under `system` in config.json. One part for each
/// pack, in the pack's own folder, so that packs can grow side by side.
///
/// Every part and every key may be missing or damaged and then has its default: a file written by
/// an older Yap, or by hand, never costs a setting beside it.
struct MacSystemConfig: Codable, Equatable, Sendable {
    var craft = MacCraftConfig()
    var captureHardware = MacCaptureHardwareConfig()
    var systemSurface = MacSystemSurfaceConfig()

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        craft = c.tolerant(.craft, default: craft)
        captureHardware = c.tolerant(.captureHardware, default: captureHardware)
        systemSurface = c.tolerant(.systemSurface, default: systemSurface)
    }
}

/// Pack 1, System Craft.
struct MacCraftConfig: Codable, Equatable, Sendable {
    /// Polish with Apple's on-device model while Yap's own is not running, or not downloaded.
    var systemLanguageModel = true
    /// Read Aloud in the user's Personal Voice. Off until it is asked for.
    var personalVoiceReadBack = false
    /// Trackpad detents while scrubbing, and Force Click on a transcript line.
    var trackpadFeedback = true
    /// Write Quick Catch-Up with Apple's on-device model. Off, Yap's own local model writes it.
    var appleIntelligenceForSummaries = true

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        systemLanguageModel = c.tolerant(.systemLanguageModel, default: systemLanguageModel)
        personalVoiceReadBack = c.tolerant(.personalVoiceReadBack, default: personalVoiceReadBack)
        trackpadFeedback = c.tolerant(.trackpadFeedback, default: trackpadFeedback)
        appleIntelligenceForSummaries = c.tolerant(.appleIntelligenceForSummaries, default: appleIntelligenceForSummaries)
    }
}

extension KeyedDecodingContainer {
    /// The value under `key`, or `fallback` when it is missing, null or not what it should be.
    func tolerant<Value: Decodable>(_ key: Key, default fallback: Value) -> Value {
        (try? decodeIfPresent(Value.self, forKey: key)) ?? fallback
    }
}
