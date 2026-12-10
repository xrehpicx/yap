import CoreGraphics
import CoreText
import Foundation
import XCTest

@testable import yap_helper

final class LiveTypingTests: XCTestCase {

    // MARK: - 1. Stable-Prefix Consensus Tests

    func testConsensusRequiresTwoPassesAndKeepsTwoWordLag() {
        var consensus = StablePrefixConsensus(stabilityLag: 2)

        // Pass 1: never emits on first sighting.
        XCTAssertEqual(consensus.ingest(hypothesis: "Make sure the download link"), [])
        XCTAssertEqual(consensus.emittedWords, [])

        // Pass 2 (same 5 words): 5 words agree, minus 2-word stability lag -> emits first 3 words
        // while holding back trailing "download link".
        XCTAssertEqual(
            consensus.ingest(hypothesis: "Make sure the download link"),
            ["Make", "sure", "the"]
        )
        XCTAssertEqual(consensus.emittedWords, ["Make", "sure", "the"])

        // Pass 3 (7 words): "download link" are now 2 words behind the tail ("in README.md") and confirmed.
        XCTAssertEqual(
            consensus.ingest(hypothesis: "Make sure the download link in README.md"),
            ["download", "link"]
        )

        // Pass 4 (9 words): continues streaming strictly append-only with zero duplicates.
        XCTAssertEqual(
            consensus.ingest(hypothesis: "Make sure the download link in README.md always points"),
            ["in", "README.md"]
        )
        XCTAssertEqual(
            consensus.emittedWords,
            ["Make", "sure", "the", "download", "link", "in", "README.md"]
        )
    }

    func testConsensusHoldsBackHomophoneRevisionUntilConfirmed() {
        var consensus = StablePrefixConsensus(stabilityLag: 2)

        // Pass 1: ASR tentatively hears "write to"
        XCTAssertEqual(consensus.ingest(hypothesis: "Please write to the"), [])

        // Pass 2: ASR revises "to" -> "two" as more context arrives ("two files")
        // Common prefix with pass 1 is only ["Please", "write"] (2 words), lag keeps 2 words at tail.
        let p2 = consensus.ingest(hypothesis: "Please write two files")
        XCTAssertEqual(p2, ["Please", "write"])
        XCTAssertFalse(consensus.emittedWords.contains("to"), "Unconfirmed homophone 'to' must never emit")

        // Pass 3: "two" is now confirmed across 2 consecutive passes and beyond the 2-word lag!
        let p3 = consensus.ingest(hypothesis: "Please write two files into the repo")
        XCTAssertEqual(p3, ["two", "files"])
        XCTAssertEqual(consensus.emittedWords, ["Please", "write", "two", "files"])
    }

    func testConsensusZeroDuplicateEmissionAcrossPunctuationAndEarlyRevision() {
        var consensus = StablePrefixConsensus(stabilityLag: 2)

        XCTAssertEqual(consensus.ingest(hypothesis: "we should ship the release today"), [])
        // Pass 2 (7 words): 6 common with pass 1, minus 2-word lag -> emits first 5 words.
        XCTAssertEqual(
            consensus.ingest(hypothesis: "We should ship the release today soon"),
            ["We", "should", "ship", "the", "release"]
        )

        // Pass 3 (8 words): ASR adds a comma on already-emitted "release" and revises word 0 "We" -> "I"
        // while trailing anchor ["the", "release"] stays intact and "today" stabilizes behind "soon please".
        XCTAssertEqual(
            consensus.ingest(hypothesis: "I should ship the release, today soon please"),
            ["today"]
        )
        // Must NEVER re-emit "I", "should", "ship", "the", or "release,"!
        XCTAssertEqual(consensus.emittedWords, ["We", "should", "ship", "the", "release", "today"])

        // Pass 4: Wild unanchored rewrite must hold back rather than duplicate.
        XCTAssertEqual(
            consensus.ingest(hypothesis: "Completely unrelated rewritten sentence here now"),
            []
        )
        XCTAssertEqual(consensus.emittedWords, ["We", "should", "ship", "the", "release", "today"])

        consensus.reset()
        XCTAssertEqual(consensus.emittedWords, [])
    }

    func testConsensusPauseFlushEmitsTrailingWordsAfterSilence() {
        var consensus = StablePrefixConsensus(stabilityLag: 2, pauseFlushSilenceSeconds: 0.45)

        // Actively speaking: keeps 2-word stability lag and holds back "as well".
        XCTAssertEqual(consensus.ingest(hypothesis: "I think we should add that as well", trailingSilenceSeconds: 0.0), [])
        XCTAssertEqual(
            consensus.ingest(hypothesis: "I think we should add that as well", trailingSilenceSeconds: 0.20),
            ["I", "think", "we", "should", "add", "that"]
        )
        XCTAssertFalse(consensus.didPauseFlush)

        // Pause hits >= 0.45 s with 2 consecutive passes agreeing on trailing words -> flushes "as well" immediately!
        XCTAssertEqual(
            consensus.ingest(hypothesis: "I think we should add that as well", trailingSilenceSeconds: 0.45),
            ["as", "well"]
        )
        XCTAssertTrue(consensus.didPauseFlush)
        XCTAssertEqual(consensus.emittedWords, ["I", "think", "we", "should", "add", "that", "as", "well"])

        // Continued silence produces zero duplicate emissions.
        XCTAssertEqual(
            consensus.ingest(hypothesis: "I think we should add that as well", trailingSilenceSeconds: 0.90),
            []
        )
    }

    func testConsensusPauseFlushWaitsForTwoIdenticalTrailingPasses() {
        var consensus = StablePrefixConsensus(stabilityLag: 2, pauseFlushSilenceSeconds: 0.45)

        XCTAssertEqual(consensus.ingest(hypothesis: "I think we should add that as wheel", trailingSilenceSeconds: 0.0), [])
        XCTAssertEqual(
            consensus.ingest(hypothesis: "I think we should add that as wheel", trailingSilenceSeconds: 0.20),
            ["I", "think", "we", "should", "add", "that"]
        )

        // ASR revises "wheel" -> "well" on the first paused pass: must wait 1 pass for confirmation!
        XCTAssertEqual(
            consensus.ingest(hypothesis: "I think we should add that as well", trailingSilenceSeconds: 0.50),
            []
        )
        XCTAssertFalse(consensus.emittedWords.contains("wheel"))

        // Second consecutive identical pass while paused -> flushes "as well" cleanly!
        XCTAssertEqual(
            consensus.ingest(hypothesis: "I think we should add that as well", trailingSilenceSeconds: 0.70),
            ["as", "well"]
        )
        XCTAssertEqual(consensus.emittedWords, ["I", "think", "we", "should", "add", "that", "as", "well"])
    }

    func testConsensusResumeSecondSentenceAfterPauseFlushKeepsSpacingAndZeroDuplicates() {
        var consensus = StablePrefixConsensus(stabilityLag: 2, pauseFlushSilenceSeconds: 0.45)
        var typedStream = ""
        func appendTyped(_ words: [String]) {
            for w in words {
                typedStream += w + " "
            }
        }

        // Sentence 1 + pause-flush
        appendTyped(consensus.ingest(hypothesis: "I think we should add that as well", trailingSilenceSeconds: 0.0))
        appendTyped(consensus.ingest(hypothesis: "I think we should add that as well", trailingSilenceSeconds: 0.15))
        appendTyped(consensus.ingest(hypothesis: "I think we should add that as well", trailingSilenceSeconds: 0.50))
        XCTAssertEqual(typedStream, "I think we should add that as well ")
        XCTAssertTrue(consensus.didPauseFlush)

        // User resumes speaking Sentence 2 (silence resets to 0.0 -> back to 2-word stability lag!)
        let resumePass1 = consensus.ingest(
            hypothesis: "I think we should add that as well. Let's ship",
            trailingSilenceSeconds: 0.0
        )
        XCTAssertEqual(resumePass1, [], "Must restore stability lag when resuming next sentence")
        XCTAssertFalse(consensus.didPauseFlush)

        let resumePass2 = consensus.ingest(
            hypothesis: "I think we should add that as well. Let's ship it tomorrow",
            trailingSilenceSeconds: 0.0
        )
        XCTAssertEqual(resumePass2, ["Let's", "ship"])
        appendTyped(resumePass2)

        // Pause at end of Sentence 2 flushes trailing "it tomorrow"
        let resumePass3 = consensus.ingest(
            hypothesis: "I think we should add that as well. Let's ship it tomorrow",
            trailingSilenceSeconds: 0.48
        )
        XCTAssertEqual(resumePass3, ["it", "tomorrow"])
        appendTyped(resumePass3)

        XCTAssertEqual(typedStream, "I think we should add that as well Let's ship it tomorrow ")
        XCTAssertEqual(
            consensus.emittedWords,
            ["I", "think", "we", "should", "add", "that", "as", "well", "Let's", "ship", "it", "tomorrow"]
        )

        // Key-up reconciliation patches cleanly with zero duplicated words.
        let finalText = "I think we should add that as well. Let's ship it tomorrow."
        let patch = KeyUpSuffixDiff.compute(alreadyTyped: typedStream, finalText: finalText)
        let reconciled = String(typedStream.dropLast(patch.backspaceCount)) + patch.textToInsert
        XCTAssertEqual(reconciled, finalText)
    }

    func testConsensusShortTwoWordUtterancePauseFlushesAndDefaultOneWordLag() {
        // Short 2-word utterance flushes on pause even with stabilityLag=2.
        var shortConsensus = StablePrefixConsensus(stabilityLag: 2, pauseFlushSilenceSeconds: 0.45)
        XCTAssertEqual(shortConsensus.ingest(hypothesis: "as well", trailingSilenceSeconds: 0.0), [])
        XCTAssertEqual(shortConsensus.ingest(hypothesis: "as well", trailingSilenceSeconds: 0.20), [])
        XCTAssertEqual(shortConsensus.ingest(hypothesis: "as well", trailingSilenceSeconds: 0.50), ["as", "well"])

        // Default consensus uses active-speech stabilityLag=1 for low-latency voice tracking.
        var defaultConsensus = StablePrefixConsensus()
        XCTAssertEqual(defaultConsensus.stabilityLag, 1)
        XCTAssertEqual(defaultConsensus.ingest(hypothesis: "Hello world", trailingSilenceSeconds: 0.0), [])
        XCTAssertEqual(defaultConsensus.ingest(hypothesis: "Hello world", trailingSilenceSeconds: 0.0), ["Hello"])
        XCTAssertEqual(defaultConsensus.ingest(hypothesis: "Hello world", trailingSilenceSeconds: 0.45), ["world"])
    }

    // MARK: - 1b. Voice-Paced Adaptive Cadence Tests

    func testVoicePacedCadenceAdaptsToSpeechRateAndBacklog() {
        var cadence = VoicePacedCadence()

        // Default speaking rate (18 chars/sec) cruises smoothly at ~1.15x (~20.7 chars/sec) for small backlog.
        let lowBacklogCPS = cadence.targetCharsPerSecond(backlogChars: 6)
        XCTAssertEqual(lowBacklogCPS, 18.0 * 1.15, accuracy: 0.2)
        XCTAssertGreaterThanOrEqual(lowBacklogCPS, 18.0)
        XCTAssertLessThanOrEqual(lowBacklogCPS, 26.0)

        // Accelerates smoothly as backlog grows past 14 chars so typing never falls behind.
        let midBacklogCPS = cadence.targetCharsPerSecond(backlogChars: 12)
        let highBacklogCPS = cadence.targetCharsPerSecond(backlogChars: 24)
        let maxBacklogCPS = cadence.targetCharsPerSecond(backlogChars: 50)
        XCTAssertGreaterThan(midBacklogCPS, lowBacklogCPS)
        XCTAssertGreaterThan(highBacklogCPS, midBacklogCPS)
        XCTAssertGreaterThanOrEqual(highBacklogCPS, 35.0)
        XCTAssertEqual(maxBacklogCPS, VoicePacedCadence.maxCatchUpCharsPerSecond, accuracy: 0.1)

        // Word breath pauses gently only when caught up, zero when draining backlog.
        XCTAssertGreaterThan(cadence.wordBreathNanoseconds(backlogChars: 4), 0)
        XCTAssertEqual(cadence.wordBreathNanoseconds(backlogChars: 20), 0)

        // Rolling speaking-rate EMA adapts upward for fast speech and ignores long pauses (> 2.5 s).
        cadence.recordArrival(charCount: 10, now: 1.0)
        cadence.recordArrival(charCount: 14, now: 1.5) // 28 chars/sec burst
        let adaptedRate = cadence.speakingCharsPerSecond
        XCTAssertGreaterThan(adaptedRate, 18.0)
        cadence.recordArrival(charCount: 6, now: 6.0) // 4.5 s silence pause -> must NOT drag rate down
        XCTAssertEqual(cadence.speakingCharsPerSecond, adaptedRate, accuracy: 0.001)
    }

    // MARK: - 2. Key-Up Minimal Suffix Diff Tests

    func testKeyUpDiffPureAppendAndNoOp() {
        let append = KeyUpSuffixDiff.compute(
            alreadyTyped: "Make sure the download ",
            finalText: "Make sure the download link works. "
        )
        XCTAssertEqual(append.backspaceCount, 0)
        XCTAssertEqual(append.textToInsert, "link works. ")
        XCTAssertFalse(append.preservedEarlyParagraph)

        let noop = KeyUpSuffixDiff.compute(
            alreadyTyped: "Exact match. ",
            finalText: "Exact match. "
        )
        XCTAssertTrue(noop.isNoOp)
    }

    func testKeyUpDiffTrailingPunctuationAndLastWordPatch() {
        // Trailing space gets replaced with ", please."
        let punct = KeyUpSuffixDiff.compute(
            alreadyTyped: "Make sure the download ",
            finalText: "Make sure the download, please."
        )
        XCTAssertEqual(punct.backspaceCount, 1)
        XCTAssertEqual(punct.textToInsert, ", please.")

        // Last clause cleaned up ("read me " -> "README.md file.")
        let wordFix = KeyUpSuffixDiff.compute(
            alreadyTyped: "Check the read me ",
            finalText: "Check the README.md file."
        )
        XCTAssertEqual(wordFix.backspaceCount, 8)
        XCTAssertEqual(wordFix.textToInsert, "README.md file.")
    }

    func testKeyUpDiffPreservesWholeParagraphWhenEarlyCapitalizationOrCommaChanges() {
        let already = "hello team we should make sure the download link in README.md always points to the latest release and add a play button "
        let final = "Hello team, we should make sure the download link in README.md always points to the latest release, and add a play button next to each speaker."

        let patch = KeyUpSuffixDiff.compute(alreadyTyped: already, finalText: final)

        // MUST NOT delete the whole 120-char paragraph!
        XCTAssertTrue(patch.preservedEarlyParagraph)
        XCTAssertEqual(patch.backspaceCount, 0)
        XCTAssertEqual(patch.textToInsert, "next to each speaker.")
    }

    func testKeyUpDiffPreservesParagraphWithTrailingWordRepair() {
        let already = "hello team we should make sure the download link in README.md always points to the latest releas "
        let final = "Hello team, we should make sure the download link in README.md always points to the latest release tomorrow."

        let patch = KeyUpSuffixDiff.compute(alreadyTyped: already, finalText: final)

        XCTAssertTrue(patch.preservedEarlyParagraph)
        XCTAssertLessThanOrEqual(patch.backspaceCount, 8)
        // Applying patch to `already` produces the exact expected trailing words!
        let patched = String(already.dropLast(patch.backspaceCount)) + patch.textToInsert
        XCTAssertTrue(patched.hasSuffix("latest release tomorrow."))
        XCTAssertTrue(patched.hasPrefix("hello team"))
    }

    func testKeyUpDiffRefusesToDeleteLongParagraphOnTotalRewrite() {
        let already = String(repeating: "alpha beta gamma delta ", count: 6) // 138 chars
        let totallyDifferent = "Completely unrelated summary paragraph generated from scratch."

        let patch = KeyUpSuffixDiff.compute(alreadyTyped: already, finalText: totallyDifferent)
        XCTAssertEqual(patch.backspaceCount, 0)
        XCTAssertTrue(patch.preservedEarlyParagraph)
    }

    func testKeyUpDiffRewritesActiveSentenceSelfCorrection() {
        // Exact live-tested regression: "Can you wake me up in 10 minutes? No, 20 minutes. "
        let already = "Can you wake me up in 10 minutes? No, 20 minutes. "
        let final = "Can you wake me up in 20 minutes?"
        let patch = KeyUpSuffixDiff.compute(alreadyTyped: already, finalText: final)
        let patched = String(already.dropLast(patch.backspaceCount)) + patch.textToInsert
        XCTAssertEqual(patched, final)

        // Longer active-sentence self-correction (> 48 chars retracted, <= 120 chars cap).
        let longAlready = "Please remind me to wake up in 10 minutes before the standup meeting starts, actually make that 20 minutes before the standup. "
        let longFinal = "Please remind me to wake up in 20 minutes before the standup."
        let longPatch = KeyUpSuffixDiff.compute(alreadyTyped: longAlready, finalText: longFinal)
        let longPatched = String(longAlready.dropLast(longPatch.backspaceCount)) + longPatch.textToInsert
        XCTAssertEqual(longPatched, longFinal)

        // Leading capitalization difference + self-correction still patches cleanly back to the retracted span.
        let capAlready = "good morning! Can you wake me up in 10 minutes? No, 20 minutes. "
        let capFinal = "Good morning! Can you wake me up in 20 minutes?"
        let capPatch = KeyUpSuffixDiff.compute(alreadyTyped: capAlready, finalText: capFinal)
        let capPatched = String(capAlready.dropLast(capPatch.backspaceCount)) + capPatch.textToInsert
        XCTAssertTrue(capPatched.hasSuffix("Can you wake me up in 20 minutes?"))
    }

    // MARK: - 3. Tier 3 SIMD Pixel-Diff & Retina Coordinate Mapping Tests

    private func renderSyntheticScene(
        widthPt: Int,
        heightPt: Int,
        scale: Int,
        dark: Bool,
        text: String,
        cursorX: CGFloat?
    ) -> (data: [UInt8], widthPx: Int, heightPx: Int, bytesPerRow: Int) {
        let wPx = widthPt * scale
        let hPx = heightPt * scale
        let bpr = wPx * 4
        var data = [UInt8](repeating: 0, count: hPx * bpr)
        let cs = CGColorSpaceCreateDeviceRGB()
        data.withUnsafeMutableBytes { buf in
            let ctx = CGContext(
                data: buf.baseAddress,
                width: wPx,
                height: hPx,
                bitsPerComponent: 8,
                bytesPerRow: bpr,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            )!
            ctx.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
            if dark {
                ctx.setFillColor(red: 0.085, green: 0.088, blue: 0.098, alpha: 1.0)
            } else {
                ctx.setFillColor(red: 0.985, green: 0.985, blue: 0.990, alpha: 1.0)
            }
            ctx.fill(CGRect(x: 0, y: 0, width: widthPt, height: heightPt))

            let font = CTFontCreateUIFontForLanguage(.system, 15.0, nil)
                ?? CTFontCreateWithName("HelveticaNeue" as CFString, 15.0, nil)
            let textColor = dark
                ? CGColor(red: 0.93, green: 0.93, blue: 0.95, alpha: 1.0)
                : CGColor(red: 0.11, green: 0.11, blue: 0.13, alpha: 1.0)
            let attrs: [CFString: Any] = [kCTFontAttributeName: font, kCTForegroundColorAttributeName: textColor]
            let attrStr = CFAttributedStringCreate(nil, text as CFString, attrs as CFDictionary)!
            let line = CTLineCreateWithAttributedString(attrStr)
            ctx.textPosition = CGPoint(x: 24, y: CGFloat(heightPt) / 2.0 - 6.0)
            CTLineDraw(line, ctx)

            if let cx = cursorX {
                ctx.setFillColor(red: 1.0, green: 0.353, blue: 0.122, alpha: 1.0)
                ctx.fill(CGRect(x: cx, y: CGFloat(heightPt) / 2.0 - 10.0, width: 2.0, height: 19.0))
            }
        }
        return (data, wPx, hPx, bpr)
    }

    func testTier3PixelDiffDarkAndLightModeParityWithCursorFilter() throws {
        let wPt = 600, hPt = 120, scale = 2

        // Dark mode: new word "README.md" typed + cursor jumps across line
        let beforeDark = renderSyntheticScene(
            widthPt: wPt, heightPt: hPt, scale: scale, dark: true,
            text: "Make sure the download link in ", cursorX: 218
        )
        let afterDark = renderSyntheticScene(
            widthPt: wPt, heightPt: hPt, scale: scale, dark: true,
            text: "Make sure the download link in README.md", cursorX: 330
        )
        let darkRes = beforeDark.data.withUnsafeBufferPointer { pb in
            afterDark.data.withUnsafeBufferPointer { pa in
                Tier3PixelDiff.findNewlyTypedWordBounds(
                    before: pb.baseAddress!, after: pa.baseAddress!,
                    width: beforeDark.widthPx, height: beforeDark.heightPx,
                    bytesPerRow: beforeDark.bytesPerRow, scale: 2.0, expectedCharCount: 9
                )
            }
        }

        // Light mode: identical word & cursor
        let beforeLight = renderSyntheticScene(
            widthPt: wPt, heightPt: hPt, scale: scale, dark: false,
            text: "Make sure the download link in ", cursorX: 218
        )
        let afterLight = renderSyntheticScene(
            widthPt: wPt, heightPt: hPt, scale: scale, dark: false,
            text: "Make sure the download link in README.md", cursorX: 330
        )
        let lightRes = beforeLight.data.withUnsafeBufferPointer { pb in
            afterLight.data.withUnsafeBufferPointer { pa in
                Tier3PixelDiff.findNewlyTypedWordBounds(
                    before: pb.baseAddress!, after: pa.baseAddress!,
                    width: beforeLight.widthPx, height: beforeLight.heightPx,
                    bytesPerRow: beforeLight.bytesPerRow, scale: 2.0, expectedCharCount: 9
                )
            }
        }

        XCTAssertFalse(darkRes.scrolled)
        XCTAssertFalse(lightRes.scrolled)
        let darkBox = try XCTUnwrap(darkRes.boundingBoxPt, "Dark mode should detect word rect")
        let lightBox = try XCTUnwrap(lightRes.boundingBoxPt, "Light mode should detect word rect")

        // Word "README.md" at 15pt is ~70–95 pt wide and ~11–20 pt tall
        XCTAssertGreaterThan(darkBox.width, 50.0)
        XCTAssertLessThan(darkBox.width, 130.0)
        XCTAssertGreaterThanOrEqual(darkBox.height, 8.0)
        XCTAssertLessThanOrEqual(darkBox.height, 30.0)

        // Dark and light mode bounding boxes must match within 2 pt!
        XCTAssertEqual(darkBox.origin.x, lightBox.origin.x, accuracy: 2.0)
        XCTAssertEqual(darkBox.origin.y, lightBox.origin.y, accuracy: 2.0)
        XCTAssertEqual(darkBox.width, lightBox.width, accuracy: 2.0)
        XCTAssertEqual(darkBox.height, lightBox.height, accuracy: 2.0)
    }

    func testTier3PixelDiffRejectsBlinkingCursorOnly() {
        let wPt = 600, hPt = 120, scale = 2
        let cursorOn = renderSyntheticScene(
            widthPt: wPt, heightPt: hPt, scale: scale, dark: true,
            text: "Make sure the download link in ", cursorX: 222
        )
        let cursorOff = renderSyntheticScene(
            widthPt: wPt, heightPt: hPt, scale: scale, dark: true,
            text: "Make sure the download link in ", cursorX: nil
        )
        let res = cursorOn.data.withUnsafeBufferPointer { pb in
            cursorOff.data.withUnsafeBufferPointer { pa in
                Tier3PixelDiff.findNewlyTypedWordBounds(
                    before: pb.baseAddress!, after: pa.baseAddress!,
                    width: cursorOn.widthPx, height: cursorOn.heightPx,
                    bytesPerRow: cursorOn.bytesPerRow, scale: 2.0, expectedCharCount: 5
                )
            }
        }

        XCTAssertNil(res.boundingBoxPt, "Blinking cursor without text must never produce a word rect")
        XCTAssertTrue(res.cursorFiltered)
        XCTAssertFalse(res.scrolled)
    }

    func testTier3PixelDiffRejectsWholeViewportScroll() {
        let wPt = 600, hPt = 120, scale = 2
        let wPx = wPt * scale
        let hPx = hPt * scale
        var before = [UInt8](repeating: 20, count: wPx * hPx * 4)
        var after = [UInt8](repeating: 20, count: wPx * hPx * 4)

        // Simulate 5 lines of terminal text scrolling vertically by 16 pt (32 px)
        for lineIdx in 0..<5 {
            for dy in 0..<24 {
                let yB = lineIdx * 44 + 8 + dy
                let yA = yB + 32
                for x in 40..<700 {
                    if yB < hPx { before[(yB * wPx + x) * 4 + 1] = 220 }
                    if yA < hPx { after[(yA * wPx + x) * 4 + 1] = 220 }
                }
            }
        }

        let res = before.withUnsafeBufferPointer { pb in
            after.withUnsafeBufferPointer { pa in
                Tier3PixelDiff.findNewlyTypedWordBounds(
                    before: pb.baseAddress!, after: pa.baseAddress!,
                    width: wPx, height: hPx, bytesPerRow: wPx * 4,
                    scale: 2.0, expectedCharCount: 6
                )
            }
        }

        XCTAssertTrue(res.scrolled, "Whole-viewport scroll must be detected")
        XCTAssertNil(res.boundingBoxPt, "Scrolled frames must skip shimmer cleanly")
    }

    func testRetina2xCoordinateMappingAndRectValidation() {
        // Primary display 1512x982; window at Quartz (100, 120, 800, 500);
        // SCStream crop covers lower 200pt of window: sourceRect = (0, 300, 800, 200).
        // Pixel diff at Retina 2x found word at pixels (200, 100, 160, 40) -> crop pt (100, 50, 80, 20).
        // Quartz global: x = 100 + 0 + 100 = 200, y = 120 + 300 + 50 = 470, w = 80, h = 20.
        // AppKit global: y = 982 - 470 - 20 = 492.
        let mapped = TypingCoordinateMapper.cropPixelRectToAppKit(
            pixelRect: CGRect(x: 200, y: 100, width: 160, height: 40),
            scale: 2.0,
            sourceRectInWindowQuartz: CGRect(x: 0, y: 300, width: 800, height: 200),
            windowFrameQuartz: CGRect(x: 100, y: 120, width: 800, height: 500),
            primaryScreenHeight: 982
        )
        XCTAssertEqual(mapped.origin.x, 200, accuracy: 0.01)
        XCTAssertEqual(mapped.origin.y, 492, accuracy: 0.01)
        XCTAssertEqual(mapped.size.width, 80, accuracy: 0.01)
        XCTAssertEqual(mapped.size.height, 20, accuracy: 0.01)

        // Validation guards
        let win = CGRect(x: 100, y: 120, width: 800, height: 500)
        XCTAssertTrue(TypingCoordinateMapper.isValidWordRect(CGRect(x: 200, y: 300, width: 65, height: 18), windowFrameQuartz: win))
        XCTAssertFalse(TypingCoordinateMapper.isValidWordRect(.zero, windowFrameQuartz: win))
        XCTAssertFalse(TypingCoordinateMapper.isValidWordRect(CGRect(x: 0, y: 0, width: 40, height: 18), windowFrameQuartz: win))
        XCTAssertFalse(TypingCoordinateMapper.isValidWordRect(CGRect(x: 200, y: 300, width: 0.5, height: 18), windowFrameQuartz: win))
        XCTAssertFalse(TypingCoordinateMapper.isValidWordRect(CGRect(x: 200, y: 300, width: 40, height: 120), windowFrameQuartz: win))
        XCTAssertFalse(TypingCoordinateMapper.isValidWordRect(CGRect(x: 1400, y: 300, width: 65, height: 18), windowFrameQuartz: win))

        // Generous native line-height padding (e.g. Notes / Messages 34 pt box) tightens cleanly around glyph band
        let padded = CGRect(x: 200, y: 300, width: 65, height: 34)
        let sanitized = TypingCoordinateMapper.sanitizeWordRect(padded)
        XCTAssertEqual(sanitized.height, 22, accuracy: 0.01)
        XCTAssertEqual(sanitized.midY, padded.midY, accuracy: 0.01)
        let normal = CGRect(x: 200, y: 300, width: 65, height: 18)
        XCTAssertEqual(TypingCoordinateMapper.sanitizeWordRect(normal), normal)
    }

    // MARK: - 4. Config Backwards-Compatible Decoding Tests

    func testConfigBackwardsCompatibleLiveTypingDecoding() throws {
        // Legacy JSON lacking both keys gets defaults: liveTypeAsYouSpeak=false, typingShimmerAnimation=false
        let legacy = try JSONDecoder().decode(Config.self, from: Data("{}".utf8))
        XCTAssertFalse(legacy.liveTypeAsYouSpeak)
        XCTAssertFalse(legacy.typingShimmerAnimation)

        // Explicit values decode and round-trip cleanly
        let customJSON = #"{"liveTypeAsYouSpeak": true, "typingShimmerAnimation": true}"#
        let decoded = try JSONDecoder().decode(Config.self, from: Data(customJSON.utf8))
        XCTAssertTrue(decoded.liveTypeAsYouSpeak)
        XCTAssertTrue(decoded.typingShimmerAnimation)

        let encoded = try JSONEncoder().encode(decoded)
        let roundTripped = try JSONDecoder().decode(Config.self, from: encoded)
        XCTAssertEqual(roundTripped.liveTypeAsYouSpeak, true)
        XCTAssertEqual(roundTripped.typingShimmerAnimation, true)

        // Malformed values fall back gracefully without wiping sibling settings
        let malformedJSON = #"{"hotkey": "right_option", "liveTypeAsYouSpeak": "yes", "typingShimmerAnimation": 42}"#
        let resilient = try JSONDecoder().decode(Config.self, from: Data(malformedJSON.utf8))
        XCTAssertEqual(resilient.hotkey, "right_option")
        XCTAssertFalse(resilient.liveTypeAsYouSpeak)
        XCTAssertFalse(resilient.typingShimmerAnimation)
    }
}
