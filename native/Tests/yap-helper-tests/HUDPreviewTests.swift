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
            ("copy-prompt", .copyPrompt(text: "Let's ship v0.1.15 with all the narration and HUD fixes today.")),
            ("copied", .message(symbol: "doc.on.clipboard.fill", title: "Copied", detail: "⌘V to paste")),
            ("no-speech", .message(symbol: "waveform.slash", title: "Didn’t catch that")),
        ]
        for scheme in [ColorScheme.light, .dark] {
            for (name, content) in states {
                let model = HUDModel()
                model.content = content
                model.levelProvider = { 0.45 }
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
