import Foundation
import XCTest
@testable import yap_helper

final class SystemResourcePressureTests: XCTestCase {

    func testNormalIdleStateReturnsNormal() {
        let nominal = SystemResourcePressureMonitor.evaluate(
            thermalState: .nominal,
            isLowPowerMode: false,
            load1m: 2.5,
            coreCount: 10,
            isMigratingMeetings: false
        )
        XCTAssertEqual(nominal, .normal)
        XCTAssertNil(nominal.reason)
        XCTAssertFalse(nominal.isConstrained)

        // `.fair` thermal state is normal operating temperature under light load.
        let fair = SystemResourcePressureMonitor.evaluate(
            thermalState: .fair,
            isLowPowerMode: false,
            load1m: 6.0,
            coreCount: 10,
            isMigratingMeetings: false
        )
        XCTAssertEqual(fair, .normal)
    }

    func testThermalThrottlingSeriousAndCritical() {
        let serious = SystemResourcePressureMonitor.evaluate(
            thermalState: .serious,
            isLowPowerMode: false,
            load1m: 1.0,
            coreCount: 12,
            isMigratingMeetings: false
        )
        XCTAssertEqual(serious, .constrained(reason: SystemResourcePressureMonitor.thermalReason))
        XCTAssertTrue(serious.isConstrained)

        let critical = SystemResourcePressureMonitor.evaluate(
            thermalState: .critical,
            isLowPowerMode: false,
            load1m: 0.5,
            coreCount: 12,
            isMigratingMeetings: false
        )
        XCTAssertEqual(critical, .constrained(reason: SystemResourcePressureMonitor.thermalReason))
    }

    func testBackgroundMeetingMigrationActive() {
        let state = SystemResourcePressureMonitor.evaluate(
            thermalState: .nominal,
            isLowPowerMode: false,
            load1m: 1.5,
            coreCount: 10,
            isMigratingMeetings: true
        )
        XCTAssertEqual(state, .constrained(reason: SystemResourcePressureMonitor.migrationReason))
    }

    func testLowPowerModeActive() {
        let state = SystemResourcePressureMonitor.evaluate(
            thermalState: .nominal,
            isLowPowerMode: true,
            load1m: 1.0,
            coreCount: 10,
            isMigratingMeetings: false
        )
        XCTAssertEqual(state, .constrained(reason: SystemResourcePressureMonitor.lowPowerReason))
    }

    func testHighLoadAverageThresholdBoundary() {
        let cores = 10
        let threshold = Double(cores) * SystemResourcePressureMonitor.highLoadRatioThreshold // 11.5

        let justBelow = SystemResourcePressureMonitor.evaluate(
            thermalState: .nominal,
            isLowPowerMode: false,
            load1m: threshold - 0.01,
            coreCount: cores,
            isMigratingMeetings: false
        )
        XCTAssertEqual(justBelow, .normal)

        let exactThreshold = SystemResourcePressureMonitor.evaluate(
            thermalState: .nominal,
            isLowPowerMode: false,
            load1m: threshold,
            coreCount: cores,
            isMigratingMeetings: false
        )
        XCTAssertEqual(exactThreshold, .constrained(reason: SystemResourcePressureMonitor.heavyLoadReason))

        let aboveThreshold = SystemResourcePressureMonitor.evaluate(
            thermalState: .nominal,
            isLowPowerMode: false,
            load1m: threshold + 4.0,
            coreCount: cores,
            isMigratingMeetings: false
        )
        XCTAssertEqual(aboveThreshold, .constrained(reason: SystemResourcePressureMonitor.heavyLoadReason))

        // Nil, NaN, or zero-core inputs fail safely to `.normal`.
        XCTAssertEqual(
            SystemResourcePressureMonitor.evaluate(
                thermalState: .nominal,
                isLowPowerMode: false,
                load1m: nil,
                coreCount: cores,
                isMigratingMeetings: false
            ),
            .normal
        )
        XCTAssertEqual(
            SystemResourcePressureMonitor.evaluate(
                thermalState: .nominal,
                isLowPowerMode: false,
                load1m: .nan,
                coreCount: cores,
                isMigratingMeetings: false
            ),
            .normal
        )
        XCTAssertEqual(
            SystemResourcePressureMonitor.evaluate(
                thermalState: .nominal,
                isLowPowerMode: false,
                load1m: 50.0,
                coreCount: 0,
                isMigratingMeetings: false
            ),
            .normal
        )
    }

    func testPrecedenceOrderingWhenMultipleConstraintsActive() {
        // Thermal beats migration, Low Power Mode, and heavy load.
        let thermalWins = SystemResourcePressureMonitor.evaluate(
            thermalState: .serious,
            isLowPowerMode: true,
            load1m: 30.0,
            coreCount: 8,
            isMigratingMeetings: true
        )
        XCTAssertEqual(thermalWins, .constrained(reason: SystemResourcePressureMonitor.thermalReason))

        // Background migration beats Low Power Mode and heavy load.
        let migrationWins = SystemResourcePressureMonitor.evaluate(
            thermalState: .nominal,
            isLowPowerMode: true,
            load1m: 30.0,
            coreCount: 8,
            isMigratingMeetings: true
        )
        XCTAssertEqual(migrationWins, .constrained(reason: SystemResourcePressureMonitor.migrationReason))

        // Low Power Mode beats heavy load.
        let lowPowerWins = SystemResourcePressureMonitor.evaluate(
            thermalState: .nominal,
            isLowPowerMode: true,
            load1m: 30.0,
            coreCount: 8,
            isMigratingMeetings: false
        )
        XCTAssertEqual(lowPowerWins, .constrained(reason: SystemResourcePressureMonitor.lowPowerReason))
    }

    func testLiveLoadAverageSamplingIsNonNegativeAndFinite() {
        if let load1m = SystemResourcePressureMonitor.currentLoadAverage1m() {
            XCTAssertTrue(load1m.isFinite)
            XCTAssertGreaterThanOrEqual(load1m, 0.0)
        }
    }

    // MARK: - Latency-Gated Warning Icon Tests

    func testLatencyGateNeverShowsDuringListeningOrInactiveEvenUnderHeavyLoad() {
        let heavyLoad = ResourcePressureState.constrained(reason: SystemResourcePressureMonitor.heavyLoadReason)
        let thermal = ResourcePressureState.constrained(reason: SystemResourcePressureMonitor.thermalReason)
        let migration = ResourcePressureState.constrained(reason: SystemResourcePressureMonitor.migrationReason)

        XCTAssertNil(SystemResourcePressureMonitor.latencyGatedWarningReason(context: .listening, pressure: heavyLoad))
        XCTAssertNil(SystemResourcePressureMonitor.latencyGatedWarningReason(context: .listening, pressure: thermal))
        XCTAssertNil(SystemResourcePressureMonitor.latencyGatedWarningReason(context: .listening, pressure: migration))
        XCTAssertNil(SystemResourcePressureMonitor.latencyGatedWarningReason(context: .inactive, pressure: heavyLoad))
    }

    func testLatencyGateNeverShowsForFastDictationsEvenUnderHeavyLoad() {
        let heavyLoad = ResourcePressureState.constrained(reason: SystemResourcePressureMonitor.heavyLoadReason)

        // Instant 4.5 ms run, fast 400 ms run, and 990 ms run MUST NEVER show the warning icon!
        XCTAssertNil(SystemResourcePressureMonitor.latencyGatedWarningReason(
            context: .transcribing(elapsedSeconds: 0.0045),
            pressure: heavyLoad
        ))
        XCTAssertNil(SystemResourcePressureMonitor.latencyGatedWarningReason(
            context: .transcribing(elapsedSeconds: 0.400),
            pressure: heavyLoad
        ))
        XCTAssertNil(SystemResourcePressureMonitor.latencyGatedWarningReason(
            context: .transcribing(elapsedSeconds: 0.99),
            pressure: heavyLoad
        ))
    }

    func testLatencyGateRevealsReasonOnSlowTranscribing() {
        let heavyLoad = ResourcePressureState.constrained(reason: SystemResourcePressureMonitor.heavyLoadReason)
        let thermal = ResourcePressureState.constrained(reason: SystemResourcePressureMonitor.thermalReason)
        let migration = ResourcePressureState.constrained(reason: SystemResourcePressureMonitor.migrationReason)

        // >= 1.0 s transcribing with resource pressure reveals exact reason tooltip.
        XCTAssertEqual(
            SystemResourcePressureMonitor.latencyGatedWarningReason(
                context: .transcribing(elapsedSeconds: 1.0),
                pressure: heavyLoad
            ),
            SystemResourcePressureMonitor.heavyLoadReason
        )
        XCTAssertEqual(
            SystemResourcePressureMonitor.latencyGatedWarningReason(
                context: .transcribing(elapsedSeconds: 1.1),
                pressure: thermal
            ),
            SystemResourcePressureMonitor.thermalReason
        )
        XCTAssertEqual(
            SystemResourcePressureMonitor.latencyGatedWarningReason(
                context: .transcribing(elapsedSeconds: 1.05),
                pressure: migration
            ),
            SystemResourcePressureMonitor.migrationReason
        )

        // Without sensor pressure: still hidden at 1.2 s, reveals generic slow warning at >= 1.5 s.
        XCTAssertNil(SystemResourcePressureMonitor.latencyGatedWarningReason(
            context: .transcribing(elapsedSeconds: 1.2),
            pressure: .normal
        ))
        XCTAssertEqual(
            SystemResourcePressureMonitor.latencyGatedWarningReason(
                context: .transcribing(elapsedSeconds: 1.5),
                pressure: .normal
            ),
            SystemResourcePressureMonitor.genericSlowReason
        )
    }

    func testLatencyGateReadAloudStartupAndImmediateClearOnFirstAudio() {
        let heavyLoad = ResourcePressureState.constrained(reason: SystemResourcePressureMonitor.heavyLoadReason)

        // Fast Read Aloud startup (< 1.2 s) NEVER shows the icon even under heavy load.
        XCTAssertNil(SystemResourcePressureMonitor.latencyGatedWarningReason(
            context: .readAloudStartup(elapsedSeconds: 0.4, hasStartedAudio: false),
            pressure: heavyLoad
        ))
        XCTAssertNil(SystemResourcePressureMonitor.latencyGatedWarningReason(
            context: .readAloudStartup(elapsedSeconds: 1.19, hasStartedAudio: false),
            pressure: heavyLoad
        ))

        // Slow Read Aloud startup (>= 1.2 s before first audio) reveals detected pressure or generic reason.
        XCTAssertEqual(
            SystemResourcePressureMonitor.latencyGatedWarningReason(
                context: .readAloudStartup(elapsedSeconds: 1.2, hasStartedAudio: false),
                pressure: heavyLoad
            ),
            SystemResourcePressureMonitor.heavyLoadReason
        )
        XCTAssertEqual(
            SystemResourcePressureMonitor.latencyGatedWarningReason(
                context: .readAloudStartup(elapsedSeconds: 1.3, hasStartedAudio: false),
                pressure: .normal
            ),
            SystemResourcePressureMonitor.genericSlowReason
        )

        // Clears immediately the moment first audio begins playing!
        XCTAssertNil(SystemResourcePressureMonitor.latencyGatedWarningReason(
            context: .readAloudStartup(elapsedSeconds: 2.5, hasStartedAudio: true),
            pressure: heavyLoad
        ))
    }
}
