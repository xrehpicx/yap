import Foundation

// The few seconds after the shutter. "Saved to Ambient · Undo · Lock" is up, and until it is
// gone nothing about the photo leaves this iPhone: not to the Mac, not to Photos. So Undo and
// Lock act before there is anything to take back.
//
// Only the user ends that, with Yap in front of them. Time does not pass for a pill while Yap is
// off the screen, and what is held is written down (`YapSharedStore.saveCaptureHold`): iOS ending
// Yap in the background with blocks half placed lets nothing go either.
//
// What is not known counts as held. Until the record has been read nothing goes, a record that
// cannot be made out holds every photo that has not been sent, and while it cannot be written
// nothing goes either (`YapSharedStore.keepCaptureHold`).

/// The moments that go nowhere for now, and why each does not.
public struct YapCaptureHold: Codable, Equatable, Sendable {
    /// Why a moment is held until the user says so, with no pill and no page to close for it.
    public enum Reason: String, Codable, Equatable, Sendable {
        /// Yap was ended while its page was open or its blocks were being placed.
        case interrupted
        /// It was to be locked, and could not be.
        case lockFailed
        /// What was held could not be made out, so everything that was not sent is.
        case recordLost
    }

    /// How this and what is on disk of it stand to each other. Not a part of what is on disk.
    public enum Record: Equatable, Sendable {
        /// What was held as Yap was last ended has not been read.
        case unread
        /// This could not be written down.
        case unsaved
        case saved
    }

    private enum Pill: Codable, Equatable, Sendable {
        /// Up, and gone by then at the latest.
        case until(Date)
        /// Up as Yap left the screen, with this much of its time left.
        case stopped(TimeInterval)
        /// Its photo is open at full size, for as long as that takes.
        case open
    }

    /// How long past its pill a moment is held at most. A pill that is never heard of again must
    /// not keep a photo from the Mac for good.
    public static let slack: TimeInterval = 2

    private var pills: [UUID: Pill] = [:]
    /// Blocks are being placed on it.
    private var editing: Set<UUID> = []
    private var kept: [UUID: Reason] = [:]
    /// Yap is off the screen. Nothing is let go of until it is back.
    public private(set) var isAway = false
    public fileprivate(set) var record: Record = .saved

    private enum CodingKeys: String, CodingKey {
        case pills, editing, kept, isAway
    }

    public init() {}

    /// Before the record has been read: everything is held.
    public static var unread: YapCaptureHold {
        var hold = YapCaptureHold()
        hold.record = .unread
        return hold
    }

    /// Nothing goes, whichever photo it is: what is held is not known, or not written down.
    public var isBlocked: Bool { record != .saved }

    public var ids: Set<UUID> { Set(pills.keys).union(editing).union(kept.keys) }
    public var isEmpty: Bool { ids.isEmpty }

    public func isHeld(_ id: UUID, now: Date = Date()) -> Bool {
        if isBlocked || editing.contains(id) || kept[id] != nil { return true }
        switch pills[id] {
        case .until(let end): return now < end
        case .stopped, .open: return true
        case nil: return false
        }
    }

    public func isEditing(_ id: UUID) -> Bool { editing.contains(id) }

    /// Why `id` waits for the user's word. `nil` when it does not.
    public func reason(_ id: UUID) -> Reason? { kept[id] }

    // MARK: Holding

    /// The pill for `id` goes up at `now`, for `duration`.
    public mutating func hold(_ id: UUID, for duration: TimeInterval, now: Date = Date()) {
        let time = max(0, duration) + Self.slack
        pills[id] = isAway ? .stopped(time) : .until(now.addingTimeInterval(time))
    }

    /// The photo was opened from its pill. Held until its page is closed, however long that is.
    public mutating func holdOpen(_ id: UUID) {
        pills[id] = .open
    }

    /// Blocks are being placed on it, wherever it was opened from. A copy that is on its way to
    /// Photos has the photo without them: it is called off with the hold and not after it.
    ///
    /// Returns the ticket that was called off, whose save is to be stopped.
    @discardableResult
    public mutating func beginEditing(
        _ id: UUID, callingOff saves: inout YapMomentPhotoSaves
    ) -> YapMomentPhotoSaves.Ticket? {
        beginEditing(id)
        return saves.supersede(id)
    }

    internal mutating func beginEditing(_ id: UUID) {
        editing.insert(id)
    }

    /// Held until the user says what is to become of it (`letGo`).
    public mutating func keep(_ id: UUID, because reason: Reason) {
        kept[id] = reason
    }

    // MARK: Letting Go

    /// The pill is gone, or the page that was opened from it. Whether the moment may go now: only
    /// then is there something to send off.
    ///
    /// Not while Yap is off the screen. Its time then runs out once Yap is back.
    @discardableResult
    public mutating func release(_ id: UUID) -> Bool {
        guard pills[id] != nil else { return false }
        guard !isAway else {
            pills[id] = .stopped(Self.slack)
            return false
        }
        pills[id] = nil
        return !isHeld(id)
    }

    /// The blocks are on, or were given up. Whether the moment may go now.
    @discardableResult
    public mutating func endEditing(_ id: UUID) -> Bool {
        guard editing.remove(id) != nil else { return false }
        if isAway, pills[id] == nil { pills[id] = .stopped(Self.slack) }
        return !isHeld(id)
    }

    /// The user has seen to a moment that was interrupted: it is covered now.
    public mutating func settle(_ id: UUID) {
        if kept[id] == .interrupted || kept[id] == .recordLost { kept[id] = nil }
    }

    /// The user says it may go. Whether it may, and did not before.
    @discardableResult
    public mutating func letGo(_ id: UUID) -> Bool {
        guard kept.removeValue(forKey: id) != nil else { return false }
        return !isHeld(id)
    }

    /// The user says so of all that is held because the record was lost. Which those were.
    public mutating func letGoOfLost() -> [UUID] {
        let lost = kept.filter { $0.value == .recordLost }.map(\.key)
        lost.forEach { kept[$0] = nil }
        return lost.sorted { $0.uuidString < $1.uuidString }
    }

    /// Undone, deleted or locked: there is nothing to hold any more, and nothing to send.
    public mutating func drop(_ id: UUID) {
        pills[id] = nil
        editing.remove(id)
        kept[id] = nil
    }

    // MARK: Off the Screen

    /// Yap leaves the screen, and every pill stops where it is.
    public mutating func leave(now: Date = Date()) {
        isAway = true
        for case (let id, .until(let end)) in pills {
            pills[id] = .stopped(max(Self.slack, end.timeIntervalSince(now)))
        }
    }

    /// Yap is back in front of the user, and the pills go on with the time they had left: how
    /// long that is for each.
    public mutating func comeBack(now: Date = Date()) -> [UUID: TimeInterval] {
        isAway = false
        var left: [UUID: TimeInterval] = [:]
        for case (let id, .stopped(let time)) in pills {
            pills[id] = .until(now.addingTimeInterval(time))
            left[id] = time
        }
        return left
    }

    /// What was written down, in a process that has only just started, of the moments that are
    /// still here and could still go somewhere. A pill has a little time left once Yap is in
    /// front of the user. A photo that was open or being covered waits for the user's word:
    /// nobody has said it was done.
    public func afterRelaunch(existing: Set<UUID>) -> YapCaptureHold {
        var hold = YapCaptureHold()
        hold.isAway = true
        for id in ids where existing.contains(id) {
            if let reason = kept[id] {
                hold.kept[id] = reason
            } else if editing.contains(id) || pills[id] == .open {
                hold.kept[id] = .interrupted
            } else if case .stopped(let time)? = pills[id] {
                hold.pills[id] = .stopped(max(Self.slack, time))
            } else {
                hold.pills[id] = .stopped(YapCaptureUndo.savedDuration)
            }
        }
        return hold
    }

    /// Nothing goes before Yap is in front of the user.
    fileprivate mutating func stayAway() { isAway = true }

    /// Takes in what was held before, now that it has been read. Of a moment that is held here
    /// already, this knows better.
    fileprivate mutating func adopt(_ earlier: YapCaptureHold) {
        if isEmpty, !earlier.isEmpty { isAway = isAway || earlier.isAway }
        for id in earlier.ids.subtracting(ids) {
            pills[id] = earlier.pills[id]
            kept[id] = earlier.kept[id]
            if earlier.editing.contains(id) { editing.insert(id) }
        }
    }

    /// A part of the record is lost, and with it which photos it was about: it may be any.
    fileprivate mutating func keepAll(_ pending: Set<UUID>) {
        for id in pending where kept[id] == nil {
            pills[id] = nil
            kept[id] = .recordLost
        }
    }

    // MARK: Sending

    /// The photos that may be sent now: not held, and with nothing of an earlier version still
    /// to be taken back from the Mac. The Mac deletes every version of a photo it is asked to
    /// drop, so one sent before that has been answered would be deleted with the old one.
    public func sendable(
        _ pending: [YapVisualMoment], waitingRemovals: Set<UUID>, now: Date = Date()
    ) -> [YapVisualMoment] {
        pending.filter {
            !isHeld($0.id, now: now) && !waitingRemovals.contains($0.id) && $0.protection?.unfinished == nil
        }
    }
}

public extension YapSharedStore {
    private static var captureHoldFilename: String { "yap.shared.captureHold.v1.json" }

    /// What could not be written to that file, until it can be.
    private static var spareCaptureHoldKey: String { "yap.shared.captureHold.unsaved.v1" }

    /// Brings `hold` and what is on disk together: reads what was held before, when that has not
    /// been done, and writes down what is held now. Called with every change, and again for as long
    /// as `hold.isBlocked`.
    ///
    /// Whatever fails in it leaves `hold` blocked, and with that every photo here. What could not
    /// be written is left in the defaults, where the next launch finds it should Yap be ended first.
    ///
    /// - Parameter isUnlocked: the iPhone's files can be read, so one that cannot be is broken.
    func keepCaptureHold(_ hold: inout YapCaptureHold, isUnlocked: Bool = false) {
        if hold.record == .unread {
            do {
                let earlier = try loadCaptureHold(isUnlocked: isUnlocked)
                if let earlier { hold.adopt(earlier) }
                if earlier == nil, hold.isEmpty {
                    hold.record = .saved
                    return
                }
            } catch {
                // Not written over what may still be readable later.
                if !hold.isEmpty { keepSpareCaptureHold(hold, joiningEarlier: true) }
                return
            }
        }
        do {
            try saveCaptureHold(hold)
            setSpareData(nil, forKey: Self.spareCaptureHoldKey)
            hold.record = .saved
        } catch {
            keepSpareCaptureHold(hold, joiningEarlier: false)
            hold.record = .unsaved
        }
    }

    /// Ids and times, and nothing of what is in a photo.
    internal func saveCaptureHold(_ hold: YapCaptureHold) throws {
        try writeFile(JSONEncoder().encode(hold), named: Self.captureHoldFilename)
    }

    private func keepSpareCaptureHold(_ hold: YapCaptureHold, joiningEarlier: Bool) {
        var spare = hold
        if joiningEarlier, let data = spareData(forKey: Self.spareCaptureHoldKey) {
            // One that cannot be made out stays as it is: it holds more than this would.
            guard let earlier = try? JSONDecoder().decode(YapCaptureHold.self, from: data) else { return }
            spare.adopt(earlier)
        }
        guard let data = try? JSONEncoder().encode(spare) else { return }
        setSpareData(data, forKey: Self.spareCaptureHoldKey)
    }

    /// What was held as Yap was last ended (`YapCaptureHold.afterRelaunch`). `nil` when nothing was.
    ///
    /// A record that is there and cannot be made out holds every photo that has not been sent.
    /// Throws when it cannot be told, as before the iPhone was first unlocked.
    internal func loadCaptureHold(isUnlocked: Bool = false) throws -> YapCaptureHold? {
        var file: Data?
        var isLost = false
        do {
            file = try readFile(named: Self.captureHoldFilename)
        } catch {
            guard isUnlocked else { throw error }
            isLost = true
        }
        let parts = [spareData(forKey: Self.spareCaptureHoldKey), file].compactMap { $0 }
        guard isLost || !parts.isEmpty else { return nil }
        // One the Mac has already, as it is, has nothing to wait for.
        let pending = Set(pendingVisualMoments().map(\.id))
        // Without the photos either, there is no telling which to hold.
        if isLost, pending.isEmpty { throw YapDrawerStorageError.unreadable }
        var hold = YapCaptureHold()
        hold.stayAway()
        for part in parts {
            if let saved = try? JSONDecoder().decode(YapCaptureHold.self, from: part) {
                hold.adopt(saved.afterRelaunch(existing: pending))
            } else {
                isLost = true
            }
        }
        if isLost { hold.keepAll(pending) }
        return hold
    }
}

// MARK: - Copies to Photos

/// Which copy to Photos is which moment's, from the shutter until it is made.
///
/// A copy carries the bytes the photo had as it set out, and iOS may take its time with it. So a
/// ticket is good for one version of the photo: the moment it is covered, locked or deleted, the
/// ticket is called off at the gate (`YapPhotoSaveGate`), which is what makes the request, and no
/// bytes from before can reach Photos any more.
public struct YapMomentPhotoSaves {
    public typealias Ticket = YapPhotoSaveGate.Ticket

    private let gate: YapPhotoSaveGate
    private var tickets: [UUID: Ticket] = [:]

    public init(gate: YapPhotoSaveGate) {
        self.gate = gate
    }

    public func ticket(for id: UUID) -> Ticket? { tickets[id] }

    /// The photos a copy is still to be made of.
    public var ids: [UUID] { Array(tickets.keys) }

    public mutating func take(_ ticket: Ticket, for id: UUID) {
        tickets[id] = ticket
    }

    /// The photo is not what it was. Its ticket is called off, and the version that comes gets
    /// one of its own, unless nothing may be copied any more.
    ///
    /// Returns the ticket that was called off: what was running under it is to be stopped.
    @discardableResult
    public mutating func supersede(_ id: UUID) -> Ticket? {
        guard let old = tickets[id] else { return nil }
        // One step at the gate: a copy that was made, or that Privacy Lock called off, in the
        // meantime does not come back under another ticket.
        tickets[id] = gate.renew(old)
        return old
    }

    /// Writes `hold` down (`YapSharedStore.keepCaptureHold`), and the gate goes by what came of it
    /// from the same moment on.
    ///
    /// When it could not be written, every copy that is under way is called off, whichever photo it
    /// is of: the gate knows none of their tickets any more. Each photo has another, which is good
    /// for nothing before the hold is on disk. That is one step with the write: a save that finds
    /// out by itself, and is over, cannot take the photo's ticket with it. Returns the ones that
    /// were called off, whose saves are to be stopped.
    public mutating func keep(
        _ hold: inout YapCaptureHold, in store: YapSharedStore, isUnlocked: Bool = false
    ) -> [Ticket] {
        // Tried again in vain, there is nothing under way to call off.
        let running = hold.record == .unsaved ? [] : Array(tickets.values)
        let renewed = gate.settleHold(renewing: running) {
            store.keepCaptureHold(&hold, isUnlocked: isUnlocked)
            return !hold.isBlocked
        }
        guard let renewed, !running.isEmpty else { return [] }
        tickets = tickets.compactMapValues { renewed[$0] }
        return running
    }

    /// No copy of `id` is made. Returns the ticket it had.
    @discardableResult
    public mutating func callOff(_ id: UUID) -> Ticket? {
        guard let old = tickets.removeValue(forKey: id) else { return nil }
        gate.callOff(old)
        return old
    }

    /// The copy was made, or could not be.
    public mutating func ended(_ ticket: Ticket) {
        tickets = tickets.filter { $0.value != ticket }
    }

    public mutating func removeAll() {
        tickets.values.forEach(gate.callOff)
        tickets.removeAll()
    }
}

/// A copy that is in the Photos library and was not to be: the photo was covered, locked or deleted
/// while the library was saving it, and Yap could not take it out again. It may add to the library
/// and nothing else, so that is the user's to do, who has to be told.
public struct YapPhotosLeftover: Codable, Equatable, Identifiable, Sendable {
    public var id = UUID()
    /// The photo it is a copy of.
    public var momentID: UUID
    /// The library's name for the copy, when it gave one.
    public var assetID: String?
    /// The user has been told.
    public var isSeen = false
    /// Written down before Photos was asked, by this run of Yap (`YapSharedStore.run`): Photos may
    /// be saving the copy, and whether it is to stay is not known yet.
    var savedIn: UUID?
    /// Yap was ended before that was known. Whether there is a copy, and whether it was to be there,
    /// is for the user to see.
    public internal(set) var isUnsure: Bool?

    public init(momentID: UUID, assetID: String?) {
        self.momentID = momentID
        self.assetID = assetID
    }

    public var title: String { Self.title(for: [self]) }
    public var message: String { Self.message(for: [self]) }

    /// What is said of all of these at once.
    public static func title(for leftovers: [YapPhotosLeftover]) -> String {
        leftovers.allSatisfy { $0.isUnsure == true } ? "A Copy May Be in Photos" : "A Copy Is in Photos"
    }

    public static func message(for leftovers: [YapPhotosLeftover]) -> String {
        leftovers.allSatisfy { $0.isUnsure == true } ? unsureMessage : message
    }

    static let unsureMessage = "Yap was closed while Photos was saving this photo, so a copy may be in your library. If you don't want it there, delete it in the Photos app."
    static let message = "Photos had already started saving this photo when it was covered, locked or deleted, or when Yap stopped copying. Yap can't delete from your library, so delete the copy in the Photos app."
}

/// What is to be on disk of one copy to Photos: `leftover`, or nothing any more.
public struct YapPhotosCopyRecord: Equatable, Sendable {
    public let id: UUID
    public var leftover: YapPhotosLeftover?

    public init(id: UUID, leftover: YapPhotosLeftover?) {
        self.id = id
        self.leftover = leftover
    }
}

/// How one copy to Photos ended.
public struct YapPhotosCopyEnd: Sendable {
    /// Why it is not in Photos, or was not to be. `nil`: it is there, and stays.
    public var why: String?
    /// It is there all the same.
    public var leftover: YapPhotosLeftover?
    /// Photos was not asked, as it could not be written down that it would be. The copy is due still,
    /// under the ticket it has.
    public var isDue = false
    /// What could not be written down of this. To be tried again (`YapSharedStore.keepPhotosCopy`).
    /// What is on disk until then says that a copy may be there.
    public var unsaved: YapPhotosCopyRecord?

    public init(why: String? = nil) {
        self.why = why
    }

    /// It could not be written down that Photos is about to be asked.
    public static let notRecorded = "copy_not_recorded"
}

public extension YapSharedStore {
    private static var photosLeftoversFilename: String { "yap.shared.photosLeftovers.v1.json" }

    /// The copies the user is to be told of. One an earlier run of Yap was in the middle of is among
    /// them: nobody has seen how that ended. One this run is in the middle of is not.
    func photosLeftovers() -> [YapPhotosLeftover] {
        guard let data = try? readFile(named: Self.photosLeftoversFilename),
              let all = try? JSONDecoder().decode([YapPhotosLeftover].self, from: data) else { return [] }
        return all.filter { $0.savedIn != run }.map { leftover in
            guard leftover.savedIn != nil else { return leftover }
            var leftover = leftover
            leftover.savedIn = nil
            leftover.isUnsure = true
            return leftover
        }
    }

    /// Writes `record` down in the place of what there was of that copy. Returns whether that is on
    /// disk: when not, what there was still is.
    func keepPhotosCopy(_ record: YapPhotosCopyRecord) -> Bool {
        do {
            try updateFile(named: Self.photosLeftoversFilename) { data in
                // One that cannot be made out is begun anew: what is to be said now is worth more.
                let stored = data.flatMap { try? JSONDecoder().decode([YapPhotosLeftover].self, from: $0) } ?? []
                var all = stored
                if let index = all.firstIndex(where: { $0.id == record.id }) {
                    if let leftover = record.leftover { all[index] = leftover } else { all.remove(at: index) }
                } else if let leftover = record.leftover {
                    all.append(leftover)
                }
                return all == stored ? nil : try JSONEncoder().encode(all)
            }
            return true
        } catch {
            return false
        }
    }

    /// Has Photos make the copy of `momentID` that `ticket` is for.
    ///
    /// That a copy may come to be in Photos is on disk before Photos is asked, or it is not asked. It
    /// is taken off the disk again once the copy is known to stay, or not to be there. So whatever
    /// happens in between, Yap being ended or nothing more fitting on the disk, the next run of Yap
    /// finds it there and tells the user (`photosLeftovers`).
    ///
    /// - Parameters:
    ///   - save: hands the library its change (`performChanges`), and calls what it is given inside
    ///     that change, with what makes the request and returns the library's name for the copy. The
    ///     gate is asked there, in one step with the request (`performIfAuthorized`).
    ///   - takeOut: deletes the copy with that name again. Returns whether it is gone.
    func savePhotosCopy(
        of momentID: UUID, under ticket: YapPhotoSaveGate.Ticket, at gate: YapPhotoSaveGate,
        save: (@escaping @Sendable (() -> String?) -> Void) async throws -> Void,
        takeOut: (String?) async -> Bool
    ) async -> YapPhotosCopyEnd {
        if let refusal = gate.refusal(for: ticket) { return YapPhotosCopyEnd(why: refusal.rawValue) }
        var leftover = YapPhotosLeftover(momentID: momentID, assetID: nil)
        leftover.savedIn = run
        guard keepPhotosCopy(YapPhotosCopyRecord(id: leftover.id, leftover: leftover)) else {
            var end = YapPhotosCopyEnd(why: YapPhotosCopyEnd.notRecorded)
            end.isDue = true
            return end
        }
        /// There is no copy that was not to be there, and so nothing to be said of it.
        func over(_ why: String?) -> YapPhotosCopyEnd {
            var end = YapPhotosCopyEnd(why: why)
            let nothing = YapPhotosCopyRecord(id: leftover.id, leftover: nil)
            if !keepPhotosCopy(nothing) { end.unsaved = nothing }
            return end
        }
        let asked = AskedOfPhotos()
        do {
            try await save { request in
                // With a refusal no request was made: the change the library runs is an empty one.
                asked.refusal = gate.performIfAuthorized(ticket) { asked.assetID = request() }
            }
        } catch {
            return over(YapDiagnosticLog.code(for: error))
        }
        if let refusal = asked.refusal { return over(refusal.rawValue) }
        // The library has it. Whether it still should.
        guard let regret = gate.requestEnded(ticket) else { return over(nil) }
        // Yap can be ended in the middle of this. What is on disk says still that it may be there.
        if await takeOut(asked.assetID) { return over(regret.rawValue) }
        leftover.savedIn = nil
        leftover.assetID = asked.assetID
        let record = YapPhotosCopyRecord(id: leftover.id, leftover: leftover)
        var end = YapPhotosCopyEnd(why: regret.rawValue)
        end.leftover = leftover
        if !keepPhotosCopy(record) { end.unsaved = record }
        return end
    }
}

/// What came of the library's change block, which runs on a queue of its own.
private final class AskedOfPhotos: @unchecked Sendable {
    private let lock = NSLock()
    private var why: YapPhotosSavePolicy.Refusal?
    private var name: String?

    /// Why no request was made.
    var refusal: YapPhotosSavePolicy.Refusal? {
        get { lock.withLock { why } }
        set { lock.withLock { why = newValue } }
    }

    /// What the library calls the photo it was asked to add.
    var assetID: String? {
        get { lock.withLock { name } }
        set { lock.withLock { name = newValue } }
    }
}

// MARK: - The Shutter

/// One shutter for both: a tap is a photo, a hold is a clip, and a finger that slides up while
/// it holds leaves the clip running by itself until the next tap.
///
/// The on-screen shutter, the volume buttons and the Camera Control all go through it, so they
/// cannot come to mean different things.
public struct YapShutterPress: Equatable, Sendable {
    /// A press longer than this is a hold.
    public static let holdDelay: TimeInterval = 0.32
    /// How far up the finger goes to lock the clip, in points.
    public static let lockDistance: Double = 56

    public enum Action: Equatable, Sendable {
        case takePhoto
        case startClip
        case lockClip
        case stopClip
    }

    private enum Phase: Equatable, Sendable {
        case idle
        case pressed(since: TimeInterval)
        /// The clip runs for as long as the shutter is held.
        case holding
        /// It runs by itself.
        case locked
        /// The press that ends a locked clip.
        case ending
    }

    private var phase: Phase = .idle

    public init() {}

    public var isPressed: Bool {
        switch phase {
        case .pressed, .holding, .ending: return true
        case .idle, .locked: return false
        }
    }

    public var isRecording: Bool { phase == .holding || isLocked }
    public var isLocked: Bool { phase == .locked || phase == .ending }

    public mutating func began(at time: TimeInterval) {
        switch phase {
        case .idle: phase = .pressed(since: time)
        case .locked: phase = .ending
        case .pressed, .holding, .ending: break
        }
    }

    /// Time has passed with the shutter down: at `holdDelay` it becomes a clip.
    public mutating func held(at time: TimeInterval) -> Action? {
        guard case .pressed(let since) = phase, time - since >= Self.holdDelay - 0.001 else { return nil }
        phase = .holding
        return .startClip
    }

    /// The finger is `up` points above where it came down.
    public mutating func moved(up: Double) -> Action? {
        guard phase == .holding, up >= Self.lockDistance else { return nil }
        phase = .locked
        return .lockClip
    }

    public mutating func ended() -> Action? {
        switch phase {
        case .pressed:
            phase = .idle
            return .takePhoto
        case .holding, .ending:
            phase = .idle
            return .stopClip
        case .idle, .locked:
            // The finger that locked the clip has let go.
            return nil
        }
    }

    /// The press was taken away: a sheet came up, or iOS called it off. No photo is taken, and
    /// a clip that was being held ends and is kept.
    public mutating func cancelled() -> Action? {
        switch phase {
        case .pressed:
            phase = .idle
            return nil
        case .holding:
            phase = .idle
            return .stopClip
        case .ending:
            phase = .locked
            return nil
        case .idle, .locked:
            return nil
        }
    }

    /// The clip runs hands-free from the start: VoiceOver's "Record Clip".
    public mutating func startLocked() -> Action? {
        guard phase == .idle else { return nil }
        phase = .locked
        return .startClip
    }

    /// The clip has ended by itself: it reached its longest, or iOS took the camera.
    public mutating func clipEnded() {
        if isRecording { phase = .idle }
    }
}

/// Whether the next clip has sound, said on the shutter before it begins.
///
/// Silent unless the user has switched it on, and always while Yap is listening: the
/// microphone and its audio session are the recording's.
public struct YapClipSound: Equatable, Sendable {
    public var track: YapClipAudio.Track
    /// The switch on the ring does something.
    public var canToggle: Bool
    /// What is said when there is no choice.
    public var label: String?

    public init(wantsSound: Bool, isMeetingActive: Bool, isMicrophoneInUse: Bool, isMicrophoneDenied: Bool) {
        canToggle = false
        if isMeetingActive {
            track = .pictureOnly(.recorderHasMicrophone)
            label = Self.meetingLabel
        } else if isMicrophoneInUse {
            track = .pictureOnly(.recorderHasMicrophone)
            label = "Silent · Yap is listening"
        } else if wantsSound, isMicrophoneDenied {
            track = .pictureOnly(.microphoneDenied)
            label = "Silent · microphone access is off"
        } else {
            track = wantsSound ? .sound : .pictureOnly(.chosen)
            canToggle = true
            label = nil
        }
    }

    public static let meetingLabel = "Silent · meeting keeps recording"

    /// The locked camera's, which has no microphone.
    public static func lockedCamera(isMeetingActive: Bool) -> YapClipSound {
        var sound = YapClipSound(wantsSound: false, isMeetingActive: isMeetingActive, isMicrophoneInUse: false, isMicrophoneDenied: false)
        sound.canToggle = false
        if !isMeetingActive { sound.label = "Clips are silent on a locked iPhone" }
        return sound
    }

    public var hasSound: Bool { track == .sound }
    public var title: String { hasSound ? "Sound" : "Silent" }
    public var symbolName: String { hasSound ? "mic.fill" : "mic.slash.fill" }
}

// MARK: - Surfaces

/// The camera's two surfaces. Snap keeps a photo or a clip; Scan reads what is in front of
/// it and keeps nothing.
public enum YapCameraSurface: String, CaseIterable, Identifiable, Sendable {
    case capture
    case scan

    public var id: String { rawValue }

    public var title: String {
        self == .capture ? "Snap" : "Scan"
    }

    public var symbolName: String {
        self == .capture ? "camera" : "text.viewfinder"
    }

    /// The surface a swipe over the deck leads to: left goes on, right goes back.
    public func after(swipe translation: Double) -> YapCameraSurface {
        guard abs(translation) >= 40 else { return self }
        return translation < 0 ? .scan : .capture
    }

    /// `yap://camera/scan` and `yap://camera?surface=scan`. `nil` for a link that is not the
    /// camera's.
    public init?(link url: URL) {
        guard url.scheme?.lowercased() == "yap", url.host?.lowercased() == "camera" else { return nil }
        let named = url.pathComponents.first { $0 != "/" }
            ?? URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "surface" }?.value
        self = named.flatMap { YapCameraSurface(rawValue: $0.lowercased()) } ?? .capture
    }
}
