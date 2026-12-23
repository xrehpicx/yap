import AppKit
import CryptoKit
import Foundation
import Security
@preconcurrency import UserNotifications

// MARK: - SemVer

struct SemVer: Comparable, Equatable, CustomStringConvertible, Sendable {
    let major: Int
    let minor: Int
    let patch: Int
    let prerelease: String?

    init?(_ raw: String) {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            trimmed.removeFirst()
        }
        // Build metadata (+...) never affects ordering.
        if let plus = trimmed.firstIndex(of: "+") {
            trimmed = String(trimmed[..<plus])
        }
        guard !trimmed.isEmpty else { return nil }
        let mainAndPre = trimmed.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let parts = mainAndPre[0].split(separator: ".", omittingEmptySubsequences: false)
        guard (2...3).contains(parts.count), parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isASCIIDigit) }),
            let major = Int(parts[0]), let minor = Int(parts[1])
        else { return nil }
        let patch = parts.count == 3 ? Int(parts[2]) : 0
        guard let patch else { return nil }
        self.major = major
        self.minor = minor
        self.patch = patch
        if mainAndPre.count == 2, !mainAndPre[1].isEmpty {
            self.prerelease = String(mainAndPre[1])
        } else {
            self.prerelease = nil
        }
    }

    var description: String {
        let base = "\(major).\(minor).\(patch)"
        return prerelease.map { "\(base)-\($0)" } ?? base
    }

    static func < (lhs: SemVer, rhs: SemVer) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }
        switch (lhs.prerelease, rhs.prerelease) {
        case (nil, nil): return false
        case (nil, .some): return false  // 1.0.0 > 1.0.0-beta
        case (.some, nil): return true
        case let (.some(a), .some(b)): return a.compare(b, options: .numeric) == .orderedAscending
        }
    }
}

extension Character {
    fileprivate var isASCIIDigit: Bool { isASCII && isNumber }
}

// MARK: - Release Metadata

struct UpdateRelease: Equatable, Sendable {
    let version: SemVer
    let tagName: String
    let releaseNotes: String
    let releaseURL: URL
    let dmgName: String
    let dmgURL: URL
    /// Lowercase hex SHA-256 of the DMG, from the GitHub asset `digest` when published.
    let dmgSHA256: String?
    /// `SHA256SUMS.txt` (or `<name>.sha256`), used when the asset has no digest.
    let checksumURL: URL?

    /// The tag as people expect to read it: always with a leading `v`.
    var displayVersion: String { "v\(version)" }
}

enum UpdateStatus: Equatable, Sendable {
    case idle
    case checking
    case upToDate(checkedAt: Date)
    case available(UpdateRelease)
    case downloading(UpdateRelease, progress: Double)
    /// Verifying the download and staging the new app next to the current one.
    case installing(UpdateRelease)
    /// Downloaded, verified and staged; swaps in and relaunches once Yap is idle.
    case waitingForIdle(UpdateRelease)
    /// `release` is kept so the UI can offer to try again.
    case failed(String, release: UpdateRelease?)

    var availableRelease: UpdateRelease? {
        switch self {
        case .available(let r), .downloading(let r, _), .installing(let r), .waitingForIdle(let r):
            return r
        case .failed(_, let r):
            return r
        default:
            return nil
        }
    }

    var isBusy: Bool {
        switch self {
        case .checking, .downloading, .installing:
            return true
        default:
            return false
        }
    }
}

// MARK: - GitHub Parsing Helpers

enum UpdateParser {
    private struct GitHubRelease: Decodable {
        struct Asset: Decodable {
            let name: String
            let browserDownloadURL: String
            let digest: String?

            enum CodingKeys: String, CodingKey {
                case name
                case browserDownloadURL = "browser_download_url"
                case digest
            }
        }

        let tagName: String
        let htmlURL: String
        let body: String?
        let draft: Bool?
        let prerelease: Bool?
        let assets: [Asset]

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case htmlURL = "html_url"
            case body
            case draft
            case prerelease
            case assets
        }
    }

    /// Reads one release from the GitHub Releases API. Drafts, prereleases, releases without a
    /// DMG, and anything not served over HTTPS are ignored.
    static func parseGitHubRelease(_ data: Data) -> UpdateRelease? {
        guard let release = try? JSONDecoder().decode(GitHubRelease.self, from: data),
            release.draft != true, release.prerelease != true,
            let version = SemVer(release.tagName),
            let releaseURL = httpsURL(release.htmlURL)
        else { return nil }

        // Prefer the Apple Silicon DMG, then any DMG.
        let dmgAsset =
            release.assets.first { $0.name.lowercased().hasSuffix("-arm64.dmg") }
            ?? release.assets.first { $0.name.lowercased().hasSuffix(".dmg") }
        guard let dmgAsset, let dmgURL = httpsURL(dmgAsset.browserDownloadURL) else { return nil }

        let checksumAsset =
            release.assets.first { $0.name.lowercased() == "sha256sums.txt" }
            ?? release.assets.first { $0.name.lowercased() == dmgAsset.name.lowercased() + ".sha256" }
        let checksumURL = checksumAsset.flatMap { httpsURL($0.browserDownloadURL) }

        return UpdateRelease(
            version: version,
            tagName: release.tagName,
            releaseNotes: (release.body ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
            releaseURL: releaseURL,
            dmgName: dmgAsset.name,
            dmgURL: dmgURL,
            dmgSHA256: dmgAsset.digest.flatMap(parseDigest),
            checksumURL: checksumURL
        )
    }

    /// GitHub publishes asset digests as `sha256:<64 hex>`.
    static func parseDigest(_ digest: String) -> String? {
        let lower = digest.trimmingCharacters(in: .whitespaces).lowercased()
        guard lower.hasPrefix("sha256:") else { return nil }
        let hash = String(lower.dropFirst("sha256:".count))
        return isSHA256Hex(hash) ? hash : nil
    }

    /// Parses `sha256sum` / `shasum -a 256` output (`<64-hex>  <filename>`, or `<hex> *<filename>`
    /// in binary mode) for `assetName`. A file holding just the hash is accepted too.
    static func parseSHA256(_ content: String, forAsset assetName: String) -> String? {
        let lines = content.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        for line in lines {
            let parts = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard parts.count == 2 else { continue }
            let hash = String(parts[0]).lowercased()
            var file = String(parts[1]).trimmingCharacters(in: .whitespaces)
            if file.hasPrefix("*") { file.removeFirst() }
            let base = (file as NSString).lastPathComponent
            guard isSHA256Hex(hash), base == assetName else { continue }
            return hash
        }
        if lines.count == 1, isSHA256Hex(lines[0].lowercased()) {
            return lines[0].lowercased()
        }
        return nil
    }

    static func isSHA256Hex(_ value: String) -> Bool {
        value.count == 64 && value.allSatisfy { $0.isHexDigit }
    }

    private static func httpsURL(_ raw: String) -> URL? {
        guard let url = URL(string: raw), url.scheme?.lowercased() == "https", url.host != nil else { return nil }
        return url
    }
}

// MARK: - Updater

/// Checks GitHub Releases for newer signed builds of Yap, notifies the user, and optionally
/// downloads, verifies, swaps in, and relaunches the app.
///
/// Everything here runs on the main actor except the network, hashing, and `hdiutil`/`ditto`
/// work, which never touches the main thread so the hotkey path is unaffected.
@MainActor
final class Updater {
    nonisolated static let repository = "xrehpicx/yap"
    nonisolated static let feedURL = URL(string: "https://api.github.com/repos/\(repository)/releases/latest")!
    nonisolated static let releasesPageURL = URL(string: "https://github.com/\(repository)/releases")!
    static let checkInterval: TimeInterval = 6 * 60 * 60
    static let initialDelay: TimeInterval = 8
    /// An automatic install waits for this long without keyboard or mouse input, so Yap never
    /// restarts while someone is working (or reloads its model just before their next take).
    static let quietPeriod: TimeInterval = 90
    static let retryInterval: TimeInterval = 30

    private static let justUpdatedKey = "yap.updater.justUpdatedToVersion"
    private static let notifiedVersionKey = "yap.updater.lastNotifiedVersion"
    private static let lastCheckKey = "yap.updater.lastCheck"
    nonisolated static let updateReadyCategoryIdentifier = "yap.updater.ready"
    nonisolated static let restartNowActionIdentifier = "yap.updater.restartNow"
    static let blockedByRecordingNotice = "Finish your recording to restart"

    nonisolated static func updateReadyNotificationCategory() -> UNNotificationCategory {
        let restartAction = UNNotificationAction(
            identifier: restartNowActionIdentifier,
            title: "Restart Now",
            options: [.foreground]
        )
        return UNNotificationCategory(
            identifier: updateReadyCategoryIdentifier,
            actions: [restartAction],
            intentIdentifiers: [],
            options: []
        )
    }

    var onStatusChange: ((UpdateStatus) -> Void)?
    var onOpenUpdateUI: (() -> Void)?
    /// True only when Yap is completely idle (not dictating, not recording or finalizing a
    /// meeting, and Ambient is idle), so an automatic background restart never interrupts work.
    var canAutoInstallNow: (() -> Bool)?
    /// True when an explicit user-initiated "Restart Now" can proceed (not actively dictating or
    /// recording a manual meeting). Ambient listening/capturing never vetoes an explicit restart
    /// because `applicationWillTerminate` flushes Ambient cleanly.
    var canManualInstallNow: (() -> Bool)?
    /// Invoked when an explicit "Restart Now" is deferred because an active recording is running.
    var onManualInstallBlocked: ((String) -> Void)?
    /// Seconds since the last keyboard or mouse input. Replaceable for tests.
    var secondsSinceLastInput: () -> TimeInterval = Updater.systemSecondsSinceLastInput
    /// Launches the out-of-process swap helper. Replaceable for tests.
    var swapLauncher: (StagedUpdate, Int32, Bool, Bool) throws -> Void = Updater.launchSwapHelper
    /// Asks GitHub for the latest release. Replaceable for tests.
    var fetchRelease: @Sendable (_ userAgent: String) async throws -> UpdateRelease = {
        try await Updater.fetchLatestRelease(userAgent: $0)
    }
    /// Terminates Yap after handing off to the swap helper. Replaceable for tests.
    var terminateApp: () -> Void = { NSApp.terminate(nil) }

    /// Non-nil when the user explicitly clicked "Restart Now" while a recording was in progress.
    private(set) var blockedRestartNotice: String?

    private(set) var status: UpdateStatus = .idle {
        didSet {
            guard status != oldValue else { return }
            onStatusChange?(status)
        }
    }

    private var checkForUpdatesEnabled = true
    private var autoUpdateEnabled = false
    private var started = false
    private var checkTimer: Timer?
    private var retryTimer: Timer?
    private var activeTask: Task<Void, Never>?
    private var taskGeneration = 0
    private var staged: StagedUpdate?
    /// The user asked for this install (a button), rather than it being automatic.
    private var installRequestedByUser = false
    /// Whatever the check under way finds is to be installed: it was asked for in one go.
    private var installsWhatIsFound = false
    /// That install was asked for from an iPhone.
    private var relaunchesQuietly = false
    private var handedOff = false
    private var lastProgressPublished = -1.0
    private var notificationDelegate: NotificationDelegate?

    nonisolated init() {}

    var currentVersionString: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1.0"
    }

    var currentVersion: SemVer {
        SemVer(currentVersionString) ?? SemVer("0.1.0")!
    }

    /// Notifications, scheduled checks, and installs only make sense for a real Yap.app; never
    /// under `swift test` or `swift run`.
    private var isAppBundle: Bool {
        Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil
    }

    // MARK: Public API

    func start(checkForUpdates: Bool, autoUpdate: Bool) {
        checkForUpdatesEnabled = checkForUpdates
        autoUpdateEnabled = autoUpdate
        guard isAppBundle, !started else { return }
        started = true
        configureNotifications()
        handleRelaunchAfterUpdate()
        Self.removeLeftovers(besides: Bundle.main.bundleURL)
        rescheduleChecks(runSoon: true)
    }

    func updatePreferences(checkForUpdates: Bool, autoUpdate: Bool) {
        let wasChecking = checkForUpdatesEnabled
        let wasAuto = autoUpdateEnabled
        checkForUpdatesEnabled = checkForUpdates
        autoUpdateEnabled = autoUpdate

        if checkForUpdates != wasChecking {
            rescheduleChecks(runSoon: checkForUpdates)
        }
        if autoUpdate, !wasAuto {
            switch status {
            case .available(let release):
                beginInstall(release, automatic: true)
            case .waitingForIdle:
                attemptHandoff()
            default:
                break
            }
        }
        if !autoUpdate, wasAuto, !installRequestedByUser {
            // Keep what is already staged, but wait for the user to ask for it.
            retryTimer?.invalidate()
            retryTimer = nil
        }
    }

    /// Called by the app delegate whenever dictation returns to idle.
    func notifyIdle() {
        guard staged != nil else { return }
        // Let the current run-loop turn finish delivering the dictation first.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { _ = self?.attemptHandoff() }
        }
    }

    func checkNow(userInitiated: Bool) {
        guard activeTask == nil, !status.isBusy else { return }
        let previous = status
        // Only a check someone asked for says so; a background one leaves the banner alone.
        if userInitiated { status = .checking }
        let generation = nextGeneration()
        let userAgent = self.userAgent
        let fetchRelease = self.fetchRelease
        activeTask = Task { [weak self] in
            do {
                let latest = try await fetchRelease(userAgent)
                self?.finishCheck(latest, userInitiated: userInitiated, generation: generation)
            } catch is CancellationError {
                self?.endTask(generation)
            } catch {
                self?.failCheck(error, userInitiated: userInitiated, previous: previous, generation: generation)
            }
        }
    }

    /// The "Install & Restart" / "Restart Now" button.
    func installAvailableUpdate() {
        relaunchesQuietly = false
        if staged != nil {
            installRequestedByUser = true
            attemptHandoff()
        } else if let release = status.availableRelease, !status.isBusy {
            beginInstall(release, automatic: false)
        } else if status.isBusy, status.availableRelease != nil {
            installRequestedByUser = true
        }
    }

    /// Checks, and installs what there is, in one go: what a paired iPhone asks for. The same
    /// download, the same checks of it and the same restart as the buttons here, which waits for a
    /// dictation or a meeting to end.
    ///
    /// - Parameter remotely: nobody is at this Mac, so Yap comes back without opening its window.
    func checkAndInstall(remotely: Bool = false) {
        relaunchesQuietly = remotely
        if staged != nil {
            installRequestedByUser = true
            // Yap quits in there, and whoever asked has not been answered yet.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                MainActor.assumeIsolated { _ = self?.attemptHandoff() }
            }
        } else if status.isBusy, status.availableRelease != nil {
            // On its way already.
            installRequestedByUser = true
        } else {
            installsWhatIsFound = true
            if activeTask == nil {
                checkNow(userInitiated: true)
            } else {
                // One that nobody asked for is under way. Now somebody has.
                status = .checking
            }
        }
    }

    /// How far an update is, for a paired iPhone: versions, a phase, and sentences written here. An
    /// error's own text can have a path in it, so it stays on this Mac.
    func report(peer: YapSyncPeerInfo) -> YapMacUpdateReport {
        func answer(
            _ phase: YapMacUpdatePhase, _ message: String, _ release: UpdateRelease? = nil, progress: Double? = nil
        ) -> YapMacUpdateReport {
            YapMacUpdateReport(
                status: phase, currentVersion: currentVersionString,
                availableVersion: release.map { $0.version.description }, progress: progress, message: message,
                peer: peer)
        }
        switch status {
        case .idle:
            return answer(.idle, "Your Mac hasn’t checked for an update yet.")
        case .checking:
            return answer(.checking, "Checking for updates…")
        case .upToDate:
            return answer(.upToDate, "Yap \(currentVersionString) is the latest version.")
        case .available(let release):
            return answer(.idle, "Yap \(release.version) is available.", release)
        case .downloading(let release, let progress):
            return answer(.downloading, "Downloading Yap \(release.version)…", release, progress: progress)
        case .installing(let release):
            return answer(.downloading, "Checking the download…", release, progress: 1)
        case .waitingForIdle(let release):
            let message =
                blockedRestartNotice != nil
                ? "Yap restarts as soon as your Mac is done with what it’s doing."
                : installRequestedByUser ? "Restarting Yap to finish the update…" : "Yap \(release.version) is ready to install."
            return answer(.readyToInstall, message, release)
        case .failed(_, let release):
            return answer(.failed, "The update didn’t go through. Open Yap on your Mac to see why.", release)
        }
    }

    /// Stages a pre-built update directly so unit tests can exercise handoff and notification
    /// actions without touching the network or disk images.
    func stageForTesting(_ stagedUpdate: StagedUpdate, autoUpdate: Bool) {
        autoUpdateEnabled = autoUpdate
        staged = stagedUpdate
        handedOff = false
        installRequestedByUser = false
        blockedRestartNotice = nil
        status = .waitingForIdle(stagedUpdate.release)
    }

    /// Routes a macOS notification response action identifier to the updater.
    @discardableResult
    func handleNotificationAction(_ actionIdentifier: String) -> Bool {
        if actionIdentifier == Self.restartNowActionIdentifier {
            installAvailableUpdate()
            return true
        }
        if actionIdentifier == UNNotificationDismissActionIdentifier {
            return false
        }
        onOpenUpdateUI?()
        return true
    }

    func openReleaseNotes() {
        NSWorkspace.shared.open(status.availableRelease?.releaseURL ?? Self.releasesPageURL)
    }

    /// Called from `applicationWillTerminate`: a staged automatic update goes in as Yap quits,
    /// without relaunching it.
    func installOnQuitIfReady() {
        guard let staged, !handedOff, autoUpdateEnabled || installRequestedByUser else { return }
        do {
            try handOff(staged, relaunch: false, background: true)
        } catch {
            Log.info("updater: could not install on quit: \(error.localizedDescription)")
        }
    }

    // MARK: Checking

    private var userAgent: String { "Yap/\(currentVersionString) (macOS; auto-update)" }

    private func nextGeneration() -> Int {
        taskGeneration += 1
        activeTask?.cancel()
        return taskGeneration
    }

    private func endTask(_ generation: Int) {
        if generation == taskGeneration { activeTask = nil }
    }

    private func rescheduleChecks(runSoon: Bool) {
        checkTimer?.invalidate()
        checkTimer = nil
        guard checkForUpdatesEnabled, isAppBundle else { return }

        if runSoon {
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.initialDelay) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.checkForUpdatesEnabled else { return }
                    self.checkNow(userInitiated: false)
                }
            }
        }
        let timer = Timer(timeInterval: Self.checkInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.checkForUpdatesEnabled else { return }
                self.checkNow(userInitiated: false)
            }
        }
        timer.tolerance = 60
        RunLoop.main.add(timer, forMode: .common)
        checkTimer = timer
    }

    nonisolated private static func fetchLatestRelease(userAgent: String) async throws -> UpdateRelease {
        var request = URLRequest(url: feedURL)
        request.timeoutInterval = 15
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw UpdateError.httpStatus(http.statusCode)
        }
        guard let latest = UpdateParser.parseGitHubRelease(data) else { throw UpdateError.invalidFeed }
        return latest
    }

    private func finishCheck(_ latest: UpdateRelease, userInitiated: Bool, generation: Int) {
        guard generation == taskGeneration else { return }
        endTask(generation)
        UserDefaults.standard.set(Date(), forKey: Self.lastCheckKey)
        let installs = installsWhatIsFound
        installsWhatIsFound = false

        guard latest.version > currentVersion else {
            Log.info("updater: up to date (\(currentVersionString))")
            status = .upToDate(checkedAt: Date())
            return
        }
        if let staged, staged.release.version >= latest.version {
            status = .waitingForIdle(staged.release)
            if installs { installRequestedByUser = true }
            attemptHandoff()
            return
        }
        Log.info("updater: found \(latest.tagName) (running \(currentVersionString))")
        discardStaged()
        status = .available(latest)
        if installs {
            beginInstall(latest, automatic: false)
        } else if autoUpdateEnabled {
            // A manual check with auto-update on still downloads in the background; the
            // "Restart Now" button is there if the user does not want to wait.
            beginInstall(latest, automatic: true)
        } else if !userInitiated {
            notifyUpdateAvailable(latest)
        }
    }

    private func failCheck(_ error: Error, userInitiated: Bool, previous: UpdateStatus, generation: Int) {
        guard generation == taskGeneration else { return }
        endTask(generation)
        Log.info("updater: check failed: \(error.localizedDescription)")
        let wasAskedFor = userInitiated || installsWhatIsFound
        installsWhatIsFound = false
        if wasAskedFor {
            status = .failed(error.localizedDescription, release: previous.availableRelease)
        } else {
            // A background check that fails quietly keeps whatever was showing before.
            status = previous
        }
    }

    // MARK: Installing

    /// Why updates cannot be installed where Yap is running, if they cannot.
    private func installLocationProblem() -> String? {
        let app = Bundle.main.bundleURL.resolvingSymlinksInPath()
        let path = app.path
        if path.contains("/AppTranslocation/") {
            return "Move Yap to the Applications folder, then open it from there to install updates."
        }
        let readOnly = (try? app.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly ?? false
        if readOnly || path.hasPrefix("/Volumes/") && !FileManager.default.isWritableFile(atPath: path) {
            return "Yap is running from the disk image. Drag it to Applications to install updates."
        }
        if !FileManager.default.isWritableFile(atPath: app.deletingLastPathComponent().path)
            || !FileManager.default.isWritableFile(atPath: path)
        {
            return "Yap can’t replace itself in \(app.deletingLastPathComponent().path). Install the update by hand."
        }
        if Self.teamIdentifier(of: app) != Self.officialTeamID {
            return "This copy of Yap is a local build. Update from source or install the official release DMG."
        }
        return nil
    }

    private func beginInstall(_ release: UpdateRelease, automatic: Bool) {
        if let staged, staged.release == release {
            if !automatic { installRequestedByUser = true }
            attemptHandoff()
            return
        }
        guard isAppBundle else {
            status = .failed("Updates install only when Yap runs as Yap.app.", release: release)
            return
        }
        if let problem = installLocationProblem() {
            Log.info("updater: cannot install: \(problem)")
            status = .failed(problem, release: release)
            if automatic { notifyUpdateAvailable(release) }
            return
        }

        installRequestedByUser = !automatic
        lastProgressPublished = -1
        status = .downloading(release, progress: 0)
        Log.info("updater: downloading \(release.dmgName) (\(automatic ? "automatic" : "requested"))")

        let generation = nextGeneration()
        let targetApp = Bundle.main.bundleURL.resolvingSymlinksInPath()
        let currentVersion = self.currentVersion
        let userAgent = self.userAgent
        let bundleID = Bundle.main.bundleIdentifier ?? ""
        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-update-\(UUID().uuidString)", isDirectory: true)

        activeTask = Task { [weak self] in
            do {
                try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
                let dmgFile = workDir.appendingPathComponent("Yap-update.dmg")
                try await Self.download(release.dmgURL, to: dmgFile, userAgent: userAgent) { progress in
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated { self?.publishProgress(progress, release, generation) }
                    }
                }
                let expectedHash = try await Self.expectedSHA256(for: release, userAgent: userAgent)
                try Task.checkCancellation()
                guard let self, generation == self.taskGeneration else { throw CancellationError() }
                self.status = .installing(release)

                let stagedUpdate = try await Task.detached(priority: .utility) {
                    try Self.verifyAndStage(
                        dmg: dmgFile, expectedSHA256: expectedHash, release: release, targetApp: targetApp,
                        currentVersion: currentVersion, bundleID: bundleID, workDir: workDir)
                }.value
                guard generation == self.taskGeneration, !Task.isCancelled else {
                    Self.remove(stagedUpdate.stagedApp, workDir)
                    throw CancellationError()
                }
                self.endTask(generation)
                self.staged = stagedUpdate
                self.status = .waitingForIdle(release)
                Log.info("updater: \(release.tagName) verified and staged")
                let handedOffNow = self.attemptHandoff()
                if !handedOffNow, automatic {
                    self.notifyUpdateReady(release)
                }
            } catch {
                Self.remove(workDir)
                guard let self, generation == self.taskGeneration else { return }
                self.endTask(generation)
                if error is CancellationError { return }
                Log.info("updater: install failed: \(error.localizedDescription)")
                self.installRequestedByUser = false
                self.status = .failed(error.localizedDescription, release: release)
                if automatic { self.notifyUpdateAvailable(release) }
            }
        }
    }

    private func publishProgress(_ progress: Double, _ release: UpdateRelease, _ generation: Int) {
        guard generation == taskGeneration, case .downloading = status else { return }
        // Redrawing at 1% steps is plenty; the menu and window need no more.
        guard progress >= 1 || progress - lastProgressPublished >= 0.01 else { return }
        lastProgressPublished = progress
        status = .downloading(release, progress: min(max(progress, 0), 1))
    }

    /// Swaps the staged app in and relaunches, but only when that can't interrupt anything.
    @discardableResult
    func attemptHandoff() -> Bool {
        guard let staged, !handedOff else { return false }
        let manual = installRequestedByUser
        guard manual || autoUpdateEnabled else {
            status = .waitingForIdle(staged.release)
            return false
        }
        if manual {
            let manualAllowed = canManualInstallNow?() ?? true
            guard manualAllowed else {
                blockedRestartNotice = Self.blockedByRecordingNotice
                status = .waitingForIdle(staged.release)
                onManualInstallBlocked?(Self.blockedByRecordingNotice)
                Log.info("updater: deferring manual restart for \(staged.release.tagName) — recording in progress")
                scheduleRetry()
                return false
            }
        } else {
            let autoAllowed = canAutoInstallNow?() ?? true
            let userAway = secondsSinceLastInput() >= Self.quietPeriod
            guard autoAllowed, userAway else {
                status = .waitingForIdle(staged.release)
                scheduleRetry()
                return false
            }
        }
        blockedRestartNotice = nil
        retryTimer?.invalidate()
        retryTimer = nil
        do {
            try handOff(staged, relaunch: true, background: !manual || relaunchesQuietly)
            Log.info("updater: handing off to the installer for \(staged.release.tagName); quitting")
            terminateApp()
            return true
        } catch {
            Log.info("updater: could not start the installer: \(error.localizedDescription)")
            discardStaged()
            installRequestedByUser = false
            status = .failed(error.localizedDescription, release: staged.release)
            return false
        }
    }

    private func scheduleRetry() {
        guard retryTimer == nil else { return }
        let timer = Timer(timeInterval: Self.retryInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.attemptHandoff() }
        }
        timer.tolerance = 5
        RunLoop.main.add(timer, forMode: .common)
        retryTimer = timer
    }

    private func discardStaged() {
        retryTimer?.invalidate()
        retryTimer = nil
        blockedRestartNotice = nil
        if let staged {
            Self.remove(staged.stagedApp, staged.workDir)
            self.staged = nil
        }
    }

    private func handOff(_ staged: StagedUpdate, relaunch: Bool, background: Bool) throws {
        try swapLauncher(staged, ProcessInfo.processInfo.processIdentifier, relaunch, background)
        handedOff = true
        if isAppBundle {
            UserDefaults.standard.set(staged.release.tagName, forKey: Self.justUpdatedKey)
        }
    }

    // MARK: Download & Verification (off the main actor)

    nonisolated private static func download(
        _ url: URL, to destination: URL, userAgent: String, onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        var request = URLRequest(url: url)
        request.timeoutInterval = 180
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        let box = DownloadBox()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let task = URLSession.shared.downloadTask(with: request) { tempURL, response, error in
                    if let error {
                        continuation.resume(throwing: (error as? URLError)?.code == .cancelled ? CancellationError() : error)
                        return
                    }
                    if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                        continuation.resume(throwing: UpdateError.httpStatus(http.statusCode))
                        return
                    }
                    guard let tempURL else {
                        continuation.resume(throwing: UpdateError.downloadFailed)
                        return
                    }
                    // The temporary file is deleted when this handler returns.
                    do {
                        try? FileManager.default.removeItem(at: destination)
                        try FileManager.default.moveItem(at: tempURL, to: destination)
                        continuation.resume()
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
                box.start(task, onProgress: onProgress)
            }
        } onCancel: {
            box.cancel()
        }
    }

    nonisolated private static func expectedSHA256(for release: UpdateRelease, userAgent: String) async throws -> String {
        if let hash = release.dmgSHA256 { return hash }
        guard let checksumURL = release.checksumURL else { throw UpdateError.checksumMissing }
        var request = URLRequest(url: checksumURL)
        request.timeoutInterval = 30
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw UpdateError.httpStatus(http.statusCode)
        }
        guard let text = String(data: data, encoding: .utf8),
            let hash = UpdateParser.parseSHA256(text, forAsset: release.dmgName)
        else { throw UpdateError.checksumMissing }
        return hash
    }

    nonisolated static func sha256Hex(of fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Checks the DMG's hash, mounts it out of sight, copies Yap.app next to the running app
    /// (same volume, so the final swap is a rename), and checks that copy's signature.
    nonisolated static func verifyAndStage(
        dmg: URL, expectedSHA256: String, release: UpdateRelease, targetApp: URL, currentVersion: SemVer, bundleID: String,
        workDir: URL
    ) throws -> StagedUpdate {
        let actual = try sha256Hex(of: dmg)
        guard actual == expectedSHA256.lowercased() else { throw UpdateError.checksumMismatch }
        Log.info("updater: SHA-256 verified (\(actual.prefix(12))…)")

        let mountRoot = workDir.appendingPathComponent("mnt", isDirectory: true)
        try FileManager.default.createDirectory(at: mountRoot, withIntermediateDirectories: true)
        let mountPoint = try attachDMG(dmg, under: mountRoot)
        defer { detachDMG(mountPoint) }

        guard let mountedApp = findApp(in: mountPoint, bundleID: bundleID) else {
            throw UpdateError.missingAppBundle
        }

        let stagedApp = targetApp.deletingLastPathComponent()
            .appendingPathComponent(".Yap-update-\(UUID().uuidString.prefix(8)).app", isDirectory: true)
        do {
            try runProcess("/usr/bin/ditto", ["--noqtn", mountedApp.path, stagedApp.path])
            try verifyStagedApp(
                stagedApp, runningApp: targetApp, currentVersion: currentVersion,
                expectedVersion: release.version, bundleID: bundleID)
        } catch {
            remove(stagedApp)
            throw error
        }
        return StagedUpdate(release: release, stagedApp: stagedApp, targetApp: targetApp, workDir: workDir)
    }

    nonisolated private static func attachDMG(_ dmg: URL, under mountRoot: URL) throws -> URL {
        // No -quiet: it also silences the -plist output this reads.
        let out = try runProcessOutput(
            "/usr/bin/hdiutil",
            ["attach", "-nobrowse", "-readonly", "-noautoopen", "-plist", "-mountrandom", mountRoot.path, dmg.path])
        guard let plist = try? PropertyListSerialization.propertyList(from: out, format: nil) as? [String: Any],
            let entities = plist["system-entities"] as? [[String: Any]],
            let mountPoint = entities.lazy.compactMap({ $0["mount-point"] as? String }).first(where: { !$0.isEmpty })
        else { throw UpdateError.mountFailed }
        return URL(fileURLWithPath: mountPoint, isDirectory: true)
    }

    nonisolated private static func detachDMG(_ mountPoint: URL) {
        if (try? runProcess("/usr/bin/hdiutil", ["detach", "-quiet", mountPoint.path])) == nil {
            _ = try? runProcess("/usr/bin/hdiutil", ["detach", "-quiet", "-force", mountPoint.path])
        }
    }

    /// `Yap.app` at the root of the image, or else any app there with Yap's bundle identifier.
    nonisolated static func findApp(in directory: URL, bundleID: String) -> URL? {
        let direct = directory.appendingPathComponent("Yap.app", isDirectory: true)
        if FileManager.default.fileExists(atPath: direct.path) { return direct }
        let items = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return items.first { $0.pathExtension == "app" && Bundle(url: $0)?.bundleIdentifier == bundleID }
    }

    /// Official Developer ID Team Identifier that signs Yap DMG releases.
    nonisolated static let officialTeamID = "R9QFK9NM3Y"

    nonisolated private static func verifyStagedApp(
        _ stagedApp: URL, runningApp: URL, currentVersion: SemVer, expectedVersion: SemVer, bundleID expectedID: String
    ) throws {
        guard !expectedID.isEmpty,
            let info = NSDictionary(contentsOf: stagedApp.appendingPathComponent("Contents/Info.plist")),
            info["CFBundleIdentifier"] as? String == expectedID
        else { throw UpdateError.invalidSignature("The download isn’t Yap.") }

        guard let raw = info["CFBundleShortVersionString"] as? String,
            let version = SemVer(raw),
            version > currentVersion,
            version == expectedVersion
        else { throw UpdateError.invalidSignature("The download version didn’t match the expected release.") }

        // Always require an official Apple-notarized Developer ID signature pinned to Yap's Team ID.
        try verifySignature(
            of: stagedApp,
            requirement: signingRequirement(bundleID: expectedID, team: Self.officialTeamID, notarized: true))
    }

    nonisolated static func signingRequirement(bundleID: String, team: String?, notarized: Bool = false) -> String {
        var requirement = "anchor apple generic and identifier \"\(bundleID)\""
        if let team {
            requirement +=
                " and certificate 1[field.1.2.840.113635.100.6.2.6]"
                + " and certificate leaf[field.1.2.840.113635.100.6.1.13]"
                + " and certificate leaf[subject.OU] = \"\(team)\""
        }
        if notarized {
            requirement += " and notarized"
        }
        return requirement
    }

    /// Strict, deep code-signature validation against `requirement` (Security framework, not a
    /// `codesign` subprocess).
    nonisolated static func verifySignature(of bundle: URL, requirement: String) throws {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(bundle as CFURL, [], &code) == errSecSuccess, let code else {
            throw UpdateError.invalidSignature("The download isn’t signed.")
        }
        var compiled: SecRequirement?
        guard SecRequirementCreateWithString(requirement as CFString, [], &compiled) == errSecSuccess, let compiled else {
            throw UpdateError.invalidSignature("Could not check the download’s signature.")
        }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate)
        var error: Unmanaged<CFError>?
        let result = SecStaticCodeCheckValidityWithErrors(code, flags, compiled, &error)
        guard result == errSecSuccess else {
            let detail = error?.takeRetainedValue().localizedDescription ?? "OSStatus \(result)"
            throw UpdateError.invalidSignature("The download’s signature didn’t check out (\(detail)).")
        }
    }

    nonisolated static func teamIdentifier(of bundle: URL) -> String? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(bundle as CFURL, [], &code) == errSecSuccess, let code else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
            let dict = info as? [String: Any],
            let team = dict[kSecCodeInfoTeamIdentifier as String] as? String, !team.isEmpty
        else { return nil }
        return team
    }

    // MARK: Swap

    /// The installer outlives Yap: it waits for this process to exit, renames the old app aside,
    /// renames the staged one into place, and reopens it. Keeps the backup until `/usr/bin/open`
    /// succeeds; any failure restores the old app.
    nonisolated static let swapScript = """
        #!/bin/sh
        # Yap updater: swap the staged app in once Yap has quit.
        PID="$1"; STAGED="$2"; TARGET="$3"; BACKUP="$4"; WORKDIR="$5"; RELAUNCH="$6"; BACKGROUND="$7"
        i=0
        while kill -0 "$PID" 2>/dev/null; do
          if [ "$i" -ge 300 ]; then rm -rf "$STAGED" "$WORKDIR"; exit 1; fi
          sleep 0.1
          i=$((i + 1))
        done
        rm -rf "$BACKUP"
        if mv "$TARGET" "$BACKUP"; then
          if mv "$STAGED" "$TARGET"; then
            if [ "$RELAUNCH" = "1" ]; then
              if [ "$BACKGROUND" = "1" ]; then
                /usr/bin/open -n "$TARGET" --args --background
              else
                /usr/bin/open -n "$TARGET"
              fi
              if [ "$?" -ne 0 ]; then
                rm -rf "$TARGET"
                mv "$BACKUP" "$TARGET"
                rm -rf "$WORKDIR"
                /usr/bin/open -n "$TARGET"
                exit 1
              fi
            fi
            rm -rf "$BACKUP" "$WORKDIR"
            exit 0
          fi
          mv "$BACKUP" "$TARGET"
        fi
        rm -rf "$STAGED" "$WORKDIR"
        [ "$RELAUNCH" = "1" ] && /usr/bin/open -n "$TARGET"
        exit 1
        """

    nonisolated static func launchSwapHelper(_ staged: StagedUpdate, pid: Int32, relaunch: Bool, background: Bool) throws {
        let backupApp = staged.targetApp.deletingLastPathComponent()
            .appendingPathComponent(".Yap-backup-\(pid).app", isDirectory: true)
        let scriptURL = staged.workDir.appendingPathComponent("swap.sh")
        try Data(swapScript.utf8).write(to: scriptURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = [
            scriptURL.path, String(pid), staged.stagedApp.path, staged.targetApp.path, backupApp.path,
            staged.workDir.path, relaunch ? "1" : "0", background ? "1" : "0",
        ]
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
    }

    // MARK: Housekeeping

    /// Clears staged copies and work folders a quit or crash left behind.
    nonisolated private static func removeLeftovers(besides runningApp: URL) {
        let parent = runningApp.resolvingSymlinksInPath().deletingLastPathComponent()
        let running = runningApp.resolvingSymlinksInPath().standardizedFileURL
        DispatchQueue.global(qos: .utility).async {
            let fm = FileManager.default
            for item in (try? fm.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)) ?? [] {
                let name = item.lastPathComponent
                guard name.hasPrefix(".Yap-update-") || name.hasPrefix(".Yap-backup-"), name.hasSuffix(".app"),
                    item.standardizedFileURL != running
                else { continue }
                try? fm.removeItem(at: item)
            }
            let temp = fm.temporaryDirectory
            for item in (try? fm.contentsOfDirectory(at: temp, includingPropertiesForKeys: nil)) ?? []
            where item.lastPathComponent.hasPrefix("yap-update-") {
                let mounts = item.appendingPathComponent("mnt")
                for mount in (try? fm.contentsOfDirectory(at: mounts, includingPropertiesForKeys: nil)) ?? [] {
                    detachDMG(mount)
                }
                try? fm.removeItem(at: item)
            }
        }
    }

    nonisolated private static func remove(_ urls: URL...) {
        for url in urls { try? FileManager.default.removeItem(at: url) }
    }

    nonisolated private static func systemSecondsSinceLastInput() -> TimeInterval {
        // kCGAnyInputEventType
        guard let anyInput = CGEventType(rawValue: ~0) else { return .infinity }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput)
    }

    // MARK: Processes

    @discardableResult
    nonisolated private static func runProcess(_ path: String, _ arguments: [String]) throws -> Int32 {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = arguments
        let err = Pipe()
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = err
        try proc.run()
        let errData = err.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else {
            throw UpdateError.commandFailed(describe(errData, status: proc.terminationStatus))
        }
        return proc.terminationStatus
    }

    nonisolated private static func runProcessOutput(_ path: String, _ arguments: [String]) throws -> Data {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = arguments
        let out = Pipe()
        // stderr goes to a file so neither pipe can fill up and stall the other.
        let errFile = FileManager.default.temporaryDirectory.appendingPathComponent("yap-update-err-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: errFile.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: errFile) }
        let errHandle = try FileHandle(forWritingTo: errFile)
        defer { try? errHandle.close() }
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = out
        proc.standardError = errHandle
        try proc.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else {
            throw UpdateError.commandFailed(describe((try? Data(contentsOf: errFile)) ?? Data(), status: proc.terminationStatus))
        }
        return data
    }

    nonisolated private static func describe(_ stderr: Data, status: Int32) -> String {
        let text = String(decoding: stderr, as: UTF8.self)
            .split(whereSeparator: \.isNewline)
            .filter { !$0.contains("is deprecated") }
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? "exit \(status)" : text
    }

    // MARK: Notifications

    private func configureNotifications() {
        guard isAppBundle, notificationDelegate == nil else { return }
        let delegate = NotificationDelegate { [weak self] actionIdentifier in
            _ = self?.handleNotificationAction(actionIdentifier)
        }
        notificationDelegate = delegate
        let center = UNUserNotificationCenter.current()
        center.delegate = delegate
        registerUpdateNotificationCategory(on: center)
    }

    private func registerUpdateNotificationCategory(on center: UNUserNotificationCenter) {
        let category = Self.updateReadyNotificationCategory()
        center.getNotificationCategories { existing in
            var updated = existing.filter { $0.identifier != category.identifier }
            updated.insert(category)
            center.setNotificationCategories(updated)
        }
    }

    private func handleRelaunchAfterUpdate() {
        guard let tag = UserDefaults.standard.string(forKey: Self.justUpdatedKey) else { return }
        UserDefaults.standard.removeObject(forKey: Self.justUpdatedKey)
        guard SemVer(tag) == currentVersion else {
            Log.info("updater: the update to \(tag) did not go in; still running \(currentVersionString)")
            return
        }
        Log.info("updater: now running \(tag)")
        postNotification(
            id: "yap.updated.\(tag)", title: "Yap updated to v\(currentVersion)",
            body: "You’re on the latest version.", categoryIdentifier: nil)
    }

    private func notifyUpdateAvailable(_ release: UpdateRelease) {
        guard UserDefaults.standard.string(forKey: Self.notifiedVersionKey) != release.tagName else { return }
        UserDefaults.standard.set(release.tagName, forKey: Self.notifiedVersionKey)
        postNotification(
            id: "yap.update.\(release.tagName)",
            title: "Yap \(release.displayVersion) is available",
            body: "Click Restart Now to install it. Yap restarts in a second or two.",
            categoryIdentifier: Self.updateReadyCategoryIdentifier)
    }

    private func notifyUpdateReady(_ release: UpdateRelease) {
        guard UserDefaults.standard.string(forKey: Self.notifiedVersionKey) != release.tagName else { return }
        UserDefaults.standard.set(release.tagName, forKey: Self.notifiedVersionKey)
        postNotification(
            id: "yap.update.\(release.tagName)",
            title: "Yap \(release.displayVersion) is ready to install",
            body: "Click Restart Now to update, or Yap will restart automatically once idle.",
            categoryIdentifier: Self.updateReadyCategoryIdentifier)
    }

    private func postNotification(id: String, title: String, body: String, categoryIdentifier: String?) {
        guard isAppBundle else { return }
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            if let categoryIdentifier {
                content.categoryIdentifier = categoryIdentifier
            }
            let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
            if categoryIdentifier == Self.updateReadyCategoryIdentifier {
                let category = Self.updateReadyNotificationCategory()
                center.getNotificationCategories { existing in
                    var updated = existing.filter { $0.identifier != category.identifier }
                    updated.insert(category)
                    center.setNotificationCategories(updated)
                    center.add(request)
                }
            } else {
                center.add(request)
            }
        }
    }
}

// MARK: - Support types

struct StagedUpdate: Equatable, Sendable {
    let release: UpdateRelease
    let stagedApp: URL
    let targetApp: URL
    let workDir: URL
}

/// Owns the download task and its progress observation across the async boundary.
private final class DownloadBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionDownloadTask?
    private var observation: NSKeyValueObservation?
    private var cancelled = false

    func start(_ task: URLSessionDownloadTask, onProgress: @escaping @Sendable (Double) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        self.task = task
        observation = task.progress.observe(\.fractionCompleted) { progress, _ in
            onProgress(progress.fractionCompleted)
        }
        if cancelled { task.cancel() } else { task.resume() }
    }

    func cancel() {
        lock.lock()
        defer { lock.unlock() }
        cancelled = true
        task?.cancel()
    }

    deinit { observation?.invalidate() }
}

private final class NotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    private let onAction: @MainActor (String) -> Void

    init(onAction: @escaping @MainActor (String) -> Void) {
        self.onAction = onAction
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list])
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        // Event-hook notifications share Yap's notification center; they never open the updater.
        if HookActionPresenter.handleNotificationResponse(response) {
            completionHandler()
            return
        }
        let actionIdentifier = response.actionIdentifier
        let onAction = self.onAction
        DispatchQueue.main.async { MainActor.assumeIsolated { onAction(actionIdentifier) } }
        completionHandler()
    }
}

enum UpdateError: LocalizedError, Equatable {
    case httpStatus(Int)
    case invalidFeed
    case downloadFailed
    case checksumMissing
    case checksumMismatch
    case mountFailed
    case missingAppBundle
    case invalidSignature(String)
    case commandFailed(String)

    var errorDescription: String? {
        switch self {
        case .httpStatus(403), .httpStatus(429): return "GitHub is rate-limiting update checks. Try again later."
        case .httpStatus(404): return "No published release was found."
        case .httpStatus(let code): return "Couldn’t reach GitHub (HTTP \(code))."
        case .invalidFeed: return "The latest release has no Yap disk image."
        case .downloadFailed: return "The download didn’t finish."
        case .checksumMissing: return "The release has no checksum, so it can’t be verified."
        case .checksumMismatch: return "The download didn’t match its published checksum."
        case .mountFailed: return "Couldn’t open the downloaded disk image."
        case .missingAppBundle: return "The disk image doesn’t contain Yap.app."
        case .invalidSignature(let reason): return reason
        case .commandFailed(let detail): return "The update failed: \(detail)"
        }
    }
}
