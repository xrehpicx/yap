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
    /// The Ambient timeline, its rows ready to draw. It has no gaps under Privacy Lock, and no days but
    /// today and the ones with a meeting. Locked until it has heard that the lock is off.
    @Published private(set) var ambient = YapAmbientTimelineSnapshot(isPrivacyLocked: true)
    /// What was shared into Yap, by its id, as the timeline shows it: under Privacy Lock the kind
    /// and the time, and nothing else.
    @Published private(set) var savedCards: [UUID: YapShareTimelineCard] = [:]
    /// The covers composed for days that have no painted one and no photo, by `yyyy-MM-dd`.
    @Published private(set) var dayCovers: [String: YapMeetingCover] = [:]

    /// The words of meetings that somebody shared.
    nonisolated static let keptMeetings = YapKeptMeetings(
        directory: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(YapKeptMeetings.directoryName, isDirectory: true),
        isLocked: { !YapSharedStore.shared.isPrivacyLockConfirmedOff() })

    /// Search by meaning, for both tabs. It has what they list, and nothing under Privacy Lock.
    private let semantics = YapSemanticSearchModel.shared
    private var subscriptions = Set<AnyCancellable>()
    private let covers = YapMeetingArtworkGenerator.shared
    /// `entries` by id. Every row and every page looks one up while it is drawn.
    private var entriesByID: [String: YapMeetingLibraryEntry] = [:]
    /// The entries as their sources give them, before their covers are worked out.
    private var uncovered: [YapMeetingLibraryEntry] = []
    private var coverChoices: [String: YapMeetingCoverChoice] = [:]
    private var photosByMeeting: [UUID: [YapVisualMoment]] = [:]
    private var isPrivacyLocked = false
    /// The covers being composed right now, by meeting and recipe.
    private var composing = Set<String>()
    /// Which meetings get a cover composed for them: the newest, the ones whose page was
    /// opened, and the Ambient moments a list shows. Never all of them.
    private var schedule = YapMeetingCoverSchedule()
    /// The days of Vibes, as they are now.
    private var days: [YapVibesDay] = []

    func entry(_ id: String) -> YapMeetingLibraryEntry? {
        entriesByID[id]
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
        let recording = app.$activeMeeting.map { $0?.id }.removeDuplicates()
        // Only the photos taken in a meeting can be its cover.
        let meetingPhotos = YapVisualCaptureService.shared.$moments
            .map { $0.filter { $0.meetingId != nil } }
            .removeDuplicates()

        // Words of a meeting that is gone, if Yap was ended between the two.
        let listed = app.meetings
        Task.detached(priority: .utility) { Self.keptMeetings.sweep(keeping: listed) }
        // Read again when a meeting comes or goes, and gone under the lock.
        let kept = app.$meetings.map { $0.filter { $0.sharedBy != nil } }.removeDuplicates { $0.map(\.id) == $1.map(\.id) }
            .combineLatest(privacyLock)
            .map { meetings, isLocked in isLocked ? [] : Self.keptMeetings.turns(of: meetings) }
        let turns = app.$turns.combineLatest(kept).map { own, shared in shared.isEmpty ? own : own + shared }
        Publishers.CombineLatest4(app.$meetings, turns, app.$meetingAnnotations, privacyLock)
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
                self.setPrivacyLocked(local.3)
                self.photosByMeeting = Dictionary(grouping: photos) { $0.meetingId ?? UUID() }
                self.resolveCovers()
            }
            .store(in: &subscriptions)

        app.vibes.$snapshot.map(\.days).removeDuplicates()
            .combineLatest(privacyLock)
            .sink { [weak self] days, isLocked in
                guard let self else { return }
                self.days = days
                self.setPrivacyLocked(isLocked)
                self.resolveDayCovers()
            }
            .store(in: &subscriptions)

        // What was shared goes by the saved settings as well: unless both say that the lock is off,
        // it is on.
        let savedLock = privacyLock.combineLatest(YapVisualCaptureService.shared.$isPrivacyLocked.removeDuplicates())
            .map { (app: $0, saved: $1) }
        savedLock.sink { [weak self] locks in
            guard let self else { return }
            var next = self.ambient
            if next.update(isPrivacyLocked: locks.app || locks.saved) { self.ambient = next }
        }
        .store(in: &subscriptions)
        Publishers.CombineLatest4(app.$turns, app.$bookmarks, YapVisualCaptureService.shared.$moments, app.$meetings)
            .combineLatest(recording, savedLock, YapShareInboxCoordinator.shared.$shelf)
            .sink { [weak self] sources, recording, locks, shelf in
                let isLocked = locks.app
                let saved = YapShareTimelineProjector.cards(
                    for: shelf.items, turns: sources.0, rationales: shelf.rationales, isPrivacyLocked: locks.app || locks.saved
                )
                self?.updateSavedCards(saved)
                let next = YapAmbientTimeline.days(
                    turns: sources.0,
                    bookmarks: sources.1,
                    visualMoments: sources.2,
                    savedItems: saved,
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

        // A moment is found by what it is tagged with too.
        YapShelfTaggerService.shared.$shelf.map { shelf in shelf.records.mapValues(\.tags.words) }
            .combineLatest(privacyLock)
            .map { $1 ? [:] : $0 }
            .removeDuplicates()
            .sink { [weak self] tags in
                // Kept also when nothing is searched for, and so no row is different.
                guard let self else { return }
                var next = self.ambient
                next.update(tags: tags)
                if next != self.ambient { self.ambient = next }
            }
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

    private func updateSavedCards(_ cards: [YapShareTimelineCard]) {
        let next = Dictionary(cards.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        if next != savedCards {
            savedCards = next
        }
    }

    /// Published only when a day is different, so nothing is drawn again for the same timeline.
    private func updateAmbient(_ change: (inout YapAmbientTimelineSnapshot) -> Set<String>) {
        var next = ambient
        if !change(&next).isEmpty {
            ambient = next
        }
    }

    /// Picks the day the Ambient tab shows. `nil` is today.
    func selectAmbientDay(_ key: String?) {
        guard key != ambient.selectedDay else { return }
        ambient.select(key)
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
    /// With Privacy Lock on no entry shows a cover, only the lock, and nothing composed is kept
    /// (`setPrivacyLocked`). Once it is off the covers are composed again.
    ///
    /// A moment the Mac's vault has locked is sealed as well: the cover composed for it goes
    /// in this same pass, its file and its picture in memory.
    private func resolveCovers() {
        var resolved = uncovered
        for index in resolved.indices {
            let entry = resolved[index]
            resolved[index].cover = YapMeetingCover.resolve(
                entry: entry, choice: coverChoices[entry.id], photos: entry.uuid.flatMap { photosByMeeting[$0] } ?? [],
                privacyLockEnabled: isPrivacyLocked
            )
        }
        for entry in resolved where entry.cover.source == .hidden {
            removeCover(ofSealed: entry.id)
        }
        // There are a great many Ambient moments, and on the timeline each wears a
        // gradient: one gets a cover when a list shows it or its page is opened, and not
        // before.
        let composable = Set(resolved.filter { $0.cover.source == .generated }.map(\.id))
        let wanted = schedule.wanted(
            newestFirst: resolved.filter { $0.cover.source == .generated && !$0.isAmbient }.map(\.id),
            moments: schedule.listedMoments.filter(composable.contains)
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
            let keepsStored = (entry.session != nil && !entry.hasTranscript) || !isWanted.contains(entry.id)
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
            entriesByID = Dictionary(resolved.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            entries = resolved
        }
    }

    /// Privacy Lock was switched on, or was on when Yap was opened: every cover composed here
    /// goes in this same turn, the files, the decoded pictures, and the ones still being
    /// drawn. None is composed while it is on, so once is enough.
    private func setPrivacyLocked(_ isLocked: Bool) {
        guard isLocked != isPrivacyLocked else { return }
        isPrivacyLocked = isLocked
        guard isLocked else { return }
        composing.removeAll()
        covers.removeAll()
    }

    /// Takes away what was composed for an entry nothing may be shown of: now, and also when
    /// it is still being drawn. Asked again on every pass, it finds nothing to do.
    private func removeCover(ofSealed id: String) {
        let drawing = composing.filter { $0.hasPrefix("\(id)|") }
        guard covers.storedCover(for: id) != nil || !drawing.isEmpty else { return }
        composing.subtract(drawing)
        covers.remove(meetingID: id)
    }

    /// A list shows these entries, in this order. The Ambient moments among them that have no
    /// painted cover get one of their own; a meeting has one coming already.
    func showCovers(forListed ids: [String]) {
        let moments = ids.filter { id in
            guard let entry = entriesByID[id] else { return false }
            return entry.isAmbient && (entry.cover.source == .pending || entry.cover.source == .generated)
        }
        guard schedule.list(moments: moments) else { return }
        resolveCovers()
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
                // Not a failure: the meeting was deleted, or sealed. One that is there
                // again, unlocked meanwhile, is composed for like any other.
                self.composing.remove(key)
                self.resolveCovers()
            }
        }
    }

    // MARK: - Covers Of Days

    /// These days are on a page. The ones with no painted cover and no photo, which is every
    /// day of an iPhone without a Mac, get a cover composed from how the day went.
    func showDayCovers(for days: [YapVibesDay]) {
        guard schedule.show(days: days.filter(Self.takesComposedCover).map(\.date)) else { return }
        resolveDayCovers()
    }

    private static func takesComposedCover(_ day: YapVibesDay) -> Bool {
        day.artworkId == nil && day.localCoverFilename == nil && !day.hidesCover
    }

    /// The days last shown get one, as many as there is room for beside the meetings, and
    /// those are kept hold of on disk: none is found missing because of another.
    ///
    /// A day's cover is made from what Vibes says of the day now. While its next one is being
    /// drawn the one before stays up. With Privacy Lock on there is none.
    private func resolveDayCovers() {
        var resolved: [String: YapMeetingCover] = [:]
        let composable = isPrivacyLocked ? [] : days.filter(Self.takesComposedCover)
        let shown = Set(schedule.shownDays)
        covers.keep(days: composable.filter { shown.contains($0.date) }.map { YapMeetingCoverFingerprint(day: $0).meetingID })
        for day in days where day.hidesCover && !isPrivacyLocked {
            let id = YapMeetingCoverFingerprint(day: day).meetingID
            if covers.storedCover(for: id) != nil { covers.remove(meetingID: id) }
        }
        for day in composable {
            let fingerprint = YapMeetingCoverFingerprint(day: day)
            let id = fingerprint.meetingID
            let signature = YapMeetingCoverArt.signature(for: fingerprint)
            let stored = covers.storedCover(for: id)
            var cover = YapMeetingCover(
                source: .generated, signature: signature,
                palette: YapMeetingCoverArt.palette(for: fingerprint).vibesPalette
            )
            if let stored {
                cover.signature = stored.signature
                cover.palette = stored.palette
                cover.localCoverURL = covers.coverURL(for: id)
            }
            resolved[day.date] = cover
            if stored?.signature != signature, shown.contains(day.date) {
                composeDay(fingerprint, signature: signature)
            }
        }
        if resolved != dayCovers {
            dayCovers = resolved
        }
    }

    private func composeDay(_ fingerprint: YapMeetingCoverFingerprint, signature: String) {
        let id = fingerprint.meetingID
        let key = "\(id)|\(signature)"
        guard composing.insert(key).inserted else { return }
        let covers = self.covers
        let token = covers.token(for: id)
        let usesGPU = UIApplication.shared.applicationState == .active
        Task { @MainActor [weak self] in
            let made = await covers.cover(for: fingerprint, variant: 0, usesGPU: usesGPU, token: token)
            guard let self else { return }
            // One that could not be drawn is not tried again until the day changes.
            guard made != nil || !covers.isCurrent(token, for: id) else { return }
            self.composing.remove(key)
            self.resolveDayCovers()
        }
    }
}
