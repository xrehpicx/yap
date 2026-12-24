import Foundation
#if canImport(YapCore)
import YapCore
#endif

/// Which devices are a person's, said by that person. A card names somebody, and a message has to reach
/// devices.
///
///   version 1 ‖ IK (32) ‖ revision (4) ‖ how many (1) ‖ each: certificate (162) ‖ state (1) ‖ since (8)
///   ‖ signature (64), by IK
public struct YapMeshRoster: Equatable, Sendable {
    static let version: UInt8 = 1
    static let maxDevices = 8
    static let certificateBytes = 162
    static let maxBytes = 38 + maxDevices * (certificateBytes + 9) + YapMesh.signatureBytes
    private static let purpose = "mesh-roster"

    enum State: UInt8, Sendable {
        case inUse = 1
        case removed = 2
    }

    struct Entry: Equatable, Sendable {
        var certificate: YapperDeviceCert
        var state: State
        /// When, as a hybrid clock has it. What a removed device wrote later than this counts for nothing.
        var since: UInt64
        var device: Data { certificate.deviceID }

        /// Of two that were said of one device. The same whichever comes first.
        func merged(with other: Entry) -> Entry {
            var merged = self
            if (other.certificate.issuedAt, other.certificate.data.hex) > (certificate.issuedAt, certificate.data.hex) {
                merged.certificate = other.certificate
            }
            if state == other.state { merged.since = min(since, other.since) } else {
                // Once removed, always removed.
                let removal = state == .removed ? self : other
                merged.state = .removed
                merged.since = removal.since
            }
            return merged
        }
    }

    let identityKey: Data
    let revision: UInt32
    let entries: [Entry]
    let data: Data

    static func unsigned(identityKey: Data, revision: UInt32, entries: [Entry]) -> Data {
        var writer = YapMeshWriter()
        writer.byte(version)
        writer.raw(identityKey)
        writer.number(revision)
        writer.byte(UInt8(entries.count))
        for entry in entries {
            writer.raw(entry.certificate.data)
            writer.byte(entry.state.rawValue)
            writer.number(entry.since)
        }
        return writer.data
    }

    init(entries: [Entry], revision: UInt32, keys: YapperMeshKeys) throws {
        let sorted = Self.trimmed(entries)
        let signed = Self.unsigned(identityKey: keys.card.identityKey, revision: revision, entries: sorted)
        try self.init(data: signed + keys.signAsIdentity(signed, for: Self.purpose))
    }

    /// Throws unless the person in it signed it, and every certificate in it.
    init(data raw: Data) throws {
        let data = raw.bytes
        guard let version = data.first else { throw YapMesh.Failure.malformed }
        guard version == Self.version else { throw YapMesh.Failure.unsupportedVersion }
        guard data.count <= Self.maxBytes else { throw YapMesh.Failure.tooLarge }
        var reader = YapMeshReader(data.dropFirst())
        let identityKey = try reader.take(YapMesh.keyBytes)
        self.identityKey = identityKey
        revision = try reader.number()
        let count = Int(try reader.byte())
        guard (1...Self.maxDevices).contains(count) else { throw YapMesh.Failure.malformed }
        entries = try (0..<count).map { _ in
            let certificate = try YapperDeviceCert(data: reader.take(Self.certificateBytes))
            guard let state = State(rawValue: try reader.byte()) else { throw YapMesh.Failure.malformed }
            return Entry(certificate: certificate, state: state, since: try reader.bounded())
        }
        let signature = try reader.take(YapMesh.signatureBytes)
        try reader.end()
        guard Set(entries.map(\.device)).count == count else { throw YapMesh.Failure.malformed }
        guard YapperMeshKeys.isSigned(data.dropLast(YapMesh.signatureBytes).bytes, signature, by: identityKey, for: Self.purpose),
              entries.allSatisfy({ Self.isAuthentic($0.certificate, identityKey) })
        else { throw YapMesh.Failure.notAuthentic }
        self.data = data
    }

    /// Theirs, whether or not it still holds: what an old device wrote is read long after.
    static func isAuthentic(_ certificate: YapperDeviceCert, _ identityKey: Data) -> Bool {
        do { try certificate.verify(identityKey: identityKey) } catch YapperID.Failure.expired { return true } catch { return false }
        return true
    }

    func entry(_ device: Data) -> Entry? { entries.first { $0.device == device } }

    /// In one order, and at most eight: the ones in use first, and of those removed the latest.
    static func trimmed(_ entries: [Entry]) -> [Entry] {
        let order = entries.sorted {
            if $0.state != $1.state { return $0.state == .inUse }
            if $0.since != $1.since { return $0.state == .inUse ? $0.since < $1.since : $0.since > $1.since }
            return $0.device.lexicographicallyPrecedes($1.device)
        }
        return Array(order.prefix(maxDevices))
    }

    static func merged(_ a: [Entry], _ b: [Entry]) -> [Entry] {
        var byDevice: [Data: Entry] = [:]
        for entry in a + b { byDevice[entry.device] = byDevice[entry.device]?.merged(with: entry) ?? entry }
        return trimmed(Array(byDevice.values))
    }

    /// Later than any that went before: minutes since 1970, or one more than the last.
    static func nextRevision(after last: UInt32, now: Date) -> UInt32 {
        max(UInt32(clamping: YapMesh.milliseconds(now) / 60_000), last == .max ? .max : last + 1)
    }

    /// One's own, put together. Nil when `mine` says all of it already.
    func merging(_ others: [Entry], keys: YapperMeshKeys, now: Date) throws -> YapMeshRoster? {
        let all = Self.merged(entries, others)
        guard all != entries else { return nil }
        return try YapMeshRoster(entries: all, revision: Self.nextRevision(after: revision, now: now), keys: keys)
    }
}
