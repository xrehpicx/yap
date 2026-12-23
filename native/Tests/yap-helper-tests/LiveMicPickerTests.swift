import CoreAudio
import XCTest
@testable import yap_helper

/// The microphone button on the live decks: what it lists, and that a choice moves the recording
/// and is not moved away from.
final class LiveMicPickerTests: XCTestCase {
    private typealias Device = AmbientAudioRouter.AudioInputDevice

    private let mac = Device(
        deviceID: 1, name: "MacBook Pro Microphone", transportType: kAudioDeviceTransportTypeBuiltIn, isRunningSomewhere: false)
    private let pods = Device(
        deviceID: 2, name: "Sam’s AirPods Pro", transportType: kAudioDeviceTransportTypeBluetooth, isRunningSomewhere: false)
    private let usb = Device(
        deviceID: 3, name: "Shure MV7", transportType: kAudioDeviceTransportTypeUSB, isRunningSomewhere: false)
    private let tap = Device(
        deviceID: 4, name: "Yap Meeting Tap Device", transportType: kAudioDeviceTransportTypeAggregate, isRunningSomewhere: true)

    func testItListsMicrophonesAndNotYapsOwnDevices() {
        func list(closed: Bool) -> [LiveMicInput] {
            LiveMicInput.list(
                .init(defaultInput: mac, allInputs: [usb, tap, pods, mac], isClamshellClosed: closed), uid: { "uid-\($0)" })
        }
        XCTAssertEqual(list(closed: false).map(\.id), [1, 2, 3])
        XCTAssertEqual(list(closed: false).map(\.kind), [.builtIn, .bluetooth, .wired])
        XCTAssertEqual(list(closed: false).map(\.uid), ["uid-1", "uid-2", "uid-3"])
        XCTAssertEqual(list(closed: true).map(\.id), [2, 3], "under a closed lid it hears the desk")
        for input in list(closed: false) {
            XCTAssertNotNil(NSImage(systemSymbolName: input.symbol, accessibilityDescription: nil), input.symbol)
        }
    }

    func testAmbientUsesThePickedMicrophoneBeforeAnythingElse() {
        func route(_ picked: Device?, closed: Bool = false) -> AudioDeviceID? {
            let snapshot = AmbientAudioRouter.HardwareSnapshot(
                defaultInput: pods, allInputs: [mac, pods, usb], isClamshellClosed: closed)
            guard case .capture(let id, _) = AmbientAudioRouter.resolveRoute(snapshot: snapshot, picked: picked) else { return nil }
            return id
        }
        XCTAssertEqual(route(nil), mac.deviceID, "AirPods are spared until somebody asks for them")
        XCTAssertEqual(route(pods), pods.deviceID)
        XCTAssertEqual(route(usb), usb.deviceID)
        XCTAssertEqual(route(mac, closed: true), usb.deviceID)
    }

    func testThePickerShowsAChoiceAtOnceAndMakesItOnce() {
        let inputs = LiveMicInput.list(
            .init(defaultInput: mac, allInputs: [mac, usb], isClamshellClosed: false), uid: { "\($0)" })
        var picks: [String?] = []
        let picker = LiveMicPickerModel(note: "", read: { .init() }, select: { picks.append($0?.uid) })
        picker.applyPreview(.init(inputs: inputs, currentID: 1, pickedID: nil))
        XCTAssertEqual(picker.state.current?.name, "MacBook Pro Microphone")
        picker.pick(nil)
        XCTAssertEqual(picks, [], "it is Automatic already")
        picker.pick(inputs[1])
        picker.pick(inputs[1])
        XCTAssertEqual(picker.state.pickedID, 3)
        picker.pick(nil)
        XCTAssertEqual(picks, ["3", nil])
    }

    func testARecordingThatIsNotOnHasNoMicrophoneToMove() {
        let recorder = MeetingRecorder()
        recorder.selectMicrophone(3)
        XCTAssertNil(recorder.pickedMicID)
        XCTAssertNil(recorder.openMicID)
    }
}
