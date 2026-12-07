import SwiftUI
import XCTest

@testable import yap_helper

/// Renders every HUD state in light and dark appearance. Doubles as a way to eyeball the pill:
/// the PNGs land in $TMPDIR/yap-hud-previews.
final class HUDPreviewTests: XCTestCase {
    @MainActor
    func testEveryStateRenders() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("yap-hud-previews")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let states: [(String, HUD.Content)] = [
            ("recording", .listening(handsFree: false)),
            ("hands-free", .listening(handsFree: true)),
            ("hands-free-meeting", .listening(handsFree: true, canSwitchToMeeting: true)),
            ("transcribing", .transcribing),
            ("speaking", .speaking(paused: false, rate: 1.0)),
            ("speaking-paused-fast", .speaking(paused: true, rate: 1.5)),
            ("speaking-replay", .speaking(paused: false, rate: 1.0, finished: true)),
            ("copy-prompt", .copyPrompt(text: "Let's ship v0.1.15 with all the narration and HUD fixes today.")),
            ("copied", .message(symbol: "doc.on.clipboard.fill", title: "Copied", detail: "⌘V to paste")),
            ("no-speech", .message(symbol: "waveform.slash", title: "Didn’t catch that")),
        ]
        for scheme in [ColorScheme.light, .dark] {
            for (name, content) in states {
                let model = HUDModel()
                model.content = content
                model.levelProvider = { 0.45 }
                model.waveformProvider = { [0.12, 0.28, 0.58, 0.42, 0.18, 0.72, 0.88, 0.54, 0.30] }
                let view = HUDView(model: model)
                    .environment(\.colorScheme, scheme)
                    .frame(width: 360, height: 76)
                    .background(scheme == .dark ? Color(white: 0.16) : Color(white: 0.95))
                let renderer = ImageRenderer(content: view)
                renderer.scale = 2
                let image = try XCTUnwrap(renderer.cgImage, name)
                XCTAssertEqual(image.width, 720, name)
                let png = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
                try png.write(to: directory.appendingPathComponent("\(name)-\(scheme == .dark ? "dark" : "light").png"))
            }
        }
        for scheme in [ColorScheme.light, .dark] {
            let suffix = scheme == .dark ? "dark" : "light"
            let bg = scheme == .dark ? Color(white: 0.16) : Color(white: 0.95)

            // 1. Active recording compact chip (no mic icon, Pause + Notes + Minimize + Stop)
            let meetingModel = MeetingHUDModel()
            meetingModel.visible = true
            meetingModel.elapsed = "02:18"
            meetingModel.dualChannel = true
            meetingModel.levelProvider = { 0.55 }
            let meetingView = MeetingHUDView(model: meetingModel)
                .environment(\.colorScheme, scheme)
                .frame(width: 318, height: 48)
                .background(bg)
            let meetingRenderer = ImageRenderer(content: meetingView)
            meetingRenderer.scale = 2
            let meetingImg = try XCTUnwrap(meetingRenderer.cgImage, "meeting-chip")
            XCTAssertEqual(meetingImg.width, 636)
            let meetingPng = try XCTUnwrap(NSBitmapImageRep(cgImage: meetingImg).representation(using: .png, properties: [:]))
            try meetingPng.write(to: directory.appendingPathComponent("meeting-chip-\(suffix).png"))

            // 2. Paused recording compact chip (with non-empty notes dot indicator)
            let pausedModel = MeetingHUDModel()
            pausedModel.visible = true
            pausedModel.elapsed = "02:18"
            pausedModel.isPaused = true
            pausedModel.notes = "- Follow up with design team"
            let pausedView = MeetingHUDView(model: pausedModel)
                .environment(\.colorScheme, scheme)
                .frame(width: 318, height: 48)
                .background(bg)
            let pausedRenderer = ImageRenderer(content: pausedView)
            pausedRenderer.scale = 2
            let pausedImg = try XCTUnwrap(pausedRenderer.cgImage, "meeting-chip-paused")
            XCTAssertEqual(pausedImg.width, 636)
            let pausedPng = try XCTUnwrap(NSBitmapImageRep(cgImage: pausedImg).representation(using: .png, properties: [:]))
            try pausedPng.write(to: directory.appendingPathComponent("meeting-chip-paused-\(suffix).png"))

            // 2b. Bookmark confirmation badge and the timestamped Quick-Note composer.
            let markedModel = MeetingHUDModel()
            markedModel.visible = true
            markedModel.elapsed = "14:22"
            markedModel.levelProvider = { 0.4 }
            markedModel.markBadge = .init(text: "Marked", clock: "14:22", token: UUID())
            let markedView = MeetingHUDView(model: markedModel)
                .environment(\.colorScheme, scheme)
                .frame(width: 318, height: 48)
                .background(bg)
            let markedRenderer = ImageRenderer(content: markedView)
            markedRenderer.scale = 2
            let markedImg = try XCTUnwrap(markedRenderer.cgImage, "meeting-chip-marked")
            XCTAssertEqual(markedImg.width, 636)
            try XCTUnwrap(NSBitmapImageRep(cgImage: markedImg).representation(using: .png, properties: [:]))
                .write(to: directory.appendingPathComponent("meeting-chip-marked-\(suffix).png"))

            let composerModel = MeetingHUDModel()
            composerModel.visible = true
            composerModel.elapsed = "14:25"
            composerModel.levelProvider = { 0.4 }
            composerModel.composer = .init(momentId: "m", clock: "14:22", hint: "hold fn to dictate")
            composerModel.composerText = "Check billing impact before Monday"
            let composerSize = MeetingHUD.composerPanelSize
            let composerHost = NSHostingView(
                rootView: MeetingHUDView(model: composerModel)
                    .environment(\.colorScheme, scheme)
                    .frame(width: composerSize.width, height: composerSize.height)
                    .background(bg))
            composerHost.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
            composerHost.frame = NSRect(origin: .zero, size: composerSize)
            composerHost.layoutSubtreeIfNeeded()
            let composerRep = try XCTUnwrap(composerHost.bitmapImageRepForCachingDisplay(in: composerHost.bounds))
            composerHost.cacheDisplay(in: composerHost.bounds, to: composerRep)
            try XCTUnwrap(composerRep.representation(using: .png, properties: [:]))
                .write(to: directory.appendingPathComponent("meeting-chip-composer-\(suffix).png"))

            // 3. Expanded quick-notes overlay inside MeetingHUD (rendered via NSHostingView so TextEditor snapshots cleanly)
            let expandedModel = MeetingHUDModel()
            expandedModel.visible = true
            expandedModel.elapsed = "02:18"
            expandedModel.notesExpanded = true
            expandedModel.notes = "- Ship pause/mute button in HUD + live canvas\n- Quick notes drawer stays synced to notes.md"
            expandedModel.levelProvider = { 0.45 }
            let expandedView = MeetingHUDView(model: expandedModel)
                .environment(\.colorScheme, scheme)
                .frame(width: 324, height: 274)
                .background(bg)
            let host = NSHostingView(rootView: expandedView)
            host.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
            host.frame = NSRect(x: 0, y: 0, width: 324, height: 274)
            host.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds), "meeting-chip-notes")
            host.cacheDisplay(in: host.bounds, to: rep)
            let expandedPng = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            try expandedPng.write(to: directory.appendingPathComponent("meeting-chip-notes-\(suffix).png"))
        }
        print("HUD previews: \(directory.path)")
    }
}

final class ClickSoundTests: XCTestCase {
    func testClicksAreShortAndPlayable() throws {
        for sound in [Click.press, Click.release] {
            let sound = try XCTUnwrap(sound)
            XCTAssertEqual(sound.duration, Click.duration, accuracy: 0.002)
        }
    }

    func testReleaseIsSofterThanPress() {
        let press = Click.samples(tone: 2_600, body: 190, level: 0.55)
        let release = Click.samples(tone: 1_900, body: 150, level: 0.35)
        XCTAssertEqual(press.map(abs).max() ?? 0, 0.55, accuracy: 0.01)
        XCTAssertLessThan(release.map(abs).max() ?? 0, press.map(abs).max() ?? 0)
        XCTAssertEqual(press.last ?? 1, 0, accuracy: 0.001, "fades out, so it ends without a pop")
    }

    func testLatchIsOneClick() throws {
        let latch = try XCTUnwrap(Click.latch)
        XCTAssertEqual(latch.duration, Click.duration, accuracy: 0.002)
    }
}

final class AudioWaveformBufferTests: XCTestCase {
    func testSilenceAndNoiseFloorStayAtZero() {
        var buffer = AudioWaveformBuffer()
        let silence = [Float](repeating: 0.002, count: 4800)
        silence.withUnsafeBufferPointer { ptr in
            buffer.ingest(samples: ptr, sampleRate: 48_000, noiseFloor: 0.003)
        }
        let bars = buffer.snapshot()
        XCTAssertEqual(bars.count, AudioWaveformBuffer.barCount)
        XCTAssertTrue(bars.allSatisfy { $0 == 0 }, "ambient room noise below floor should render flat dots")
    }

    func testLoudBurstAppearsAtNewestBarAndScrollsLeft() {
        var buffer = AudioWaveformBuffer()
        let rate = 16_000.0
        let sliceCount = Int((rate * AudioWaveformBuffer.windowSeconds).rounded())
        let loud = [Float](repeating: 0.18, count: sliceCount)
        let quiet = [Float](repeating: 0, count: sliceCount)

        loud.withUnsafeBufferPointer { buffer.ingest(samples: $0, sampleRate: rate, noiseFloor: 0.003) }
        let afterBurst = buffer.snapshot()
        XCTAssertGreaterThan(afterBurst[AudioWaveformBuffer.barCount - 1], 0.7)
        XCTAssertEqual(afterBurst[AudioWaveformBuffer.barCount - 2], 0, accuracy: 0.001)

        // Two silent slices push the loud slice two bars to the left.
        quiet.withUnsafeBufferPointer { buffer.ingest(samples: $0, sampleRate: rate, noiseFloor: 0.003) }
        quiet.withUnsafeBufferPointer { buffer.ingest(samples: $0, sampleRate: rate, noiseFloor: 0.003) }
        let shifted = buffer.snapshot()
        XCTAssertGreaterThan(shifted[AudioWaveformBuffer.barCount - 3], 0.7)
        XCTAssertEqual(shifted[AudioWaveformBuffer.barCount - 1], 0, accuracy: 0.001)
    }

    func testDynamicRangeSeparatesWhisperSpeechAndLoudEmphasis() {
        let floor: Float = 0.003
        let whisper = AudioWaveformBuffer.normalizedLevel(rms: 0.012, noiseFloor: floor)
        let normal = AudioWaveformBuffer.normalizedLevel(rms: 0.06, noiseFloor: floor)
        let loud = AudioWaveformBuffer.normalizedLevel(rms: 0.25, noiseFloor: floor)
        XCTAssertGreaterThan(whisper, 0.15)
        XCTAssertLessThan(whisper, normal)
        XCTAssertLessThan(normal, 0.9, "normal speech should not flat-top at 1.0")
        XCTAssertGreaterThan(loud, normal)
    }
}
