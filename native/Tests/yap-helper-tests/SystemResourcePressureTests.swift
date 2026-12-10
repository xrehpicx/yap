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
}
