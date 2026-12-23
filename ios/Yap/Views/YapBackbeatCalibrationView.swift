import SwiftUI
import YapCore

/// Lane C: ten taps on the back of the iPhone, to learn how this one is held.
struct YapBackbeatCalibrationView: View {
    var body: some View {
        ContentUnavailableView(
            "Not Ready Yet", systemImage: "hand.tap",
            description: Text("Backbeat can’t be calibrated in this version of Yap.")
        )
        .navigationTitle("Calibrate")
        .navigationBarTitleDisplayMode(.inline)
    }
}
