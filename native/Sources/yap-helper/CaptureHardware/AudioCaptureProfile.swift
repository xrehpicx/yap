import CoreAudio
import Foundation

/// A process CoreAudio knows, with whose it is.
struct AudioProcess: Equatable, Sendable {
    var object: AudioObjectID
    var pid: pid_t
    /// Its own bundle identifier, and that of the app its program is inside of: a browser's helper
    /// is the browser's.
    var owners: [String]
    var isPlaying = false
    var hasMicrophone = false

    func isOne(of bundleIDs: some Sequence<String>) -> Bool {
        let mine = owners.map { $0.lowercased() }
        return bundleIDs.contains { raw in
            let id = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return !id.isEmpty && mine.contains { $0 == id || $0.hasPrefix(id + ".") }
        }
    }
}

/// What the user has set about which apps are heard. `excluded` is `Config.ambientExcludedApps`
/// and nothing else.
struct AudioCaptureRules: Equatable, Sendable {
    var excluded: [String] = []
    /// While an app is on a call, hear that call and nothing else this Mac plays.
    var callsAlone = true
    /// Silent, and not recorded, while a meeting is.
    var muted: [String] = []
}

/// The rules as they are now, for taps on their own threads.
final class AudioCapturePolicy: @unchecked Sendable {
    static let shared = AudioCapturePolicy()

    private let lock = NSLock()
    private var current = AudioCaptureRules()
    private var listeners: [Int: @Sendable () -> Void] = [:]
    private var lastListener = 0

    var rules: AudioCaptureRules { lock.withLock { current } }

    func set(_ rules: AudioCaptureRules) {
        let told: [@Sendable () -> Void] = lock.withLock {
            guard current != rules else { return [] }
            current = rules
            return Array(listeners.values)
        }
        told.forEach { $0() }
    }

    func listen(_ listener: @escaping @Sendable () -> Void) -> Int {
        lock.withLock {
            lastListener += 1
            listeners[lastListener] = listener
            return lastListener
        }
    }

    func stopListening(_ number: Int) { _ = lock.withLock { listeners.removeValue(forKey: number) } }
}

/// Which processes a tap hears.
struct AudioTapPlan: Equatable, Sendable {
    enum Scope: Equatable, Sendable {
        case only([AudioObjectID])
        case allBut([AudioObjectID])
    }

    var scope: Scope
    /// Never heard, whatever the scope: Yap itself, what is left out, and what is muted.
    var forbidden: Set<AudioObjectID>
    /// Silenced on this Mac for as long as it is recorded.
    var muted: [AudioObjectID]

    func hears(_ object: AudioObjectID) -> Bool {
        switch scope {
        case .only(let objects): return objects.contains(object)
        case .allBut(let objects): return !objects.contains(object)
        }
    }
}

/// Decides what a tap hears. No CoreAudio in it.
enum AudioCaptureProfileResolver {
    struct CallApp: Sendable {
        /// The app, and the services of the system its calls go through.
        let bundleIDs: [String]
        /// It does much besides calling, so it is on a call only while it has the microphone.
        let needsMicrophone: Bool
    }

    static let callApps: [CallApp] = [
        CallApp(bundleIDs: ["us.zoom.xos"], needsMicrophone: false),
        CallApp(bundleIDs: ["com.microsoft.teams", "com.microsoft.teams2"], needsMicrophone: false),
        CallApp(bundleIDs: ["com.cisco.webexmeetingsapp", "com.webex.meetingmanager", "Cisco-Systems.Spark"], needsMicrophone: false),
        CallApp(bundleIDs: ["com.apple.FaceTime", "com.apple.avconferenced", "com.apple.TelephonyUtilities"], needsMicrophone: true),
        CallApp(bundleIDs: ["com.tinyspeck.slackmacgap"], needsMicrophone: true),
        CallApp(bundleIDs: ["com.hnc.Discord"], needsMicrophone: true),
        CallApp(bundleIDs: ["net.whatsapp.WhatsApp"], needsMicrophone: true),
        CallApp(bundleIDs: ["org.whispersystems.signal-desktop"], needsMicrophone: true),
        CallApp(bundleIDs: ["ru.keepcoder.Telegram"], needsMicrophone: true),
        CallApp(bundleIDs: ["com.skype.skype"], needsMicrophone: true),
        // Browsers. A page's sound and microphone are in a helper.
        CallApp(bundleIDs: ["com.apple.Safari", "com.apple.WebKit"], needsMicrophone: true),
        CallApp(bundleIDs: ["com.google.Chrome", "com.google.Chrome.beta", "com.google.Chrome.canary"], needsMicrophone: true),
        CallApp(bundleIDs: ["org.chromium.Chromium"], needsMicrophone: true),
        CallApp(bundleIDs: ["company.thebrowser.Browser"], needsMicrophone: true),
        CallApp(bundleIDs: ["company.thebrowser.dia"], needsMicrophone: true),
        CallApp(bundleIDs: ["com.microsoft.edgemac"], needsMicrophone: true),
        CallApp(bundleIDs: ["com.brave.Browser"], needsMicrophone: true),
        CallApp(bundleIDs: ["org.mozilla.firefox", "org.mozilla.plugincontainer"], needsMicrophone: true),
        CallApp(bundleIDs: ["com.operasoftware.Opera"], needsMicrophone: true),
        CallApp(bundleIDs: ["com.vivaldi.Vivaldi"], needsMicrophone: true),
        CallApp(bundleIDs: ["com.kagi.kagimacOS"], needsMicrophone: true),
    ]

    /// `bundleIDs` with the system services that play and record for them: leaving Safari out has
    /// to leave out the process its pages are heard from.
    static func withServices(_ bundleIDs: [String]) -> [String] {
        let services = callApps.filter { app in
            app.bundleIDs.count > 1 && bundleIDs.contains { $0.caseInsensitiveCompare(app.bundleIDs[0]) == .orderedSame }
        }
        return bundleIDs + services.flatMap(\.bundleIDs)
    }

    /// - Parameters:
    ///   - alsoExcluded: left out besides `rules.excluded`, as media players are in Auto.
    ///   - mutes: false for Ambient, which would silence an app all day, and while paused.
    static func plan(
        processes: [AudioProcess], rules: AudioCaptureRules, alsoExcluded: Set<String> = [], mutes: Bool,
        ownPID: pid_t = getpid(), ownBundleIDs: Set<String> = CallAudioGuard.ownBundleIDs
    ) -> AudioTapPlan {
        let own = processes.filter { $0.pid == ownPID || $0.isOne(of: ownBundleIDs) }
        let others = processes.filter { $0.pid != ownPID && !$0.isOne(of: ownBundleIDs) }

        let chosen = withServices(rules.excluded)
        let excluded = others.filter { $0.isOne(of: chosen) }
        let media = others.filter { $0.isOne(of: alsoExcluded) }
        let left = others.filter { !$0.isOne(of: chosen) }

        let talking = left.filter { $0.hasMicrophone && isOnACall($0, ownPID: ownPID, ownBundleIDs: ownBundleIDs) }
        let active = activeCalls(talking: talking, playing: left.filter(\.isPlaying))
        let calls = left.filter { process in active.contains { process.isOne(of: $0.bundleIDs) } }
        let callObjects = Set(calls.map(\.object))

        // Nobody is made unable to hear the call they are on.
        let quiet = left.filter { $0.isOne(of: rules.muted) && !callObjects.contains($0.object) }
        let muted = mutes ? quiet : []

        let forbidden = Set((own + excluded + media + quiet).map(\.object))
        let heard = callObjects.subtracting(forbidden).sorted()
        let scope: AudioTapPlan.Scope = rules.callsAlone && !heard.isEmpty ? .only(heard) : .allBut(forbidden.sorted())
        return AudioTapPlan(scope: scope, forbidden: forbidden, muted: muted.map(\.object).sorted())
    }

    /// The call apps a tap may be narrowed to. None when somebody unknown has the microphone, or when
    /// only a sound speaks for a call and another app that could be the call plays as well: hearing
    /// everything loses no call, and hearing the wrong app does.
    private static func activeCalls(talking: [AudioProcess], playing: [AudioProcess]) -> [CallApp] {
        guard talking.allSatisfy({ process in callApps.contains { process.isOne(of: $0.bundleIDs) } }) else { return [] }
        let withMicrophone = callApps.filter { app in talking.contains { $0.isOne(of: app.bundleIDs) } }
        let sounding = callApps.filter { app in playing.contains { $0.isOne(of: app.bundleIDs) } }
        if withMicrophone.isEmpty, sounding.contains(where: \.needsMicrophone) { return [] }
        return callApps.filter { app in
            let id = app.bundleIDs[0]
            return withMicrophone.contains { $0.bundleIDs[0] == id }
                || (!app.needsMicrophone && sounding.contains { $0.bundleIDs[0] == id })
        }
    }

    /// By the rule that keeps Yap's clicks out of calls: macOS's own listeners are not on one.
    private static func isOnACall(_ process: AudioProcess, ownPID: pid_t, ownBundleIDs: Set<String>) -> Bool {
        process.owners.contains {
            CallAudioGuard.mayBeOnACall(.init(pid: process.pid, bundleID: $0), ownPID: ownPID, ownBundleIDs: ownBundleIDs)
        }
    }
}

/// When a tap that is open has to be made again, now that the processes are others.
struct AudioTapPlanner {
    enum Step: Equatable {
        case keep
        case rebuild
        /// Look again after this many seconds: it may be a sound that is over by then.
        case wait(TimeInterval)
    }

    /// A chime of a call app must not cost the rest of what is playing.
    static let settling: TimeInterval = 1

    private(set) var open: AudioTapPlan?
    private var next: (scope: AudioTapPlan.Scope, since: TimeInterval)?

    mutating func opened(_ plan: AudioTapPlan?) {
        open = plan
        next = nil
    }

    mutating func consider(_ plan: AudioTapPlan, at now: TimeInterval) -> Step {
        guard let open else { return .rebuild }
        guard plan.scope != open.scope else {
            next = nil
            self.open = plan
            return .keep
        }
        // At once when the tap hears somebody it must not, and when a call gets another process.
        if plan.forbidden.contains(where: open.hears) { return .rebuild }
        if case .only(let old) = open.scope, case .only(let new) = plan.scope, Set(new).isSuperset(of: old) { return .rebuild }
        if case .allBut = open.scope, case .allBut = plan.scope { return .rebuild }
        guard let next, next.scope == plan.scope else {
            self.next = (plan.scope, now)
            return .wait(Self.settling)
        }
        let left = Self.settling - (now - next.since)
        return left > 0.01 ? .wait(left) : .rebuild
    }
}
