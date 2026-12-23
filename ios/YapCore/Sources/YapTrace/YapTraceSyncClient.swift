import Foundation
import YapCore

/// `POST /v1/trace` to a paired Mac, sealed or not at all: a Mac that cannot open what is sealed
/// gets none of it.
public struct YapTraceSyncClient: Sendable {
    /// What one go came to.
    public enum Outcome: Equatable, Sendable {
        case done(sent: Int, received: Int, isLocked: Bool)
        /// A Mac from before there was a trace. It is not asked again until Yap is started again.
        case notSupported
        case failed(YapPeerSyncError)
        /// Trace is off, in `session`, or the iPhone is locked.
        case nothingToDo
    }

    static let maxRounds = 12
    private let transport: YapSyncTransport
    private let timeout: TimeInterval

    /// The only way in from outside, so that nothing else can ever carry a trace.
    public init(sealing: YapPhoneSyncE2EETransport, timeout: TimeInterval = 8) {
        self.init(standIn: sealing.requiringEncryption, timeout: timeout)
    }

    /// For a Mac that a test stands in for.
    init(standIn transport: YapSyncTransport, timeout: TimeInterval = 8) {
        self.transport = transport
        self.timeout = timeout
    }

    #if canImport(Network)
    public init(timeout: TimeInterval = 8) {
        self.init(sealing: .standard, timeout: timeout)
    }
    #endif

    /// Sends the Mac what it has not had and takes in what is new there, until both have it all.
    ///
    /// - Parameter mac: the paired Mac this is, as this iPhone names it.
    public func exchange(
        store: YapTraceStore, mac: String, endpoint: YapSyncEndpoint, token: String, identity: YapTraceIdentity
    ) async -> Outcome {
        var sent = 0, received = 0, isLocked = false
        for _ in 0..<Self.maxRounds {
            guard !Task.isCancelled, let (body, moreToSend) = store.request(for: mac, identity: identity) else {
                return sent + received > 0 ? .done(sent: sent, received: received, isLocked: isLocked) : .nothingToDo
            }
            do {
                let response = try await send(body, to: endpoint, token: token)
                store.apply(response, to: body, mac: mac)
                sent += body.events.count
                received += response.events.count
                isLocked = response.locked
                // A Mac that says there is more and does not move on is not asked for ever.
                let movedOn = !response.events.isEmpty && response.cursor > body.cursor
                guard moreToSend || (response.more && movedOn) else { break }
            } catch let error as YapPeerSyncError {
                guard case .server(let status, _) = error else { return .failed(error) }
                if status == 404 || status == 405 { return .notSupported }
                // It could not keep the events. They stay unsent, and what else it has to say does not
                // wait for them: that it is locked, and what was forgotten there. It is asked with
                // nothing of the trace in the question, and not at all once Privacy Lock is on: the saved
                // settings are looked at again, the last time right before it goes.
                if status == 503, !body.events.isEmpty, !Task.isCancelled,
                    let cursor = store.request(for: mac, identity: identity)?.body.cursor {
                    let question = YapTraceSyncRequest(
                        deviceId: identity.id, deviceName: identity.name, deviceClass: identity.deviceClass, cursor: cursor)
                    if !store.isPrivacyLocked, let response = try? await send(question, to: endpoint, token: token) {
                        store.apply(response, to: question, mac: mac)
                    }
                }
                return .failed(error)
            } catch {
                return .failed(.badResponse)
            }
        }
        return .done(sent: sent, received: received, isLocked: isLocked)
    }

    private func send(_ body: YapTraceSyncRequest, to endpoint: YapSyncEndpoint, token: String) async throws -> YapTraceSyncResponse {
        let response = try await transport.send(
            YapHTTPRequest(
                method: "POST", path: YapTraceSyncRequest.path, headers: ["Authorization": "Bearer \(token)"],
                body: try JSONEncoder().encode(body)),
            to: endpoint, timeout: timeout)
        try YapPeerSyncClient.check(response)
        guard let answer = try? JSONDecoder().decode(YapTraceSyncResponse.self, from: response.body) else {
            throw YapPeerSyncError.badResponse
        }
        return answer
    }
}
