import Foundation
#if canImport(YapCore)
import YapCore
#endif

// What came before what, on devices that were apart and whose clocks do not agree.
//
//   hlc    48 bits of milliseconds and 16 bits that count: what a person would call the time
//   prev   what an op was written after: the truth of it
//   depth  one more than the deepest of those
//   t      max(hlc, the latest t among prev + 1): worked out by each device for itself, and the same
//          on all of them, whatever way and in whatever order the ops came

public enum YapMeshClock {
    /// How far the clock of somebody else may push this device's own.
    static let maxLead: TimeInterval = 600

    static func hlc(_ date: Date) -> UInt64 { YapMesh.milliseconds(date) << 16 }
    public static func date(_ time: UInt64) -> Date { YapMesh.date(time >> 16) }

    /// The time of an op that is made now, after `latest`, the last one of its chat that is known here.
    static func next(after latest: UInt64?, now: Date) -> UInt64 {
        let mine = hlc(now)
        guard let latest else { return mine }
        return max(mine, min(latest + 1, hlc(now.addingTimeInterval(maxLead))))
    }

    static func time(hlc: UInt64, after prev: [UInt64]) -> UInt64 { max(hlc, (prev.max() ?? 0) + (prev.isEmpty ? 0 : 1)) }
    static func depth(after prev: [UInt64]) -> UInt64 { (prev.max() ?? 0) + 1 }
}

/// Where an op stands in its chat. The id only decides between two ops with one number, which a device
/// makes when its chats were lost and its keys were not.
struct YapMeshPlace: Comparable, Equatable, Sendable {
    var time: UInt64
    var depth: UInt64
    var device: Data
    var seq: UInt64
    var id: Data

    static func < (a: YapMeshPlace, b: YapMeshPlace) -> Bool {
        if a.time != b.time { return a.time < b.time }
        if a.depth != b.depth { return a.depth < b.depth }
        if a.device != b.device { return a.device.lexicographicallyPrecedes(b.device) }
        if a.seq != b.seq { return a.seq < b.seq }
        return a.id.lexicographicallyPrecedes(b.id)
    }
}
