import Foundation

// Pictures made by a paired Mac's FLUX.2-Klein: keyboard stickers and Ambient cards.
//
//   POST /v1/compute/image    YapStickerRequest → YapStickerResponse
//
// There is no picture model on this iPhone, so without a Mac there is no picture, and the
// screen says why. What comes back is kept in Yap's private container, never in Photos.

public enum YapStickerStyle: String, Codable, CaseIterable, Sendable {
    case sticker
    case ambientCard
}

public enum YapStickerError: Error, Equatable, Sendable {
    case emptyPrompt
    case promptTooLong
    case unavailable(YapMacParityFailure)
    /// What came back is not a PNG, or is larger than a sticker can be.
    case invalidImage
    /// It was made, and could not be saved.
    case notSaved

    /// What the keyboard and the Ambient card say. `nil` when it was only called off.
    public func message(macName: String? = nil) -> String? {
        let mac = macName.flatMap { $0.isEmpty ? nil : $0 } ?? "your Mac"
        switch self {
        case .emptyPrompt: return "Describe what to make."
        case .promptTooLong: return "Keep the description under \(YapRemoteStickerClient.maxPromptCharacters) characters."
        case .invalidImage: return "The picture didn’t come through. Try again."
        case .notSaved: return "The picture couldn’t be saved. Check the free space on this iPhone."
        case .unavailable(let reason):
            switch reason {
            case .noMac: return "Pair a Mac to make stickers. They’re made by the image model on your Mac."
            case .privacyLocked: return "Privacy Lock is on. Turn it off to make stickers on your Mac."
            case .notChecked, .offline: return "Can’t reach \(mac). Stickers need your Mac awake and on the same Wi-Fi or Tailscale."
            case .featureMissing: return "FLUX.2 isn’t installed on \(mac) yet. Download it there in Settings → Models."
            case .disabled: return "Compute is off on \(mac). Turn on “Let paired iPhones use this Mac” there."
            case .updateMac, .updateRequired(.mac): return "Update Yap on \(mac) to make stickers."
            case .updateRequired(.iPhone): return "Update Yap on this iPhone to make stickers."
            case .busy: return "\(macName ?? "Your Mac") is busy. Try again in a moment."
            case .timeout: return "\(macName ?? "Your Mac") took too long. Try again."
            case .unauthorized: return "Pair \(mac) again to make stickers."
            case .vaultLocked, .macMuted, .screenLocked: return "Unlock \(mac), then try again."
            case .paused: return "Yap is paused on \(mac)."
            case .invalidRequest: return "Your Mac can’t make that. Try describing it differently."
            case .badResponse, .server, .confirmationExpired, .ambiguousDelivery: return "The picture didn’t come through. Try again."
            case .cancelled: return nil
            }
        }
    }
}

struct YapStickerRequest: Codable, Equatable, Sendable {
    var requestId: UUID
    var prompt: String
    var style: YapStickerStyle
    /// From 1. `nil` lets the Mac pick one.
    var seed: UInt32?
}

struct YapStickerResponse: Decodable, Sendable {
    var pngBase64: Data
    var seed: UInt64?
    /// What the Mac calls the file. Never used as a name here, and an answer that tries to
    /// name a place outside its folder is not taken.
    var filename: String?

    private enum CodingKeys: String, CodingKey {
        case pngBase64, seed, filename
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        pngBase64 = try c.decode(Data.self, forKey: .pngBase64)
        seed = try? c.decodeIfPresent(UInt64.self, forKey: .seed)
        filename = try? c.decodeIfPresent(String.self, forKey: .filename)
    }
}

/// A picture a Mac made, kept on this iPhone.
public struct YapSticker: YapPrivateMediaEntry {
    public var id: UUID
    public var style: YapStickerStyle
    public var prompt: String
    public var relativePath: String
    public var byteCount: Int
    public var width: Int
    public var height: Int
    public var seed: UInt64?
    public var createdAt: Date
    public var lastUsedAt: Date

    public func shownPrompt(_ privacy: YapMacParityPrivacy) -> String {
        privacy.shown(prompt)
    }
}

public enum YapPNG {
    public static let maxBytes = 4 * 1024 * 1024
    /// Nothing the Mac makes comes near this. A small file can claim to be enormous, and
    /// would take that much memory to show.
    static let maxSide = 4_096
    static let signature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

    /// The size of the picture in `data`, or `nil` when that is not a PNG Yap will keep.
    public static func size(of data: Data) -> (width: Int, height: Int)? {
        guard data.count <= maxBytes else { return nil }
        let head = [UInt8](data.prefix(24))
        guard head.count == 24, head[0..<8].elementsEqual(signature),
              head[12..<16].elementsEqual(Array("IHDR".utf8)) else { return nil }
        let width = head[16..<20].reduce(0) { $0 << 8 | Int($1) }
        let height = head[20..<24].reduce(0) { $0 << 8 | Int($1) }
        guard (1...maxSide).contains(width), (1...maxSide).contains(height) else { return nil }
        return (width, height)
    }
}

public struct YapRemoteStickerClient: Sendable {
    public static let path = "/v1/compute/image"
    public static let maxPromptCharacters = 500
    public static let directoryName = "mac-stickers"
    public static let maxEntries = 120
    public static let maxBytes = 80 * 1024 * 1024
    /// The first picture after a while has the model to load.
    public static let timeout: TimeInterval = 110
    /// Base64 is a third longer than what it holds.
    static let maxResponseBytes = YapPNG.maxBytes / 3 * 4 + 64 * 1024

    public let store: YapPrivateMediaStore<YapSticker>
    private let api: YapMacParityAPI
    private let privacy: YapMacParityPrivacyCheck

    /// - Parameter containerURL: `YapSharedStore.containerURL`.
    public init(api: YapMacParityAPI, containerURL: URL, privacy: @escaping YapMacParityPrivacyCheck) {
        self.api = api
        self.privacy = privacy
        store = YapPrivateMediaStore(
            containerURL: containerURL, directoryName: Self.directoryName,
            maxEntries: Self.maxEntries, maxBytes: Self.maxBytes
        )
    }

    public static func validatedPrompt(_ prompt: String) -> Result<String, YapStickerError> {
        let prompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if prompt.isEmpty { return .failure(.emptyPrompt) }
        return prompt.count <= maxPromptCharacters ? .success(prompt) : .failure(.promptTooLong)
    }

    /// Why no picture can be made now, to show before anyone types. `nil` when one can.
    public func unavailability(in fleet: YapMacParityFleet, now: Date = Date()) -> YapStickerError? {
        if privacy().blocksOffload { return .unavailable(.privacyLocked) }
        return fleet.unavailability(for: .fluxImageGen, now: now).map(YapStickerError.unavailable)
    }

    public func make(
        _ prompt: String,
        style: YapStickerStyle,
        seed: UInt32? = nil,
        fleet: YapMacParityFleet,
        now: Date = Date()
    ) async -> Result<YapSticker, YapStickerError> {
        let words: String
        switch Self.validatedPrompt(prompt) {
        case .success(let valid): words = valid
        case .failure(let error): return .failure(error)
        }
        let request = YapStickerRequest(requestId: UUID(), prompt: words, style: style, seed: seed == 0 ? nil : seed)
        let answer = await api.firstAnswer(
            Self.path,
            feature: .fluxImageGen,
            fleet: fleet,
            privacy: privacy,
            timeout: Self.timeout,
            maxResponseBytes: Self.maxResponseBytes,
            now: now,
            as: YapStickerResponse.self,
            body: { _ in request },
            accept: { answer, _ -> (YapStickerResponse, width: Int, height: Int)? in
                if let name = answer.filename, YapPrivateRelativePath.validated(name) == nil { return nil }
                return YapPNG.size(of: answer.pngBase64).map { (answer, $0.width, $0.height) }
            }
        )
        switch answer {
        case .failure(.badResponse):
            return .failure(.invalidImage)
        case .failure(let reason):
            return .failure(.unavailable(reason))
        case .success(let (made, width, height)):
            let id = UUID()
            let sticker = YapSticker(
                id: id,
                style: style,
                prompt: words,
                relativePath: "\(Self.directoryName)/\(id.uuidString).png",
                byteCount: made.pngBase64.count,
                width: width,
                height: height,
                seed: made.seed ?? request.seed.map(UInt64.init),
                createdAt: now,
                lastUsedAt: now
            )
            do {
                try store.add(sticker, data: made.pngBase64)
                return .success(sticker)
            } catch {
                return .failure(.notSaved)
            }
        }
    }
}
