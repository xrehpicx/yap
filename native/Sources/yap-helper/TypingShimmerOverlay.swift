import AppKit
import QuartzCore

/// Dedicated 100% click-through floating overlay rendering **Style A: Liquid Ink Shimmer**
/// (warm golden-amber → champagne → rose-gold iridescent sweep over 320 ms) across each newly
/// typed word rect plus a subtle warm glowing caret aura riding smoothly at the live caret.
///
/// Configured with `sharingType = .none` so Tier 3 `SCStream` captures NEVER see the shimmer.
@MainActor
final class TypingShimmerOverlay {
    /// Duration (seconds) of each per-word Liquid Ink Shimmer sweep.
    static let wordShimmerDuration: CFTimeInterval = 0.32
    /// Duration (seconds) of the caret aura fade-out when dictation finishes.
    static let caretFadeOutDuration: CFTimeInterval = 0.18

    private let panel: ShimmerOverlayPanel
    private let rootLayer: CALayer
    private var currentScreenFrame: CGRect = .zero
    private var currentScale: CGFloat = 2.0

    // Caret aura layers (warm radial halo + subtle golden-amber → rose-gold hairline)
    private let caretContainer = CALayer()
    private let caretGlowLayer = CAGradientLayer()
    private let caretBarLayer = CAGradientLayer()
    private var caretVisible = false
    private var caretFadeWork: DispatchWorkItem?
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

        configureCaretLayers()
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
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        if reduceMotion {
            spawnReducedMotionPulse(in: localRect)
        } else {
            spawnLiquidInkSweep(in: localRect)
        }
        pulseCaretAura()
    }

    /// Moves/shows the subtle warm glowing caret aura smoothly at `rectAppKit` (global AppKit coords).
    func updateCaret(rectAppKit: CGRect) {
        guard rectAppKit.height >= 4 else { return }
        ensurePanelOnScreen(containing: rectAppKit)
        panelHideWork?.cancel()
        panelHideWork = nil
        caretFadeWork?.cancel()
        caretFadeWork = nil

        let local = toLocal(rectAppKit)
        let caretH = max(14.0, min(42.0, local.height))
        let center = CGPoint(x: local.minX + 1.1, y: local.midY)
        let auraW: CGFloat = 38.0
        let auraH: CGFloat = max(40.0, caretH + 20.0)
        let targetBounds = CGRect(x: 0, y: 0, width: auraW, height: auraH)

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        if !caretVisible {
            caretVisible = true
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            caretContainer.removeAllAnimations()
            caretContainer.bounds = targetBounds
            caretContainer.position = center
            caretGlowLayer.frame = targetBounds
            caretBarLayer.frame = CGRect(
                x: (auraW - 2.2) * 0.5,
                y: (auraH - caretH) * 0.5,
                width: 2.2,
                height: caretH
            )
            caretContainer.opacity = 1.0
            CATransaction.commit()

            let fadeIn = CABasicAnimation(keyPath: "opacity")
            fadeIn.fromValue = 0.0
            fadeIn.toValue = 1.0
            fadeIn.duration = 0.10
            fadeIn.timingFunction = CAMediaTimingFunction(name: .easeOut)
            caretContainer.add(fadeIn, forKey: "caretFadeIn")
        } else {
            CATransaction.begin()
            if reduceMotion {
                CATransaction.setDisableActions(true)
            } else {
                CATransaction.setAnimationDuration(0.055)
                CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0))
            }
            caretContainer.bounds = targetBounds
            caretContainer.position = center
            caretGlowLayer.frame = targetBounds
            caretBarLayer.frame = CGRect(
                x: (auraW - 2.2) * 0.5,
                y: (auraH - caretH) * 0.5,
                width: 2.2,
                height: caretH
            )
            caretContainer.opacity = 1.0
            CATransaction.commit()
        }
    }

    /// Gently fades the glowing caret aura over 180 ms when dictation finishes and hides the
    /// overlay panel once all active word shimmers complete.
    func endSession() {
        caretFadeWork?.cancel()
        caretFadeWork = nil

        if caretVisible {
            caretVisible = false
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            caretContainer.opacity = 0.0
            CATransaction.commit()

            let fadeOut = CABasicAnimation(keyPath: "opacity")
            fadeOut.fromValue = 1.0
            fadeOut.toValue = 0.0
            fadeOut.duration = Self.caretFadeOutDuration
            fadeOut.timingFunction = CAMediaTimingFunction(name: .easeOut)
            caretContainer.add(fadeOut, forKey: "caretFadeOut")
        }

        schedulePanelHideIfIdle(after: max(Self.caretFadeOutDuration + 0.04, activeShimmerCount > 0 ? Self.wordShimmerDuration + 0.06 : 0.0))
    }

    /// Immediately hides and clears all animations (e.g. on Escape cancel or app shutdown).
    func hideImmediately() {
        caretFadeWork?.cancel()
        caretFadeWork = nil
        panelHideWork?.cancel()
        panelHideWork = nil
        caretVisible = false
        activeShimmerCount = 0

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        caretContainer.removeAllAnimations()
        caretContainer.opacity = 0.0
        for sub in rootLayer.sublayers ?? [] where sub !== caretContainer {
            sub.removeAllAnimations()
            sub.removeFromSuperlayer()
        }
        CATransaction.commit()
        panel.orderOut(nil)
    }

    // MARK: - Style A: Liquid Ink Shimmer Layers

    private func configureCaretLayers() {
        caretContainer.opacity = 0.0
        caretContainer.contentsScale = currentScale

        // Soft warm golden-amber -> coral-amber -> rose-gold radial caret halo
        caretGlowLayer.type = .radial
        caretGlowLayer.colors = [
            CGColor(red: 1.00, green: 0.72, blue: 0.32, alpha: 0.44),
            CGColor(red: 1.00, green: 0.45, blue: 0.42, alpha: 0.22),
            CGColor(red: 1.00, green: 0.42, blue: 0.58, alpha: 0.00),
        ]
        caretGlowLayer.locations = [0.0, 0.48, 1.0]
        caretGlowLayer.startPoint = CGPoint(x: 0.5, y: 0.5)
        caretGlowLayer.endPoint = CGPoint(x: 1.0, y: 1.0)
        caretGlowLayer.contentsScale = currentScale

        // Delicate luminous vertical caret accent (subtle so it complements the native caret)
        caretBarLayer.type = .axial
        caretBarLayer.colors = [
            CGColor(red: 1.00, green: 0.46, blue: 0.58, alpha: 0.65),
            CGColor(red: 1.00, green: 0.58, blue: 0.26, alpha: 0.78),
            CGColor(red: 1.00, green: 0.86, blue: 0.52, alpha: 0.72),
        ]
        caretBarLayer.locations = [0.0, 0.52, 1.0]
        caretBarLayer.startPoint = CGPoint(x: 0.5, y: 0.0)
        caretBarLayer.endPoint = CGPoint(x: 0.5, y: 1.0)
        caretBarLayer.cornerRadius = 1.1
        caretBarLayer.contentsScale = currentScale

        caretContainer.addSublayer(caretGlowLayer)
        caretContainer.addSublayer(caretBarLayer)
        rootLayer.addSublayer(caretContainer)
    }

    private func pulseCaretAura() {
        guard caretVisible, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let pulse = CAKeyframeAnimation(keyPath: "transform.scale")
        pulse.values = [1.0, 1.18, 1.0]
        pulse.keyTimes = [0.0, 0.25, 1.0]
        pulse.duration = 0.22
        pulse.timingFunction = CAMediaTimingFunction(name: .easeOut)
        caretGlowLayer.add(pulse, forKey: "wordLandingPulse")
    }

    private func spawnLiquidInkSweep(in localWordRect: CGRect) {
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
        let auraH = max(32.0, pillBox.height + 14.0)
        let auraLayer = CAGradientLayer()
        auraLayer.type = .radial
        auraLayer.colors = [
            CGColor(red: 1.00, green: 0.72, blue: 0.32, alpha: 0.24),
            CGColor(red: 0.98, green: 0.45, blue: 0.58, alpha: 0.14),
            CGColor(red: 0.95, green: 0.35, blue: 0.52, alpha: 0.00),
        ]
        auraLayer.locations = [0.0, 0.48, 1.0]
        auraLayer.startPoint = CGPoint(x: 0.5, y: 0.5)
        auraLayer.endPoint = CGPoint(x: 1.0, y: 1.0)
        auraLayer.bounds = CGRect(x: 0, y: 0, width: auraW, height: auraH)
        auraLayer.position = CGPoint(x: 0, y: pillBox.height * 0.5)
        auraLayer.contentsScale = currentScale
        host.addSublayer(auraLayer)

        // 2. Soft rounded pill clip containing the iridescent golden-amber -> champagne -> rose-gold wave
        let clipLayer = CALayer()
        clipLayer.frame = CGRect(origin: .zero, size: pillBox.size)
        clipLayer.cornerRadius = 5.5
        clipLayer.masksToBounds = true
        clipLayer.contentsScale = currentScale

        let bandWidth = max(62.0, pillBox.width * 0.95)
        let shimmerBand = CAGradientLayer()
        shimmerBand.type = .axial
        shimmerBand.colors = [
            CGColor(red: 1.00, green: 0.72, blue: 0.30, alpha: 0.00),
            CGColor(red: 1.00, green: 0.76, blue: 0.36, alpha: 0.36), // warm golden-amber
            CGColor(red: 1.00, green: 0.95, blue: 0.80, alpha: 0.52), // bright champagne liquid-gold core
            CGColor(red: 1.00, green: 0.56, blue: 0.68, alpha: 0.34), // rose-gold trailing edge
            CGColor(red: 1.00, green: 0.50, blue: 0.65, alpha: 0.00),
        ]
        shimmerBand.locations = [0.0, 0.28, 0.52, 0.76, 1.0]
        // Slight diagonal sheen tilt matching Style A liquid ink specular sweep
        shimmerBand.startPoint = CGPoint(x: 0.0, y: 0.22)
        shimmerBand.endPoint = CGPoint(x: 1.0, y: 0.78)
        shimmerBand.frame = CGRect(x: -bandWidth, y: 0, width: bandWidth, height: pillBox.height)
        shimmerBand.contentsScale = currentScale

        // Subtle warm liquid wash across the full word pill that dissolves smoothly
        let tintLayer = CAGradientLayer()
        tintLayer.type = .axial
        tintLayer.colors = [
            CGColor(red: 1.00, green: 0.74, blue: 0.35, alpha: 0.13),
            CGColor(red: 1.00, green: 0.92, blue: 0.74, alpha: 0.16),
            CGColor(red: 1.00, green: 0.48, blue: 0.62, alpha: 0.13),
        ]
        tintLayer.locations = [0.0, 0.5, 1.0]
        tintLayer.startPoint = CGPoint(x: 0.0, y: 0.5)
        tintLayer.endPoint = CGPoint(x: 1.0, y: 0.5)
        tintLayer.frame = CGRect(origin: .zero, size: pillBox.size)
        tintLayer.contentsScale = currentScale

        clipLayer.addSublayer(tintLayer)
        clipLayer.addSublayer(shimmerBand)
        host.addSublayer(clipLayer)
        rootLayer.insertSublayer(host, below: caretContainer)

        activeShimmerCount += 1

        // Animate wave left-to-right + smooth envelope fade-out on GPU
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self, weak host] in
            host?.removeFromSuperlayer()
            guard let self else { return }
            self.activeShimmerCount = max(0, self.activeShimmerCount - 1)
            if self.activeShimmerCount == 0 && !self.caretVisible {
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

    private func spawnReducedMotionPulse(in localWordRect: CGRect) {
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
        pill.colors = [
            CGColor(red: 1.00, green: 0.74, blue: 0.35, alpha: 0.22),
            CGColor(red: 1.00, green: 0.92, blue: 0.74, alpha: 0.24),
            CGColor(red: 1.00, green: 0.52, blue: 0.64, alpha: 0.20),
        ]
        pill.startPoint = CGPoint(x: 0.0, y: 0.5)
        pill.endPoint = CGPoint(x: 1.0, y: 0.5)
        pill.frame = pillBox
        pill.cornerRadius = 5.5
        pill.contentsScale = currentScale
        rootLayer.insertSublayer(pill, below: caretContainer)

        activeShimmerCount += 1

        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self, weak pill] in
            pill?.removeFromSuperlayer()
            guard let self else { return }
            self.activeShimmerCount = max(0, self.activeShimmerCount - 1)
            if self.activeShimmerCount == 0 && !self.caretVisible {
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
                caretContainer.contentsScale = targetScale
                caretGlowLayer.contentsScale = targetScale
                caretBarLayer.contentsScale = targetScale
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
            if !self.caretVisible && self.activeShimmerCount == 0 {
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
