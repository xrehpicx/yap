import Foundation
@preconcurrency import UserNotifications
import XCTest

@testable import yap_helper

final class UpdaterTests: XCTestCase {
    // MARK: - SemVer

    func testSemVerParsesPlainAndPrefixedVersions() throws {
        let plain = try XCTUnwrap(SemVer("0.1.3"))
        XCTAssertEqual([plain.major, plain.minor, plain.patch], [0, 1, 3])
        XCTAssertNil(plain.prerelease)
        XCTAssertEqual(SemVer("v0.1.3"), plain)
        XCTAssertEqual(SemVer("V0.1.3"), plain)
        XCTAssertEqual(SemVer("  v0.1.3\n"), plain)
        XCTAssertEqual(SemVer("1.2"), SemVer("1.2.0"), "a missing patch is zero")
        XCTAssertEqual(SemVer("1.2.3+build.7"), SemVer("1.2.3"), "build metadata is ignored")
        XCTAssertEqual(SemVer("10.20.30")?.description, "10.20.30")
    }

    func testSemVerPrerelease() throws {
        let beta = try XCTUnwrap(SemVer("v1.0.0-beta.2"))
        XCTAssertEqual(beta.prerelease, "beta.2")
        XCTAssertEqual(beta.description, "1.0.0-beta.2")
        XCTAssertNil(SemVer("1.0.0-")?.prerelease, "an empty prerelease is no prerelease")
    }

    func testSemVerOrdering() throws {
        func v(_ s: String) -> SemVer { SemVer(s)! }
        XCTAssertLessThan(v("0.1.3"), v("0.1.4"))
        XCTAssertLessThan(v("0.1.9"), v("0.1.10"), "numeric, not lexical")
        XCTAssertLessThan(v("0.9.9"), v("0.10.0"))
        XCTAssertLessThan(v("0.99.99"), v("1.0.0"))
        XCTAssertLessThan(v("1.0.0-beta"), v("1.0.0"), "a prerelease comes before its release")
        XCTAssertFalse(v("1.0.0") < v("1.0.0-beta"))
        XCTAssertLessThan(v("1.0.0-alpha"), v("1.0.0-beta"))
        XCTAssertLessThan(v("1.0.0-beta.2"), v("1.0.0-beta.10"))
        XCTAssertLessThan(v("1.0.0-rc.1"), v("1.0.1-alpha"))
        XCTAssertFalse(v("1.0.0") < v("1.0.0"))
        XCTAssertGreaterThan(v("v0.2.0"), v("0.1.99"))
    }

    func testSemVerRejectsInvalidStrings() {
        for raw in ["", "v", " ", "1", "v1", "abc", "1.x.0", "1.2.x", "1.2.3.4", "1..3", ".1.2", "1.2.", "-1.0.0", "+1.0.0", "1.-2.0", "latest", "v 1.2.3", "１.２.３"] {
            XCTAssertNil(SemVer(raw), "\"\(raw)\" should not parse")
        }
    }

    // MARK: - GitHub releases

    func testParsesANormalRelease() throws {
        let release = try XCTUnwrap(UpdateParser.parseGitHubRelease(Self.releaseJSON()))
        XCTAssertEqual(release.version, SemVer("0.1.4"))
        XCTAssertEqual(release.tagName, "v0.1.4")
        XCTAssertEqual(release.displayVersion, "v0.1.4")
        XCTAssertEqual(release.releaseNotes, "Faster formatting.")
        XCTAssertEqual(release.releaseURL.absoluteString, "https://github.com/xrehpicx/yap/releases/tag/v0.1.4")
        XCTAssertEqual(release.dmgName, "Yap-0.1.4-arm64.dmg")
        XCTAssertEqual(
            release.dmgURL.absoluteString, "https://github.com/xrehpicx/yap/releases/download/v0.1.4/Yap-0.1.4-arm64.dmg")
        XCTAssertEqual(release.dmgSHA256, String(repeating: "ab", count: 32))
        XCTAssertEqual(
            release.checksumURL?.absoluteString, "https://github.com/xrehpicx/yap/releases/download/v0.1.4/SHA256SUMS.txt")
    }

    func testPrefersTheArm64DiskImage() throws {
        let json = Self.releaseJSON(assets: [
            Self.asset("Yap-0.1.4-x86_64.dmg"),
            Self.asset("Yap-0.1.4-arm64.dmg"),
            Self.asset("SHA256SUMS.txt"),
        ])
        XCTAssertEqual(UpdateParser.parseGitHubRelease(json)?.dmgName, "Yap-0.1.4-arm64.dmg")
    }

    func testFallsBackToAnyDiskImage() throws {
        let json = Self.releaseJSON(assets: [Self.asset("notes.txt"), Self.asset("Yap-0.1.4.DMG")])
        let release = try XCTUnwrap(UpdateParser.parseGitHubRelease(json))
        XCTAssertEqual(release.dmgName, "Yap-0.1.4.DMG")
        XCTAssertNil(release.checksumURL)
        XCTAssertNil(release.dmgSHA256)
    }

    func testFindsTheChecksumFile() throws {
        let sums = Self.releaseJSON(assets: [Self.asset("Yap-0.1.4-arm64.dmg"), Self.asset("sha256sums.TXT")])
        XCTAssertEqual(UpdateParser.parseGitHubRelease(sums)?.checksumURL?.lastPathComponent, "sha256sums.TXT")

        let sidecar = Self.releaseJSON(assets: [Self.asset("Yap-0.1.4-arm64.dmg"), Self.asset("Yap-0.1.4-arm64.dmg.sha256")])
        XCTAssertEqual(UpdateParser.parseGitHubRelease(sidecar)?.checksumURL?.lastPathComponent, "Yap-0.1.4-arm64.dmg.sha256")

        // A checksum for some other file is no use.
        let unrelated = Self.releaseJSON(assets: [Self.asset("Yap-0.1.4-arm64.dmg"), Self.asset("other.zip.sha256")])
        XCTAssertNil(UpdateParser.parseGitHubRelease(unrelated)?.checksumURL)
    }

    func testIgnoresDraftsAndPrereleases() {
        XCTAssertNil(UpdateParser.parseGitHubRelease(Self.releaseJSON(draft: true)))
        XCTAssertNil(UpdateParser.parseGitHubRelease(Self.releaseJSON(prerelease: true)))
        XCTAssertNotNil(UpdateParser.parseGitHubRelease(Self.releaseJSON(draft: false, prerelease: false)))
    }

    func testIgnoresReleasesWithoutADiskImage() {
        XCTAssertNil(UpdateParser.parseGitHubRelease(Self.releaseJSON(assets: [])))
        XCTAssertNil(UpdateParser.parseGitHubRelease(Self.releaseJSON(assets: [Self.asset("Yap-0.1.4.zip"), Self.asset("SHA256SUMS.txt")])))
    }

    func testIgnoresBadTagsInsecureURLsAndJunk() {
        XCTAssertNil(UpdateParser.parseGitHubRelease(Self.releaseJSON(tag: "nightly")))
        XCTAssertNil(
            UpdateParser.parseGitHubRelease(
                Self.releaseJSON(assets: [Self.asset("Yap-0.1.4-arm64.dmg", url: "http://example.com/Yap-0.1.4-arm64.dmg")])))
        XCTAssertNil(UpdateParser.parseGitHubRelease(Data("not json".utf8)))
        XCTAssertNil(UpdateParser.parseGitHubRelease(Data(#"{"message": "Not Found"}"#.utf8)))
    }

    func testParsesTheLiveReleaseShape() throws {
        // Trimmed from the real v0.1.3 response, including fields Yap does not read.
        let json = """
            {"url":"https://api.github.com/repos/xrehpicx/yap/releases/1","tag_name":"v0.1.3","name":"v0.1.3",
             "draft":false,"prerelease":false,"html_url":"https://github.com/xrehpicx/yap/releases/tag/v0.1.3","body":null,
             "assets":[{"name":"SHA256SUMS.txt","size":86,"digest":"sha256:f4d3051512ce5b29b5cf70d6bff6f6596e626cd8d14ccbdc1e353f0e687f723b",
                        "browser_download_url":"https://github.com/xrehpicx/yap/releases/download/v0.1.3/SHA256SUMS.txt"},
                       {"name":"Yap-0.1.3-arm64.dmg","size":73010658,"digest":"sha256:727a1d140d3f537d0fe36557ecfdddfb82e2fbb5a99833566fe555cb237eb242",
                        "browser_download_url":"https://github.com/xrehpicx/yap/releases/download/v0.1.3/Yap-0.1.3-arm64.dmg"}]}
            """
        let release = try XCTUnwrap(UpdateParser.parseGitHubRelease(Data(json.utf8)))
        XCTAssertEqual(release.version, SemVer("0.1.3"))
        XCTAssertEqual(release.releaseNotes, "")
        XCTAssertEqual(release.dmgSHA256, "727a1d140d3f537d0fe36557ecfdddfb82e2fbb5a99833566fe555cb237eb242")
    }

    func testParsesAssetDigests() {
        let hex = String(repeating: "0f", count: 32)
        XCTAssertEqual(UpdateParser.parseDigest("sha256:\(hex)"), hex)
        XCTAssertEqual(UpdateParser.parseDigest("SHA256:\(hex.uppercased())"), hex)
        XCTAssertNil(UpdateParser.parseDigest("sha512:\(hex)"))
        XCTAssertNil(UpdateParser.parseDigest("sha256:abc"))
        XCTAssertNil(UpdateParser.parseDigest(hex))
    }

    // MARK: - SHA256SUMS

    private let digest = "727a1d140d3f537d0fe36557ecfdddfb82e2fbb5a99833566fe555cb237eb242"

    func testParsesStandardChecksumLines() {
        let sums = """
            \(String(repeating: "1", count: 64))  Yap-0.1.3-x86_64.dmg
            \(digest)  Yap-0.1.3-arm64.dmg

            """
        XCTAssertEqual(UpdateParser.parseSHA256(sums, forAsset: "Yap-0.1.3-arm64.dmg"), digest)
        XCTAssertEqual(UpdateParser.parseSHA256("\(digest.uppercased())  Yap-0.1.3-arm64.dmg", forAsset: "Yap-0.1.3-arm64.dmg"), digest)
        XCTAssertEqual(UpdateParser.parseSHA256("\(digest)  dist/Yap-0.1.3-arm64.dmg\r\n", forAsset: "Yap-0.1.3-arm64.dmg"), digest)
    }

    func testParsesBinaryModeChecksumLines() {
        XCTAssertEqual(UpdateParser.parseSHA256("\(digest) *Yap-0.1.3-arm64.dmg", forAsset: "Yap-0.1.3-arm64.dmg"), digest)
    }

    func testIgnoresChecksumsForOtherFiles() {
        XCTAssertNil(UpdateParser.parseSHA256("\(digest)  Yap-0.1.2-arm64.dmg", forAsset: "Yap-0.1.3-arm64.dmg"))
        XCTAssertNil(UpdateParser.parseSHA256("\(digest)  yap-0.1.3-arm64.dmg", forAsset: "Yap-0.1.3-arm64.dmg"))
        XCTAssertNil(UpdateParser.parseSHA256("", forAsset: "Yap-0.1.3-arm64.dmg"))
    }

    func testRejectsMalformedHashes() {
        XCTAssertNil(UpdateParser.parseSHA256("\(digest.dropLast())  Yap-0.1.3-arm64.dmg", forAsset: "Yap-0.1.3-arm64.dmg"))
        XCTAssertNil(UpdateParser.parseSHA256("\(digest)0  Yap-0.1.3-arm64.dmg", forAsset: "Yap-0.1.3-arm64.dmg"))
        let notHex = String(repeating: "g", count: 64)
        XCTAssertNil(UpdateParser.parseSHA256("\(notHex)  Yap-0.1.3-arm64.dmg", forAsset: "Yap-0.1.3-arm64.dmg"))
    }

    func testAcceptsABareHashFile() {
        XCTAssertEqual(UpdateParser.parseSHA256("\(digest)\n", forAsset: "Yap-0.1.3-arm64.dmg"), digest)
    }

    func testHashesFilesInChunks() throws {
        let file = try temporaryDirectory().appendingPathComponent("abc.bin")
        try Data("abc".utf8).write(to: file)
        XCTAssertEqual(try Updater.sha256Hex(of: file), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")

        let big = file.deletingLastPathComponent().appendingPathComponent("big.bin")
        try Data(repeating: 0x61, count: 3 << 20).write(to: big)
        XCTAssertEqual(try Updater.sha256Hex(of: big).count, 64)
    }

    // MARK: - Status

    func testStatusExposesTheReleaseOnOffer() {
        let release = Self.sampleRelease()
        XCTAssertNil(UpdateStatus.idle.availableRelease)
        XCTAssertNil(UpdateStatus.upToDate(checkedAt: Date()).availableRelease)
        XCTAssertNil(UpdateStatus.failed("offline", release: nil).availableRelease)
        for status: UpdateStatus in [
            .available(release), .downloading(release, progress: 0.5), .installing(release), .waitingForIdle(release),
            .failed("disk full", release: release),
        ] {
            XCTAssertEqual(status.availableRelease, release)
        }
        XCTAssertTrue(UpdateStatus.checking.isBusy)
        XCTAssertTrue(UpdateStatus.downloading(release, progress: 0).isBusy)
        XCTAssertTrue(UpdateStatus.installing(release).isBusy)
        XCTAssertFalse(UpdateStatus.available(release).isBusy)
        XCTAssertFalse(UpdateStatus.waitingForIdle(release).isBusy, "a staged update can still be restarted into")
    }

    @MainActor
    func testUpdateCopyAndActionsFollowTheStatus() {
        let store = AppStore(config: Config(), state: DaemonState())
        let saved = store.dismissedUpdateTag
        defer { store.dismissedUpdateTag = saved }
        store.dismissedUpdateTag = nil
        let release = Self.sampleRelease()

        store.updateStatus = .idle
        XCTAssertEqual(store.updatePrimaryAction, .check)
        XCTAssertFalse(store.showsUpdateBanner)

        store.updateStatus = .available(release)
        XCTAssertEqual(store.updateHeadline, "Yap v0.1.4 is available")
        XCTAssertEqual(store.updatePrimaryAction, .install)
        XCTAssertTrue(store.showsUpdateBanner)

        store.updateStatus = .downloading(release, progress: 0.423)
        XCTAssertEqual(store.updateHeadline, "Downloading v0.1.4… 42%")
        XCTAssertNil(store.updatePrimaryAction)

        store.updateStatus = .waitingForIdle(release)
        XCTAssertEqual(store.updatePrimaryAction, .restart)
        XCTAssertEqual(store.updateHeadline, "Yap v0.1.4 is ready to install")
        store.isTranscribing = true
        XCTAssertEqual(store.updateHeadline, "Waiting to finish dictating…")
        store.isTranscribing = false
        store.isRecordingMeeting = true
        XCTAssertEqual(store.updateHeadline, "Finish your recording to restart")
        store.isRecordingMeeting = false

        store.updateStatus = .failed("Offline.", release: release)
        XCTAssertEqual(store.updatePrimaryAction, .retry)
        store.updateStatus = .failed("Offline.", release: nil)
        XCTAssertEqual(store.updatePrimaryAction, .check)
        XCTAssertFalse(store.showsUpdateBanner)

        // Closing the banner hides it for this release only.
        store.updateStatus = .available(release)
        store.dismissUpdateBanner()
        XCTAssertEqual(store.dismissedUpdateTag, "v0.1.4")
        XCTAssertFalse(store.showsUpdateBanner)
        store.updateStatus = .available(Self.sampleRelease(tag: "v0.1.5"))
        XCTAssertTrue(store.showsUpdateBanner)

        store.revealUpdates()
        XCTAssertNil(store.dismissedUpdateTag)
        XCTAssertEqual(store.selectedTab, .settings)
        XCTAssertTrue(store.focusUpdatesPending)
    }

    @MainActor
    func testUpdaterStaysQuietOutsideAnAppBundle() {
        // `swift test` is not Yap.app: no notifications, timers, or installs.
        let updater = Updater()
        var changes: [UpdateStatus] = []
        updater.onStatusChange = { changes.append($0) }
        updater.start(checkForUpdates: true, autoUpdate: true)
        updater.updatePreferences(checkForUpdates: false, autoUpdate: false)
        updater.notifyIdle()
        updater.installOnQuitIfReady()
        XCTAssertEqual(updater.status, .idle)
        XCTAssertTrue(changes.isEmpty)
    }

    // MARK: - Handoff gating & Restart Now

    @MainActor
    func testAutoHandoffDefersWhenAmbientIsActive() throws {
        let updater = Updater()
        let staged = try makeDummyStagedUpdate()
        var ambientAllowsAutoUpdate = false
        var launched: [(relaunch: Bool, background: Bool)] = []
        var terminated = 0

        updater.canAutoInstallNow = { ambientAllowsAutoUpdate }
        updater.canManualInstallNow = { true }
        updater.secondsSinceLastInput = { Updater.quietPeriod + 10 }
        updater.swapLauncher = { _, _, relaunch, background in
            launched.append((relaunch, background))
        }
        updater.terminateApp = { terminated += 1 }
        updater.stageForTesting(staged, autoUpdate: true)

        XCTAssertFalse(updater.attemptHandoff(), "automatic install must defer while Ambient is active")
        XCTAssertTrue(launched.isEmpty)
        XCTAssertEqual(terminated, 0)
        XCTAssertEqual(updater.status, .waitingForIdle(staged.release))

        ambientAllowsAutoUpdate = true
        XCTAssertTrue(updater.attemptHandoff(), "automatic install should proceed once Ambient is idle")
        XCTAssertEqual(launched.count, 1)
        XCTAssertEqual(launched.first?.relaunch, true)
        XCTAssertEqual(launched.first?.background, true)
        XCTAssertEqual(terminated, 1)
    }

    @MainActor
    func testManualRestartProceedsImmediatelyEvenWhenAmbientIsActive() throws {
        let updater = Updater()
        let staged = try makeDummyStagedUpdate()
        var launched: [(relaunch: Bool, background: Bool)] = []
        var terminated = 0

        // Ambient active (auto blocked) and user actively typing (quietPeriod not met).
        updater.canAutoInstallNow = { false }
        updater.canManualInstallNow = { true }
        updater.secondsSinceLastInput = { 0 }
        updater.swapLauncher = { _, _, relaunch, background in
            launched.append((relaunch, background))
        }
        updater.terminateApp = { terminated += 1 }
        updater.stageForTesting(staged, autoUpdate: true)

        // Background auto handoff still defers.
        XCTAssertFalse(updater.attemptHandoff())
        XCTAssertTrue(launched.isEmpty)

        // Explicit user "Restart Now" proceeds immediately without being vetoed by Ambient.
        updater.installAvailableUpdate()
        XCTAssertEqual(launched.count, 1)
        XCTAssertEqual(launched.first?.relaunch, true)
        XCTAssertEqual(launched.first?.background, false)
        XCTAssertEqual(terminated, 1)
        XCTAssertNil(updater.blockedRestartNotice)
    }

    @MainActor
    func testManualRestartDefersWithNoticeDuringManualMeetingRecording() throws {
        let updater = Updater()
        let staged = try makeDummyStagedUpdate()
        var meetingRecording = true
        var launched: [(relaunch: Bool, background: Bool)] = []
        var blockedNotices: [String] = []
        var terminated = 0

        updater.canAutoInstallNow = { false }
        updater.canManualInstallNow = { !meetingRecording }
        updater.onManualInstallBlocked = { blockedNotices.append($0) }
        updater.secondsSinceLastInput = { 0 }
        updater.swapLauncher = { _, _, relaunch, background in
            launched.append((relaunch, background))
        }
        updater.terminateApp = { terminated += 1 }
        updater.stageForTesting(staged, autoUpdate: true)

        updater.installAvailableUpdate()
        XCTAssertTrue(launched.isEmpty, "manual restart must defer while an explicit meeting recording is active")
        XCTAssertEqual(terminated, 0)
        XCTAssertEqual(updater.status, .waitingForIdle(staged.release))
        XCTAssertEqual(updater.blockedRestartNotice, Updater.blockedByRecordingNotice)
        XCTAssertEqual(blockedNotices, [Updater.blockedByRecordingNotice])

        // Once the manual meeting stops (even if Ambient is still active), the pending manual restart proceeds.
        meetingRecording = false
        XCTAssertTrue(updater.attemptHandoff())
        XCTAssertEqual(launched.count, 1)
        XCTAssertEqual(launched.first?.relaunch, true)
        XCTAssertEqual(launched.first?.background, false)
        XCTAssertEqual(terminated, 1)
        XCTAssertNil(updater.blockedRestartNotice)
    }

    @MainActor
    func testNotificationRestartNowActionTriggersInstallImmediately() throws {
        let category = Updater.updateReadyNotificationCategory()
        XCTAssertEqual(category.identifier, Updater.updateReadyCategoryIdentifier)
        XCTAssertEqual(category.actions.map(\.identifier), [Updater.restartNowActionIdentifier])
        XCTAssertEqual(category.actions.map(\.title), ["Restart Now"])

        let updater = Updater()
        let staged = try makeDummyStagedUpdate()
        var openedUI = 0
        var launched: [(relaunch: Bool, background: Bool)] = []
        var terminated = 0

        updater.onOpenUpdateUI = { openedUI += 1 }
        updater.canAutoInstallNow = { false }
        updater.canManualInstallNow = { true }
        updater.swapLauncher = { _, _, relaunch, background in
            launched.append((relaunch, background))
        }
        updater.terminateApp = { terminated += 1 }
        updater.stageForTesting(staged, autoUpdate: true)

        // Dismissing the notification does nothing.
        XCTAssertFalse(updater.handleNotificationAction(UNNotificationDismissActionIdentifier))
        XCTAssertEqual(openedUI, 0)
        XCTAssertTrue(launched.isEmpty)

        // Clicking the notification body opens the Updates UI without restarting.
        XCTAssertTrue(updater.handleNotificationAction(UNNotificationDefaultActionIdentifier))
        XCTAssertEqual(openedUI, 1)
        XCTAssertTrue(launched.isEmpty)

        // Clicking the "Restart Now" notification action invokes installAvailableUpdate() immediately.
        XCTAssertTrue(updater.handleNotificationAction(Updater.restartNowActionIdentifier))
        XCTAssertEqual(openedUI, 1)
        XCTAssertEqual(launched.count, 1)
        XCTAssertEqual(launched.first?.relaunch, true)
        XCTAssertEqual(launched.first?.background, false)
        XCTAssertEqual(terminated, 1)
    }

    // MARK: - Asked for from an iPhone

    @MainActor
    private func settle(_ updater: Updater, _ done: @MainActor () -> Bool) async throws {
        for _ in 0..<500 where !done() { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(done(), "\(updater.status)")
    }

    @MainActor
    func testAskingChecksAndThenInstallsInOneGo() async throws {
        let updater = Updater()
        var seen: [UpdateStatus] = []
        updater.onStatusChange = { seen.append($0) }
        updater.fetchRelease = { _ in Self.sampleRelease(tag: "v99.0.0") }
        updater.checkAndInstall(remotely: true)
        XCTAssertEqual(updater.status, .checking)
        XCTAssertEqual(updater.report(peer: .current(role: .mac, appVersion: "0.1.90")).status, .checking)
        // Under `swift test` there is no Yap.app to replace, which is as far as an install gets.
        try await settle(updater) { if case .failed = updater.status { true } else { false } }
        XCTAssertTrue(seen.contains(.available(Self.sampleRelease(tag: "v99.0.0"))))
    }

    @MainActor
    func testAskingWithNothingNewerInstallsNothing() async throws {
        let updater = Updater()
        updater.fetchRelease = { _ in Self.sampleRelease(tag: "v0.0.1") }
        updater.checkAndInstall(remotely: true)
        try await settle(updater) { !updater.status.isBusy }
        guard case .upToDate = updater.status else { return XCTFail("\(updater.status)") }
        // Nor does the next check, which nobody asked to install anything from.
        updater.fetchRelease = { _ in Self.sampleRelease(tag: "v99.0.0") }
        updater.checkNow(userInitiated: true)
        try await settle(updater) { !updater.status.isBusy }
        XCTAssertEqual(updater.status, .available(Self.sampleRelease(tag: "v99.0.0")))
    }

    @MainActor
    func testAStagedUpdateWaitsForTheMeetingAndForTheAnswerToGoOut() async throws {
        let updater = Updater()
        let staged = try makeDummyStagedUpdate()
        var launched: [Bool] = []
        var terminated = 0
        var isRecording = true
        updater.canManualInstallNow = { !isRecording }
        updater.swapLauncher = { _, _, _, background in launched.append(background) }
        updater.terminateApp = { terminated += 1 }
        updater.stageForTesting(staged, autoUpdate: false)

        updater.checkAndInstall(remotely: true)
        XCTAssertEqual(terminated, 0, "whoever asked hears back first")
        XCTAssertEqual(updater.report(peer: .current(role: .mac, appVersion: "0")).status, .readyToInstall)
        try await settle(updater) { updater.blockedRestartNotice != nil }
        XCTAssertEqual(terminated, 0)
        isRecording = false
        XCTAssertTrue(updater.attemptHandoff())
        XCTAssertEqual(launched, [true], "nobody is at the Mac: it comes back without a window")
    }

    /// An error can have a folder's name in it, and what the Mac is doing is nobody's business.
    @MainActor
    func testWhatAnIPhoneIsToldHasNoPathInIt() async throws {
        struct Leaky: LocalizedError { var errorDescription: String? { "Can’t write /Users/raj/Secret" } }
        let updater = Updater()
        updater.fetchRelease = { _ in throw Leaky() }
        updater.checkAndInstall(remotely: true)
        try await settle(updater) { !updater.status.isBusy }
        XCTAssertEqual(updater.status, .failed("Can’t write /Users/raj/Secret", release: nil))
        let report = updater.report(peer: .current(role: .mac, appVersion: "0.1.90"))
        XCTAssertEqual(report.status, .failed)
        let sent = String(decoding: try JSONEncoder().encode(report), as: UTF8.self)
        XCTAssertFalse(sent.contains("raj"))
        XCTAssertFalse(sent.contains("Users"))
    }

    private func makeDummyStagedUpdate() throws -> StagedUpdate {
        let root = try temporaryDirectory()
        return StagedUpdate(
            release: Self.sampleRelease(tag: "v0.1.5"),
            stagedApp: root.appendingPathComponent(".Yap-update-test.app", isDirectory: true),
            targetApp: root.appendingPathComponent("Yap.app", isDirectory: true),
            workDir: root.appendingPathComponent("work", isDirectory: true))
    }

    // MARK: - Signatures

    func testSigningRequirementPinsTheTeamWhenThereIsOne() {
        XCTAssertEqual(
            Updater.signingRequirement(bundleID: "com.yap-dictate.app", team: "R9QFK9NM3Y"),
            #"anchor apple generic and identifier "com.yap-dictate.app" and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13] and certificate leaf[subject.OU] = "R9QFK9NM3Y""#)
        XCTAssertEqual(
            Updater.signingRequirement(bundleID: "com.yap-dictate.app", team: "R9QFK9NM3Y", notarized: true),
            #"anchor apple generic and identifier "com.yap-dictate.app" and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13] and certificate leaf[subject.OU] = "R9QFK9NM3Y" and notarized"#)
        XCTAssertEqual(
            Updater.signingRequirement(bundleID: "com.yap-dictate.app", team: nil),
            #"anchor apple generic and identifier "com.yap-dictate.app""#)
    }

    func testVerifiesSignaturesAgainstARequirement() throws {
        let calculator = URL(fileURLWithPath: "/System/Applications/Calculator.app")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: calculator.path))
        XCTAssertNoThrow(try Updater.verifySignature(of: calculator, requirement: #"anchor apple and identifier "com.apple.calculator""#))
        XCTAssertThrowsError(try Updater.verifySignature(of: calculator, requirement: #"identifier "com.yap-dictate.app""#))
        XCTAssertThrowsError(
            try Updater.verifySignature(of: calculator, requirement: #"anchor apple generic and certificate leaf[subject.OU] = "XXXXXXXXXX""#))

        // An unsigned folder that merely looks like an app fails too.
        let fake = try temporaryDirectory().appendingPathComponent("Fake.app/Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: fake, withIntermediateDirectories: true)
        XCTAssertThrowsError(try Updater.verifySignature(of: fake.deletingLastPathComponent(), requirement: "anchor apple generic"))
    }

    func testFindsYapInTheDiskImage() throws {
        let root = try temporaryDirectory()
        XCTAssertNil(Updater.findApp(in: root, bundleID: "com.yap-dictate.app"))
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Yap.app"), withIntermediateDirectories: true)
        XCTAssertEqual(Updater.findApp(in: root, bundleID: "com.yap-dictate.app")?.lastPathComponent, "Yap.app")
    }

    /// The whole install against a real release: download, checksum, mount, stage, signature,
    /// swap. Downloads ~70 MB, so it only runs with YAP_UPDATER_E2E=1.
    func testInstallsARealReleaseEndToEnd() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["YAP_UPDATER_E2E"] == "1", "set YAP_UPDATER_E2E=1 to run")
        let installed = URL(fileURLWithPath: "/Applications/Yap.app")
        let team = Updater.teamIdentifier(of: installed)

        var request = URLRequest(url: URL(string: "https://api.github.com/repos/xrehpicx/yap/releases/tags/v0.1.3")!)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (json, _) = try await URLSession.shared.data(for: request)
        let release = try XCTUnwrap(UpdateParser.parseGitHubRelease(json))
        let expected = try XCTUnwrap(release.dmgSHA256, "GitHub publishes asset digests")

        let root = try temporaryDirectory().appendingPathComponent("Fake Applications", isDirectory: true)
        let workDir = root.deletingLastPathComponent().appendingPathComponent("work", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        // The "running" app: a copy of whatever is installed, so the team check has something to match.
        let target = root.appendingPathComponent("Yap.app")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let copy = Process()
        copy.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        copy.arguments = [installed.path, target.path]
        try copy.run()
        copy.waitUntilExit()

        let (downloaded, _) = try await URLSession.shared.download(from: release.dmgURL)
        let dmg = workDir.appendingPathComponent("Yap-update.dmg")
        try FileManager.default.moveItem(at: downloaded, to: dmg)

        // A wrong checksum stops it before anything is mounted or copied.
        XCTAssertThrowsError(
            try Updater.verifyAndStage(
                dmg: dmg, expectedSHA256: String(repeating: "0", count: 64), release: release, targetApp: target,
                currentVersion: SemVer("0.1.2")!, bundleID: "com.yap-dictate.app", workDir: workDir)
        ) { XCTAssertEqual($0 as? UpdateError, .checksumMismatch) }
        // Never a downgrade, or a reinstall of the same version.
        XCTAssertThrowsError(
            try Updater.verifyAndStage(
                dmg: dmg, expectedSHA256: expected, release: release, targetApp: target,
                currentVersion: SemVer("0.1.3")!, bundleID: "com.yap-dictate.app", workDir: workDir))

        let staged = try Updater.verifyAndStage(
            dmg: dmg, expectedSHA256: expected, release: release, targetApp: target,
            currentVersion: SemVer("0.1.2")!, bundleID: "com.yap-dictate.app", workDir: workDir)
        XCTAssertTrue(staged.stagedApp.lastPathComponent.hasPrefix(".Yap-update-"))
        XCTAssertEqual(staged.stagedApp.deletingLastPathComponent(), root, "staged beside the app, so the swap is a rename")
        XCTAssertEqual(Updater.teamIdentifier(of: staged.stagedApp), team)

        // Swap it in, as if Yap had just quit.
        let exited = Process()
        exited.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try exited.run()
        exited.waitUntilExit()
        try Updater.launchSwapHelper(staged, pid: exited.processIdentifier, relaunch: false, background: true)
        for _ in 0..<100 where FileManager.default.fileExists(atPath: workDir.path) {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let info = try XCTUnwrap(NSDictionary(contentsOf: target.appendingPathComponent("Contents/Info.plist")))
        XCTAssertEqual(info["CFBundleShortVersionString"] as? String, "0.1.3")
        XCTAssertNoThrow(
            try Updater.verifySignature(
                of: target, requirement: Updater.signingRequirement(bundleID: "com.yap-dictate.app", team: team)))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix(".Yap-") }
        XCTAssertEqual(leftovers, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: workDir.path))
    }

    // MARK: - Swap

    func testSwapScriptReplacesTheAppInPathsWithSpaces() throws {
        let fixture = try SwapFixture(in: temporaryDirectory().appendingPathComponent("My Apps (test)", isDirectory: true))
        let status = try fixture.run()
        XCTAssertEqual(status, 0)
        XCTAssertEqual(try fixture.targetMarker(), "new")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.staged.path), "the staged copy was moved into place")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.backup.path), "the old app is gone")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.workDir.path), "the work folder is cleaned up")
    }

    func testSwapScriptPutsTheOldAppBackWhenTheSwapFails() throws {
        let fixture = try SwapFixture(in: temporaryDirectory().appendingPathComponent("Apps With Spaces", isDirectory: true))
        try FileManager.default.removeItem(at: fixture.staged)
        let status = try fixture.run()
        XCTAssertEqual(status, 1)
        XCTAssertEqual(try fixture.targetMarker(), "old", "Yap is still where it was")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.backup.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.workDir.path))
    }

    // MARK: - Config

    func testConfigWithoutUpdateKeysUsesTheDefaults() throws {
        let config = try JSONDecoder().decode(Config.self, from: Data(#"{"hotkey": "right_option", "format": false}"#.utf8))
        XCTAssertTrue(config.checkForUpdates, "checks are on by default")
        XCTAssertTrue(config.autoUpdate, "auto-install updates is on by default")
        XCTAssertEqual(config.hotkey, "right_option")
        XCTAssertFalse(config.format)

        let empty = try JSONDecoder().decode(Config.self, from: Data("{}".utf8))
        XCTAssertTrue(empty.checkForUpdates)
        XCTAssertTrue(empty.autoUpdate)
    }

    func testConfigUpdateKeysRoundTrip() throws {
        let decoded = try JSONDecoder().decode(Config.self, from: Data(#"{"checkForUpdates": false, "autoUpdate": false}"#.utf8))
        XCTAssertFalse(decoded.checkForUpdates)
        XCTAssertFalse(decoded.autoUpdate)

        let file = try temporaryDirectory().appendingPathComponent("config.json")
        var original = Config()
        original.checkForUpdates = false
        original.autoUpdate = false
        original.save(to: file)
        let loaded = Config.load(from: file)
        XCTAssertEqual(loaded, original)
        XCTAssertFalse(loaded.checkForUpdates)
        XCTAssertFalse(loaded.autoUpdate)

        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        XCTAssertEqual(json["checkForUpdates"] as? Bool, false)
        XCTAssertEqual(json["autoUpdate"] as? Bool, false)
    }

    func testConfigRecoversFromSingleMalformedKeyWithoutWipingPrivacySettings() throws {
        let file = try temporaryDirectory().appendingPathComponent("config.json")
        let raw = """
            {
              "history": false,
              "screenContext": false,
              "learnFromEdits": false,
              "paused": true,
              "replacements": { "bad": 123 }
            }
            """
        try Data(raw.utf8).write(to: file)
        let loaded = Config.load(from: file)
        XCTAssertFalse(loaded.history, "malformed replacements must not re-enable history")
        XCTAssertFalse(loaded.screenContext, "malformed replacements must not re-enable screenContext")
        XCTAssertFalse(loaded.learnFromEdits, "malformed replacements must not re-enable learnFromEdits")
        XCTAssertTrue(loaded.paused, "malformed replacements must not unpause Yap")
        XCTAssertEqual(loaded.replacements, [:])
    }

    func testConfigSavePreservesUnknownKeys() throws {
        let file = try temporaryDirectory().appendingPathComponent("config.json")
        try Data(#"{"futureKey": "keep-me", "format": false}"#.utf8).write(to: file)
        var config = Config.load(from: file)
        config.sounds = false
        config.save(to: file)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        XCTAssertEqual(json["futureKey"] as? String, "keep-me")
        XCTAssertEqual(json["sounds"] as? Bool, false)
        XCTAssertEqual(json["format"] as? Bool, false)
    }

    func testHistoryTailReadsRecentEntriesCorrectly() throws {
        let file = try temporaryDirectory().appendingPathComponent("history.jsonl")
        let padding = String(repeating: "word ", count: 80)
        for i in 1...250 {
            History.append(
                text: "entry-\(i) \(padding)", raw: nil, audioSeconds: 1.5, transcribeMs: 42, delivery: "pasted",
                to: file)
        }
        let recent = History.entries(limit: 5, from: file)
        XCTAssertEqual(recent.count, 5)
        XCTAssertTrue(recent[0].text.hasPrefix("entry-250 "))
        XCTAssertTrue(recent[4].text.hasPrefix("entry-246 "))
    }

    // MARK: - Helpers

    private func temporaryDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("yap-updater-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    static func sampleRelease(tag: String = "v0.1.4") -> UpdateRelease {
        UpdateRelease(
            version: SemVer(tag)!, tagName: tag, releaseNotes: "Faster formatting.",
            releaseURL: URL(string: "https://github.com/xrehpicx/yap/releases/tag/\(tag)")!,
            dmgName: "Yap-\(tag.dropFirst())-arm64.dmg",
            dmgURL: URL(string: "https://github.com/xrehpicx/yap/releases/download/\(tag)/Yap-\(tag.dropFirst())-arm64.dmg")!,
            dmgSHA256: nil, checksumURL: nil)
    }

    private static func asset(_ name: String, url: String? = nil, digest: String? = nil) -> [String: Any] {
        var asset: [String: Any] = [
            "name": name, "browser_download_url": url ?? "https://github.com/xrehpicx/yap/releases/download/v0.1.4/\(name)",
        ]
        if let digest { asset["digest"] = digest }
        return asset
    }

    private static func releaseJSON(
        tag: String = "v0.1.4", draft: Bool = false, prerelease: Bool = false, assets: [[String: Any]]? = nil
    ) -> Data {
        let object: [String: Any] = [
            "tag_name": tag,
            "html_url": "https://github.com/xrehpicx/yap/releases/tag/\(tag)",
            "body": "  Faster formatting.\n",
            "draft": draft,
            "prerelease": prerelease,
            "assets": assets ?? [
                asset("SHA256SUMS.txt"),
                asset("Yap-0.1.4-arm64.dmg", digest: "sha256:" + String(repeating: "ab", count: 32)),
            ],
        ]
        return try! JSONSerialization.data(withJSONObject: object)
    }
}

/// A pretend install: an old Yap.app, a staged new one beside it, and the updater's work folder.
private struct SwapFixture {
    let target: URL
    let staged: URL
    let backup: URL
    let workDir: URL

    init(in parent: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        target = parent.appendingPathComponent("Yap.app", isDirectory: true)
        staged = parent.appendingPathComponent(".Yap-update-test.app", isDirectory: true)
        backup = parent.appendingPathComponent(".Yap-backup-test.app", isDirectory: true)
        workDir = parent.appendingPathComponent("work dir", isDirectory: true)
        for (app, marker) in [(target, "old"), (staged, "new")] {
            try fm.createDirectory(at: app.appendingPathComponent("Contents"), withIntermediateDirectories: true)
            try Data(marker.utf8).write(to: app.appendingPathComponent("Contents/marker"))
        }
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
    }

    func targetMarker() throws -> String {
        try String(contentsOf: target.appendingPathComponent("Contents/marker"), encoding: .utf8)
    }

    /// Runs the real script against a process that has already exited, without relaunching.
    func run() throws -> Int32 {
        let script = workDir.appendingPathComponent("swap.sh")
        try Data(Updater.swapScript.utf8).write(to: script)

        let exited = Process()
        exited.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try exited.run()
        exited.waitUntilExit()

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = [
            script.path, String(exited.processIdentifier), staged.path, target.path, backup.path, workDir.path, "0", "0",
        ]
        try proc.run()
        proc.waitUntilExit()
        return proc.terminationStatus
    }
}
