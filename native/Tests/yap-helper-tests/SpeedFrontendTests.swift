import Accelerate
import CoreAudio
import Foundation
import XCTest
@testable import yap_helper

final class SpeedFrontendTests: XCTestCase {
    func testVDSPDecimatorHandles64FrameAndArbitraryChunkSizes() {
        let inputRate = 48_000.0
        let freq = 440.0
        let totalInput = 48_000 // 1.0 s @ 48 kHz
        var sine = [Float](repeating: 0, count: totalInput)
        for i in 0..<totalInput {
            sine[i] = Float(sin(2.0 * .pi * freq * Double(i) / inputRate)) * 0.5
        }

        // Compare 64-frame (1.33 ms AUHAL), 128-frame, and mixed irregular chunk sizes.
        for pattern in [[64], [128], [17, 64, 193, 1024, 31]] {
            let decim = VDSPDecimator3to1()
            var out: [Float] = []
            var offset = 0
            var patIdx = 0
            while offset < totalInput {
                let sz = pattern[patIdx % pattern.count]
                patIdx += 1
                let end = min(offset + sz, totalInput)
                out.append(contentsOf: decim.process(Array(sine[offset..<end])))
                offset = end
            }
            out.append(contentsOf: decim.flush())

            XCTAssertEqual(Double(out.count), 16_000.0, accuracy: 2.0, "Exact 3:1 length for pattern \(pattern)")

            // Passband amplitude in steady-state should remain ~0.5 RMS (0.5 / sqrt(2) ≈ 0.3536).
            let steady = Array(out[100..<(out.count - 100)])
            var rms: Float = 0
            steady.withUnsafeBufferPointer { vDSP_rmsqv($0.baseAddress!, 1, &rms, vDSP_Length(steady.count)) }
            XCTAssertEqual(rms, Float(0.5 / sqrt(2.0)), accuracy: 0.01, "Passband gain preserved for pattern \(pattern)")
        }
    }

    func testVDSPDecimatorAttenuatesAliasingStopband() {
        // A 12 kHz tone @ 48 kHz would alias to 4 kHz after naive 3:1 subsampling.
        // Our 45-tap Kaiser FIR (fc = 7.32 kHz) must attenuate it by > 55 dB.
        let total = 24_000
        var highFreq = [Float](repeating: 0, count: total)
        for i in 0..<total {
            highFreq[i] = Float(sin(2.0 * .pi * 12_000.0 * Double(i) / 48_000.0))
        }
        let decim = VDSPDecimator3to1()
        var out = decim.process(highFreq)
        out.append(contentsOf: decim.flush())

        let steady = Array(out[100..<(out.count - 100)])
        var rms: Float = 0
        steady.withUnsafeBufferPointer { vDSP_rmsqv($0.baseAddress!, 1, &rms, vDSP_Length(steady.count)) }
        // Input RMS = 0.707; -55 dB ≈ 0.00126.
        XCTAssertLessThan(rms, 0.002, "12 kHz stopband tone should be strongly attenuated (>55 dB)")
    }

    func testStreamingResamplerSeamlessAcross48k44k16kAndBack() {
        let resampler = StreamingResampler(targetSampleRate: 16_000)
        var out: [Float] = []
        out.append(contentsOf: resampler.process([Float](repeating: 0.2, count: 4800), sampleRate: 48_000)) // 0.1 s
        out.append(contentsOf: resampler.process([Float](repeating: 0.2, count: 4410), sampleRate: 44_100)) // 0.1 s
        out.append(contentsOf: resampler.process([Float](repeating: 0.2, count: 1600), sampleRate: 16_000)) // 0.1 s
        out.append(contentsOf: resampler.process([Float](repeating: 0.2, count: 4800), sampleRate: 48_000)) // 0.1 s
        out.append(contentsOf: resampler.flush())
        XCTAssertEqual(Double(out.count), 6400.0, accuracy: 50.0)
    }

    func testDisfluencyCleanerOnCPUAMXMatchesExpectedFormatting() {
        guard DisfluencyCleaner.shared.isAvailable else { return }
        let cleaned = DisfluencyCleaner.shared.clean("Um, I think we should ship the new release tomorrow morning.")
        XCTAssertEqual(cleaned, "I think we should ship the new release tomorrow morning.")
        let untouched = DisfluencyCleaner.shared.clean("Send it to Sarah before standup.")
        XCTAssertEqual(untouched, "Send it to Sarah before standup.")
    }

    func testSentenceRepairerOnCPUAMX() {
        guard SentenceRepairer.shared.isAvailable else { return }
        let keepTwoSteps = SentenceRepairer.shared.repair("Check the logs. Then restart the worker.")
        XCTAssertEqual(keepTwoSteps, "Check the logs. Then restart the worker.")
    }

    func testInserterKeyCodeCacheAndPrepareSafe() {
        let k1 = Inserter.keyCodeForV()
        let k2 = Inserter.keyCodeForV()
        XCTAssertEqual(k1, k2)
        XCTAssertLessThan(k1, 128)

        let prepared = Inserter.prepare(config: Config())
        // Disarming an unarmed PreparedDelivery is a safe no-op.
        Inserter.disarm(prepared)
        Inserter.disarm(nil)
    }

    func testAUHALBluetoothSkipAndCrashMarkerRecovery() {
        XCTAssertTrue(LowLatencyAudioUnit.isBluetoothTransport(kAudioDeviceTransportTypeBluetooth))
        XCTAssertTrue(LowLatencyAudioUnit.isBluetoothTransport(kAudioDeviceTransportTypeBluetoothLE))
        XCTAssertFalse(LowLatencyAudioUnit.isBluetoothTransport(kAudioDeviceTransportTypeBuiltIn))
        XCTAssertFalse(LowLatencyAudioUnit.isBluetoothTransport(kAudioDeviceTransportTypeUSB))

        // Verify crash-recovery marker write + cleanup on a temp path (never mutates user state).
        let tmpMarker = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-hal-crash-test-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmpMarker) }

        let rec = LowLatencyAudioUnit.CrashRecoveryRecord(deviceUID: "nonexistent-test-uid", originalBufferFrames: 512)
        LowLatencyAudioUnit.writeCrashMarker(rec, to: tmpMarker)
        XCTAssertTrue(FileManager.default.fileExists(atPath: tmpMarker.path))

        // Recovery cleans up the marker gracefully even when the device is unplugged.
        LowLatencyAudioUnit.recoverAfterCrashIfNeeded(markerURL: tmpMarker)
        XCTAssertFalse(FileManager.default.fileExists(atPath: tmpMarker.path))
    }

    func testFluidVoiceAudioEngineRetirementDrainBarrierAndHostTimeTrim() {
        // 1) Off-main retirement drain barrier waits for queued teardown in strict serial order.
        let drain = AudioEngineRetirementDrain(label: "com.yap-dictate.test-drain")
        var completed = false
        drain.scheduleCleanup {
            Thread.sleep(forTimeInterval: 0.02)
            completed = true
        }
        drain.waitForScheduledReleasesSync()
        XCTAssertTrue(completed)

        // 2) Host-time boundary trimming (1:1 nanosecond timebase for deterministic math).
        let tb = mach_timebase_info_data_t(numer: 1, denom: 1)
        // 10 ms into a 48 kHz buffer of 1024 frames = 480 frames.
        let trimmed = Recorder.trimFrameCount(
            bufferFrames: 1024, bufferStartHostTime: 1_000_000_000,
            endHostTime: 1_010_000_000, sampleRate: 48_000, timebase: tb)
        XCTAssertEqual(trimmed, 480)
        // Buffer entirely after endHostTime yields 0 frames.
        XCTAssertEqual(
            Recorder.trimFrameCount(
                bufferFrames: 1024, bufferStartHostTime: 2_000_000_000,
                endHostTime: 1_000_000_000, sampleRate: 48_000, timebase: tb),
            0)
        // Buffer entirely before endHostTime keeps all 1024 frames.
        XCTAssertEqual(
            Recorder.trimFrameCount(
                bufferFrames: 1024, bufferStartHostTime: 1_000_000_000,
                endHostTime: 2_000_000_000, sampleRate: 48_000, timebase: tb),
            1024)
    }
}
