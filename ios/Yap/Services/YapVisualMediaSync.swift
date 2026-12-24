import Foundation
import UIKit
import YapCore

/// Sends photos taken in Yap to the paired Mac (`POST /v1/media`).
///
/// A photo goes a few seconds after it was taken, once its text has been read, and again
/// whenever its caption or its cover switch changes. Whatever could not be sent (the Mac out
/// of reach, its vault locked, a Mac from before photos were synced) stays pending and goes
/// after a later sync with the Mac has gone through. A photo the Mac was too busy for is
/// tried again a few times, further apart each time.
///
/// Nothing is sent while Privacy Lock is on. A photo taken then waits on this iPhone and
/// goes once the lock is off.
///
/// A photo that is undone or deleted here is taken back from the Mac as well (`DELETE
/// /v1/media/<id>`, `deleteRemote`), when the Mac may have it. The deletion is written down
/// at once, whatever Privacy Lock and the photo sync switch say and also while the photo is
/// still on its way, and stays on disk until the Mac has said the photo is gone
/// (`YapVisualMediaRemovalQueue`). The Mac is asked as soon as it may be: straight away,
/// when the upload has ended, when the lock comes off or the switch goes back on, and after
/// every sync that went through (`takeBackPending`).
///
/// Which photos go and when one is tried again is decided by `YapVisualUploadPlanner`. This
/// class keeps its own client and reads the pairing from the store and the Keychain, so it
/// needs nothing from `YapSyncManager` but to be told when a sync finished and when the
/// Primary Sync Mac changed.
///
/// Photos go to the Primary Sync Mac, under that Mac's own token
/// (`YapSyncState.primaryMacAccess`). An additional Mac, paired for compute, gets none.
///
/// The diagnostic log gets one line per upload with the kind, sizes and outcome:
/// `media.sync kind=whiteboard bytes=412345 ocr_chars=118 saved=true`. Never a caption, the
/// text in a photo, or a file name.
@MainActor
final class YapVisualMediaSync {
    typealias Reason = YapVisualUploadPlanner.Trigger

    /// Whether automatic sync is switched on in Settings.
    var isAutoSyncEnabled: () -> Bool = { true }
    /// Whether Privacy Lock is on. Until the app says otherwise it is, so nothing leaves
    /// this iPhone before the setting has been read.
    var isPrivacyLockEnabled: () -> Bool = { true }
    /// "Sync Visual Captures to Paired Mac" in Settings. Off: photos stay on this iPhone,
    /// pending, and go once it is switched back on and a sync has gone through.
    var isMediaSyncEnabled: () -> Bool = { true }
    /// Whether the Mac and this iPhone cannot sync until one of them is updated. Photos wait, and go
    /// with the first sync after that. One that was deleted is still taken back. Until a sync has found
    /// out, this says no: the client asks the Mac itself before it sends one (`YapMacVersionCheck`).
    var isHeldForUpdate: () -> Bool = { false }
    /// An extra host for reaching the Mac away from its Wi-Fi, usually its Tailscale name.
    var extraHost: () -> String = { "" }
    /// A photo was marked as sent, or the Mac said what it did with one.
    var onRecordsChanged: (() -> Void)?
    /// The photos whose "Saved · Undo · Lock" is still up. None of them goes, whatever else
    /// asks for a pass meanwhile: a sync that went through, the retry of another photo.
    var captureHold: () -> YapCaptureHold = { .unread }

    private let store: YapSharedStore
    private let client: YapVisualMediaClient
    private let tokens: YapSyncTokenStoring
    private var planner = YapVisualUploadPlanner()
    /// Waiting to start a pass.
    private var scheduled: Task<Void, Never>?
    /// The pass that is sending photos now.
    private var running: Task<Void, Never>?
    private var isUploading = false
    private var uploadAgainWhenDone = false
    /// The photo being sent right now. One deleted meanwhile is not asked for until this
    /// upload has ended: asked before, the Mac would save the photo after having removed it.
    var inFlightUploadMomentID: UUID? { inFlight?.moment.id }
    /// That upload, and whether it was called back. The Mac it goes to, and every one a photo was
    /// ever sent to, is on disk before it is sent (`YapSharedStore.mediaUploads`): an upload that
    /// broke off, or whose answer Yap was ended before, may have reached the Mac all the same.
    private var inFlight: YapMediaUploadInFlight?
    /// Uploads that were called back and reached the Mac, or may have, and of which that could not
    /// be written down. Nothing of these photos goes before it is (`takeBackPending`). The list of
    /// uploads says of each that it was called back, and Yap's next run takes it back should this one
    /// be ended first (`YapSharedStore.finishProtectingVisualMoments`).
    private var owed: [YapMediaUploadInFlight] = []
    /// The pass that is asking the Mac to drop photos now.
    private var removalPass: Task<Void, Never>?
    private var takeBackAgainWhenDone = false
    /// The Mac refused a removal: it is not asked again before this.
    private var removalsHeldUntil: Date?
    private var removalRefusals = 0

    init(
        store: YapSharedStore,
        client: YapVisualMediaClient = YapVisualMediaClient(),
        tokens: YapSyncTokenStoring = YapKeychainTokenStore()
    ) {
        self.store = store
        self.client = client
        self.tokens = tokens
    }

    /// Sends what is pending a moment from now. Calls in quick succession share one pass:
    /// a photo that is captioned right after it was taken goes once, with its caption.
    func uploadPendingSoon(after delay: TimeInterval = 4, reason: Reason) {
        if reason != .retry {
            // Whatever lets photos go lets the ones that were deleted be taken back: a sync
            // that went through, the lock coming off. Nothing is sent when none is waiting.
            takeBackPending()
        }
        // The planner takes in a sync that went through before it looks at Privacy Lock:
        // the Mac took the token, lock or no lock, and photos go as soon as it is off.
        guard planner.admit(
            reason,
            privacyLockEnabled: isPrivacyLockEnabled(),
            autoSyncEnabled: isAutoSyncEnabled()
        ) else { return }
        guard isMediaSyncEnabled() else { return }
        guard store.loadSyncState().isPaired else { return }
        scheduled?.cancel()
        let task = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(delay * 1000)))
            guard !Task.isCancelled, let self else { return }
            let pass = self.scheduled
            self.scheduled = nil
            guard !self.isUploading else {
                // A pass is sending photos now. It goes round once more when it is done.
                self.uploadAgainWhenDone = true
                return
            }
            // From here on this is a pass, not a wait: the next call must not cancel a
            // photo that is half sent.
            self.running = pass
            await self.uploadPending()
            self.running = nil
        }
        scheduled = task
    }

    /// Privacy Lock was switched on: nothing that is waiting goes, and a photo on its way
    /// is called back.
    func pauseForPrivacyLock() {
        scheduled?.cancel()
        scheduled = nil
        running?.cancel()
        uploadAgainWhenDone = false
        // What is still to be taken back stays written down and goes once the lock is off.
        removalPass?.cancel()
    }

    /// The Primary Sync Mac is another one than it was, or there is none any more, or there
    /// is one again. Whichever Mac is the primary next has seen none of the photos, and what
    /// a photo still on its way to the last one comes back with is dropped
    /// (`pairingGeneration`).
    ///
    /// Returns whether photos were sent to a Mac that is the primary no longer: the caller
    /// then drops what it said about them.
    @discardableResult
    func primaryMacChanged(from old: UUID?, to new: UUID?) -> Bool {
        let sentElsewhere = planner.primaryMacChanged(from: old, to: new)
        if sentElsewhere {
            scheduled?.cancel()
            scheduled = nil
            running?.cancel()
            uploadAgainWhenDone = false
        }
        if old != new {
            // What waits is kept by Mac. The pass that was asking the last primary stops,
            // and the one that is the primary now is asked for what waits for it.
            removalPass?.cancel()
            removalsHeldUntil = nil
            removalRefusals = 0
            takeBackPending()
        }
        return sentElsewhere
    }

    /// The Macs that may have `moment`, one it is on its way to right now included.
    func macs(thatMayHave moment: YapVisualMoment) -> Set<UUID> {
        var macs = macsSent(moment.id)
        guard YapVisualMediaRemoval.macMayHave(moment, wasSent: !macs.isEmpty) else { return [] }
        if moment.isSyncedToMac || moment.macReceipt != nil,
           let primary = store.loadSyncState().primaryMac?.id {
            // What a photo's record says of the Mac is said of the Primary Sync Mac.
            macs.insert(primary)
        }
        return macs
    }

    /// The Macs an upload of `id` was begun to.
    private func macsSent(_ id: UUID) -> Set<UUID> {
        var macs = store.mediaUploads(of: id).macs
        for upload in owed + [inFlight].compactMap({ $0 }) where upload.moment.id == id { macs.insert(upload.macID) }
        return macs
    }

    /// `id` was locked or covered while it may be on its way: the upload is called off, and
    /// what else was waiting goes after it. What the Mac got of it is taken back, which was
    /// written down together with the lock or the blocks.
    func takeBack(_ id: UUID) {
        callBack(id)
        takeBackPending()
    }

    /// `id` is not to go after all, or not as it is: it is being covered, or locked. The Mac it was
    /// on its way to is to drop what it got of it, which is written down here and now, and seen to
    /// again when the upload has ended.
    func callBack(_ id: UUID) {
        guard inFlightUploadMomentID == id else { return }
        callBackInFlight()
        uploadAgainWhenDone = true
        running?.cancel()
    }

    private func callBackInFlight() {
        guard var upload = inFlight else { return }
        store.callBackMediaUpload(&upload)
        inFlight = upload
    }

    /// What is held could not be written down, and nothing may go: not what is on its way, whichever
    /// photo that is, and not what was about to. It goes once the hold is on disk, when it is asked
    /// for again (`YapVisualCaptureService.keepHold`).
    func callBackAll() {
        callBackInFlight()
        scheduled?.cancel()
        scheduled = nil
        running?.cancel()
        uploadAgainWhenDone = false
    }

    /// What may go now. Not a photo whose pill is still up, and not one of which an earlier
    /// version is still to be taken back: the Mac drops every version of it together.
    private func sendable() -> [YapVisualMoment] {
        // First: as it is read for the first time, what a Mac has of what is held joins the removals.
        let hold = captureHold()
        let primary = store.loadSyncState().primaryMac?.id
        let waiting = Set(store.loadPendingMediaRemovals().entries.filter { $0.macID == primary }.map(\.momentID))
            .union(owed.map(\.moment.id))
            .union(store.calledBackMediaUploads())
        return hold.sendable(store.pendingVisualMoments(), waitingRemovals: waiting)
    }

    // MARK: - Taking a Photo Back

    /// `moment` was undone or deleted on this iPhone: the Mac's copy goes too, when it may
    /// have one.
    ///
    /// That it is to be taken back is on disk already, from before the photo went
    /// (`YapSharedStore.deleteVisualMoment(_:takingBackFrom:)`), whatever Privacy Lock and
    /// "Sync Visual Captures to Paired Mac" say and whether or not the photo is still on its
    /// way. Whether the Mac may be asked is decided when it is asked (`takeBackPending`), so
    /// a lock or a switch that changes in between loses nothing. Never for a photo that was
    /// not sent: Undo within the wait before an upload costs no request.
    func deleteRemote(moment: YapVisualMoment) {
        let queue = store.loadPendingMediaRemovals()
        guard !queue.ids(forMoment: moment.id).isEmpty else { return }
        // The kind and why it waits, when it does. Never a caption, text or file name.
        yapLog(.sync, "media.delete_queued", [
            "kind": moment.kind.rawValue,
            "in_flight": inFlightUploadMomentID == moment.id,
            "locked": isPrivacyLockEnabled(),
            "sync_on": isMediaSyncEnabled(),
            "waiting": queue.entries.count
        ])
        takeBackPending()
    }

    /// Asks the Primary Sync Mac to drop the photos that were deleted here and that it may
    /// still have. Nothing is sent when none is waiting, under Privacy Lock, with photo
    /// sync off, or for a photo whose upload is still running; those wait for the next
    /// call. Called after a deletion, when an upload of a deleted photo has ended, with
    /// everything that sends photos (`uploadPendingSoon`), when the photo sync switch goes
    /// back on, and once when Yap starts.
    func takeBackPending() {
        owed.removeAll { store.takeBackMediaUpload($0) }
        guard removalPass == nil else {
            // A pass is asking now. It is followed by one more.
            takeBackAgainWhenDone = true
            return
        }
        takeBackAgainWhenDone = false
        removalPass = Task { @MainActor [weak self] in
            await self?.takeBackWhatIsWaiting()
            guard let self else { return }
            self.removalPass = nil
            if self.takeBackAgainWhenDone {
                self.takeBackPending()
            }
        }
    }

    /// One pass: the photo that has waited longest first, one id at a time, each kept
    /// until the Mac has answered `2xx` or `404` for it.
    private func takeBackWhatIsWaiting() async {
        guard !store.loadPendingMediaRemovals().isEmpty else { return }
        let state = store.loadSyncState()
        // A Mac that is no longer paired cannot be asked, and what waited for it goes.
        let forgotten = store.updatePendingMediaRemovals { queue in
            queue.prune(pairedMacIDs: Set(state.macs.map(\.id)))
        }
        if forgotten > 0 {
            yapLog(.sync, "media.delete_forgotten", ["count": forgotten])
        }
        if let held = removalsHeldUntil, Date() < held { return }
        guard let mac = state.primaryMacAccess(
            tokens: tokens,
            extra: YapSyncEndpoint.parse(extraHost())
        ) else { return }
        guard store.loadPendingMediaRemovals().next(
            primaryMacID: mac.macID,
            privacyLockEnabled: isPrivacyLockEnabled(),
            mediaSyncEnabled: isMediaSyncEnabled(),
            inFlightMomentID: inFlightUploadMomentID
        ) != nil else { return }
        // The pairing this pass belongs to: a Mac that stops being the primary is not
        // asked for another photo.
        let pairing = planner.pairingGeneration
        let background = YapBackgroundHold(name: "YapMediaDelete")
        defer { background.end() }
        // The lock, the switch and the upload under way are looked at again before every
        // request: any of them may have changed while the last one was out.
        while !Task.isCancelled, planner.isCurrent(pairing) {
            guard let attempt = await client.takeBackNext(
                from: store,
                mac: mac,
                privacyLockEnabled: isPrivacyLockEnabled(),
                mediaSyncEnabled: isMediaSyncEnabled(),
                inFlightMomentID: inFlightUploadMomentID
            ) else { return }
            // The kind and what the Mac answered. Never a caption, text or file name. A Mac
            // from before photos could be taken back answers `not_found` and keeps its copy.
            yapLog(.sync, "media.delete", [
                "kind": attempt.removal.kind,
                "removed": attempt.outcome == .removed,
                "outcome": attempt.outcome.diagnosticName,
                "ids_left": attempt.idsLeft,
                "waiting": attempt.photosLeft
            ])
            switch attempt.outcome {
            case .removed, .notFound:
                removalRefusals = 0
                removalsHeldUntil = nil
                if attempt.idsLeft == 0 {
                    // A photo that was covered is still here, and its new version may go now.
                    uploadPendingSoon(after: 0.5, reason: .retry)
                }
            case .refused:
                removalRefusals += 1
                removalsHeldUntil = Date().addingTimeInterval(
                    YapVisualMediaRemovalQueue.refusalDelay(after: removalRefusals)
                )
            case .unreachable:
                break
            }
            if attempt.step == .stop { return }
        }
    }

    /// Sends every pending photo that is due, oldest first, and marks the ones the Mac saved.
    private func uploadPending() async {
        guard !isPrivacyLockEnabled(), isMediaSyncEnabled(), !isHeldForUpdate() else { return }
        // The Primary Sync Mac, its own token and its addresses. Never the token an older
        // build kept under one name, unless that Mac is the one it was for.
        guard let mac = store.loadSyncState().primaryMacAccess(
            tokens: tokens,
            extra: YapSyncEndpoint.parse(extraHost())
        ) else { return }
        let token = mac.token
        var candidates = mac.candidates
        // The pairing this pass belongs to. Unpairing while a photo is on its way moves on
        // to the next one, and the answer to that photo is then no longer taken.
        let pairing = planner.pairingGeneration
        let batch = planner.batch(from: sendable(), privacyLockEnabled: false, now: Date())
        guard !batch.isEmpty else {
            scheduleRetryIfNeeded()
            return
        }

        isUploading = true
        // Keep going if Yap is sent to the background with a photo half sent. Handed
        // back when iOS says the time is up, too (`YapBackgroundHold`).
        let background = YapBackgroundHold(name: "YapMediaSync")
        var changed = false
        var sentWholeBatch = true
        defer {
            isUploading = false
            background.end()
            if changed {
                onRecordsChanged?()
            }
            if uploadAgainWhenDone || (sentWholeBatch && batch.count == YapVisualUploadPlanner.batchLimit) {
                // Something changed meanwhile, or there are more than one pass takes.
                uploadAgainWhenDone = false
                uploadPendingSoon(after: 1, reason: .retry)
            } else {
                scheduleRetryIfNeeded()
            }
        }

        for moment in batch {
            // The lock may have come on between two photos.
            guard !isPrivacyLockEnabled(), !Task.isCancelled else {
                sentWholeBatch = false
                return
            }
            // The answer to the photo before may have put this one off: the Mac's vault is
            // locked, and this is the vault's too.
            guard planner.isDue(moment, now: Date()) else { continue }
            // Locked, covered or undone since the pass began: this version of it is not sent.
            guard sendable().contains(where: { $0.id == moment.id && $0.uploadId == moment.uploadId }) else { continue }
            guard let jpeg = store.visualMomentImageData(for: moment), !jpeg.isEmpty else {
                // A record without its photo: nothing to send.
                planner.markUnsendable(moment)
                continue
            }
            let startedAt = Date()
            let started = YapMediaUploadInFlight(moment, to: mac.macID)
            inFlight = started
            // Through the store: which Mac it goes to is written down before it is sent, and so
            // is the day of a private photo that becomes a cover. It is not sent when either
            // could not be done.
            let result = await client.upload(
                moment,
                jpegData: jpeg,
                from: store,
                to: mac.macID,
                candidates: candidates,
                token: token
            )
            // With what was said of it while it was on its way.
            let upload = inFlight ?? started
            inFlight = nil
            let outcome = result.outcome
            // Undone or deleted while it was on its way: the Mac may have saved it just now.
            // The version that went joins what was written down at the deletion, before
            // anything is asked about the lock, the switch or the pairing, and the Mac is
            // asked now, or as soon as it may be.
            if store.updatePendingMediaRemovals({ $0.uploadEnded(for: moment, macID: mac.macID) }) {
                takeBackPending()
            }
            // Called back, or held, covered or locked since: the Mac may have saved it all the same,
            // and may say so. That is no photo that was sent, but one to be taken back.
            let end = store.mediaUploadEnded(upload, outcome: outcome, hold: captureHold())
            if end != .counts {
                yapLog(.sync, "media.sync_called_back", [
                    "kind": moment.kind.rawValue, "outcome": outcome.diagnosticName, "written": end == .takenBack
                ])
                if end == .owed { owed.append(upload) }
                changed = true
                takeBackPending()
                continue
            }
            guard planner.isCurrent(pairing) else {
                // Unpaired meanwhile. Whatever that Mac answered, it is not the Mac's to say.
                yapLog(.sync, "media.sync_stale", ["kind": moment.kind.rawValue])
                sentWholeBatch = false
                return
            }
            if !outcome.didSave, Task.isCancelled || isPrivacyLockEnabled() {
                // Called back, not failed: it counts against nothing and goes again later.
                yapLog(.sync, "media.sync_paused", ["kind": moment.kind.rawValue])
                sentWholeBatch = false
                return
            }
            yapLog(.sync, "media.sync", YapMediaUploadLog.fields(
                moment: moment,
                bytes: jpeg.count,
                outcome: outcome,
                milliseconds: Int(Date().timeIntervalSince(startedAt) * 1000)
            ))
            // The address that answered goes first for the rest.
            if let reached = result.reached, candidates.first != reached {
                candidates.removeAll { $0 == reached }
                candidates.insert(reached, at: 0)
            }

            let step = planner.settle(result, for: moment, startedUnder: pairing, in: store, now: Date())
            if outcome.didSave {
                changed = true
            }
            if step != .carryOn {
                sentWholeBatch = false
                return
            }
        }
    }

    /// A photo that failed for now is due again later, with nothing else to prompt it.
    private func scheduleRetryIfNeeded() {
        guard scheduled == nil else { return }
        let locked = isPrivacyLockEnabled()
        guard let delay = planner.retryDelay(
            for: sendable(), privacyLockEnabled: locked, now: Date()
        ) else { return }
        uploadPendingSoon(after: delay, reason: .retry)
    }
}
