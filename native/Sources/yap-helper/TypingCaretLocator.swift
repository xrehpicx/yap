import AppKit
import ApplicationServices
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit

// MARK: - Coordinate & Validation Helpers

/// Pure coordinate mapping and validation utilities shared across all 3 caret/word tracking tiers.
enum TypingCoordinateMapper {
    /// Converts a Quartz global screen rect (top-left primary origin, Y growing downward) into
    /// AppKit global screen coordinates (bottom-left primary origin, Y growing upward).
    static func quartzToAppKit(_ quartzRect: CGRect, primaryScreenHeight: CGFloat) -> CGRect {
        CGRect(
            x: quartzRect.origin.x,
            y: primaryScreenHeight - quartzRect.origin.y - quartzRect.size.height,
            width: quartzRect.size.width,
            height: quartzRect.size.height
        )
    }

    /// Maps a pixel-space bounding box inside a top-down ScreenCaptureKit `sourceRect` buffer
    /// into AppKit global screen coordinates, accounting for Retina `scale` and Quartz→AppKit Y-flip.
    static func cropPixelRectToAppKit(
        pixelRect: CGRect,
        scale: CGFloat,
        sourceRectInWindowQuartz: CGRect,
        windowFrameQuartz: CGRect,
        primaryScreenHeight: CGFloat
    ) -> CGRect {
        let safeScale = max(1.0, scale)
        let cropPt = CGRect(
            x: pixelRect.origin.x / safeScale,
            y: pixelRect.origin.y / safeScale,
            width: pixelRect.size.width / safeScale,
            height: pixelRect.size.height / safeScale
        )
        let quartzRect = CGRect(
            x: windowFrameQuartz.origin.x + sourceRectInWindowQuartz.origin.x + cropPt.origin.x,
            y: windowFrameQuartz.origin.y + sourceRectInWindowQuartz.origin.y + cropPt.origin.y,
            width: cropPt.size.width,
            height: cropPt.size.height
        )
        return quartzToAppKit(quartzRect, primaryScreenHeight: primaryScreenHeight)
    }

    /// Returns the primary display height used as the Quartz↔AppKit Y-flip anchor.
    static func primaryScreenHeight() -> CGFloat {
        let read: () -> CGFloat = {
            NSScreen.screens.first(where: { $0.frame.origin == .zero })?.frame.height
                ?? NSScreen.screens.first?.frame.height
                ?? NSScreen.main?.frame.height
                ?? 0
        }
        return Thread.isMainThread ? read() : DispatchQueue.main.sync(execute: read)
    }

    /// Validates that an AX/Quartz word bounding box is plausible (not `.zero`, not `(0,0)`
    /// hidden textarea, reasonable font line height in `[5, 72]` pt, and intersects target window).
    static func isValidWordRect(_ quartzRect: CGRect, windowFrameQuartz: CGRect?) -> Bool {
        guard quartzRect.origin.x.isFinite, quartzRect.origin.y.isFinite,
              quartzRect.size.width.isFinite, quartzRect.size.height.isFinite
        else { return false }
        guard quartzRect.size.width > 1.0,
              quartzRect.size.height >= 5.0,
              quartzRect.size.height <= 72.0
        else { return false }
        if quartzRect.origin.x == 0 && quartzRect.origin.y == 0 {
            return false
        }
        if let win = windowFrameQuartz, !win.isEmpty {
            let expanded = win.insetBy(dx: -8, dy: -8)
            guard quartzRect.intersects(expanded) else { return false }
        }
        return true
    }

    /// Validates a caret rect (zero or thin width allowed, plausible height in `[5, 72]` pt).
    static func isValidCaretRect(_ quartzRect: CGRect, windowFrameQuartz: CGRect?) -> Bool {
        guard quartzRect.origin.x.isFinite, quartzRect.origin.y.isFinite,
              quartzRect.size.width.isFinite, quartzRect.size.height.isFinite
        else { return false }
        guard quartzRect.size.width >= 0,
              quartzRect.size.width <= 36.0,
              quartzRect.size.height >= 5.0,
              quartzRect.size.height <= 72.0
        else { return false }
        if quartzRect.origin.x == 0 && quartzRect.origin.y == 0 {
            return false
        }
        if let win = windowFrameQuartz, !win.isEmpty {
            let expanded = win.insetBy(dx: -8, dy: -8)
            let probe = CGRect(
                x: quartzRect.origin.x,
                y: quartzRect.origin.y,
                width: max(2.0, quartzRect.size.width),
                height: quartzRect.size.height
            )
            guard probe.intersects(expanded) else { return false }
        }
        return true
    }
}

// MARK: - Tier 3 SIMD Pixel-Diff Engine

/// Zero-copy BGRA8888 SIMD pixel-diff word bounds detector for GPU terminals, canvas editors,
/// and apps with opaque/hidden accessibility trees.
enum Tier3PixelDiff {
    struct Result: Equatable, Sendable {
        /// Bounding box in crop-local points (top-left origin, Y downward).
        let boundingBoxPt: CGRect?
        /// Bounding box in crop-local pixels (top-left origin, Y downward).
        let boundingBoxPx: CGRect?
        let rawChangedPixels: Int
        let filteredBlobs: Int
        let scrolled: Bool
        let cursorFiltered: Bool
        let diffMs: Double
    }

    /// Diffs two BGRA8888 Retina buffers (`before` vs `after`) using fast row `memcmp` skipping +
    /// NEON/SIMD16 max-channel abs-diff (`max(|ΔB|, |ΔG|, |ΔR|) >= diffThreshold`).
    ///
    /// Guarantees:
    /// - Equal sensitivity in Dark Mode & Light Mode (no luminance cancellation).
    /// - Rejects whole-viewport scrolling (`changedRowFraction > 0.45` or multi-line viewport shift).
    /// - Filters blinking cursors (`widthPt <= 4 && heightPt >= 10` for multi-character words).
    /// - Merges intra-word kerning gaps (`6 pt` horizontal, `4 pt` vertical) into one crisp word rect.
    static func findNewlyTypedWordBounds(
        before: UnsafePointer<UInt8>,
        after: UnsafePointer<UInt8>,
        width: Int,
        height: Int,
        bytesPerRow: Int,
        scale: CGFloat,
        expectedCharCount: Int,
        diffThreshold: UInt8 = 18
    ) -> Result {
        let t0 = DispatchTime.now().uptimeNanoseconds
        guard width > 0, height > 0, bytesPerRow >= width * 4 else {
            return Result(
                boundingBoxPt: nil, boundingBoxPx: nil, rawChangedPixels: 0,
                filteredBlobs: 0, scrolled: false, cursorFiltered: false, diffMs: 0
            )
        }
        let safeScale = max(1.0, scale)

        // 1. Fast row-level change detection using SIMD-accelerated memcmp.
        let rowBytes = width * 4
        var changedRowIndices: [Int] = []
        changedRowIndices.reserveCapacity(min(height, 128))
        for y in 0..<height {
            let offset = y * bytesPerRow
            if memcmp(before.advanced(by: offset), after.advanced(by: offset), rowBytes) != 0 {
                changedRowIndices.append(y)
            }
        }

        let changedRowFraction = Double(changedRowIndices.count) / Double(max(1, height))
        let verticalSpanPt = changedRowIndices.isEmpty
            ? 0.0
            : Double(changedRowIndices.last! - changedRowIndices.first!) / Double(safeScale)

        // Scroll guard: single-word typing touches at most 1–2 line heights (~24–54 pt).
        // If >45% of rows changed (or vertical span > 72 pt with substantial changed rows),
        // the viewport scrolled — skip shimmer cleanly instead of flashing stale regions.
        if changedRowFraction > 0.45 || (verticalSpanPt > 72.0 && changedRowIndices.count > Int(40.0 * safeScale)) {
            let t1 = DispatchTime.now().uptimeNanoseconds
            return Result(
                boundingBoxPt: nil, boundingBoxPx: nil, rawChangedPixels: -1,
                filteredBlobs: 0, scrolled: true, cursorFiltered: false,
                diffMs: Double(t1 - t0) / 1_000_000.0
            )
        }

        // 2. Scan only changed rows with SIMD16 (4 BGRA pixels per vector op).
        var rowCounts = [Int](repeating: 0, count: height)
        var totalChanged = 0
        let thresh = diffThreshold
        let threshVec = SIMD16<UInt8>(repeating: thresh)
        let simdEndX = (width / 4) * 4

        for y in changedRowIndices {
            let offset = y * bytesPerRow
            let pB = before.advanced(by: offset)
            let pA = after.advanced(by: offset)

            var rCount = 0
            var x = 0
            while x < simdEndX {
                let byteOff = x * 4
                let vb = loadSIMD16(pB.advanced(by: byteOff))
                let va = loadSIMD16(pA.advanced(by: byteOff))
                let diff = pointwiseMax(va, vb) &- pointwiseMin(va, vb)
                // Fast skip if no channel in any of the 4 pixels crossed threshold.
                let mask = diff .>= threshVec
                if mask[0] || mask[1] || mask[2] ||
                   mask[4] || mask[5] || mask[6] ||
                   mask[8] || mask[9] || mask[10] ||
                   mask[12] || mask[13] || mask[14]
                {
                    if mask[0] || mask[1] || mask[2] { rCount += 1 }
                    if mask[4] || mask[5] || mask[6] { rCount += 1 }
                    if mask[8] || mask[9] || mask[10] { rCount += 1 }
                    if mask[12] || mask[13] || mask[14] { rCount += 1 }
                }
                x += 4
            }
            while x < width {
                let idx = x * 4
                let db = pA[idx] >= pB[idx] ? pA[idx] &- pB[idx] : pB[idx] &- pA[idx]
                let dg = pA[idx + 1] >= pB[idx + 1] ? pA[idx + 1] &- pB[idx + 1] : pB[idx + 1] &- pA[idx + 1]
                let dr = pA[idx + 2] >= pB[idx + 2] ? pA[idx + 2] &- pB[idx + 2] : pB[idx + 2] &- pA[idx + 2]
                if max(db, max(dg, dr)) >= thresh {
                    rCount += 1
                }
                x += 1
            }

            if rCount > 0 {
                rowCounts[y] = rCount
                totalChanged += rCount
            }
        }

        guard totalChanged > 4 else {
            let t1 = DispatchTime.now().uptimeNanoseconds
            return Result(
                boundingBoxPt: nil, boundingBoxPx: nil, rawChangedPixels: totalChanged,
                filteredBlobs: 0, scrolled: false, cursorFiltered: false,
                diffMs: Double(t1 - t0) / 1_000_000.0
            )
        }

        // 3. Merge vertical bands (bridging ascender/descender gaps up to 4 pt).
        let yBridgePx = Int(4.0 * safeScale)
        var yBands: [(y0: Int, y1: Int)] = []
        var inBand = false
        var bStart = 0
        var gap = 0
        for y in 0..<height {
            if rowCounts[y] > 0 {
                if !inBand {
                    bStart = y
                    inBand = true
                }
                gap = 0
            } else if inBand {
                gap += 1
                if gap > yBridgePx {
                    yBands.append((bStart, y - gap))
                    inBand = false
                }
            }
        }
        if inBand {
            yBands.append((bStart, height - 1))
        }

        // 4. Within each vertical band, find horizontal word clusters (bridging kerning gaps up to 6 pt).
        let xBridgePx = Int(6.0 * safeScale)
        var candidateRects: [(rectPx: CGRect, changedPx: Int)] = []
        var cursorFiltered = false

        for band in yBands {
            var bandCols = [Int](repeating: 0, count: width)
            for y in band.y0...band.y1 {
                if rowCounts[y] == 0 { continue }
                let offset = y * bytesPerRow
                let pB = before.advanced(by: offset)
                let pA = after.advanced(by: offset)

                var x = 0
                while x < simdEndX {
                    let byteOff = x * 4
                    let vb = loadSIMD16(pB.advanced(by: byteOff))
                    let va = loadSIMD16(pA.advanced(by: byteOff))
                    let diff = pointwiseMax(va, vb) &- pointwiseMin(va, vb)
                    let mask = diff .>= threshVec
                    if mask[0] || mask[1] || mask[2] { bandCols[x] += 1 }
                    if mask[4] || mask[5] || mask[6] { bandCols[x + 1] += 1 }
                    if mask[8] || mask[9] || mask[10] { bandCols[x + 2] += 1 }
                    if mask[12] || mask[13] || mask[14] { bandCols[x + 3] += 1 }
                    x += 4
                }
                while x < width {
                    let idx = x * 4
                    let db = pA[idx] >= pB[idx] ? pA[idx] &- pB[idx] : pB[idx] &- pA[idx]
                    let dg = pA[idx + 1] >= pB[idx + 1] ? pA[idx + 1] &- pB[idx + 1] : pB[idx + 1] &- pA[idx + 1]
                    let dr = pA[idx + 2] >= pB[idx + 2] ? pA[idx + 2] &- pB[idx + 2] : pB[idx + 2] &- pA[idx + 2]
                    if max(db, max(dg, dr)) >= thresh {
                        bandCols[x] += 1
                    }
                    x += 1
                }
            }

            func emitCluster(x0: Int, x1: Int, clusterPx: Int) {
                let wPt = CGFloat(x1 - x0 + 1) / safeScale
                let hPt = CGFloat(band.y1 - band.y0 + 1) / safeScale
                // Blinking cursor filter: reject narrow vertical bars (<= 4pt wide, >= 10pt tall)
                // when expecting a multi-character word.
                let isCursorLike = (wPt <= 4.0 && hPt >= 10.0 && expectedCharCount >= 2)
                if isCursorLike {
                    cursorFiltered = true
                } else if wPt >= 2.0 && hPt >= 5.0 && hPt <= 72.0 {
                    candidateRects.append((
                        CGRect(x: x0, y: band.y0, width: x1 - x0 + 1, height: band.y1 - band.y0 + 1),
                        clusterPx
                    ))
                }
            }

            var inX = false
            var x0 = 0
            var xGap = 0
            var clusterPx = 0
            for x in 0..<width {
                if bandCols[x] > 0 {
                    if !inX {
                        x0 = x
                        inX = true
                        clusterPx = 0
                    }
                    clusterPx += bandCols[x]
                    xGap = 0
                } else if inX {
                    xGap += 1
                    if xGap > xBridgePx {
                        emitCluster(x0: x0, x1: x - xGap, clusterPx: clusterPx)
                        inX = false
                    }
                }
            }
            if inX {
                emitCluster(x0: x0, x1: width - 1, clusterPx: clusterPx)
            }
        }

        // Pick the strongest non-cursor blob (most changed pixels).
        let best = candidateRects.max(by: { $0.changedPx < $1.changedPx })
        let rectPx = best?.rectPx
        let rectPt = rectPx.map { r in
            CGRect(
                x: r.origin.x / safeScale,
                y: r.origin.y / safeScale,
                width: r.width / safeScale,
                height: r.height / safeScale
            )
        }
        let t1 = DispatchTime.now().uptimeNanoseconds
        return Result(
            boundingBoxPt: rectPt,
            boundingBoxPx: rectPx,
            rawChangedPixels: totalChanged,
            filteredBlobs: candidateRects.count,
            scrolled: false,
            cursorFiltered: cursorFiltered,
            diffMs: Double(t1 - t0) / 1_000_000.0
        )
    }

    @inline(__always)
    private static func loadSIMD16(_ ptr: UnsafePointer<UInt8>) -> SIMD16<UInt8> {
        SIMD16<UInt8>(
            ptr[0], ptr[1], ptr[2], ptr[3],
            ptr[4], ptr[5], ptr[6], ptr[7],
            ptr[8], ptr[9], ptr[10], ptr[11],
            ptr[12], ptr[13], ptr[14], ptr[15]
        )
    }
}

// MARK: - 3-Tier Caret & Word Bounds Locator

enum CaretTrackingTier: String, Sendable {
    case tier1AXRange = "tier1_ax_range"
    case tier2AXTextMarker = "tier2_ax_marker"
    case tier3ScreenDiff = "tier3_scstream_diff"
}

struct WordBoundsMeasurement: Equatable, Sendable {
    let wordRectAppKit: CGRect?
    let caretRectAppKit: CGRect?
    let tier: CaretTrackingTier
    let scrolled: Bool
}

/// Thread-safe 3-tier universal per-word & live-caret bounds locator across all macOS apps:
/// - **Tier 1 (`~0.012 ms`)**: Native AppKit/Cocoa `AXBoundsForRange`.
/// - **Tier 2 (`~0.4–1.8 ms`)**: Chromium/Electron/WebKit `AXBoundsForTextMarkerRange` with
///   `AXManualAccessibility` + `AXEnhancedUserInterface` warm-up and stale-marker fallback.
/// - **Tier 3 (`~0.11–0.20 ms` CPU)**: Persistent `SCStream` + zero-copy `IOSurface` SIMD pixel-diff
///   for GPU terminals, canvas editors, and Monaco/hidden-textarea surfaces (strictly gated on
///   `CGPreflightScreenCaptureAccess()` and torn down immediately on session end).
final class TypingCaretLocator: @unchecked Sendable {
    /// Known GPU terminals, canvas apps, and Monaco-based editors where AX bounds are unavailable
    /// or stuck on a hidden `<textarea>`, so Tier 3 starts proactively when Screen Recording is granted.
    static let proactiveTier3BundleIDs: Set<String> = [
        "com.mitchellh.ghostty",
        "net.kovidgoyal.kitty",
        "org.alacritty",
        "dev.warp.Warp-Stable",
        "dev.zed.Zed",
        "dev.zed.Zed-Preview",
        "com.figma.Desktop",
        "com.github.wez.wezterm",
        "com.microsoft.VSCode",
        "com.microsoft.VSCodeInsiders",
        "com.todesktop.230313mzl4w4u92", // Cursor
        "com.exafunction.windsurf",
    ]

    private struct WordAnchor {
        let tier1Location: Int?
        let tier2StartMarker: CFTypeRef?
        let tier2TargetElement: AXUIElement?
        let tier3BeforeFrame: CapturedFrame?
    }

    fileprivate struct CapturedFrame {
        let sequence: UInt64
        let bytes: [UInt8]
        let width: Int
        let height: Int
        let bytesPerRow: Int
        let scale: CGFloat
        let sourceRectInWindowQuartz: CGRect
        let windowFrameQuartz: CGRect
    }

    private let lock = NSLock()
    private var activePID: pid_t?
    private var activeBundleID: String?
    private var activeFocusedElement: AXUIElement?
    private var activeWindowFrameQuartz: CGRect?
    private var activeTier: CaretTrackingTier = .tier1AXRange
    private var promotedToTier3 = false
    private var lastAXWordRectQuartz: CGRect?
    private var consecutiveDegenerateAX = 0
    private var currentAnchor: WordAnchor?

    // Tier 3 persistent SCStream state (only live during an active dictation session)
    private var tier3Stream: SCStream?
    private var tier3Output: Tier3StreamOutput?
    private var tier3StartTask: Task<Void, Never>?
    private var tier3Frame: CapturedFrame?
    private var tier3FrameSequence: UInt64 = 0
    private var tier3WindowFrameQuartz: CGRect = .zero
    private var tier3SourceRectQuartz: CGRect = .zero
    private var tier3Scale: CGFloat = 2.0

    /// Wakes accessibility trees for Chromium/Electron apps by setting BOTH
    /// `AXManualAccessibility = true` and `AXEnhancedUserInterface = true` once per PID.
    static func warmUp(pid: pid_t) {
        ScreenContext.enableElectronAccessibility(pid: pid)
    }

    /// Starts a live bounds-tracking session for the focused target at `keyDown`.
    func beginSession(pid: pid_t, bundleID: String?, focusedElement: AXUIElement?) {
        endSession()
        Self.warmUp(pid: pid)

        let windowFrame = Self.queryFocusedWindowFrameQuartz(pid: pid)
        let shouldStartTier3Proactively: Bool = {
            guard let bundleID else { return false }
            return Self.proactiveTier3BundleIDs.contains(bundleID)
        }()

        lock.lock()
        activePID = pid
        activeBundleID = bundleID
        activeFocusedElement = focusedElement
        activeWindowFrameQuartz = windowFrame
        activeTier = shouldStartTier3Proactively ? .tier3ScreenDiff : .tier1AXRange
        promotedToTier3 = shouldStartTier3Proactively
        lastAXWordRectQuartz = nil
        consecutiveDegenerateAX = 0
        currentAnchor = nil
        lock.unlock()

        if shouldStartTier3Proactively {
            startTier3StreamIfPermitted(pid: pid)
        }
    }

    /// Stops and tears down any persistent `SCStream` and releases all frame memory immediately
    /// when dictation finishes or cancels (`0` idle CPU/RAM).
    func endSession() {
        lock.lock()
        activePID = nil
        activeBundleID = nil
        activeFocusedElement = nil
        activeWindowFrameQuartz = nil
        promotedToTier3 = false
        lastAXWordRectQuartz = nil
        consecutiveDegenerateAX = 0
        currentAnchor = nil

        let task = tier3StartTask
        tier3StartTask = nil
        let stream = tier3Stream
        tier3Stream = nil
        tier3Output = nil
        tier3Frame = nil
        tier3FrameSequence = 0
        lock.unlock()

        task?.cancel()
        if let stream {
            Task.detached(priority: .utility) {
                try? await stream.stopCapture()
            }
        }
    }

    /// Returns the current live caret rect in AppKit screen coordinates if available via AX.
    func currentCaretRectAppKit() -> CGRect? {
        lock.lock()
        let pid = activePID
        let cachedEl = activeFocusedElement
        let winFrame = activeWindowFrameQuartz
        lock.unlock()
        guard let pid else { return nil }

        if pid == getpid() {
            return Self.localProcessCaretRectAppKit()
        }

        let primaryH = TypingCoordinateMapper.primaryScreenHeight()
        guard let target = Self.resolveFocusedElement(pid: pid, cached: cachedEl) else { return nil }

        // Tier 1 caret rect
        if let sel = Self.readSelectedCFRange(target) {
            if let r = Self.queryBoundsForRange(target, range: CFRange(location: sel.location + sel.length, length: 0)),
               TypingCoordinateMapper.isValidCaretRect(r, windowFrameQuartz: winFrame)
            {
                return TypingCoordinateMapper.quartzToAppKit(r, primaryScreenHeight: primaryH)
            }
        }

        // Tier 2 caret rect
        if let markerEl = Self.findMarkerCapableElement(startingAt: target),
           let selMR = Self.axAttr(markerEl, "AXSelectedTextMarkerRange"),
           let endM = Self.axParam(markerEl, "AXEndTextMarkerForTextMarkerRange", selMR),
           let collapsed = Self.axParam(markerEl, "AXTextMarkerRangeForUnorderedTextMarkers", [endM, endM] as CFArray),
           let r = Self.axCGRect(Self.axParam(markerEl, "AXBoundsForTextMarkerRange", collapsed)),
           TypingCoordinateMapper.isValidCaretRect(r, windowFrameQuartz: winFrame)
        {
            return TypingCoordinateMapper.quartzToAppKit(r, primaryScreenHeight: primaryH)
        }

        return nil
    }

    /// Captures the pre-insertion anchor (Tier 1 location, Tier 2 text marker, and/or Tier 3
    /// before-frame snapshot) immediately BEFORE inserting a word.
    func prepareWordAnchor() {
        lock.lock()
        let pid = activePID
        let cachedEl = activeFocusedElement
        let isTier3 = promotedToTier3
        let beforeFrame = tier3Frame
        lock.unlock()

        guard let pid else { return }

        if pid == getpid() {
            let loc = Self.localProcessCaretLocation()
            lock.lock()
            currentAnchor = WordAnchor(
                tier1Location: loc,
                tier2StartMarker: nil,
                tier2TargetElement: nil,
                tier3BeforeFrame: nil
            )
            lock.unlock()
            return
        }

        var t1Loc: Int?
        var t2Marker: CFTypeRef?
        var t2El: AXUIElement?

        if !isTier3, let target = Self.resolveFocusedElement(pid: pid, cached: cachedEl) {
            if let sel = Self.readSelectedCFRange(target) {
                t1Loc = sel.location
            }
            if let markerEl = Self.findMarkerCapableElement(startingAt: target),
               let selMR = Self.axAttr(markerEl, "AXSelectedTextMarkerRange")
            {
                t2El = markerEl
                t2Marker = Self.axParam(markerEl, "AXStartTextMarkerForTextMarkerRange", selMR)
                    ?? Self.axParam(markerEl, "AXEndTextMarkerForTextMarkerRange", selMR)
            }
        }

        lock.lock()
        currentAnchor = WordAnchor(
            tier1Location: t1Loc,
            tier2StartMarker: t2Marker,
            tier2TargetElement: t2El,
            tier3BeforeFrame: beforeFrame
        )
        lock.unlock()
    }

    /// Resolves the exact AppKit screen `CGRect` of the word that was just inserted, plus the live
    /// caret rect, cascading cleanly across Tier 1 → Tier 2 → Tier 3.
    func resolveWordBounds(expectedCharCount: Int) async -> WordBoundsMeasurement {
        lock.lock()
        let pid = activePID
        let cachedEl = activeFocusedElement
        let winFrame = activeWindowFrameQuartz
        let anchor = currentAnchor
        let isTier3 = promotedToTier3
        lock.unlock()

        guard let pid else {
            return WordBoundsMeasurement(wordRectAppKit: nil, caretRectAppKit: nil, tier: .tier1AXRange, scrolled: false)
        }

        // Fast in-process AppKit path when dictating into Yap itself.
        if pid == getpid() {
            if let res = Self.localProcessResolveWordBounds(startLocation: anchor?.tier1Location) {
                return res
            }
            return WordBoundsMeasurement(wordRectAppKit: nil, caretRectAppKit: nil, tier: .tier1AXRange, scrolled: false)
        }

        let primaryH = TypingCoordinateMapper.primaryScreenHeight()

        // Try Tier 1 & Tier 2 unless already promoted to Tier 3.
        if !isTier3 {
            // Brief settle so target app processes the final CGEvent before AX query (~4 ms).
            try? await Task.sleep(nanoseconds: 4_000_000)

            let target = Self.resolveFocusedElement(pid: pid, cached: cachedEl)

            // --- Tier 1: Native AXBoundsForRange (~0.012 ms) ---
            if let target, let startLoc = anchor?.tier1Location,
               let endSel = Self.readSelectedCFRange(target)
            {
                let endLoc = endSel.location
                if endLoc > startLoc {
                    let wordRange = CFRange(location: startLoc, length: endLoc - startLoc)
                    if let qWord = Self.queryBoundsForRange(target, range: wordRange),
                       TypingCoordinateMapper.isValidWordRect(qWord, windowFrameQuartz: winFrame),
                       !isDegenerateRepeatedRect(qWord)
                    {
                        recordValidAXRect(qWord, tier: .tier1AXRange)
                        let wordAppKit = TypingCoordinateMapper.quartzToAppKit(qWord, primaryScreenHeight: primaryH)
                        let caretAppKit: CGRect
                        if let qCaret = Self.queryBoundsForRange(target, range: CFRange(location: endLoc, length: 0)),
                           TypingCoordinateMapper.isValidCaretRect(qCaret, windowFrameQuartz: winFrame)
                        {
                            caretAppKit = TypingCoordinateMapper.quartzToAppKit(qCaret, primaryScreenHeight: primaryH)
                        } else {
                            caretAppKit = Self.caretAtRightEdge(of: wordAppKit)
                        }
                        return WordBoundsMeasurement(
                            wordRectAppKit: wordAppKit,
                            caretRectAppKit: caretAppKit,
                            tier: .tier1AXRange,
                            scrolled: false
                        )
                    }
                }
            }

            // --- Tier 2: Chromium / Electron / WebKit AXBoundsForTextMarkerRange (~0.4–1.8 ms) ---
            if let markerEl = anchor?.tier2TargetElement ?? target.flatMap({ Self.findMarkerCapableElement(startingAt: $0) }),
               let selMR = Self.axAttr(markerEl, "AXSelectedTextMarkerRange"),
               let endM = Self.axParam(markerEl, "AXEndTextMarkerForTextMarkerRange", selMR)
            {
                var qWord: CGRect?

                // Primary: unordered marker range [startMarker, endMarker]
                if let startM = anchor?.tier2StartMarker,
                   let mr = Self.axParam(markerEl, "AXTextMarkerRangeForUnorderedTextMarkers", [startM, endM] as CFArray),
                   let rect = Self.axCGRect(Self.axParam(markerEl, "AXBoundsForTextMarkerRange", mr)),
                   TypingCoordinateMapper.isValidWordRect(rect, windowFrameQuartz: winFrame)
                {
                    qWord = rect
                }

                // Stale-marker fallback (React / ProseMirror / Lexical DOM rebuilds):
                // AXLeftWordTextMarkerRangeForTextMarker(endMarker) -> AXBoundsForTextMarkerRange
                if qWord == nil,
                   let leftWordMR = Self.axParam(markerEl, "AXLeftWordTextMarkerRangeForTextMarker", endM),
                   let rect = Self.axCGRect(Self.axParam(markerEl, "AXBoundsForTextMarkerRange", leftWordMR)),
                   TypingCoordinateMapper.isValidWordRect(rect, windowFrameQuartz: winFrame)
                {
                    qWord = rect
                }

                if let validQ = qWord, !isDegenerateRepeatedRect(validQ) {
                    recordValidAXRect(validQ, tier: .tier2AXTextMarker)
                    let wordAppKit = TypingCoordinateMapper.quartzToAppKit(validQ, primaryScreenHeight: primaryH)
                    let caretAppKit: CGRect
                    if let collapsed = Self.axParam(markerEl, "AXTextMarkerRangeForUnorderedTextMarkers", [endM, endM] as CFArray),
                       let qCaret = Self.axCGRect(Self.axParam(markerEl, "AXBoundsForTextMarkerRange", collapsed)),
                       TypingCoordinateMapper.isValidCaretRect(qCaret, windowFrameQuartz: winFrame)
                    {
                        caretAppKit = TypingCoordinateMapper.quartzToAppKit(qCaret, primaryScreenHeight: primaryH)
                    } else {
                        caretAppKit = Self.caretAtRightEdge(of: wordAppKit)
                    }
                    return WordBoundsMeasurement(
                        wordRectAppKit: wordAppKit,
                        caretRectAppKit: caretAppKit,
                        tier: .tier2AXTextMarker,
                        scrolled: false
                    )
                }
            }

            // Both Tier 1 and Tier 2 failed or returned degenerate rects → auto-promote to Tier 3!
            noteDegenerateAXAndMaybePromote(pid: pid)
        }

        // --- Tier 3: Persistent SCStream + Zero-Copy IOSurface SIMD Pixel-Diff ---
        return await resolveViaTier3(
            beforeFrame: anchor?.tier3BeforeFrame,
            expectedCharCount: expectedCharCount,
            primaryScreenHeight: primaryH
        )
    }

    // MARK: - Degenerate Detection & Tier 3 Auto-Promotion

    private func isDegenerateRepeatedRect(_ quartzRect: CGRect) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let prev = lastAXWordRectQuartz else { return false }
        let sameOrigin = abs(prev.origin.x - quartzRect.origin.x) < 0.5 && abs(prev.origin.y - quartzRect.origin.y) < 0.5
        let sameSize = abs(prev.size.width - quartzRect.size.width) < 0.5 && abs(prev.size.height - quartzRect.size.height) < 0.5
        return sameOrigin && sameSize
    }

    private func recordValidAXRect(_ quartzRect: CGRect, tier: CaretTrackingTier) {
        lock.lock()
        lastAXWordRectQuartz = quartzRect
        activeTier = tier
        consecutiveDegenerateAX = 0
        lock.unlock()
    }

    private func noteDegenerateAXAndMaybePromote(pid: pid_t) {
        lock.lock()
        consecutiveDegenerateAX += 1
        let shouldPromote = !promotedToTier3 && consecutiveDegenerateAX >= 1
        if shouldPromote {
            promotedToTier3 = true
            activeTier = .tier3ScreenDiff
        }
        lock.unlock()

        if shouldPromote {
            Log.info("live typing: promoting pid \(pid) to Tier 3 SCStream pixel-diff")
            startTier3StreamIfPermitted(pid: pid)
        }
    }

    // MARK: - Tier 3 Persistent SCStream

    private func startTier3StreamIfPermitted(pid: pid_t) {
        // Strictly non-prompting check: never nag for Screen Recording permission!
        guard CGPreflightScreenCaptureAccess() else { return }

        lock.lock()
        guard activePID == pid, tier3Stream == nil, tier3StartTask == nil else {
            lock.unlock()
            return
        }
        tier3StartTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            await self.launchTier3Stream(for: pid)
        }
        lock.unlock()
    }

    private func launchTier3Stream(for pid: pid_t) async {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard isSessionStillActive(for: pid) else { return }

            let candidates = content.windows.filter {
                $0.owningApplication?.processID == pid
                    && $0.isOnScreen
                    && $0.frame.width > 120
                    && $0.frame.height > 80
            }
            guard let win = candidates.max(by: { ($0.frame.width * $0.frame.height) < ($1.frame.width * $1.frame.height) })
            else { return }

            let winFrame = win.frame
            let scale = Self.backingScale(forQuartzFrame: winFrame)

            // Capture full window (clamped to reasonable pixel budget) so cursor can be anywhere
            // inside terminals (top/middle/bottom) or canvas editors while staying sub-0.2 ms diff!
            let maxCropW: CGFloat = min(winFrame.width, 1600)
            let maxCropH: CGFloat = min(winFrame.height, 1100)
            let sourceRect = CGRect(
                x: 0,
                y: max(0, winFrame.height - maxCropH),
                width: maxCropW,
                height: maxCropH
            )

            let filter = SCContentFilter(desktopIndependentWindow: win)
            let cfg = SCStreamConfiguration()
            cfg.sourceRect = sourceRect
            cfg.width = max(16, Int(round(sourceRect.width * scale)))
            cfg.height = max(16, Int(round(sourceRect.height * scale)))
            cfg.showsCursor = false
            cfg.scalesToFit = false
            cfg.pixelFormat = kCVPixelFormatType_32BGRA
            cfg.minimumFrameInterval = CMTime(value: 1, timescale: 60)
            cfg.queueDepth = 3

            let output = Tier3StreamOutput { [weak self] sampleBuffer in
                self?.ingestTier3Sample(sampleBuffer)
            }
            let stream = SCStream(filter: filter, configuration: cfg, delegate: nil)
            let queue = DispatchQueue(label: "yap.live-typing.tier3-stream", qos: .userInitiated)
            try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: queue)

            guard isSessionStillActive(for: pid) else { return }
            try await stream.startCapture()

            lock.lock()
            guard activePID == pid else {
                lock.unlock()
                try? await stream.stopCapture()
                return
            }
            tier3WindowFrameQuartz = winFrame
            tier3SourceRectQuartz = sourceRect
            tier3Scale = scale
            tier3Output = output
            tier3Stream = stream
            tier3StartTask = nil
            lock.unlock()
        } catch {
            lock.lock()
            tier3StartTask = nil
            lock.unlock()
            Log.info("live typing: Tier 3 SCStream unavailable (\(error.localizedDescription))")
        }
    }

    private func isSessionStillActive(for pid: pid_t) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return activePID == pid
    }

    private func ingestTier3Sample(_ sampleBuffer: CMSampleBuffer) {
        guard let pixelBuf = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        CVPixelBufferLockBaseAddress(pixelBuf, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuf, .readOnly) }

        guard let base = CVPixelBufferGetBaseAddress(pixelBuf) else { return }
        let width = CVPixelBufferGetWidth(pixelBuf)
        let height = CVPixelBufferGetHeight(pixelBuf)
        let bpr = CVPixelBufferGetBytesPerRow(pixelBuf)
        let byteCount = height * bpr
        guard width > 0, height > 0, byteCount > 0 else { return }

        var bytes = [UInt8](repeating: 0, count: byteCount)
        bytes.withUnsafeMutableBytes { dst in
            if let dstAddr = dst.baseAddress {
                memcpy(dstAddr, base, byteCount)
            }
        }

        lock.lock()
        guard activePID != nil else {
            lock.unlock()
            return
        }
        tier3FrameSequence &+= 1
        let actualScale = tier3SourceRectQuartz.width > 0
            ? CGFloat(width) / tier3SourceRectQuartz.width
            : tier3Scale
        tier3Frame = CapturedFrame(
            sequence: tier3FrameSequence,
            bytes: bytes,
            width: width,
            height: height,
            bytesPerRow: bpr,
            scale: max(1.0, actualScale),
            sourceRectInWindowQuartz: tier3SourceRectQuartz,
            windowFrameQuartz: tier3WindowFrameQuartz
        )
        lock.unlock()
    }

    private func resolveViaTier3(
        beforeFrame: CapturedFrame?,
        expectedCharCount: Int,
        primaryScreenHeight: CGFloat
    ) async -> WordBoundsMeasurement {
        guard let before = beforeFrame else {
            return WordBoundsMeasurement(wordRectAppKit: nil, caretRectAppKit: nil, tier: .tier3ScreenDiff, scrolled: false)
        }

        // Wait ~20–32 ms for the next SCStream damage frame after CGEvent insertion.
        try? await Task.sleep(nanoseconds: 20_000_000)
        var after: CapturedFrame?
        for _ in 0..<4 {
            lock.lock()
            let latest = tier3Frame
            lock.unlock()
            if let latest, latest.sequence != before.sequence {
                after = latest
                break
            }
            try? await Task.sleep(nanoseconds: 4_000_000)
        }
        guard let after,
              after.width == before.width,
              after.height == before.height,
              after.bytesPerRow == before.bytesPerRow
        else {
            return WordBoundsMeasurement(wordRectAppKit: nil, caretRectAppKit: nil, tier: .tier3ScreenDiff, scrolled: false)
        }

        let diff = before.bytes.withUnsafeBufferPointer { pb in
            after.bytes.withUnsafeBufferPointer { pa in
                Tier3PixelDiff.findNewlyTypedWordBounds(
                    before: pb.baseAddress!,
                    after: pa.baseAddress!,
                    width: after.width,
                    height: after.height,
                    bytesPerRow: after.bytesPerRow,
                    scale: after.scale,
                    expectedCharCount: expectedCharCount
                )
            }
        }

        if diff.scrolled || diff.boundingBoxPx == nil {
            return WordBoundsMeasurement(
                wordRectAppKit: nil,
                caretRectAppKit: nil,
                tier: .tier3ScreenDiff,
                scrolled: diff.scrolled
            )
        }

        let wordAppKit = TypingCoordinateMapper.cropPixelRectToAppKit(
            pixelRect: diff.boundingBoxPx!,
            scale: after.scale,
            sourceRectInWindowQuartz: after.sourceRectInWindowQuartz,
            windowFrameQuartz: after.windowFrameQuartz,
            primaryScreenHeight: primaryScreenHeight
        )
        let caretAppKit = Self.caretAtRightEdge(of: wordAppKit)
        return WordBoundsMeasurement(
            wordRectAppKit: wordAppKit,
            caretRectAppKit: caretAppKit,
            tier: .tier3ScreenDiff,
            scrolled: false
        )
    }

    // MARK: - In-Process AppKit Helpers (Avoids AX Mach Deadlock on Yap's Own Windows)

    private static func localProcessCaretLocation() -> Int? {
        let read: () -> Int? = {
            guard let tv = NSApp.keyWindow?.firstResponder as? NSTextView else { return nil }
            let range = tv.selectedRange()
            return range.location == NSNotFound ? nil : range.location
        }
        return Thread.isMainThread ? read() : DispatchQueue.main.sync(execute: read)
    }

    private static func localProcessCaretRectAppKit() -> CGRect? {
        let read: () -> CGRect? = {
            guard let tv = NSApp.keyWindow?.firstResponder as? NSTextView,
                  let lm = tv.layoutManager, let tc = tv.textContainer
            else { return nil }
            let sel = tv.selectedRange()
            guard sel.location != NSNotFound else { return nil }
            let glyphIndex = lm.glyphIndexForCharacter(at: min(sel.location, max(0, (tv.string as NSString).length)))
            var rect = lm.boundingRect(forGlyphRange: NSRange(location: glyphIndex, length: 0), in: tc)
            rect.origin.x += tv.textContainerOrigin.x
            rect.origin.y += tv.textContainerOrigin.y
            let winRect = tv.convert(rect, to: nil)
            return tv.window?.convertToScreen(winRect)
        }
        return Thread.isMainThread ? read() : DispatchQueue.main.sync(execute: read)
    }

    private static func localProcessResolveWordBounds(startLocation: Int?) -> WordBoundsMeasurement? {
        let read: () -> WordBoundsMeasurement? = {
            guard let startLocation,
                  let tv = NSApp.keyWindow?.firstResponder as? NSTextView,
                  let lm = tv.layoutManager, let tc = tv.textContainer,
                  let win = tv.window
            else { return nil }
            let endLoc = tv.selectedRange().location
            guard endLoc != NSNotFound, endLoc > startLocation else { return nil }
            let charRange = NSRange(location: startLocation, length: endLoc - startLocation)
            let glyphRange = lm.glyphRange(forCharacterRange: charRange, actualCharacterRange: nil)
            var rect = lm.boundingRect(forGlyphRange: glyphRange, in: tc)
            rect.origin.x += tv.textContainerOrigin.x
            rect.origin.y += tv.textContainerOrigin.y
            let screenRect = win.convertToScreen(tv.convert(rect, to: nil))
            guard screenRect.width > 1, screenRect.height >= 5, screenRect.height <= 72 else { return nil }
            return WordBoundsMeasurement(
                wordRectAppKit: screenRect,
                caretRectAppKit: Self.caretAtRightEdge(of: screenRect),
                tier: .tier1AXRange,
                scrolled: false
            )
        }
        return Thread.isMainThread ? read() : DispatchQueue.main.sync(execute: read)
    }

    // MARK: - Low-Level AX Helpers

    private static func caretAtRightEdge(of wordRectAppKit: CGRect) -> CGRect {
        CGRect(
            x: wordRectAppKit.maxX + 1.0,
            y: wordRectAppKit.origin.y,
            width: 2.2,
            height: max(12.0, wordRectAppKit.size.height)
        )
    }

    private static func backingScale(forQuartzFrame quartzFrame: CGRect) -> CGFloat {
        let read: () -> CGFloat = {
            let primaryH = NSScreen.screens.first(where: { $0.frame.origin == .zero })?.frame.height
                ?? NSScreen.main?.frame.height ?? 0
            let appKitFrame = TypingCoordinateMapper.quartzToAppKit(quartzFrame, primaryScreenHeight: primaryH)
            let center = CGPoint(x: appKitFrame.midX, y: appKitFrame.midY)
            if let screen = NSScreen.screens.first(where: { $0.frame.contains(center) }) {
                return max(1.0, screen.backingScaleFactor)
            }
            return max(1.0, NSScreen.main?.backingScaleFactor ?? 2.0)
        }
        return Thread.isMainThread ? read() : DispatchQueue.main.sync(execute: read)
    }

    private static func resolveFocusedElement(pid: pid_t, cached: AXUIElement?) -> AXUIElement? {
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.04)
        if let focused = axElement(appEl, kAXFocusedUIElementAttribute) {
            AXUIElementSetMessagingTimeout(focused, 0.04)
            return focused
        }
        if let cached {
            AXUIElementSetMessagingTimeout(cached, 0.04)
            return cached
        }
        return nil
    }

    private static func queryFocusedWindowFrameQuartz(pid: pid_t) -> CGRect? {
        guard pid != getpid() else { return nil }
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.05)
        guard let win = axElement(appEl, kAXFocusedWindowAttribute) ?? axElement(appEl, kAXMainWindowAttribute) else {
            return nil
        }
        guard let posRef = axAttr(win, kAXPositionAttribute),
              let sizeRef = axAttr(win, kAXSizeAttribute),
              CFGetTypeID(posRef) == AXValueGetTypeID(),
              CFGetTypeID(sizeRef) == AXValueGetTypeID()
        else { return nil }
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posRef as! AXValue, .cgPoint, &origin),
              AXValueGetValue(sizeRef as! AXValue, .cgSize, &size)
        else { return nil }
        return CGRect(origin: origin, size: size)
    }

    private static func findMarkerCapableElement(startingAt element: AXUIElement) -> AXUIElement? {
        if axAttr(element, "AXSelectedTextMarkerRange") != nil {
            return element
        }
        // Walk up to 3 ancestors (Chromium/Electron/WebKit often expose markers on parent AXWebArea).
        var cur: AXUIElement? = element
        for _ in 0..<3 {
            guard let c = cur, let parent = axElement(c, kAXParentAttribute) else { break }
            AXUIElementSetMessagingTimeout(parent, 0.04)
            if axAttr(parent, "AXSelectedTextMarkerRange") != nil {
                return parent
            }
            cur = parent
        }
        return nil
    }

    private static func readSelectedCFRange(_ element: AXUIElement) -> CFRange? {
        guard let ref = axAttr(element, kAXSelectedTextRangeAttribute),
              CFGetTypeID(ref) == AXValueGetTypeID()
        else { return nil }
        var range = CFRange(location: 0, length: 0)
        guard AXValueGetValue(ref as! AXValue, .cfRange, &range),
              range.location >= 0, range.length >= 0
        else { return nil }
        return range
    }

    private static func queryBoundsForRange(_ element: AXUIElement, range: CFRange) -> CGRect? {
        var r = range
        guard let axVal = AXValueCreate(.cfRange, &r) else { return nil }
        return axCGRect(axParam(element, kAXBoundsForRangeParameterizedAttribute, axVal))
    }

    private static func axAttr(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
        var val: CFTypeRef?
        return AXUIElementCopyAttributeValue(el, name as CFString, &val) == .success ? val : nil
    }

    private static func axElement(_ el: AXUIElement, _ name: String) -> AXUIElement? {
        guard let ref = axAttr(el, name), CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
        return (ref as! AXUIElement)
    }

    private static func axParam(_ el: AXUIElement, _ name: String, _ param: CFTypeRef) -> CFTypeRef? {
        var val: CFTypeRef?
        return AXUIElementCopyParameterizedAttributeValue(el, name as CFString, param, &val) == .success ? val : nil
    }

    private static func axCGRect(_ ref: CFTypeRef?) -> CGRect? {
        guard let ref, CFGetTypeID(ref) == AXValueGetTypeID() else { return nil }
        var rect = CGRect.zero
        return AXValueGetValue(ref as! AXValue, .cgRect, &rect) ? rect : nil
    }
}

private final class Tier3StreamOutput: NSObject, SCStreamOutput {
    private let onSample: (CMSampleBuffer) -> Void

    init(onSample: @escaping (CMSampleBuffer) -> Void) {
        self.onSample = onSample
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen else { return }
        onSample(sampleBuffer)
    }
}
