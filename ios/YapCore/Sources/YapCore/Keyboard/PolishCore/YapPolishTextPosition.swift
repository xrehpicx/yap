import Foundation

/// A place in the text, known by what comes before it. Only a hash of that is kept, in memory.
struct YapPolishTextPosition: Equatable, Sendable {
    /// Enough to tell places apart, and short enough that an app which reports more or less of
    /// a long text from one call to the next still gives the same answer.
    static let length = 32

    private let hash: Int
    private let count: Int

    init(_ contextBefore: some StringProtocol) {
        let tail = String(contextBefore.suffix(Self.length))
        hash = tail.hashValue
        count = tail.count
    }
}
