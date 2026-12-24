import Foundation
#if canImport(YapCore)
import YapCore
#endif

/// Something sealed for one device. Whoever carries it sees which envelope it is, a tag that only those who
/// know the device can place, how long it is worth keeping, and one of five lengths.
///
///   version 1 ‖ kind (1) ‖ route (8) ‖ expires (8) ‖ header ‖ ciphertext
///
///   kind 1   header: session (8) ‖ ratchet key (32) ‖ pn (4) ‖ n (4)
///   kind 3   header: E (32) ‖ the sender's certificate (162) ‖ then as kind 1
///
/// Kind 2 is for groups, which there are none of yet.
struct YapMeshEnvelope: Equatable, Sendable {
    static let version: UInt8 = 1
    static let idBytes = 12
    static let routeBytes = 8
    static let lifetime: TimeInterval = 30 * 86_400
    static let maxBytes = 18 + 32 + 162 + YapMeshRatchetHeader.bytes + 65_536 + 16
    private static let weekMilliseconds: UInt64 = 7 * 86_400_000

    /// What comes with the first envelopes of a session, so that it can be begun without a server.
    struct Opening: Equatable, Sendable {
        let key: Data
        let certificate: YapperDeviceCert
    }

    let route: Data
    /// Milliseconds since 1970.
    let expires: UInt64
    let opening: Opening?
    let header: YapMeshRatchetHeader
    let body: Data
    let data: Data

    var id: Data { YapMesh.hash("envelope", data).prefix(Self.idBytes).bytes }

    // MARK: The route

    /// Another one every week. Device ids are random and only told inside links, so nobody else can work
    /// it out.
    static func route(to device: Data, expires: UInt64) -> Data {
        let sealed = expires - min(expires, UInt64(lifetime) * 1_000)
        var writer = YapMeshWriter()
        writer.raw(device)
        writer.number(sealed / weekMilliseconds)
        return YapMesh.hash("route", writer.data).prefix(routeBytes).bytes
    }

    func isRouted(to device: Data) -> Bool { route == Self.route(to: device, expires: expires) }

    // MARK: Sealing

    private static func front(route: Data, expires: UInt64, opening: Opening?) -> Data {
        var writer = YapMeshWriter()
        writer.byte(version)
        writer.byte(opening == nil ? 1 : 3)
        writer.raw(route)
        writer.number(expires)
        if let opening {
            writer.raw(opening.key)
            writer.raw(opening.certificate.data)
        }
        return writer.data
    }

    /// `ends` begins with this device.
    static func seal(
        _ content: Data, with ratchet: inout YapMeshRatchet, ends: YapMeshEnds, certificate: YapperDeviceCert, now: Date
    ) throws -> YapMeshEnvelope {
        let expires = YapMesh.milliseconds(now.addingTimeInterval(lifetime))
        let front = front(
            route: route(to: ends.otherDevice, expires: expires), expires: expires,
            opening: ratchet.opening.map { Opening(key: $0, certificate: certificate) })
        let sealed = try ratchet.seal(YapMeshPadding.pad(content)) { front + $0 + ends.data }
        return try YapMeshEnvelope(data: front + sealed.header.data + sealed.body)
    }

    /// What the seal covers besides the content. `ends` begins with whoever sent it.
    func associated(_ ends: YapMeshEnds) -> Data { data.dropLast(body.count) + ends.data }

    init(data raw: Data) throws {
        let data = raw.bytes
        guard let version = data.first else { throw YapMesh.Failure.malformed }
        guard version == Self.version else { throw YapMesh.Failure.unsupportedVersion }
        guard data.count <= Self.maxBytes else { throw YapMesh.Failure.tooLarge }
        var reader = YapMeshReader(data.dropFirst())
        let kind = try reader.byte()
        guard kind == 1 || kind == 3 else { throw YapMesh.Failure.unsupportedVersion }
        route = try reader.take(Self.routeBytes)
        expires = try reader.bounded()
        opening = kind == 1 ? nil
            : Opening(key: try reader.take(32), certificate: try YapperDeviceCert(data: reader.take(YapMeshRoster.certificateBytes)))
        header = try YapMeshRatchetHeader(&reader)
        body = reader.remaining()
        guard YapMeshPadding.sizes.contains(body.count - 16) else { throw YapMesh.Failure.malformed }
        self.data = data
    }
}

// MARK: - What is inside

/// An op on its way to one device, with what that device may not know yet.
///
///   version 1 ‖ who the chat is with: their card with its length (4), empty but for one's own devices
///   ‖ the certificate of the device that wrote it, with its length (4) ‖ the op
struct YapMeshContent: Equatable, Sendable, YapperSecret {
    private static let version: UInt8 = 1

    /// Only between the devices of one person: the other one may not have this contact.
    var peer: YapperCard?
    var author: YapperDeviceCert
    var op: YapMeshOp

    var data: Data {
        var writer = YapMeshWriter()
        writer.byte(Self.version)
        writer.long(peer?.data ?? Data())
        writer.long(author.data)
        writer.raw(op.data)
        return writer.data
    }

    init(op: YapMeshOp, author: YapperDeviceCert, peer: YapperCard?) {
        self.op = op
        self.author = author
        self.peer = peer
    }

    init(data: Data) throws {
        var reader = YapMeshReader(data)
        guard try reader.byte() == Self.version else { throw YapMesh.Failure.unsupportedVersion }
        let card = try reader.long(limit: 400)
        peer = card.isEmpty ? nil : try YapperCard(data: card)
        author = try YapperDeviceCert(data: reader.long(limit: YapMeshRoster.certificateBytes))
        op = try YapMeshOp(data: reader.remaining())
    }
}
