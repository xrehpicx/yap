import CoreAudio
import Foundation

/// Keeps Yap's clicks out of other people's calls.
///
/// On a Mac's own speakers a click goes straight back into its microphone, and with it into
/// whatever call is using that microphone. So a sound is left out when both hold: the sound
/// would come out of the built-in speakers, and an app other than Yap has the microphone.
/// On headphones nobody else hears it, and it always plays.
///
/// `allowsSound` is the rule, with no CoreAudio in it. Asking CoreAudio can take a tenth of
/// a second, which a key press must not wait for: `CallAudioMonitor` asks in the background,
/// whenever something changes, and a sound only looks at the latest answer.
enum CallAudioGuard {
    enum OutputRoute: Equatable, Sendable {
        case builtInSpeakers
        /// Whatever is plugged into the Mac's own headphone jack.
        case wiredHeadphones
        /// AirPods, USB, a display, a virtual device.
        case external
        /// CoreAudio did not say.
        case unknown
    }

    /// A process with audio coming in.
    struct MicrophoneUser: Equatable, Sendable {
        let pid: pid_t
        let bundleID: String
    }

    // MARK: The rule

    /// - Parameter microphoneUsers: who has audio coming in right now, asked only when the
    ///   answer matters. `nil` when this macOS cannot say: Yap then plays its sounds, as it
    ///   did before it could look.
    static func allowsSound(
        output: OutputRoute,
        microphoneUsers: @autoclosure () -> [MicrophoneUser]?,
        ownPID: pid_t = getpid(),
        ownBundleIDs: Set<String> = ownBundleIDs
    ) -> Bool {
        guard output == .builtInSpeakers, let users = microphoneUsers() else { return true }
        return !users.contains { mayBeOnACall($0, ownPID: ownPID, ownBundleIDs: ownBundleIDs) }
    }

    /// Any app but Yap counts, a browser's helper process included: that is where Meet runs.
    /// macOS itself does not. Some of its services listen for hours ("Hey Siri", Voice
    /// Control), and Yap would fall silent for good; only Apple's calls and Safari's count.
    static func mayBeOnACall(_ user: MicrophoneUser, ownPID: pid_t, ownBundleIDs: Set<String>) -> Bool {
        guard user.pid != ownPID, !ownBundleIDs.contains(user.bundleID) else { return false }
        // A service or a tool with no app around it.
        guard !user.bundleID.isEmpty, !user.bundleID.hasPrefix("systemsoundserver") else { return false }
        if user.bundleID.hasPrefix("com.apple.") {
            return appleCallBundleIDs.contains(user.bundleID)
        }
        return true
    }

    static let ownBundleIDs: Set<String> = Set(["com.yap-dictate.app", Bundle.main.bundleIdentifier].compactMap { $0 })

    /// FaceTime and iPhone calls go through services of their own, and a page in Safari uses
    /// the microphone from WebKit's.
    static let appleCallBundleIDs: Set<String> = [
        "com.apple.FaceTime", "com.apple.avconferenced", "com.apple.TelephonyUtilities",
        "com.apple.Safari", "com.apple.WebKit.GPU",
    ]

    /// The Mac's speakers and its headphone jack are both "built in". Older Macs have one
    /// device for the two and say which is in use; newer ones have a device for each.
    static func route(transport: UInt32?, dataSource: UInt32?, name: String) -> OutputRoute {
        guard let transport, transport != kAudioDeviceTransportTypeUnknown else { return .unknown }
        guard transport == kAudioDeviceTransportTypeBuiltIn else { return .external }
        if dataSource == headphoneSource || name.localizedCaseInsensitiveContains("headphone") {
            return .wiredHeadphones
        }
        return .builtInSpeakers
    }

    private static let headphoneSource: UInt32 = 0x6864_706E  // 'hdpn'

    // MARK: The latest answer

    private static let monitor: CallAudioMonitor = {
        let queue = DispatchQueue(label: "com.yap-dictate.call-audio-guard", qos: .utility)
        let changes = CallAudioChanges(queue: queue)
        let monitor = CallAudioMonitor(queue: queue) {
            // Listened to first and read second, so that nothing changes unseen in between.
            changes.follow()
            return allowsSound(output: currentOutputRoute(), microphoneUsers: currentMicrophoneUsers())
        }
        changes.onChange = { [weak monitor] in monitor?.refresh() }
        return monitor
    }()

    /// Finds out in the background, so that the first sound already has an answer to look at.
    static func startWatching() {
        monitor.refresh()
    }

    /// Whether a sound may play right now. Never waits for CoreAudio.
    static func allowsSoundNow() -> Bool {
        monitor.allowsSound
    }

    // MARK: What CoreAudio says

    /// Where a sound comes out: the default output device.
    static func currentOutputRoute() -> OutputRoute {
        guard let device: AudioDeviceID = read(
            AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, into: 0
        ), device != kAudioObjectUnknown else { return .unknown }
        return route(
            transport: read(device, kAudioDevicePropertyTransportType, into: 0),
            dataSource: read(device, kAudioDevicePropertyDataSource, scope: kAudioDevicePropertyScopeOutput, into: 0),
            name: readString(device, kAudioObjectPropertyName)
        )
    }

    /// `nil` before macOS 14.2, which is when Yap can rely on CoreAudio naming the processes
    /// that use it, and when it will not say. A device that is merely "running somewhere"
    /// is no help: Yap itself is what runs it while a take is being recorded.
    static func currentMicrophoneUsers() -> [MicrophoneUser]? {
        guard #available(macOS 14.2, *) else { return nil }
        return processObjects()?.compactMap { process in
            guard let isRunning: UInt32 = read(process, kAudioProcessPropertyIsRunningInput, into: 0), isRunning != 0,
                  let pid: pid_t = read(process, kAudioProcessPropertyPID, into: 0)
            else { return nil }
            return MicrophoneUser(pid: pid, bundleID: readString(process, kAudioProcessPropertyBundleID))
        }
    }

    /// Every process CoreAudio knows, with audio running or not.
    @available(macOS 14.2, *)
    fileprivate static func processObjects() -> [AudioObjectID]? {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = address(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return nil }
        guard size > 0 else { return [] }
        var processes = [AudioObjectID](
            repeating: AudioObjectID(kAudioObjectUnknown), count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &processes) == noErr else { return nil }
        // The list can have become shorter between the two calls.
        return Array(processes.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }

    fileprivate static func address(
        _ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    /// One fixed-size property; `nil` when the object does not have it.
    fileprivate static func read<Value: FixedWidthInteger>(
        _ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, into initial: Value
    ) -> Value? {
        var address = address(selector, scope: scope)
        var value = initial
        var size = UInt32(MemoryLayout<Value>.size)
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    /// CoreAudio hands over a string that is the caller's to release.
    private static func readString(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String {
        var address = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0)
        }
        guard status == noErr, let value else { return "" }
        return value.takeRetainedValue() as String
    }
}

// MARK: - Knowing Beforehand

/// Keeps the latest answer to "may a sound play?" where it can be had at once. Finding it
/// out happens on `queue`, one time after another, and never on the thread that asks.
final class CallAudioMonitor: @unchecked Sendable {
    /// Changes are told as they happen. This is for one that was not: an answer this old is
    /// still given, and looked up again for the sound after it.
    static let timeToLive: Duration = .seconds(2)

    private let queue: DispatchQueue
    private let timeToLive: Duration
    private let now: @Sendable () -> ContinuousClock.Instant
    private let findOut: () -> Bool

    /// Held for a few loads and stores, never while CoreAudio is asked.
    private let lock = NSLock()
    /// Until the first answer is in, Yap plays its sounds, as when macOS cannot say.
    private var answer = true
    private var askedAt: ContinuousClock.Instant?
    private var isRefreshScheduled = false

    init(
        queue: DispatchQueue,
        timeToLive: Duration = CallAudioMonitor.timeToLive,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
        findOut: @escaping () -> Bool
    ) {
        self.queue = queue
        self.timeToLive = timeToLive
        self.now = now
        self.findOut = findOut
    }

    var allowsSound: Bool {
        let time = now()
        let (allowed, isOld) = lock.withLock {
            (answer, askedAt.map { $0.duration(to: time) >= timeToLive } ?? true)
        }
        if isOld { refresh() }
        return allowed
    }

    /// Asks again, in the background. Several changes at once are looked at once.
    func refresh() {
        let isFirst = lock.withLock {
            defer { isRefreshScheduled = true }
            return !isRefreshScheduled
        }
        guard isFirst else { return }
        queue.async { [self] in
            // Before asking: a change that comes in meanwhile has to be looked at again.
            lock.withLock { isRefreshScheduled = false }
            let time = now()
            let allowed = findOut()
            lock.withLock {
                answer = allowed
                askedAt = time
            }
        }
    }
}

/// Tells when an answer may have changed: another output, or a microphone in use by someone
/// else. Everything here happens on `queue`, where CoreAudio delivers its changes as well.
private final class CallAudioChanges: @unchecked Sendable {
    private struct Property: Hashable {
        var object: AudioObjectID
        var selector: AudioObjectPropertySelector
        var scope = kAudioObjectPropertyScopeGlobal
    }

    private let queue: DispatchQueue
    /// Set once, before anything is followed.
    var onChange: () -> Void = {}
    private var followed: Set<Property> = []
    /// One block for all of them; CoreAudio wants the same one back to stop.
    private lazy var listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.onChange() }

    init(queue: DispatchQueue) {
        self.queue = queue
    }

    /// Follows what matters now: other devices and processes than last time, perhaps.
    func follow() {
        // Before that, CoreAudio does not say who has the microphone, and nothing depends on it.
        guard #available(macOS 14.2, *) else { return }
        let wanted = properties()
        for property in followed.subtracting(wanted) {
            // A process that has quit took its listener with it; the error says only that.
            var address = CallAudioGuard.address(property.selector, scope: property.scope)
            AudioObjectRemovePropertyListenerBlock(property.object, &address, queue, listener)
            followed.remove(property)
        }
        for property in wanted.subtracting(followed) {
            var address = CallAudioGuard.address(property.selector, scope: property.scope)
            // One that fails is tried again next time.
            if AudioObjectAddPropertyListenerBlock(property.object, &address, queue, listener) == noErr {
                followed.insert(property)
            }
        }
    }

    @available(macOS 14.2, *)
    private func properties() -> Set<Property> {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var wanted: Set<Property> = [
            Property(object: system, selector: kAudioHardwarePropertyDefaultOutputDevice),
            Property(object: system, selector: kAudioHardwarePropertyDefaultInputDevice),
            Property(object: system, selector: kAudioHardwarePropertyProcessObjectList),
        ]
        if let output: AudioDeviceID = CallAudioGuard.read(system, kAudioHardwarePropertyDefaultOutputDevice, into: 0),
           output != kAudioObjectUnknown {
            // Headphones going into the jack of a Mac that has one device for both.
            wanted.insert(Property(
                object: output, selector: kAudioDevicePropertyDataSource, scope: kAudioDevicePropertyScopeOutput))
        }
        // On anything but the speakers every sound plays, whoever has the microphone.
        guard CallAudioGuard.currentOutputRoute() == .builtInSpeakers else { return wanted }
        if let input: AudioDeviceID = CallAudioGuard.read(system, kAudioHardwarePropertyDefaultInputDevice, into: 0),
           input != kAudioObjectUnknown {
            // An app that was already playing something and now joins a call.
            wanted.insert(Property(object: input, selector: kAudioDevicePropertyDeviceIsRunningSomewhere))
        }
        // An app that was already open joining a call does not change the list of processes.
        // Its "is running" does; "is running input" is there to read but tells nobody.
        for process in CallAudioGuard.processObjects() ?? [] {
            let pid: pid_t? = CallAudioGuard.read(process, kAudioProcessPropertyPID, into: 0)
            // Not Yap itself, whose every sound would count as a change.
            guard let pid, pid != getpid() else { continue }
            wanted.insert(Property(object: process, selector: kAudioProcessPropertyIsRunning))
        }
        return wanted
    }
}
