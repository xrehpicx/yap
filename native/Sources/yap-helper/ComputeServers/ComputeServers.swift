import Foundation

/// The Linux servers this Mac is paired with, and the one thing it asks of them: to write the title and
/// the brief of a meeting with a larger model than fits here. Dictation never waits for a network, and
/// what Ambient hears is never sent.
///
/// `shared` knows of no server until the app opens it, so nothing that merely links this file (a
/// test, a command) ever reaches one.
final class ComputeServers: ObservableObject, @unchecked Sendable {
    static let shared = ComputeServers()

    /// Main thread.
    @Published private(set) var servers: [ComputeServer] = []
    @Published private(set) var statuses: [String: Result<ComputeServerStatus, ComputeServerFailure>] = [:]

    private struct File: Codable {
        var version = 1
        var servers: [ComputeServer]
    }

    private let client: ComputeServerClient
    private let lock = NSLock()
    private var kept: [ComputeServer] = []
    private var folder: URL?
    /// Privacy Lock, asked anew each time. Closed until the app says how to ask.
    private var gate: @Sendable () -> Bool = { false }

    init(client: ComputeServerClient = ComputeServerClient()) {
        self.client = client
    }

    /// The two switches as they are saved. One that is missing is off. One that is there and is not
    /// `true` or `false` (`1` is neither) is an error.
    private struct SavedLock: Decodable {
        let isVaultOn: Bool
        let allowsServers: Bool

        private enum CodingKeys: String, CodingKey { case ambientEncryptWithSecureEnclave, computeServersWhileLocked }

        init(from decoder: Decoder) throws {
            let saved = try decoder.container(keyedBy: CodingKeys.self)
            func isOn(_ key: CodingKeys) throws -> Bool { try saved.contains(key) && saved.decode(Bool.self, forKey: key) }
            isVaultOn = try isOn(.ambientEncryptWithSecureEnclave)
            allowsServers = try isOn(.computeServersWhileLocked)
        }
    }

    /// Whether anything may be sent now: Privacy Lock is off, or "Allow Linux servers while locked" is
    /// on in the settings as they are saved. It is on as well when only the saved Vault switch says so.
    /// Settings that are there and cannot be read, a link among them, are locked and allow nothing.
    static func maySend(isLocked: Bool, config url: URL = Paths.config) -> Bool {
        do {
            guard let data = try PhoneSyncFiles.readPrivate(url, maxBytes: 8 * 1024 * 1024) else { return !isLocked }
            guard StrictJSON.hasOneReading(data) else { return false }
            let saved = try JSONDecoder().decode(SavedLock.self, from: data)
            return saved.allowsServers || !(isLocked || saved.isVaultOn)
        } catch {
            return false
        }
    }

    /// - Parameter maySend: whether Privacy Lock lets anything out at this moment. Any thread.
    func open(folder: URL, maySend: @escaping @Sendable () -> Bool) {
        var found: [ComputeServer] = []
        do {
            if let data = try PhoneSyncFiles.readPrivate(folder.appendingPathComponent("compute-servers.json"), maxBytes: 256 * 1024) {
                found = try JSONDecoder().decode(File.self, from: data).servers
            }
        } catch {
            // None is used, and the file is left as it is until another is paired.
            Log.info("compute servers: the list could not be read")
        }
        lock.withLock {
            self.folder = folder
            gate = maySend
            kept = found
        }
        publish()
    }

    /// One is paired and switched on. Says nothing about whether it answers, or may be asked now.
    var hasServer: Bool { lock.withLock { kept.contains(where: \.isEnabled) } }

    /// The first server's answer, or nil: this Mac's own model is asked then. The log hears how long
    /// it took and never what it was about.
    func complete(messages: [[String: String]], maxTokens: Int, temperature: Double, timeout: TimeInterval) async -> String? {
        let (servers, maySend) = lock.withLock { (kept.filter(\.isEnabled), gate) }
        for server in servers {
            guard maySend(), !Task.isCancelled else { return nil }
            let started = Date()
            do {
                let text = try await client.chat(
                    messages, maxTokens: maxTokens, temperature: temperature, on: server, timeout: timeout, maySend: maySend)
                Log.info("compute servers: answered in \(Int(Date().timeIntervalSince(started) * 1000))ms")
                return text
            } catch {
                Log.info("compute servers: no answer (\((error as? ComputeServerFailure).map { "\($0)" } ?? "stopped"))")
            }
        }
        return nil
    }

    // MARK: Settings

    func pair(
        _ address: ComputeServerAddress, code: String, confirm: @escaping @Sendable (String) async -> Bool
    ) async throws {
        guard let folder = lock.withLock({ folder }),
              let lasting = try? PhoneSyncIdentity(url: folder.appendingPathComponent("compute-client-identity")).key()
        else { throw ComputeServerFailure.notSaved }
        let server = try await client.pair(
            address, code: code, lasting: lasting, deviceId: PhoneSyncNetwork.macID, deviceName: PhoneSyncNetwork.macName, confirm: confirm)
        guard change({ $0 = $0.filter { $0.id != server.id } + [server] }) else {
            await client.unpair(server)
            throw ComputeServerFailure.notSaved
        }
        Log.info("compute servers: paired with one")
        await check()
    }

    func remove(_ id: String) {
        guard let server = lock.withLock({ kept.first { $0.id == id } }), change({ $0.removeAll { $0.id == id } }) else { return }
        Log.info("compute servers: unpaired one")
        Task { await client.unpair(server) }
    }

    func setEnabled(_ isEnabled: Bool, _ id: String) {
        _ = change { servers in
            for index in servers.indices where servers[index].id == id { servers[index].isEnabled = isEnabled }
        }
    }

    /// Asks each what it runs. Nothing of the user's is in that, so it is asked under Privacy Lock too.
    func check() async {
        for server in lock.withLock({ kept }) {
            let result: Result<ComputeServerStatus, ComputeServerFailure>
            do {
                result = .success(try await client.status(of: server))
            } catch {
                result = .failure(error as? ComputeServerFailure ?? .unreachable)
            }
            await MainActor.run { statuses[server.id] = result }
        }
    }

    /// Counts once it is on disk, and not before.
    private func change(_ edit: (inout [ComputeServer]) -> Void) -> Bool {
        let isSaved = lock.withLock { () -> Bool in
            guard let folder else { return false }
            var next = kept
            edit(&next)
            guard let data = try? JSONEncoder().encode(File(servers: next)),
                  PhoneSyncFiles.writePrivate(data, to: folder.appendingPathComponent("compute-servers.json")) else { return false }
            kept = next
            return true
        }
        publish()
        return isSaved
    }

    private func publish() {
        let now = lock.withLock { kept }
        if Thread.isMainThread { servers = now } else { DispatchQueue.main.async { self.servers = self.lock.withLock { self.kept } } }
    }
}
