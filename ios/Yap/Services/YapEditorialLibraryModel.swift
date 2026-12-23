import Combine
import Foundation
import UIKit
import YapCore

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
    /// The covers composed for days that have no painted one and no photo, by `yyyy-MM-dd`.
    @Published private(set) var dayCovers: [String: YapMeetingCover] = [:]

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
    /// The days of Vibes, as they are now, and the ones of them that are on a page.
    private var days: [YapVibesDay] = []
    private var shownDays = Set<String>()

    func entry(_ id: String) -> YapMeetingLibraryEntry? {
        entriesByID[id]
    }

    /// Follows the app model from now on. The values come from the publishers, not from
    /// the model: `@Published` announces a change before it is stored.
    func attach(to app: YapAppModel) {
        subscriptions.removeAll()
        let privacyLock = app.$settings.map(\.privacyLockEnabled).removeDuplicates()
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
                self.coverChoices = local.2.covers
                self.isPrivacyLocked = local.3
                self.photosByMeeting = Dictionary(grouping: photos) { $0.meetingId ?? UUID() }
                self.resolveCovers()
            }
            .store(in: &subscriptions)

        app.vibes.$snapshot.map(\.days).removeDuplicates()
            .combineLatest(privacyLock)
            .sink { [weak self] days, isLocked in
                self?.days = days
                self?.resolveDayCovers(isPrivacyLocked: isLocked)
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
                self?.updateAmbient { $0.update(days: next) }
            }
            .store(in: &subscriptions)

        app.$timelineGaps.combineLatest(privacyLock)
            .map { YapAmbientTimeline.gapsByDay($0, isPrivacyLocked: $1) }
            .removeDuplicates()
            .sink { [weak self] next in self?.updateAmbient { $0.update(gaps: next) } }
            .store(in: &subscriptions)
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

    /// Searches the timeline once for each change of the words, not once for each redraw.
    func searchAmbient(for query: String) {
        guard query != ambient.query else { return }
        ambient.search(for: query)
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
    ///
    /// An Ambient moment is sealed by the lock, and so is one the Mac's vault has locked: the
    /// cover composed for it goes in this same pass, its file and its picture in memory.
    private func resolveCovers() {
        var resolved = uncovered
        for index in resolved.indices {
            let entry = resolved[index]
            let photos = isPrivacyLocked ? [] : (entry.uuid.flatMap { photosByMeeting[$0] } ?? [])
            resolved[index].cover = YapMeetingCover.resolve(entry: entry, choice: coverChoices[entry.id], photos: photos)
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
            let keepsStored = isPrivacyLocked || (entry.session != nil && !entry.hasTranscript)
                || !isWanted.contains(entry.id)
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
        let new = Set(days.map(\.date)).subtracting(shownDays)
        guard !new.isEmpty else { return }
        shownDays.formUnion(new)
        resolveDayCovers(isPrivacyLocked: isPrivacyLocked)
    }

    /// At most thirty days, so with the covers that are kept hold of there is room for all of
    /// them on disk, and none is found missing because of another.
    ///
    /// A day's cover is made from what Vibes says of the day now. While its next one is being
    /// drawn the one before stays up, except under Privacy Lock: that one was made from what
    /// the lock has taken out of the day, and goes at once.
    private func resolveDayCovers(isPrivacyLocked: Bool) {
        var resolved: [String: YapMeetingCover] = [:]
        for day in days where day.artworkId == nil && day.localCoverFilename == nil {
            let fingerprint = YapMeetingCoverFingerprint(day: day)
            let id = fingerprint.meetingID
            let signature = YapMeetingCoverArt.signature(for: fingerprint)
            var stored = covers.storedCover(for: id)
            if let made = stored, day.isSealed || (isPrivacyLocked && made.signature != signature) {
                covers.remove(meetingID: id)
                stored = nil
            }
            guard !day.isSealed else { continue }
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
            if stored?.signature != signature, shownDays.contains(day.date) {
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
            self.resolveDayCovers(isPrivacyLocked: self.isPrivacyLocked)
        }
    }
}
