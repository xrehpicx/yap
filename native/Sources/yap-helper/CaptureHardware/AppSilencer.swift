import CoreAudio
import Foundation

/// Keeps some apps silent on this Mac for as long as it lives, with a tap of their own that mutes
/// what it reads (`mutedWhenTapped`). What is read is not looked at: it goes nowhere.
///
/// When Yap quits or crashes macOS takes the tap away, and the apps are heard again.
@available(macOS 14.2, *)
final class AppSilencer {
    /// What is asked of CoreAudio, each nil or false when it would not. A test brings its own.
    struct System {
        var makeTap: (CATapDescription) -> AudioObjectID? = { description in
            var tap = AudioObjectID(kAudioObjectUnknown)
            guard AudioHardwareCreateProcessTap(description, &tap) == noErr, tap != kAudioObjectUnknown else { return nil }
            return tap
        }
        var makeDevice: ([String: Any]) -> AudioObjectID? = { description in
            var device = AudioObjectID(kAudioObjectUnknown)
            guard AudioHardwareCreateAggregateDevice(description as CFDictionary, &device) == noErr,
                  device != kAudioObjectUnknown
            else { return nil }
            return device
        }
        var makeReader: (AudioObjectID) -> AudioDeviceIOProcID? = { device in
            var reader: AudioDeviceIOProcID?
            guard AudioDeviceCreateIOProcIDWithBlock(&reader, device, nil, { _, _, _, _, _ in }) == noErr else { return nil }
            return reader
        }
        var start: (AudioObjectID, AudioDeviceIOProcID) -> Bool = { AudioDeviceStart($0, $1) == noErr }
        var stop: (AudioObjectID, AudioDeviceIOProcID) -> Void = { _ = AudioDeviceStop($0, $1) }
        var destroyReader: (AudioObjectID, AudioDeviceIOProcID) -> Void = { _ = AudioDeviceDestroyIOProcID($0, $1) }
        var destroyDevice: (AudioObjectID) -> Void = { _ = AudioHardwareDestroyAggregateDevice($0) }
        var destroyTap: (AudioObjectID) -> Void = { _ = AudioHardwareDestroyProcessTap($0) }
    }

    let objects: [AudioObjectID]
    private let system: System
    private var tap: AudioObjectID?
    private var device: AudioObjectID?
    private var reader: AudioDeviceIOProcID?

    /// Nil when CoreAudio would not, and then they are heard as before and nothing made for it is left.
    init?(_ objects: [AudioObjectID], system: System = System()) {
        self.objects = objects
        self.system = system
        guard !objects.isEmpty else { return nil }
        var succeeded = false
        defer { if !succeeded { tearDown() } }

        let description = CATapDescription(monoMixdownOfProcesses: objects)
        description.name = "Yap Muted Apps"
        description.isPrivate = true
        description.muteBehavior = .mutedWhenTapped
        guard let tap = system.makeTap(description) else { return nil }
        self.tap = tap

        var aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey as String: "Yap Muted Apps",
            kAudioAggregateDeviceUIDKey as String: "com.yap-dictate.muted-apps.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey as String: true,
            kAudioAggregateDeviceIsStackedKey as String: false,
            kAudioAggregateDeviceTapAutoStartKey as String: true,
        ]
        let part: [String: Any] = [
            kAudioSubTapUIDKey as String: description.uuid.uuidString,
            kAudioSubTapDriftCompensationKey as String: true,
        ]
        aggregate[kAudioAggregateDeviceTapListKey as String] = [part]
        if let output = CoreAudioProcessTapCapture.defaultOutputDeviceUID() {
            aggregate[kAudioAggregateDeviceMainSubDeviceKey as String] = output
            aggregate[kAudioAggregateDeviceSubDeviceListKey as String] = [[kAudioSubDeviceUIDKey as String: output]]
        }
        guard let device = system.makeDevice(aggregate) else { return nil }
        self.device = device
        guard let reader = system.makeReader(device) else { return nil }
        self.reader = reader
        guard system.start(device, reader) else { return nil }
        succeeded = true
    }

    /// Takes away whatever was made, last first. Each is let go of as it goes: `deinit` also runs
    /// after an `init` that failed once everything had a value, and must find nothing left to do.
    private func tearDown() {
        if let device {
            if let reader {
                system.stop(device, reader)
                system.destroyReader(device, reader)
            }
            system.destroyDevice(device)
        }
        if let tap { system.destroyTap(tap) }
        reader = nil
        device = nil
        tap = nil
    }

    deinit { tearDown() }
}
