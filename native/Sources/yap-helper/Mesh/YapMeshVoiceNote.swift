import AVFoundation
import Combine
import Foundation
#if canImport(YapCore)
import YapCore
#endif

/// Speech as AAC, in memory from beginning to end: nothing that was said is ever in a file that can be read.
/// ADTS, which is AAC with a few bytes in front of each packet and needs no container.
///
/// Not Opus. `AVAudioConverter` makes it on some systems only, and a note has to play on every device.
public enum YapMeshVoiceCodec {
    public static let sampleRate = 16_000.0
    public static let mime = "audio/aac"
    /// For `AVAudioPlayer`.
    public static let typeHint = "public.aac-audio"
    static let bitRate = 24_000
    /// The converter holds back what it is given in larger pieces.
    private static let pieceFrames: AVAudioFrameCount = 1_024
    private static let rates = [96_000, 88_200, 64_000, 48_000, 44_100, 32_000, 24_000, 22_050, 16_000, 12_000, 11_025, 8_000, 7_350]

    private static var pcm: AVAudioFormat? { AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1) }

    private static func aac(_ rate: Double, _ channels: UInt32) -> AVAudioFormat? {
        var description = AudioStreamBasicDescription(
            mSampleRate: rate, mFormatID: kAudioFormatMPEG4AAC, mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: 1_024,
            mBytesPerFrame: 0, mChannelsPerFrame: channels, mBitsPerChannel: 0, mReserved: 0)
        return AVAudioFormat(streamDescription: &description)
    }

    /// 16 kHz, one channel. Nil when this device cannot.
    public static func encode(_ samples: [Float]) -> Data? { encode(samples, bitRate: bitRate) }

    /// With more bits for what is not speech.
    public static func encode(_ samples: [Float], bitRate: Int) -> Data? {
        guard !samples.isEmpty, let pcm, let aac = aac(sampleRate, 1), let converter = AVAudioConverter(from: pcm, to: aac),
              let input = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: pieceFrames) else { return nil }
        converter.bitRate = bitRate
        let output = AVAudioCompressedBuffer(format: aac, packetCapacity: 8, maximumPacketSize: max(converter.maximumOutputPacketSize, 1_536))
        var data = Data(), place = 0
        while true {
            output.byteLength = 0
            output.packetCount = 0
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, state in
                guard place < samples.count, let channel = input.floatChannelData?[0] else {
                    state.pointee = .endOfStream
                    return nil
                }
                let count = min(samples.count - place, Int(pieceFrames))
                samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress! + place, count: count) }
                input.frameLength = AVAudioFrameCount(count)
                place += count
                state.pointee = .haveData
                return input
            }
            guard status != .error, error == nil else { return nil }
            if let packets = output.packetDescriptions {
                for index in 0..<Int(output.packetCount) {
                    let packet = packets[index], size = Int(packet.mDataByteSize)
                    data.append(header(size, rate: Int(sampleRate), channels: 1))
                    data.append(Data(bytes: output.data + Int(packet.mStartOffset), count: size))
                }
            }
            if status == .endOfStream || output.packetCount == 0 { return data.isEmpty ? nil : data }
        }
    }

    private static func header(_ size: Int, rate: Int, channels: UInt8) -> Data {
        let length = size + 7, index = UInt8(rates.firstIndex(of: rate) ?? 8)
        return Data([
            0xFF, 0xF1, 0x40 | index << 2 | channels >> 2, (channels & 3) << 6 | UInt8(length >> 11 & 3), UInt8(length >> 3 & 0xFF),
            UInt8(length & 7) << 5 | 0x1F, 0xFC
        ])
    }

    /// No note is longer. A few bytes can stand for a second of silence, so what somebody sent is held to this
    /// before any of it is unpacked, and while it is.
    static let maxSamples = Int(YapMeshVoiceRecorder.longest * sampleRate)

    /// As many as the longest note has, and those that an encoder puts around it.
    static func maxPackets(_ rate: Int) -> Int { Int((YapMeshVoiceRecorder.longest * Double(rate) / 1_024).rounded(.up)) + 8 }

    /// Back to samples, for a recognizer. Nil when it is something else, or longer than a note can be.
    public static func decode(_ data: Data) -> [Float]? {
        let bytes = [UInt8](data)
        var packets: [Range<Int>] = [], place = 0, rate = 0, channels = 0
        while place + 7 <= bytes.count {
            // The last two bits: one block in each packet, and not up to four.
            guard bytes[place] == 0xFF, bytes[place + 1] & 0xF6 == 0xF0, bytes[place + 6] & 3 == 0 else { return nil }
            let front = bytes[place + 1] & 1 == 1 ? 7 : 9
            let length = Int(bytes[place + 3] & 3) << 11 | Int(bytes[place + 4]) << 3 | Int(bytes[place + 5] >> 5)
            let index = Int(bytes[place + 2] >> 2 & 15)
            guard length > front, place + length <= bytes.count, index < rates.count else { return nil }
            let itsChannels = Int(bytes[place + 2] & 1) << 2 | Int(bytes[place + 3] >> 6)
            if packets.isEmpty { (rate, channels) = (rates[index], itsChannels) }
            guard rates[index] == rate, itsChannels == channels, packets.count < maxPackets(rate) else { return nil }
            packets.append(place + front..<place + length)
            place += length
        }
        guard place == bytes.count, !packets.isEmpty, channels == 1 || channels == 2, let pcm, let aac = aac(Double(rate), UInt32(channels)),
              let converter = AVAudioConverter(from: aac, to: pcm), let largest = packets.map(\.count).max(),
              let output = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: 8_192) else { return nil }
        let input = AVAudioCompressedBuffer(format: aac, packetCapacity: 1, maximumPacketSize: largest)
        var samples: [Float] = [], next = 0
        while true {
            output.frameLength = 0
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, state in
                guard next < packets.count else {
                    state.pointee = .endOfStream
                    return nil
                }
                let packet = packets[next]
                next += 1
                bytes.withUnsafeBytes { input.data.copyMemory(from: $0.baseAddress! + packet.lowerBound, byteCount: packet.count) }
                input.byteLength = UInt32(packet.count)
                input.packetCount = 1
                input.packetDescriptions?[0] = AudioStreamPacketDescription(
                    mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(packet.count))
                state.pointee = .haveData
                return input
            }
            guard status != .error, error == nil else { return nil }
            let count = min(Int(output.frameLength), maxSamples - samples.count)
            if let channel = output.floatChannelData?[0] { samples += UnsafeBufferPointer(start: channel, count: count) }
            if status == .endOfStream || output.frameLength == 0 || samples.count >= maxSamples { return samples }
        }
    }
}

/// The one microphone of the app, as a voice note needs it. What it hears stays in memory.
public protocol YapMeshMicrophone: AnyObject {
    /// `level` from 0 to 1 and the words so far, about ten times a second. `lost` when something else has the
    /// microphone now, or it cannot be had: nothing more is said after that.
    func start(heard: @escaping (_ level: Double, _ words: String) -> Void, lost: @escaping (String) -> Void)
    /// The samples at 16 kHz at once, and the transcript when it is made. Nil when nothing was made out.
    func stop(_ recorded: @escaping ([Float]) -> Void, transcript: @escaping (YapMeshAttachment.Transcript?) -> Void)
    /// Throws away whatever there is.
    func cancel()
}

/// One voice note, from the press to where it goes. On the main thread.
public final class YapMeshVoiceRecorder: ObservableObject, @unchecked Sendable {
    public enum Phase: Equatable, Sendable {
        case idle
        /// For as long as the finger is down.
        case held
        /// The finger has let go, and it goes on.
        case locked
        /// Stopped, to be listened to first.
        case preview
    }

    public struct Note: Equatable, Sendable, YapperSecret {
        public let audio: Data
        public let duration: TimeInterval
        public let waveform: [UInt8]
        public var transcript: YapMeshAttachment.Transcript?
    }

    /// Anything shorter was a tap.
    public static let shortest: TimeInterval = 0.7
    public static let longest: TimeInterval = 300
    /// The end is near.
    public static let lastSeconds: TimeInterval = 10
    /// How long the note waits for its words before it goes without them.
    public static let patience: TimeInterval = 1.5
    private static let shownLevels = 120

    @Published public private(set) var phase = Phase.idle
    @Published public private(set) var seconds: TimeInterval = 0
    /// The last ones, the latest at the end.
    @Published public private(set) var levels: [Double] = []
    @Published public private(set) var words = ""
    /// Only for `preview`.
    @Published public private(set) var note: Note?
    /// "Hold to record.", or why it did not go.
    @Published public var hint: String?

    public var isRecording: Bool { phase == .held || phase == .locked }
    public var isNearlyOver: Bool { isRecording && seconds >= Self.longest - Self.lastSeconds }

    private let microphone: YapMeshMicrophone
    private let isLocked: () -> Bool
    private let send: (Note) -> Void
    /// The words came after the note had gone.
    private let sendWords: (YapMeshAttachment.Transcript) -> Void
    private let encode: ([Float]) -> Data?
    private let after: (TimeInterval, @escaping () -> Void) -> Void
    private let now: () -> TimeInterval
    /// Another one with every note. What comes back for an earlier one is dropped.
    private var turn = 0
    private var began: TimeInterval = 0
    /// The microphone was told to stop. It is told once: a second press, the five minutes or the app being put away
    /// find the note on its way already.
    private var isEnding = false

    /// - Parameters:
    ///   - isLocked: Privacy Lock, read afresh.
    ///   - send: the note goes. Asked again whether it may by whoever sends it.
    public init(
        microphone: YapMeshMicrophone, isLocked: @escaping () -> Bool, send: @escaping (Note) -> Void,
        sendWords: @escaping (YapMeshAttachment.Transcript) -> Void,
        encode: @escaping ([Float]) -> Data? = YapMeshVoiceCodec.encode,
        after: @escaping (TimeInterval, @escaping () -> Void) -> Void = { DispatchQueue.main.asyncAfter(deadline: .now() + $0, execute: $1) },
        now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.microphone = microphone
        self.isLocked = isLocked
        self.send = send
        self.sendWords = sendWords
        self.encode = encode
        self.after = after
        self.now = now
    }

    // MARK: Recording

    /// - Parameter isHeld: false for whoever cannot hold: VoiceOver, Switch Control, a keyboard.
    public func start(isHeld: Bool = true) {
        guard phase == .idle, !isLocked() else { return }
        reset()
        let turn = turn
        phase = isHeld ? .held : .locked
        began = now()
        microphone.start(heard: { [weak self] level, words in
            guard let self, self.turn == turn, self.isRecording else { return }
            guard !self.isLocked() else { return self.cancel() }
            self.seconds = max(0, self.now() - self.began)
            self.levels = (self.levels + [min(max(level, 0), 1)]).suffix(Self.shownLevels)
            if !words.isEmpty { self.words = words }
            if self.seconds >= Self.longest { self.stopForPreview() }
        }, lost: { [weak self] why in
            guard let self, self.turn == turn, self.phase != .idle else { return }
            self.reset()
            self.hint = why
        })
    }

    /// Slid up: the finger may go.
    public func lock() { if phase == .held { phase = .locked } }

    /// The finger was taken away by something else. The microphone does not stay open with nobody holding it, and
    /// the note is there to be sent or thrown away.
    public func interrupt() { if phase == .held { stopForPreview() } }

    /// Let go, or Send pressed.
    public func finish() {
        if phase == .preview {
            guard let note, !isLocked() else { return cancel() }
            reset()
            return send(note)
        }
        end { [weak self] recording in
            guard let self else { return }
            self.reset(keepsTurn: true)
            self.send(recording)
        } late: { [weak self] in self?.sendWords($0) }
    }

    /// Stopped to be listened to. The words may still come.
    public func stopForPreview() {
        end { [weak self] recording in
            self?.note = recording
            self?.phase = .preview
        } late: { [weak self] transcript in
            guard let self else { return }
            if self.phase == .preview { self.note?.transcript = transcript } else { self.sendWords(transcript) }
        }
    }

    /// Slid away, Delete, Privacy Lock, or the page is gone. Nothing is left.
    public func cancel() {
        guard phase != .idle else { return }
        if isRecording { microphone.cancel() }
        reset()
    }

    // MARK: Pieces

    private func reset(keepsTurn: Bool = false) {
        if !keepsTurn { turn += 1 }
        isEnding = false
        phase = .idle
        seconds = 0
        levels = []
        words = ""
        note = nil
        hint = nil
    }

    private func end(_ body: @escaping (Note) -> Void, late: @escaping (YapMeshAttachment.Transcript) -> Void) {
        guard isRecording, !isEnding else { return }
        guard now() - began >= Self.shortest else {
            microphone.cancel()
            reset()
            hint = "Hold to record."
            return
        }
        isEnding = true
        let turn = turn
        var recorded: Note?, isGone = false, transcript: YapMeshAttachment.Transcript?, isDone = false
        func go() {
            guard !isGone, self.turn == turn, var note = recorded else { return }
            isGone = true
            guard !isLocked() else { return reset() }
            note.transcript = transcript
            body(note)
        }
        microphone.stop({ [weak self] samples in
            guard let self, self.turn == turn else { return }
            let samples = Array(samples.prefix(Int(Self.longest * YapMeshVoiceCodec.sampleRate)))
            guard !self.isLocked() else { return self.reset() }
            guard Double(samples.count) / YapMeshVoiceCodec.sampleRate >= Self.shortest / 2, let audio = self.encode(samples) else {
                self.reset()
                self.hint = "Nothing was recorded. Try again."
                return
            }
            recorded = Note(
                audio: audio, duration: Double(samples.count) / YapMeshVoiceCodec.sampleRate, waveform: YapMeshWaveform.make(samples),
                transcript: nil)
            if isDone { return go() }
            self.after(Self.patience) { go() }
        }, transcript: { [weak self] made in
            guard let self, self.turn == turn, !isDone else { return }
            isDone = true
            let words = made.flatMap { $0.text.isEmpty ? nil : $0 }
            if isGone {
                if let words, !self.isLocked() { late(words) }
            } else {
                transcript = words
                go()
            }
        })
    }
}
