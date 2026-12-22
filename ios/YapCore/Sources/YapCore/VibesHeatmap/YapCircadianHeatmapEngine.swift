import Foundation

// "When Are You Sharpest?": the times of day somebody's voice is liveliest, their words come
// fastest and they save the most, worked out on the device from cadence samples.

// MARK: - Configuration

public struct YapCircadianHeatmapConfiguration: Equatable, Sendable {
    /// How many days back samples count at all.
    public let windowDays: Int
    /// After this many days a day counts half as much, so a new schedule takes over gently.
    public let halfLifeDays: Double
    /// How far each half hour spreads into its neighbors, in half hours. Zero is not at all.
    public let smoothingSigma: Double
    /// Below either of these there is no answer yet, only `.calibrating`.
    public let minDistinctDays: Int
    public let minSamples: Int

    public init(
        windowDays: Int = 30,
        halfLifeDays: Double = 14,
        smoothingSigma: Double = 1,
        minDistinctDays: Int = 5,
        minSamples: Int = 25
    ) {
        self.windowDays = min(max(windowDays, 1), 365)
        self.halfLifeDays = halfLifeDays.isFinite ? max(halfLifeDays, 0.5) : 14
        self.smoothingSigma = smoothingSigma.isFinite ? min(max(smoothingSigma, 0), 6) : 1
        self.minDistinctDays = max(minDistinctDays, 1)
        self.minSamples = max(minSamples, 1)
    }

    public static let `default` = YapCircadianHeatmapConfiguration()
}

// MARK: - Results

/// A stretch of the day that stands out from the hours around it.
public struct YapPeakSharpnessWindow: Equatable, Hashable, Sendable {
    public static let minutesPerDay = 1_440

    /// Minutes after local midnight, `0..<1440`.
    public let startMinute: Int
    /// Minutes after local midnight, `0..<1440`. Not after `startMinute` when the window
    /// runs to midnight or past it.
    public let endMinute: Int
    /// `0...1`, where 1 is the sharpest half hour of the day.
    public let intensity: Double

    public init(startMinute: Int, endMinute: Int, intensity: Double) {
        self.startMinute = Self.wrapped(startMinute)
        self.endMinute = Self.wrapped(endMinute)
        self.intensity = intensity.isFinite ? min(max(intensity, 0), 1) : 0
    }

    public var durationMinutes: Int { Self.wrapped(endMinute - startMinute) }

    /// `9:30–11:15 AM`, or `11:00 PM–1:00 AM` when the two ends are in different halves.
    public var formatted: String {
        let start = Self.clock(startMinute)
        let end = Self.clock(endMinute)
        let isOneHalf = start.period == end.period && endMinute > startMinute
        return isOneHalf
            ? "\(start.time)–\(end.time) \(end.period)"
            : "\(start.time) \(start.period)–\(end.time) \(end.period)"
    }

    private static func clock(_ minute: Int) -> (time: String, period: String) {
        let hour = minute / 60 % 12
        let time = "\(hour == 0 ? 12 : hour):" + String(format: "%02d", minute % 60)
        return (time, minute < minutesPerDay / 2 ? "AM" : "PM")
    }

    private static func wrapped(_ minute: Int) -> Int {
        let remainder = minute % minutesPerDay
        return remainder < 0 ? remainder + minutesPerDay : remainder
    }
}

public struct YapCircadianHeatmap: Equatable, Sendable {
    /// Half hours in a day.
    public static let binCount = 48
    public static let weekdayCount = 7
    public static let hourCount = 24

    /// One Sharpness Score for each half hour from midnight, smoothed. `0...1`, where 1 is
    /// the sharpest half hour.
    public let curve: [Double]
    /// `weekdayHours[weekday][hour]`, seven rows of 24, Sunday first whatever day the
    /// calendar starts its week on. `0...1`, where 1 is the sharpest hour of the week.
    public let weekdayHours: [[Double]]
    /// At most two, the sharper first. Empty when no time of day stands out.
    public let peakWindows: [YapPeakSharpnessWindow]
    /// One line. Names the windows in the order the day has them.
    public let summary: String
    /// What it was worked out from.
    public let dayCount: Int
    public let sampleCount: Int
}

public enum YapCircadianHeatmapResult: Equatable, Sendable {
    /// Not enough to go on. `daysCollected` never goes over `daysRequired`. The two are the
    /// same when there are days enough but too few samples in them.
    case calibrating(daysCollected: Int, daysRequired: Int)
    case ready(YapCircadianHeatmap)
    /// Privacy Lock is on. Carries nothing, not even how much has been collected.
    case locked

    public var heatmap: YapCircadianHeatmap? {
        if case .ready(let heatmap) = self { return heatmap }
        return nil
    }

    /// One line for any of the three.
    public var summary: String {
        switch self {
        case .calibrating(let collected, let required) where collected < required:
            return "Still learning your rhythm: \(collected) of \(required) days."
        case .calibrating:
            return "Still learning your rhythm. A little more use will fill it in."
        case .ready(let heatmap):
            return heatmap.summary
        case .locked:
            return "Your rhythm is hidden while Privacy Lock is on."
        }
    }
}

// MARK: - Engine

/// Works out the rhythm. The same samples, in any order, always give the same answer.
///
/// A half hour's score is how good it was times how regular it is. How good: vocal energy,
/// pace against the person's own usual pace, and captures. How regular: on what share of
/// the days it was used. Each day has one vote per half hour, however many samples it has
/// there, so a single long evening does not pass for a habit.
public struct YapCircadianHeatmapEngine: Sendable {
    private static let energyShare = 0.4
    private static let paceShare = 0.35
    private static let captureShare = 0.25
    /// The daily capture weight at which the capture part is 63% of the way to full.
    private static let captureScale = 0.5
    /// The share of days at which regularity stops growing quickly.
    private static let regularityKnee = 0.5
    private static let maxPeakWindows = 2
    /// The widest rise, in half hours, that still counts as one peak and not as the day.
    private static let maxPeakBins = 10
    /// How far a peak must stand above the time around it, of the highest score.
    private static let minPeakRise = 0.12
    /// How high a second peak must be, of the highest score.
    private static let minPeakScore = 0.5
    private static let binMinutes = 30
    private static let edgeMinutes = 15.0
    /// Below this a half hour gives its neighbors nothing a `Double` can hold, and the
    /// square of a far smaller one is zero, which cannot be divided by.
    private static let minSmoothingSigma = 1e-4

    public let configuration: YapCircadianHeatmapConfiguration
    /// Decides what local time and which day a sample was at, daylight saving included.
    public let calendar: Calendar

    /// `timeZone` is used in place of the calendar's own when given.
    public init(
        configuration: YapCircadianHeatmapConfiguration = .default,
        calendar: Calendar = .current,
        timeZone: TimeZone? = nil
    ) {
        var calendar = calendar
        if let timeZone { calendar.timeZone = timeZone }
        self.configuration = configuration
        self.calendar = calendar
    }

    public func analyze(
        samples: [YapCadenceSample],
        now: Date = Date(),
        isPrivacyLocked: Bool
    ) -> YapCircadianHeatmapResult {
        guard !isPrivacyLocked else { return .locked }

        let readings = readings(from: samples, now: now)
        var dayWeights: [Date: Double] = [:]
        for reading in readings { dayWeights[reading.day] = reading.dayWeight }
        guard dayWeights.count >= configuration.minDistinctDays, readings.count >= configuration.minSamples else {
            return .calibrating(
                daysCollected: min(dayWeights.count, configuration.minDistinctDays),
                daysRequired: configuration.minDistinctDays
            )
        }

        let binScores = scores(
            of: readings, cellCount: YapCircadianHeatmap.binCount, cell: \.bin,
            daysPossible: { _ in Self.sum(dayWeights) }
        )
        let curve = Self.relativeToHighest(smoothed(binScores))
        let windows = Self.peakWindows(in: curve)
        return .ready(YapCircadianHeatmap(
            curve: curve,
            weekdayHours: weekdayHours(of: readings, dayWeights: dayWeights),
            peakWindows: windows,
            summary: Self.summary(for: windows),
            dayCount: dayWeights.count,
            sampleCount: readings.count
        ))
    }

    // MARK: Samples To Readings

    /// A sample placed in local time, its pace compared with the person's usual one.
    private struct Reading {
        /// When the local day began. Tells days apart in any calendar, where a year, month
        /// and day may not: a Chinese leap month has the number of the month before it.
        let day: Date
        let dayWeight: Double
        /// 0 is Sunday.
        let weekday: Int
        let bin: Int
        let energy: Double?
        /// 0.5 is the person's usual pace, 1 is twice that or more.
        let pace: Double?
        let capture: Double
    }

    private func readings(from samples: [YapCadenceSample], now: Date) -> [Reading] {
        guard let oldest = calendar.date(byAdding: .day, value: -configuration.windowDays, to: now) else { return [] }
        // In order, because sums of fractions depend, very slightly, on theirs.
        let current = YapCadenceSample.onePerID(samples.filter {
            $0.timestamp >= oldest && $0.timestamp <= now && $0.carriesSignal
        })
        let usualTyping = Self.median(current.filter(\.source.isTyped).compactMap(\.wordsPerMinute))
        let usualSpeaking = Self.median(current.filter { !$0.source.isTyped }.compactMap(\.wordsPerMinute))
        let today = calendar.startOfDay(for: now)
        var weights: [Date: Double] = [:]

        return current.compactMap { sample in
            let parts = calendar.dateComponents([.weekday, .hour, .minute], from: sample.timestamp)
            guard let weekday = parts.weekday, (1...YapCircadianHeatmap.weekdayCount).contains(weekday),
                  let hour = parts.hour, (0..<YapCircadianHeatmap.hourCount).contains(hour),
                  let minute = parts.minute
            else { return nil }
            let day = calendar.startOfDay(for: sample.timestamp)
            let weight = weights[day] ?? {
                let age = calendar.dateComponents([.day], from: day, to: today).day ?? 0
                return pow(0.5, Double(max(age, 0)) / configuration.halfLifeDays)
            }()
            weights[day] = weight
            let usual = sample.source.isTyped ? usualTyping : usualSpeaking
            return Reading(
                day: day,
                dayWeight: weight,
                weekday: weekday - 1,
                bin: hour * 2 + (minute >= Self.binMinutes ? 1 : 0),
                energy: sample.vocalEnergy,
                pace: sample.wordsPerMinute.flatMap { pace in usual.map { min(pace / $0 / 2, 1) } },
                capture: sample.captureWeight
            )
        }
    }

    // MARK: Scores

    private struct WeightedMean {
        private var total = 0.0
        private var weight = 0.0

        mutating func add(_ value: Double?, weight: Double = 1) {
            guard let value else { return }
            total += value * weight
            self.weight += weight
        }

        var value: Double? { weight > 0 ? total / weight : nil }
    }

    private struct DayCellKey: Hashable {
        let day: Date
        let cell: Int
    }

    /// What one day had in one cell.
    private struct DayCell {
        let cell: Int
        let dayWeight: Double
        var energy = WeightedMean()
        var pace = WeightedMean()
        var capture = 0.0
    }

    private struct Cell {
        var days = 0.0
        var energy = WeightedMean()
        var pace = WeightedMean()
        var capture = 0.0
    }

    /// A score for each cell, `0...1`. `daysPossible` is how many days, weighted, a cell
    /// could have been used on.
    private func scores(
        of readings: [Reading],
        cellCount: Int,
        cell: (Reading) -> Int,
        daysPossible: (Int) -> Double
    ) -> [Double] {
        var dayCells: [DayCell] = []
        var positions: [DayCellKey: Int] = [:]
        for reading in readings {
            let index = cell(reading)
            let key = DayCellKey(day: reading.day, cell: index)
            let position = positions[key] ?? dayCells.count
            if position == dayCells.count {
                positions[key] = position
                dayCells.append(DayCell(cell: index, dayWeight: reading.dayWeight))
            }
            dayCells[position].energy.add(reading.energy)
            dayCells[position].pace.add(reading.pace)
            dayCells[position].capture += reading.capture
        }

        var cells = Array(repeating: Cell(), count: cellCount)
        var usual = Cell()
        for entry in dayCells {
            let weight = entry.dayWeight
            cells[entry.cell].days += weight
            cells[entry.cell].energy.add(entry.energy.value, weight: weight)
            cells[entry.cell].pace.add(entry.pace.value, weight: weight)
            cells[entry.cell].capture += min(entry.capture, YapCadenceSample.captureWeightRange.upperBound) * weight
            usual.energy.add(entry.energy.value, weight: weight)
            usual.pace.add(entry.pace.value, weight: weight)
        }

        return cells.enumerated().map { index, cell in
            let possible = daysPossible(index)
            guard cell.days > 0, possible > 0 else { return 0 }
            // What was not measured here is taken to be as usual: neither for nor against.
            let energy = cell.energy.value ?? usual.energy.value ?? 0
            let pace = cell.pace.value ?? usual.pace.value ?? 0
            let capture = 1 - exp(-cell.capture / possible / Self.captureScale)
            let quality = Self.energyShare * energy + Self.paceShare * pace + Self.captureShare * capture
            let share = min(cell.days / possible, 1)
            let regularity = share * (1 + Self.regularityKnee) / (share + Self.regularityKnee)
            return quality * regularity
        }
    }

    private func weekdayHours(of readings: [Reading], dayWeights: [Date: Double]) -> [[Double]] {
        let hours = YapCircadianHeatmap.hourCount
        var weekdayDays = Array(repeating: [Date: Double](), count: YapCircadianHeatmap.weekdayCount)
        for reading in readings { weekdayDays[reading.weekday][reading.day] = reading.dayWeight }
        // The one Sunday there is must not look like every Sunday: a weekday is taken to
        // have had at least its seventh of the days.
        let fewest = Self.sum(dayWeights) / Double(YapCircadianHeatmap.weekdayCount)
        let possible = weekdayDays.map { max(Self.sum($0), fewest) }
        let cells = Self.relativeToHighest(scores(
            of: readings,
            cellCount: YapCircadianHeatmap.weekdayCount * hours,
            cell: { $0.weekday * hours + $0.bin / 2 },
            daysPossible: { possible[$0 / hours] }
        ))
        return (0..<YapCircadianHeatmap.weekdayCount).map { Array(cells[($0 * hours)..<(($0 + 1) * hours)]) }
    }

    /// A Gaussian blur around the clock: 23:30 and 00:00 are neighbors like any other two.
    private func smoothed(_ values: [Double]) -> [Double] {
        let sigma = configuration.smoothingSigma
        guard sigma >= Self.minSmoothingSigma else { return values }
        let radius = min(Int((sigma * 3).rounded(.up)), (values.count - 1) / 2)
        let kernel = (-radius...radius).map { offset in
            (offset: offset, weight: exp(-Double(offset * offset) / (2 * sigma * sigma)))
        }
        let total = kernel.reduce(0) { $0 + $1.weight }
        return values.indices.map { index in
            kernel.reduce(0) { $0 + values[Self.wrapped(index + $1.offset, values.count)] * $1.weight } / total
        }
    }

    // MARK: Peaks

    /// The one or two rises that stand out, the higher first.
    ///
    /// From each local high the ground around it is taken in, highest first, until it is as
    /// wide as a peak may be or higher ground is met. The lowest point taken in is what the
    /// peak stands on, and the window is where the curve is over half way up from there.
    /// Busy hours next to a peak therefore raise what it stands on and do not widen it.
    private static func peakWindows(in curve: [Double]) -> [YapPeakSharpnessWindow] {
        let count = curve.count
        func value(_ index: Int) -> Double { curve[wrapped(index, count)] }

        var found: [(peak: Int, bins: ClosedRange<Int>, window: YapPeakSharpnessWindow)] = []
        let highs = curve.indices
            .filter { value($0) >= minPeakScore && value($0) > value($0 - 1) && value($0) >= value($0 + 1) }
            .sorted { value($0) == value($1) ? $0 < $1 : value($0) > value($1) }

        for peak in highs {
            let top = value(peak)
            var base = top
            var first = peak
            var last = peak
            while last - first + 1 < maxPeakBins {
                let next = max(value(first - 1), value(last + 1))
                if next > top { break }
                base = min(base, next)
                if value(first - 1) >= value(last + 1) { first -= 1 } else { last += 1 }
            }
            guard top - base >= minPeakRise else { continue }

            let level = (top + base) / 2
            first = peak
            last = peak
            while value(first - 1) > level { first -= 1 }
            while value(last + 1) > level { last += 1 }
            // A dip too shallow to split a window leaves its second high inside it.
            let isTaken = found.contains { other in
                other.bins.contains { wrapped($0, count) == peak }
            }
            guard !isTaken else { continue }

            // Scores belong to the middle of their half hour; the edge is where the line
            // between two middles crosses the level.
            func reach(_ inside: Int, _ outside: Int) -> Double {
                (value(inside) - level) / (value(inside) - value(outside)) * Double(binMinutes)
            }
            let start = (Double(first) + 0.5) * Double(binMinutes) - reach(first, first - 1)
            let end = (Double(last) + 0.5) * Double(binMinutes) + reach(last, last + 1)
            found.append((peak, first...last, YapPeakSharpnessWindow(
                startMinute: Int((start / edgeMinutes).rounded() * edgeMinutes),
                endMinute: Int((end / edgeMinutes).rounded() * edgeMinutes),
                intensity: top
            )))
            if found.count == maxPeakWindows { break }
        }
        return found.map(\.window)
    }

    private static func summary(for windows: [YapPeakSharpnessWindow]) -> String {
        guard !windows.isEmpty else { return "Your energy is steady, with no one time of day standing out." }
        let times = windows.sorted { $0.startMinute < $1.startMinute }.map(\.formatted)
        return "Your sharpest ideas happen \(times.joined(separator: " and "))."
    }

    // MARK: Arithmetic

    private static func relativeToHighest(_ values: [Double]) -> [Double] {
        guard let highest = values.max(), highest > 0 else { return values }
        return values.map { $0 / highest }
    }

    /// In the order of the days, so it comes out the same every time.
    private static func sum(_ dayWeights: [Date: Double]) -> Double {
        dayWeights.sorted { $0.key < $1.key }.reduce(0) { $0 + $1.value }
    }

    private static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let middle = sorted.count / 2
        return sorted.count.isMultiple(of: 2) ? (sorted[middle - 1] + sorted[middle]) / 2 : sorted[middle]
    }

    private static func wrapped(_ index: Int, _ count: Int) -> Int {
        let remainder = index % count
        return remainder < 0 ? remainder + count : remainder
    }
}
