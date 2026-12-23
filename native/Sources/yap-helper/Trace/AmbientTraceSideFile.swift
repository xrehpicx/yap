import CryptoKit
import Foundation

/// `places.json` and `forgotten.json`: a list of rows, each either readable or sealed for the Ambient
/// Vault under a key of its own, as `#`, the key's envelope and the payload, with tabs between.
///
/// The vault seals with no Touch ID and cannot read without it. So while it is locked a change is a
/// new row, and what the rows come to is worked out once they are opened.
struct AmbientTraceSideFile {
    struct Row {
        var text: String
        /// Nil for a readable row, and for one that is damaged.
        var envelope: AmbientVaultEnvelope?
        var isSealed: Bool { text.hasPrefix("#\t") }
        var id: String? { envelope?.sessionId }
    }

    static let places = AmbientTraceSideFile(name: "places.json")
    static let forgotten = AmbientTraceSideFile(name: "forgotten.json")

    let name: String

    /// Throws when there is a file and it cannot be read: it must not be taken for an empty one.
    func rows(in root: URL) throws -> [Row] {
        let data: Data
        do { data = try SessionFolder(root).read(name) } catch SessionFolder.Failure.io(ENOENT) { return [] }
        return String(decoding: data, as: UTF8.self).split(separator: "\n").map { line in
            var row = Row(text: String(line))
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
            if row.isSealed, parts.count == 3, let envelope = Data(base64Encoded: String(parts[1])) {
                row.envelope = try? JSONDecoder().decode(AmbientVaultEnvelope.self, from: envelope)
            }
            return row
        }
    }

    /// In one step, so there is never a sealed copy beside a readable one.
    func save(_ rows: [Row], in root: URL) throws {
        try SessionFolder.create(at: root).write(Data(rows.map { $0.text + "\n" }.joined().utf8), to: name)
    }

    /// What a write that was cut short left behind, which may be readable.
    func removeDrafts(in root: URL) throws {
        let folder: SessionFolder
        do { folder = try SessionFolder(root) } catch SessionFolder.Failure.io(ENOENT) { return }
        for draft in try folder.names() where draft.hasPrefix(".\(name).") && draft.hasSuffix(".tmp") { try folder.remove(draft) }
    }

    func plain(_ value: some Encodable) throws -> Row {
        Row(text: String(decoding: try JSONEncoder.trace.encode(value), as: UTF8.self))
    }

    func sealed(_ payload: Data, with backend: AmbientVaultKeyBackend) throws -> Row {
        guard backend.isAvailable else { throw AmbientVaultError.secureEnclaveUnavailable }
        let (keyId, publicKey) = try backend.ensurePublicKey()
        let key = SymmetricKey(size: .bits256), id = "trace/\(name)/\(UUID().uuidString.lowercased())"
        let envelope = try AmbientVaultCrypto.wrapDEK(key, for: publicKey, keyId: keyId, sessionId: id)
        let sealed = try AmbientVaultCrypto.sealPayload(payload, using: key, sessionId: id, fileName: name)
        return Row(
            text: "#\t\(try JSONEncoder.trace.encode(envelope).base64EncodedString())\t\(sealed.base64EncodedString())",
            envelope: envelope)
    }

    /// A readable row that makes no sense.
    func isDamaged(_ row: Row) -> Bool {
        guard !row.isSealed else { return false }
        let data = Data(row.text.utf8)
        return name == Self.places.name
            ? (try? JSONDecoder().decode([AmbientTraceStore.SavedPlace].self, from: data)) == nil
            : (try? JSONDecoder().decode(AmbientTraceForgotten.self, from: data)) == nil
    }

    /// Nil for a row of another file, or one that was changed.
    func open<T: Decodable>(_ type: T.Type, _ row: Row, key: SymmetricKey) -> T? {
        guard let id = row.id, id.hasPrefix("trace/\(name)/"), let last = row.text.split(separator: "\t").last,
              let sealed = Data(base64Encoded: String(last)),
              let plain = try? AmbientVaultCrypto.openPayload(sealed, using: key, sessionId: id, fileName: name)
        else { return nil }
        return try? JSONDecoder().decode(type, from: plain)
    }
}

/// What a named place is recognised by and what to do there, without what it is called.
///
/// "Never Record" and "Pause" have to hold also while the vault keeps the places locked, and there
/// is no asking for a finger at every change of network. So with the vault on this is kept in
/// `recognition.sealed`, under a key made from the one in this Mac's Keychain that the tokens
/// themselves are made with.
struct AmbientTraceRecognition: Codable, Equatable {
    struct Rule: Codable, Equatable {
        var tokens: [String]
        var policy: AmbientTracePlaceName.Policy
        var rev: Double
    }

    static let fileName = "recognition.sealed"

    /// By the id of the place.
    var rules: [String: Rule] = [:]

    /// Takes over what is newer. A place with nothing to recognise it by is not in here.
    mutating func learn(_ places: [AmbientTraceStore.SavedPlace]) {
        for place in places {
            let known = rules[place.name.id]
            guard place.name.rev >= known?.rev ?? 0 else { continue }
            let tokens = place.tokens.isEmpty ? known?.tokens ?? [] : place.tokens
            rules[place.name.id] = place.name.deleted || tokens.isEmpty
                ? nil : Rule(tokens: tokens, policy: place.name.policy, rev: place.name.rev)
        }
    }

    /// Nil when there is no such file, and an error when it cannot be opened.
    static func load(from root: URL, keys: AmbientTraceKeyProvider) throws -> AmbientTraceRecognition? {
        let data: Data
        do { data = try SessionFolder(root).read(fileName) } catch SessionFolder.Failure.io(ENOENT) { return nil }
        let plain = try AES.GCM.open(AES.GCM.SealedBox(combined: data), using: key(keys), authenticating: Data(fileName.utf8))
        return try JSONDecoder().decode(AmbientTraceRecognition.self, from: plain)
    }

    func save(in root: URL, keys: AmbientTraceKeyProvider) throws {
        let sealed = try AES.GCM.seal(JSONEncoder.trace.encode(self), using: Self.key(keys), authenticating: Data(Self.fileName.utf8))
        guard let data = sealed.combined else { throw AmbientVaultError.corruptedEnvelope }
        try SessionFolder.create(at: root).write(data, to: Self.fileName)
    }

    private static func key(_ keys: AmbientTraceKeyProvider) throws -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: try keys.key(), info: Data("yap.trace.recognition.v1".utf8), outputByteCount: 32)
    }
}
