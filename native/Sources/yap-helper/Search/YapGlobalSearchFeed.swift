import AppKit
import Combine

/// Keeps `YapGlobalSearchIndex` holding what the store shows: whenever one of these lists changes, its
/// rows are made to match, in the background. Main thread.
///
/// Turns come by a shorter way, from `MeetingStore.saveTranscript`; here the sessions are only checked
/// against what is on disk.
final class YapGlobalSearchFeed {
    private weak var store: AppStore?
    private let index: YapGlobalSearchIndex
    private var watches: Set<AnyCancellable> = []
    private var isScheduled = false
    private var needsSessions = true

    /// Nothing is read for the first half second, while Yap is still opening.
    init(store: AppStore, index: YapGlobalSearchIndex = .shared, delay: TimeInterval = 0.5) {
        self.store = store
        self.index = index
        // A `@Published` tells before it changes, so everything is read a turn of the run loop later.
        store.$meetingSessions.sink { [weak self] _ in self?.changed(sessions: true) }.store(in: &watches)
        store.$homeLibrary.dropFirst().sink { [weak self] _ in self?.changed() }.store(in: &watches)
        store.$openLoops.sink { [weak self] _ in self?.changed() }.store(in: &watches)
        store.$ambientCues.sink { [weak self] _ in self?.changed() }.store(in: &watches)
        store.$ambientSyncedMedia.sink { [weak self] _ in self?.changed() }.store(in: &watches)
        store.$meetingSyncedMedia.sink { [weak self] _ in self?.changed() }.store(in: &watches)
        store.attachments.$revision.sink { [weak self] _ in self?.changed() }.store(in: &watches)
        store.$speakerProfiles.sink { [weak self] _ in self?.changed() }.store(in: &watches)
        store.$speakerMeetingCounts.sink { [weak self] _ in self?.changed() }.store(in: &watches)
        store.$historyRevision.sink { [weak self] _ in self?.changed() }.store(in: &watches)
        store.$config.map(\.ambientEncryptWithSecureEnclave).removeDuplicates()
            .sink { [weak self] _ in self?.changed() }.store(in: &watches)
        let center = NotificationCenter.default
        center.publisher(for: YapGlobalSearchIndex.didStartOver, object: index).receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.changed(sessions: true) }.store(in: &watches)
        // What was handed over just before something was forgotten was not taken.
        center.publisher(for: YapGlobalSearchIndex.didWithhold, object: index)
            .debounce(for: .seconds(1), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in self?.changed() }.store(in: &watches)
        isScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.run() }
    }

    private func changed(sessions: Bool = false) {
        if sessions { needsSessions = true }
        guard !isScheduled else { return }
        isScheduled = true
        DispatchQueue.main.async { [weak self] in self?.run() }
    }

    private func run() {
        isScheduled = false
        guard let store, store.ambientPreview == nil else { return }
        index.historyChanged()
        // Before the library has been read nobody knows which moments are sealed.
        guard store.hasReadLibrary else { return }
        let sessions = store.meetingSessions
        if needsSessions {
            needsSessions = false
            index.reconcile(sessions)
        }
        // By the switch as well, as the index answers (`setVaultLocked`): what is not found is not kept.
        let locked = store.config.ambientEncryptWithSecureEnclave || store.homeCoverVault().ambientVaultLocked
        let ambientIDs = Set(sessions.lazy.filter(\.isAmbient).map(\.id)), known = Set(sessions.map(\.id))
        let ambientPhotos = locked ? [] : store.ambientSyncedMedia, meetingPhotos = store.meetingSyncedMedia
        let attachments = store.attachments.visible
        let cues = locked ? [] : store.ambientCues, loops = store.openLoops
        let people = locked ? [] : store.speakerProfiles, counts = store.speakerMeetingCounts

        index.update(YapSearchItems.photos) { isClosed in
            YapSearchItems.photos(
                ambient: ambientPhotos, meetings: meetingPhotos, moments: AmbientTimelineStore.moments(from: sessions),
                isClosed: isClosed)
        }
        index.update(YapSearchItems.attachments) { isClosed in
            // As the pages would show them with nothing unlocked, whatever is unlocked right now.
            YapSearchItems.attachments(
                attachments,
                privacy: .current(ambientVaultLocked: locked, unlockedSessionId: nil, sessions: sessions), isClosed: isClosed)
        }
        index.update(YapSearchItems.cues) { isClosed in
            YapSearchItems.cues(cues, moments: AmbientTimelineStore.moments(from: sessions), isClosed: isClosed)
        }
        index.update(YapSearchItems.loops) { isClosed in
            // One whose conversation is not known counts as Ambient's, which has the stricter rules.
            let isAmbient = { (id: String) in ambientIDs.contains(id) || !known.contains(id) }
            return YapSearchItems.loops(
                locked ? loops.filter { !isAmbient($0.sessionId) } : loops, isAmbient: isAmbient, isClosed: isClosed)
        }
        index.update(YapSearchItems.people) { _ in YapSearchItems.people(people, meetings: counts) }
    }
}
