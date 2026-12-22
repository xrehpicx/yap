import XCTest
@testable import yap_helper

/// The Mac's copy of the status light in YapCore.
final class HardwareStatusLEDEngineTests: XCTestCase {
    /// Every way the two locks and Privacy Mute can stand that is not "all known to be off".
    private let closedGates: [HardwareLEDGate] = {
        let states: [Bool?] = [false, true, nil]
        return states.flatMap { privacy in
            states.flatMap { vault in states.map { HardwareLEDGate(privacyLockEnabled: privacy, vaultLocked: vault, privacyMuted: $0) } }
        }.filter { $0 != .open }
    }()

    private let muted = HardwareLEDGate(privacyLockEnabled: false, vaultLocked: false, privacyMuted: true)

    func testOnlyKnownOpenLocksWithoutAMuteAreOpen() {
        XCTAssertEqual(closedGates.count, 26)
        XCTAssertTrue(closedGates.allSatisfy { !$0.isOpen })
        XCTAssertTrue(HardwareLEDGate.open.isOpen)
    }

    func testLightTable() {
        // The same table as in `YapPY2Tests` in YapCore.
        let table: [(HardwareLEDInput, String, UInt32?, HardwareLEDPattern, String)] = [
            (.init(gate: .open), "idle", nil, .off, "Idle"),
            (.init(isRecording: true, gate: .open), "recording", 0xE5484D, .breathing(periodSeconds: 2.4), "Recording"),
            (.init(isAmbientListening: true, gate: .open), "ambientListening", 0x3EB4A0, .breathing(periodSeconds: 4), "Ambient listening is on"),
            (.init(isMicrophoneMuted: true, gate: .open), "microphoneMuted", 0xF5A623, .solid, "Microphone muted"),
            (.init(isRecording: true, gate: muted), "liveDuringPrivacyMute", 0xE93D82, .breathing(periodSeconds: 2.4), "Microphone is on during Privacy Mute. Recording. Privacy Mute is on"),
            (.init(gate: muted), "privacyMuted", 0xD97706, .solid, "Privacy Mute is on"),
            (.init(gate: .open, thermal: .serious), "overheating", 0xF76B15, .breathing(periodSeconds: 3), "Device is too warm"),
            (.init(gate: .open, batteryPercent: 20), "lowBattery", 0xF0D650, .breathing(periodSeconds: 3.6), "Battery is low"),
            (.init(gate: .unknown), "locked", 0xC2410C, .solid, "Locked for privacy"),
            (.init(gate: .open, isSyncing: true), "syncing", 0x3E8BF5, .breathing(periodSeconds: 2), "Syncing"),
            (.init(gate: .open, isPairedMacActive: true), "pairedMacActive", 0xDCE6F2, .solid, "Paired Mac is active")
        ]
        XCTAssertEqual(Set(table.map(\.1)), Set(HardwareLEDState.allCases.map(\.rawValue)))
        for (input, state, rgb, pattern, label) in table {
            let light = HardwareStatusLEDEngine.indicator(input)
            XCTAssertEqual(light.state.rawValue, state)
            XCTAssertEqual(light.color, rgb.map { HardwareLEDColor($0) })
            XCTAssertEqual(light.pattern, pattern)
            XCTAssertEqual(light.accessibilityLabel, label)
        }
        let lights = table.map { HardwareStatusLEDEngine.indicator($0.0) }
        XCTAssertEqual(Set(lights.map(\.symbolName)).count, lights.count)
        XCTAssertEqual(Set(lights.map(\.color)).count, lights.count)
    }

    func testALiveMicrophoneIsNeverHidden() {
        for gate in closedGates + [.open] {
            let light = HardwareStatusLEDEngine.indicator(.init(
                isRecording: true, isAmbientListening: true, isMicrophoneMuted: nil, gate: gate, isPairedMacActive: true, isSyncing: true,
                thermal: .critical, batteryPercent: 1
            ))
            let isMuted = gate.privacyMuted == true
            XCTAssertEqual(light.state, isMuted ? .liveDuringPrivacyMute : .recording)
            XCTAssertTrue(light.accessibilityLabel.hasPrefix(
                isMuted ? "Microphone is on during Privacy Mute. Recording. Ambient listening is on. Privacy Mute is on. Device is too warm"
                    : "Recording. Ambient listening is on. Device is too warm. Battery is low"
            ))
            XCTAssertFalse(gate != .open && (light.accessibilityLabel.contains("Mac") || light.accessibilityLabel.contains("Syncing")))
        }
        let muted = HardwareStatusLEDEngine.indicator(.init(isRecording: true, isMicrophoneMuted: true, gate: .open))
        XCTAssertEqual(muted.state, .microphoneMuted)
    }

    func testALockHidesTheMacAndSyncing() {
        for gate in closedGates {
            let light = HardwareStatusLEDEngine.indicator(.init(gate: gate, isPairedMacActive: true, isSyncing: true))
            let isLocked = gate.privacyLockEnabled != false || gate.vaultLocked != false || gate.privacyMuted == nil
            let labels = [gate.privacyMuted == true ? "Privacy Mute is on" : nil, isLocked ? "Locked for privacy" : nil]
            XCTAssertEqual(light.accessibilityLabel, labels.compactMap { $0 }.joined(separator: ". "))
        }
    }

    func testPrivacyMuteOnTheLight() {
        // Nothing but the mute, and nothing but not knowing about it.
        let unknown = HardwareLEDGate(privacyLockEnabled: false, vaultLocked: false, privacyMuted: nil)
        for (gate, state) in [(muted, "privacyMuted"), (unknown, "locked")] {
            let light = HardwareStatusLEDEngine.indicator(.init(gate: gate, isPairedMacActive: true, isSyncing: true))
            XCTAssertEqual(light.state.rawValue, state)
            XCTAssertNotNil(light.color)
        }
        // A microphone that is live during it is named, ambient or not. One that is muted is not live.
        for input in [HardwareLEDInput(isRecording: true, gate: muted), .init(isAmbientListening: true, isMicrophoneMuted: nil, gate: muted)] {
            XCTAssertEqual(HardwareStatusLEDEngine.indicator(input).state, .liveDuringPrivacyMute)
        }
        XCTAssertEqual(HardwareStatusLEDEngine.indicator(.init(isRecording: true, isMicrophoneMuted: true, gate: muted)).state, .microphoneMuted)
    }

    func testBatteryAndHeatLimits() {
        func state(_ battery: Int?, charging: Bool = false, _ thermal: HardwareLEDInput.Thermal = .nominal) -> HardwareLEDState {
            HardwareStatusLEDEngine.indicator(.init(gate: .open, thermal: thermal, batteryPercent: battery, isCharging: charging)).state
        }
        XCTAssertEqual([state(20), state(21), state(0), state(-1), state(nil), state(5, charging: true)], [.lowBattery, .idle, .lowBattery, .idle, .idle, .idle])
        XCTAssertEqual([state(nil, .fair), state(nil, .serious), state(5, .critical)], [.idle, .overheating, .overheating])
    }

    func testReduceMotionHoldsTheLightStill() {
        let states: [HardwareLEDInput] = [
            .init(isRecording: true, gate: .open), .init(isAmbientListening: true, gate: .open), .init(gate: .open, isSyncing: true),
            .init(gate: .open, thermal: .critical), .init(gate: .open, batteryPercent: 3), .init(gate: .open), .init(gate: .unknown),
            .init(gate: muted), .init(isRecording: true, gate: muted)
        ]
        for input in states {
            var still = input
            still.reducesMotion = true
            let (moving, fixed) = (HardwareStatusLEDEngine.indicator(input), HardwareStatusLEDEngine.indicator(still))
            XCTAssertEqual(fixed.pattern, moving.color == nil ? .off : .solid)
            XCTAssertEqual([fixed.state.rawValue, fixed.symbolName, fixed.accessibilityLabel], [moving.state.rawValue, moving.symbolName, moving.accessibilityLabel])
            XCTAssertEqual(fixed.color, moving.color)
            XCTAssertEqual(Set((0..<50).map { fixed.level(at: Double($0) * 0.1) }).count, 1)
            for step in 0..<200 where moving.color != nil {
                XCTAssertTrue((0.449...1).contains(moving.level(at: Double(step) * 0.05)))
            }
            if case .breathing(let period) = moving.pattern {
                XCTAssertGreaterThanOrEqual(period, 2)
                XCTAssertEqual(moving.level(at: 0), 1)
                XCTAssertEqual(moving.level(at: period / 2), 0.45, accuracy: 0.001)
                XCTAssertEqual(moving.level(at: .nan), 1)
            }
        }
    }
}
