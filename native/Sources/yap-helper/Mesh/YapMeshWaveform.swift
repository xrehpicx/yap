import Foundation
#if canImport(YapCore)
import YapCore
#endif

/// How loud a voice note is along its way: 48 bars of 32 steps, thirty bytes in all.
public enum YapMeshWaveform {
    public static let bars = 48
    public static let steps: UInt8 = 31
    static let packedBytes = 30

    /// The loudest bar reaches the top, unless there is next to nothing to hear.
    public static func make(_ samples: [Float]) -> [UInt8] {
        guard !samples.isEmpty else { return Array(repeating: 0, count: bars) }
        let levels = (0..<bars).map { bar -> Float in
            let from = samples.count * bar / bars, to = max(from + 1, samples.count * (bar + 1) / bars)
            let part = samples[min(from, samples.count - 1)..<min(to, samples.count)]
            let sum = part.reduce(Float(0)) { $0 + ($1.isFinite ? $1 * $1 : 0) }
            return (sum / Float(max(1, part.count))).squareRoot()
        }
        let top = max(levels.max() ?? 0, 0.02)
        // The root lifts the quiet parts, which are most of speech.
        return levels.map { UInt8(min(Float(steps), (($0 / top).squareRoot() * Float(steps)).rounded())) }
    }

    /// Five bits each, the first one first.
    static func pack(_ values: [UInt8]) -> Data {
        var data = Data(count: packedBytes)
        for (index, value) in values.prefix(bars).enumerated() {
            for bit in 0..<5 where min(value, steps) >> (4 - bit) & 1 == 1 {
                let place = index * 5 + bit
                data[place / 8] |= 0x80 >> (place % 8)
            }
        }
        return data
    }

    static func unpack(_ packed: Data) throws -> [UInt8] {
        let data = packed.bytes
        guard data.count == packedBytes else { throw YapMesh.Failure.malformed }
        return (0..<bars).map { index in
            (0..<5).reduce(UInt8(0)) { value, bit in
                let place = index * 5 + bit
                return value << 1 | (data[place / 8] >> (7 - place % 8) & 1)
            }
        }
    }
}
