import CoreServices
import Foundation

/// Keeps the Yap Meetings folder and Spotlight right: up to date while they are on and nothing is
/// locked, and empty otherwise.
///
/// Each has a queue of its own, so that a slow Spotlight never keeps a copy on disk. What is locked
/// is asked when the work is done, not when it was ordered.
final class MeetingSurfaces: @unchecked Sendable {
    struct Switches: Equatable, Sendable {
        var folder = false
        var spotlight = false
    }

    private final class Surface: @unchecked Sendable {
        let queue: DispatchQueue
        /// Work is ordered and has not begun: more of the same would find nothing left to do.
        var isOrdered = false
        var isWatchingLocks = false

        init(_ label: String) { queue = DispatchQueue(label: label, qos: .userInitiated) }
    }

    /// How often to look whether a lock is over. Nothing tells of that.
    private let lookAgainAfter: TimeInterval
    private let library: MeetingSurfaceLibrary
    private let folder: MeetingsFolder
    private let spotlight: MeetingSpotlight?
    private let privacy: @Sendable () -> MacSystemPrivacy
    private let pass: @Sendable () -> MacPrivacyPass?

    private let lock = NSLock()
    private var switches = Switches()
    private var isStopped = false
    private var spotlightMustForget = false
    private let folderSurface = Surface("yap.surface.folder")
    private let spotlightSurface = Surface("yap.surface.spotlight")
    private var watcher: MeetingFilesWatcher?
    private var observer: NSObjectProtocol?

    init(
        library: MeetingSurfaceLibrary, folder: MeetingsFolder, spotlight: MeetingSpotlight?,
        lookAgainAfter: TimeInterval = 30, privacy: @escaping @Sendable () -> MacSystemPrivacy,
        pass: @escaping @Sendable () -> MacPrivacyPass?
    ) {
        self.library = library
        self.folder = folder
        self.spotlight = spotlight
        self.lookAgainAfter = lookAgainAfter
        self.privacy = privacy
        self.pass = pass
        spotlight?.onCleared = { [weak self] in
            guard let self else { return }
            self.order(self.spotlightSurface)
        }
    }

    // MARK: What happens to it

    /// Also when both are off: whatever an earlier run left is then taken away. Main thread.
    func apply(_ switches: Switches) {
        let (isOn, isSpotlightOver) = lock.withLock { () -> (Bool, Bool) in
            let isSpotlightOver = self.switches.spotlight && !switches.spotlight
            self.switches = switches
            return (!isStopped && (switches.folder || switches.spotlight), isSpotlightOver)
        }
        if isSpotlightOver { spotlight?.willClear() }
        watch(isOn)
        libraryChanged()
    }

    /// A meeting was saved, sealed, forgotten or deleted, or lost its sound. Any thread.
    func libraryChanged() {
        order(folderSurface)
        order(spotlightSurface)
    }

    /// Something was locked or forgotten. Spotlight forgets everything, whatever it was, and is
    /// told again only of what is left. Any thread.
    func privacyClosed() {
        lock.withLock { spotlightMustForget = true }
        if isOn(\.spotlight) { spotlight?.willClear() }
        libraryChanged()
    }

    /// Ends what is under way, and gives what still has to go a moment to be gone. If Spotlight
    /// needs longer, it goes on by itself, and at the next launch if need be. Main thread.
    func stop(patience: TimeInterval = 1) {
        lock.withLock { isStopped = true }
        watch(false)
        let done = DispatchGroup()
        for surface in [folderSurface, spotlightSurface] { surface.queue.async(group: done) {} }
        _ = done.wait(timeout: .now() + patience)
    }

    /// Main thread, like the two that call it.
    private func watch(_ isOn: Bool) {
        if isOn, observer == nil {
            watcher = MeetingFilesWatcher(library.root) { [weak self] in self?.libraryChanged() }
            observer = NotificationCenter.default.addObserver(
                forName: MeetingSearchIndex.didForget, object: nil, queue: nil) { [weak self] _ in self?.libraryChanged() }
        } else if !isOn, let observer {
            watcher = nil
            NotificationCenter.default.removeObserver(observer)
            self.observer = nil
        }
    }

    // MARK: The work

    private func order(_ surface: Surface) {
        let isNew = lock.withLock { () -> Bool in
            guard !surface.isOrdered, !isStopped else { return false }
            surface.isOrdered = true
            return true
        }
        guard isNew else { return }
        surface.queue.async { [self] in
            lock.withLock { surface.isOrdered = false }
            let isSettled = surface === folderSurface ? settleFolder() : settleSpotlight()
            if !isSettled { lookAgain(surface) }
        }
    }

    /// Leave to write, as long as nothing is locked and `wanted` stays on.
    private func permission(_ wanted: KeyPath<Switches, Bool>) -> () -> Bool {
        let pass = pass()
        return { [self] in
            guard let pass, pass.isValid else { return false }
            return lock.withLock { !isStopped && switches[keyPath: wanted] }
        }
    }

    private func isOn(_ wanted: KeyPath<Switches, Bool>) -> Bool { lock.withLock { switches[keyPath: wanted] } }

    /// Whether nothing at all may be outside Yap now. Behind the screen lock what is there can
    /// stay, since nobody sees it; only nothing is added.
    private var isShut: Bool {
        let now = privacy()
        return now.privacyLocked || now.vaultLocked
    }

    /// True when there is nothing left to do until something happens. Under Privacy Lock the
    /// folder goes as well: Spotlight reads it like any other, whatever the switch beside it says.
    private func settleFolder() -> Bool {
        guard isOn(\.folder) else { return folder.removeAll() }
        if isShut { return folder.removeAll() && isOverWithTheSettings }
        let isAllowed = permission(\.folder)
        return folder.sync(isAllowed: isAllowed) && isAllowed()
    }

    private func settleSpotlight() -> Bool {
        guard let spotlight else { return true }
        let mustForget = lock.withLock { () -> Bool in
            defer { spotlightMustForget = false }
            return spotlightMustForget
        }
        guard isOn(\.spotlight) else { return spotlight.clear() }
        if isShut { return spotlight.clear() && isOverWithTheSettings }
        let isAllowed = permission(\.spotlight)
        if mustForget || !isAllowed() {
            guard spotlight.clear(), isAllowed() else { return false }
        }
        return spotlight.sync(isAllowed: isAllowed) && isAllowed()
    }

    /// The vault's switch comes with the settings. Of the other locks nobody says when they end.
    private var isOverWithTheSettings: Bool { privacy().vaultLocked }

    private func lookAgain(_ surface: Surface) {
        let isNew = lock.withLock { () -> Bool in
            guard !surface.isWatchingLocks, !isStopped else { return false }
            surface.isWatchingLocks = true
            return true
        }
        guard isNew else { return }
        surface.queue.asyncAfter(deadline: .now() + lookAgainAfter) { [weak self] in
            guard let self else { return }
            self.lock.withLock { surface.isWatchingLocks = false }
            self.order(surface)
        }
    }
}

/// Tells when a file that decides about a surface changes below the recordings, whoever changed it:
/// audio that is evicted, or a session another process seals or deletes, is announced nowhere else.
final class MeetingFilesWatcher {
    private final class Listener {
        let onChange: () -> Void
        init(_ onChange: @escaping () -> Void) { self.onChange = onChange }
    }

    private var stream: FSEventStreamRef?

    init?(_ root: URL, onChange: @escaping () -> Void) {
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passRetained(Listener(onChange)).toOpaque(), retain: nil,
            release: { info in info.map { Unmanaged<Listener>.fromOpaque($0).release() } }, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
            guard let info else { return }
            let paths = unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []
            let unsure = FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagRootChanged)
            let isFolder = FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir)
            let matters = (0..<count).contains { index in
                flags[index] & (unsure | isFolder) != 0 || (index < paths.count && MeetingFilesWatcher.matters(paths[index]))
            }
            if matters { Unmanaged<Listener>.fromOpaque(info).takeUnretainedValue().onChange() }
        }
        let options = kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagWatchRoot
            | kFSEventStreamCreateFlagUseCFTypes
        guard let stream = FSEventStreamCreate(
            nil, callback, &context, [root.path] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.2,
            FSEventStreamCreateFlags(options)) else { return nil }
        self.stream = stream
        FSEventStreamSetDispatchQueue(stream, DispatchQueue(label: "yap.surface.watcher", qos: .utility))
        FSEventStreamStart(stream)
    }

    deinit {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }

    /// Not the sound and the lines a recording under way adds every few seconds.
    static func matters(_ path: String) -> Bool {
        let name = (path as NSString).lastPathComponent.lowercased()
        return ["transcript.json", "summary.json", "audio.m4a", "audio.wav", "vault.json", "recording.lock"].contains(name)
            || name.hasSuffix(".yapenc")
    }
}
