import Foundation
#if canImport(YapCore)
import YapCore
#endif

// What is in the body of each kind of op. Text is in YapMeshOp.swift.
//
//   media        what it answers (16) ‖ the attachment with its length (4) ‖ the caption
//   edit         the message (16) ‖ the new words
//   transcript   the message (16) ‖ the transcript
//   delete       the message (16)
//   revoke       the message (16)
//   reaction     the message (16) ‖ an emoji, or nothing to take it back
//   read         for each device of the other person: device (16) ‖ epoch (4) ‖ up to which number (4)
//   event        what happened (1)
//   manifest     `YapMeshManifest`
//   private      the chat (16) ‖ what of it (1) ‖ which message (16) ‖ the value
//
// Delete and revoke name the message and not the attachment: a device that only ever sees the place of the
// message knows what they are about all the same.

struct YapMeshMediaBody: Equatable, Sendable, YapperSecret {
    static let captionLimit = 1_000
    let attachment: YapMeshAttachment
    let caption: String
    let replyTo: Data?

    init(_ attachment: YapMeshAttachment, caption: String, replyTo: Data?) {
        self.attachment = attachment
        self.caption = caption
        self.replyTo = replyTo
    }

    init(body: Data) throws {
        var reader = YapMeshReader(body)
        let reply = try reader.take(YapMeshOp.idBytes)
        replyTo = reply.contains { $0 != 0 } ? reply : nil
        attachment = try YapMeshAttachment(data: reader.long(limit: YapMeshOp.maxBody))
        guard let caption = String(data: reader.remaining(), encoding: .utf8) else { throw YapMesh.Failure.malformed }
        self.caption = caption
    }

    var body: Data {
        var writer = YapMeshWriter()
        writer.raw(replyTo ?? Data(count: YapMeshOp.idBytes))
        writer.long(attachment.data)
        writer.raw(Data(caption.utf8))
        return writer.data
    }
}

/// Edit, transcript, delete, revoke and reaction: all of them are about one message.
struct YapMeshAbout: Equatable, Sendable, YapperSecret {
    static let emojiBytes = 32
    let target: Data
    let rest: Data

    init(_ target: Data, _ rest: Data = Data()) {
        self.target = target
        self.rest = rest
    }

    init(body: Data, _ kind: YapMeshOpKind) throws {
        var reader = YapMeshReader(body)
        target = try reader.take(YapMeshOp.idBytes)
        rest = reader.remaining()
        switch kind {
        case .edit: guard let text = String(data: rest, encoding: .utf8), !text.isEmpty else { throw YapMesh.Failure.malformed }
        case .transcript: _ = try YapMeshAttachment.Transcript(data: rest)
        case .reaction:
            guard rest.count <= Self.emojiBytes, let emoji = String(data: rest, encoding: .utf8), emoji.count <= 1 else {
                throw YapMesh.Failure.malformed
            }
        default: guard rest.isEmpty else { throw YapMesh.Failure.malformed }
        }
    }

    var body: Data { target + rest }
    var text: String { String(decoding: rest, as: UTF8.self) }
}

/// How far somebody has a chat, by the numbers of the devices that wrote it. Two of them put together are
/// the larger number of each device, in whatever order they come. A time would not do: something that was
/// written earlier and came later would count as read without anybody having seen it.
struct YapMeshReach: Equatable, Sendable {
    static let maxStreams = 1_000
    var streams: [YapMeshKnown.Stream: UInt32]

    init(_ streams: [YapMeshKnown.Stream: UInt32]) { self.streams = streams }

    init(data: Data) throws {
        var reader = YapMeshReader(data)
        streams = [:]
        while !reader.isAtEnd {
            guard streams.count < Self.maxStreams else { throw YapMesh.Failure.tooLarge }
            let stream = YapMeshKnown.Stream(device: try reader.take(YapMesh.deviceBytes), epoch: try reader.number())
            streams[stream] = try reader.number()
        }
    }

    var data: Data {
        var writer = YapMeshWriter()
        for (stream, number) in streams.sorted(by: { ($0.key.device.hex, $0.key.epoch) < ($1.key.device.hex, $1.key.epoch) }) {
            writer.raw(stream.device)
            writer.number(stream.epoch)
            writer.number(number)
        }
        return writer.data
    }
}

/// Something only one's own devices are told.
struct YapMeshPrivate: Equatable, Sendable, YapperSecret {
    enum Key: UInt8, Sendable {
        case pin = 1
        case mute = 2
        /// Deleted for oneself.
        case hide = 3
        case draft = 4
        /// The chat was deleted, up to here (`YapMeshReach`).
        case clear = 5
        /// Said yes to a group, by the id of the group.
        case join = 6
        /// Read in a group, by its log, up to here. Between two people the other one is told as well.
        case read = 7
    }

    static let nothing = Data(count: YapMeshOp.idBytes)
    let chat: Data
    /// Nil for one of a later Yap.
    let key: Key?
    let item: Data
    let value: Data

    init(_ chat: Data, _ key: Key, item: Data = nothing, _ value: Data) {
        self.chat = chat
        self.key = key
        self.item = item
        self.value = value
    }

    init(body: Data) throws {
        var reader = YapMeshReader(body)
        chat = try reader.take(16)
        key = Key(rawValue: try reader.byte())
        item = try reader.take(YapMeshOp.idBytes)
        value = reader.remaining()
        if key == .clear || key == .read { _ = try YapMeshReach(data: value) }
    }

    var body: Data { chat + [key?.rawValue ?? 0] + item + value }
}

/// Something that happened in a chat, signed by the device it happened on.
enum YapMeshHappening: UInt8, Sendable {
    case screenshotsAllowed = 1
    case screenshotsOff = 2
    case screenshotTaken = 3
    /// Whoever wrote it has left the group.
    case left = 4

    var body: Data { Data([rawValue]) }
    /// Nil for one of a later Yap.
    init?(body: Data) { self.init(rawValue: body.first ?? 0) }
}
