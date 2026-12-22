import CoreAudio
import Foundation

/// Keeps Yap's clicks out of other people's calls.
///
/// On a Mac's own speakers a click goes straight back into its microphone, and with it into
/// whatever call is using that microphone. So a sound is left out when both hold: the sound
/// would come out of the built-in speakers, and an app other than Yap has the microphone.
/// On headphones nobody else hears it, and it always plays.
///
/// `allowsSound` is the rule, with no CoreAudio in it. What it is given is read from
/// CoreAudio at the bottom of the file, each time a sound is about to play.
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

    // MARK: What CoreAudio says

    /// Whether a sound may play right now. A handful of property reads: a millisecond or so,
    /// and with headphones on not even the list of processes is asked for.
    static func allowsSoundNow() -> Bool {
        allowsSound(output: currentOutputRoute(), microphoneUsers: currentMicrophoneUsers())
    }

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
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = address(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return nil }
        guard size > 0 else { return [] }
        var processes = [AudioObjectID](
            repeating: AudioObjectID(kAudioObjectUnknown), count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &processes) == noErr else { return nil }
        // The list can have become shorter between the two calls.
        return processes.prefix(Int(size) / MemoryLayout<AudioObjectID>.size).compactMap { process in
            guard let isRunning: UInt32 = read(process, kAudioProcessPropertyIsRunningInput, into: 0), isRunning != 0,
                  let pid: pid_t = read(process, kAudioProcessPropertyPID, into: 0)
            else { return nil }
            return MicrophoneUser(pid: pid, bundleID: readString(process, kAudioProcessPropertyBundleID))
        }
    }

    private static func address(
        _ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    /// One fixed-size property; `nil` when the object does not have it.
    private static func read<Value: FixedWidthInteger>(
        _ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, into initial: Value
    ) -> Value? {
        var address = address(selector, scope: scope)
        var value = initial
        var size = UInt32(MemoryLayout<Value>.size)
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func readString(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String {
        var address = address(selector)
        var value: CFString?
        var size = UInt32(MemoryLayout<CFString?>.size)
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0)
        }
        return status == noErr ? (value as String?) ?? "" : ""
    }
}
