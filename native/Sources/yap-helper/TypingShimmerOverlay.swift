import AppKit
import QuartzCore

/// Dedicated 100% click-through floating overlay rendering opt-in **Style A: Liquid Ink Shimmer**
/// (warm golden-amber → champagne → rose-gold iridescent sweep over 320 ms) across each newly
/// typed word rect. NEVER renders a synthetic caret — always respects the target app's native caret.
///
/// Adapts contrast automatically for Light vs Dark surfaces so word sweeps stay crisp on both
/// dark editors and light native chat inputs. Configured with `sharingType = .none` so Tier 3
/// `SCStream` captures NEVER see the shimmer.
@MainActor
final class TypingShimmerOverlay {
    /// Duration (seconds) of each per-word Liquid Ink Shimmer sweep.
    static let wordShimmerDuration: CFTimeInterval = 0.32

    private let panel: ShimmerOverlayPanel
    private let rootLayer: CALayer
    private var currentScreenFrame: CGRect = .zero
    private var currentScale: CGFloat = 2.0
    private var activeShimmerCount = 0
    private var panelHideWork: DispatchWorkItem?

    init() {
        let initialFrame = NSScreen.main?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        panel = ShimmerOverlayPanel(
            contentRect: initialFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .floating
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        // Critical: exclude overlay from ScreenCaptureKit / Tier 3 SCStream so pixel-diff never
        // mistakes Yap's own shimmer for newly typed text!
        panel.sharingType = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.isReleasedWhenClosed = false

        let hostView = NSView(frame: NSRect(origin: .zero, size: initialFrame.size))
        hostView.wantsLayer = true
        hostView.layer?.backgroundColor = NSColor.clear.cgColor
        panel.contentView = hostView

        rootLayer = hostView.layer ?? CALayer()
        currentScreenFrame = initialFrame
        currentScale = NSScreen.main?.backingScaleFactor ?? 2.0
        rootLayer.contentsScale = currentScale
    }

    // MARK: - Public API

    /// Emits a 320 ms GPU-composited Style A Liquid Ink Shimmer sweeping left-to-right across
    /// `rectAppKit` (global AppKit screen coordinates). Respects macOS Reduce Motion.
    func emitWordShimmer(rectAppKit: CGRect) {
        guard rectAppKit.width > 1, rectAppKit.height >= 4 else { return }
        ensurePanelOnScreen(containing: rectAppKit)
        panelHideWork?.cancel()
        panelHideWork = nil

        let localRect = toLocal(rectAppKit)
        let isDark = Self.isDarkAppearance()
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        if reduceMotion {
            spawnReducedMotionPulse(in: localRect, isDark: isDark)
        } else {
            spawnLiquidInkSweep(in: localRect, isDark: isDark)
        }
    }

    /// Hides the overlay panel cleanly once all active word shimmers complete.
    func endSession() {
        schedulePanelHideIfIdle(after: activeShimmerCount > 0 ? Self.wordShimmerDuration + 0.06 : 0.02)
    }

    /// Immediately hides and clears all animations (e.g. on Escape cancel or app shutdown).
    func hideImmediately() {
        panelHideWork?.cancel()
        panelHideWork = nil
        activeShimmerCount = 0

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for sub in rootLayer.sublayers ?? [] {
            sub.removeAllAnimations()
            sub.removeFromSuperlayer()
        }
        CATransaction.commit()
        panel.orderOut(nil)
    }

    // MARK: - Appearance-Aware Style A Liquid Ink Palette

    private static func isDarkAppearance() -> Bool {
        let appearance = NSApp.effectiveAppearance
        return appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    private func spawnLiquidInkSweep(in localWordRect: CGRect, isDark: Bool) {
        let padX: CGFloat = 4.0
        let padY: CGFloat = 2.0
        let pillBox = CGRect(
            x: localWordRect.minX - padX,
            y: localWordRect.minY - padY,
            width: localWordRect.width + padX * 2,
            height: localWordRect.height + padY * 2
        )
        let dur = Self.wordShimmerDuration
        let easeOut = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)

        // Outer host (unclipped so the soft radial backlight bloom breathes gently past pill edges)
        let host = CALayer()
        host.frame = pillBox
        host.contentsScale = currentScale

        // 1. Soft warm golden-amber -> rose-gold radial backlight aura following the wave
        let auraW = max(52.0, pillBox.width * 1.25)
        let auraH = max(30.0, pillBox.height + 12.0)
        let auraLayer = CAGradientLayer()
        auraLayer.type = .radial
        if isDark {
            auraLayer.colors = [
                CGColor(red: 1.00, green: 0.72, blue: 0.32, alpha: 0.24),
                CGColor(red: 0.98, green: 0.45, blue: 0.58, alpha: 0.14),
                CGColor(red: 0.95, green: 0.35, blue: 0.52, alpha: 0.00),
            ]
        } else {
            // Richer burnished amber-copper -> rose-coral on light surfaces so it never washes out
            auraLayer.colors = [
                CGColor(red: 0.92, green: 0.52, blue: 0.08, alpha: 0.26),
                CGColor(red: 0.88, green: 0.30, blue: 0.42, alpha: 0.16),
                CGColor(red: 0.84, green: 0.24, blue: 0.38, alpha: 0.00),
            ]
        }
        auraLayer.locations = [0.0, 0.48, 1.0]
        auraLayer.startPoint = CGPoint(x: 0.5, y: 0.5)
        auraLayer.endPoint = CGPoint(x: 1.0, y: 1.0)
        auraLayer.bounds = CGRect(x: 0, y: 0, width: auraW, height: auraH)
        auraLayer.position = CGPoint(x: 0, y: pillBox.height * 0.5)
        auraLayer.contentsScale = currentScale
        host.addSublayer(auraLayer)

        // 2. Soft rounded pill clip containing the iridescent golden-amber -> rose-gold wave
        let clipLayer = CALayer()
        clipLayer.frame = CGRect(origin: .zero, size: pillBox.size)
        clipLayer.cornerRadius = 5.5
        clipLayer.masksToBounds = true
        clipLayer.contentsScale = currentScale

        let bandWidth = max(62.0, pillBox.width * 0.95)
        let shimmerBand = CAGradientLayer()
        shimmerBand.type = .axial
        if isDark {
            shimmerBand.colors = [
                CGColor(red: 1.00, green: 0.72, blue: 0.30, alpha: 0.00),
                CGColor(red: 1.00, green: 0.76, blue: 0.36, alpha: 0.36), // warm golden-amber
                CGColor(red: 1.00, green: 0.95, blue: 0.80, alpha: 0.52), // bright champagne liquid-gold core
                CGColor(red: 1.00, green: 0.56, blue: 0.68, alpha: 0.34), // rose-gold trailing edge
                CGColor(red: 1.00, green: 0.50, blue: 0.65, alpha: 0.00),
            ]
        } else {
            shimmerBand.colors = [
                CGColor(red: 0.92, green: 0.54, blue: 0.08, alpha: 0.00),
                CGColor(red: 0.94, green: 0.56, blue: 0.10, alpha: 0.44), // burnished amber-copper
                CGColor(red: 0.98, green: 0.74, blue: 0.24, alpha: 0.56), // vivid warm gold core
                CGColor(red: 0.90, green: 0.34, blue: 0.46, alpha: 0.42), // rose-coral trailing edge
                CGColor(red: 0.86, green: 0.30, blue: 0.44, alpha: 0.00),
            ]
        }
        shimmerBand.locations = [0.0, 0.28, 0.52, 0.76, 1.0]
        // Slight diagonal sheen tilt matching Style A liquid ink specular sweep
        shimmerBand.startPoint = CGPoint(x: 0.0, y: 0.22)
        shimmerBand.endPoint = CGPoint(x: 1.0, y: 0.78)
        shimmerBand.frame = CGRect(x: -bandWidth, y: 0, width: bandWidth, height: pillBox.height)
        shimmerBand.contentsScale = currentScale

        // Subtle warm liquid wash across the full word pill that dissolves smoothly
        let tintLayer = CAGradientLayer()
        tintLayer.type = .axial
        if isDark {
            tintLayer.colors = [
                CGColor(red: 1.00, green: 0.74, blue: 0.35, alpha: 0.13),
                CGColor(red: 1.00, green: 0.92, blue: 0.74, alpha: 0.16),
                CGColor(red: 1.00, green: 0.48, blue: 0.62, alpha: 0.13),
            ]
        } else {
            tintLayer.colors = [
                CGColor(red: 0.94, green: 0.58, blue: 0.12, alpha: 0.18),
                CGColor(red: 0.96, green: 0.74, blue: 0.26, alpha: 0.22),
                CGColor(red: 0.90, green: 0.34, blue: 0.46, alpha: 0.18),
            ]
        }
        tintLayer.locations = [0.0, 0.5, 1.0]
        tintLayer.startPoint = CGPoint(x: 0.0, y: 0.5)
        tintLayer.endPoint = CGPoint(x: 1.0, y: 0.5)
        tintLayer.frame = CGRect(origin: .zero, size: pillBox.size)
        tintLayer.contentsScale = currentScale

        clipLayer.addSublayer(tintLayer)
        clipLayer.addSublayer(shimmerBand)
        host.addSublayer(clipLayer)
        rootLayer.addSublayer(host)

        activeShimmerCount += 1

        // Animate wave left-to-right + smooth envelope fade-out on GPU
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self, weak host] in
            host?.removeFromSuperlayer()
            guard let self else { return }
            self.activeShimmerCount = max(0, self.activeShimmerCount - 1)
            if self.activeShimmerCount == 0 {
                self.schedulePanelHideIfIdle(after: 0.05)
            }
        }

        let startX = -bandWidth * 0.45
        let endX = pillBox.width + bandWidth * 0.55
        let sweepAnim = CABasicAnimation(keyPath: "position.x")
        sweepAnim.fromValue = startX
        sweepAnim.toValue = endX
        sweepAnim.duration = dur
        sweepAnim.timingFunction = easeOut
        sweepAnim.fillMode = .forwards
        sweepAnim.isRemovedOnCompletion = false
        shimmerBand.add(sweepAnim, forKey: "liquidSweep")

        let auraSweep = CABasicAnimation(keyPath: "position.x")
        auraSweep.fromValue = 0.0
        auraSweep.toValue = pillBox.width
        auraSweep.duration = dur
        auraSweep.timingFunction = easeOut
        auraSweep.fillMode = .forwards
        auraSweep.isRemovedOnCompletion = false
        auraLayer.add(auraSweep, forKey: "auraSweep")

        let envAnim = CAKeyframeAnimation(keyPath: "opacity")
        envAnim.values = [0.0, 1.0, 0.85, 0.0]
        envAnim.keyTimes = [0.0, 0.14, 0.58, 1.0]
        envAnim.duration = dur
        envAnim.timingFunction = CAMediaTimingFunction(name: .easeOut)
        envAnim.fillMode = .forwards
        envAnim.isRemovedOnCompletion = false
        host.add(envAnim, forKey: "liquidFade")

        CATransaction.commit()
    }

    private func spawnReducedMotionPulse(in localWordRect: CGRect, isDark: Bool) {
        let padX: CGFloat = 4.0
        let padY: CGFloat = 2.0
        let pillBox = CGRect(
            x: localWordRect.minX - padX,
            y: localWordRect.minY - padY,
            width: localWordRect.width + padX * 2,
            height: localWordRect.height + padY * 2
        )
        let pill = CAGradientLayer()
        pill.type = .axial
        if isDark {
            pill.colors = [
                CGColor(red: 1.00, green: 0.74, blue: 0.35, alpha: 0.22),
                CGColor(red: 1.00, green: 0.92, blue: 0.74, alpha: 0.24),
                CGColor(red: 1.00, green: 0.52, blue: 0.64, alpha: 0.20),
            ]
        } else {
            pill.colors = [
                CGColor(red: 0.94, green: 0.58, blue: 0.12, alpha: 0.26),
                CGColor(red: 0.96, green: 0.74, blue: 0.26, alpha: 0.30),
                CGColor(red: 0.90, green: 0.34, blue: 0.46, alpha: 0.26),
            ]
        }
        pill.startPoint = CGPoint(x: 0.0, y: 0.5)
        pill.endPoint = CGPoint(x: 1.0, y: 0.5)
        pill.frame = pillBox
        pill.cornerRadius = 5.5
        pill.contentsScale = currentScale
        rootLayer.addSublayer(pill)

        activeShimmerCount += 1

        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self, weak pill] in
            pill?.removeFromSuperlayer()
            guard let self else { return }
            self.activeShimmerCount = max(0, self.activeShimmerCount - 1)
            if self.activeShimmerCount == 0 {
                self.schedulePanelHideIfIdle(after: 0.05)
            }
        }
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [0.0, 1.0, 0.0]
        fade.keyTimes = [0.0, 0.15, 1.0]
        fade.duration = Self.wordShimmerDuration
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        fade.fillMode = .forwards
        fade.isRemovedOnCompletion = false
        pill.add(fade, forKey: "reducedMotionFade")
        CATransaction.commit()
    }

    // MARK: - Multi-Monitor Placement

    private func ensurePanelOnScreen(containing rectAppKit: CGRect) {
        let center = CGPoint(x: rectAppKit.midX, y: rectAppKit.midY)
        let screen = NSScreen.screens.first(where: { $0.frame.contains(center) })
            ?? NSScreen.screens.first(where: { $0.frame.intersects(rectAppKit) })
            ?? NSScreen.main

        if let screen {
            let targetFrame = screen.frame
            let targetScale = max(1.0, screen.backingScaleFactor)
            if currentScreenFrame != targetFrame || abs(currentScale - targetScale) > 0.01 {
                currentScreenFrame = targetFrame
                currentScale = targetScale
                panel.setFrame(targetFrame, display: false)
                panel.contentView?.frame = NSRect(origin: .zero, size: targetFrame.size)
                rootLayer.contentsScale = targetScale
            }
        }
        if !panel.isVisible {
            panel.orderFrontRegardless()
        }
    }

    private func toLocal(_ rectAppKit: CGRect) -> CGRect {
        CGRect(
            x: rectAppKit.origin.x - currentScreenFrame.origin.x,
            y: rectAppKit.origin.y - currentScreenFrame.origin.y,
            width: rectAppKit.size.width,
            height: rectAppKit.size.height
        )
    }

    private func schedulePanelHideIfIdle(after delay: TimeInterval) {
        panelHideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if self.activeShimmerCount == 0 {
                self.panel.orderOut(nil)
            }
        }
        panelHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.02, delay), execute: work)
    }
}

private final class ShimmerOverlayPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}
