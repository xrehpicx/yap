import AppIntents
import SwiftUI
import WidgetKit
import YapCore

/// "Ghost Mode": a control next to the others. Turning it on runs `YapSetGhostIntent` in the Yap
/// app, which announces it for an hour: this extension has no radio and no part in that.
///
/// Whether it is on is read from the App Group, where Yap writes that and until when, and nothing
/// else.
@available(iOS 18.0, *)
struct YapGhostControl: ControlWidget {
    static let kind = YapControlKind.ghost

    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: Self.kind, provider: Provider()) { isOn in
            ControlWidgetToggle("Ghost Mode", isOn: isOn, action: YapSetGhostIntent()) { isOn in
                Label(isOn ? "On" : "Off", systemImage: isOn ? "eye.slash.fill" : "eye.slash")
            }
            .tint(.orange)
        }
        .displayName("Ghost Mode")
        .description("Ask Yap devices around you not to record you, for an hour.")
    }

    struct Provider: ControlValueProvider {
        var previewValue: Bool { false }

        func currentValue() async throws -> Bool {
            YapSharedStore.shared.isControlActive(YapControlKind.ghost)
        }
    }
}
