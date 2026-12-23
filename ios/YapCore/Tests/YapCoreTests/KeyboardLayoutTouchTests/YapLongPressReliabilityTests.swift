import CoreGraphics
import XCTest
@testable import YapCore

/// A thumb held on a key is never quite still. Whatever it does short of a slide, the key's
/// row of alternates opens on time.
final class YapLongPressReliabilityTests: XCTestCase {
    private func arbiter(width: CGFloat = 402, context: YapAdaptiveHitboxContext? = nil) -> YapTouchArbiter {
        var arbiter = YapTouchArbiter(layout: YapKeyLayoutRequest(availableWidth: width), hitboxContext: context)
        arbiter.gestures = .all
        return arbiter
    }

    /// Lands at `start`, wobbles `reach` points one way and back until the row is due, and
    /// says which key's row opened, and when.
    private func hold(
        _ arbiter: inout YapTouchArbiter, at start: CGPoint, reach: CGFloat, angle: CGFloat
    ) -> (key: YapKeyID, landed: YapKeyID?, at: TimeInterval)? {
        var effects = arbiter.touchBegan(YapTouchEvent(touchID: 1, point: start, timestamp: 10))
        let landed = arbiter.touches.first?.currentKey
        // A frame of a 120 Hz screen at a time, as the keyboard's timer and touches come in.
        for frame in 1...60 {
            let time = 10 + Double(frame) / 120
            if let deadline = arbiter.nextDeadline, deadline <= time {
                effects = arbiter.tick(now: deadline)
                for case .openAlternates(_, let geometry, _) in effects { return (geometry.keyID, landed, deadline) }
            }
            let swing = reach * sin(CGFloat(frame) * .pi / 4)
            let point = CGPoint(x: start.x + cos(angle) * swing, y: start.y + sin(angle) * swing)
            effects = arbiter.touchMoved(YapTouchEvent(touchID: 1, point: point, timestamp: time))
            for case .openAlternates(_, let geometry, _) in effects { return (geometry.keyID, landed, time) }
        }
        return nil
    }

    func testAWobblingThumbStillOpensTheRowOfTheKeyItIsOn() throws {
        let contexts: [YapAdaptiveHitboxContext?] = [
            nil,
            YapAdaptiveHitboxContext(previousCharacter: "q", wordState: .incompletePrefix)
        ]
        var held = 0
        var failures: [String] = []
        for width in [320, 402] as [CGFloat] {
            for context in contexts {
                let keys = arbiter(width: width).snapshot.keys.filter { $0.isLetter }
                XCTAssertEqual(keys.count, 26)
                for key in keys {
                    // All over the key's touch area, right up to where the next one begins.
                    for across in stride(from: 0.02, through: 0.98, by: 0.24) as StrideThrough<CGFloat> {
                        for down in [0.05, 0.5, 0.95] as [CGFloat] {
                            let start = CGPoint(
                                x: key.hitFrame.minX + key.hitFrame.width * across,
                                y: key.hitFrame.minY + key.hitFrame.height * down
                            )
                            for (reach, angle) in [(2, 0), (4, 0), (4, .pi / 2), (4, .pi / 4), (3.9, .pi)] as [(CGFloat, CGFloat)] {
                                var arbiter = arbiter(width: width, context: context)
                                held += 1
                                guard let opened = hold(&arbiter, at: start, reach: reach, angle: angle) else {
                                    failures.append("\(width) \(key.id) \(start) \(reach): nothing opened")
                                    continue
                                }
                                if opened.key != opened.landed || abs(opened.at - 10 - YapTouchArbiter.alternateDelay) > 0.001 {
                                    failures.append("\(width) \(key.id) \(start) \(reach): \(opened)")
                                }
                            }
                        }
                    }
                }
            }
        }
        XCTAssertGreaterThan(held, 5_000)
        XCTAssertEqual(failures.count, 0, "of \(held): \(failures.prefix(8))")
    }

    /// A roll that goes further is a slide, as it was: the next key takes the finger, and its own
    /// row opens after a wait of its own.
    func testAFingerThatReallySlidesStillTakesTheNextKey() throws {
        var arbiter = arbiter()
        let t = try XCTUnwrap(arbiter.snapshot.key(.character("t"))), y = try XCTUnwrap(arbiter.snapshot.key(.character("y")))
        _ = arbiter.touchBegan(YapTouchEvent(
            touchID: 1, point: CGPoint(x: t.visualFrame.maxX - 1, y: t.visualFrame.midY), timestamp: 10
        ))
        _ = arbiter.touchMoved(YapTouchEvent(
            touchID: 1, point: CGPoint(x: y.visualFrame.midX, y: y.visualFrame.midY), timestamp: 10.2
        ))
        XCTAssertEqual(arbiter.touches.first?.currentKey, y.id)
        XCTAssertEqual(try XCTUnwrap(arbiter.nextDeadline), 10.2 + YapTouchArbiter.alternateDelay, accuracy: 0.001)
    }

    /// Glide typing being on takes nothing from a hold, and the row that opens is the key's own.
    func testEveryLetterHasARowThatStartsOnItself() throws {
        for key in arbiter().snapshot.keys where key.isLetter {
            var arbiter = arbiter()
            let middle = CGPoint(x: key.visualFrame.midX, y: key.visualFrame.midY)
            let opened = try XCTUnwrap(hold(&arbiter, at: middle, reach: 3, angle: 0), "\(key.id)")
            XCTAssertEqual(opened.key, key.id)
            let typed = arbiter.touchEnded(YapTouchEvent(touchID: 1, point: middle, timestamp: 10.6))
            XCTAssertEqual(typed.committedText, key.output, "held and let go it is still its own letter")
        }
    }
}
