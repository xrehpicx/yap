import CoreGraphics
import Foundation
import XCTest
@testable import YapCore

/// A small generator with a fixed seed, so a "random" path is the same on every run.
struct YapGlideTestRandom {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed &* 0x9E37_79B9_7F4A_7C15 &+ 0xD1B5_4A32_D192_ED03
    }

    /// From -1 to 1.
    mutating func next() -> CGFloat {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        let bits = (state >> 33) & 0xFFFF
        return CGFloat(bits) / CGFloat(0x7FFF) - 1
    }
}

/// Makes the paths a finger would draw for a word, for the glide tests.
enum YapGlideSynthesizer {
    /// Straight through the middle of every key, a point every few points of travel: a
    /// glide no hand draws, and the easiest there is to read.
    static func exact(_ word: String, on geometry: YapGlideKeyboardGeometry, spacing: CGFloat = 4) -> [CGPoint] {
        densify(geometry.idealPath(for: word), spacing: spacing)
    }

    /// The same word as a hand draws it: started and ended a little off the key, its
    /// corners cut rather than turned, and wobbling all the way.
    ///
    /// - Parameters:
    ///   - wobble: how far each point strays, in key widths.
    ///   - cornerReach: how far from a key the finger starts to turn for it, in key widths.
    ///   - cut: how many times the corners are cut. Each pass rounds them further.
    static func human(
        _ word: String,
        on geometry: YapGlideKeyboardGeometry,
        seed: UInt64,
        wobble: CGFloat = 0.10,
        endOffset: CGFloat = 0.22,
        cornerReach: CGFloat = 0.5,
        cut: Int = 2
    ) -> [CGPoint] {
        var random = YapGlideTestRandom(seed: seed)
        var corners = geometry.idealPath(for: word)
        guard corners.count >= 2 else { return corners }
        let unit = geometry.keyPitch
        corners[0].x += random.next() * endOffset * unit
        corners[0].y += random.next() * endOffset * unit
        corners[corners.count - 1].x += random.next() * endOffset * unit
        corners[corners.count - 1].y += random.next() * endOffset * unit
        for index in 1..<(corners.count - 1) {
            corners[index].x += random.next() * endOffset * 0.6 * unit
            corners[index].y += random.next() * endOffset * 0.6 * unit
        }
        var path = corners
        for pass in 0..<cut { path = chaikin(path, reach: cornerReach * unit / CGFloat(pass + 1)) }
        path = densify(path, spacing: 5)
        // A slow drift rather than white noise: neighbouring points stray the same way.
        var driftX: CGFloat = 0
        var driftY: CGFloat = 0
        for index in path.indices {
            driftX = driftX * 0.82 + random.next() * wobble * unit * 0.36
            driftY = driftY * 0.82 + random.next() * wobble * unit * 0.36
            path[index].x += driftX
            path[index].y += driftY
        }
        return path
    }

    /// The same word as a hurried thumb draws it, with everything as far off as the swipes
    /// in `YapGlideRealSwipes` have it nineteen times in twenty: down up to half a key off,
    /// lifted up to a whole one, always a little low, every corner rounded well short of its
    /// key, and carried on past the last one.
    static func sloppy(_ word: String, on geometry: YapGlideKeyboardGeometry, seed: UInt64) -> [CGPoint] {
        var random = YapGlideTestRandom(seed: seed)
        var corners = geometry.idealPath(for: word)
        guard corners.count >= 2 else { return corners }
        let unit = geometry.keyPitch
        for index in corners.indices {
            let reach: CGFloat = index == 0 ? 0.32 : 0.22
            corners[index].x += random.next() * reach * unit
            corners[index].y += (random.next() * reach + 0.09) * unit
        }
        // Past the last key, the way it was going, or short of it.
        let last = corners.count - 1
        let dx = corners[last].x - corners[last - 1].x, dy = corners[last].y - corners[last - 1].y
        let length = max((dx * dx + dy * dy).squareRoot(), 1)
        let carry = (0.15 + random.next() * 0.35) * unit
        corners[last].x += dx / length * carry
        corners[last].y += dy / length * carry
        var path = corners
        for pass in 0..<3 { path = chaikin(path, reach: 0.75 * unit / CGFloat(pass + 1)) }
        path = densify(path, spacing: 6)
        var driftX: CGFloat = 0, driftY: CGFloat = 0
        for index in path.indices {
            driftX = driftX * 0.85 + random.next() * 0.05 * unit
            driftY = driftY * 0.85 + random.next() * 0.05 * unit
            path[index].x += driftX
            path[index].y += driftY
        }
        return path
    }

    /// One pass of corner cutting: each corner becomes two points a quarter of the way
    /// along its two sides, and never further from the corner than `reach`. A hand rounds
    /// a corner by about the same amount however long the strokes into and out of it are.
    /// The ends stay where they are.
    static func chaikin(_ points: [CGPoint], reach: CGFloat) -> [CGPoint] {
        guard points.count > 2 else { return points }
        var result: [CGPoint] = [points[0]]
        for index in 0..<(points.count - 1) {
            let a = points[index]
            let b = points[index + 1]
            let dx = b.x - a.x
            let dy = b.y - a.y
            let length = (dx * dx + dy * dy).squareRoot()
            let t = length > 0 ? min(0.25, reach / length) : 0.25
            if index > 0 { result.append(CGPoint(x: a.x + dx * t, y: a.y + dy * t)) }
            if index < points.count - 2 { result.append(CGPoint(x: b.x - dx * t, y: b.y - dy * t)) }
        }
        result.append(points[points.count - 1])
        return result
    }

    static func densify(_ points: [CGPoint], spacing: CGFloat) -> [CGPoint] {
        guard var last = points.first else { return [] }
        var result = [last]
        for point in points.dropFirst() {
            let dx = point.x - last.x
            let dy = point.y - last.y
            let length = (dx * dx + dy * dy).squareRoot()
            let steps = max(1, Int((length / spacing).rounded(.up)))
            for step in 1...steps {
                let t = CGFloat(step) / CGFloat(steps)
                result.append(CGPoint(x: last.x + dx * t, y: last.y + dy * t))
            }
            last = point
        }
        return result
    }
}

extension YapGlideKeyboardGeometry {
    /// The letter keys of an ordinary portrait iPhone deck.
    static func standard(width: CGFloat = 390) -> YapGlideKeyboardGeometry {
        let snapshot = YapKeyLayoutEngine.layout(YapKeyLayoutRequest(availableWidth: width))
        guard let geometry = YapGlideKeyboardGeometry(snapshot: snapshot) else {
            preconditionFailure("the letters layer has every letter")
        }
        return geometry
    }
}
