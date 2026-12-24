#if DEBUG && targetEnvironment(simulator)
import AVFoundation
import UIKit
import YapCore

/// The Simulator has no camera. `-YapSampleMoments 1` fills the gallery once, through the same doors
/// the camera uses: nine drawn photos and two clips over three days, three of them in a meeting, with
/// something said around most of them, the last two photos as from the locked camera, and then
/// groups of three, four and six taken a minute apart. Debug builds on the Simulator only.
@MainActor
enum YapSampleMoments {
    static func addIfAsked(to app: YapAppModel) {
        guard UserDefaults.standard.bool(forKey: "YapSampleMoments") else { return }
        Task { await add(to: app) }
    }

    private static func add(to app: YapAppModel) async {
        let visual = YapVisualCaptureService.shared
        guard visual.moments.isEmpty else { return }
        app.seedSampleConversation()
        let now = Date(), hour: TimeInterval = 3_600, day: TimeInterval = 86_400
        let meeting = app.meetings.first { $0.startedAt > now.addingTimeInterval(-3 * day) }
        let inMeeting = meeting.map { $0.startedAt.addingTimeInterval(120) } ?? now.addingTimeInterval(-2 * hour)
        let photos: [(size: CGSize, kind: YapVisualMomentKind, at: Date, hue: CGFloat, text: String?, meeting: UUID?)] = [
            (CGSize(width: 1600, height: 1200), .ambientPhoto, now.addingTimeInterval(-2 * day - hour), 0.58, nil, nil),
            (CGSize(width: 1200, height: 1600), .ambientPhoto, now.addingTimeInterval(-2 * day), 0.08, nil, nil),
            (CGSize(width: 1500, height: 1500), .ambientPhoto, now.addingTimeInterval(-day - 2 * hour), 0.33, nil, nil),
            (CGSize(width: 1600, height: 533), .ambientPhoto, now.addingTimeInterval(-day - hour), 0.52, nil, nil),
            (CGSize(width: 740, height: 1600), .ambientPhoto, now.addingTimeInterval(-day), 0.75, "Boarding 14:20\nGate B12", nil),
            (CGSize(width: 1600, height: 1200), .whiteboard, inMeeting, 0, "Launch plan\nShip the keyboard first\nLens ring back on the deck\nFriday: freeze", meeting?.id),
            (CGSize(width: 1600, height: 900), .slide, inMeeting.addingTimeInterval(60), 0.62, "Q4 in one page", meeting?.id),
            (CGSize(width: 1200, height: 1600), .ambientPhoto, now.addingTimeInterval(-600), 0.95, nil, nil),
            (CGSize(width: 1600, height: 1200), .ambientPhoto, now.addingTimeInterval(-300), 0.12, nil, nil)
        ]
        var said: [YapTranscriptTurn] = []
        for (place, photo) in photos.enumerated() {
            let data = draw(size: photo.size, hue: photo.hue, text: photo.text).jpegData(compressionQuality: 0.95) ?? Data()
            _ = await visual.capture(
                photoData: data, kind: photo.kind, useAsDayCover: place == 1, capturedAt: photo.at, meetingId: photo.meeting,
                flattensPage: false, capturedWhileLocked: place >= 7
            )
            if place % 3 != 0 || photo.meeting != nil {
                said += lines(around: photo.at, meeting: photo.meeting)
            }
        }
        for (seconds, sound, at, size) in [
            (6.0, false, now.addingTimeInterval(-900), CGSize(width: 1280, height: 720)),
            (24.0, true, now.addingTimeInterval(-120), CGSize(width: 720, height: 1280))
        ] {
            guard let url = await clip(seconds: seconds, hasSound: sound, size: size) else { continue }
            said += lines(around: at.addingTimeInterval(3), meeting: nil, spacing: 5)
            _ = await visual.capture(
                clip: YapRecordedClip(url: url, startedAt: at, hasAudio: sound), kind: .ambientPhoto, permit: visual.lookPermit()
            )
        }
        for (count, first, caption) in [
            (3, now.addingTimeInterval(-45 * 60), "The new sign is up"), (4, now.addingTimeInterval(-day - 9 * hour), nil),
            (6, now.addingTimeInterval(-day - 6 * hour), nil)
        ] as [(Int, Date, String?)] {
            for place in 0..<count {
                let size = place % 2 == 0 ? CGSize(width: 1600, height: 1200) : CGSize(width: 1200, height: 1600)
                let data = draw(size: size, hue: CGFloat(count * 3 + place * 2) / 26, text: nil).jpegData(compressionQuality: 0.95) ?? Data()
                _ = await visual.capture(
                    photoData: data, kind: .ambientPhoto, useAsDayCover: false, capturedAt: first.addingTimeInterval(Double(place) * 60),
                    meetingId: nil, flattensPage: false
                )
                // Read one at a time: thirteen at once leave the Simulator nothing to run anything else on.
                for _ in 0..<200 where !visual.readingIDs.isEmpty {
                    guard await YapPolling.pause(0.05) else { return }
                }
            }
            if let caption, let newest = visual.moments.first(where: { abs($0.capturedAt.timeIntervalSince(first)) < 1 }) {
                visual.setCaption(newest.id, caption)
            }
        }
        // A long talk, for what is not laid out at once, with one line far down in it to search for.
        let long = ["We could walk the long way round.", "It is quieter by the water.", "I like that idea.", "What about the tickets?", "I have them already."]
        said += (0..<70).map { place in
            YapTranscriptTurn(
                speaker: ["Priya", "Priya", "Alex", "You", "You"][place % 5], text: place == 58 ? "The lighthouse closes at six." : long[place % 5],
                timestamp: now.addingTimeInterval(-day - 14 * hour + Double(place) * 25), source: .ambient,
                soundTags: place % 9 == 0 ? [.laughter] : [], moodTag: [.calm, .upbeat, .focused][place / 24 % 3]
            )
        }
        app.store.saveTurns((app.turns + said).sorted { $0.timestamp < $1.timestamp })
        app.turns = app.store.loadTurns()
    }

    private static func lines(around date: Date, meeting: UUID?, spacing: TimeInterval = 6) -> [YapTranscriptTurn] {
        [("Priya", "Can you put the lens ring back on the deck?"), ("Alex", "Yes. I want it ready before the freeze."),
         ("Priya", "Then we ship it Friday."), ("Alex", "Friday it is.")]
            .enumerated().map { place, line in
                YapTranscriptTurn(
                    speaker: line.0, text: line.1, timestamp: date.addingTimeInterval(Double(place - 1) * spacing + 1),
                    source: meeting == nil ? .ambient : .meeting, sessionId: meeting
                )
            }
    }

    // MARK: Pictures

    private static func draw(size: CGSize, hue: CGFloat, text: String?) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { paint(in: $0.cgContext, size: size, hue: hue, text: text, part: 0) }
    }

    /// Hills under a sun, or a board with writing on it. The corners are marked: what is cut off shows.
    private static func paint(in context: CGContext, size: CGSize, hue: CGFloat, text: String?, part: CGFloat) {
        let bounds = CGRect(origin: .zero, size: size), unit = min(size.width, size.height)
        if let text {
            UIColor(white: 0.96, alpha: 1).setFill()
            context.fill(bounds)
            let style = NSMutableParagraphStyle()
            style.lineSpacing = unit * 0.02
            (text as NSString).draw(
                in: bounds.insetBy(dx: unit * 0.1, dy: unit * 0.12),
                withAttributes: [
                    .font: UIFont.systemFont(ofSize: unit * 0.075, weight: .semibold),
                    .foregroundColor: UIColor(hue: hue, saturation: hue == 0 ? 0 : 0.7, brightness: hue == 0 ? 0.12 : 0.45, alpha: 1),
                    .paragraphStyle: style
                ]
            )
        } else {
            let colors = [
                UIColor(hue: hue, saturation: 0.35, brightness: 0.98, alpha: 1).cgColor,
                UIColor(hue: hue, saturation: 0.75, brightness: 0.55, alpha: 1).cgColor
            ]
            if let sky = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: [0, 1]) {
                context.drawLinearGradient(sky, start: .zero, end: CGPoint(x: 0, y: size.height), options: [])
            }
            UIColor(white: 1, alpha: 0.9).setFill()
            context.fillEllipse(in: CGRect(x: size.width * (0.15 + 0.6 * part), y: size.height * 0.18, width: unit * 0.18, height: unit * 0.18))
            for hill in 0..<3 {
                UIColor(hue: hue, saturation: 0.8, brightness: 0.42 - CGFloat(hill) * 0.11, alpha: 1).setFill()
                let path = UIBezierPath()
                path.move(to: CGPoint(x: 0, y: size.height))
                for step in 0...40 {
                    let x = CGFloat(step) / 40
                    path.addLine(to: CGPoint(
                        x: x * size.width,
                        y: size.height * (0.58 + CGFloat(hill) * 0.13 + 0.07 * sin(x * 7 + CGFloat(hill) * 2))
                    ))
                }
                path.addLine(to: CGPoint(x: size.width, y: size.height))
                path.close()
                path.fill()
            }
        }
        UIColor.systemRed.setFill()
        for corner in [CGPoint.zero, CGPoint(x: size.width, y: 0), CGPoint(x: 0, y: size.height), CGPoint(x: size.width, y: size.height)] {
            context.fillEllipse(in: CGRect(x: corner.x - unit * 0.02, y: corner.y - unit * 0.02, width: unit * 0.04, height: unit * 0.04))
        }
    }

    // MARK: Clips

    private static func clip(seconds: Double, hasSound: Bool, size: CGSize) async -> URL? {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("yap-sample-\(UUID().uuidString).mov")
        guard let writer = try? AVAssetWriter(outputURL: url, fileType: .mov) else { return nil }
        let picture = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: size.width, AVVideoHeightKey: size.height
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: picture, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: size.width, kCVPixelBufferHeightKey as String: size.height
        ])
        writer.add(picture)
        let sound = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 64_000
        ])
        if hasSound { writer.add(sound) }
        guard writer.startWriting() else { return nil }
        writer.startSession(atSourceTime: .zero)
        let rate = 15, frames = Int(seconds) * rate, samples = 4_410
        for frame in 0..<frames {
            while !picture.isReadyForMoreMediaData || (hasSound && !sound.isReadyForMoreMediaData) {
                guard await YapPolling.pause(0.01) else { return nil }
            }
            guard let pool = adaptor.pixelBufferPool, let buffer = buffer(from: pool, size: size, part: CGFloat(frame) / CGFloat(frames), frame: frame) else { return nil }
            adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(frame), timescale: Int32(rate)))
            // A tenth of a second of it at a time, one and a half to the frame.
            guard hasSound else { continue }
            for piece in (frame * 10 / rate)..<max(frame * 10 / rate, (frame + 1) * 10 / rate) {
                if let tone = tone(from: piece * samples, count: samples) { sound.append(tone) }
            }
        }
        picture.markAsFinished()
        if hasSound { sound.markAsFinished() }
        await writer.finishWriting()
        return writer.status == .completed ? url : nil
    }

    private static func buffer(from pool: CVPixelBufferPool, size: CGSize, part: CGFloat, frame: Int) -> CVPixelBuffer? {
        var made: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made)
        guard let made else { return nil }
        CVPixelBufferLockBaseAddress(made, [])
        defer { CVPixelBufferUnlockBaseAddress(made, []) }
        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(made), width: Int(size.width), height: Int(size.height), bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(made), space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }
        context.translateBy(x: 0, y: size.height)
        context.scaleBy(x: 1, y: -1)
        UIGraphicsPushContext(context)
        defer { UIGraphicsPopContext() }
        paint(in: context, size: size, hue: 0.55 + 0.3 * part, text: nil, part: part)
        ("\(frame / 15)" as NSString).draw(
            at: CGPoint(x: size.width * 0.44, y: size.height * 0.42),
            withAttributes: [.font: UIFont.monospacedDigitSystemFont(ofSize: 90, weight: .bold), .foregroundColor: UIColor.white]
        )
        return made
    }

    private static func tone(from start: Int, count: Int) -> CMSampleBuffer? {
        guard let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 44_100, channels: 1, interleaved: true) else { return nil }
        var block: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: nil, blockLength: count * 2, blockAllocator: nil, customBlockSource: nil, offsetToData: 0,
            dataLength: count * 2, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block
        )
        guard let block else { return nil }
        let wave = (0..<count).map { Int16(6_000 * sin(Double(start + $0) * 2 * .pi * 440 / 44_100)) }
        wave.withUnsafeBytes { bytes in
            _ = CMBlockBufferReplaceDataBytes(with: bytes.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: count * 2)
        }
        var sample: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: nil, dataBuffer: block, formatDescription: format.formatDescription, sampleCount: count,
            presentationTimeStamp: CMTime(value: Int64(start), timescale: 44_100), packetDescriptions: nil, sampleBufferOut: &sample
        )
        return sample
    }
}
#endif
