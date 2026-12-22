import Combine
import Foundation
import YapCore

/// What the Vibes tab shows: this iPhone's own turns and dictations, folded into the paired
/// Mac's Vibes when there are any, with the photos chosen as covers on their days. Rebuilt
/// whenever one of its sources changes.
@MainActor
final class YapVibesModel: ObservableObject {
    @Published private(set) var snapshot = YapVibesSnapshot(generatedAt: "")
    /// When in the week the user is at their sharpest, and how fast their words come.
    @Published private(set) var insights = YapVibesInsights.empty

    private static let insightsQueue = DispatchQueue(label: "app.yap.vibes.insights", qos: .utility)
    /// Goes up with every read, so an older one that finishes late is dropped.
    private var insightsRequest = 0
    private weak var app: YapAppModel?
    private var subscriptions = Set<AnyCancellable>()

    /// Follows the app model and the sync manager from now on.
    func attach(to app: YapAppModel) {
        self.app = app
        subscriptions.removeAll()
        // Privacy Lock and "Real-Photo Day Covers": the two settings Vibes is built from.
        let switches = app.$settings
            .map { Switches(privacyLockEnabled: $0.privacyLockEnabled, useRealPhotoDayCovers: $0.useRealPhotoDayCovers) }
            .removeDuplicates()
        // The values come from the publishers, not from the model: `@Published` announces a
        // change before it is stored. Nothing is debounced, so turning Privacy Lock on takes
        // the summaries off the screen in the same pass, and turning "Real-Photo Day Covers"
        // off takes the photos off the covers.
        Publishers.CombineLatest4(app.$turns, app.$history, app.$meetings, switches)
            .combineLatest(app.sync.$macVibes, YapVisualCaptureService.shared.$moments)
            .sink { [weak self] local, mac, photos in
                self?.rebuild(
                    mac: mac, turns: local.0, dictations: local.1, sessions: local.2, photos: photos,
                    switches: local.3
                )
            }
            .store(in: &subscriptions)
        // As above: with Privacy Lock on, the numbers are gone in the same pass.
        Publishers.CombineLatest3(
            app.$history, app.$bookmarks, app.$settings.map(\.privacyLockEnabled).removeDuplicates()
        )
        .sink { [weak self] history, bookmarks, isLocked in
            self?.rebuildInsights(dictations: history, bookmarks: bookmarks, isPrivacyLocked: isLocked)
        }
        .store(in: &subscriptions)
    }

    private func rebuildInsights(
        dictations: [YapDictationItem], bookmarks: [YapMomentBookmark], isPrivacyLocked: Bool
    ) {
        insightsRequest += 1
        guard !isPrivacyLocked else {
            if insights != .locked { insights = .locked }
            return
        }
        let request = insightsRequest
        let store = app?.store ?? .shared
        // What the keyboard timed is in files, which are not for the main thread.
        Self.insightsQueue.async { [weak self] in
            let next = YapVibesInsights.load(from: store, dictations: dictations, bookmarks: bookmarks)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.insightsRequest == request, self.insights != next else { return }
                    self.insights = next
                }
            }
        }
    }

    /// Builds again from what the app has now. For a new day: "Today" moves on at midnight
    /// without any of the sources changing.
    func refresh() {
        guard let app else { return }
        rebuildInsights(
            dictations: app.history, bookmarks: app.bookmarks, isPrivacyLocked: app.settings.privacyLockEnabled
        )
        rebuild(
            mac: app.sync.macVibes,
            turns: app.turns,
            dictations: app.history,
            sessions: app.meetings,
            photos: YapVisualCaptureService.shared.moments,
            switches: Switches(
                privacyLockEnabled: app.settings.privacyLockEnabled,
                useRealPhotoDayCovers: app.settings.useRealPhotoDayCovers
            )
        )
    }

    private struct Switches: Equatable {
        var privacyLockEnabled: Bool
        var useRealPhotoDayCovers: Bool
    }

    private func rebuild(
        mac: YapVibesSnapshot?,
        turns: [YapTranscriptTurn],
        dictations: [YapDictationItem],
        sessions: [YapMeetingSession],
        photos: [YapVisualMoment],
        switches: Switches
    ) {
        let privacyLockEnabled = switches.privacyLockEnabled
        let store = app?.store ?? .shared
        let next = YapLocalVibesBuilder.snapshot(
            mac: mac,
            turns: turns,
            dictations: dictations,
            sessions: sessions,
            visualMoments: photos,
            // The Mac's own copy of a private cover stays out of Vibes while the lock is on:
            // the ones it answered for, and the days one was sent for with no answer.
            privateCoverArtworkIDs: privacyLockEnabled ? store.privateCoverArtworkIDs() : [],
            privateCoverDays: privacyLockEnabled ? store.privateCoverDays() : [],
            // Which of the Mac's covers are copies of a photo taken here, by version, the
            // photos deleted since included. A cover the Mac painted for the same day
            // afterwards is not one of them.
            photoCoverVersions: switches.useRealPhotoDayCovers ? [] : store.photoCoverVersions(),
            privacyLockEnabled: privacyLockEnabled,
            // Off: no photo is a day's cover, here or as the Mac's copy of it.
            useRealPhotoDayCovers: switches.useRealPhotoDayCovers
        )
        // The time it was built changes every time for Vibes without a Mac; that alone is
        // not worth redrawing the page for.
        var comparable = next
        comparable.generatedAt = snapshot.generatedAt
        if comparable != snapshot {
            snapshot = next
        }
    }
}
