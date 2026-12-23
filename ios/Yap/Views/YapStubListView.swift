import SwiftUI
import YapCore

/// Lane A: the short forms Yap knows, and those it learned from the user.
struct YapStubListView: View {
    var body: some View {
        ContentUnavailableView(
            "No Stubs Yet", systemImage: "text.append",
            description: Text("Short forms you use often show up here, with the words they stand for.")
        )
        .navigationTitle("Your Stubs")
        .navigationBarTitleDisplayMode(.inline)
    }
}
