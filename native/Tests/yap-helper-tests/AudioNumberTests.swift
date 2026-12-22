import XCTest

@testable import yap_helper

/// A device being unplugged can report any number; none of them may stop the app.
final class AudioNumberTests: XCTestCase {
    private let bad: [Double] = [.nan, .signalingNaN, .infinity, -.infinity, 0, -0.0, -48_000, 0.4, 1e300, -1e300]

    func testSampleRates() {
        for rate in bad {
            XCTAssertNil(AudioNumber.sampleRate(rate), "\(rate)")
            XCTAssertEqual(AudioNumber.hertz(rate), 0)
        }
        for rate in [8_000.0, 16_000, 24_000, 44_100, 48_000, 96_000, 192_000, 768_000] {
            XCTAssertEqual(AudioNumber.sampleRate(rate), rate)
            XCTAssertEqual(AudioNumber.hertz(rate), Int(rate))
        }
    }

    func testFramesAreHeldToTheirBounds() {
        XCTAssertEqual(AudioNumber.frames(.nan, in: 0...512), 0)
        XCTAssertEqual(AudioNumber.frames(-.infinity, in: 0...512), 0)
        XCTAssertEqual(AudioNumber.frames(-1, in: 0...512), 0)
        XCTAssertEqual(AudioNumber.frames(.infinity, in: 0...512), 512)
        XCTAssertEqual(AudioNumber.frames(1e300, in: 0...Int.max), Int.max)
        XCTAssertEqual(AudioNumber.frames(959.9, in: 0...1_024), 959)
        XCTAssertEqual(AudioNumber.frames(0), 1)
        XCTAssertEqual(AudioNumber.frames(48_000 * 0.02), 960)
    }

    func testBufferFrames() {
        XCTAssertEqual(AudioNumber.bufferFrames(64, minimum: 15, maximum: 4_096), 64)
        XCTAssertEqual(AudioNumber.bufferFrames(64, minimum: 128, maximum: 4_096), 128)
        XCTAssertEqual(AudioNumber.bufferFrames(64, minimum: 1, maximum: 32), 32)
        XCTAssertEqual(AudioNumber.bufferFrames(64, minimum: .nan, maximum: 4_096), 64)
        XCTAssertEqual(AudioNumber.bufferFrames(64, minimum: 0, maximum: .infinity), 64)
        XCTAssertEqual(AudioNumber.bufferFrames(64, minimum: 4_096, maximum: 16), 64)
        XCTAssertEqual(AudioNumber.bufferFrames(64, minimum: -9, maximum: -1), 64)
        XCTAssertEqual(AudioNumber.bufferFrames(64, minimum: 1e12, maximum: 1e13), AudioNumber.maxBufferFrames)
    }
}
