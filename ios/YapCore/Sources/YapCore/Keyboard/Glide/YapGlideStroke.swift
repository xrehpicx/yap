import CoreGraphics
import Foundation

/// A finger's path made ready to be compared with words: everything in key widths, and the
/// same for every word it is held against.
struct YapGlideStroke {
    static let samples = YapGlideDecoder.sampleCount
    /// The most points a path is followed key by key at.
    static let maximumFineSamples = 96
    /// No finger is this far from the keys, in key widths: a hundred keyboards away. A path
    /// with such a point in it is not one, and its squares could overflow.
    static let maximumCoordinate = 1_000.0

    let length: Double
    let startX: Double, startY: Double
    let endX: Double, endY: Double
    /// The path at `samples` even steps, and the way it was heading at each.
    let x: [Double], y: [Double]
    let headingX: [Double], headingY: [Double]
    /// Where the finger turned sharply.
    let corners: [(x: Double, y: Double)]

    let keyX: [Double], keyY: [Double]
    /// From the middle of each key to the middle of every other.
    let gap: [Double]
    /// How close the path comes to each key, squared, and no more than `placeLimit`.
    let miss: [Double]
    /// How far along the path each key is passed, from 0 to 1, and passed again if it is.
    let firstVisit: [Double], secondVisit: [Double]

    /// `nil` for a path that goes nowhere, or anywhere no finger can.
    init?(path: [CGPoint], geometry: YapGlideKeyboardGeometry) {
        guard path.count >= 2 else { return nil }
        let unit = Double(geometry.keyPitch)
        let rawX = path.map { Double($0.x) / unit }
        let rawY = path.map { Double($0.y) / unit }
        // Never true of NaN or infinity, either.
        func isReachable(_ value: Double) -> Bool { abs(value) <= Self.maximumCoordinate }
        guard rawX.allSatisfy(isReachable), rawY.allSatisfy(isReachable) else { return nil }
        let length = Self.length(rawX, rawY)
        guard length > 0.4, length.isFinite else { return nil }
        self.length = length
        startX = rawX[0]
        startY = rawY[0]
        endX = rawX[path.count - 1]
        endY = rawY[path.count - 1]
        let even = Self.resample(rawX, rawY, length: length, samples: Self.samples)
        x = even.x
        y = even.y
        let heading = Self.headings(even.x, even.y)
        headingX = heading.x
        headingY = heading.y

        let keyX = geometry.centers.map { Double($0.x) / unit }
        let keyY = geometry.centers.map { Double($0.y) / unit }
        self.keyX = keyX
        self.keyY = keyY
        var gap = [Double](repeating: 0, count: 26 * 26)
        for a in 0..<26 {
            for b in 0..<26 {
                let dx = keyX[a] - keyX[b], dy = keyY[a] - keyY[b]
                gap[a * 26 + b] = (dx * dx + dy * dy).squareRoot()
            }
        }
        self.gap = gap

        // A finer copy for following the path key by key: a point every fifth of a key.
        // Held to its limits before it is made an `Int`, which traps on what does not fit.
        let count = Int(min(max(length / 0.2, Double(Self.samples)), Double(Self.maximumFineSamples)))
        let fine = Self.resample(rawX, rawY, length: length, samples: count)
        corners = Self.corners(fine.x, fine.y).map { (fine.x[$0], fine.y[$0]) }

        var miss = [Double](repeating: 0, count: 26)
        var firstVisit = miss, secondVisit = miss
        var distances = [Double](repeating: 0, count: count)
        fine.x.withUnsafeBufferPointer { fineX in
            fine.y.withUnsafeBufferPointer { fineY in
                distances.withUnsafeMutableBufferPointer { distances in
                    for key in 0..<26 {
                        let centerX = keyX[key], centerY = keyY[key]
                        var nearest = 0
                        var index = 0
                        while index < count {
                            let dx = fineX[index] - centerX, dy = fineY[index] - centerY
                            distances[index] = dx * dx + dy * dy
                            if distances[index] < distances[nearest] { nearest = index }
                            index += 1
                        }
                        miss[key] = min(distances[nearest], YapGlideDecoder.placeLimit)
                        firstVisit[key] = Double(nearest) / Double(count - 1)
                        // The next closest time it came by, having been well away between.
                        var again = nearest
                        for step in [-1, 1] {
                            var cursor = nearest
                            var hasLeft = false
                            while cursor >= 0, cursor < count {
                                if distances[cursor] > distances[nearest] + 0.8 { hasLeft = true }
                                if hasLeft, distances[cursor] < 0.7,
                                   again == nearest || distances[cursor] < distances[again] { again = cursor }
                                cursor += step
                            }
                        }
                        secondVisit[key] = Double(again) / Double(count - 1)
                    }
                }
            }
        }
        self.miss = miss
        self.firstVisit = firstVisit
        self.secondVisit = secondVisit
    }

    /// What the first pass looks up for each key of each word.
    struct Keys {
        let x: UnsafeBufferPointer<Double>, y: UnsafeBufferPointer<Double>
        let gap: UnsafeBufferPointer<Double>
        let miss: UnsafeBufferPointer<Double>
        let firstVisit: UnsafeBufferPointer<Double>, secondVisit: UnsafeBufferPointer<Double>
    }

    func withKeys(_ body: (Keys) -> Void) {
        keyX.withUnsafeBufferPointer { x in
            keyY.withUnsafeBufferPointer { y in
                gap.withUnsafeBufferPointer { gap in
                    miss.withUnsafeBufferPointer { miss in
                        firstVisit.withUnsafeBufferPointer { first in
                            secondVisit.withUnsafeBufferPointer { second in
                                body(Keys(x: x, y: y, gap: gap, miss: miss, firstVisit: first, secondVisit: second))
                            }
                        }
                    }
                }
            }
        }
    }

    /// The keys a word may start or end on: every one within `reach` of the point, and the
    /// nearest whatever its distance.
    func keys(within reach: Double, ofX x: Double, y: Double) -> [Int] {
        let distances = (0..<26).map { key -> Double in
            let dx = x - keyX[key], dy = y - keyY[key]
            return (dx * dx + dy * dy).squareRoot()
        }
        let nearest = distances.min() ?? 0
        // The closest first: they fill the shortlist with words that keep the others out.
        return (0..<26).filter { distances[$0] <= max(reach, nearest) }.sorted { distances[$0] < distances[$1] }
    }

    // MARK: Arithmetic

    static func length(_ x: [Double], _ y: [Double]) -> Double {
        var total = 0.0
        for index in 1..<max(x.count, 1) {
            let dx = x[index] - x[index - 1], dy = y[index] - y[index - 1]
            total += (dx * dx + dy * dy).squareRoot()
        }
        return total
    }

    /// `samples` points spaced evenly along a polyline, its two ends included.
    static func resample(
        _ x: [Double], _ y: [Double], length: Double, samples: Int
    ) -> (x: [Double], y: [Double]) {
        var outX = [Double](repeating: x[0], count: samples)
        var outY = [Double](repeating: y[0], count: samples)
        x.withUnsafeBufferPointer { x in
            y.withUnsafeBufferPointer { y in
                outX.withUnsafeMutableBufferPointer { outX in
                    outY.withUnsafeMutableBufferPointer { outY in
                        resample(x, y, count: x.count, length: length, into: outX, outY)
                    }
                }
            }
        }
        return (outX, outY)
    }

    static func resample(
        _ x: UnsafeBufferPointer<Double>, _ y: UnsafeBufferPointer<Double>, count: Int, length: Double,
        into outX: UnsafeMutableBufferPointer<Double>, _ outY: UnsafeMutableBufferPointer<Double>
    ) {
        let samples = outX.count
        outX[0] = x[0]
        outY[0] = y[0]
        guard count > 1, length > 0 else {
            for index in 0..<samples {
                outX[index] = x[0]
                outY[index] = y[0]
            }
            return
        }
        let step = length / Double(samples - 1)
        var segment = 1
        var segmentStart = 0.0
        var dx = x[1] - x[0], dy = y[1] - y[0]
        var segmentLength = (dx * dx + dy * dy).squareRoot()
        var produced = 1
        while produced < samples - 1 {
            let target = step * Double(produced)
            while segment < count - 1, segmentStart + segmentLength < target {
                segmentStart += segmentLength
                segment += 1
                dx = x[segment] - x[segment - 1]
                dy = y[segment] - y[segment - 1]
                segmentLength = (dx * dx + dy * dy).squareRoot()
            }
            let fraction = segmentLength > 0 ? min(max((target - segmentStart) / segmentLength, 0), 1) : 0
            outX[produced] = x[segment - 1] + dx * fraction
            outY[produced] = y[segment - 1] + dy * fraction
            produced += 1
        }
        outX[samples - 1] = x[count - 1]
        outY[samples - 1] = y[count - 1]
    }

    static func headings(_ x: [Double], _ y: [Double]) -> (x: [Double], y: [Double]) {
        var outX = [Double](repeating: 0, count: x.count), outY = outX
        x.withUnsafeBufferPointer { x in
            y.withUnsafeBufferPointer { y in
                outX.withUnsafeMutableBufferPointer { outX in
                    outY.withUnsafeMutableBufferPointer { outY in headings(x, y, into: outX, outY) }
                }
            }
        }
        return (outX, outY)
    }

    /// Which way a path is going at each of its points, as a vector one long: from the
    /// point before to the point after.
    static func headings(
        _ x: UnsafeBufferPointer<Double>, _ y: UnsafeBufferPointer<Double>,
        into outX: UnsafeMutableBufferPointer<Double>, _ outY: UnsafeMutableBufferPointer<Double>
    ) {
        let count = x.count
        var index = 0
        while index < count {
            let before = index > 0 ? index - 1 : 0, after = index < count - 1 ? index + 1 : index
            let dx = x[after] - x[before], dy = y[after] - y[before]
            let length = (dx * dx + dy * dy).squareRoot()
            outX[index] = length > 1e-6 ? dx / length : 0
            outY[index] = length > 1e-6 ? dy / length : 0
            index += 1
        }
    }

    /// Where the path turns sharply: indices into the fine path. A turn is measured over
    /// two points on either side, so a wobble of the finger is not one.
    static func corners(_ x: [Double], _ y: [Double]) -> [Int] {
        let span = 2, count = x.count
        guard count > 2 * span + 1 else { return [] }
        var turn = [Double](repeating: 0, count: count)
        for index in span..<(count - span) {
            let ax = x[index] - x[index - span], ay = y[index] - y[index - span]
            let bx = x[index + span] - x[index], by = y[index + span] - y[index]
            let la = (ax * ax + ay * ay).squareRoot(), lb = (bx * bx + by * by).squareRoot()
            guard la > 0.05, lb > 0.05 else { continue }
            turn[index] = acos(min(max((ax * bx + ay * by) / (la * lb), -1), 1))
        }
        var found: [Int] = []
        let sharp = Double.pi * 55 / 180
        for index in span..<(count - span) where turn[index] >= sharp {
            // The sharpest point of a turn, once.
            if turn[index] >= turn[index - 1], turn[index] > turn[index + 1] {
                if let last = found.last, index - last <= span {
                    if turn[index] > turn[last] { found[found.count - 1] = index }
                } else {
                    found.append(index)
                }
            }
        }
        return found
    }
}

/// The cheapest few of many, kept with the dearest of them on top.
struct YapGlideHeap {
    private(set) var entries: [YapGlideDecoder.Entry] = []
    /// What a word has to beat to get in. Infinite until there are enough.
    private(set) var worst = Double.infinity
    private let capacity: Int

    init(capacity: Int) {
        self.capacity = capacity
        entries.reserveCapacity(capacity)
    }

    mutating func offer(_ entry: YapGlideDecoder.Entry) {
        guard entry.cost < worst else { return }
        if entries.count < capacity {
            entries.append(entry)
            var child = entries.count - 1
            while child > 0, entries[child].cost > entries[(child - 1) / 2].cost {
                entries.swapAt(child, (child - 1) / 2)
                child = (child - 1) / 2
            }
        } else {
            entries[0] = entry
            var parent = 0
            while true {
                var largest = parent
                for child in [2 * parent + 1, 2 * parent + 2]
                where child < capacity && entries[child].cost > entries[largest].cost { largest = child }
                if largest == parent { break }
                entries.swapAt(parent, largest)
                parent = largest
            }
        }
        if entries.count == capacity { worst = entries[0].cost }
    }
}

/// The close look: one word at a time against the path, on scratch memory made once.
struct YapGlideBench {
    struct Evidence {
        /// Mean squared distance and mean difference of heading, laid over each other.
        var place = 0.0
        var heading = 0.0
        var startX = 0.0, startY = 0.0, endX = 0.0, endY = 0.0
        var corners = 0.0
        /// The logarithm of the path's length over the word's own.
        var ratio = 0.0
        var travel = 0.0

        /// How far the path is from the word's, in key widths.
        var distance: Double { place.squareRoot() }

        /// What all of it counts for against the word.
        var cost: Double {
            typealias Weight = YapGlideDecoder.Weight
            let travel = min(travel, Weight.evidenceTravelLimit)
            var cost = place * (Weight.place + Weight.placePerKeyWidth * travel)
            cost += heading * (Weight.heading + Weight.headingPerKeyWidth * travel)
            cost += Weight.startX * startX + Weight.startY * startY + Weight.endX * endX + Weight.endY * endY
            cost += Weight.corner * corners
            if ratio < 0 { cost += Weight.short * ratio * ratio }
            return cost
        }
    }

    private static let samples = YapGlideDecoder.sampleCount
    private var wordX = [Double](repeating: 0, count: YapGlideLexicon.maximumKeys)
    private var wordY = [Double](repeating: 0, count: YapGlideLexicon.maximumKeys)
    private var idealX = [Double](repeating: 0, count: samples)
    private var idealY = [Double](repeating: 0, count: samples)
    private var headingX = [Double](repeating: 0, count: samples)
    private var headingY = [Double](repeating: 0, count: samples)
    /// Two rows of the table the paths are laid over each other in: the cost of the best
    /// way to each pair of points, and the distance and heading that went into it.
    private var cells = [Double](repeating: 0, count: 6 * (samples + 1))

    mutating func compare(_ stroke: YapGlideStroke, with lexicon: YapGlideLexicon, word: Int) -> Evidence {
        let from = Int(lexicon.keyStart[word])
        let count = Int(lexicon.keyStart[word + 1]) - from
        var length = 0.0
        for offset in 0..<count {
            let key = Int(lexicon.keys[from + offset])
            wordX[offset] = stroke.keyX[key]
            wordY[offset] = stroke.keyY[key]
            if offset > 0 { length += stroke.gap[Int(lexicon.keys[from + offset - 1]) * 26 + key] }
        }

        var evidence = Evidence()
        evidence.travel = stroke.length
        evidence.ratio = log((stroke.length + 0.6) / (length + 0.6))
        func squared(_ value: Double) -> Double { value * value }
        evidence.startX = squared(stroke.startX - wordX[0])
        evidence.startY = squared(stroke.startY - wordY[0])
        evidence.endX = squared(stroke.endX - wordX[count - 1])
        evidence.endY = squared(stroke.endY - wordY[count - 1])
        for corner in stroke.corners {
            var nearest = 1.5
            for offset in 0..<count {
                nearest = min(nearest, squared(corner.x - wordX[offset]) + squared(corner.y - wordY[offset]))
            }
            evidence.corners += nearest
        }

        wordX.withUnsafeBufferPointer { wordX in
            wordY.withUnsafeBufferPointer { wordY in
                idealX.withUnsafeMutableBufferPointer { idealX in
                    idealY.withUnsafeMutableBufferPointer { idealY in
                        headingX.withUnsafeMutableBufferPointer { headingX in
                            headingY.withUnsafeMutableBufferPointer { headingY in
                                YapGlideStroke.resample(wordX, wordY, count: count, length: length, into: idealX, idealY)
                                YapGlideStroke.headings(
                                    UnsafeBufferPointer(idealX), UnsafeBufferPointer(idealY), into: headingX, headingY
                                )
                                cells.withUnsafeMutableBufferPointer { cells in
                                    Self.warp(
                                        stroke, idealX, idealY, headingX, headingY, cells: cells, into: &evidence
                                    )
                                }
                            }
                        }
                    }
                }
            }
        }
        return evidence
    }

    /// Lays the path over the word's own the way that fits best, each point against one or
    /// more of the other's, in order, and never far out of step (dynamic time warping).
    private static func warp(
        _ stroke: YapGlideStroke,
        _ idealX: UnsafeMutableBufferPointer<Double>, _ idealY: UnsafeMutableBufferPointer<Double>,
        _ headingX: UnsafeMutableBufferPointer<Double>, _ headingY: UnsafeMutableBufferPointer<Double>,
        cells: UnsafeMutableBufferPointer<Double>, into evidence: inout Evidence
    ) {
        let width = samples + 1
        let slack = YapGlideDecoder.sampleSlack
        // Column 0 of each row is a wall, and so is everything outside the band.
        for index in 0..<cells.count { cells[index] = .infinity }
        var above = 0, current = 3 * width
        stroke.x.withUnsafeBufferPointer { strokeX in
        stroke.y.withUnsafeBufferPointer { strokeY in
        stroke.headingX.withUnsafeBufferPointer { strokeHeadingX in
        stroke.headingY.withUnsafeBufferPointer { strokeHeadingY in
            var row = 0
            while row < samples {
                let x = strokeX[row], y = strokeY[row]
                let hx = strokeHeadingX[row], hy = strokeHeadingY[row]
                let low = max(0, row - slack), high = min(samples - 1, row + slack)
                cells[current + low] = .infinity
                var column = low
                while column <= high {
                    let dx = x - idealX[column], dy = y - idealY[column]
                    var place = dx * dx + dy * dy
                    if place > YapGlideDecoder.placeLimit { place = YapGlideDecoder.placeLimit }
                    let heading = 1 - (hx * headingX[column] + hy * headingY[column])
                    let step = place + YapGlideDecoder.headingInWarp * heading
                    // One to the right in memory: column 0 is the wall.
                    let here = current + column + 1
                    if row == 0, column == 0 {
                        cells[here] = 2 * step
                        cells[here + width] = 2 * place
                        cells[here + 2 * width] = 2 * heading
                    } else {
                        // Both a step on counts twice, so no way through is favored for
                        // having fewer steps.
                        let both = cells[above + column] + 2 * step
                        let down = cells[above + column + 1] + step
                        let along = cells[here - 1] + step
                        if both <= down, both <= along {
                            cells[here] = both
                            cells[here + width] = cells[above + column + width] + 2 * place
                            cells[here + 2 * width] = cells[above + column + 2 * width] + 2 * heading
                        } else if down <= along {
                            cells[here] = down
                            cells[here + width] = cells[above + column + 1 + width] + place
                            cells[here + 2 * width] = cells[above + column + 1 + 2 * width] + heading
                        } else {
                            cells[here] = along
                            cells[here + width] = cells[here - 1 + width] + place
                            cells[here + 2 * width] = cells[here - 1 + 2 * width] + heading
                        }
                    }
                    column += 1
                }
                if high + 2 < width { cells[current + high + 2] = .infinity }
                swap(&above, &current)
                row += 1
            }
        }}}}
        let end = above + samples
        evidence.place = cells[end + width] / Double(2 * samples)
        evidence.heading = cells[end + 2 * width] / Double(2 * samples)
    }
}
