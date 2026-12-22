import XCTest

@testable import yap_helper

/// The recorder's own paths, given rates a failing device can report.
final class RecorderBadRateTests: XCTestCase {
    private let bad: [Double] = [.nan, .infinity, -.infinity, 0, -48_000, 1e300]

    func testTrimmingAtTheEndOfATake() {
        for rate in bad {
            let kept = Recorder.trimFrameCount(
                bufferFrames: 512, bufferStartHostTime: 0, endHostTime: .max, sampleRate: rate)
            XCTAssertEqual(kept, 0, "\(rate)")
        }
        XCTAssertEqual(
            Recorder.trimFrameCount(bufferFrames: 512, bufferStartHostTime: 0, endHostTime: .max, sampleRate: 48_000), 512)
    }

    func testAudioStillArrivesWithABadRate() {
        let chunk = [Float](repeating: 0.1, count: 480)
        for rate in bad {
            let recorder = Recorder(attachToAudioSystem: false)
            var handed: [Double] = []
            recorder.setChunkHandler { _, rate in handed.append(rate) }
            recorder.ingestMono(chunk, sampleRate: rate)
            XCTAssertEqual(handed.count, 1, "\(rate)")
            XCTAssertTrue(handed.allSatisfy { $0.isFinite && $0 > 0 }, "\(rate)")
            XCTAssertEqual(recorder.snapshotRaw().segments.first?.samples.count, 480)
        }
    }

    func testWaveformAndResampler() {
        let chunk = [Float](repeating: 0.1, count: 4_800)
        for rate in bad {
            var waveform = AudioWaveformBuffer()
            chunk.withUnsafeBufferPointer { waveform.ingest(samples: $0, sampleRate: rate, noiseFloor: 0.002) }
            XCTAssertEqual(waveform.snapshot(), AudioWaveformBuffer.zero, "\(rate)")
            XCTAssertTrue(StreamingResampler().process(chunk, sampleRate: rate).isEmpty, "\(rate)")
        }
        let resampler = StreamingResampler()
        let out = resampler.process([Float](repeating: 0.1, count: 44_100), sampleRate: 44_100) + resampler.flush()
        XCTAssertEqual(Double(out.count), 16_000, accuracy: 200)
    }
}
