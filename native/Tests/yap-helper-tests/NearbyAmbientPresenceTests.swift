import AppKit
import SwiftUI
import XCTest

@testable import yap_helper

final class NearbyAmbientPresenceTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private var peer: NearbyPeer {
        NearbyPeer(id: "yap-1", status: .idle, protocolVersion: CollabProtocolConstants.version,
                   displayName: "Bishal", isAmbientListening: true, ambientSessionToken: "stretch-1")
    }

    private func snapshot(_ peers: [NearbyPeer]) -> NearbySnapshot {
        NearbySnapshot(peers: peers, isBrowsing: true)
    }

    func testBrowserRestartPartialTXTAndBriefStopDoNotFlap() {
        var presence = NearbyAmbientPresence()
        let active = snapshot([peer])
        let missing = snapshot([])
        let partial = CollabDiscovery.peer(serviceName: peer.id, txt: [:], ownTokens: [])!
        var idle = peer
        idle.isAmbientListening = false
        idle.ambientSessionToken = nil
        XCTAssertGreaterThan(CollabDiscovery.quality(peer), CollabDiscovery.quality(idle))
        XCTAssertGreaterThan(CollabDiscovery.quality(idle), CollabDiscovery.quality(partial))
        XCTAssertEqual(presence.update(active, now: start), [peer])
        for (index, update) in [missing, snapshot([partial]), snapshot([idle]), active].enumerated() {
            XCTAssertEqual(presence.update(update, now: start.addingTimeInterval(Double(index + 1))), [peer])
            XCTAssertNil(presence.notice)
        }
        XCTAssertNil(presence.nextDeadline)
        var incomplete = peer
        incomplete.ambientSessionToken = nil
        incomplete.displayName = nil
        XCTAssertEqual(presence.update(snapshot([incomplete]), now: start.addingTimeInterval(10)), [peer])
    }

    func testDisappearanceExpiresIndependentlyWithoutClaimingStop() {
        var presence = NearbyAmbientPresence()
        var other = peer
        other.id = "yap-2"
        other.ambientSessionToken = "stretch-2"
        _ = presence.update(snapshot([peer, other]), now: start)
        let deadline = start.addingTimeInterval(NearbyAmbientPresence.grace)
        XCTAssertEqual(presence.update(snapshot([other]), now: start), [peer, other])
        XCTAssertEqual(presence.update(snapshot([]), now: start.addingTimeInterval(2)), [peer, other])
        XCTAssertEqual(presence.nextDeadline, deadline)
        XCTAssertEqual(presence.update(snapshot([]), now: deadline), [other])
        XCTAssertEqual(presence.update(snapshot([]), now: deadline.addingTimeInterval(2)), [])
        XCTAssertNil(presence.notice)
        XCTAssertNil(presence.nextDeadline)
    }

    func testStopNoticesExpireOnceAndCancelOnReturnOrDisable() {
        var presence = NearbyAmbientPresence()
        var idle = peer
        idle.isAmbientListening = false
        idle.ambientSessionToken = nil
        let active = snapshot([peer])
        let inactive = snapshot([idle])
        let deadline = start.addingTimeInterval(NearbyAmbientPresence.grace)
        _ = presence.update(active, now: start)
        XCTAssertEqual(presence.update(inactive, now: start), [peer])
        XCTAssertEqual(presence.update(inactive, now: deadline), [])
        XCTAssertEqual(presence.notice, NearbyAmbientStoppedNotice(displayName: "Bishal", stoppedAt: deadline))
        let dismissal = deadline.addingTimeInterval(4)
        XCTAssertEqual(presence.nextDeadline, dismissal)
        _ = presence.update(inactive, now: deadline.addingTimeInterval(3))
        XCTAssertEqual(presence.nextDeadline, dismissal)
        var returned = presence
        _ = returned.update(active, now: deadline.addingTimeInterval(3))
        XCTAssertNil(returned.notice)
        XCTAssertNil(returned.nextDeadline)
        _ = presence.update(inactive, now: dismissal)
        XCTAssertNil(presence.notice)
        XCTAssertNil(presence.nextDeadline)
        _ = returned.update(.empty, now: dismissal)
        XCTAssertNil(returned.notice)
        XCTAssertNil(returned.nextDeadline)
        _ = returned.update(active, now: dismissal)
        XCTAssertTrue(returned.update(NearbySnapshot(peers: [peer], permissionDenied: true, isBrowsing: true),
                                      now: dismissal).isEmpty)
    }

    func testTokenRotationDoesNotLeaveGhostOrInheritMute() {
        var presence = NearbyAmbientPresence()
        var rotated = peer
        rotated.id = "yap-rotated"
        _ = presence.update(snapshot([peer]), now: start)
        XCTAssertEqual(presence.update(snapshot([rotated]), now: start.addingTimeInterval(1)), [rotated])
        XCTAssertNil(presence.nextDeadline)
        XCTAssertNil(presence.notice)
    }

    func testMuteAndEraseExpiryAndNewSessionInvalidatePendingRequests() {
        var state = CollabService.PeerAmbientMuteState()
        state.reconcile(session: "a", now: start)
        state.pendingRequest = UUID()
        state.scope = .session
        state.isTalkMuteActive = true
        state.reconcile(session: "b", now: start.addingTimeInterval(1))
        XCTAssertNil(state.pendingRequest)
        XCTAssertFalse(state.isTalkMuteActive)
        XCTAssertNil(state.scope)
        XCTAssertEqual(state.firstSeenAt, start.addingTimeInterval(1))
        state.isMuted = true
        state.scope = .oneHour
        state.expiresAt = start.addingTimeInterval(3600)
        state.eraseAckAt = start
        state.reconcile(session: "b", now: start.addingTimeInterval(12))
        XCTAssertNil(state.eraseAckAt)
        XCTAssertTrue(state.isMuted)
        state.reconcile(session: "c", now: start.addingTimeInterval(32))
        XCTAssertTrue(state.isMuted)
        XCTAssertEqual(state.expiresAt, start.addingTimeInterval(3600))
        state.reconcile(session: "c", now: start.addingTimeInterval(3600))
        XCTAssertFalse(state.isMuted)
        XCTAssertNil(state.scope)
        XCTAssertEqual(state.firstSeenAt, start.addingTimeInterval(32))
        state.isTalkMuteActive = true
        state.pendingRequest = UUID()
        state.fail("offline")
        XCTAssertFalse(state.isTalkMuteActive)
        XCTAssertNil(state.pendingRequest)
    }

    func testSavedPreferenceNeedsVoiceOrLiveMonitorAndAckForCurrentSession() {
        var state = CollabService.PeerAmbientMuteState()
        state.scope = .always
        XCTAssertFalse(state.canSendMute(embedding: nil))
        XCTAssertFalse(state.canSendMute(embedding: []))
        XCTAssertTrue(state.canSendMute(embedding: [1, 0]))
        state.isTalkMuteActive = true
        XCTAssertTrue(state.canSendMute(embedding: nil))

        var listener = NearbyAmbientListener(peerId: peer.id, displayName: "Bishal", sessionToken: "a", lastSeenAt: start)
        var ack = AmbientMuteAck(listenerPeerId: "mac", sessionToken: "a", active: true)
        XCTAssertTrue(listener.confirms(ack))
        ack.active = false
        XCTAssertFalse(listener.confirms(ack))
        ack.active = true
        ack.sessionToken = "b"
        XCTAssertFalse(listener.confirms(ack))
        ack.sessionToken = ""
        XCTAssertFalse(listener.confirms(ack))
        listener.sessionToken = listener.peerId
        XCTAssertTrue(listener.confirms(ack))
    }

    func testToastMenuAndQuickCheckRequireCurrentAcknowledgedListeners() {
        var listener = NearbyAmbientListener(peerId: peer.id, displayName: "Bishal",
                                             sessionToken: "s", lastSeenAt: start)
        let prompt = NearbyAmbientToastModel.Stage.prompt(peerId: peer.id, displayName: "Bishal")
        let pending = NearbyAmbientToastModel.Stage.pending(peerId: peer.id, displayName: "Bishal")
        let confirmed = NearbyAmbientToastModel.Stage.confirmed(peerId: peer.id, displayName: "Bishal",
                                                                scope: .always, erased: false)
        XCTAssertTrue(prompt.isCurrent(in: [listener]))
        XCTAssertFalse(prompt.isCurrent(in: []))
        listener.isTalkMuteActive = true
        listener.muteScope = .always
        XCTAssertFalse(listener.isConfirmedMuted)
        XCTAssertFalse(listener.canPromptForMute)
        listener.isPendingMute = true
        let request = NearbyAmbientVoiceCheckRequest(peerIds: [peer.id], primaryDisplayName: "Bishal", scope: .always)
        XCTAssertEqual(request.deliveryStatus(in: [listener]), .pending)
        XCTAssertEqual(NearbyAmbientCopy.menuStatus(listener), "Muting…")
        XCTAssertFalse(prompt.isCurrent(in: [listener]))
        XCTAssertTrue(pending.isCurrent(in: [listener]))
        listener.isPendingMute = false
        listener.isMutedByMe = true
        XCTAssertTrue(pending.isCurrent(in: [listener]))
        XCTAssertTrue(confirmed.isCurrent(in: [listener]))
        XCTAssertEqual(request.deliveryStatus(in: [listener]), .confirmed)
        var multi = request
        multi.peerIds.append("another")
        XCTAssertEqual(multi.deliveryStatus(in: [listener]), .unconfirmed)
        listener.lastMuteError = "offline"
        XCTAssertEqual(request.deliveryStatus(in: [listener]), .unconfirmed)
        XCTAssertFalse(confirmed.isCurrent(in: [listener]))
        XCTAssertFalse(pending.isCurrent(in: [listener]))
        XCTAssertEqual(NearbyAmbientCopy.menuStatus(listener), "offline")
    }

    @MainActor
    func testSharedStoreSurvivesRestartThenClearsBadgeOnShutdown() {
        let store = AppStore(config: Config(), state: DaemonState())
        let service = CollabService(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        service.attach(store: store)
        var counts: [Int] = []
        service.onNearbyAmbientListenersChanged = { counts.append($0.count) }
        service.receiveNearbySnapshot(snapshot([peer]))
        let since = store.nearbyAmbientListeners.first?.firstSeenAt
        service.receiveNearbySnapshot(snapshot([]))
        XCTAssertEqual(store.nearbyAmbientListeners.first?.firstSeenAt, since)
        XCTAssertNil(store.recentlyStoppedAmbientListener)
        service.muteSelfFromAmbient(peerId: peer.id, scope: .session)
        XCTAssertNotNil(store.nearbyAmbientListeners.first?.lastMuteError)
        service.receiveNearbySnapshot(snapshot([peer]))
        XCTAssertEqual(store.nearbyAmbientListeners.first?.firstSeenAt, since)
        XCTAssertFalse(counts.contains(0))
        service.shutdown()
        XCTAssertEqual(counts.last, 0)
        XCTAssertNil(store.recentlyStoppedAmbientListener)
    }

    @MainActor
    func testTabSwitchDemandAndHiddenRailRecoveryInHostedWindow() throws {
        let store = AppStore(config: Config(), state: DaemonState())
        store.showOnboarding = false
        store.setPreviewAmbient(sessions: [], cues: [], loops: [], snapshot: .init(), timeline: .init())
        store.setHistory([])
        store.previewVibesReport = VibeAnalytics.buildReport(history: [], meetings: [])
        var demands: [Bool] = []
        store.onSetNearbyDemand = { if $0 == "meetings" { demands.append($1) } }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 400),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: MainWindowView(store: store))
        host.sizingOptions = []
        window.contentView = host
        defer { window.contentView = nil }
        func settle() {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.08))
            host.layoutSubtreeIfNeeded()
        }
        settle()
        XCTAssertEqual(demands, [true])
        store.selectedTab = .ambient
        settle()
        store.selectedTab = .home
        settle()
        XCTAssertEqual(demands, [true])
        for tab in [AppStore.Tab.history, .vibes, .settings] {
            store.selectedTab = tab
            settle()
        }
        XCTAssertEqual(demands, [true, false])
        store.recentlyStoppedAmbientListener = .init(displayName: "Bishal", stoppedAt: start)
        store.dismissNearbyAmbientRail()
        XCTAssertNil(store.recentlyStoppedAmbientListener)
        XCTAssertFalse(store.nearbyAmbientRailHidden)
        store.nearbyAmbientListeners = [.init(peerId: peer.id, displayName: "Bishal", sessionToken: "a", lastSeenAt: start)]
        store.dismissNearbyAmbientRail()
        XCTAssertTrue(store.nearbyAmbientRailHidden)
        store.revealNearbyAmbientRail()
        settle()
        XCTAssertFalse(store.nearbyAmbientRailHidden)
        XCTAssertEqual(store.selectedTab, .ambient)
        XCTAssertEqual(demands, [true, false, true])
        window.contentView = nil
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        XCTAssertEqual(demands.last, false)
        store.releaseWindowTransientCaches()
        let reopened = NSHostingView(rootView: MainWindowView(store: store))
        reopened.sizingOptions = []
        window.contentView = reopened
        reopened.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(demands, [true, false, true, false, true])
        XCTAssertEqual(store.selectedTab, .ambient)
        XCTAssertEqual(store.nearbyAmbientListeners.first?.displayName, "Bishal")
    }
}
