import Foundation
import YapCore

/// Lane A: writes a message whole, for Gist and the Reply Pad, on this iPhone's own model. What to
/// ask it is a `YapSilentPromptBuilder`'s, so the lane that knows brings its own.
///
/// `YapOnDeviceLLMPlanner` checks every answer, and gives the fragments back when one cannot be
/// used. Nothing asks for a message yet.
@MainActor
final class YapSilentComposeService {
    static let shared = YapSilentComposeService()

    var prompts: any YapSilentPromptBuilder = YapReferencePromptBuilder()
}
