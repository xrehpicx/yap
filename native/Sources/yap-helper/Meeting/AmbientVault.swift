import CryptoKit
import Foundation
import LocalAuthentication
import Security

// MARK: - Ambient Hardware Vault (Secure Enclave + Touch ID)

/// Errors thrown while sealing or unlocking an Ambient moment with the Mac's Secure Enclave.
enum AmbientVaultError: LocalizedError, Equatable {
    case secureEnclaveUnavailable
    case authenticationCanceled
    case authenticationFailed(String)
    case corruptedEnvelope
    case keyMismatch
    case decryptionFailed
    case keyStorageFailed(String)
    /// The folder already holds files sealed under a key the caller did not bring.
    case alreadySealed
    /// Everything is sealed, but a readable copy could not be removed.
    case plaintextNotRemoved
    /// A readable transcript, note or summary was about to be written into a sealed folder.
    case plaintextRefused
    /// Some of the moments asked for could not be sealed and are as they were.
    case sealingIncomplete(Int)

    /// A fixed label, safe to log: never a title, any text, a path or a system message.
    var code: String {
        switch self {
        case .secureEnclaveUnavailable: return "enclave-unavailable"
        case .authenticationCanceled: return "auth-canceled"
        case .authenticationFailed: return "auth-failed"
        case .corruptedEnvelope: return "corrupted-envelope"
        case .keyMismatch: return "key-mismatch"
        case .decryptionFailed: return "decryption-failed"
        case .keyStorageFailed: return "key-storage-failed"
        case .alreadySealed: return "already-sealed"
        case .plaintextNotRemoved: return "plaintext-not-removed"
        case .plaintextRefused: return "plaintext-refused"
        case .sealingIncomplete: return "sealing-incomplete"
        }
    }

    var errorDescription: String? {
        switch self {
        case .secureEnclaveUnavailable:
            return "This Mac does not have an available Secure Enclave."
        case .authenticationCanceled:
            return "Touch ID authentication was canceled."
        case .authenticationFailed(let msg):
            return msg.isEmpty ? "Authentication failed." : msg
        case .corruptedEnvelope:
            return "The encrypted moment header is damaged or unreadable."
        case .keyMismatch:
            return "This moment was encrypted with a different Mac's Secure Enclave key."
        case .decryptionFailed:
            return "Could not decrypt this Ambient moment."
        case .keyStorageFailed(let msg):
            return "Could not save the Secure Enclave key reference: \(msg)"
        case .alreadySealed:
            return "This moment is already encrypted."
        case .plaintextNotRemoved:
            return "This moment was encrypted, but an unencrypted copy could not be removed."
        case .plaintextRefused:
            return "This moment is encrypted, so it was not saved unencrypted."
        case .sealingIncomplete(let count):
            return "\(count) Ambient moment\(count == 1 ? "" : "s") could not be encrypted and \(count == 1 ? "is" : "are") still unencrypted."
        }
    }
}

/// Per-moment envelope written to `<sessionDir>/vault.json`.
///
/// The session's random 256-bit Data Encryption Key (DEK) is wrapped with an ephemeral P-256 ECDH
/// key agreement against the Mac's Secure Enclave public key (ECIES + HKDF-SHA256 + AES-256-GCM).
/// Encryption uses ONLY the public key (zero Touch ID prompts while Ambient records in the
/// background). Decryption requires the Secure Enclave private key to run ECDH inside hardware,
/// which enforces a fresh Touch ID / user-presence check for each single access.
struct AmbientVaultEnvelope: Codable, Equatable, Sendable {
    static let currentVersion = 1

    var version: Int = currentVersion
    var sessionId: String
    var keyId: String
    /// 65-byte uncompressed X9.63 ephemeral P-256 public key.
    var ephemeralPublicKey: Data
    /// AES-256-GCM combined representation (nonce || ciphertext || tag) of the 32-byte DEK,
    /// authenticated with `sessionId` as AAD.
    var wrappedDEK: Data
    var createdAt: String
}

/// Pluggable key backend so production uses Apple's hardware Secure Enclave + Touch ID while
/// headless unit tests can exercise every cryptographic path deterministically.
protocol AmbientVaultKeyBackend: Sendable {
    var isHardwareBacked: Bool { get }
    var isAvailable: Bool { get }
    /// Ensures a keypair exists and returns its identifier and public key WITHOUT prompting for Touch ID.
    func ensurePublicKey() throws -> (keyId: String, publicKey: P256.KeyAgreement.PublicKey)
    /// Unwraps a moment's DEK using the private key (triggers Touch ID in the Secure Enclave).
    func unwrapDEK(
        envelope: AmbientVaultEnvelope,
        reason: String,
        allowAuthReuseSeconds: TimeInterval
    ) throws -> SymmetricKey
}

/// Production backend using `CryptoKit.SecureEnclave.P256.KeyAgreement.PrivateKey` (Apple Silicon / T2).
///
/// Only the hardware-sealed `dataRepresentation` (which is encrypted to this Mac's Secure Enclave
/// silicon UID and unusable on any other machine) and the 65-byte public key are persisted at
/// `~/Library/Application Support/yap/ambient-vault.json` (mode `0600`).
final class SecureEnclaveVaultBackend: AmbientVaultKeyBackend, @unchecked Sendable {
    static let shared = SecureEnclaveVaultBackend()

    private struct StoredKey: Codable {
        var version: Int = 1
        var keyId: String
        var privateKeyRepresentation: Data
        var publicKeyX963: Data
        var createdAt: String
    }

    private let keyFileURL: URL
    private let lock = NSLock()

    init(keyFileURL: URL = Paths.support.appendingPathComponent("ambient-vault.json")) {
        self.keyFileURL = keyFileURL
    }

    var isHardwareBacked: Bool { true }
    var isAvailable: Bool { SecureEnclave.isAvailable }

    func ensurePublicKey() throws -> (keyId: String, publicKey: P256.KeyAgreement.PublicKey) {
        lock.lock()
        defer { lock.unlock() }

        if let existing = loadStoredKeyLocked() {
            let pub = try P256.KeyAgreement.PublicKey(x963Representation: existing.publicKeyX963)
            return (existing.keyId, pub)
        }
        guard SecureEnclave.isAvailable else {
            throw AmbientVaultError.secureEnclaveUnavailable
        }

        var acError: Unmanaged<CFError>?
        guard let accessControl = SecAccessControlCreateWithFlags(
            nil,
            kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            [.privateKeyUsage, .userPresence],
            &acError
        ) else {
            let msg = acError?.takeRetainedValue().localizedDescription ?? "SecAccessControl error"
            throw AmbientVaultError.keyStorageFailed(msg)
        }

        let privateKey: SecureEnclave.P256.KeyAgreement.PrivateKey
        do {
            privateKey = try SecureEnclave.P256.KeyAgreement.PrivateKey(accessControl: accessControl)
        } catch {
            throw AmbientVaultError.keyStorageFailed(error.localizedDescription)
        }

        let keyId = UUID().uuidString.lowercased()
        let stored = StoredKey(
            keyId: keyId,
            privateKeyRepresentation: privateKey.dataRepresentation,
            publicKeyX963: privateKey.publicKey.x963Representation,
            createdAt: ISO8601DateFormatter().string(from: Date())
        )
        try saveStoredKeyLocked(stored)
        return (keyId, privateKey.publicKey)
    }

    func unwrapDEK(
        envelope: AmbientVaultEnvelope,
        reason: String,
        allowAuthReuseSeconds: TimeInterval
    ) throws -> SymmetricKey {
        guard SecureEnclave.isAvailable else {
            throw AmbientVaultError.secureEnclaveUnavailable
        }
        let stored: StoredKey = try {
            lock.lock()
            defer { lock.unlock() }
            guard let record = loadStoredKeyLocked() else {
                throw AmbientVaultError.keyMismatch
            }
            return record
        }()
        guard stored.keyId == envelope.keyId else {
            throw AmbientVaultError.keyMismatch
        }
        let ephemeralPub: P256.KeyAgreement.PublicKey
        do {
            ephemeralPub = try P256.KeyAgreement.PublicKey(x963Representation: envelope.ephemeralPublicKey)
        } catch {
            throw AmbientVaultError.corruptedEnvelope
        }

        // Fresh LAContext per unlock with reuse duration = 0 for single-moment access so Touch ID
        // prompts every time a locked moment is opened.
        let context = LAContext()
        context.localizedReason = reason
        context.touchIDAuthenticationAllowableReuseDuration = max(0, allowAuthReuseSeconds)

        let sharedSecret: SharedSecret
        do {
            let seKey = try SecureEnclave.P256.KeyAgreement.PrivateKey(
                dataRepresentation: stored.privateKeyRepresentation,
                authenticationContext: context
            )
            sharedSecret = try seKey.sharedSecretFromKeyAgreement(with: ephemeralPub)
        } catch {
            throw Self.classifyAuthError(error)
        }

        return try AmbientVaultCrypto.unwrapDEK(
            wrappedDEK: envelope.wrappedDEK,
            sharedSecret: sharedSecret,
            sessionId: envelope.sessionId
        )
    }

    private func loadStoredKeyLocked() -> StoredKey? {
        guard let data = try? Data(contentsOf: keyFileURL) else { return nil }
        return try? JSONDecoder().decode(StoredKey.self, from: data)
    }

    private func saveStoredKeyLocked(_ key: StoredKey) throws {
        let dir = keyFileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(key)
        try data.write(to: keyFileURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyFileURL.path)
    }

    private static func classifyAuthError(_ error: Error) -> AmbientVaultError {
        let ns = error as NSError
        // LAError.userCancel (-2), LAError.systemCancel (-4), LAError.appCancel (-9), errSecUserCanceled (-128)
        if ns.code == LAError.userCancel.rawValue
            || ns.code == LAError.systemCancel.rawValue
            || ns.code == LAError.appCancel.rawValue
            || ns.code == Int(errSecUserCanceled)
        {
            return .authenticationCanceled
        }
        let lower = ns.localizedDescription.lowercased()
        if lower.contains("cancel") {
            return .authenticationCanceled
        }
        return .authenticationFailed(ns.localizedDescription)
    }
}

/// Deterministic in-memory P-256 backend used in unit tests (no Touch ID prompt required).
final class SoftwareVaultBackend: AmbientVaultKeyBackend, @unchecked Sendable {
    let keyId: String
    private let privateKey: P256.KeyAgreement.PrivateKey
    private let onAuthorize: ((_ reason: String, _ reuseSeconds: TimeInterval) throws -> Void)?

    init(
        keyId: String = UUID().uuidString.lowercased(),
        privateKey: P256.KeyAgreement.PrivateKey = P256.KeyAgreement.PrivateKey(),
        onAuthorize: ((_ reason: String, _ reuseSeconds: TimeInterval) throws -> Void)? = nil
    ) {
        self.keyId = keyId
        self.privateKey = privateKey
        self.onAuthorize = onAuthorize
    }

    var isHardwareBacked: Bool { false }
    var isAvailable: Bool { true }

    func ensurePublicKey() throws -> (keyId: String, publicKey: P256.KeyAgreement.PublicKey) {
        (keyId, privateKey.publicKey)
    }

    func unwrapDEK(
        envelope: AmbientVaultEnvelope,
        reason: String,
        allowAuthReuseSeconds: TimeInterval
    ) throws -> SymmetricKey {
        guard envelope.keyId == keyId else { throw AmbientVaultError.keyMismatch }
        try onAuthorize?(reason, allowAuthReuseSeconds)
        let ephemeralPub: P256.KeyAgreement.PublicKey
        do {
            ephemeralPub = try P256.KeyAgreement.PublicKey(x963Representation: envelope.ephemeralPublicKey)
        } catch {
            throw AmbientVaultError.corruptedEnvelope
        }
        let sharedSecret = try privateKey.sharedSecretFromKeyAgreement(with: ephemeralPub)
        return try AmbientVaultCrypto.unwrapDEK(
            wrappedDEK: envelope.wrappedDEK,
            sharedSecret: sharedSecret,
            sessionId: envelope.sessionId
        )
    }
}

// MARK: - Low-Level Crypto Primitives

enum AmbientVaultCrypto {
    private static let hkdfSalt = Data("yap.ambient.vault.v1".utf8)
    private static let fileMagic = Data("YAPV1".utf8)

    static func deriveKEK(from sharedSecret: SharedSecret, sessionId: String) -> SymmetricKey {
        sharedSecret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: hkdfSalt,
            sharedInfo: Data(sessionId.utf8),
            outputByteCount: 32
        )
    }

    static func wrapDEK(
        _ dek: SymmetricKey,
        for recipientPublicKey: P256.KeyAgreement.PublicKey,
        keyId: String,
        sessionId: String
    ) throws -> AmbientVaultEnvelope {
        let ephemeral = P256.KeyAgreement.PrivateKey()
        let shared = try ephemeral.sharedSecretFromKeyAgreement(with: recipientPublicKey)
        let kek = deriveKEK(from: shared, sessionId: sessionId)
        let dekBytes = dek.withUnsafeBytes { Data($0) }
        let sealed = try AES.GCM.seal(dekBytes, using: kek, authenticating: Data(sessionId.utf8))
        guard let combined = sealed.combined else {
            throw AmbientVaultError.corruptedEnvelope
        }
        return AmbientVaultEnvelope(
            sessionId: sessionId,
            keyId: keyId,
            ephemeralPublicKey: ephemeral.publicKey.x963Representation,
            wrappedDEK: combined,
            createdAt: ISO8601DateFormatter().string(from: Date())
        )
    }

    static func unwrapDEK(
        wrappedDEK: Data,
        sharedSecret: SharedSecret,
        sessionId: String
    ) throws -> SymmetricKey {
        let kek = deriveKEK(from: sharedSecret, sessionId: sessionId)
        do {
            let box = try AES.GCM.SealedBox(combined: wrappedDEK)
            let dekBytes = try AES.GCM.open(box, using: kek, authenticating: Data(sessionId.utf8))
            guard dekBytes.count == 32 else { throw AmbientVaultError.decryptionFailed }
            return SymmetricKey(data: dekBytes)
        } catch {
            throw AmbientVaultError.decryptionFailed
        }
    }

    /// Seals a file payload with AES-256-GCM authenticated by `"\(sessionId)/\(fileName)"`.
    static func sealPayload(_ plaintext: Data, using dek: SymmetricKey, sessionId: String, fileName: String) throws -> Data {
        let aad = Data("\(sessionId)/\(fileName)".utf8)
        let sealed = try AES.GCM.seal(plaintext, using: dek, authenticating: aad)
        guard let combined = sealed.combined else {
            throw AmbientVaultError.corruptedEnvelope
        }
        var out = Data(capacity: fileMagic.count + combined.count)
        out.append(fileMagic)
        out.append(combined)
        return out
    }

    /// Opens a `.yapenc` file payload sealed with `sealPayload`.
    static func openPayload(_ ciphertext: Data, using dek: SymmetricKey, sessionId: String, fileName: String) throws -> Data {
        guard ciphertext.count > fileMagic.count, ciphertext.prefix(fileMagic.count) == fileMagic else {
            throw AmbientVaultError.corruptedEnvelope
        }
        let body = ciphertext.dropFirst(fileMagic.count)
        let aad = Data("\(sessionId)/\(fileName)".utf8)
        do {
            let box = try AES.GCM.SealedBox(combined: body)
            return try AES.GCM.open(box, using: dek, authenticating: aad)
        } catch {
            throw AmbientVaultError.decryptionFailed
        }
    }
}

// MARK: - Unlocked Single-Access Session Handle

/// Holds the decrypted content and DEK of ONE Ambient moment in memory for a single viewing
/// session. Dropping this value immediately clears all decrypted data and keys from memory,
/// requiring a fresh Touch ID authentication on the next open.
final class UnlockedAmbientSession: @unchecked Sendable {
    let sessionId: String
    let directory: URL
    var doc: MeetingTranscriptDocument
    let waveform: WaveformCache?
    var moments: [MeetingMoment]
    private let dek: SymmetricKey

    init(
        sessionId: String,
        directory: URL,
        doc: MeetingTranscriptDocument,
        waveform: WaveformCache?,
        moments: [MeetingMoment],
        dek: SymmetricKey
    ) {
        self.sessionId = sessionId
        self.directory = directory
        self.doc = doc
        self.waveform = waveform
        self.moments = moments
        self.dek = dek
    }

    /// Decrypts the moment's playback audio (`audio.m4a.yapenc` or `audio.wav.yapenc`) purely into RAM.
    func decryptAudioData() -> Data? {
        for name in ["audio.m4a", "audio.wav"] {
            let encURL = AmbientVault.encryptedURL(for: name, in: directory)
            guard let raw = try? Data(contentsOf: encURL),
                  let plain = try? AmbientVaultCrypto.openPayload(raw, using: dek, sessionId: sessionId, fileName: name)
            else { continue }
            return plain
        }
        return nil
    }

    /// Persists an updated transcript (e.g. after renaming a speaker or toggling Saved while open)
    /// directly back to `transcript.json.yapenc` without ever writing plaintext to disk.
    func saveUpdatedTranscript(_ updated: MeetingTranscriptDocument) throws {
        doc = updated
        try reseal(updated, as: "transcript.json", removing: ["transcript.json"] + AmbientVault.derivedFileNames)
        let redacted = AmbientVault.redactedSummaryRecord(for: updated, directoryPath: directory.path)
        try MeetingStore.saveSummary(redacted, in: directory)
    }

    /// Persists updated bookmarks/moments directly back to `moments.json.yapenc`.
    func saveUpdatedMoments(_ updated: [MeetingMoment]) throws {
        moments = updated
        try reseal(updated, as: "moments.json", removing: ["moments.json"])
    }

    /// Runs `edit` on this moment's audio, which is put in the folder in the clear for the time
    /// it takes and sealed again under this moment's own key. Whether or not that works, no
    /// readable audio is left behind.
    func editAudio(backend: AmbientVaultKeyBackend, _ edit: (URL) -> Void) throws {
        guard let audio = decryptAudioData() else { return }
        do {
            try SessionFolder(directory).write(audio, to: "audio.m4a")
            edit(directory)
            _ = try AmbientVault.sealSession(in: directory, existingDEK: dek, backend: backend)
        } catch {
            AmbientVault.removeUnsealedArtifacts(in: directory)
            throw error
        }
    }

    private func reseal<T: Encodable>(_ value: T, as name: String, removing plaintext: [String]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let sealed = try AmbientVaultCrypto.sealPayload(
            encoder.encode(value), using: dek, sessionId: sessionId, fileName: name)
        let folder = try SessionFolder(directory)
        try folder.write(sealed, to: AmbientVault.encryptedName(for: name))
        for stale in plaintext { try folder.remove(stale) }
    }
}

// MARK: - Ambient Vault Operations

enum AmbientVault {
    static let envelopeFileName = "vault.json"
    static let encryptedExtension = "yapenc"

    /// Sensitive files inside an Ambient moment directory that are encrypted at rest.
    static let sensitiveFileNames = [
        "transcript.json",
        "audio.m4a",
        "audio.wav",
        "waveform.json",
        "embeddings.json",
        "speaker-embeddings.json",
        "notes.md",
        "moments.json",
        "manifest.jsonl",
        "live.jsonl",
        "title.generated",
        "agent_panels.json",
        "agent_panel_state.json",
        SpeakerOperationJournal.fileName,
    ]

    /// Readable renderings of `transcript.json`. Removed when a moment is sealed, not sealed
    /// themselves: they are made again from the transcript if it is ever decrypted for good.
    static let derivedFileNames = ["transcript.md", "transcript.rttm"]

    /// Unencrypted title override, legacy channel files and playback audio left half made:
    /// removed when a moment is sealed.
    private static let strayFileNames = [
        "title.txt", "mic.m4a", "mic.wav", "sys.m4a", "sys.wav", "audio.m4a.tmp", "audio.wav.tmp",
    ]

    /// Audio, and files not finished being written. Sealed files end in `.yapenc`.
    private static let unsealedSuffixes = [".tmp", ".part", ".m4a", ".wav", ".pcm", ".caf"]

    static var isHardwareAvailable: Bool { SecureEnclave.isAvailable }

    static func envelopeURL(in dir: URL) -> URL {
        dir.appendingPathComponent(envelopeFileName)
    }

    static func encryptedURL(for fileName: String, in dir: URL) -> URL {
        dir.appendingPathComponent(encryptedName(for: fileName))
    }

    static func encryptedName(for fileName: String) -> String { "\(fileName).\(encryptedExtension)" }

    /// Fast O(1) check for whether a session folder is locked by the Ambient Vault. Anything at
    /// all under the envelope's name counts, a dangling link too: in doubt it is locked.
    static func isSessionEncrypted(in dir: URL) -> Bool {
        var info = stat()
        return lstat(envelopeURL(in: dir).path, &info) == 0
    }

    /// Whether `dir` is sealed, so that nothing readable may be written in it. Says so in the
    /// log, naming only the `kind` of file.
    static func refusesPlaintext(_ kind: StaticString, in dir: URL) -> Bool {
        guard isSessionEncrypted(in: dir) else { return false }
        Log.info("vault: refused to write a readable \(kind) into a sealed session")
        return true
    }

    /// A fixed label for why sealing failed, safe to log: a category or a number, never a title,
    /// any text, a path or a system message.
    static func failureCode(_ error: Error) -> String {
        switch error {
        case let error as AmbientVaultError: return error.code
        case let error as SessionFolder.Failure: return error.code
        case is CryptoKitError: return "crypto"
        default: return "other-\((error as NSError).code)"
        }
    }

    /// Builds a redacted `summary.json` record with zero leaked transcript text, title,
    /// speaker names, or search corpus — keeping only the timeline slot metadata.
    static func redactedSummaryRecord(
        for doc: MeetingTranscriptDocument,
        directoryPath: String
    ) -> MeetingSessionRecord {
        let duration = max(doc.metrics.durationSeconds, doc.segments.map(\.end).max() ?? 0)
        return MeetingSessionRecord(
            id: doc.id,
            title: "Locked moment",
            createdAt: doc.createdAt,
            endedAt: doc.endedAt,
            status: doc.status,
            captureMode: doc.captureMode,
            languageMode: doc.languageMode,
            durationSeconds: duration,
            speakerCount: 0,
            wordCount: 0,
            asrEngine: "",
            diarizerEngine: "",
            previewText: "",
            directoryPath: directoryPath,
            speakerNames: [],
            soundLabels: [],
            searchIndexText: "",
            searchSchemaVersion: MeetingSessionRecord.currentSearchSchemaVersion,
            isPinned: doc.isPinned,
            isAmbient: true,
            isCollaborative: false,
            collabParticipantCount: 0,
            momentCount: 0,
            isEncrypted: true
        )
    }

    /// Redacts an existing `MeetingSessionRecord` when sealing a session without decoding the full transcript.
    static func redactedSummaryRecord(
        from existing: MeetingSessionRecord,
        directoryPath: String
    ) -> MeetingSessionRecord {
        MeetingSessionRecord(
            id: existing.id,
            title: "Locked moment",
            createdAt: existing.createdAt,
            endedAt: existing.endedAt,
            status: existing.status,
            captureMode: existing.captureMode,
            languageMode: existing.languageMode,
            durationSeconds: existing.durationSeconds,
            speakerCount: 0,
            wordCount: 0,
            asrEngine: "",
            diarizerEngine: "",
            previewText: "",
            directoryPath: directoryPath,
            speakerNames: [],
            soundLabels: [],
            searchIndexText: "",
            searchSchemaVersion: MeetingSessionRecord.currentSearchSchemaVersion,
            isPinned: existing.isPinned,
            isAmbient: true,
            isCollaborative: false,
            collabParticipantCount: 0,
            momentCount: 0,
            isEncrypted: true
        )
    }

    /// Encrypts all sensitive files in `dir` using ONLY the Secure Enclave public key (ZERO Touch ID prompt).
    ///
    /// - If `existingDEK` is provided (for an actively recording live Ambient episode), reuses that
    ///   DEK and ensures `vault.json` is written once.
    /// - Replaces `summary.json` with a redacted stub (`isEncrypted = true`).
    /// - Removes every plaintext file, but only once all of the above is on disk.
    ///
    /// When it throws before that last step, a folder that was not sealed is as it was: readable
    /// files kept, nothing half sealed. One already sealed keeps its sealed files, and whatever
    /// readable ones the caller had put beside them are for the caller to remove
    /// (`removeUnsealedArtifacts`). It never writes anything readable itself.
    ///
    /// The slides caught during it are sealed as well, or it throws and the folder is not sealed.
    /// They are looked for in `slidesRoot`, by default only for a folder of this Mac's own meetings.
    /// A picture there that cannot be placed stops it too, unless this recording `cannotOwnSlides`.
    ///
    /// - Parameter forgettingVoices: false leaves what it taught about voices to the caller, who
    ///   seals many and calls `AmbientVoiceTraces.sweep` after the last.
    @discardableResult
    static func sealSession(
        in dir: URL,
        doc: MeetingTranscriptDocument? = nil,
        existingDEK: SymmetricKey? = nil,
        backend: AmbientVaultKeyBackend = SecureEnclaveVaultBackend.shared,
        forgettingVoices: Bool = true,
        slidesRoot: URL? = nil,
        cannotOwnSlides: Bool = false
    ) throws -> SymmetricKey {
        let folder = try SessionFolder(dir)
        let isInMeetings = dir.deletingLastPathComponent().standardizedFileURL == MeetingStore.rootDirectory.standardizedFileURL
        let loadedDoc = doc ?? MeetingStore.loadTranscript(in: dir)
        let existingSummary = MeetingStore.loadSummary(in: dir)
        let sessionId = loadedDoc?.id ?? existingSummary?.id ?? dir.lastPathComponent

        let hadEnvelope = try folder.exists(envelopeFileName)
        // A new key would replace the only wrapped copy of the one those files are sealed with.
        if hadEnvelope, existingDEK == nil,
           try folder.names().contains(where: { $0.hasSuffix(".\(encryptedExtension)") })
        {
            throw AmbientVaultError.alreadySealed
        }
        let isNewlySealed = !hadEnvelope || existingDEK == nil
        let dek = existingDEK ?? SymmetricKey(size: .bits256)
        var envelope: AmbientVaultEnvelope?
        if isNewlySealed {
            // A key saved by another Mac's Secure Enclave is still on file here, and sealing under
            // it would work, but nothing could ever open it.
            guard backend.isAvailable else { throw AmbientVaultError.secureEnclaveUnavailable }
            let (keyId, pub) = try backend.ensurePublicKey()
            envelope = try AmbientVaultCrypto.wrapDEK(dek, for: pub, keyId: keyId, sessionId: sessionId)
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        var written: [String] = []
        var plaintext = derivedFileNames + strayFileNames
        do {
            func seal(_ plain: Data, as name: String) throws {
                let sealed = try AmbientVaultCrypto.sealPayload(plain, using: dek, sessionId: sessionId, fileName: name)
                try folder.write(sealed, to: encryptedName(for: name))
                written.append(encryptedName(for: name))
            }
            // Encrypt in-memory transcript directly when passed (avoids writing plaintext transcript.json at all).
            if let doc { try seal(encoder.encode(doc), as: "transcript.json") }
            // Encrypt any remaining plaintext sensitive files present in the directory.
            for name in sensitiveFileNames where try folder.exists(name) {
                plaintext.append(name)
                // A link is not one of the moment's files: it goes, and what it points at is not read.
                if try (name == "transcript.json" && doc != nil) || folder.isLink(name) { continue }
                try seal(folder.read(name), as: name)
            }
            if let envelope { try folder.write(encoder.encode(envelope), to: envelopeFileName) }
            // With the envelope there no new slide is kept (`keepSlide`), and nothing readable has gone yet.
            if isNewlySealed, let slides = slidesRoot ?? (isInMeetings ? AmbientLocalAttachmentStore.rootDirectory : nil) {
                try AmbientLocalAttachmentStore.sealSlides(
                    of: [sessionId, dir.lastPathComponent], cannotOwnSlides: cannotOwnSlides, root: slides,
                    backend: backend)
            }
            // Redacted summary.json: the timeline slot shows time & duration with zero leaked content.
            if let loadedDoc {
                try MeetingStore.saveSummary(redactedSummaryRecord(for: loadedDoc, directoryPath: dir.path), in: dir)
            } else if let existingSummary {
                try MeetingStore.saveSummary(redactedSummaryRecord(from: existingSummary, directoryPath: dir.path), in: dir)
            }
        } catch {
            if isNewlySealed {
                for name in written + [envelopeFileName] { try? folder.remove(name) }
            }
            throw error
        }

        // Sealed now, whoever sealed it. An edit to one that is open keeps its key, and it stays open.
        if isNewlySealed { BilingualSubtitles.engine.setSession(sessionId, locked: true) }

        var allRemoved = true
        for name in plaintext {
            do { try folder.remove(name) } catch { allRemoved = false }
        }
        if isNewlySealed, let index = MeetingSearchIndex.holding(dir.deletingLastPathComponent()) {
            // Its words were searchable while it was readable, turn by turn, and so was what was seen,
            // heard and saved in it. All of it is gone when this returns.
            index.remove(ids: [sessionId, dir.lastPathComponent])
        }
        if isNewlySealed, forgettingVoices {
            AmbientVoiceTraces.sweep(root: dir.deletingLastPathComponent(), also: [sessionId, dir.lastPathComponent])
        }
        guard allRemoved else { throw AmbientVaultError.plaintextNotRemoved }
        return dek
    }

    /// Removes everything readable a recorder has put in a sealed folder, with the audio and
    /// half-written files in it and in the folders below. For when sealing it failed: what is
    /// sealed, the envelope and the redacted summary stay.
    static func removeUnsealedArtifacts(in dir: URL) {
        // One that cannot be removed does not keep the others.
        func attempt(_ removal: () throws -> Void) {
            do { try removal() } catch {
                Log.info("vault: could not remove an unsealed file (code=\(failureCode(error)))")
            }
        }
        attempt {
            let folder = try SessionFolder(dir)
            for name in sensitiveFileNames + derivedFileNames + strayFileNames {
                attempt { try folder.remove(name) }
            }
            try folder.removeFiles { name in
                let name = name.lowercased()
                return unsealedSuffixes.contains { name.hasSuffix($0) }
            }
        }
    }

    /// Removes the unencrypted WAV chunks an episode's audio is recorded into.
    static func removeSpool(in dir: URL) {
        do {
            let folder = try SessionFolder(dir)
            for channel in ["mic", "sys"] {
                guard let chunks = folder.subfolder(channel) else { continue }
                for name in try chunks.names() where name.lowercased().hasSuffix(".wav") { try chunks.remove(name) }
            }
        } catch {
            Log.info("vault: could not remove spooled audio (code=\(failureCode(error)))")
        }
    }

    /// Unlocks ONE encrypted Ambient moment into memory for a single access.
    /// Always sets `allowAuthReuseSeconds = 0` so Touch ID prompts freshly every time.
    static func unlockSession(
        in dir: URL,
        reason: String,
        backend: AmbientVaultKeyBackend = SecureEnclaveVaultBackend.shared
    ) throws -> UnlockedAmbientSession {
        let envelope = try readEnvelope(in: dir)
        let dek = try backend.unwrapDEK(envelope: envelope, reason: reason, allowAuthReuseSeconds: 0)

        let txURL = encryptedURL(for: "transcript.json", in: dir)
        guard let txRaw = try? Data(contentsOf: txURL) else {
            throw AmbientVaultError.corruptedEnvelope
        }
        let txPlain = try AmbientVaultCrypto.openPayload(txRaw, using: dek, sessionId: envelope.sessionId, fileName: "transcript.json")
        guard let doc = try? JSONDecoder().decode(MeetingTranscriptDocument.self, from: txPlain) else {
            throw AmbientVaultError.decryptionFailed
        }

        var waveform: WaveformCache?
        let wfURL = encryptedURL(for: "waveform.json", in: dir)
        if let wfRaw = try? Data(contentsOf: wfURL),
           let wfPlain = try? AmbientVaultCrypto.openPayload(wfRaw, using: dek, sessionId: envelope.sessionId, fileName: "waveform.json")
        {
            waveform = try? JSONDecoder().decode(WaveformCache.self, from: wfPlain)
        }

        var moments: [MeetingMoment] = []
        let momURL = encryptedURL(for: "moments.json", in: dir)
        if let momRaw = try? Data(contentsOf: momURL),
           let momPlain = try? AmbientVaultCrypto.openPayload(momRaw, using: dek, sessionId: envelope.sessionId, fileName: "moments.json")
        {
            moments = (try? JSONDecoder().decode([MeetingMoment].self, from: momPlain)) ?? []
        }

        return UnlockedAmbientSession(
            sessionId: envelope.sessionId,
            directory: dir,
            doc: doc,
            waveform: waveform,
            moments: moments,
            dek: dek
        )
    }

    /// The trace that goes with the moments in `root`: Yap's own with Yap's own, else none.
    private static func trace(for root: URL) -> AmbientTraceStore? {
        root.standardizedFileURL == MeetingStore.rootDirectory.standardizedFileURL && !TestDataGuard.isRunningUnderXCTest
            ? .shared : nil
    }

    /// Zero-prompt bulk encryption of all completed, unencrypted Ambient moments on disk, and of
    /// the Ambient Trace beside them. The count is of moments.
    @discardableResult
    static func encryptAllPlaintextAmbientSessions(
        root: URL = MeetingStore.rootDirectory,
        backend: AmbientVaultKeyBackend = SecureEnclaveVaultBackend.shared, trace: AmbientTraceStore? = nil
    ) throws -> Int {
        // Ensure key exists once up front (propagates secureEnclaveUnavailable cleanly).
        _ = try backend.ensurePublicKey()
        // A trace that cannot be sealed does not keep the moments readable, and is said at the end.
        var traceFailure: Error?
        do { try (trace ?? self.trace(for: root))?.encryptAll() } catch {
            traceFailure = error
            Log.info("vault: could not seal the trace (code=\(failureCode(error)))")
        }
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        ) else {
            if let traceFailure { throw traceFailure }
            return 0
        }

        var count = 0
        var failed = 0
        defer { AmbientVoiceTraces.sweep(root: root, includingDeleted: true) }
        for dir in children {
            guard (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                  !MeetingStore.isSessionLocked(dir),
                  !isSessionEncrypted(in: dir)
            else { continue }
            guard let doc = MeetingStore.loadTranscript(in: dir),
                  doc.isAmbient,
                  doc.status != .recording,
                  doc.status != .finalizing
            else { continue }
            do {
                try sealSession(in: dir, doc: doc, existingDEK: nil, backend: backend, forgettingVoices: false)
                count += 1
            } catch {
                failed += 1
                Log.info("vault: could not seal an Ambient moment (code=\(failureCode(error)))")
            }
        }
        guard failed == 0 else { throw AmbientVaultError.sealingIncomplete(failed) }
        if let traceFailure { throw traceFailure }
        return count
    }

    /// Permanently decrypts ONE locked Ambient moment back to plaintext on disk (requires Touch ID).
    static func decryptSessionPermanently(
        in dir: URL,
        reason: String,
        allowAuthReuseSeconds: TimeInterval = 0,
        backend: AmbientVaultKeyBackend = SecureEnclaveVaultBackend.shared
    ) throws {
        let envelope = try readEnvelope(in: dir)
        let dek = try backend.unwrapDEK(
            envelope: envelope, reason: reason, allowAuthReuseSeconds: allowAuthReuseSeconds)

        // Everything is opened before anything is written, and the sealed files go last: a file
        // that cannot be opened leaves the moment sealed, with nothing readable beside it.
        let folder = try SessionFolder(dir)
        var opened: [(name: String, plain: Data)] = []
        for name in sensitiveFileNames where try folder.exists(encryptedName(for: name)) {
            let plain = try AmbientVaultCrypto.openPayload(
                folder.read(encryptedName(for: name)), using: dek, sessionId: envelope.sessionId, fileName: name)
            opened.append((name, plain))
        }
        do {
            for file in opened { try folder.write(file.plain, to: file.name) }
            try folder.remove(envelopeFileName)
        } catch {
            for file in opened { try? folder.remove(file.name) }
            throw error
        }
        for file in opened { try? folder.remove(encryptedName(for: file.name)) }
        BilingualSubtitles.engine.setSession(envelope.sessionId, locked: false)

        if let plain = opened.first(where: { $0.name == "transcript.json" })?.plain,
           let restoredDoc = try? JSONDecoder().decode(MeetingTranscriptDocument.self, from: plain)
        {
            // Also makes `summary.json`, `transcript.md` and `transcript.rttm` again.
            try? MeetingStore.saveTranscript(restoredDoc, in: dir)
        }
    }

    /// Permanently decrypts all encrypted Ambient moments (explicit user action from Settings).
    /// Allows a brief 30s auth reuse window ONLY for this explicit bulk decrypt so one Touch ID
    /// scan unlocks the batch.
    @discardableResult
    static func decryptAllEncryptedAmbientSessions(
        root: URL = MeetingStore.rootDirectory,
        reason: String = "Decrypt all locked Ambient moments",
        backend: AmbientVaultKeyBackend = SecureEnclaveVaultBackend.shared, trace: AmbientTraceStore? = nil
    ) throws -> Int {
        try (trace ?? self.trace(for: root))?.decryptAll(reason: reason)
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        ) else { return 0 }

        var count = 0
        for dir in children {
            guard (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                  !MeetingStore.isSessionLocked(dir),
                  isSessionEncrypted(in: dir)
            else { continue }
            try decryptSessionPermanently(
                in: dir, reason: reason, allowAuthReuseSeconds: 30, backend: backend)
            count += 1
        }
        return count
    }

    /// Counts completed Ambient sessions that are encrypted vs plaintext on disk.
    static func ambientVaultCounts(root: URL = MeetingStore.rootDirectory) -> (encrypted: Int, plaintext: Int) {
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        ) else { return (0, 0) }
        var encrypted = 0
        var plaintext = 0
        for dir in children {
            guard (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
            if isSessionEncrypted(in: dir) {
                encrypted += 1
            } else if let summary = MeetingStore.loadSummary(in: dir),
                      summary.isAmbient,
                      summary.status != .recording,
                      summary.status != .finalizing
            {
                plaintext += 1
            }
        }
        return (encrypted, plaintext)
    }

    // MARK: Envelope IO

    static func readEnvelope(in dir: URL) throws -> AmbientVaultEnvelope {
        guard let data = try? SessionFolder(dir).read(envelopeFileName),
              let env = try? JSONDecoder().decode(AmbientVaultEnvelope.self, from: data),
              env.version == AmbientVaultEnvelope.currentVersion
        else {
            throw AmbientVaultError.corruptedEnvelope
        }
        return env
    }
}
