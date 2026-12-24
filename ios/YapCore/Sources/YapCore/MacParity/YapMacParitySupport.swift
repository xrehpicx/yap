import Foundation

// What the Mac parity clients share: when anything may leave this iPhone, how one request
// reaches a Mac, what a refusal means, and where what comes back is kept.
//
// Nothing in this folder logs. A prompt, a transcript, a command or an answer is handed to
// the caller and nowhere else; `YapMacParityFailure.logValue` is the only thing here meant
// for the diagnostic log, and it never holds a word anyone said.

// MARK: - Privacy

/// Privacy Lock as it is right now, and whether the user has said the Mac may be sent
/// things all the same.
///
/// This is stricter than Paired Mac Compute for a dictation, which the user may allow while
/// Privacy Lock is on (`YapComputeLockGate`): what goes out here is what was saved, not what
/// is being said.
public struct YapMacParityPrivacy: Equatable, Sendable {
    public var isLocked: Bool
    public var allowsOffloadWhileLocked: Bool

    public static let unlocked = YapMacParityPrivacy(isLocked: false)
    public static let redactedText = YapLiveActivityLine.privacyLockText

    public init(isLocked: Bool, allowsOffloadWhileLocked: Bool = false) {
        self.isLocked = isLocked
        self.allowsOffloadWhileLocked = allowsOffloadWhileLocked
    }

    /// Nothing may be sent to a Mac.
    public var blocksOffload: Bool {
        isLocked && !allowsOffloadWhileLocked
    }

    /// `text`, or what stands in for it. Allowing offload does not show anything.
    public func shown(_ text: String) -> String {
        isLocked ? Self.redactedText : text
    }
}

/// Reads Privacy Lock at the moment of asking. It can come on while a request is running, so
/// it is looked at again before anything else is sent, not taken once at the start.
public typealias YapMacParityPrivacyCheck = @Sendable () -> YapMacParityPrivacy

// MARK: - Failures

/// Why a Mac did not do something.
public enum YapMacParityFailure: Error, Equatable, Sendable {
    /// No Mac is paired, or Yap is set to This iPhone Only.
    case noMac
    case privacyLocked
    /// Nothing recent is known about the Mac: it has to be checked first.
    case notChecked
    case offline
    /// "Let paired iPhones use this Mac" is off there.
    case disabled
    /// The Mac's Yap is from before this existed.
    case updateMac
    /// The two do not sync until this one of them is updated. Nothing was sent, or the Mac refused it.
    case updateRequired(YapPeerUpdateRequirement.Side)
    /// The Mac knows the feature and cannot do it now: its model is not installed, or it is off.
    case featureMissing
    case busy
    /// The request went out and no answer came back in time.
    case timeout
    /// Something that must not happen twice was handed to the connection, and what became of
    /// it is not known. It may have been done, so it is not sent again.
    case ambiguousDelivery
    case unauthorized
    case vaultLocked
    /// Privacy Mute is on, on the Mac.
    case macMuted
    case screenLocked
    case paused
    /// What the Mac asked to have confirmed was not confirmed in time.
    case confirmationExpired
    /// The Mac will not take this request, however often it is asked.
    case invalidRequest
    case badResponse
    case server(Int)
    case cancelled

    public var logValue: String {
        switch self {
        case .noMac: return "no_mac"
        case .privacyLocked: return "privacy_lock"
        case .notChecked: return "not_checked"
        case .offline: return "offline"
        case .disabled: return "disabled"
        case .updateMac: return "unsupported"
        case .updateRequired: return "update_required"
        case .featureMissing: return "unavailable"
        case .busy: return "busy"
        case .timeout: return "timeout"
        case .ambiguousDelivery: return "unknown_outcome"
        case .unauthorized: return "unauthorized"
        case .vaultLocked: return "vault_locked"
        case .macMuted: return "mac_muted"
        case .screenLocked: return "screen_locked"
        case .paused: return "paused"
        case .confirmationExpired: return "confirmation_expired"
        case .invalidRequest: return "invalid_request"
        case .badResponse: return "bad_response"
        case .server(let status): return "http_\(status)"
        case .cancelled: return "cancelled"
        }
    }

    init(_ failure: YapComputeFailure) {
        switch failure {
        case .disabled: self = .disabled
        case .busy: self = .busy
        case .unavailable: self = .featureMissing
        case .timeout: self = .timeout
        case .unreachable: self = .offline
        case .unauthorized: self = .unauthorized
        case .unsupported: self = .updateMac
        // Only a dictation stream ends for this.
        case .badResponse, .tooLong: self = .badResponse
        case .privacyLocked: self = .privacyLocked
        case .server(let status):
            self = [400, 413, 415, 422].contains(status) ? .invalidRequest : .server(status)
        }
    }

    init(sending error: Error) {
        if let failure = error as? YapMacParityFailure {
            self = failure
        } else if let mismatch = error as? YapMacVersionCheck.Mismatch {
            self = .updateRequired(mismatch.requirement.side)
        } else if error as? YapPeerSyncError == YapPhoneSyncE2EETransport.noLongerSealed {
            self = .updateMac
        } else {
            self.init(YapMacComputeAPI.failure(for: error))
        }
    }

    /// What a status other than `2xx` means. The Mac's own reason, where it gives one that
    /// is known here, says more than the status does.
    static func of(_ response: YapHTTPResponse) -> YapMacParityFailure? {
        guard let byStatus = YapMacComputeAPI.failure(for: response) else { return nil }
        return reason(in: response.body).flatMap(named) ?? YapMacParityFailure(byStatus)
    }

    /// `screen_locked`, `screenLocked` and `screen-locked` are one reason.
    static func named(_ code: String) -> YapMacParityFailure? {
        switch YapMacParityText.code(code) {
        case "screenlocked": return .screenLocked
        case "vaultlocked": return .vaultLocked
        case "privacylocked": return .macMuted
        case "paused": return .paused
        case "busy": return .busy
        case "disabled", "off": return .disabled
        case "unavailable", "notinstalled", "notsetup": return .featureMissing
        case "timeout": return .timeout
        case "confirmationinvalid", "confirmationexpired": return .confirmationExpired
        default: return nil
        }
    }

    static func reason(in body: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return nil }
        return object["code"] as? String
    }
}

// MARK: - Asking a Mac

/// The Macs that may be asked, in order, and what was last found out about each.
///
/// Made from a `YapComputeRoute`, so This iPhone Only, "Use for Compute" and the order of
/// the Macs hold here as they do for a dictation.
public struct YapMacParityFleet: Equatable, Sendable {
    public var macs: [YapPairedMac]
    public var statuses: [UUID: YapMacParityStatus]

    public init(route: YapComputeRoute, statuses: [YapMacParityStatus]) {
        // A server that only computes has none of this.
        macs = route.macs.filter { $0.kind == .mac }
        self.statuses = Dictionary(statuses.map { ($0.macID, $0) }, uniquingKeysWith: { a, b in
            a.checkedAt >= b.checkedAt ? a : b
        })
    }

    public static let none = YapMacParityFleet(route: YapComputeRoute(macs: []), statuses: [])

    public func unavailability(
        of mac: YapPairedMac, for feature: YapMacParityFeature, now: Date
    ) -> YapMacParityFailure? {
        guard !mac.token.isEmpty else { return .unauthorized }
        guard let status = statuses[mac.id] else { return .notChecked }
        return status.unavailability(for: feature, now: now)
    }

    public func readyMacs(for feature: YapMacParityFeature, now: Date) -> [YapPairedMac] {
        macs.filter { unavailability(of: $0, for: feature, now: now) == nil }
    }

    /// Why no Mac can do this. `nil` when one can. What a Mac that answered said is worth
    /// more than that another is out of reach.
    public func unavailability(for feature: YapMacParityFeature, now: Date) -> YapMacParityFailure? {
        let reasons = macs.map { unavailability(of: $0, for: feature, now: now) }
        guard !reasons.contains(nil) else { return nil }
        let known = reasons.compactMap { $0 }
        return known.first { $0 != .offline && $0 != .notChecked } ?? known.first ?? .noMac
    }
}

/// One request to one Mac, over the transport Yap Sync uses. One with something of the user's in it
/// goes only to a Mac that has said that it runs a Yap that can sync with this one
/// (`YapMacVersionCheck`), and none of them ever goes in the clear, however old the pairing is.
public struct YapMacParityAPI: Sendable {
    /// For finding a Mac, which has no token in it and so nothing to be sealed with.
    private let transport: YapSyncTransport
    /// For everything that says who this is.
    private let sealed: YapSyncTransport
    private let connectTimeout: TimeInterval
    private let versions: YapMacVersionCheck

    /// - Parameter versions: `.standard` in the app. No default: whoever makes one has to say.
    public init(
        transport: YapSyncTransport,
        versions: YapMacVersionCheck,
        connectTimeout: TimeInterval = YapComputeTiming.connectTimeout
    ) {
        self.transport = transport
        // Anything else is a test's, which stands in for the Mac itself.
        sealed = (transport as? YapPhoneSyncE2EETransport)?.requiringEncryption ?? transport
        self.versions = versions
        self.connectTimeout = connectTimeout
    }

    /// What `mac` can do, from `GET /v1/compute/capabilities`.
    public func status(
        of mac: YapPairedMac,
        timeout: TimeInterval = YapComputeTiming.probeTimeout,
        now: @Sendable () -> Date = { Date() }
    ) async -> YapMacParityStatus {
        let request = YapMacComputeAPI.capabilitiesRequest(token: mac.token)
        let answer = await exchange(request, with: mac, preferring: nil, timeout: timeout, mayGo: nil)
        var status = YapMacParityStatus(macID: mac.id, macName: mac.macName, isReachable: false, checkedAt: now())
        // It is there, and cannot do any of this sealed: a Yap from before that.
        if case .failure(.updateMac) = answer { (status.isReachable, status.refusal) = (true, .updateMac) }
        guard case .success(let (response, endpoint)) = answer else { return status }
        status.isReachable = true
        status.endpoint = endpoint
        if let failure = YapMacParityFailure.of(response) {
            status.refusal = failure
            return status
        }
        guard let compute = try? JSONDecoder().decode(YapMacComputeCapabilities.self, from: response.body) else {
            status.refusal = .badResponse
            return status
        }
        status.refusal = compute.enabled ? nil : .disabled
        status.capabilities = YapMacParityCapabilities.read(from: response.body)
        return status
    }

    /// The first address of `mac` where Yap answers. Asked with a plain `GET /v1/ping`, which
    /// carries nothing and does nothing, so here every failure of it may move on to the next one.
    /// The Mac there has then said which Yap it runs, and may be sent something (`postOnce`).
    func reach(
        _ mac: YapPairedMac, preferring preferred: YapSyncEndpoint?
    ) async -> Result<YapSyncEndpoint, YapMacParityFailure> {
        guard !mac.token.isEmpty else { return .failure(.unauthorized) }
        let ping = YapHTTPRequest(method: "GET", path: "/v1/ping")
        let transport = transport, sealed = sealed, versions = versions
        let candidates = Self.candidates(of: mac, preferring: preferred)
        let probe = YapComputeTiming.probeTimeout
        do {
            let found = try await YapProximity.walk(
                candidates, timeout: 2 * probe * Double(candidates.count), connectTimeout: connectTimeout,
                isUnreachable: { !Self.settlesReach($0) }
            ) { endpoint, left, connect in
                let time = min(left, probe)
                let answer = await YapComputeOffloader.within(time) { () -> YapHTTPResponse? in
                    try? await transport.send(ping, to: endpoint, timeout: time, connectTimeout: min(time, connect))
                }
                guard let response = answer ?? nil, YapMacParityFailure.of(response) == nil,
                      let found = try? JSONDecoder().decode(YapSyncPing.self, from: response.body), found.isYap
                else { throw YapPeerSyncError.notYap }
                let checked = await YapComputeOffloader.within(probe) { () -> Result<Void, Error> in
                    do {
                        try await versions.verify(
                            endpoint, token: mac.token, over: sealed, timeout: probe, connectTimeout: probe)
                        return .success(())
                    } catch {
                        return .failure(error)
                    }
                }
                guard let checked else { throw YapPeerSyncError.unreachable("No answer in time.") }
                try checked.get()
            }
            return .success(found.endpoint)
        } catch {
            if Task.isCancelled { return .failure(.cancelled) }
            return .failure(Self.settlesReach(error) ? YapMacParityFailure(sending: error) : .offline)
        }
    }

    /// What another address of the same Mac would not change.
    private static func settlesReach(_ error: Error) -> Bool {
        error is CancellationError || error is YapMacVersionCheck.Mismatch || error as? YapPeerSyncError == .unauthorized
    }

    /// Sends something that must not happen twice: to one address, one time.
    ///
    /// The transport says `.unreachable` both when no connection came up and when one broke
    /// after it took the request, so no failure from it is read as "not sent". Find the
    /// address with `reach` first: one it did not find is not sent anything. Whatever goes wrong
    /// from here on is `.ambiguousDelivery`, except what is known to be from before anything was
    /// sent (`.invalidRequest`, `.cancelled`, `.offline` and `.privacyLocked`) and what the Mac turned
    /// away for its version.
    ///
    /// - Parameter privacy: asked right before it goes, in the task that sends it: the lock may have
    ///   come on while that was waiting to run.
    func postOnce<Body: Encodable, Answer: Decodable>(
        _ path: String,
        body: Body,
        to mac: YapPairedMac,
        at endpoint: YapSyncEndpoint,
        privacy: @escaping YapMacParityPrivacyCheck,
        timeout: TimeInterval,
        maxResponseBytes: Int,
        as type: Answer.Type
    ) async -> Result<Answer, YapMacParityFailure> {
        guard let request = Self.request(path, body: body, token: mac.token) else { return .failure(.invalidRequest) }
        if Task.isCancelled { return .failure(.cancelled) }
        guard versions.isVerified(endpoint, token: mac.token) else { return .failure(.offline) }
        let sealed = sealed, versions = versions
        let connectTimeout = YapProximity.connectTimeout(connectTimeout, to: endpoint, timeout: timeout)
        let answer = await YapComputeOffloader.within(timeout) { () -> Result<YapHTTPResponse, YapMacParityFailure> in
            if privacy().blocksOffload { return .failure(.privacyLocked) }
            do {
                return .success(try await versions.deliver(
                    request, to: endpoint, token: mac.token, over: sealed,
                    timeout: timeout, connectTimeout: connectTimeout))
            } catch let mismatch as YapMacVersionCheck.Mismatch {
                return .failure(YapMacParityFailure(sending: mismatch))
            } catch YapPeerSyncError.invalidEndpoint {
                return .failure(.offline)
            } catch {
                return .failure(.ambiguousDelivery)
            }
        }
        return (answer ?? .failure(.ambiguousDelivery)).flatMap {
            Self.answer(in: $0, maxResponseBytes: maxResponseBytes, as: type)
        }
    }

    /// For work that may be done twice at no cost but the Mac's time.
    private func post<Body: Encodable, Answer: Decodable>(
        _ path: String,
        body: Body,
        to mac: YapPairedMac,
        preferring endpoint: YapSyncEndpoint?,
        privacy: @escaping YapMacParityPrivacyCheck,
        timeout: TimeInterval,
        maxResponseBytes: Int,
        as type: Answer.Type
    ) async -> Result<Answer, YapMacParityFailure> {
        guard let request = Self.request(path, body: body, token: mac.token) else { return .failure(.invalidRequest) }
        let mayGo: @Sendable () throws -> Void = {
            if privacy().blocksOffload { throw YapMacParityFailure.privacyLocked }
        }
        return await exchange(request, with: mac, preferring: endpoint, timeout: timeout, mayGo: mayGo).flatMap {
            Self.answer(in: $0.0, maxResponseBytes: maxResponseBytes, as: type)
        }
    }

    private static func request<Body: Encodable>(_ path: String, body: Body, token: String) -> YapHTTPRequest? {
        (try? YapRemoteMacAPI.encodedBody(body)).map {
            YapHTTPRequest(
                method: "POST",
                path: path,
                headers: ["Authorization": "Bearer \(token)", "Content-Type": "application/json"],
                body: $0
            )
        }
    }

    private static func answer<Answer: Decodable>(
        in response: YapHTTPResponse, maxResponseBytes: Int, as type: Answer.Type
    ) -> Result<Answer, YapMacParityFailure> {
        if let failure = YapMacParityFailure.of(response) { return .failure(failure) }
        guard response.body.count <= maxResponseBytes,
              let answer = try? JSONDecoder().decode(type, from: response.body) else { return .failure(.badResponse) }
        return .success(answer)
    }

    /// The addresses of `mac`, the one it was last found at first.
    private static func candidates(of mac: YapPairedMac, preferring preferred: YapSyncEndpoint?) -> [YapSyncEndpoint] {
        var seen = Set<YapSyncEndpoint>()
        return ([preferred].compactMap { $0 } + mac.endpointCandidates()).filter { seen.insert($0).inserted }
    }

    /// Asks the Macs that are ready for `feature`, in order, until one gives an answer that
    /// `accept` takes. All of them share `timeout`.
    func firstAnswer<Body: Encodable, Answer: Decodable, Value>(
        _ path: String,
        feature: YapMacParityFeature,
        fleet: YapMacParityFleet,
        privacy: @escaping YapMacParityPrivacyCheck,
        timeout: TimeInterval,
        maxResponseBytes: Int,
        now: Date,
        as type: Answer.Type,
        body: (YapMacParityStatus?) -> Body,
        accept: (Answer, YapPairedMac) -> Value?
    ) async -> Result<Value, YapMacParityFailure> {
        if privacy().blocksOffload { return .failure(.privacyLocked) }
        if let reason = fleet.unavailability(for: feature, now: now) { return .failure(reason) }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(timeout))
        var last = YapMacParityFailure.offline
        for mac in fleet.readyMacs(for: feature, now: now) {
            if Task.isCancelled { return .failure(.cancelled) }
            if privacy().blocksOffload { return .failure(.privacyLocked) }
            let left = clock.now.duration(to: deadline) / .seconds(1)
            guard left > 0 else { return .failure(.timeout) }
            let status = fleet.statuses[mac.id]
            let answer = await post(
                path, body: body(status), to: mac, preferring: status?.endpoint,
                privacy: privacy, timeout: left, maxResponseBytes: maxResponseBytes, as: type
            )
            switch answer {
            case .success(let answer):
                // It came on while the Mac was working: what came back is not wanted.
                if privacy().blocksOffload { return .failure(.privacyLocked) }
                if let value = accept(answer, mac) { return .success(value) }
                last = .badResponse
            case .failure(.cancelled):
                return .failure(.cancelled)
            case .failure(.privacyLocked):
                return .failure(.privacyLocked)
            case .failure(let failure):
                last = failure
            }
        }
        return .failure(last)
    }

    /// Sends `request` to the addresses of `mac` in turn until one is not out of reach. A
    /// connection that breaks after it took the request counts as out of reach too, so the
    /// Mac may see `request` twice: what must not happen twice goes through `postOnce`.
    /// Returns when `timeout` has passed whether or not the transport kept to it.
    ///
    /// - Parameter mayGo: asked before each address is sent anything. `nil` for a request with
    ///   nothing of the user's in it, which goes to any Mac.
    private func exchange(
        _ request: YapHTTPRequest,
        with mac: YapPairedMac,
        preferring preferred: YapSyncEndpoint?,
        timeout: TimeInterval,
        mayGo: (@Sendable () throws -> Void)?
    ) async -> Result<(YapHTTPResponse, YapSyncEndpoint), YapMacParityFailure> {
        guard !mac.token.isEmpty else { return .failure(.unauthorized) }
        let candidates = Self.candidates(of: mac, preferring: preferred)
        let sealed = sealed, versions = versions
        let connectTimeout = connectTimeout
        typealias Exchanged = Result<(YapHTTPResponse, YapSyncEndpoint), YapMacParityFailure>
        let answer = await YapComputeOffloader.within(timeout) { () -> Exchanged in
            do {
                return .success(try await YapProximity.walk(
                    candidates, timeout: timeout, connectTimeout: connectTimeout,
                    isUnreachable: { !($0 is CancellationError) && YapMacParityFailure(sending: $0) == .offline }
                ) { endpoint, left, connect in
                    guard let mayGo else {
                        return try await sealed.send(
                            versions.identified(request), to: endpoint, timeout: left, connectTimeout: connect)
                    }
                    return try await versions.send(
                        request, to: endpoint, token: mac.token, over: sealed, timeout: left,
                        connectTimeout: connect, mayGo: mayGo)
                })
            } catch YapProximity.WalkFailure.outOfTime {
                return .failure(.timeout)
            } catch YapProximity.WalkFailure.unreachable {
                return .failure(.offline)
            } catch {
                if error is CancellationError { return .failure(.cancelled) }
                return .failure(YapMacParityFailure(sending: error))
            }
        }
        if Task.isCancelled { return .failure(.cancelled) }
        return answer ?? .failure(.timeout)
    }
}

// MARK: - Text

enum YapMacParityText {
    /// Letters only, lowercase: a reason however it was spelled.
    static func code(_ value: String) -> String {
        String(value.prefix(64).lowercased().filter { $0.isLetter })
    }

    /// One line, no runs of spaces, at most `limit` characters.
    static func line(_ value: String, limit: Int) -> String {
        String(value.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(limit))
            .trimmingCharacters(in: .whitespaces)
    }

    /// `values` as single lines: no blanks, no repeats, the first `limit`.
    static func lines(_ values: [String], limit: Int, length: Int) -> [String] {
        var seen = Set<String>()
        return Array(values.map { line($0, limit: length) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
            .prefix(limit))
    }

    /// Lowercase words without accents, apostrophes or punctuation: `I’ll` is `ill`.
    static func words(_ value: String) -> [String] {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .filter { !"'\u{2018}\u{2019}\u{02BC}\u{FF07}`\u{B4}".contains($0) }
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
    }
}

/// An element that could not be read costs itself, not the list it is in.
struct YapLossy<Value: Decodable>: Decodable {
    let value: Value?
    init(from decoder: Decoder) throws {
        value = try? Value(from: decoder)
    }
}

// MARK: - Private Files

/// Paths inside Yap's private App Group container. They are kept relative, because the
/// container moves with every install, and nothing kept or received may lead out of it.
public enum YapPrivateRelativePath {
    /// `path` when it is a plain relative path, `nil` otherwise.
    public static func validated(_ path: String) -> String? {
        guard !path.isEmpty, path.utf8.count <= 240, !path.hasPrefix("/"), !path.hasPrefix("~") else { return nil }
        let refused = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "\\:%"))
        guard path.unicodeScalars.allSatisfy({ !refused.contains($0) }) else { return nil }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
        return path
    }

    /// Where `path` is inside `container`. `nil` for a path that is refused, and for one that
    /// goes through a symbolic link, which could lead anywhere.
    public static func resolve(_ path: String, in container: URL) -> URL? {
        guard let path = validated(path) else { return nil }
        var url = container
        for part in path.split(separator: "/") {
            url.appendPathComponent(String(part), isDirectory: false)
            if YapPrivateFiles.kind(of: url) == .other { return nil }
        }
        return url
    }
}

/// A folder or a file of the private container is not what Yap made there.
enum YapPrivateFileError: Error, Equatable {
    case refused
}

/// Looks at what is in the container without following symbolic links. The container itself
/// is where the system says it is, and is taken as given.
enum YapPrivateFiles {
    enum Kind: Equatable {
        case missing, file, directory
        /// A symbolic link, anything else that is neither, or something that cannot be looked at.
        case other
    }

    static func kind(of url: URL) -> Kind {
        var info = stat()
        // Without a slash at the end, which would follow a link.
        guard lstat(url.path, &info) == 0 else { return errno == ENOENT ? .missing : .other }
        return kind(info)
    }

    private static func kind(_ info: stat) -> Kind {
        switch info.st_mode & S_IFMT {
        case S_IFREG: return .file
        case S_IFDIR: return .directory
        default: return .other
        }
    }

    /// Makes `directory` when it is not there. Throws when something else is in its place.
    static func makeDirectory(_ directory: URL) throws {
        if kind(of: directory) == .missing {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        guard kind(of: directory) == .directory else { throw YapPrivateFileError.refused }
    }

    /// Deletes the plain files called `names` in `directory`, and nothing else by that name.
    /// The folder is held open meanwhile, so putting a link in its place changes nothing.
    static func remove(_ names: [String], from directory: URL) {
        let folder = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard folder >= 0 else { return }
        defer { close(folder) }
        for name in names where !name.isEmpty && !name.contains("/") {
            var info = stat()
            guard fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0, kind(info) == .file else { continue }
            unlinkat(folder, name, 0)
        }
    }
}

/// A JSON file that more than one process may change: Yap, and an extension that saves into
/// the same container. Every change is read, made and written under one lock. When the file
/// or its folder is a symbolic link, nothing is read or written.
struct YapLockedJSONFile<Value: Codable>: Sendable {
    static var protection: Data.WritingOptions { [.atomic, .completeFileProtectionUntilFirstUserAuthentication] }

    let url: URL

    private var directory: URL { url.deletingLastPathComponent() }

    func read() -> Value? {
        guard YapPrivateFiles.kind(of: directory) == .directory, YapPrivateFiles.kind(of: url) == .file else { return nil }
        return (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(Value.self, from: $0) }
    }

    /// Throws, with the file as it was, when it is there and cannot be read (before the
    /// iPhone is first unlocked) or the change cannot be written.
    func update<Answer>(orElse initial: Value, _ change: (inout Value) throws -> Answer) throws -> Answer {
        try locked {
            var value = initial
            switch YapPrivateFiles.kind(of: url) {
            case .missing:
                break
            case .file:
                let data = try Data(contentsOf: url)
                value = (try? JSONDecoder().decode(Value.self, from: data)) ?? initial
            case .directory, .other:
                throw YapPrivateFileError.refused
            }
            let answer = try change(&value)
            try JSONEncoder().encode(value).write(to: url, options: Self.protection)
            return answer
        }
    }

    func locked<Answer>(_ body: () throws -> Answer) throws -> Answer {
        var directory = directory
        try YapPrivateFiles.makeDirectory(directory)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? directory.setResourceValues(values)
        let file = open(url.path + ".lock", O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw CocoaError(.fileLocking) }
        defer { close(file) }
        while flock(file, LOCK_EX) != 0 {
            guard errno == EINTR else { throw CocoaError(.fileLocking) }
        }
        defer { flock(file, LOCK_UN) }
        return try body()
    }
}

/// Something a Mac made that is kept in the private container.
public protocol YapPrivateMediaEntry: Codable, Equatable, Identifiable, Sendable where ID == UUID {
    var relativePath: String { get }
    var byteCount: Int { get }
    var lastUsedAt: Date { get set }
}

public extension YapPrivateMediaEntry {
    /// Always. What a Mac made for Yap is never written to Apple Photos, so there is no
    /// stored flag that could say otherwise.
    var savedToPhotos: Bool { false }
}

/// What is kept, within a number of files and a number of bytes.
public struct YapPrivateMediaIndex<Entry: YapPrivateMediaEntry>: Codable, Equatable, Sendable {
    public private(set) var entries: [Entry]

    public init(entries: [Entry] = []) {
        var seen = Set<UUID>()
        self.entries = entries.filter {
            YapPrivateRelativePath.validated($0.relativePath) != nil
                && (0...(1 << 40)).contains($0.byteCount)
                && seen.insert($0.id).inserted
        }
    }

    private enum CodingKeys: String, CodingKey {
        case entries
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(entries: try c.decode([YapLossy<Entry>].self, forKey: .entries).compactMap(\.value))
    }

    public var totalBytes: Int {
        entries.reduce(0) { $0 + $1.byteCount }
    }

    /// Adds `entry`, and takes out what has gone unused longest until everything fits.
    /// `entry` itself stays. Returns what was taken out, whose files are to be removed.
    public mutating func insert(_ entry: Entry, maxEntries: Int, maxBytes: Int) -> [Entry] {
        var removed = entries.filter { $0.id == entry.id && $0.relativePath != entry.relativePath }
        entries.removeAll { $0.id == entry.id }
        entries.append(entry)
        while entries.count > max(1, maxEntries) || totalBytes > maxBytes {
            guard let oldest = entries.filter({ $0.id != entry.id }).min(by: { $0.lastUsedAt < $1.lastUsedAt }) else { break }
            entries.removeAll { $0.id == oldest.id }
            removed.append(oldest)
        }
        return removed
    }

    mutating func touch(_ id: UUID, at date: Date) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[index].lastUsedAt = date
    }

    mutating func remove(_ id: UUID) -> Entry? {
        entries.firstIndex { $0.id == id }.map { entries.remove(at: $0) }
    }
}

/// The files behind a `YapPrivateMediaIndex`: one folder of the container, never Photos.
public struct YapPrivateMediaStore<Entry: YapPrivateMediaEntry>: Sendable {
    public enum StoreError: Error, Equatable, Sendable {
        case refusedPath
        case tooLarge
    }

    public let containerURL: URL
    public let directoryName: String
    public let maxEntries: Int
    public let maxBytes: Int

    private static var indexName: String { "index.json" }

    init(containerURL: URL, directoryName: String, maxEntries: Int, maxBytes: Int) {
        self.containerURL = containerURL
        self.directoryName = directoryName
        self.maxEntries = maxEntries
        self.maxBytes = maxBytes
    }

    private var directory: URL {
        containerURL.appendingPathComponent(directoryName, isDirectory: true)
    }

    private var file: YapLockedJSONFile<YapPrivateMediaIndex<Entry>> {
        YapLockedJSONFile(url: directory.appendingPathComponent(Self.indexName, isDirectory: false))
    }

    public func index() -> YapPrivateMediaIndex<Entry> {
        file.read() ?? YapPrivateMediaIndex()
    }

    /// The file of `entry`, when it is in this store's folder and there. `nil` under Privacy
    /// Lock, like every other stored photo and recording.
    public func url(for entry: Entry, privacy: YapMacParityPrivacy) -> URL? {
        guard !privacy.isLocked, let url = location(of: entry), FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    private func location(of entry: Entry) -> URL? {
        let parts = entry.relativePath.split(separator: "/")
        guard parts.count == 2, parts[0] == directoryName, !parts[1].hasPrefix(Self.indexName) else { return nil }
        return YapPrivateRelativePath.resolve(entry.relativePath, in: containerURL)
    }

    /// Writes the file, then the record of it: a record never points at a file that is not
    /// there. When the record cannot be written the file is taken away again.
    func add(_ entry: Entry, data: Data) throws {
        guard data.count <= maxBytes, data.count == entry.byteCount else { throw StoreError.tooLarge }
        guard let url = location(of: entry) else { throw StoreError.refusedPath }
        let known = Set(index().entries.map(\.id))
        do {
            let removed = try file.update(orElse: YapPrivateMediaIndex()) { index -> [Entry] in
                guard location(of: entry) != nil else { throw StoreError.refusedPath }
                try data.write(to: url, options: YapLockedJSONFile<Entry>.protection)
                return index.insert(entry, maxEntries: maxEntries, maxBytes: maxBytes)
            }
            for old in removed { deleteFile(of: old) }
            removeStrays()
        } catch {
            if !known.contains(entry.id) { deleteFile(of: entry) }
            throw error
        }
    }

    func touch(_ id: UUID, at date: Date) {
        try? file.update(orElse: YapPrivateMediaIndex()) { $0.touch(id, at: date) }
    }

    public func remove(_ id: UUID) {
        let removed = try? file.update(orElse: YapPrivateMediaIndex()) { $0.remove(id) }
        if let removed = removed ?? nil { deleteFile(of: removed) }
    }

    public func removeAll() {
        try? file.update(orElse: YapPrivateMediaIndex()) { $0 = YapPrivateMediaIndex() }
        removeStrays()
    }

    private func deleteFile(of entry: Entry) {
        if let url = location(of: entry) { YapPrivateFiles.remove([url.lastPathComponent], from: directory) }
    }

    /// Files no record names, left by a run that ended half way. They would count against no
    /// budget and never go. A link among them is left alone, and so is a folder that is one.
    func removeStrays() {
        try? file.locked {
            guard let index = file.read() else { return }
            let kept = Set(index.entries.map { ($0.relativePath as NSString).lastPathComponent })
            let strays = try FileManager.default.contentsOfDirectory(atPath: directory.path)
                .filter { !$0.hasPrefix(Self.indexName) && !$0.hasPrefix(".") && !kept.contains($0) }
            YapPrivateFiles.remove(strays, from: directory)
        }
    }
}
