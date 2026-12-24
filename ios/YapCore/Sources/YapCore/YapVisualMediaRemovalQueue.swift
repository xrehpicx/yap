import Foundation

// MARK: - Photos Still To Be Taken Back From a Mac

/// A photo deleted on this iPhone whose copy on a Mac is still to be taken back.
///
/// Ids only: the moment's, the Mac's, and the ids the Mac may keep the photo under. Never
/// a caption, the text in the photo, or a file name.
public struct YapPendingMediaRemoval: Codable, Equatable, Identifiable, Sendable {
    /// `YapVisualMoment.id` of the photo that was deleted.
    public var momentID: UUID
    /// `YapPairedMac.id` of the Mac the photo went to, or was on its way to.
    public var macID: UUID
    /// The ids still to be asked for (`DELETE /v1/media/<id>`), in the order they are
    /// asked: one leaves only when the Mac has said it is gone.
    public var ids: [UUID]
    /// `YapVisualMomentKind.rawValue`, for the diagnostic log.
    public var kind: String
    public var requestedAt: Date

    public init(momentID: UUID, macID: UUID, ids: [UUID], kind: String, requestedAt: Date) {
        self.momentID = momentID
        self.macID = macID
        self.ids = ids
        self.kind = kind
        self.requestedAt = requestedAt
    }

    /// One per photo and Mac.
    public var id: String {
        "\(momentID.uuidString)@\(macID.uuidString)"
    }
}

/// The photos deleted here that a Mac may still have, kept until that Mac has said each is
/// gone.
///
/// A deletion is written down the moment it happens, whatever Privacy Lock and "Sync Visual
/// Captures to Paired Mac" say right then, and also while the photo is still on its way to
/// the Mac. Whether the Mac may be *asked* is decided afterwards, each time something is
/// about to be sent (`next`): not under Privacy Lock, not with photo sync off, not while
/// the photo's upload is still running (asked before it ends, the Mac would save the photo
/// after having removed it), and only of the Mac that is the Primary Sync Mac now. What may
/// not go waits, on disk, for the lock to come off or the switch to go back on.
///
/// An id leaves the queue for one reason: the Mac answered `2xx` or `404` for it
/// (`settle`). A Mac out of reach, one that refuses (`405`, a token it no longer takes) and
/// a request that never went all leave it where it is.
///
/// Two things end a wait without an answer, because no answer can come: the Mac is no
/// longer paired (`prune`), and the queue is full (`limit`), when the oldest goes.
public struct YapVisualMediaRemovalQueue: Equatable, Sendable {
    /// The most photos kept waiting. Past it the one waiting longest is dropped.
    public static let limit = 500

    public private(set) var entries: [YapPendingMediaRemoval]

    public init(entries: [YapPendingMediaRemoval] = []) {
        // What was read from disk: nothing without an id to ask for, and no more than fit.
        self.entries = Array(entries.filter { !$0.ids.isEmpty }.suffix(Self.limit))
    }

    public var isEmpty: Bool {
        entries.isEmpty
    }

    /// Every id still waiting for `momentID`, on whichever Mac.
    public func ids(forMoment momentID: UUID) -> [UUID] {
        entries.filter { $0.momentID == momentID }.flatMap(\.ids)
    }

    // MARK: Writing a Deletion Down

    /// `moment` was undone or deleted, and `macID` may have it: its ids are kept until
    /// that Mac says they are gone. Unconditional, so nothing here asks about Privacy Lock
    /// or photo sync. Said twice, the ids are kept once.
    public mutating func record(_ moment: YapVisualMoment, macID: UUID, now: Date = Date()) {
        add(YapVisualMediaRemoval.ids(for: moment), momentID: moment.id, macID: macID, kind: moment.kind, now: now)
    }

    /// The same for a photo that is still here, and whose version the Mac may have is not: one that
    /// was locked or covered since.
    public mutating func record(
        ids: [UUID], momentID: UUID, macID: UUID, kind: YapVisualMomentKind, now: Date = Date()
    ) {
        add(ids, momentID: momentID, macID: macID, kind: kind, now: now)
    }

    /// An upload of `sent` to `macID` has ended, however it ended. When the photo was
    /// deleted while it was on its way, the ids of the version that went join the ones
    /// written down at the deletion: the photo may have been changed in between, and the
    /// Mac may have saved it just now.
    ///
    /// Returns whether the photo is one that is waiting to be taken back.
    @discardableResult
    public mutating func uploadEnded(for sent: YapVisualMoment, macID: UUID, now: Date = Date()) -> Bool {
        guard entries.contains(where: { $0.momentID == sent.id && $0.macID == macID }) else { return false }
        add(YapVisualMediaRemoval.ids(for: sent), momentID: sent.id, macID: macID, kind: sent.kind, now: now)
        return true
    }

    private mutating func add(_ ids: [UUID], momentID: UUID, macID: UUID, kind: YapVisualMomentKind, now: Date) {
        if let index = entries.firstIndex(where: { $0.momentID == momentID && $0.macID == macID }) {
            for id in ids where !entries[index].ids.contains(id) {
                entries[index].ids.append(id)
            }
            return
        }
        guard !ids.isEmpty else { return }
        entries.append(YapPendingMediaRemoval(
            momentID: momentID, macID: macID, ids: ids, kind: kind.rawValue, requestedAt: now
        ))
        if entries.count > Self.limit {
            entries.removeFirst(entries.count - Self.limit)
        }
    }

    // MARK: Asking the Mac

    /// The photo to ask the Mac about now, the one waiting longest first. `nil` when
    /// nothing may be asked: Privacy Lock is on, photo sync is off, there is no Primary
    /// Sync Mac, or all that waits is for another Mac or still on its way.
    ///
    /// - Parameter inFlightMomentID: the photo being uploaded right now.
    public func next(
        primaryMacID: UUID?,
        privacyLockEnabled: Bool,
        mediaSyncEnabled: Bool,
        inFlightMomentID: UUID?
    ) -> YapPendingMediaRemoval? {
        guard YapVisualMediaRemoval.isAllowed(
            privacyLockEnabled: privacyLockEnabled, mediaSyncEnabled: mediaSyncEnabled
        ), let primaryMacID else { return nil }
        return entries.first { $0.macID == primaryMacID && $0.momentID != inFlightMomentID }
    }

    /// Whether to go on to the next id after an answer.
    public enum Step: Equatable, Sendable {
        case carryOn
        /// The Mac is out of reach or refuses: asking for the next gets the same.
        case stop
    }

    /// Takes in what the Mac answered for `id` of one waiting photo.
    ///
    /// Gone (`2xx`, `404`): the id leaves, and the photo with its last id. Anything else
    /// keeps it. A photo the Mac refused goes to the back, so one it will never let go of
    /// does not hold up the others.
    @discardableResult
    public mutating func settle(
        _ outcome: YapMediaDeleteOutcome, id: UUID, momentID: UUID, macID: UUID
    ) -> Step {
        guard let index = entries.firstIndex(where: { $0.momentID == momentID && $0.macID == macID }) else {
            return outcome.isGone ? .carryOn : .stop
        }
        switch outcome {
        case .removed, .notFound:
            entries[index].ids.removeAll { $0 == id }
            if entries[index].ids.isEmpty {
                entries.remove(at: index)
            }
            return .carryOn
        case .refused:
            entries.append(entries.remove(at: index))
            return .stop
        case .unreachable:
            return .stop
        }
    }

    /// How long a Mac that refused is left alone before it is asked again, longer each
    /// time in a row: one minute, five, thirty, then an hour. Out of reach is not a
    /// refusal and waits for nothing but the next sync that goes through.
    public static func refusalDelay(after refusals: Int) -> TimeInterval {
        let delays: [TimeInterval] = [60, 300, 1800, 3600]
        return delays[min(max(refusals, 1), delays.count) - 1]
    }

    /// Drops what waits for a Mac that is no longer paired: there is no token to ask it
    /// with, and it cannot answer. Returns how many photos that was.
    @discardableResult
    public mutating func prune(pairedMacIDs: Set<UUID>) -> Int {
        let before = entries.count
        entries.removeAll { !pairedMacIDs.contains($0.macID) }
        return before - entries.count
    }
}

// MARK: - Uploads That Were Begun

/// Which Macs an upload of each photo was begun to, written down before a byte of it leaves.
///
/// A Mac can save a photo and Yap be ended before it hears of it: nothing on the photo's record
/// says then that there is a copy. So a Mac is on this list from before the request until its copy
/// is among those to be taken back (`YapVisualMediaRemovalQueue`), whatever the Mac answered, also
/// when another one has become the primary since. Too many is a request a Mac answers with `404`.
///
/// A photo on it that is no longer here was deleted, and its copies are taken back
/// (`takeBackPhotosThatAreGone`). Unless it says that they stay: a photo that went to make room,
/// or with Clear Timeline, goes from this iPhone only.
///
/// One that is still here is taken back too when the Mac was not to have it, or not as it went
/// (`Entry.isToBeDropped`): what was to say so when that happened could not be written, or Yap was
/// ended first.
///
/// An upload that was called back and one that merely broke off are two things. The first says so
/// (`Entry.wasCalledBack`), and is taken back whatever becomes of the photo. The second is sent
/// again, and takes nothing back: the Mac drops every version of a photo together, and one from
/// before may be the only copy there is by then.
///
/// Ids only, like the queue, and the name of the picture, which is one too.
public struct YapMediaUploadLedger: Codable, Equatable, Sendable {
    public struct Entry: Codable, Equatable, Sendable {
        public var momentID: UUID
        public var macID: UUID
        /// The ids of the versions that set out (`YapVisualMediaRemoval.ids`).
        public var ids: [UUID]
        /// For the diagnostic log.
        public var kind: YapVisualMomentKind?
        /// The photo is going from here and the Mac keeps its copy.
        public var staysOnMac: Bool?
        /// The picture that went last (`YapVisualMoment.imageFilename`). Blocks, a lock, and taking
        /// either off again give a photo another. `nil` when that is not known.
        public var picture: String?
        /// The run of Yap that is sending it (`YapSharedStore.run`), until how that ended has been
        /// taken in (`YapSharedStore.mediaUploadEnded`). Another run's broke off as Yap was ended,
        /// which says nothing of whether the Mac may have it.
        public var underWay: UUID?
        /// It was not to go after all, and that the Mac is to drop it is still to be seen to. Outlasts
        /// the photo, also one that goes from here only.
        public var wasCalledBack: Bool?

        /// Whether somebody meant the Mac not to have the photo, which is here as `moment` now, or
        /// not as it went: it was called back, or is locked, covered or held.
        ///
        /// - Parameter held: what is held. One the Mac has as it is was sent before, and may stay.
        func isRecalled(_ moment: YapVisualMoment, held: Set<UUID>) -> Bool {
            wasCalledBack == true || moment.isLocked || (moment.isRedacted && picture != moment.imageFilename)
                || (held.contains(moment.id) && !moment.isSyncedToMac)
        }

        /// Whether the Mac is to drop what it has of the photo while that is here. Then also when it
        /// has another picture now, as with its blocks taken off: it is here to be sent again.
        func isToBeDropped(_ moment: YapVisualMoment, held: Set<UUID>) -> Bool {
            isRecalled(moment, held: held) || picture.map { $0 != moment.imageFilename } ?? false
        }
    }

    public private(set) var entries: [Entry] = []

    public init() {}

    public func macs(for momentID: UUID) -> Set<UUID> {
        Set(entries.filter { $0.momentID == momentID }.map(\.macID))
    }

    public func ids(for momentID: UUID) -> [UUID] {
        entries.filter { $0.momentID == momentID }.flatMap(\.ids).reduce(into: []) {
            if !$0.contains($1) { $0.append($1) }
        }
    }

    /// - Parameter run: the run of Yap that sends it. `nil` when it is only known that the Mac may
    ///   have it, and not as what.
    public mutating func begin(_ moment: YapVisualMoment, macID: UUID, run: UUID?) {
        let ids = YapVisualMediaRemoval.ids(for: moment)
        let picture = run == nil ? nil : moment.imageFilename
        guard let index = entries.firstIndex(where: { $0.momentID == moment.id && $0.macID == macID }) else {
            entries.append(Entry(
                momentID: moment.id, macID: macID, ids: ids, kind: moment.kind, picture: picture, underWay: run
            ))
            return
        }
        entries[index].staysOnMac = nil
        entries[index].picture = picture
        entries[index].underWay = run
        entries[index].ids += ids.filter { !entries[index].ids.contains($0) }
    }

    /// How that upload ended has been taken in, and what the Mac has of it may stay.
    public mutating func ended(_ momentID: UUID, macID: UUID) {
        for index in entries.indices where entries[index].momentID == momentID && entries[index].macID == macID {
            entries[index].underWay = nil
            entries[index].wasCalledBack = nil
        }
    }

    /// That upload was not to go after all. Stays so until the copy is among those to be taken back
    /// (`forget`), or the Mac has said that it has none. Also of one that is not on the list yet: it
    /// can be called back right before it is begun.
    public mutating func callBack(_ upload: Entry) {
        guard let index = entries.firstIndex(where: { $0.momentID == upload.momentID && $0.macID == upload.macID }) else {
            entries.append(upload)
            entries[entries.count - 1].wasCalledBack = true
            return
        }
        entries[index].wasCalledBack = true
        entries[index].ids += upload.ids.filter { !entries[index].ids.contains($0) }
    }

    /// Whether the photo went from here with the Mac's copy to stay, as far as this list says.
    func isLeft(_ momentID: UUID, on macID: UUID) -> Bool {
        entries.contains {
            $0.momentID == momentID && $0.macID == macID && $0.staysOnMac == true && $0.wasCalledBack != true
        }
    }

    /// These Macs' copies are to be taken back, which is written down elsewhere now.
    public mutating func forget(_ momentID: UUID, macs: Set<UUID>) {
        entries.removeAll { $0.momentID == momentID && macs.contains($0.macID) }
    }

    /// These photos are about to go from here, and not from the Mac. `nil` is every one, of photos
    /// that were lost here: the Mac may have the only copies.
    ///
    /// Not one that was called back, or that is locked, covered or held as it goes
    /// (`Entry.isRecalled`). With the photo goes whatever else says so, so its entry does from here
    /// on. An upload that is under way, or broke off, is no such reason.
    ///
    /// - Parameter moments: the photos as they are now.
    public mutating func leaveOnMac(_ momentIDs: Set<UUID>?, moments: [YapVisualMoment] = [], held: Set<UUID> = []) {
        let here = Dictionary(moments.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for index in entries.indices where momentIDs?.contains(entries[index].momentID) ?? true {
            entries[index].staysOnMac = true
            if let moment = here[entries[index].momentID], entries[index].isRecalled(moment, held: held) {
                entries[index].wasCalledBack = true
            }
        }
    }

    /// Those of them that are here no longer have nothing left to remember. One that `run` is still
    /// sending has: that it is to stay (`isLeft`).
    public mutating func forgetLeftOnMac(except here: Set<UUID>, run: UUID) {
        entries.removeAll {
            $0.staysOnMac == true && $0.wasCalledBack != true && $0.underWay != run && !here.contains($0.momentID)
        }
    }
}

public extension YapSharedStore {
    private static var mediaUploadsFilename: String { "yap.shared.mediaUploads.v1.json" }

    /// The uploads that were called back while that could not be written to the file, until it can be.
    /// With each change to the list they join it.
    private static var spareMediaRecallsKey: String { "yap.shared.mediaRecalls.unsaved.v1" }

    private var spareMediaRecalls: [YapMediaUploadLedger.Entry] {
        spareData(forKey: Self.spareMediaRecallsKey)
            .flatMap { try? JSONDecoder().decode([YapMediaUploadLedger.Entry].self, from: $0) } ?? []
    }

    /// The list, with what is still to be written to it.
    private func readMediaUploads() throws -> YapMediaUploadLedger {
        var ledger = try readFile(named: Self.mediaUploadsFilename)
            .map { try JSONDecoder().decode(YapMediaUploadLedger.self, from: $0) } ?? YapMediaUploadLedger()
        spareMediaRecalls.forEach { ledger.callBack($0) }
        return ledger
    }

    /// Writes down that `upload` was called back, wherever that can be.
    private func rememberMediaRecall(of upload: YapMediaUploadInFlight) {
        let sent = upload.moment
        let recall = YapMediaUploadLedger.Entry(
            momentID: sent.id, macID: upload.macID, ids: YapVisualMediaRemoval.ids(for: sent), kind: sent.kind,
            picture: sent.imageFilename
        )
        guard !changeMediaUploads({ $0.callBack(recall) }) else { return }
        let waiting = spareMediaRecalls.filter { $0 != recall } + [recall]
        if let data = try? JSONEncoder().encode(waiting) { setSpareData(data, forKey: Self.spareMediaRecallsKey) }
    }

    /// An upload of `moment` to `macID` is about to begin. Throws when that could not be written
    /// down, and then it must not: a copy nobody knows of is never taken back.
    func rememberMediaUpload(of moment: YapVisualMoment, to macID: UUID) throws {
        // A list that cannot be made out is begun anew with every photo on every Mac there is.
        var anew: YapMediaUploadLedger?
        if let data = try readFile(named: Self.mediaUploadsFilename),
           (try? JSONDecoder().decode(YapMediaUploadLedger.self, from: data)) == nil {
            var all = YapMediaUploadLedger()
            for mac in loadSyncState().macs {
                loadVisualMomentRecords().forEach { all.begin($0, macID: mac.id, run: nil) }
            }
            anew = all
        }
        try updateFile(named: Self.mediaUploadsFilename) { data in
            let stored = try data.map { data -> YapMediaUploadLedger in
                do { return try JSONDecoder().decode(YapMediaUploadLedger.self, from: data) } catch {
                    guard let anew else { throw error }
                    return anew
                }
            } ?? YapMediaUploadLedger()
            var ledger = stored
            ledger.begin(moment, macID: macID, run: run)
            return ledger == stored && anew == nil ? nil : try JSONEncoder().encode(ledger)
        }
    }

    /// The Macs an upload of `id` was begun to and that may have it still, and the ids it went
    /// under. Every paired Mac, when that cannot be told.
    func mediaUploads(of id: UUID) -> (macs: Set<UUID>, ids: [UUID]) {
        do {
            let ledger = try readMediaUploads()
            return (ledger.macs(for: id), ledger.ids(for: id))
        } catch {
            return (Set(loadSyncState().macs.map(\.id)), [])
        }
    }

    /// The copies of `id` on `macs` are to be taken back. Only once that is written down.
    func forgetMediaUploads(of id: UUID, to macs: Set<UUID>) {
        changeMediaUploads { $0.forget(id, macs: macs) }
    }

    /// Writes down that the copies of `momentID` on `macs` are to be taken back. Returns the Macs
    /// of which that is on disk, read back from there.
    internal func queueMediaRemovals(
        of ids: [UUID], momentID: UUID, from macs: Set<UUID>, kind: YapVisualMomentKind
    ) -> Set<UUID> {
        guard !macs.isEmpty else { return [] }
        updatePendingMediaRemovals { queue in
            for mac in macs.sorted(by: { $0.uuidString < $1.uuidString }) {
                queue.record(ids: ids, momentID: momentID, macID: mac, kind: kind)
            }
        }
        return Set(loadPendingMediaRemovals().entries.filter {
            $0.momentID == momentID && macs.contains($0.macID) && Set(ids).isSubset(of: $0.ids)
        }.map(\.macID))
    }

    /// Deletes `moment` here, and from every Mac that may have it: `macs`, and every one an upload
    /// of it was begun to.
    ///
    /// That the Macs are to be asked is on disk before anything goes here. Yap ended at any point
    /// leaves the photo, or the note that it is to be taken back, and never neither. Returns whether
    /// it is gone. When the note cannot be written it is not: it stays as it was, to be deleted
    /// again.
    func deleteVisualMoment(_ moment: YapVisualMoment, takingBackFrom macs: Set<UUID>) -> Bool {
        let current = loadVisualMomentRecords().first { $0.id == moment.id } ?? moment
        let begun = mediaUploads(of: moment.id)
        // What a lock or blocks were still to be followed by.
        let unfinished = current.protection?.unfinished
        let all = macs.union(begun.macs).union(unfinished?.macs ?? [])
        let ids = (YapVisualMediaRemoval.ids(for: current) + begun.ids + (unfinished?.ids ?? []))
            .reduce(into: [UUID]()) { if !$0.contains($1) { $0.append($1) } }
        guard queueMediaRemovals(of: ids, momentID: moment.id, from: all, kind: current.kind) == all else { return false }
        deleteVisualMoment(id: moment.id)
        guard !loadVisualMomentRecords().contains(where: { $0.id == moment.id }) else { return false }
        forgetMediaUploads(of: moment.id, to: all)
        return true
    }

    /// The photos on the list that are here no longer: nobody took them back from the Mac, as when
    /// Yap was ended in the middle of a deletion. Their copies are put among those to be taken back,
    /// and only then do they leave the list. Returns whether there were any.
    ///
    /// Nothing is concluded from records that cannot be read: every photo would seem to be gone.
    @discardableResult
    internal func takeBackPhotosThatAreGone() -> Bool {
        guard let here = storedVisualMomentIDs(), let ledger = try? readMediaUploads() else { return false }
        changeMediaUploads { $0.forgetLeftOnMac(except: here, run: run) }
        let gone = ledger.entries.filter {
            !here.contains($0.momentID) && ($0.staysOnMac != true || $0.wasCalledBack == true)
        }
        for entry in gone {
            let queued = queueMediaRemovals(
                of: entry.ids, momentID: entry.momentID, from: [entry.macID], kind: entry.kind ?? .ambientPhoto
            )
            forgetMediaUploads(of: entry.momentID, to: queued)
        }
        return !gone.isEmpty
    }

    /// The photos on the list that are here, and that the Mac is to drop all the same
    /// (`YapMediaUploadLedger.Entry.isToBeDropped`). Returns whether there were any. What cannot be
    /// written down stays on the list, for the next time.
    internal func takeBackPhotosNotToBeOnAMac(held: Set<UUID>) -> Bool {
        guard let ledger = try? readMediaUploads() else { return false }
        let here = Dictionary(loadVisualMomentRecords().map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let found = ledger.entries.filter { entry in
            here[entry.momentID].map { entry.isToBeDropped($0, held: held) } ?? false
        }
        for entry in found {
            takeBack(entry.ids, momentID: entry.momentID, macID: entry.macID, kind: entry.kind ?? .ambientPhoto)
        }
        return !found.isEmpty
    }

    /// The photos whose upload was called back, for as long as it could not be written down that they
    /// are to be taken back. None of these goes before.
    func calledBackMediaUploads() -> Set<UUID> {
        guard let ledger = try? readMediaUploads() else { return Set(spareMediaRecalls.map(\.momentID)) }
        return Set(ledger.entries.filter { $0.wasCalledBack == true }.map(\.momentID))
    }

    /// Puts these versions of a photo among what the Mac is asked to drop, and has the photo go as
    /// another, should it go again. Returns whether the first is on disk.
    ///
    /// It leaves the list of uploads last, once both are: Yap ended in between does it again.
    @discardableResult
    private func takeBack(_ ids: [UUID], momentID: UUID, macID: UUID, kind: YapVisualMomentKind) -> Bool {
        guard queueMediaRemovals(of: ids, momentID: momentID, from: [macID], kind: kind) == [macID] else { return false }
        func isStillOne() -> Bool {
            loadVisualMomentRecords().contains { $0.id == momentID && ids.contains($0.uploadId) }
        }
        if isStillOne() { updateVisualMoment(id: momentID, keepsSyncState: true) { $0.needsUploadAgain() } }
        if !isStillOne() { forgetMediaUploads(of: momentID, to: [macID]) }
        return true
    }

    /// These photos are about to go from this iPhone only. `nil` is every one. Throws when that
    /// could not be written down: with the photos gone, their copies would be taken back.
    ///
    /// Written in one step with it is which of them the Mac is to drop all the same
    /// (`YapMediaUploadLedger.leaveOnMac`): once their records are gone, nothing else tells.
    internal func leaveMediaUploadsOnMac(_ momentIDs: Set<UUID>?) throws {
        let moments = loadVisualMomentRecords(), held = (try? loadCaptureHold())?.ids ?? []
        let recalls = spareMediaRecalls
        try updateFile(named: Self.mediaUploadsFilename) { data in
            // One that cannot be made out names no photo, and takes none back.
            guard let data, let stored = try? JSONDecoder().decode(YapMediaUploadLedger.self, from: data) else { return nil }
            var ledger = stored
            recalls.forEach { ledger.callBack($0) }
            ledger.leaveOnMac(momentIDs, moments: moments, held: held)
            return ledger == stored ? nil : try JSONEncoder().encode(ledger)
        }
    }

    /// What cannot be read or written stays as it is, which is more than there need be. Returns
    /// whether the list is as it was to be now.
    @discardableResult
    private func changeMediaUploads(_ change: (inout YapMediaUploadLedger) -> Void) -> Bool {
        let recalls = spareMediaRecalls
        do {
            try updateFile(named: Self.mediaUploadsFilename) { data in
                let stored = try data.map { try JSONDecoder().decode(YapMediaUploadLedger.self, from: $0) } ?? YapMediaUploadLedger()
                var ledger = stored
                recalls.forEach { ledger.callBack($0) }
                change(&ledger)
                return ledger == stored ? nil : try JSONEncoder().encode(ledger)
            }
        } catch {
            return false
        }
        if !recalls.isEmpty { setSpareData(nil, forKey: Self.spareMediaRecallsKey) }
        return true
    }
}

// MARK: - An Upload That Is Called Back

/// The photo that is being sent, from before its first byte leaves until the Mac has answered or
/// cannot be heard any more.
public struct YapMediaUploadInFlight: Equatable, Sendable {
    /// As it was when it set out.
    public let moment: YapVisualMoment
    public let macID: UUID
    /// It was not to go after all. Stays so, whatever the Mac answers.
    public fileprivate(set) var wasCalledBack = false

    public init(_ moment: YapVisualMoment, to macID: UUID) {
        self.moment = moment
        self.macID = macID
    }
}

/// What an upload that has ended leaves to be done.
public enum YapMediaUploadEnd: Equatable, Sendable {
    /// The Mac's answer is taken in as it is.
    case counts
    /// The photo was not to go. Whatever the Mac got of it is among what it is asked to drop, and
    /// its answer counts for nothing: the photo goes again, once it may, as a new version.
    case takenBack
    /// The same, and that could not be written down. To be tried again (`takeBackMediaUpload`), and
    /// nothing of the photo may go before. Should Yap be ended first, its next run finds that the
    /// upload was called back, and sees to it (`YapSharedStore.finishProtectingVisualMoments`).
    case owed
}

public extension YapMediaUploadOutcome {
    /// Whether the Mac may have kept the photo, whatever Yap heard of it. An answer that never came
    /// says nothing, a time that ran out included (`unreachable`). A Mac that said no has none.
    var mayHaveArrived: Bool {
        switch self {
        case .saved, .unreachable: return true
        case .transientFailure(let reason):
            // These two are Yap's own, from before anything was sent.
            return reason != YapPrivateCoverError.diagnosticReason && reason != Self.destinationNotRecorded
        case .vaultLocked, .rejected, .unauthorized, .unsupported, .updateRequired: return false
        }
    }

    /// Which Mac it was to go to could not be written down.
    static let destinationNotRecorded = "destination_not_recorded"
}

public extension YapSharedStore {
    /// The photo is being covered or locked, or nothing may go at all. That the Mac is to drop it is
    /// written down now, with the upload still under way: the Mac may be keeping it this moment, and
    /// Yap may be ended before it hears so. The Mac is asked once the upload has ended
    /// (`YapVisualMediaRemovalQueue.next`), and this is seen to again then (`mediaUploadEnded`).
    ///
    /// Not a photo that went from here meanwhile, with the Mac's copy to stay. What the Mac has of it
    /// may be all there is, and it is not what is being covered, locked or held now.
    func callBackMediaUpload(_ upload: inout YapMediaUploadInFlight) {
        let id = upload.moment.id
        if (try? readMediaUploads())?.isLeft(id, on: upload.macID) == true,
           storedVisualMomentIDs()?.contains(id) == false { return }
        upload.wasCalledBack = true
        // First, and apart from what the Mac is to be asked: should that not be written, this tells.
        rememberMediaRecall(of: upload)
        _ = queueMediaRemovals(
            of: YapVisualMediaRemoval.ids(for: upload.moment), momentID: id,
            from: [upload.macID], kind: upload.moment.kind
        )
    }

    /// `upload` has ended, with `outcome`. A Mac that says it saved the photo is not the end of it:
    /// that can be the answer to one that was called back, or that is held, covered or locked since.
    /// Then it is to be dropped there.
    ///
    /// Not a photo that is gone from here: what becomes of the Mac's copy was settled as it went.
    func mediaUploadEnded(
        _ upload: YapMediaUploadInFlight, outcome: YapMediaUploadOutcome, hold: YapCaptureHold, now: Date = Date()
    ) -> YapMediaUploadEnd {
        let sent = upload.moment
        let current = loadVisualMomentRecords().first { $0.id == sent.id }
        let isAsItWas = current.map {
            !$0.isLocked && $0.redaction == sent.redaction && $0.protection?.unfinished == nil && !hold.isHeld($0.id, now: now)
        } ?? true
        func ended() { changeMediaUploads { $0.ended(sent.id, macID: upload.macID) } }
        guard upload.wasCalledBack || !isAsItWas else {
            ended()
            return .counts
        }
        // The Mac said no, and has nothing.
        guard outcome.mayHaveArrived else {
            ended()
            return upload.wasCalledBack ? .takenBack : .counts
        }
        return takeBackMediaUpload(upload) ? .takenBack : .owed
    }

    /// Puts what the Mac got of `upload` among what it is asked to drop, and has the photo go as a
    /// new version, should it go again. Returns whether the first is on disk.
    func takeBackMediaUpload(_ upload: YapMediaUploadInFlight) -> Bool {
        let isQueued = takeBack(
            YapVisualMediaRemoval.ids(for: upload.moment), momentID: upload.moment.id, macID: upload.macID,
            kind: upload.moment.kind
        )
        // For the next run of Yap, should this one be ended before it can be.
        if !isQueued { rememberMediaRecall(of: upload) }
        return isQueued
    }
}

/// One request to take a photo back, and what came of it.
public struct YapMediaRemovalAttempt: Equatable, Sendable {
    /// The waiting photo, as it was when the Mac was asked.
    public var removal: YapPendingMediaRemoval
    /// The id that was asked for.
    public var id: UUID
    public var outcome: YapMediaDeleteOutcome
    public var step: YapVisualMediaRemovalQueue.Step
    /// Ids of this photo still waiting afterwards. `0`: it is off the Mac, as far as the
    /// Mac says.
    public var idsLeft: Int
    /// Photos still waiting afterwards, this one included when it is.
    public var photosLeft: Int
}

public extension YapVisualMediaClient {
    /// Asks the Primary Sync Mac to drop one id of the photo that has waited longest
    /// (`DELETE /v1/media/<id>`), and writes down what it said. `nil` when nothing may be
    /// asked right now (`YapVisualMediaRemovalQueue.next`); nothing is sent then.
    ///
    /// The queue is read from the store before the request and again after it, so a photo
    /// deleted meanwhile is neither lost nor asked for twice.
    ///
    /// - Parameter isCancelled: the request was called off while it ran (Privacy Lock came
    ///   on). An answer that says the photo is gone is taken all the same, since it is
    ///   true; any other is not counted as the Mac refusing.
    func takeBackNext(
        from store: YapSharedStore,
        mac: YapPrimaryMacAccess,
        privacyLockEnabled: Bool,
        mediaSyncEnabled: Bool,
        inFlightMomentID: UUID?,
        isCancelled: @Sendable () -> Bool = { Task.isCancelled }
    ) async -> YapMediaRemovalAttempt? {
        guard let removal = store.loadPendingMediaRemovals().next(
            primaryMacID: mac.macID,
            privacyLockEnabled: privacyLockEnabled,
            mediaSyncEnabled: mediaSyncEnabled,
            inFlightMomentID: inFlightMomentID
        ), let id = removal.ids.first else { return nil }
        var outcome = await deleteOutcome(id: id, candidates: mac.candidates, token: mac.token)
        if !outcome.isGone, isCancelled() {
            outcome = .unreachable
        }
        let settled = outcome
        return store.updatePendingMediaRemovals { queue in
            let step = queue.settle(settled, id: id, momentID: removal.momentID, macID: removal.macID)
            return YapMediaRemovalAttempt(
                removal: removal,
                id: id,
                outcome: settled,
                step: step,
                idsLeft: queue.entries.first { $0.id == removal.id }?.ids.count ?? 0,
                photosLeft: queue.entries.count
            )
        }
    }
}
