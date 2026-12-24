import Combine
import Foundation

/// One Mac meeting being listened to: gets its pieces a little ahead of the playhead, and says how
/// that is going. `YapMeetingPlayback` plays them, and asks here for each.
///
/// While it plays, the Mac is asked every `checkInterval` whether the meeting is still what it was:
/// a lock that comes on there stops it here, also when every piece has been kept.
@MainActor
public final class YapMacMeetingStream: ObservableObject {
    public enum Status: Equatable, Sendable {
        case idle
        /// Asking the Mac for it, with nothing to show yet.
        case opening
        case streaming
        /// Every piece is on this iPhone.
        case saved
        /// The Mac has the words and no sound for this iPhone.
        case textOnly
        case offline
        case macLocked
        case updateRequired(YapPeerUpdateRequirement.Side)
        case gone
        case unreadable

        /// Trying again may help.
        public var canRetry: Bool { self == .offline || self == .unreadable }

        /// What the player says about it. `nil` for nothing.
        public func line(mac: String, isPlaying: Bool, isWaiting: Bool, hasRecording: Bool) -> String? {
            switch self {
            case .idle: return nil
            case .opening: return "Connecting to \(mac)…"
            case .streaming:
                // Nothing of its sound is asked for before Play.
                guard isPlaying else { return "Plays from \(mac)" }
                return isWaiting ? "Loading from \(mac)…" : "Streaming from \(mac)"
            case .saved: return "Saved on this iPhone"
            case .textOnly: return "Transcript only. The recording stays on \(mac)."
            case .offline where isPlaying && isWaiting: return "\(mac) is offline. Waiting for this part."
            case .offline: return hasRecording ? "\(mac) is offline. Saved parts still play." : "\(mac) is offline"
            case .macLocked: return "Locked on \(mac)"
            case .updateRequired(.mac): return "Update Yap on \(mac) to listen here"
            case .updateRequired(.iPhone): return "Update Yap on this iPhone to listen here"
            case .gone: return "No longer on \(mac)"
            case .unreadable: return "\(mac) couldn't read this recording"
            }
        }
    }

    /// How many pieces after the playhead's are got ready.
    static let ahead = 3
    static let checkInterval: TimeInterval = 10
    static let retryDelays: [TimeInterval] = [2, 4, 8, 15]

    /// Who said what and how long it is. `nil` until the Mac or the cache has said, and from the
    /// moment either lock comes on.
    @Published public private(set) var recording: YapMacMeetingRecording?
    @Published public private(set) var status: Status = .idle

    private let api: YapMacMeetingAPI
    private let cache: YapMacMeetingCache
    private let mac: @MainActor () -> YapPairedMac?
    private let isPrivacyLocked: @Sendable () -> Bool
    private var meeting: String?
    private var opening: Task<Void, Never>?
    private var fetching: Task<Void, Never>?
    private var fetchingPiece: Int?
    /// The first piece that is wanted, while something is.
    private var wantedFrom: Int?
    private var checkedAt = Date.distantPast
    private var failures = 0
    private var badPieces: [Int: Int] = [:]
    /// How often the Mac said that the sound has changed since a piece last came.
    private var changes = 0

    /// - Parameter mac: the Primary Sync Mac with its token, which is the one these meetings are from.
    public init(
        api: YapMacMeetingAPI, cache: YapMacMeetingCache, isPrivacyLocked: @escaping @Sendable () -> Bool,
        mac: @escaping @MainActor () -> YapPairedMac?
    ) {
        self.api = api
        self.cache = cache
        self.isPrivacyLocked = isPrivacyLocked
        self.mac = mac
    }

    public var macName: String { mac()?.macName ?? "Your Mac" }

    // MARK: Opening

    /// Shows what is here of `meeting` at once, and asks the Mac for how it is now. No sound is asked
    /// for yet.
    public func open(_ meeting: String) {
        guard !isPrivacyLocked() else { return close() }
        if self.meeting != meeting {
            close()
            self.meeting = meeting
            recording = cache.recording(meeting)
        }
        check()
    }

    /// The page is going away, or Privacy Lock came on: nothing more is asked for, and nothing is held.
    public func close() {
        opening?.cancel()
        opening = nil
        stopFetching()
        meeting = nil
        recording = nil
        badPieces = [:]
        failures = 0
        changes = 0
        status = .idle
    }

    public func retry() {
        failures = 0
        changes = 0
        badPieces = [:]
        check()
        fetch()
    }

    /// Asks the Mac how the meeting is now.
    private func check() {
        guard opening == nil, let meeting else { return }
        guard let mac = mac() else {
            status = .offline
            return
        }
        checkedAt = Date()
        if recording == nil { status = .opening }
        let known = recording, ticket = cache.ticket
        opening = Task { [weak self, api] in
            let result: Result<YapMacMeetingRecording?, Error>
            do { result = .success(try await api.recording(meeting, revision: known?.revision, on: mac)) } catch { result = .failure(error) }
            guard let self, !Task.isCancelled, self.meeting == meeting else { return }
            self.opening = nil
            switch result {
            case .success(let new):
                guard !self.isPrivacyLocked() else { return self.close() }
                if let new { self.adopt(new, ticket) }
                self.failures = 0
                self.settle()
                self.fetch()
            case .failure(let error):
                self.fail(error)
            }
        }
    }

    private func adopt(_ new: YapMacMeetingRecording, _ ticket: YapMacMeetingCache.Ticket) {
        // Another sound: nothing of the one before is played, or kept.
        if new.audioRevision != recording?.audioRevision { stopFetching(keepsWanting: true) }
        cache.keep(new, ticket)
        recording = new
    }

    private func settle() {
        guard let recording else { return }
        status = !recording.hasSound ? .textOnly : cache.isWhole(recording) ? .saved : .streaming
    }

    private func fail(_ error: Error) {
        if error is CancellationError { return }
        switch error as? YapMacMeetingFailure ?? .unreadable {
        case .privacyLocked:
            close()
        case .macLocked:
            // Everything of that Mac's meetings goes, not only this one.
            letGo(.macLocked)
            cache.wipe()
        case .gone:
            let meeting = meeting
            letGo(.gone)
            meeting.map(cache.remove)
        case .changed:
            changes += 1
            // It keeps changing, or the Mac does not agree with itself.
            guard changes < 4 else {
                status = .unreadable
                return
            }
            check()
        case .updateRequired(let side):
            letGo(.updateRequired(side))
        case .unauthorized, .unreachable:
            failures += 1
            status = recording.map(cache.isWhole) == true ? .saved : .offline
        case .unreadable:
            failures += 1
            status = .unreadable
        }
    }

    /// Nothing of the meeting is held any more. A player that asks finds it gone, and stops.
    private func letGo(_ status: Status) {
        stopFetching()
        recording = nil
        self.status = status
    }

    // MARK: Pieces

    /// The piece at `index`, when it is here.
    public func piece(_ index: Int) -> URL? {
        guard let recording, let url = cache.piece(index, of: recording) else { return nil }
        cache.touch(url)
        return url
    }

    /// The playhead is at the piece before `index`, or waits for it.
    public func want(from index: Int) {
        guard let recording, recording.hasSound, index < recording.pieceCount else { return }
        guard wantedFrom != index || fetching == nil else { return }
        wantedFrom = index
        // One that is no longer near the playhead makes way.
        if let fetchingPiece, !(index..<(index + Self.ahead)).contains(fetchingPiece) { stopFetching(keepsWanting: true) }
        fetch()
    }

    /// Nobody listens any more. What is on its way may still arrive.
    public func rest() { wantedFrom = nil }

    /// The player is playing: called many times a second.
    public func isPlaying() {
        guard opening == nil, Date().timeIntervalSince(checkedAt) >= Self.checkInterval else { return }
        check()
    }

    /// A piece that came and does not play. Asked for once more, and then no more.
    public func reject(_ index: Int) {
        guard let recording else { return }
        cache.removePiece(index, of: recording)
        badPieces[index, default: 0] += 1
        if badPieces[index, default: 0] > 1 { status = .unreadable }
    }

    private func stopFetching(keepsWanting: Bool = false) {
        fetching?.cancel()
        fetching = nil
        fetchingPiece = nil
        if !keepsWanting { wantedFrom = nil }
    }

    private func nextMissing() -> Int? {
        guard let recording, recording.hasSound, let wantedFrom else { return nil }
        return (wantedFrom..<min(wantedFrom + Self.ahead, recording.pieceCount)).first {
            badPieces[$0, default: 0] < 2 && cache.piece($0, of: recording) == nil
        }
    }

    /// One piece at a time, the one the playhead gets to first before the rest.
    private func fetch() {
        guard fetching == nil, let recording, let mac = mac(), let index = nextMissing() else { return }
        let ticket = cache.ticket
        let delay = failures == 0 ? 0 : Self.retryDelays[min(failures, Self.retryDelays.count) - 1]
        fetchingPiece = index
        fetching = Task { [weak self, api, cache] in
            let result: Result<Bool, Error>
            do {
                if delay > 0 { try await Task.sleep(for: .seconds(delay)) }
                let data = try await api.piece(index, of: recording, on: mac)
                result = .success(await Task.detached { cache.keep(data, piece: index, of: recording, ticket) != nil }.value)
            } catch {
                result = .failure(error)
            }
            guard let self, !Task.isCancelled, self.recording?.audioRevision == recording.audioRevision else { return }
            self.fetching = nil
            self.fetchingPiece = nil
            switch result {
            case .success(true):
                self.failures = 0
                self.changes = 0
                self.settle()
                self.fetch()
            case .success(false):
                // Locked since, wiped since, or there is no room.
                guard !self.isPrivacyLocked() else { return self.close() }
                self.failures += 1
                self.status = .unreadable
            case .failure(let error):
                self.fail(error)
                // The Mac may be back in a moment, for as long as somebody waits for it.
                if self.status == .offline { self.fetch() }
            }
        }
    }
}
