import Foundation
#if canImport(YapCore)
import YapCore
#endif

/// "I have these", signed by the device that envelopes were for. It goes back by any way there is, and
/// whoever carries one of those envelopes lets go of it.
///
///   version 1 ‖ device (16) ‖ how many (2) ‖ envelope ids (12 each) ‖ at (8) ‖ signature (64)
struct YapMeshReceipt: Equatable, Sendable {
    static let version: UInt8 = 1
    static let maxIDs = 1_000
    private static let purpose = "mesh-receipt"

    let device: Data
    let envelopes: [Data]
    /// Milliseconds since 1970.
    let at: UInt64
    let data: Data

    static func unsigned(device: Data, envelopes: [Data], at: UInt64) -> Data {
        var writer = YapMeshWriter()
        writer.byte(version)
        writer.raw(device)
        writer.number(UInt16(envelopes.count))
        envelopes.forEach { writer.raw($0) }
        writer.number(at)
        return writer.data
    }

    init(envelopes: [Data], at now: Date, keys: YapperMeshKeys) throws {
        guard (1...Self.maxIDs).contains(envelopes.count) else { throw YapMesh.Failure.malformed }
        let signed = Self.unsigned(device: keys.deviceID, envelopes: envelopes, at: YapMesh.milliseconds(now))
        try self.init(data: signed + keys.sign(signed, for: Self.purpose))
    }

    init(data raw: Data) throws {
        let data = raw.bytes
        guard let version = data.first else { throw YapMesh.Failure.malformed }
        guard version == Self.version else { throw YapMesh.Failure.unsupportedVersion }
        var reader = YapMeshReader(data.dropFirst())
        device = try reader.take(YapMesh.deviceBytes)
        let count: UInt16 = try reader.number()
        guard (1...Self.maxIDs).contains(Int(count)) else { throw YapMesh.Failure.malformed }
        envelopes = try (0..<count).map { _ in try reader.take(YapMeshEnvelope.idBytes) }
        at = try reader.bounded()
        _ = try reader.take(YapMesh.signatureBytes)
        try reader.end()
        self.data = data
    }

    func isSigned(by certificate: YapperDeviceCert) -> Bool {
        certificate.deviceID == device
            && YapperMeshKeys.isSigned(
                data.dropLast(YapMesh.signatureBytes).bytes, data.suffix(YapMesh.signatureBytes).bytes,
                by: certificate.signPublicKey, for: Self.purpose)
    }
}

/// "I could not open this one", signed by the device it was for. Whoever sealed it starts anew with that
/// device and sends again. It goes back the way a receipt does.
///
///   version 1 ‖ device (16) ‖ session (8) ‖ envelope id (12) ‖ at (8) ‖ signature (64)
struct YapMeshReset: Equatable, Sendable {
    static let version: UInt8 = 1
    private static let purpose = "mesh-reset"

    let device: Data
    let session: Data
    let envelope: Data
    let at: UInt64
    let data: Data

    static func unsigned(device: Data, session: Data, envelope: Data, at: UInt64) -> Data {
        var writer = YapMeshWriter()
        writer.byte(version)
        writer.raw(device)
        writer.raw(session)
        writer.raw(envelope)
        writer.number(at)
        return writer.data
    }

    init(session: Data, envelope: Data, at now: Date, keys: YapperMeshKeys) throws {
        let signed = Self.unsigned(device: keys.deviceID, session: session, envelope: envelope, at: YapMesh.milliseconds(now))
        try self.init(data: signed + keys.sign(signed, for: Self.purpose))
    }

    init(data raw: Data) throws {
        let data = raw.bytes
        guard let version = data.first else { throw YapMesh.Failure.malformed }
        guard version == Self.version else { throw YapMesh.Failure.unsupportedVersion }
        var reader = YapMeshReader(data.dropFirst())
        device = try reader.take(YapMesh.deviceBytes)
        session = try reader.take(YapMeshRatchet.idBytes)
        envelope = try reader.take(YapMeshEnvelope.idBytes)
        at = try reader.bounded()
        _ = try reader.take(YapMesh.signatureBytes)
        try reader.end()
        self.data = data
    }

    func isSigned(by certificate: YapperDeviceCert) -> Bool {
        certificate.deviceID == device
            && YapperMeshKeys.isSigned(
                data.dropLast(YapMesh.signatureBytes).bytes, data.suffix(YapMesh.signatureBytes).bytes,
                by: certificate.signPublicKey, for: Self.purpose)
    }
}
