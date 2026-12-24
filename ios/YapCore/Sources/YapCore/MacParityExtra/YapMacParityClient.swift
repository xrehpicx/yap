import Foundation

// What a paired Mac does for this iPhone beyond dictation: voice isolation, mood ribbons,
// meeting intelligence, archive search, voiceprint sync, cover art, hooks and agent panels.
// This file is the way there; each of them has its own file beside it.
//
// Every request goes to one paired Mac under that Mac's own token. Its addresses are tried in
// order, and one that accepts no connection hands on to the next. One that took the request is
// never followed by another: the work may already be done.
//
// Nothing is sent to a Mac before it has said that it runs a Yap that can sync with this one
// (`YapMacVersionCheck`).
//
// Privacy Lock is read before a request is made and again before its answer is used. With it
// on nothing is sent and nothing that came back is handed over.

// MARK: - Endpoints

public enum YapMacParityEndpoint: String, CaseIterable, Sendable {
    case isolateVoice = "/v1/compute/isolate-voice"
    case moodRibbon = "/v1/compute/mood-ribbon"
    case meetingIntel = "/v1/compute/meeting-intel"
    case search = "/v1/compute/search"
    case voiceprints = "/v1/sync/voiceprints"
    case coverArt = "/v1/compute/cover-art"
    case fireHook = "/v1/remote/hooks/fire"
    case agentPanels = "/v1/remote/agent-panels"
    /// Only ever over a transport that seals everything: `YapperHandoffClient`.
    case yapperID = "/v1/sync/yapper-id"

    /// The most bytes the Mac takes. The same as `PhoneSyncParityExtraRoute.maxBodyBytes` there.
    public var maxBodyBytes: Int {
        switch self {
        case .isolateVoice, .moodRibbon: return (YapParityAudio.maxBytes + 2) / 3 * 4 + 256 * 1024
        case .meetingIntel: return 2 * 1024 * 1024
        case .voiceprints: return 4 * 1024 * 1024
        case .agentPanels: return 512 * 1024
        case .search, .coverArt, .fireHook: return 16 * 1024
        case .yapperID: return YapperHandoff.maxBodyBytes
        }
    }

    /// How long the Mac gets, finding it included.
    public var timeout: TimeInterval {
        switch self {
        // The Mac takes a meeting of up to an hour.
        case .isolateVoice: return 600
        case .moodRibbon: return 180
        case .meetingIntel, .coverArt: return 120
        case .agentPanels: return 60
        case .search, .voiceprints: return 10
        case .fireHook: return 6
        case .yapperID: return YapperHandoffClient.timeout
        }
    }

    /// Asked only of a Mac with "Use for Compute" on.
    public var needsCompute: Bool {
        switch self {
        case .voiceprints, .fireHook, .yapperID: return false
        default: return true
        }
    }
}

// MARK: - Failures

public enum YapMacParityExtraFailure: Error, Equatable, Sendable {
    /// Privacy Lock is on, on this iPhone.
    case privacyLocked
    /// The Ambient Vault or a privacy lock is on, on the Mac.
    case macLocked
    /// Compute is off for this Mac, on either side.
    case disabled
    /// Hooks are paused on the Mac.
    case paused
    /// The Mac's owner does not let an iPhone do this.
    case notAllowed
    case busy
    /// The model this needs is not on the Mac.
    case unavailable
    case unauthorized
    /// A Mac from before it could do this.
    case unsupported
    /// The Mac or this iPhone has to be updated first. Nothing was sent, or the Mac refused it.
    case updateRequired(YapPeerUpdateRequirement.Side)
    case unreachable
    case timeout
    case tooLarge
    /// The recording runs longer than the Mac takes, however few bytes it is.
    case tooLong
    /// What was to be sent, or what the Mac was sent, is not valid.
    case invalid
    case badResponse
    case server(Int)

    /// Worth trying again later: nothing is wrong with the request.
    public var isTransient: Bool {
        switch self {
        case .busy, .unavailable, .unreachable, .timeout, .updateRequired: return true
        default: return false
        }
    }

    init?(status: Int, body: Data) {
        guard !(200..<300).contains(status) else { return nil }
        let code = (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["code"] as? String
        switch (status, code) {
        case (_, "vault_locked"), (_, "privacy_locked"): self = .macLocked
        case (_, "disabled"): self = .disabled
        case (_, "paused"): self = .paused
        case (_, "not_allowed"), (_, "unknown_panel"): self = .notAllowed
        case (_, "busy"): self = .busy
        case (_, "unavailable"): self = .unavailable
        case (400, _): self = .invalid
        case (401, _): self = .unauthorized
        case (403, _): self = .notAllowed
        case (404, _), (405, _), (501, _): self = .unsupported
        case (408, _), (504, _): self = .timeout
        case (413, "too_long"): self = .tooLong
        case (413, _): self = .tooLarge
        case (429, _), (503, _): self = .busy
        default: self = .server(status)
        }
    }

    init(_ error: Error) {
        if let failure = error as? YapMacParityExtraFailure {
            self = failure
            return
        }
        if let mismatch = error as? YapMacVersionCheck.Mismatch {
            self = .updateRequired(mismatch.requirement.side)
            return
        }
        switch YapMacComputeAPI.failure(for: error) {
        case .disabled: self = .disabled
        case .busy: self = .busy
        case .unavailable: self = .unavailable
        case .timeout: self = .timeout
        case .unreachable: self = .unreachable
        case .unauthorized: self = .unauthorized
        case .unsupported: self = .unsupported
        // Only a dictation stream ends for this.
        case .badResponse, .tooLong: self = .badResponse
        case .privacyLocked: self = .privacyLocked
        case .server(let status): self = .server(status)
        }
    }

    /// What a meeting's page says when `mac` did not paint its cover or clean up its voices.
    public func studioMessage(mac: String) -> String {
        switch self {
        case .tooLarge: return "This recording is over 25 MB"
        case .tooLong: return "This recording is too long for \(mac)"
        case .busy: return "\(mac) is busy"
        case .unavailable: return "\(mac) doesn't have the model for this"
        case .timeout: return "\(mac) took too long"
        case .unsupported, .updateRequired(.mac): return "Update Yap on \(mac)"
        case .updateRequired(.iPhone): return "Update Yap on this iPhone"
        case .macLocked, .disabled, .notAllowed, .paused: return "\(mac) doesn't allow this right now"
        case .privacyLocked: return "Privacy Lock is on"
        case .invalid: return "Couldn't read this meeting"
        case .unauthorized, .unreachable, .badResponse, .server: return "Couldn't reach \(mac)"
        }
    }
}

// MARK: - The client

public struct YapMacParityClient: Sendable {
    /// Bigger than any answer: 25 MB of audio as base64, and what comes with it.
    static let maxAnswerBytes = 40 * 1024 * 1024

    private let transport: YapSyncTransport
    private let connectTimeout: TimeInterval
    private let versions: YapMacVersionCheck
    private let isPrivacyLocked: @Sendable () -> Bool

    /// - Parameters:
    ///   - versions: `.standard` in the app.
    ///   - isPrivacyLocked: Privacy Lock as the store has it at the moment of asking.
    ///
    ///   Neither has a default: whoever makes a client has to say.
    public init(
        transport: YapSyncTransport,
        versions: YapMacVersionCheck,
        connectTimeout: TimeInterval = YapComputeTiming.connectTimeout,
        isPrivacyLocked: @escaping @Sendable () -> Bool
    ) {
        self.transport = transport
        self.connectTimeout = connectTimeout
        self.versions = versions
        self.isPrivacyLocked = isPrivacyLocked
    }

    public var privacyLocked: Bool { isPrivacyLocked() }

    /// Throws while Privacy Lock is on.
    func requireUnlocked() throws {
        if isPrivacyLocked() { throw YapMacParityExtraFailure.privacyLocked }
    }

    static func request<Body: Encodable>(
        _ endpoint: YapMacParityEndpoint, token: String, body: Body
    ) throws -> YapHTTPRequest {
        // A number that is not one cannot be written as JSON, and ends up here too.
        guard let data = try? YapRemoteMacAPI.encodedBody(body) else { throw YapMacParityExtraFailure.invalid }
        guard data.count <= endpoint.maxBodyBytes else { throw YapMacParityExtraFailure.tooLarge }
        return YapHTTPRequest(
            method: "POST", path: endpoint.rawValue,
            headers: ["Authorization": "Bearer \(token)", "Content-Type": "application/json"], body: data)
    }

    /// Sends `body` to `mac` and reads the answer. Throws a `YapMacParityExtraFailure`, or
    /// `CancellationError`.
    ///
    /// - Parameter timeout: less than the endpoint's own, when nobody at the Mac is waited for.
    func post<Body: Encodable, Answer: Decodable>(
        _ endpoint: YapMacParityEndpoint, _ body: Body, to mac: YapPairedMac, timeout: TimeInterval? = nil,
        as type: Answer.Type = Answer.self
    ) async throws -> Answer {
        try requireUnlocked()
        guard !mac.token.isEmpty else { throw YapMacParityExtraFailure.unauthorized }
        guard !endpoint.needsCompute || mac.computeEnabled else { throw YapMacParityExtraFailure.disabled }
        let response = try await exchange(
            try Self.request(endpoint, token: mac.token, body: body), with: mac, timeout: timeout ?? endpoint.timeout)
        try requireUnlocked()
        if let failure = YapMacParityExtraFailure(status: response.status, body: response.body) { throw failure }
        guard response.body.count <= Self.maxAnswerBytes,
              let answer = try? JSONDecoder().decode(type, from: response.body)
        else { throw YapMacParityExtraFailure.badResponse }
        return answer
    }

    private func exchange(
        _ request: YapHTTPRequest, with mac: YapPairedMac, timeout: TimeInterval
    ) async throws -> YapHTTPResponse {
        do {
            return try await YapProximity.walk(
                mac.endpointCandidates(), timeout: timeout, connectTimeout: connectTimeout,
                isUnreachable: { !($0 is CancellationError) && YapMacParityExtraFailure($0) == .unreachable }
            ) { address, left, connect in
                // Asked for every address: the lock may go on while an earlier one is being tried.
                try requireUnlocked()
                return try await versions.send(
                    request, to: address, token: mac.token, over: transport, timeout: left, connectTimeout: connect,
                    mayGo: requireUnlocked)
            }.answer
        } catch YapProximity.WalkFailure.outOfTime {
            throw YapMacParityExtraFailure.timeout
        } catch YapProximity.WalkFailure.unreachable {
            throw YapMacParityExtraFailure.unreachable
        } catch {
            if error is CancellationError || error is YapMacParityExtraFailure { throw error }
            throw YapMacParityExtraFailure(error)
        }
    }
}

// MARK: - What may be sent and kept

enum YapParityText {
    static let maxIDLength = 96

    /// An identifier as it is, or nil: letters, digits and `-_.:#`, never `..`.
    static func id(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty, raw != ".", raw.utf8.count <= maxIDLength, !raw.contains(".."),
              raw.utf8.allSatisfy({ byte in
                  (0x30...0x39).contains(byte) || (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte)
                      || [0x2D, 0x5F, 0x2E, 0x3A, 0x23].contains(byte)
              })
        else { return nil }
        return raw
    }

    /// One line without control characters, at most `limit` characters, nil when empty.
    static func line(_ raw: String?, limit: Int) -> String? {
        guard let raw else { return nil }
        let flat = raw.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
        let scalars = flat.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        let text = String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : String(text.prefix(limit))
    }

    static func lines(_ raw: [String]?, count: Int, limit: Int) -> [String] {
        Array((raw ?? []).lazy.compactMap { line($0, limit: limit) }.prefix(count))
    }
}

/// A list that leaves out what it cannot read, so one entry from a newer Mac does not cost the rest.
struct YapParityLossyList<Element: Decodable>: Decodable {
    var elements: [Element]

    private struct Slot: Decodable {
        var value: Element?
        init(from decoder: Decoder) throws { value = try? Element(from: decoder) }
    }

    init(from decoder: Decoder) throws {
        elements = try decoder.singleValueContainer().decode([Slot].self).compactMap(\.value)
    }
}

extension YapParityLossyList: Sendable where Element: Sendable {}

/// Files that stay Yap's own: covers a Mac rendered, and voiceprints. They live under one folder
/// of the App Group and are named by relative paths, which can never lead out of it. Nothing here
/// knows Apple Photos exists.
public struct YapParityPrivateStore: Sendable {
    public enum Failure: Error, Equatable, Sendable {
        case invalidPath
    }

    /// Always false, for whoever shows where a cover went.
    public static let savedToPhotos = false
    static let maxDepth = 4

    public let root: URL

    /// - Parameter root: a folder of its own inside `YapSharedStore.containerURL`.
    public init(root: URL) {
        self.root = root.standardizedFileURL
    }

    /// The file `path` names. Refuses an absolute path, `~`, `.` and `..`, hidden names, anything
    /// but letters, digits and `-_.`, and a folder that is a link to somewhere else.
    public func url(for path: String) throws -> URL {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard (1...Self.maxDepth).contains(parts.count),
              parts.allSatisfy({ part in
                  !part.isEmpty && !part.hasPrefix(".") && part.utf8.count <= 128
                      && !part.contains(":") && !part.contains("#") && YapParityText.id(String(part.prefix(96))) != nil
                      && YapParityText.id(String(part.suffix(96))) != nil && !part.contains("..")
              })
        else { throw Failure.invalidPath }
        let file = parts.reduce(root) { $0.appendingPathComponent(String($1)) }
        let home = root.resolvingSymlinksInPath().path
        let folder = file.deletingLastPathComponent().resolvingSymlinksInPath().path
        guard folder == home || folder.hasPrefix(home + "/") else { throw Failure.invalidPath }
        return file
    }

    /// Writes the whole file or none of it, readable only once the iPhone has been unlocked.
    public func write(_ data: Data, to path: String) throws {
        let file = try url(for: path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        #if os(iOS)
        try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: file, options: .atomic)
        #endif
    }

    /// Nil when there is no such file. An error when there is and it cannot be read.
    public func read(_ path: String) throws -> Data? {
        let file = try url(for: path)
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        return try Data(contentsOf: file)
    }

    public func remove(_ path: String) throws {
        let file = try url(for: path)
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        try FileManager.default.removeItem(at: file)
    }
}
