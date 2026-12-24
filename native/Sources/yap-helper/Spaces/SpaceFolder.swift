import Foundation

// Not on the iPhone, which has another way of keeping a private folder (`YapSpaceFolder`).

/// `~/Library/Application Support/yap/Spaces`: sealed files in a folder that only this user can open and that is in
/// no backup.
struct SpaceFolder: YapSpaceFiling {
    private static let lockName = ".lock"
    private static let maxBytes = YapSpaceAsset.Format.splat.maxBytes + 1_024
    var directory: URL = Paths.support.appendingPathComponent("Spaces", isDirectory: true)

    /// A test must never touch the Spaces of the user of this Mac.
    private func folder(creating: Bool = false) throws -> PrivateFolder? {
        guard !TestDataGuard.refusesToTouch(directory) else { throw PrivateFolder.Problem.badAddress }
        return try PrivateFolder.open(directory, creating: creating)
    }

    func read(_ name: String) throws -> Data? { try folder()?.read(name, maxBytes: Self.maxBytes) }

    func write(_ data: Data, _ name: String) throws {
        guard let folder = try folder(creating: true) else { throw PrivateFolder.Problem.badAddress }
        try folder.excludeFromBackup()
        try folder.withLock(Self.lockName, waiting: 2) { _ = try folder.write(data, to: name) }
    }

    func remove(_ name: String) throws { try folder()?.remove(name) }
    func names() throws -> [String] { try folder()?.names().filter { $0 != Self.lockName } ?? [] }
}

/// The chime of a table is the one that Macs in a shared meeting room know already.
enum YapTableChime {
    static func synthesize(token: UInt32, sampleRate: Double) -> [Float] { CollabChimeModem.synthesize(token: token, sampleRate: sampleRate) }
    static func detect(in samples: [Float]) -> [CollabChimeDetection] { CollabChimeModem.detect(in: samples) }
}
