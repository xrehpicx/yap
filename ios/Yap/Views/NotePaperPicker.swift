import SwiftUI
import UIKit
import YapCore

/// The row over a note's tools: its paper on the left, whatever the page has to say in the
/// middle, and the microphone on the right.
///
/// The paper is a dot that rolls out over the row into all of them. Tap it to pick one, or hold
/// it and slide: the note takes each paper as the finger passes over it, and pulling well away
/// is a change of mind.
struct NotePaperPicker<Content: View>: View {
    let index: Int
    let isDark: Bool
    /// Where the cursor is. Once it moves, somebody is back to writing.
    let cursor: YapNoteSelection
    let choose: (Int) -> Void
    @ViewBuilder let content: Content

    @State private var isOpen = false
    /// Where the finger is on the row. `nil` with no finger on it.
    @State private var finger: CGFloat?
    @State private var touch: Touch?
    @State private var holdTask: Task<Void, Never>?
    @State private var closeTask: Task<Void, Never>?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// A finger that came down on the dot.
    private struct Touch {
        var before: Int
        var wasOpen: Bool
        var isSliding = false
        var isHeld = false
    }

    static var height: CGFloat { 44 }
    private let space = "note-paper-row"
    private let dotRadius: CGFloat = 11
    /// How far a finger goes before it is sliding, and how far off the row it is a change of mind.
    private let slop: CGFloat = 8
    private let away: CGFloat = 90

    private var paper: YapNotePaper { .paper(index, isDark: isDark) }

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            ZStack(alignment: .leading) {
                HStack(spacing: 8) {
                    dot(width: width)
                    content.frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: .infinity)
                row(width: width)
            }
        }
        .frame(height: Self.height)
        .coordinateSpace(.named(space))
        // Out of the way of what is written.
        .onChange(of: cursor) { _, _ in
            if isOpen, touch == nil { close() }
        }
    }

    // MARK: - The Dot

    private func dot(width: CGFloat) -> some View {
        NotePaperDot(paper: paper, isPlain: isPlain(index), on: paper.text, radius: dotRadius)
            .frame(width: Self.height, height: Self.height)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .named(space))
                    .onChanged { touched($0, width: width) }
                    .onEnded { _ in lifted() }
            )
            .accessibilityElement()
            .accessibilityLabel("Paper")
            .accessibilityValue(paper.name)
            .accessibilityAddTraits(.isButton)
            .accessibilityHint("Swipe up or down for another paper")
            .accessibilityAdjustableAction { direction in
                choose(turned(by: direction == .increment ? 1 : -1))
            }
            .accessibilityAction { isOpen ? close() : open() }
            .accessibilityIdentifier("note_paper_button")
    }

    private func touched(_ value: DragGesture.Value, width: CGFloat) {
        if touch == nil {
            touch = Touch(before: index, wasOpen: isOpen)
            closeTask?.cancel()
            holdTask = Task {
                try? await Task.sleep(for: .milliseconds(200))
                guard !Task.isCancelled else { return }
                touch?.isHeld = true
                open()
            }
        }
        // Nothing changes until the finger leaves the dot it came down on.
        if touch?.isSliding == false, abs(value.translation.width) > slop {
            touch?.isSliding = true
            holdTask?.cancel()
            open()
        }
        guard let touch, touch.isSliding else { return }
        if abs(value.location.y - Self.height / 2) > away {
            withAnimation(.easeOut(duration: 0.15)) { finger = nil }
            if index != touch.before {
                choose(touch.before)
                YapHaptics.light()
            }
        } else {
            slide(to: value.location.x, width: width)
        }
    }

    private func lifted() {
        holdTask?.cancel()
        guard let touch else { return }
        self.touch = nil
        withAnimation(.easeOut(duration: 0.15)) { finger = nil }
        if touch.isSliding {
            closeSoon()
        } else if !touch.isHeld {
            touch.wasOpen ? close() : open()
        }
        // Held and let go without a slide leaves them out to tap.
    }

    // MARK: - The Row

    private func row(width: CGFloat) -> some View {
        let slot = width / CGFloat(YapNotePaper.count)
        let home = Self.height / 2
        return ZStack(alignment: .topLeading) {
            Capsule()
                .fill(paper.text.over(paper.sheet, opacity: 0.13).color)
                .frame(width: isOpen ? width : Self.height, height: Self.height)
                .opacity(isOpen ? 1 : 0)
            ForEach(0..<YapNotePaper.count, id: \.self) { place in
                let rest = slot * (CGFloat(place) + 0.5)
                // The ones under the finger grow and push the others aside.
                let off = finger.map { (rest - $0) / slot }
                let near = off.map { exp(-$0 * $0 * 0.6) } ?? 0
                let push = off.map { slot * 0.32 * $0 * exp(-$0 * $0 * 0.25) } ?? 0
                let radius = min(slot * 0.37, 10) * (1 + 0.5 * near)
                let paper = YapNotePaper.paper(place, isDark: isDark)
                let x = min(max(rest + push, radius), width - radius)
                NotePaperDot(
                    paper: paper, isPlain: isPlain(place), on: self.paper.text, radius: radius, isChosen: place == current
                )
                .scaleEffect(isOpen ? 1 : 0.2)
                .opacity(isOpen ? 1 : 0)
                .position(x: isOpen ? x : home, y: Self.height / 2)
                // The far ones arrive last.
                .animation(
                    reduceMotion ? .easeOut(duration: 0.15)
                        : isOpen ? .spring(response: 0.34, dampingFraction: 0.74).delay(Double(rest / width) * 0.09)
                        : .easeOut(duration: 0.15),
                    value: isOpen
                )
            }
        }
        .frame(width: width, height: Self.height)
        .contentShape(Capsule())
        .gesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .named(space))
                .onChanged {
                    closeTask?.cancel()
                    slide(to: $0.location.x, width: width)
                }
                .onEnded { _ in
                    withAnimation(.easeOut(duration: 0.15)) { finger = nil }
                    closeSoon()
                }
        )
        .allowsHitTesting(isOpen && touch == nil)
        // The dot says all of this.
        .accessibilityHidden(true)
    }

    private var current: Int { turned(by: 0) }

    private func turned(by steps: Int) -> Int {
        let count = YapNotePaper.count
        return (((index + steps) % count) + count) % count
    }

    /// The plain one is a ring: a full dot of its colour would not be seen on its own sheet.
    private func isPlain(_ index: Int) -> Bool { index % YapNotePaper.count == 0 }

    private func slide(to x: CGFloat, width: CGFloat) {
        if finger == nil {
            withAnimation(.spring(response: 0.2, dampingFraction: 0.6)) { finger = x }
        } else {
            finger = x
        }
        let next = YapNotePaper.index(atX: Double(x), width: Double(width))
        guard next != current else { return }
        choose(next)
        UISelectionFeedbackGenerator().selectionChanged()
    }

    private func open() {
        guard !isOpen else { return }
        YapHaptics.light()
        withAnimation(.spring(response: 0.34, dampingFraction: 0.8)) { isOpen = true }
    }

    private func close() {
        closeTask?.cancel()
        withAnimation(.easeOut(duration: 0.15)) { isOpen = false }
    }

    /// Long enough after to see where it landed.
    private func closeSoon() {
        closeTask?.cancel()
        closeTask = Task {
            try? await Task.sleep(for: .milliseconds(110))
            guard !Task.isCancelled else { return }
            close()
        }
    }
}

/// A paper's colour to pick it by. The chosen one has a dot in it.
private struct NotePaperDot: View {
    let paper: YapNotePaper
    let isPlain: Bool
    /// The ink of the sheet it is on.
    let on: YapNoteColor
    let radius: CGFloat
    var isChosen = false

    var body: some View {
        ZStack {
            if isPlain {
                Circle().strokeBorder(on.color.opacity(0.8), lineWidth: radius * 0.32)
            } else {
                Circle().fill(paper.swatch.color)
                // On a sheet of its own colour it still has an edge.
                Circle().strokeBorder(on.color.opacity(0.3), lineWidth: 1)
            }
            if isChosen {
                Circle()
                    .fill(isPlain ? on.color : paper.swatch.ink.color.opacity(0.85))
                    .frame(width: radius * 0.68, height: radius * 0.68)
            }
        }
        .frame(width: radius * 2, height: radius * 2)
    }
}
