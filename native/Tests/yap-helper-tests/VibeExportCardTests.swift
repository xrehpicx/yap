import AppKit
import Foundation
import XCTest

@testable import yap_helper

final class VibeExportCardTests: XCTestCase {
    private let iso = ISO8601DateFormatter()
    private var now: Date { iso.date(from: "2026-12-09T08:00:00Z")! }

    private func dictation(_ mood: String, _ n: Int) -> HistoryEntry {
        HistoryEntry(at: iso.string(from: now), text: "Take \(n)", raw: nil, audioSeconds: 2, transcribeMs: 45,
                     delivery: "pasted", model: "fluid-speech-pro", emotion: mood, emotionScore: 0.9)
    }

    private func segment(_ id: String, _ label: String, _ mood: String, _ t: Double, channel: MeetingChannel) -> MeetingSegment {
        MeetingSegment(speakerId: id, speakerLabel: label, start: t, end: t + 3, text: "line", channel: channel,
                       emotion: mood, emotionScore: 0.9)
    }

    private func circleReport() -> VibeAnalytics.Report {
        let history = (0..<6).map { dictation($0 == 0 ? "happy" : "neutral", $0) }
        let meeting = MeetingTranscriptDocument(
            id: "m1", title: "Sync", createdAt: iso.string(from: now), status: .completed,
            captureMode: .dualChannel, languageMode: .auto,
            speakers: [
                MeetingSpeaker(id: "YOU", displayName: "You", isYou: true),
                MeetingSpeaker(id: "S0", displayName: "hitesh", isYou: false),
                MeetingSpeaker(id: "S1", displayName: "MKBHD", isYou: false),
                MeetingSpeaker(id: "S2", displayName: "pooja", isYou: false),
            ],
            segments: [
                segment("YOU", "You", "neutral", 0, channel: .mic),
                segment("YOU", "You", "neutral", 4, channel: .mic),
                segment("S0", "hitesh", "angry", 8, channel: .system),
                segment("S0", "hitesh", "neutral", 12, channel: .system),
                segment("S1", "MKBHD", "happy", 16, channel: .system),
                segment("S1", "MKBHD", "neutral", 20, channel: .system),
                segment("S2", "pooja", "neutral", 24, channel: .system),
                segment("S2", "pooja", "neutral", 28, channel: .system),
            ]
        )
        return VibeAnalytics.buildReport(history: history, meetings: [meeting], now: now)
    }

    // MARK: Content

    func testDisplayNameCapitalizesOnlyAllLowercaseNames() {
        XCTAssertEqual(VibeExportSnapshot.displayName("hitesh"), "Hitesh")
        XCTAssertEqual(VibeExportSnapshot.displayName("bishal"), "Bishal")
        XCTAssertEqual(VibeExportSnapshot.displayName("mary jane"), "Mary Jane")
        XCTAssertEqual(VibeExportSnapshot.displayName("Mayank"), "Mayank")
        XCTAssertEqual(VibeExportSnapshot.displayName("MKBHD"), "MKBHD")
        XCTAssertEqual(VibeExportSnapshot.displayName("deVos"), "deVos")
    }

    func testCircleRowsIncludeYouCapitalizeNamesAndUseCallsOrTurns() {
        let rows = VibeExportSnapshot.circleRows(for: circleReport())
        XCTAssertEqual(rows.count, 4)
        XCTAssertEqual(rows.filter(\.isYou).count, 1)
        XCTAssertEqual(Set(rows.map(\.name)), ["You", "Hitesh", "MKBHD", "Pooja"])
        let you = rows.first { $0.isYou }!
        XCTAssertTrue(you.detail.hasSuffix("· 2 turns"), you.detail)
        XCTAssertEqual(rows.first { $0.name == "Pooja" }?.detail, "100% · 1 call")
    }

    func testCircleRowsCapAtFiveAndAlwaysKeepYou() {
        var speakers = [MeetingSpeaker(id: "YOU", displayName: "You", isYou: true)]
        var segments = [segment("YOU", "You", "angry", 0, channel: .mic)] // You ranks last
        for i in 0..<7 {
            speakers.append(MeetingSpeaker(id: "S\(i)", displayName: "person\(i)", isYou: false))
            segments.append(segment("S\(i)", "person\(i)", "neutral", Double(i * 10 + 4), channel: .system))
            segments.append(segment("S\(i)", "person\(i)", "neutral", Double(i * 10 + 8), channel: .system))
        }
        let meeting = MeetingTranscriptDocument(
            id: "big", title: "All hands", createdAt: iso.string(from: now), status: .completed,
            captureMode: .dualChannel, languageMode: .auto, speakers: speakers, segments: segments
        )
        let report = VibeAnalytics.buildReport(history: [], meetings: [meeting], now: now)
        let rows = VibeExportSnapshot.circleRows(for: report)
        XCTAssertEqual(rows.count, 5)
        XCTAssertEqual(rows.last?.isYou, true)
    }

    func testSoloReportFallsBackToBreakdownRows() {
        let report = VibeAnalytics.buildReport(history: (0..<4).map { dictation("neutral", $0) }, meetings: [], now: now)
        let rows = VibeExportSnapshot.circleRows(for: report)
        XCTAssertEqual(rows.map(\.name), ["Dictations", "Calm", "Upbeat"])
        XCTAssertNil(VibeExportSnapshot.circleDelta(for: report))
        XCTAssertEqual(VibeExportSnapshot.descriptionLine(for: report), report.archetype.tagline)
        XCTAssertEqual(VibeExportSnapshot.footerLine(for: report), "4 moments · 4 dictations")
    }

    func testDescriptionAppendsCircleDeltaWithoutDoublePeriods() {
        let report = circleReport()
        let line = VibeExportSnapshot.descriptionLine(for: report)
        XCTAssertNotNil(VibeExportSnapshot.circleDelta(for: report))
        XCTAssertTrue(line.contains(" pts calmer than your circle average.") || line.contains(" pts livelier than your circle average."), line)
        XCTAssertFalse(line.contains(".."), line)
        XCTAssertFalse(line.contains(". —"), line)
        XCTAssertEqual(VibeExportSnapshot.footerLine(for: report), "8 moments · 1 meeting · 6 dictations")
        XCTAssertEqual(VibeExportSnapshot.issueLabel(for: now), "Dec 2026")
    }

    // MARK: Rendering

    @MainActor
    func testRendersEditorialPrintCardWithPaperAndMattePixels() throws {
        _ = NSApplication.shared
        let report = circleReport()
        let rep = try XCTUnwrap(VibeExportSnapshot.renderBitmap(report: report, date: now))

        XCTAssertEqual(rep.pixelsWide, 1520)
        XCTAssertGreaterThan(rep.pixelsHigh, 600)
        XCTAssertLessThan(rep.pixelsHigh, 1000)
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        XCTAssertGreaterThan(png.count, 10_000)

        func rgb(_ x: Int, _ y: Int) -> (Double, Double, Double) {
            let c = rep.colorAt(x: x, y: y)!.usingColorSpace(.sRGB)!
            return (Double(c.redComponent), Double(c.greenComponent), Double(c.blueComponent))
        }
        func close(_ a: (Double, Double, Double), _ b: (Double, Double, Double), tol: Double = 0.06) -> Bool {
            abs(a.0 - b.0) < tol && abs(a.1 - b.1) < tol && abs(a.2 - b.2) < tol
        }

        // Dark studio matte in the outer 16pt frame (corners).
        let matte = (0.090, 0.086, 0.082)
        XCTAssertTrue(close(rgb(8, 8), matte), "top-left matte \(rgb(8, 8))")
        XCTAssertTrue(close(rgb(rep.pixelsWide - 8, 8), matte), "top-right matte \(rgb(rep.pixelsWide - 8, 8))")

        // Warm ivory paper just inside the sheet's padding (before the masthead text starts).
        let paper = (0.957, 0.945, 0.918)
        XCTAssertTrue(close(rgb(60, 60), paper), "paper \(rgb(60, 60))")
        XCTAssertTrue(close(rgb(rep.pixelsWide - 60, 60), paper), "paper right \(rgb(rep.pixelsWide - 60, 60))")

        // Non-blank: plenty of luminance variance and some dark ink on the paper.
        var lums: [Double] = []
        var vermilionHits = 0
        for y in stride(from: 0, to: rep.pixelsHigh, by: 4) {
            for x in stride(from: 0, to: rep.pixelsWide, by: 4) {
                let (r, g, b) = rgb(x, y)
                lums.append(0.2126 * r + 0.7152 * g + 0.0722 * b)
                if r > 0.8 && g < 0.45 && b < 0.3 { vermilionHits += 1 }
            }
        }
        let mean = lums.reduce(0, +) / Double(lums.count)
        let variance = lums.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Double(lums.count)
        XCTAssertGreaterThan(variance, 0.05, "rendered card looks blank")
        XCTAssertGreaterThan(vermilionHits, 10, "expected vermilion accents (dot, %, You)")

        if ProcessInfo.processInfo.environment["YAP_WRITE_PREVIEW"] == "1" {
            try png.write(to: URL(fileURLWithPath: "/tmp/yap-vibe-export-preview.png"))
            let solo = VibeAnalytics.buildReport(history: (0..<9).map { dictation($0 % 4 == 0 ? "happy" : "neutral", $0) }, meetings: [], now: now)
            if let soloRep = VibeExportSnapshot.renderBitmap(report: solo, date: now),
               let soloPNG = soloRep.representation(using: .png, properties: [:]) {
                try soloPNG.write(to: URL(fileURLWithPath: "/tmp/yap-vibe-export-preview-solo.png"))
            }
        }
    }
}
