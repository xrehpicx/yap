import CoreAudio
import Foundation

/// Keeps some apps silent on this Mac for as long as it lives, with a tap of their own that mutes
/// what it reads (`mutedWhenTapped`). What is read is not looked at: it goes nowhere.
///
/// When Yap quits or crashes macOS takes the tap away, and the apps are heard again.
@available(macOS 14.2, *)
final class AppSilencer {
    let objects: [AudioObjectID]
    private var tap = AudioObjectID(kAudioObjectUnknown)
    private var device = AudioObjectID(kAudioObjectUnknown)
    private var reader: AudioDeviceIOProcID?

    /// Nil when CoreAudio would not, and then they are heard as before.
    init?(_ objects: [AudioObjectID]) {
        self.objects = objects
        guard !objects.isEmpty else { return nil }
        let description = CATapDescription(monoMixdownOfProcesses: objects)
        description.name = "Yap Muted Apps"
        description.isPrivate = true
        description.muteBehavior = .mutedWhenTapped
        guard AudioHardwareCreateProcessTap(description, &tap) == noErr, tap != kAudioObjectUnknown else { return nil }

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
        guard AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &device) == noErr,
              AudioDeviceCreateIOProcIDWithBlock(&reader, device, nil, { _, _, _, _, _ in }) == noErr,
              AudioDeviceStart(device, reader) == noErr
        else { return nil }
    }

    deinit {
        if device != kAudioObjectUnknown {
            if let reader {
                AudioDeviceStop(device, reader)
                AudioDeviceDestroyIOProcID(device, reader)
            }
            AudioHardwareDestroyAggregateDevice(device)
        }
        if tap != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tap) }
    }
}
