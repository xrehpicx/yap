import Foundation

/// Photos the user picks from their library for Ambient: which are taken, and what is said after.
///
/// The system's own picker hands over the photos that were picked and nothing else, so Yap asks
/// for no permission. They are in the library already: none is ever copied back to it, whatever
/// "Save Snaps to Photos" says, and none gets the camera's look.
public enum YapLibraryImport {
    /// Of a photo as it is in the library, before anything is decoded.
    public static let byteLimit = 25 * 1_024 * 1_024
    public static let selectionLimit = 5

    public static func accepts(byteCount: Int) -> Bool {
        byteCount > 0 && byteCount <= byteLimit
    }

    /// What came of the photos that were picked together.
    public struct Outcome: Equatable, Sendable {
        public var saved: Int
        /// Over the limit.
        public var tooLarge: Int
        /// Not a photo Yap can read, not to be had from iCloud, or not to be written.
        public var failed: Int

        public init(saved: Int = 0, tooLarge: Int = 0, failed: Int = 0) {
            self.saved = saved
            self.tooLarge = tooLarge
            self.failed = failed
        }

        public var total: Int { saved + tooLarge + failed }
        public var isComplete: Bool { saved > 0 && saved == total }

        /// "Saved to Ambient", "Saved 3 photos to Ambient", "Saved 2 of 3 photos to Ambient".
        public var message: String {
            if saved == 0 {
                if failed == 0, tooLarge > 0 { return "Photos over 25 MB can't be added" }
                return total == 1 ? "That photo couldn't be added" : "Those photos couldn't be added"
            }
            if saved < total { return "Saved \(saved) of \(total) photos to Ambient" }
            return saved == 1 ? "Saved to Ambient" : "Saved \(saved) photos to Ambient"
        }
    }
}
