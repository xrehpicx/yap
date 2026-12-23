import SwiftUI
import YapCore

/// Lane B: the drafts in the Pocket.
struct YapPocketDraftsView: View {
    var body: some View {
        ContentUnavailableView(
            "Nothing in Your Pocket", systemImage: "tray",
            description: Text("Drafts you dictate ahead of time wait here until you use them.")
        )
        .navigationTitle("Pocket")
        .navigationBarTitleDisplayMode(.inline)
    }
}
