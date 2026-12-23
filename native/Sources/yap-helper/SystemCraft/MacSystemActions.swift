import CoreGraphics
import Foundation

/// What is locked at this moment. Asked again every time, never kept: a lock that comes on between
/// two questions has to be seen by the second.
struct MacSystemPrivacy: Equatable, Sendable {
    /// Ambient's Privacy Mute (the Privacy Lock) is on, or was just asked for.
    var privacyLocked: Bool
    /// The Ambient Vault is on.
    var vaultLocked: Bool
    /// The screen is locked, or somebody else is at this Mac.
    var macLocked: Bool

    var isClosed: Bool { privacyLocked || vaultLocked || macLocked }

    static let open = MacSystemPrivacy(privacyLocked: false, vaultLocked: false, macLocked: false)
    /// Before anybody could be asked.
    static let closed = MacSystemPrivacy(privacyLocked: true, vaultLocked: true, macLocked: true)

    static var isMacLocked: Bool {
        !PhoneSyncPasteTarget.sessionUnlocked(CGSessionCopyCurrentDictionary() as? [String: Any])
    }
}

/// What macOS may ask of Yap, whichever way it asks: a Service, a hardware button, a widget or a
/// Shortcut. `AppDelegate` fills it in once, and each action keeps the checks of the hotkey, menu
/// item or button it stands in for.
///
/// Called on the main thread, except the ones marked `@Sendable`. Nothing that goes through here
/// is ever logged.
struct MacSystemActions {
    // Meetings
    var isRecordingMeeting: () -> Bool = { false }
    /// False when it could not be started.
    var startMeeting: () -> Bool = { false }
    var stopMeeting: () -> Void = {}
    /// Bookmarks this second of the meeting being recorded. False when there is none.
    var markMoment: () -> Bool = { false }
    /// Pins `text` to this second of the meeting being recorded. False when there is none.
    var pinNote: (_ text: String) -> Bool = { _ in false }

    // Dictation
    var pushToTalkDown: () -> Void = {}
    var pushToTalkUp: () -> Void = {}

    // Ambient
    var setPrivacyMute: (_ on: Bool) -> Void = { _ in }
    var openQuickCatchUp: () -> Void = {}

    // Playback
    /// Moves the recording that was played last by this many seconds. False when none is open.
    var jogPlayback: (_ seconds: Double) -> Bool = { _ in false }

    // Text and files
    /// The text rewritten by the model on this Mac, past the rewrite guard. Nil when it gave no answer.
    var rewriteText: @Sendable (_ text: String, _ bundleID: String?) async -> String? = { _, _ in nil }
    var readAloud: (_ text: String) -> Void = { _ in }
    var transcribeFile: (_ url: URL) -> Void = { _ in }

    // The library
    var searchMeetings: (_ query: String) -> Void = { _ in }
    var openMeeting: (_ id: String) -> Void = { _ in }

    // The app around them
    /// What is locked now. Any thread.
    var privacy: @Sendable () -> MacSystemPrivacy = { .closed }
    /// How often anything was locked or forgotten so far (`MacPrivacyEpoch`). Any thread.
    var privacyEpoch: @Sendable () -> UInt64 = { 0 }
    /// A short message in Yap's floating indicator. Never anything the user said, selected or named.
    var notify: (_ symbol: String, _ title: String, _ detail: String?) -> Void = { _, _, _ in }
    /// Yap itself starts or stops being heard, other than through `Speaker`: what its microphones
    /// pick up meanwhile is left out of every recording and transcript.
    var setReadBackActive: (_ on: Bool) -> Void = { _ in }
}

/// One group of system features, with its place in the app's life. Main thread.
protocol MacSystemPack: AnyObject {
    /// Once, at the end of launch.
    func install(_ actions: MacSystemActions, config: Config)
    func configChanged(from old: Config, to new: Config)
    /// The dictation key went down. Must return at once.
    func dictationWillBegin(config: Config)
    /// Text the user asked by hand to hear. True when this pack takes it, instead of `Speaker`.
    func readAloud(_ text: String) -> Bool
    /// The user wants quiet (Esc, or the Read Aloud shortcut). True when this pack was speaking.
    func stopSpeaking() -> Bool
    /// Something was locked or forgotten just now: what is under way with anything private ends,
    /// and none of it is used.
    func privacyClosed()
    func shutdown()
}

extension MacSystemPack {
    func install(_ actions: MacSystemActions, config: Config) {}
    func configChanged(from old: Config, to new: Config) {}
    func dictationWillBegin(config: Config) {}
    func readAloud(_ text: String) -> Bool { false }
    func stopSpeaking() -> Bool { false }
    func privacyClosed() {}
    func shutdown() {}
}

/// Every pack, as the one thing `AppDelegate` holds. A new pack is one more line here.
final class MacSystemPacks {
    let craft = SystemCraftPack()
    let captureHardware = CaptureHardwarePack()
    let systemSurface = SystemSurfacePack()

    private(set) lazy var all: [any MacSystemPack] = [craft, captureHardware, systemSurface]
    private var isInstalled = false

    func install(_ actions: MacSystemActions, config: Config) {
        guard !isInstalled else { return }
        isInstalled = true
        all.forEach { $0.install(actions, config: config) }
    }

    /// Nothing before `install`, which is given the settings as they are then.
    func configChanged(from old: Config, to new: Config) {
        guard isInstalled else { return }
        all.forEach { $0.configChanged(from: old, to: new) }
    }

    func dictationWillBegin(config: Config) {
        guard isInstalled else { return }
        all.forEach { $0.dictationWillBegin(config: config) }
    }

    func readAloud(_ text: String) -> Bool {
        isInstalled && all.contains { $0.readAloud(text) }
    }

    @discardableResult
    func stopSpeaking() -> Bool {
        guard isInstalled else { return false }
        return all.reduce(false) { $1.stopSpeaking() || $0 }
    }

    func privacyClosed() {
        guard isInstalled else { return }
        all.forEach { $0.privacyClosed() }
    }

    func shutdown() {
        guard isInstalled else { return }
        isInstalled = false
        all.reversed().forEach { $0.shutdown() }
    }
}
