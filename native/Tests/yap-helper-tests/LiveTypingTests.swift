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

        // Instant zero-emulation emission: no artificial per-char sleep or inter-word breath pause.
        XCTAssertEqual(cadence.charDelayNanoseconds(backlogChars: 4), 0)
        XCTAssertEqual(cadence.charDelayNanoseconds(backlogChars: 20), 0)
        XCTAssertEqual(cadence.wordBreathNanoseconds(backlogChars: 4), 0)
        XCTAssertEqual(cadence.wordBreathNanoseconds(backlogChars: 20), 0)
        XCTAssertEqual(VoicePacedCadence.drainCharDelayNanoseconds(totalChars: 40), 0)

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

    func testKeyUpDiffAppendOnlyWhenUserTouchedNeverDuplicatesClause() {
        // Exact v0.1.43 live repro: comma inserted after "Also" made normal diff ask for 30 backspaces;
        // when userTouched == true (allowBackspaces == false), we MUST emit 0 backspaces and ONLY
        // the untouched post-anchor tail ("changes?"), never duplicating ", what happened with the audio"!
        let already = "Also what happened with the audio "
        let final = "Also, what happened with the audio changes?"

        let normalPatch = KeyUpSuffixDiff.compute(alreadyTyped: already, finalText: final, allowBackspaces: true)
        XCTAssertGreaterThan(normalPatch.backspaceCount, 0)

        let touchedPatch = KeyUpSuffixDiff.compute(alreadyTyped: already, finalText: final, allowBackspaces: false)
        XCTAssertEqual(touchedPatch.backspaceCount, 0)
        XCTAssertEqual(touchedPatch.textToInsert, "changes?")
        XCTAssertTrue(touchedPatch.preservedEarlyParagraph)
        XCTAssertEqual(already + touchedPatch.textToInsert, "Also what happened with the audio changes?")
        XCTAssertEqual(KeyUpSuffixDiff.appendOnlyTail(alreadyTyped: already, finalText: final), "changes?")

        // Without trailing space on alreadyTyped -> preserves clean leading space before next word.
        let noSpaceAlready = "Also what happened with the audio"
        let noSpacePatch = KeyUpSuffixDiff.compute(alreadyTyped: noSpaceAlready, finalText: final, allowBackspaces: false)
        XCTAssertEqual(noSpacePatch.backspaceCount, 0)
        XCTAssertEqual(noSpacePatch.textToInsert, " changes?")
        XCTAssertEqual(noSpaceAlready + noSpacePatch.textToInsert, "Also what happened with the audio changes?")

        // Exact prefix match still appends remaining tail with 0 backspaces.
        let exactPrefix = KeyUpSuffixDiff.compute(
            alreadyTyped: "Make sure the download ",
            finalText: "Make sure the download link works.",
            allowBackspaces: false
        )
        XCTAssertEqual(exactPrefix.backspaceCount, 0)
        XCTAssertEqual(exactPrefix.textToInsert, "link works.")
        XCTAssertFalse(exactPrefix.preservedEarlyParagraph)

        // Punctuation-only tail ("?") attaches cleanly without duplicating any words.
        let punctNoSpace = KeyUpSuffixDiff.compute(
            alreadyTyped: "Also what happened with the audio",
            finalText: "Also, what happened with the audio?",
            allowBackspaces: false
        )
        XCTAssertEqual(punctNoSpace.backspaceCount, 0)
        XCTAssertEqual(punctNoSpace.textToInsert, "?")

        let punctWithSpace = KeyUpSuffixDiff.compute(
            alreadyTyped: "Also what happened with the audio ",
            finalText: "Also, what happened with the audio?",
            allowBackspaces: false
        )
        XCTAssertEqual(punctWithSpace.backspaceCount, 0)
        XCTAssertEqual(punctWithSpace.textToInsert, "?")

        let punctAlreadyPresent = KeyUpSuffixDiff.compute(
            alreadyTyped: "Also what happened with the audio?",
            finalText: "Also, what happened with the audio?",
            allowBackspaces: false
        )
        XCTAssertEqual(punctAlreadyPresent.backspaceCount, 0)
        XCTAssertEqual(punctAlreadyPresent.textToInsert, "")
        XCTAssertTrue(punctAlreadyPresent.isNoOp)

        // Single-word alreadyTyped anchors on that 1 word cleanly.
        let singleWord = KeyUpSuffixDiff.compute(
            alreadyTyped: "Hello ",
            finalText: "Hello, world!",
            allowBackspaces: false
        )
        XCTAssertEqual(singleWord.backspaceCount, 0)
        XCTAssertEqual(singleWord.textToInsert, "world!")

        // Unanchored rewrite -> safe no-op (""), NEVER duplicates.
        let unanchored = KeyUpSuffixDiff.compute(
            alreadyTyped: "Also what happened with the audio ",
            finalText: "Completely unrelated final transcript.",
            allowBackspaces: false
        )
        XCTAssertEqual(unanchored.backspaceCount, 0)
        XCTAssertEqual(unanchored.textToInsert, "")
        XCTAssertTrue(unanchored.isNoOp)

        // Multi-word alreadyTyped must not falsely anchor on a single common trailing word like "the".
        let weakSingleWord = KeyUpSuffixDiff.compute(
            alreadyTyped: "We fixed the ",
            finalText: "Please check the release notes.",
            allowBackspaces: false
        )
        XCTAssertEqual(weakSingleWord.backspaceCount, 0)
        XCTAssertEqual(weakSingleWord.textToInsert, "")
        XCTAssertTrue(weakSingleWord.isNoOp)

        // Repeated phrase prefers anchor nearest to alreadyTyped word count.
        let repeated = KeyUpSuffixDiff.compute(
            alreadyTyped: "I went to the store ",
            finalText: "I went to the store and then to the store yesterday.",
            allowBackspaces: false
        )
        XCTAssertEqual(repeated.backspaceCount, 0)
        XCTAssertEqual(repeated.textToInsert, "and then to the store yesterday.")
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

    // MARK: - 5. Step 1: Content Anchoring, 1-Word Live Replace, Boundary Stutter Guard & Pause Snap

    func testConsensusContentAnchoringUpstreamInsertDeleteAndShiftLagHold() {
        var consensus = StablePrefixConsensus(stabilityLag: 1)

        // Seed 4 emitted words at expectedEndIndex = 4.
        _ = consensus.ingestUpdate(hypothesis: "The quick brown fox jumps", now: 10.0)
        let seed = consensus.ingestUpdate(hypothesis: "The quick brown fox jumps", now: 10.1)
        XCTAssertEqual(seed.appendWords, ["The", "quick", "brown", "fox"])
        XCTAssertFalse(seed.didIndexShift)
        XCTAssertEqual(consensus.activeStabilityLag(at: 10.1), 1)

        // Upstream insert (+1 shift): ASR inserts "very" before "quick".
        // 2-word fallback ["brown", "fox"] anchors at +1 without duplicating any word,
        // and raises active stabilityLag to 2 for 1.0 s (until t = 11.2)!
        let shifted = consensus.ingestUpdate(
            hypothesis: "The very quick brown fox jumps over",
            now: 10.2
        )
        XCTAssertTrue(shifted.didIndexShift)
        XCTAssertEqual(shifted.appendWords, [], "Raised lag=2 holds back while stabilizing after shift")
        XCTAssertEqual(consensus.activeStabilityLag(at: 10.2), 2)
        XCTAssertEqual(consensus.activeStabilityLag(at: 11.19), 2)
        XCTAssertEqual(consensus.activeStabilityLag(at: 11.20), 1)

        // Still inside the 1.0 s raised-lag window (t = 10.5, lag = 2): 3 words after anchor -> emits only 1 ("jumps").
        let duringHold = consensus.ingestUpdate(
            hypothesis: "The very quick brown fox jumps over lazy",
            now: 10.5
        )
        XCTAssertEqual(duringHold.appendWords, ["jumps"])

        // After 1.0 s window expires (t = 11.3, lag = 1): upstream deletion collapses "very quick" -> "quick" (-1 shift).
        // 3-word anchor ["brown", "fox", "jumps"] matches at -1; zero words dropped!
        let deletedUpstream = consensus.ingestUpdate(
            hypothesis: "The quick brown fox jumps over lazy dogs",
            now: 11.3
        )
        XCTAssertTrue(deletedUpstream.didIndexShift)
        XCTAssertEqual(deletedUpstream.appendWords, ["over"])
        XCTAssertEqual(consensus.emittedWords, ["The", "quick", "brown", "fox", "jumps", "over"])

        // Out-of-window / 1-word-only coincidence must NEVER anchor or emit!
        let unanchored1 = consensus.ingestUpdate(
            hypothesis: "Completely new paragraph ending with over and more words here",
            now: 13.0
        )
        let unanchored2 = consensus.ingestUpdate(
            hypothesis: "Completely new paragraph ending with over and more words here today",
            now: 13.2
        )
        XCTAssertEqual(unanchored1.appendWords, [])
        XCTAssertEqual(unanchored2.appendWords, [])
        XCTAssertEqual(consensus.emittedWords, ["The", "quick", "brown", "fox", "jumps", "over"])
    }

    func testConsensusSingleWordLiveReplaceRequiresThreePassesAndRespectsUserTouched() {
        var consensus = StablePrefixConsensus(stabilityLag: 1)

        _ = consensus.ingestUpdate(hypothesis: "Check the US design", now: 1.0)
        let emitted = consensus.ingestUpdate(hypothesis: "Check the US design", now: 1.1)
        XCTAssertEqual(emitted.appendWords, ["Check", "the", "US"])

        // ASR revises only the single last emitted word ("US" -> "UX"):
        // Pass 1 & 2 must NOT replace yet.
        let r1 = consensus.ingestUpdate(hypothesis: "Check the UX design", now: 1.2, allowSingleWordReplace: true)
        XCTAssertNil(r1.replaceLastWord)
        XCTAssertEqual(r1.appendWords, [])

        let r2 = consensus.ingestUpdate(hypothesis: "Check the UX design", now: 1.3, allowSingleWordReplace: true)
        XCTAssertNil(r2.replaceLastWord)
        XCTAssertEqual(r2.appendWords, [])

        // Pass 3 with userTouched (allowSingleWordReplace == false) must NEVER replace!
        let blocked = consensus.ingestUpdate(hypothesis: "Check the UX design", now: 1.4, allowSingleWordReplace: false)
        XCTAssertNil(blocked.replaceLastWord)
        XCTAssertEqual(consensus.emittedWords, ["Check", "the", "US"])

        // Once allowed and held steady, commits single clean replacement "US" -> "UX".
        let committed = consensus.ingestUpdate(hypothesis: "Check the UX design", now: 1.5, allowSingleWordReplace: true)
        XCTAssertEqual(committed.replaceLastWord, WordReplacement(oldWord: "US", newWord: "UX"))
        XCTAssertEqual(consensus.emittedWords, ["Check", "the", "UX"])

        // Subsequent words anchor on ["Check", "the", "UX"] and stream cleanly without duplicating "UX"!
        let next = consensus.ingestUpdate(hypothesis: "Check the UX design soon", now: 1.6, allowSingleWordReplace: true)
        XCTAssertEqual(next.appendWords, ["design"])
        XCTAssertEqual(consensus.emittedWords, ["Check", "the", "UX", "design"])

        // With fewer than 2 preceding words (only 2 total emitted), 1-word replace must NEVER anchor on 1 word alone.
        var shortConsensus = StablePrefixConsensus(stabilityLag: 1)
        _ = shortConsensus.ingestUpdate(hypothesis: "The US design", now: 1.0)
        _ = shortConsensus.ingestUpdate(hypothesis: "The US design", now: 1.1)
        XCTAssertEqual(shortConsensus.emittedWords, ["The", "US"])
        for step in 1...4 {
            let u = shortConsensus.ingestUpdate(hypothesis: "The UX design", now: 1.1 + Double(step) * 0.1, allowSingleWordReplace: true)
            XCTAssertNil(u.replaceLastWord, "Must never 1-word-replace with fewer than 2 preceding anchor words")
        }
    }

    func testBoundaryStutterGuardExclusionsAndSentencePunctuation() {
        // Accidental stutters collapse cleanly.
        XCTAssertTrue(Formatter.wouldCollapseStutter(previous: "the", candidate: "the"))
        XCTAssertTrue(Formatter.wouldCollapseStutter(previous: "I", candidate: "I"))
        XCTAssertTrue(Formatter.wouldCollapseStutter(previous: "we", candidate: "we"))
        XCTAssertTrue(Formatter.wouldCollapseStutter(previous: "check", candidate: "check"))

        // Formatter.stutters exclusion list is preserved verbatim.
        XCTAssertFalse(Formatter.wouldCollapseStutter(previous: "had", candidate: "had"))
        XCTAssertFalse(Formatter.wouldCollapseStutter(previous: "that", candidate: "that"))
        XCTAssertFalse(Formatter.wouldCollapseStutter(previous: "very", candidate: "very"))
        XCTAssertFalse(Formatter.wouldCollapseStutter(previous: "bye", candidate: "bye"))
        XCTAssertFalse(Formatter.wouldCollapseStutter(previous: "five", candidate: "five"))
        XCTAssertFalse(Formatter.wouldCollapseStutter(previous: "10", candidate: "10"))

        // NEVER drop across sentence-ending punctuation!
        XCTAssertFalse(Formatter.wouldCollapseStutter(previous: "this.", candidate: "This"))
        XCTAssertFalse(Formatter.wouldCollapseStutter(previous: "really?", candidate: "Really"))
        XCTAssertFalse(Formatter.wouldCollapseStutter(previous: "wait!", candidate: "Wait"))

        // End-to-end inside StablePrefixConsensus.
        var consensus = StablePrefixConsensus(stabilityLag: 1)
        _ = consensus.ingestUpdate(hypothesis: "I think the the cat knew that that was very very good today", now: 1.0)
        let u = consensus.ingestUpdate(hypothesis: "I think the the cat knew that that was very very good today", now: 1.1)
        XCTAssertEqual(u.suppressedStutters, 1)
        XCTAssertEqual(
            u.appendWords,
            ["I", "think", "the", "cat", "knew", "that", "that", "was", "very", "very", "good"]
        )
    }

    func testPauseSnapDeletionOnlyNoFlickerCapsAndSync() throws {
        // Standard stutter/filler cleanup within <= 48 backspaces.
        let open = "I um I think we should ship "
        let plan = try XCTUnwrap(
            PauseSnapEngine.computePlan(
                openSpan: open,
                userTouched: false,
                sentenceRepairPass: { $0 }
            )
        )
        XCTAssertFalse(plan.usedYapRepair)
        XCTAssertLessThanOrEqual(plan.backspaceCount, PauseSnapEngine.maxStandardBackspaces)
        let applied = String(open.dropLast(plan.backspaceCount)) + plan.replacementText
        XCTAssertEqual(applied, plan.repairedOpenSpan)
        XCTAssertLessThan(applied.count, open.count)

        // Blocked completely when userTouched == true.
        XCTAssertNil(
            PauseSnapEngine.computePlan(
                openSpan: open,
                userTouched: true,
                sentenceRepairPass: { $0 }
            )
        )

        // No-flicker rule: expanding edits (e.g. digit/paragraph expansion) are rejected!
        XCTAssertNil(
            PauseSnapEngine.computePlan(
                openSpan: "meet at 5 ",
                userTouched: false,
                formatterPass: { _ in "meet at five o'clock " },
                sentenceRepairPass: { $0 }
            )
        )

        // Standard formatter cap: > 48 backspaces skipped when YapRepair didn't change the sentence.
        let longStandard = "aa " + String(repeating: "x", count: 55) + " "
        XCTAssertNil(
            PauseSnapEngine.computePlan(
                openSpan: longStandard,
                userTouched: false,
                formatterPass: { _ in "bb " + String(repeating: "x", count: 50) + " " },
                sentenceRepairPass: { $0 }
            )
        )

        // YapRepair cap: sentence drop between 49 and 120 backspaces IS allowed!
        let retractedSpan = "Let's meet tomorrow morning at nine thirty in the conference room actually make that ten thirty "
        let yapPlan = try XCTUnwrap(
            PauseSnapEngine.computePlan(
                openSpan: retractedSpan,
                userTouched: false,
                formatterPass: { $0 },
                sentenceRepairPass: { _ in "Let's meet tomorrow morning at ten thirty " }
            )
        )
        XCTAssertTrue(yapPlan.usedYapRepair)
        XCTAssertGreaterThan(yapPlan.backspaceCount, PauseSnapEngine.maxStandardBackspaces)
        XCTAssertLessThanOrEqual(yapPlan.backspaceCount, PauseSnapEngine.maxYapRepairBackspaces)

        // Above 120 backspaces is skipped even for YapRepair.
        let over120 = "Start " + String(repeating: "word ", count: 30)
        XCTAssertNil(
            PauseSnapEngine.computePlan(
                openSpan: over120,
                userTouched: false,
                formatterPass: { $0 },
                sentenceRepairPass: { _ in "Start done " }
            )
        )

        // Preserves a leading boundary space from consecutive takes so Pause Snap never glues words.
        let leadingSpaceSpan = " I um I think we should ship "
        let leadingPlan = try XCTUnwrap(
            PauseSnapEngine.computePlan(
                openSpan: leadingSpaceSpan,
                userTouched: false,
                sentenceRepairPass: { $0 }
            )
        )
        XCTAssertTrue(leadingPlan.repairedOpenSpan.hasPrefix(" "), "Pause Snap must preserve leading boundary space")
        XCTAssertEqual(
            String(leadingSpaceSpan.dropLast(leadingPlan.backspaceCount)) + leadingPlan.replacementText,
            leadingPlan.repairedOpenSpan
        )

        // Instant burst budget: 0 ns for <= 8 keys and <= 30 ms for up to 120 keys.
        XCTAssertEqual(PauseSnapEngine.burstStepDelayNanoseconds(totalKeystrokes: 8), 0)
        for total in [10, 48, 60, 120] {
            let stepNs = PauseSnapEngine.burstStepDelayNanoseconds(totalKeystrokes: total)
            let totalMs = Double(stepNs) * Double(total) / 1_000_000.0
            XCTAssertLessThanOrEqual(totalMs, 30.5, "Pause snap burst of \(total) keys must finish in <= 30 ms")
        }

        // Syncing consensus after Pause Snap keeps anchoring locked cleanly.
        var consensus = StablePrefixConsensus(stabilityLag: 1)
        _ = consensus.ingestUpdate(hypothesis: "I just like think we should ship it", now: 1.0)
        _ = consensus.ingestUpdate(hypothesis: "I just like think we should ship it", now: 1.1)
        XCTAssertEqual(consensus.emittedWords, ["I", "just", "like", "think", "we", "should", "ship"])
        consensus.syncAfterOpenSpanRepair(
            oldOpenSpan: "I just like think we should ship ",
            newOpenSpan: "I just think we should ship "
        )
        XCTAssertEqual(consensus.emittedWords, ["I", "just", "think", "we", "should", "ship"])
    }

    // MARK: - 6. Step 2: Positive-Proof Focus Gate & User Touch Classifier

    func testPositiveProofFocusGateBlocksUnknownSecureAndPasteAlwaysUnproven() {
        // 1. Native editable roles prove focus.
        for role in ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"] {
            let proof = LiveTypingFocusProof.evaluate(LiveTypingFocusSignals(
                axTrusted: true, pasteMode: .auto, bundleID: "com.apple.Notes",
                role: role, subrole: nil, selectedTextSettable: false, axEditable: false, isChromiumOrElectron: false
            ))
            XCTAssertEqual(proof, .nativeTextInput)
            XCTAssertTrue(proof.isProven)
        }

        // 2. Settable AXSelectedText proves focus.
        let settableProof = LiveTypingFocusProof.evaluate(LiveTypingFocusSignals(
            axTrusted: true, pasteMode: .auto, bundleID: "com.apple.Safari",
            role: "AXGroup", subrole: nil, selectedTextSettable: true, axEditable: false, isChromiumOrElectron: false
        ))
        XCTAssertEqual(settableProof, .nativeTextInput)

        // 3. Chromium/Electron AXEditable == true proves focus.
        let electronProof = LiveTypingFocusProof.evaluate(LiveTypingFocusSignals(
            axTrusted: true, pasteMode: .auto, bundleID: "com.tinyspeck.slackmacgap",
            role: "AXWebArea", subrole: nil, selectedTextSettable: false, axEditable: true, isChromiumOrElectron: true
        ))
        XCTAssertEqual(electronProof, .chromiumEditable)

        // 4. GPU terminal allowlist proves opaque terminal focus.
        for bundle in TypingCaretLocator.gpuTerminalBundleIDs {
            let termProof = LiveTypingFocusProof.evaluate(LiveTypingFocusSignals(
                axTrusted: true, pasteMode: .auto, bundleID: bundle,
                role: "AXWindow", subrole: nil, selectedTextSettable: false, axEditable: false, isChromiumOrElectron: false
            ))
            XCTAssertEqual(termProof, .opaqueTerminal(bundleID: bundle))
            XCTAssertTrue(termProof.isProven)
            XCTAssertTrue(termProof.isOpaqueTerminal)
        }

        // 5. CRITICAL: Unproven roles NEVER prove focus — even when pasteMode == .always!
        for unprovenRole in [nil, "AXWebArea", "AXGroup", "AXWindow", "AXButton", "AXList", "AXOutline"] {
            let proof = LiveTypingFocusProof.evaluate(LiveTypingFocusSignals(
                axTrusted: true, pasteMode: .always, bundleID: "com.google.Chrome",
                role: unprovenRole, subrole: nil, selectedTextSettable: false, axEditable: false, isChromiumOrElectron: true
            ))
            XCTAssertFalse(proof.isProven, "pasteMode=.always must NEVER grant live typing on unproven role \(String(describing: unprovenRole))")
        }

        // 6. CRITICAL: AXSecureTextField NEVER proves focus even with AXTextField role & settable text & paste=.always!
        let secureSubrole = LiveTypingFocusProof.evaluate(LiveTypingFocusSignals(
            axTrusted: true, pasteMode: .always, bundleID: "com.apple.Safari",
            role: "AXTextField", subrole: "AXSecureTextField", selectedTextSettable: true, axEditable: true, isChromiumOrElectron: false
        ))
        XCTAssertFalse(secureSubrole.isProven)

        // 7. Clipboard-only mode or missing AX trust stays unproven.
        let clipboardOnly = LiveTypingFocusProof.evaluate(LiveTypingFocusSignals(
            axTrusted: true, pasteMode: .clipboard, bundleID: "com.apple.Notes",
            role: "AXTextArea", subrole: nil, selectedTextSettable: true, axEditable: true, isChromiumOrElectron: false
        ))
        XCTAssertFalse(clipboardOnly.isProven)

        let untrusted = LiveTypingFocusProof.evaluate(LiveTypingFocusSignals(
            axTrusted: false, pasteMode: .always, bundleID: "com.mitchellh.ghostty",
            role: "AXTextArea", subrole: nil, selectedTextSettable: true, axEditable: true, isChromiumOrElectron: false
        ))
        XCTAssertFalse(untrusted.isProven)
    }

    func testUserTouchClassifierFiltersSyntheticCommandNavAndReturnClicks() {
        // Synthetic Yap keystrokes never mark userTouched.
        XCTAssertFalse(UserTouchClassifier.shouldMarkUserTouchedForKeyDown(
            userData: HotkeyMonitor.syntheticEventTag, keyCode: 0, flags: [], originAppIsFrontmost: true
        ))
        // Escape key never marks userTouched.
        XCTAssertFalse(UserTouchClassifier.shouldMarkUserTouchedForKeyDown(
            userData: 0, keyCode: 53, flags: [], originAppIsFrontmost: true
        ))
        // ⌘Tab, ⌘Space, ⌘L, ⌘K app/tab switchers never mark userTouched.
        XCTAssertFalse(UserTouchClassifier.shouldMarkUserTouchedForKeyDown(
            userData: 0, keyCode: 48, flags: .maskCommand, originAppIsFrontmost: true
        ))
        XCTAssertFalse(UserTouchClassifier.shouldMarkUserTouchedForKeyDown(
            userData: 0, keyCode: 49, flags: .maskCommand, originAppIsFrontmost: true
        ))
        XCTAssertFalse(UserTouchClassifier.shouldMarkUserTouchedForKeyDown(
            userData: 0, keyCode: 37, flags: .maskCommand, originAppIsFrontmost: true
        ))
        // Typing in another app never marks origin userTouched.
        XCTAssertFalse(UserTouchClassifier.shouldMarkUserTouchedForKeyDown(
            userData: 0, keyCode: 0, flags: [], originAppIsFrontmost: false
        ))
        // Real user typing in origin app DOES mark userTouched.
        XCTAssertTrue(UserTouchClassifier.shouldMarkUserTouchedForKeyDown(
            userData: 0, keyCode: 0, flags: [], originAppIsFrontmost: true
        ))
        XCTAssertTrue(UserTouchClassifier.shouldMarkUserTouchedForKeyDown(
            userData: 0, keyCode: 9, flags: .maskCommand, originAppIsFrontmost: true // ⌘V paste edits field
        ))

        // Mouse clicks: ignore activating return click & clicks on other apps' windows.
        XCTAssertFalse(UserTouchClassifier.shouldMarkUserTouchedForMouseDown(
            originAppIsFrontmost: true, isActivatingReturnClick: true, clickedInsideOriginApp: true
        ))
        XCTAssertFalse(UserTouchClassifier.shouldMarkUserTouchedForMouseDown(
            originAppIsFrontmost: true, isActivatingReturnClick: false, clickedInsideOriginApp: false
        ))
        XCTAssertFalse(UserTouchClassifier.shouldMarkUserTouchedForMouseDown(
            originAppIsFrontmost: false, isActivatingReturnClick: false, clickedInsideOriginApp: true
        ))
        XCTAssertTrue(UserTouchClassifier.shouldMarkUserTouchedForMouseDown(
            originAppIsFrontmost: true, isActivatingReturnClick: false, clickedInsideOriginApp: true
        ))
    }

    // MARK: - 7. Step 3: Focus-Handoff State Machine, Return Safety Check & Smart Detached Clipboard

    func testFocusHandoffStateMachineTransitionsAndPostActionSuppression() {
        var sm = LiveTypingFocusStateMachine()

        // 1. Unproven start stays in .listening and falls through to Inserter on key-up.
        XCTAssertEqual(sm.begin(proof: .unproven(reason: "AXWebArea")), .listening)
        XCTAssertEqual(sm.handleKeyUp(remainingWords: 4), .fallthroughToInserter)

        // 2. Cold Electron promotion from .listening -> .live keeps allowPostActions = true.
        XCTAssertEqual(sm.begin(proof: .unproven(reason: "AXGroup")), .listening)
        XCTAssertEqual(sm.promoteFromListening(proof: .chromiumEditable), .live)
        XCTAssertTrue(sm.allowPostActions)
        XCTAssertEqual(sm.handleKeyUp(remainingWords: 1), .finalizeLive(allowPostActions: true))

        // 3. Live -> Held -> Safe Return -> Draining -> Live: auto-send & voice commands NEVER fire afterward!
        XCTAssertEqual(sm.begin(proof: .nativeTextInput), .live)
        XCTAssertEqual(sm.focusLost(bufferedWords: 2), .held(bufferedWords: 2))
        XCTAssertTrue(sm.everLeftLive)
        XCTAssertFalse(sm.allowPostActions)
        XCTAssertEqual(sm.applyReturnCheck(.safe, bufferedWords: 2), .draining(bufferedWords: 2))
        XCTAssertEqual(sm.finishDraining(wasParked: false), .live)
        XCTAssertTrue(sm.everLeftLive)
        XCTAssertEqual(sm.handleKeyUp(remainingWords: 1), .finalizeLive(allowPostActions: false))

        // 4. Live -> Held -> Key-Up -> Parked -> Safe Return -> Draining -> Landed.
        XCTAssertEqual(sm.begin(proof: .nativeTextInput), .live)
        _ = sm.focusLost(bufferedWords: 3)
        XCTAssertEqual(sm.handleKeyUp(remainingWords: 3), .park(bufferedWords: 3))
        XCTAssertEqual(sm.state, .parked(bufferedWords: 3))
        XCTAssertEqual(sm.applyReturnCheck(.safe, bufferedWords: 3), .draining(bufferedWords: 3))
        XCTAssertEqual(sm.finishDraining(wasParked: true), .landed)

        // 5. Live -> Held -> Unsafe Return -> Detached -> Key-Up copies smart payload (NEVER duplicate paste!).
        XCTAssertEqual(sm.begin(proof: .nativeTextInput), .live)
        _ = sm.focusLost(bufferedWords: 2)
        XCTAssertEqual(sm.applyReturnCheck(.unsafe(reason: "caret_suffix_mismatch"), bufferedWords: 2), .detached)
        XCTAssertEqual(sm.handleKeyUp(remainingWords: 2), .detachedSmartCopy)
    }

    func testReturnSafetyCheckReadableAndOpaqueTerminalRules() {
        let typed = "Here is the exact prefix of more than thirty two characters that was typed "
        let last32 = String(typed.suffix(32))

        // Readable field passes ONLY when all 3 conditions hold (including NBSP normalization).
        let ok = ReturnSafetyCheck.evaluate(ReturnSafetyInput(
            isOpaqueTerminal: false, userTouched: false, sameElement: true,
            selectionLength: 0, textBeforeCaret: "Earlier text. " + last32.replacingOccurrences(of: " ", with: "\u{00A0}"),
            alreadyTypedText: typed
        ))
        XCTAssertEqual(ok, .safe)

        // Fails on different element.
        XCTAssertFalse(ReturnSafetyCheck.evaluate(ReturnSafetyInput(
            isOpaqueTerminal: false, userTouched: false, sameElement: false,
            selectionLength: 0, textBeforeCaret: typed, alreadyTypedText: typed
        )).isSafe)

        // Fails on non-zero selection.
        XCTAssertFalse(ReturnSafetyCheck.evaluate(ReturnSafetyInput(
            isOpaqueTerminal: false, userTouched: false, sameElement: true,
            selectionLength: 5, textBeforeCaret: typed, alreadyTypedText: typed
        )).isSafe)

        // Fails when caret moved (suffix mismatch).
        XCTAssertFalse(ReturnSafetyCheck.evaluate(ReturnSafetyInput(
            isOpaqueTerminal: false, userTouched: false, sameElement: true,
            selectionLength: 0, textBeforeCaret: "Here is the exact ", alreadyTypedText: typed
        )).isSafe)

        // Short prefix (< 32 chars) checks full typed prefix.
        XCTAssertTrue(ReturnSafetyCheck.evaluate(ReturnSafetyInput(
            isOpaqueTerminal: false, userTouched: false, sameElement: true,
            selectionLength: 0, textBeforeCaret: "Hello world ", alreadyTypedText: "Hello world "
        )).isSafe)

        // Opaque terminal resumes iff !userTouched.
        XCTAssertEqual(ReturnSafetyCheck.evaluate(ReturnSafetyInput(
            isOpaqueTerminal: true, userTouched: false, sameElement: false,
            selectionLength: nil, textBeforeCaret: nil, alreadyTypedText: typed
        )), .safe)
        XCTAssertFalse(ReturnSafetyCheck.evaluate(ReturnSafetyInput(
            isOpaqueTerminal: true, userTouched: true, sameElement: true,
            selectionLength: nil, textBeforeCaret: nil, alreadyTypedText: typed
        )).isSafe)
    }

    func testSmartDetachedClipboardRestOnlyVsFullAndDrainCap() {
        // Prefix intact in origin field -> rest-only with "Rest copied" / "⌘V to finish".
        let restPayload = SmartDetachedClipboard.resolve(
            alreadyTypedText: "Let's ship the release ",
            finalText: "Let's ship the release tomorrow morning.",
            originFieldText: "Notes: Let's ship the release "
        )
        XCTAssertEqual(restPayload.kind, .restOnly)
        XCTAssertEqual(restPayload.text, "tomorrow morning.")
        XCTAssertEqual(restPayload.toastTitle, "Rest copied")
        XCTAssertEqual(restPayload.toastDetail, "⌘V to finish")

        // Prefix gone or field unreadable -> full text with "Copied" / "⌘V to paste".
        let gonePayload = SmartDetachedClipboard.resolve(
            alreadyTypedText: "Let's ship the release ",
            finalText: "Let's ship the release tomorrow morning.",
            originFieldText: "Completely cleared field"
        )
        XCTAssertEqual(gonePayload.kind, .fullText)
        XCTAssertEqual(gonePayload.text, "Let's ship the release tomorrow morning.")
        XCTAssertEqual(gonePayload.toastTitle, "Copied")
        XCTAssertEqual(gonePayload.toastDetail, "⌘V to paste")

        let unreadablePayload = SmartDetachedClipboard.resolve(
            alreadyTypedText: "Let's ship the release ",
            finalText: "Let's ship the release tomorrow morning.",
            originFieldText: nil
        )
        XCTAssertEqual(unreadablePayload.kind, .fullText)
        XCTAssertEqual(unreadablePayload.toastTitle, "Copied")

        // Instant drain cadence emits zero per-character artificial delay.
        for chars in [10, 40, 120, 200] {
            XCTAssertEqual(VoicePacedCadence.drainCharDelayNanoseconds(totalChars: chars, maxDurationSeconds: 0.45), 0)
        }
    }

    // MARK: - 8. Step 4: HUD Ink Beads Layout & Accessibility Announcements

    func testHUDInkBeadsLayoutAndAccessibilityAnnouncements() {
        XCTAssertEqual(InkBeadsLayout.compute(bufferedWords: 0), .init(beadCount: 0, showOverflowBar: false))
        XCTAssertEqual(InkBeadsLayout.compute(bufferedWords: 1), .init(beadCount: 1, showOverflowBar: false))
        XCTAssertEqual(InkBeadsLayout.compute(bufferedWords: 5), .init(beadCount: 5, showOverflowBar: false))
        XCTAssertEqual(InkBeadsLayout.compute(bufferedWords: 6), .init(beadCount: 5, showOverflowBar: true))
        XCTAssertEqual(InkBeadsLayout.compute(bufferedWords: 20), .init(beadCount: 5, showOverflowBar: true))

        XCTAssertEqual(
            HUD.accessibilityAnnouncement(for: .held(bufferedWords: 1), previous: .live),
            "Typing paused, holding 1 word"
        )
        XCTAssertEqual(
            HUD.accessibilityAnnouncement(for: .held(bufferedWords: 4), previous: .live),
            "Typing paused, holding 4 words"
        )
        XCTAssertEqual(
            HUD.accessibilityAnnouncement(for: .draining(bufferedWords: 4), previous: .held(bufferedWords: 4)),
            "Typing resumed"
        )
        XCTAssertEqual(
            HUD.accessibilityAnnouncement(for: .draining(bufferedWords: 3), previous: .parked(bufferedWords: 3)),
            "Typing resumed"
        )
        XCTAssertNil(HUD.accessibilityAnnouncement(for: .live, previous: .listening))
    }

    // MARK: - 9. Instant Chunked Unicode Posting, Burst Pacing, Boundary Spacing & Yap Bias

    func testSyntheticUnicodeTyperUTF16ChunkingASCIIEmojiAndNewlines() {
        // Empty input produces no chunks.
        XCTAssertTrue(SyntheticUnicodeTyper.utf16Chunks(for: "").isEmpty)

        // Single-word ASCII fits in 1 chunk (<= 16 UTF-16 units) with 0 inter-chunk delay.
        let singleWord = SyntheticUnicodeTyper.utf16Chunks(for: "Especially ")
        XCTAssertEqual(singleWord.count, 1)
        XCTAssertEqual(String(utf16CodeUnits: singleWord[0], count: singleWord[0].count), "Especially ")
        XCTAssertEqual(SyntheticUnicodeTyper.interChunkDelayNanoseconds(chunkCount: singleWord.count), 0)

        // Multi-word sentence splits cleanly at <= 16 UTF-16 units per chunk and round-trips verbatim.
        let sentence = "The quick brown fox jumps over the lazy dog immediately."
        let sentenceChunks = SyntheticUnicodeTyper.utf16Chunks(for: sentence)
        XCTAssertGreaterThan(sentenceChunks.count, 1)
        XCTAssertTrue(sentenceChunks.allSatisfy { $0.count <= SyntheticUnicodeTyper.maxUnicodeChunkUTF16Units })
        XCTAssertEqual(
            sentenceChunks.map { String(utf16CodeUnits: $0, count: $0.count) }.joined(),
            sentence
        )
        XCTAssertLessThanOrEqual(
            SyntheticUnicodeTyper.interChunkDelayNanoseconds(chunkCount: sentenceChunks.count),
            500_000
        )

        // Surrogate-pair emoji sitting right on the 16-unit boundary must NEVER split its surrogate pair!
        let boundaryEmoji = String(repeating: "a", count: 15) + "😀" + "b"
        let emojiChunks = SyntheticUnicodeTyper.utf16Chunks(for: boundaryEmoji, maxUnits: 16)
        XCTAssertEqual(emojiChunks.count, 2)
        XCTAssertEqual(emojiChunks[0].count, 15, "Emoji (2 UTF-16 units) must move whole to chunk 2")
        XCTAssertEqual(emojiChunks[1].count, 3)
        for chunk in emojiChunks {
            if let last = chunk.last {
                XCTAssertFalse((0xD800...0xDBFF).contains(last), "Chunk must never end on a lone high surrogate")
            }
            if let first = chunk.first {
                XCTAssertFalse((0xDC00...0xDFFF).contains(first), "Chunk must never start on a lone low surrogate")
            }
            let decoded = String(utf16CodeUnits: chunk, count: chunk.count)
            XCTAssertFalse(decoded.contains("\u{FFFD}"), "Decoded chunk must never contain replacement char")
        }
        XCTAssertEqual(
            emojiChunks.map { String(utf16CodeUnits: $0, count: $0.count) }.joined(),
            boundaryEmoji
        )

        // Multi-scalar ZWJ emoji ("👨‍👩‍👧‍👦" = 11 UTF-16 units) stays whole at default 16-unit limit,
        // and even under a tiny maxUnits=4 still never splits any UTF-16 surrogate pair.
        let zwj = "Hi 👨‍👩‍👧‍👦 🇺🇸!"
        let zwjChunks = SyntheticUnicodeTyper.utf16Chunks(for: zwj, maxUnits: 16)
        XCTAssertEqual(zwjChunks.map { String(utf16CodeUnits: $0, count: $0.count) }.joined(), zwj)
        let tightZwjChunks = SyntheticUnicodeTyper.utf16Chunks(for: zwj, maxUnits: 4)
        for chunk in tightZwjChunks {
            XCTAssertLessThanOrEqual(chunk.count, 4)
            if let last = chunk.last {
                XCTAssertFalse((0xD800...0xDBFF).contains(last))
            }
            if let first = chunk.first {
                XCTAssertFalse((0xDC00...0xDFFF).contains(first))
            }
        }
        XCTAssertEqual(tightZwjChunks.map { String(utf16CodeUnits: $0, count: $0.count) }.joined(), zwj)

        // Newlines (\n, \r, \r\n) and tabs (\t) isolate into standalone chunks for kVK_Return / kVK_Tab.
        let multiline = "Line 1\nLine 2\r\n\nTab\there"
        let multiChunks = SyntheticUnicodeTyper.utf16Chunks(for: multiline)
        XCTAssertEqual(
            multiChunks.map { String(utf16CodeUnits: $0, count: $0.count) },
            ["Line 1", "\n", "Line 2", "\n", "\n", "Tab", "\t", "here"]
        )
    }

    func testInstantBackspaceBurstPacingAndCorrectionBudget() {
        // Small deletion bursts (<= 8 backspaces) post with 0 sleep.
        for count in 0...8 {
            XCTAssertEqual(SyntheticUnicodeTyper.backspaceDelayNanoseconds(count: count), 0)
        }

        // Larger self-corrections (e.g. 60 or 120 chars) stay tight (250–300 µs/step) and finish <= 32 ms total!
        for count in [16, 48, 60, 120] {
            let delayNs = SyntheticUnicodeTyper.backspaceDelayNanoseconds(count: count)
            XCTAssertGreaterThanOrEqual(delayNs, SyntheticUnicodeTyper.minBackspaceDelayNanoseconds)
            XCTAssertLessThanOrEqual(delayNs, SyntheticUnicodeTyper.defaultBackspaceDelayNanoseconds)
            let totalMs = Double(delayNs * UInt64(count) + SyntheticUnicodeTyper.postBackspaceBarrierNanoseconds) / 1_000_000.0
            XCTAssertLessThanOrEqual(totalMs, 33.0, "\(count)-char correction burst must finish in <= 33 ms")
        }
    }

    func testConsecutiveTakeLeadingSpaceAndReconciliation() {
        // Exact screenshot repro: Take 1 ended with "actual typing." (no trailing space), Take 2 starts with "Especially".
        XCTAssertTrue(LiveTypingBoundarySpacing.needsLeadingSpace(beforeCaret: "actual typing.", nextText: "Especially"))
        XCTAssertTrue(LiveTypingBoundarySpacing.needsLeadingSpace(beforeCaret: "word", nextText: "next"))
        XCTAssertTrue(LiveTypingBoundarySpacing.needsLeadingSpace(beforeCaret: "behind,", nextText: "especially"))

        // Never inserts a space after whitespace, empty field, or opening brackets/quotes, or before punctuation.
        XCTAssertFalse(LiveTypingBoundarySpacing.needsLeadingSpace(beforeCaret: nil, nextText: "Especially"))
        XCTAssertFalse(LiveTypingBoundarySpacing.needsLeadingSpace(beforeCaret: "", nextText: "Especially"))
        XCTAssertFalse(LiveTypingBoundarySpacing.needsLeadingSpace(beforeCaret: "actual typing. ", nextText: "Especially"))
        XCTAssertFalse(LiveTypingBoundarySpacing.needsLeadingSpace(beforeCaret: "line\n", nextText: "Especially"))
        for opener in ["(", "[", "{", "\"", "'", "“", "‘"] {
            XCTAssertFalse(
                LiveTypingBoundarySpacing.needsLeadingSpace(beforeCaret: opener, nextText: "Especially"),
                "Must not insert space after opening delimiter \(opener)"
            )
        }
        for punct in [".", ",", "?", "!", ";", ":"] {
            XCTAssertFalse(
                LiveTypingBoundarySpacing.needsLeadingSpace(beforeCaret: "hello", nextText: punct),
                "Must not insert space before punctuation \(punct)"
            )
        }

        // Reconciling finalPasteText preserves the auto-inserted leading space so KeyUpSuffixDiff
        // never backspaces it away or drifts, whether or not fitIntoContext already added " ".
        let alreadyTyped = " Especially when something gets corrected"
        let withoutSpace = LiveTypingBoundarySpacing.reconcileTargetText(
            finalPasteText: "Especially when something gets corrected.",
            didInsertLeadingSpace: true
        )
        XCTAssertEqual(withoutSpace, " Especially when something gets corrected.")
        let patch1 = KeyUpSuffixDiff.compute(alreadyTyped: alreadyTyped, finalText: withoutSpace)
        XCTAssertEqual(patch1.backspaceCount, 0)
        XCTAssertEqual(patch1.textToInsert, ".")
        XCTAssertEqual(
            "actual typing." + String(alreadyTyped.dropLast(patch1.backspaceCount)) + patch1.textToInsert,
            "actual typing. Especially when something gets corrected."
        )

        let withSpace = LiveTypingBoundarySpacing.reconcileTargetText(
            finalPasteText: " Especially when something gets corrected.",
            didInsertLeadingSpace: true
        )
        XCTAssertEqual(withSpace, " Especially when something gets corrected.")
    }

    func testPunctuationSpacingNeverDropsSpaceDuringReconciliation() {
        // Exact screenshot regression: "Bob did not put a space. behind" vs "Bob did not put a space behind, especially here."
        let alreadyNoSpace = "Bob did not put a space. behind"
        let finalText = "Bob did not put a space behind, especially here."

        let normalPatch = KeyUpSuffixDiff.compute(
            alreadyTyped: alreadyNoSpace,
            finalText: finalText,
            allowBackspaces: true
        )
        let normalApplied = String(alreadyNoSpace.dropLast(normalPatch.backspaceCount)) + normalPatch.textToInsert
        XCTAssertEqual(normalApplied, finalText)
        XCTAssertFalse(normalApplied.contains("behind,especially"))

        let touchedPatch = KeyUpSuffixDiff.compute(
            alreadyTyped: alreadyNoSpace,
            finalText: finalText,
            allowBackspaces: false
        )
        XCTAssertEqual(touchedPatch.backspaceCount, 0)
        let touchedApplied = alreadyNoSpace + touchedPatch.textToInsert
        XCTAssertEqual(touchedApplied, "Bob did not put a space. behind, especially here.")
        XCTAssertFalse(touchedApplied.contains("behind,especially"))

        // Variant with trailing space on alreadyTyped (standard live word emission).
        let alreadyWithSpace = "Bob did not put a space. behind "
        let normalWithSpace = KeyUpSuffixDiff.compute(
            alreadyTyped: alreadyWithSpace,
            finalText: finalText,
            allowBackspaces: true
        )
        XCTAssertEqual(
            String(alreadyWithSpace.dropLast(normalWithSpace.backspaceCount)) + normalWithSpace.textToInsert,
            finalText
        )

        let touchedWithSpace = KeyUpSuffixDiff.compute(
            alreadyTyped: alreadyWithSpace,
            finalText: finalText,
            allowBackspaces: false
        )
        XCTAssertEqual(touchedWithSpace.backspaceCount, 0)
        let touchedSpaceApplied = alreadyWithSpace + touchedWithSpace.textToInsert
        XCTAssertEqual(touchedSpaceApplied, "Bob did not put a space. behind especially here.")
        XCTAssertFalse(touchedSpaceApplied.contains("behind,especially"))
        XCTAssertFalse(touchedSpaceApplied.contains("behindespecially"))

        // Long paragraph triggering computeAnchoredTailPatch also preserves spacing after comma.
        let longPrefixAlready = "earlier today we noticed something interesting about typing and then Bob did not put a space. behind"
        let longPrefixFinal = "Earlier today, we noticed something interesting about typing and then Bob did not put a space behind, especially here."
        let anchoredPatch = KeyUpSuffixDiff.compute(
            alreadyTyped: longPrefixAlready,
            finalText: longPrefixFinal,
            allowBackspaces: true
        )
        let anchoredApplied = String(longPrefixAlready.dropLast(anchoredPatch.backspaceCount)) + anchoredPatch.textToInsert
        XCTAssertFalse(anchoredApplied.contains("behind,especially"))
        XCTAssertFalse(anchoredApplied.contains("behindespecially"))
        XCTAssertTrue(anchoredApplied.hasSuffix("especially here."))
    }

    func testBuiltInYapVocabularyBiasAlwaysIncluded() {
        // Built-in "Yap" term is included even with empty screen text and empty user vocabulary.
        let emptyTerms = Vocabulary.terms(in: [])
        XCTAssertTrue(emptyTerms.contains("Yap"), "Built-in 'Yap' bias term must always be included")

        // User `always` terms and screen-frequency ranking stay first; "Yap" is appended without disturbing order.
        let ranked = Vocabulary.terms(in: ["Vercel Vercel Supabase"], always: ["FluidAudio"])
        XCTAssertEqual(Array(ranked.prefix(3)), ["FluidAudio", "Vercel", "Supabase"])
        XCTAssertTrue(ranked.contains("Yap"))

        // Case-insensitive deduplication when user already configured "yap".
        let userConfigured = Vocabulary.terms(in: ["Vercel"], always: ["yap"])
        XCTAssertEqual(userConfigured.filter { $0.caseInsensitiveCompare("Yap") == .orderedSame }.count, 1)

        // Even on dense screens exceeding maxTerms (100), "Yap" still fits inside the cap.
        let denseScreen = (0..<140).map { "ZorblaxTerm\($0)" }.joined(separator: " ")
        let denseTerms = Vocabulary.terms(in: [denseScreen])
        XCTAssertLessThanOrEqual(denseTerms.count, Vocabulary.maxTerms)
        XCTAssertTrue(denseTerms.contains("Yap"))

        // ScreenVocabulary exposes "Yap" in `.terms` for ASR biasing without falsely claiming it was visible on screen.
        let screen = ScreenVocabulary(texts: ["Vercel deploy running"], always: [])
        XCTAssertTrue(screen.terms.contains("Yap"))
        XCTAssertFalse(screen.visibleTerms.contains("yap"))
    }

    // MARK: - 14. Single-Paragraph Polish Reconciliation, Streaming Filler Holdback, Sudo Repair & Unasked Quote Guard

    func testKeyUpDiffSingleParagraphPolishReconcilesExact97CharDictationAndProtectsParagraphsAndUserEdits() {
        // Exact 97-char live dictation regression where first edit was at char 14 (`", "` -> `" for "`,
        // 83+ chars back) and Gemma 4 E2B cleaned `"uh tr"`, `"pass key"`, `"I will like"`, and `"pseudo"`.
        let already = "If it asks you, pseudo access, you can just uh tr use pass key and I will like put my fingerprint."
        let polished = "If it asks you for sudo access, you can just use a passkey and I will put my fingerprint."

        let patch = KeyUpSuffixDiff.compute(alreadyTyped: already, finalText: polished)
        XCTAssertFalse(patch.preservedEarlyParagraph, "Single-paragraph polish must reconcile cleanly instead of dropping edits")
        XCTAssertGreaterThan(patch.backspaceCount, KeyUpSuffixDiff.defaultMaxSafeBackspaces)
        XCTAssertLessThanOrEqual(patch.backspaceCount, KeyUpSuffixDiff.maxSingleParagraphPolishBackspaces)
        let reconciled = String(already.dropLast(patch.backspaceCount)) + patch.textToInsert
        XCTAssertEqual(reconciled, polished)

        // Multi-paragraph (`\n`) protection MUST remain 100% intact.
        let multiAlready = "First paragraph stays put.\nIf it asks you, pseudo access, you can just uh tr use pass key and I will like put my fingerprint."
        let multiFinal = "First paragraph stays put!\nIf it asks you for sudo access, you can just use a passkey and I will put my fingerprint."
        let multiPatch = KeyUpSuffixDiff.compute(alreadyTyped: multiAlready, finalText: multiFinal)
        XCTAssertTrue(multiPatch.preservedEarlyParagraph, "Must never delete across newline paragraph boundaries")
        XCTAssertLessThanOrEqual(multiPatch.backspaceCount, KeyUpSuffixDiff.defaultMaxSafeBackspaces)

        // Manual user edits (`allowBackspaces == false`) MUST remain 100% protected (zero backspaces).
        let touchedPatch = KeyUpSuffixDiff.compute(alreadyTyped: already, finalText: polished, allowBackspaces: false)
        XCTAssertEqual(touchedPatch.backspaceCount, 0)
    }

    func testConsensusSuppressesAndHoldsBackBareFillersAndTruncatedConsonantFragments() {
        var consensus = StablePrefixConsensus(stabilityLag: 1, pauseFlushSilenceSeconds: 0.45)

        // Pass 1 & 2: bare filler "uh" and truncated fragment "tr" sit at the tail — must NOT emit!
        XCTAssertEqual(consensus.ingest(hypothesis: "you can just uh tr", trailingSilenceSeconds: 0.0), [])
        XCTAssertEqual(
            consensus.ingest(hypothesis: "you can just uh tr", trailingSilenceSeconds: 0.15),
            ["you", "can", "just"]
        )
        // Even on pause flush, trailing "uh" and "tr" must be held back, never typed into the field!
        XCTAssertEqual(consensus.ingest(hypothesis: "you can just uh tr", trailingSilenceSeconds: 0.50), [])
        XCTAssertEqual(consensus.emittedWords, ["you", "can", "just"])

        // Next update: ASR keeps "uh tr" in history and moves on to "use pass key" -> emits "use" cleanly, skipping "uh" and "tr".
        XCTAssertEqual(consensus.ingest(hypothesis: "you can just uh tr use pass", trailingSilenceSeconds: 0.0), [])
        XCTAssertEqual(
            consensus.ingest(hypothesis: "you can just uh tr use pass", trailingSilenceSeconds: 0.0),
            ["use"]
        )
        // First sighting of "key" confirms "pass" (lag=1); second identical paused pass flushes "key".
        XCTAssertEqual(
            consensus.ingest(hypothesis: "you can just uh tr use pass key", trailingSilenceSeconds: 0.50),
            ["pass"]
        )
        XCTAssertEqual(
            consensus.ingest(hypothesis: "you can just uh tr use pass key", trailingSilenceSeconds: 0.65),
            ["key"]
        )
        XCTAssertEqual(consensus.emittedWords, ["you", "can", "just", "use", "pass", "key"])
        XCTAssertFalse(consensus.emittedWords.contains("uh"))
        XCTAssertFalse(consensus.emittedWords.contains("tr"))

        // Also verify anchoring when ASR drops "uh tr" mid-stream on a later pass (zero duplicates!).
        var droppedConsensus = StablePrefixConsensus(stabilityLag: 1, pauseFlushSilenceSeconds: 0.45)
        XCTAssertEqual(droppedConsensus.ingest(hypothesis: "you can just uh tr", trailingSilenceSeconds: 0.0), [])
        XCTAssertEqual(
            droppedConsensus.ingest(hypothesis: "you can just uh tr", trailingSilenceSeconds: 0.10),
            ["you", "can", "just"]
        )
        XCTAssertEqual(droppedConsensus.ingest(hypothesis: "you can just use passkey", trailingSilenceSeconds: 0.0), [])
        XCTAssertEqual(
            droppedConsensus.ingest(hypothesis: "you can just use passkey", trailingSilenceSeconds: 0.0),
            ["use"]
        )
        XCTAssertEqual(
            droppedConsensus.ingest(hypothesis: "you can just use passkey", trailingSilenceSeconds: 0.50),
            ["passkey"]
        )
        XCTAssertEqual(droppedConsensus.emittedWords, ["you", "can", "just", "use", "passkey"])

        // Leading filler + consonant fragment ("um", "st", "sh", "pr") never block anchoring,
        // while uppercase acronyms like "PR" emit normally!
        var acronymConsensus = StablePrefixConsensus(stabilityLag: 1, pauseFlushSilenceSeconds: 0.45)
        XCTAssertEqual(acronymConsensus.ingest(hypothesis: "um open the PR now", trailingSilenceSeconds: 0.0), [])
        XCTAssertEqual(
            acronymConsensus.ingest(hypothesis: "um open the PR now", trailingSilenceSeconds: 0.0),
            ["open", "the", "PR"]
        )
        XCTAssertEqual(
            acronymConsensus.ingest(hypothesis: "um open the PR now", trailingSilenceSeconds: 0.50),
            ["now"]
        )
        XCTAssertEqual(acronymConsensus.emittedWords, ["open", "the", "PR", "now"])
    }

    func testSudoHomophoneRepairAndDeveloperAppVocabularyBias() {
        // Deterministic tech-phrase repairs (preserving capitalization).
        XCTAssertEqual(
            Formatter.format("If it asks you, pseudo access, you can just use passkey."),
            "If it asks you, sudo access, you can just use passkey."
        )
        XCTAssertEqual(Formatter.repairTechHomophones("Enter your pseudo password."), "Enter your sudo password.")
        XCTAssertEqual(Formatter.repairTechHomophones("Pseudo command failed."), "Sudo command failed.")
        XCTAssertEqual(Formatter.repairTechHomophones("Switch to pseudo mode."), "Switch to sudo mode.")
        XCTAssertEqual(Formatter.repairTechHomophones("Needs pseudo privileges and pseudo permission."), "Needs sudo privileges and sudo permission.")
        XCTAssertEqual(Formatter.repairTechHomophones("run pseudo apt update"), "run sudo apt update")
        XCTAssertEqual(Formatter.repairTechHomophones("with pseudo make install"), "with sudo make install")
        XCTAssertEqual(Formatter.repairTechHomophones("run pseudo "), "run sudo ")
        XCTAssertEqual(Formatter.repairTechHomophones("with pseudo "), "with sudo ")
        XCTAssertEqual(Formatter.repairTechHomophones("PSEUDO access"), "SUDO access")

        // Never touch genuine pseudocode / pseudo-code / pseudo random / pseudonym.
        XCTAssertEqual(Formatter.repairTechHomophones("Write pseudocode first."), "Write pseudocode first.")
        XCTAssertEqual(Formatter.repairTechHomophones("Draft the pseudo-code with pseudo-random seeds."), "Draft the pseudo-code with pseudo-random seeds.")
        XCTAssertEqual(Formatter.repairTechHomophones("Generate with pseudo random numbers."), "Generate with pseudo random numbers.")
        XCTAssertEqual(Formatter.repairTechHomophones("She used a pseudonym."), "She used a pseudonym.")

        // Dev/terminal/coding apps automatically include "sudo" alongside "Yap" in built-in bias terms.
        for devBundleID in [
            "com.t3tools.t3code",
            "com.todesktop.230313mzl4w4u92",
            "com.microsoft.VSCode",
            "com.apple.Terminal",
            "com.googlecode.iterm2",
            "com.mitchellh.ghostty",
            "com.apple.dt.Xcode",
            "dev.warp.Warp-Stable",
            "dev.zed.Zed",
        ] {
            let terms = Vocabulary.terms(in: [], bundleIdentifier: devBundleID)
            XCTAssertTrue(terms.contains("Yap"), "Expected Yap in \(devBundleID)")
            XCTAssertTrue(terms.contains("sudo"), "Expected sudo bias in \(devBundleID)")
        }

        // Non-developer apps keep "Yap" without injecting "sudo".
        let mailTerms = Vocabulary.terms(in: [], bundleIdentifier: "com.apple.mail")
        XCTAssertTrue(mailTerms.contains("Yap"))
        XCTAssertFalse(mailTerms.contains("sudo"))
    }

    func testDictationRewriterStripsUnaskedTermQuotesWhilePreservingExplicitQuotes() {
        // Exact Gemma 4 E2B regression: `use pass key` -> `use "passkey"` (input contains "asks", NOT "asked").
        let raw = "If it asks you for sudo access, you can just use pass key and I will put my fingerprint."
        let quotedOut = "If it asks you for sudo access, you can just use \"passkey\" and I will put my fingerprint."
        XCTAssertEqual(
            DictationRewriter.stripDelimiters(quotedOut, original: raw),
            "If it asks you for sudo access, you can just use passkey and I will put my fingerprint."
        )

        // Curly quotes around 2-word term are also stripped when unasked.
        XCTAssertEqual(
            DictationRewriter.stripUnaskedTermQuotes("Use “pass key” here.", original: "use pass key here"),
            "Use pass key here."
        )

        // Explicit quote cues (`said`, `asked`, `replied`, `quote`, `in quotes`) preserve quotation marks.
        XCTAssertEqual(
            DictationRewriter.stripUnaskedTermQuotes("She said \"passkey\" twice.", original: "she said passkey twice"),
            "She said \"passkey\" twice."
        )
        XCTAssertEqual(
            DictationRewriter.stripUnaskedTermQuotes("Put \"passkey\" in quotes.", original: "put passkey in quotes"),
            "Put \"passkey\" in quotes."
        )
        // Quotes already present in raw input are preserved.
        XCTAssertEqual(
            DictationRewriter.stripUnaskedTermQuotes("Use \"passkey\" here.", original: "use \"passkey\" here"),
            "Use \"passkey\" here."
        )
    }

    func testKeyUpAnchoredTailPatchNeverDuplicatesClauseOnStopwordTail() {
        // Exact v0.1.48 live telemetry repro:
        // `alreadyTyped` ended with trailing stopword `"and"` after `"it didn't correct my mistakes"`,
        // and `finalText` had an earlier `"and"` before `"it didn't correct my mistakes"`!
        let shortAlready = "The above thing also I like spoke using dictation and it didn't correct my mistakes and"
        let shortFinal = "The above thing, I spoke using dictation, and it didn't correct my mistakes. Check what happened."

        let shortPatch = KeyUpSuffixDiff.compute(alreadyTyped: shortAlready, finalText: shortFinal)
        let shortReconciled = String(shortAlready.dropLast(shortPatch.backspaceCount)) + shortPatch.textToInsert
        XCTAssertEqual(shortReconciled, shortFinal)
        XCTAssertEqual(
            shortReconciled.components(separatedBy: "it didn't correct my mistakes").count - 1,
            1,
            "Clause must never be duplicated: \(shortReconciled)"
        )

        // Long multi-sentence take (> 240 chars so single-paragraph polish cap is exceeded and
        // `computeAnchoredTailPatch` MUST run directly!).
        let longPrefix = "First I tested the dictation pipeline across several apps including Notes, Slack, and Xcode to check whether live typing stays accurate while speaking fast. "
        let longAlready = longPrefix + "The above thing also I like spoke using dictation and it didn't correct my mistakes and"
        let longFinal = longPrefix + "The above thing, I spoke using dictation, and it didn't correct my mistakes. Check what happened."
        XCTAssertGreaterThan(longAlready.count, KeyUpSuffixDiff.maxSingleParagraphPolishBackspaces)

        // Force an early diff at index 0 (> 240 chars back) so `compute` MUST go through `computeAnchoredTailPatch`.
        let longAlreadyLower = "first" + longAlready.dropFirst(5)
        let anchoredPatch = KeyUpSuffixDiff.compute(alreadyTyped: longAlreadyLower, finalText: longFinal)
        XCTAssertTrue(anchoredPatch.preservedEarlyParagraph)
        let anchoredReconciled = String(longAlreadyLower.dropLast(anchoredPatch.backspaceCount)) + anchoredPatch.textToInsert
        XCTAssertTrue(
            anchoredReconciled.hasSuffix("it didn't correct my mistakes. Check what happened."),
            "Expected clean tail reconciliation, got: \(anchoredReconciled)"
        )
        XCTAssertEqual(
            anchoredReconciled.components(separatedBy: "it didn't correct my mistakes").count - 1,
            1,
            "computeAnchoredTailPatch must NEVER duplicate clause via single-word 'and' anchor: \(anchoredReconciled)"
        )

        // Multi-sentence take with paragraph break (\n) also bypasses 1d polish and hits `computeAnchoredTailPatch`.
        let multiParaAlready = "First paragraph here.\n" + shortAlready
        let multiParaFinal = "First paragraph here.\n" + shortFinal
        let multiParaPatch = KeyUpSuffixDiff.compute(alreadyTyped: multiParaAlready, finalText: multiParaFinal)
        let multiParaReconciled = String(multiParaAlready.dropLast(multiParaPatch.backspaceCount)) + multiParaPatch.textToInsert
        XCTAssertTrue(multiParaReconciled.hasSuffix("it didn't correct my mistakes. Check what happened."))
        XCTAssertEqual(
            multiParaReconciled.components(separatedBy: "it didn't correct my mistakes").count - 1,
            1,
            "Multi-paragraph anchored tail patch must produce zero duplicated clauses: \(multiParaReconciled)"
        )

        // Single-word stopword anchor must never falsely match an earlier occurrence in `extractUntypedRest`.
        let rest = SmartDetachedClipboard.extractUntypedRest(
            alreadyTyped: "We ran tests and checked logs and",
            finalText: "We ran tests and checked logs. Ship it now."
        )
        if let rest {
            XCTAssertFalse(
                rest.lowercased().contains("checked logs"),
                "extractUntypedRest must never duplicate pre-tail clause: \(rest)"
            )
        }
    }
}
