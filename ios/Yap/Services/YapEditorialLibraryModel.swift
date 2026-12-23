import Combine
import Foundation
import UIKit
import YapCore
import YapSemantics

/// What the Meetings and Ambient tabs list: every meeting, recorded here or sent by a paired
/// Mac, and the days of the Ambient timeline. Rebuilt when one of its sources changes, and
/// only then: the pages that show it are redrawn several times a second while a meeting is
/// being recorded, and none of that should group five hundred turns again.
@MainActor
final class YapEditorialLibraryModel: ObservableObject {
    /// Meetings and moments, newest first, each with the cover it shows.
    @Published private(set) var entries: [YapMeetingLibraryEntry] = []
    /// The Ambient timeline, its rows ready to draw. It has no gaps under Privacy Lock.
    @Published private(set) var ambient = YapAmbientTimelineSnapshot()
    /// What the Ambient search found by its meaning, under what it found by its words. Worked
    /// out when either is different, like the rows, and only read while the tab is drawn.
    @Published private(set) var relatedMoments: [YapRelatedMoment] = []

    /// Search by meaning, for both tabs. It has what they list, and nothing under Privacy Lock.
    private let semantics = YapSemanticSearchModel.shared
    private var subscriptions = Set<AnyCancellable>()
    private let covers = YapMeetingArtworkGenerator.shared
    /// The entries as their sources give them, before their covers are worked out.
    private var uncovered: [YapMeetingLibraryEntry] = []
    private var coverChoices: [String: YapMeetingCoverChoice] = [:]
    private var photosByMeeting: [UUID: [YapVisualMoment]] = [:]
    private var isPrivacyLocked = false
    /// The covers being composed right now, by meeting and recipe.
    private var composing = Set<String>()
    /// Which meetings get a cover composed for them: the newest, and the ones whose
    /// page was opened. Never all of them.
    private var schedule = YapMeetingCoverSchedule()

    func entry(_ id: String) -> YapMeetingLibraryEntry? {
        entries.first { $0.id == id }
    }

    /// Follows the app model from now on. The values come from the publishers, not from
    /// the model: `@Published` announces a change before it is stored.
    func attach(to app: YapAppModel) {
        subscriptions.removeAll()
        let privacyLock = app.$settings.map(\.privacyLockEnabled).removeDuplicates()
        // First of all, so that every vector is gone before anything else hears of the lock.
        privacyLock.sink { [semantics] in semantics.setLocked($0) }.store(in: &subscriptions)
        NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)
            .merge(with: NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification))
            .sink { [semantics] _ in semantics.forgetVectors() }
            .store(in: &subscriptions)
        semantics.$found.map { $0[.ambient] }.removeDuplicates()
            .sink { [weak self] in self?.relate($0) }
            .store(in: &subscriptions)
        let recording = app.$activeMeeting.map { $0?.id }.removeDuplicates()
        // Only the photos taken in a meeting can be its cover.
        let meetingPhotos = YapVisualCaptureService.shared.$moments
            .map { $0.filter { $0.meetingId != nil } }
            .removeDuplicates()

        Publishers.CombineLatest4(app.$meetings, app.$turns, app.$meetingAnnotations, privacyLock)
            .combineLatest(app.vibes.$snapshot.map(\.meetings).removeDuplicates(), app.$sampleMacMeetings, recording)
            .combineLatest(meetingPhotos)
            .sink { [weak self] sources, photos in
                let (local, vibes, sample, recording) = sources
                guard let self else { return }
                self.uncovered = YapMeetingLibrary.entries(
                    sessions: local.0,
                    vibes: vibes + sample,
                    turns: local.1,
                    annotations: local.2,
                    recordingMeeting: recording,
                    privacyLockEnabled: local.3
                )
                self.semantics.update(.meetings, local.3 ? [] : self.uncovered.compactMap(YapSemanticDocument.init(meeting:)))
                self.coverChoices = local.2.covers
                self.isPrivacyLocked = local.3
                self.photosByMeeting = Dictionary(grouping: photos) { $0.meetingId ?? UUID() }
                self.resolveCovers()
            }
            .store(in: &subscriptions)

        Publishers.CombineLatest4(app.$turns, app.$bookmarks, YapVisualCaptureService.shared.$moments, app.$meetings)
            .combineLatest(recording, privacyLock)
            .sink { [weak self] sources, recording, isLocked in
                let next = YapAmbientTimeline.days(
                    turns: sources.0,
                    bookmarks: sources.1,
                    visualMoments: sources.2,
                    sessions: sources.3.hidingGeneratedTitles(isLocked),
                    recordingMeeting: recording
                )
                self?.semantics.update(.ambient, isLocked ? [] : next.flatMap(\.items).compactMap {
                    guard case .episode(let episode) = $0 else { return nil }
                    return YapSemanticDocument(episode: episode)
                })
                self?.updateAmbient { $0.update(days: next) }
            }
            .store(in: &subscriptions)

        app.$timelineGaps.combineLatest(privacyLock)
            .map { YapAmbientTimeline.gapsByDay($0, isPrivacyLocked: $1) }
            .removeDuplicates()
            .sink { [weak self] next in self?.updateAmbient { $0.update(gaps: next) } }
            .store(in: &subscriptions)

        let trace = YapTraceService.shared
        trace.$events.combineLatest(trace.$settings, privacyLock)
            .map {
                YapAmbientTimeline.traceByDay(
                    $0, isPrivacyLocked: $2, showsPlacesInAll: $1.showsPlacesInAll, showsWorkInAll: $1.showsWorkInAll)
            }
            .removeDuplicates()
            .sink { [weak self] next in self?.updateAmbient { $0.update(trace: next) } }
            .store(in: &subscriptions)
    }

    /// Published only when a day is different, so nothing is drawn again for the same timeline.
    private func updateAmbient(_ change: (inout YapAmbientTimelineSnapshot) -> Set<String>) {
        var next = ambient
        if !change(&next).isEmpty {
            ambient = next
            relate(semantics.found[.ambient])
        }
    }

    private func relate(_ found: YapSemanticSearchModel.Found?) {
        let next = found.map { YapRelatedMoment.moments(for: $0.hits, in: ambient) } ?? []
        if next != relatedMoments {
            relatedMoments = next
        }
    }

    /// The search was opened: what it needs is made ready while the first word is typed.
    func prepareAmbientSearch() {
        semantics.warmUp(.ambient)
    }

    /// Picks the day the Ambient tab shows. `nil` is today.
    func selectAmbientDay(_ key: String?) {
        guard key != ambient.selectedDay else { return }
        ambient.select(key)
    }

    /// Searches the timeline once for each change of the words, not once for each redraw.
    func searchAmbient(for query: String) {
        guard query != ambient.query else { return }
        ambient.search(for: query)
        semantics.search(.ambient, for: query)
    }

    // MARK: - Covers

    /// Works out which cover every entry shows, and has the ones that are not on this
    /// iPhone yet composed. The entries are published with what there is; they are
    /// published again as each cover is finished.
    ///
    /// A cover is composed only for the meetings the schedule wants one for: the newest
    /// ones, and the ones whose page was opened. There is room on disk for fewer covers
    /// than a library can have meetings, and composing one for each would never end.
    /// The covers composed are kept hold of on disk, so none of them is found missing
    /// on the next pass, which comes after every cover that is finished.
    ///
    /// Privacy Lock hides the photos, so a photo chosen as a cover is not shown while it
    /// is on. It also takes the moods out of what a cover is composed from: a cover made
    /// before the lock was switched on stays up as it is, and none is composed again
    /// just because of the lock.
    private func resolveCovers() {
        var resolved = uncovered
        for index in resolved.indices {
            let entry = resolved[index]
            let photos = isPrivacyLocked ? [] : (entry.uuid.flatMap { photosByMeeting[$0] } ?? [])
            resolved[index].cover = YapMeetingCover.resolve(entry: entry, choice: coverChoices[entry.id], photos: photos)
        }
        // There are a great many Ambient moments, and on the timeline each wears a
        // gradient: one gets a cover when its page is opened, and not before.
        let wanted = schedule.wanted(
            newestFirst: resolved.filter { $0.cover.source == .generated && !$0.isAmbient }.map(\.id)
        )
        covers.keep(wanted)
        let isWanted = Set(wanted)
        for index in resolved.indices where resolved[index].cover.source == .generated {
            let entry = resolved[index]
            var cover = entry.cover
            let stored = covers.storedCover(for: entry.id)
            // A meeting whose transcript has left the timeline has nothing to be
            // composed from again: the cover it has is the cover it keeps. So does an
            // older meeting nobody is looking at, until its page is opened.
            let keepsStored = isPrivacyLocked || (entry.session != nil && !entry.hasTranscript)
                || (!entry.isAmbient && !isWanted.contains(entry.id))
            if let stored, stored.variant == cover.variant, stored.signature == cover.signature || keepsStored {
                cover.signature = stored.signature
                cover.palette = stored.palette
                cover.localCoverURL = covers.coverURL(for: entry.id)
            } else if isWanted.contains(entry.id) {
                compose(cover, for: entry)
            } else if entry.isAmbient {
                cover = YapMeetingCover(source: .pending)
            }
            // Otherwise an older meeting with no cover here: its sleeve wears its
            // colors until its page is opened.
            resolved[index].cover = cover
        }
        if resolved != entries {
            entries = resolved
        }
    }

    /// A meeting's page was opened, or a moment's: it gets its cover now if it has none.
    func prepareCover(for id: String) {
        guard uncovered.contains(where: { $0.id == id }), schedule.open(id) else { return }
        resolveCovers()
    }

    private func compose(_ cover: YapMeetingCover, for entry: YapMeetingLibraryEntry) {
        guard let signature = cover.signature else { return }
        let key = "\(entry.id)|\(signature)"
        guard composing.insert(key).inserted else { return }
        let fingerprint = YapMeetingCoverFingerprint(entry: entry)
        let covers = self.covers
        // Taken now, while the meeting is known to be there: if it is deleted before
        // the cover is drawn, or while it is, the cover is not written after it.
        let token = covers.token(for: entry.id)
        // iOS does not let an app that is not in front use the GPU.
        let usesGPU = UIApplication.shared.applicationState == .active
        Task { @MainActor [weak self] in
            let made = await covers.cover(
                for: fingerprint, variant: cover.variant, usesGPU: usesGPU, token: token
            )
            guard let self else { return }
            if made != nil {
                self.resolveCovers()
                // Asked for again only if something about the meeting changes.
                self.composing.remove(key)
            } else if !covers.isCurrent(token, for: entry.id) {
                // Not a failure: the meeting was deleted. One that comes back under
                // the same name is composed for like any other.
                self.composing.remove(key)
            }
        }
    }
}
