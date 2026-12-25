import CryptoKit
import Foundation
#if canImport(YapCore)
import YapCore
#endif

/// One thing said in the chat with Makima.
public struct YapMakimaTurn: Codable, Equatable, Identifiable, Sendable, YapperSecret {
    public struct Voice: Codable, Equatable, Sendable {
        public var bytes: Int
        public var duration: TimeInterval
        public var waveform: Data
    }

    public let id: Data
    public let isMine: Bool
    public let at: Date
    /// What was typed, what was made out of a voice note, or what Makima says.
    public var text: String
    /// What an answer comes from.
    public var sources: [YapMakimaSource] = []
    /// Where it was written, when that was not here: "Mac Studio".
    public var by: String?
    /// Who wrote it. Nil when nobody did, and in what an earlier Yap kept.
    public var backend: YapMakimaBackend?
    /// Somebody had her stop in the middle of it.
    public var isStopped: Bool?
    /// Something on a Mac waits for a yes.
    public var asks = false
    public var voice: Voice?
    /// The one it replies to.
    public var answers: Data?

    /// In the place of what she said from something that is not there any more.
    static let gone = "What this was about can’t be shown any more."

    init(id: Data = YapMesh.randomBytes(16), isMine: Bool, at: Date, text: String) {
        (self.id, self.isMine, self.at, self.text) = (id, isMine, at, text)
    }

    /// Where it was written, as it stands under it: "On Raj’s Mac", "On this iPhone".
    public var place: String? {
        backend.map { YapMakimaPlace($0, name: by).words } ?? by.map { "On \($0)" }
    }
}

/// The chat with Makima on the disk of this device: in a folder of its own, each turn sealed with a key from the
/// Keychain. In no backup, on no other device, and shut under Privacy Lock.
public final class YapMakimaStore: @unchecked Sendable {
    public static let keychainService = "com.yap-dictate.lyla"
    static let mostTurns = 400
    private static let account = "lyla", draftRow = Data("draft".utf8)

    private let folder: YapMeshFolderProviding
    private let secrets: YapperSecretStoring
    private let gate: YapMeshGate
    private let queue = DispatchQueue(label: "yap.makima.store", qos: .userInitiated)
    private var db: YapMeshDatabase?

    /// - Parameter gate: asked before and after everything.
    public init(folder: YapMeshFolderProviding, secrets: YapperSecretStoring, gate: YapMeshGate) {
        (self.folder, self.secrets, self.gate) = (folder, secrets, gate)
    }

    /// When this returns nothing is open, and the key is let go of.
    func close() {
        queue.sync {
            db?.close()
            db = nil
        }
    }

    var isOpen: Bool { queue.sync { db != nil } }
    /// There is a chat, without making one.
    var isThere: Bool { (try? folder.exists()) == true }

    private func opened() throws -> YapMeshDatabase {
        if let db { return db }
        let isNew = try !folder.exists()
        var key = try secrets.secret(Self.account)
        if key?.count != 32 {
            // Without its key the file says nothing, and it is not for Yap to decide that it can go.
            guard isNew, key == nil else { throw YapMesh.Failure.unreadable }
            let new = YapMesh.randomBytes(32)
            try secrets.save(new, Self.account)
            key = new
        }
        let made = try YapMeshDatabase(url: folder.prepare(), key: SymmetricKey(data: key!))
        do {
            switch try made.int("PRAGMA user_version") {
            case 0:
                try made.execute("""
                    BEGIN; CREATE TABLE turns (id BLOB PRIMARY KEY, at INTEGER NOT NULL, sealed BLOB NOT NULL) WITHOUT ROWID;
                    CREATE INDEX turns_at ON turns (at);
                    CREATE TABLE extras (id BLOB PRIMARY KEY, sealed BLOB NOT NULL); PRAGMA user_version = 1; COMMIT;
                    """)
            case 1: break
            default: throw YapMesh.Failure.unsupportedVersion
            }
        } catch {
            made.close()
            throw error
        }
        db = made
        return made
    }

    private func perform<T: Sendable>(_ body: @escaping (YapMeshDatabase) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                continuation.resume(with: Result {
                    guard !gate.isLocked else { throw YapMesh.Failure.locked }
                    let value = try body(opened())
                    guard !gate.isLocked else {
                        db?.close()
                        db = nil
                        throw YapMesh.Failure.locked
                    }
                    return value
                })
            }
        }
    }

    /// Oldest first, and what was being written.
    func read() async throws -> (turns: [YapMakimaTurn], draft: String) {
        try await perform { db in
            let turns = try db.all("SELECT id, sealed FROM turns ORDER BY at DESC, id LIMIT \(Self.mostTurns)") { row in
                try JSONDecoder().decode(YapMakimaTurn.self, from: db.open(row.blob(1), "turns", row.blob(0)))
            }
            let draft = try db.first("SELECT sealed FROM extras WHERE id = ?", [.blob(Self.draftRow)]) {
                String(decoding: try db.open($0.blob(0), "extras", Self.draftRow), as: UTF8.self)
            }
            return (turns.reversed(), draft ?? "")
        }
    }

    /// In the place of the one with its id. The oldest make room.
    func save(_ turns: [YapMakimaTurn], voice: Data? = nil) async throws {
        try await perform { db in
            try db.transaction {
                for turn in turns {
                    try db.run("INSERT INTO turns (id, at, sealed) VALUES (?, ?, ?) ON CONFLICT (id) DO UPDATE SET sealed = excluded.sealed", [
                        .blob(turn.id), .date(turn.at), db.seal(JSONEncoder().encode(turn), "turns", turn.id),
                    ])
                }
                if let voice, let id = turns.first?.id {
                    try db.run("INSERT OR REPLACE INTO extras (id, sealed) VALUES (?, ?)", [.blob(id), db.seal(voice, "extras", id)])
                }
                try db.run("DELETE FROM turns WHERE id IN (SELECT id FROM turns ORDER BY at DESC, id LIMIT -1 OFFSET \(Self.mostTurns))")
                try db.run("DELETE FROM extras WHERE id <> ? AND id NOT IN (SELECT id FROM turns)", [.blob(Self.draftRow)])
            }
        }
    }

    func voice(of id: Data) async throws -> Data {
        guard let audio = try await perform({ db in
            try db.first("SELECT sealed FROM extras WHERE id = ?", [.blob(id)]) { try db.open($0.blob(0), "extras", id) }
        }) else { throw YapMesh.Failure.gone }
        return audio
    }

    func delete(_ ids: [Data]) async throws {
        try await perform { db in
            try db.transaction {
                for id in ids { for table in ["turns", "extras"] { try db.run("DELETE FROM \(table) WHERE id = ?", [.blob(id)]) } }
            }
        }
    }

    func keep(draft: String) async throws {
        try await perform { db in
            guard !draft.isEmpty else { return try db.run("DELETE FROM extras WHERE id = ?", [.blob(Self.draftRow)]) }
            try db.run("INSERT OR REPLACE INTO extras (id, sealed) VALUES (?, ?)", [
                .blob(Self.draftRow), db.seal(Data(draft.utf8), "extras", Self.draftRow),
            ])
        }
    }

    /// The file and its key, also when it could not be read.
    func erase() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                continuation.resume(with: Result {
                    guard !gate.isLocked else { throw YapMesh.Failure.locked }
                    db?.close()
                    db = nil
                    try folder.remove()
                    try secrets.remove(Self.account)
                })
            }
        }
    }
}
