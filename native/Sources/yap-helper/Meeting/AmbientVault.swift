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
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let plain = try encoder.encode(updated)
        let sealed = try AmbientVaultCrypto.sealPayload(plain, using: dek, sessionId: sessionId, fileName: "transcript.json")
        try sealed.write(to: AmbientVault.encryptedURL(for: "transcript.json", in: directory), options: .atomic)
        try? FileManager.default.removeItem(at: directory.appendingPathComponent("transcript.json"))
        let redacted = AmbientVault.redactedSummaryRecord(for: updated, directoryPath: directory.path)
        try? MeetingStore.saveSummary(redacted, in: directory)
    }

    /// Persists updated bookmarks/moments directly back to `moments.json.yapenc`.
    func saveUpdatedMoments(_ updated: [MeetingMoment]) throws {
        moments = updated
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let plain = try encoder.encode(updated)
        let sealed = try AmbientVaultCrypto.sealPayload(plain, using: dek, sessionId: sessionId, fileName: "moments.json")
        try sealed.write(to: AmbientVault.encryptedURL(for: "moments.json", in: directory), options: .atomic)
        try? FileManager.default.removeItem(at: directory.appendingPathComponent("moments.json"))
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
        "speaker-embeddings.json",
        "notes.md",
        "moments.json",
        "manifest.jsonl",
    ]

    static var isHardwareAvailable: Bool { SecureEnclave.isAvailable }

    static func envelopeURL(in dir: URL) -> URL {
        dir.appendingPathComponent(envelopeFileName)
    }

    static func encryptedURL(for fileName: String, in dir: URL) -> URL {
        dir.appendingPathComponent("\(fileName).\(encryptedExtension)")
    }

    /// Fast O(1) check for whether a session folder is locked by the Ambient Vault.
    static func isSessionEncrypted(in dir: URL) -> Bool {
        FileManager.default.fileExists(atPath: envelopeURL(in: dir).path)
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
    /// - Removes every plaintext sensitive file once its `.yapenc` replacement is atomically written.
    /// - Replaces `summary.json` with a redacted stub (`isEncrypted = true`).
    @discardableResult
    static func sealSession(
        in dir: URL,
        doc: MeetingTranscriptDocument? = nil,
        existingDEK: SymmetricKey? = nil,
        backend: AmbientVaultKeyBackend = SecureEnclaveVaultBackend.shared
    ) throws -> SymmetricKey {
        let fm = FileManager.default
        let loadedDoc = doc ?? MeetingStore.loadTranscript(in: dir)
        let existingSummary = MeetingStore.loadSummary(in: dir)
        let sessionId = loadedDoc?.id ?? existingSummary?.id ?? dir.lastPathComponent

        let dek: SymmetricKey
        if let existingDEK {
            dek = existingDEK
            if !fm.fileExists(atPath: envelopeURL(in: dir).path) {
                let (keyId, pub) = try backend.ensurePublicKey()
                let envelope = try AmbientVaultCrypto.wrapDEK(dek, for: pub, keyId: keyId, sessionId: sessionId)
                try writeEnvelope(envelope, in: dir)
            }
        } else {
            let (keyId, pub) = try backend.ensurePublicKey()
            dek = SymmetricKey(size: .bits256)
            let envelope = try AmbientVaultCrypto.wrapDEK(dek, for: pub, keyId: keyId, sessionId: sessionId)
            try writeEnvelope(envelope, in: dir)
        }

        // Encrypt in-memory transcript directly when passed (avoids writing plaintext transcript.json at all).
        if let doc {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let plain = try encoder.encode(doc)
            let sealed = try AmbientVaultCrypto.sealPayload(plain, using: dek, sessionId: sessionId, fileName: "transcript.json")
            try sealed.write(to: encryptedURL(for: "transcript.json", in: dir), options: .atomic)
            try? fm.removeItem(at: dir.appendingPathComponent("transcript.json"))
        }

        // Encrypt any remaining plaintext sensitive files present in the directory.
        for name in sensitiveFileNames {
            if name == "transcript.json", doc != nil { continue }
            let plainURL = dir.appendingPathComponent(name)
            guard fm.fileExists(atPath: plainURL.path), let plain = try? Data(contentsOf: plainURL) else { continue }
            let sealed = try AmbientVaultCrypto.sealPayload(plain, using: dek, sessionId: sessionId, fileName: name)
            try sealed.write(to: encryptedURL(for: name, in: dir), options: .atomic)
            try? fm.removeItem(at: plainURL)
        }

        // Also remove any stray unencrypted title override or legacy channel files inside Ambient folders.
        for stray in ["title.txt", "mic.m4a", "mic.wav", "sys.m4a", "sys.wav"] {
            let url = dir.appendingPathComponent(stray)
            if fm.fileExists(atPath: url.path) {
                try? fm.removeItem(at: url)
            }
        }

        // Write redacted summary.json so timeline slot shows time & duration with zero leaked content.
        if let loadedDoc {
            try? MeetingStore.saveSummary(redactedSummaryRecord(for: loadedDoc, directoryPath: dir.path), in: dir)
        } else if let existingSummary {
            try? MeetingStore.saveSummary(redactedSummaryRecord(from: existingSummary, directoryPath: dir.path), in: dir)
        }
        return dek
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

    /// Zero-prompt bulk encryption of all completed, unencrypted Ambient moments on disk.
    @discardableResult
    static func encryptAllPlaintextAmbientSessions(
        root: URL = MeetingStore.rootDirectory,
        backend: AmbientVaultKeyBackend = SecureEnclaveVaultBackend.shared
    ) throws -> Int {
        // Ensure key exists once up front (propagates secureEnclaveUnavailable cleanly).
        _ = try backend.ensurePublicKey()
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        ) else { return 0 }

        var count = 0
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
            if (try? sealSession(in: dir, doc: doc, existingDEK: nil, backend: backend)) != nil {
                count += 1
            }
        }
        return count
    }

    /// Permanently decrypts ONE locked Ambient moment back to plaintext on disk (requires Touch ID).
    static func decryptSessionPermanently(
        in dir: URL,
        reason: String,
        allowAuthReuseSeconds: TimeInterval = 0,
        backend: AmbientVaultKeyBackend = SecureEnclaveVaultBackend.shared
    ) throws {
        let fm = FileManager.default
        let envelope = try readEnvelope(in: dir)
        let dek = try backend.unwrapDEK(
            envelope: envelope, reason: reason, allowAuthReuseSeconds: allowAuthReuseSeconds)

        var restoredDoc: MeetingTranscriptDocument?
        for name in sensitiveFileNames {
            let encURL = encryptedURL(for: name, in: dir)
            guard fm.fileExists(atPath: encURL.path), let raw = try? Data(contentsOf: encURL) else { continue }
            let plain = try AmbientVaultCrypto.openPayload(raw, using: dek, sessionId: envelope.sessionId, fileName: name)
            try plain.write(to: dir.appendingPathComponent(name), options: .atomic)
            if name == "transcript.json" {
                restoredDoc = try? JSONDecoder().decode(MeetingTranscriptDocument.self, from: plain)
            }
            try? fm.removeItem(at: encURL)
        }
        try? fm.removeItem(at: envelopeURL(in: dir))

        if let restoredDoc {
            let summary = MeetingStore.summaryRecord(for: restoredDoc, directoryPath: dir.path)
            try? MeetingStore.saveSummary(summary, in: dir)
        }
    }

    /// Permanently decrypts all encrypted Ambient moments (explicit user action from Settings).
    /// Allows a brief 30s auth reuse window ONLY for this explicit bulk decrypt so one Touch ID
    /// scan unlocks the batch.
    @discardableResult
    static func decryptAllEncryptedAmbientSessions(
        root: URL = MeetingStore.rootDirectory,
        reason: String = "Decrypt all locked Ambient moments",
        backend: AmbientVaultKeyBackend = SecureEnclaveVaultBackend.shared
    ) throws -> Int {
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

    private static func writeEnvelope(_ envelope: AmbientVaultEnvelope, in dir: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(envelope)
        let url = envelopeURL(in: dir)
        try data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    static func readEnvelope(in dir: URL) throws -> AmbientVaultEnvelope {
        guard let data = try? Data(contentsOf: envelopeURL(in: dir)),
              let env = try? JSONDecoder().decode(AmbientVaultEnvelope.self, from: data),
              env.version == AmbientVaultEnvelope.currentVersion
        else {
            throw AmbientVaultError.corruptedEnvelope
        }
        return env
    }
}
