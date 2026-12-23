import AppKit
import SwiftUI

// MARK: - Rewrite the selection, previewed at the caret

final class SelectionRewriteModel: ObservableObject {
    enum Phase: Equatable {
        case working
        case ready(String)
    }

    @Published var phase: Phase?
    @Published var placement: CaretPlacement?
    var onAccept: (() -> Void)?
    var onDismiss: (() -> Void)?
}

/// Never takes the keyboard: the selection stays where it is in the other app. Return and Escape
/// reach it through Yap's key monitor.
private final class SelectionRewritePanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Rewrites the selected text with the local language model and shows the result beside it. Nothing
/// in the other app changes until it is accepted, and then only if the same text is still selected.
final class SelectionRewriteCapsule {
    enum Outcome: Equatable {
        case replaced
        /// The text could not be put back, for this reason, and is on the clipboard.
        case copied(CaretTargetRefusal)
        case unchanged
        case failed(String)
    }

    /// Rewrites text. Nil when the model could not answer.
    typealias Rewriter = @Sendable (_ text: String, _ bundleID: String?) async -> String?

    static let width: CGFloat = 400
    private static let longestText: CGFloat = 200

    let model = SelectionRewriteModel()
    let panel: NSPanel
    var onOutcome: ((Outcome) -> Void)?
    private let paster: CaretPaster
    private let rewrite: Rewriter
    /// The caret in a field, given the height of the primary display. Not on the main thread.
    private let caret: (AXUIElement, CGFloat) -> CGRect?
    private let copy: (String) -> Void
    private var target: RetainedCaretTarget?
    /// Counts rewrites, so an answer about an earlier one is dropped.
    private var round: UInt64 = 0
    private var isStarting = false
    private var isAccepting = false
    private var anchor: CGRect?
    private var work: Task<Void, Never>?

    init(
        paster: CaretPaster = CaretPaster(),
        rewrite: @escaping Rewriter = SelectionRewriteCapsule.localRewrite,
        caret: @escaping (AXUIElement, CGFloat) -> CGRect? = { CaretBounds.caret(of: $0, primaryHeight: $1).rect },
        copy: @escaping (String) -> Void = { text in
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
    ) {
        self.paster = paster
        self.rewrite = rewrite
        self.caret = caret
        self.copy = copy
        panel = SelectionRewritePanel(
            contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 60),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        let host = FirstClickHostingView(rootView: SelectionRewriteView(model: model))
        host.sizingOptions = []
        panel.contentView = host
        // Another Desktop: the selection is not in sight any more.
        FloatingOverlaySpaces.shared.adopt(panel, as: .chip) { [weak self] in self?.dismiss() }
        model.onAccept = { [weak self] in self?.accept() }
        model.onDismiss = { [weak self] in self?.dismiss() }
    }

    var isActive: Bool { isStarting || target != nil }

    /// A rewrite is on show, so Return is an answer to it.
    var isReady: Bool {
        if case .ready = model.phase { return target != nil }
        return false
    }

    /// Starts on the text selected now. `atCaret` off keeps the capsule at the bottom of the screen.
    func begin(atCaret: Bool) {
        dismiss()
        guard !isActive else { return }
        round &+= 1
        isStarting = true
        paster.capture { [weak self, round] result in
            guard let self, round == self.round else { return }
            switch result {
            case .failure(.notEditable): self.finish(.failed("Select some text to rewrite"))
            case .failure(.selectionTooLong): self.finish(.failed(Self.tooLong))
            case .failure(let refusal): self.finish(.failed(refusal.reason))
            case .success(let found): self.locate(found, atCaret: atCaret)
            }
        }
    }

    private static let tooLong = "That’s too much text to rewrite"

    /// Finds the caret of the field, and then starts.
    private func locate(_ found: RetainedCaretTarget, atCaret: Bool) {
        guard let text = found.selectedText, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            finish(.failed("Select some text to rewrite"))
            return
        }
        guard text.split(whereSeparator: \.isWhitespace).count <= DictationRewriter.maximumPolishWords else {
            finish(.failed(Self.tooLong))
            return
        }
        guard atCaret, !CaretBounds.isKnownUnreliable(bundleID: found.app.bundleID) else {
            start(text, in: found, anchor: nil)
            return
        }
        let height = TypingCoordinateMapper.primaryScreenHeight(), caret = caret
        CaretTargetQueue.ask(late: nil, { _ in caret(found.element, height) }) { [weak self, round] anchor in
            guard let self, round == self.round else { return }
            self.start(text, in: found, anchor: anchor)
        }
    }

    private func start(_ text: String, in found: RetainedCaretTarget, anchor: CGRect?) {
        isStarting = false
        target = found
        self.anchor = anchor
        show(.working)
        let rewrite = rewrite, bundleID = found.app.bundleID
        work = Task { @MainActor [weak self] in
            let answer = await rewrite(text, bundleID)
            guard !Task.isCancelled, let self, self.isActive else { return }
            guard let answer, !answer.isEmpty else {
                self.finish(.failed("The local AI model didn’t answer"))
                return
            }
            let result = Self.keepingEdges(of: text, around: answer)
            guard result != text else {
                self.finish(.unchanged)
                return
            }
            self.show(.ready(result))
        }
    }

    /// Puts the rewrite in place of the selection, if that is still the same text in the same place.
    func accept() {
        guard case .ready(let text) = model.phase, let target, !isAccepting else { return }
        isAccepting = true
        paster.paste(text, into: target, exactSelection: true) { [weak self, copy] refusal in
            if let refusal, refusal.allowsCopy { copy(text) }
            guard let self else { return }
            self.isAccepting = false
            self.finish(refusal.map { $0.allowsCopy ? .copied($0) : .failed($0.reason) } ?? .replaced)
        }
    }

    /// An accepted rewrite is on its way, and finishes by itself.
    func dismiss() {
        guard isActive, !isAccepting else { return }
        finish(nil)
    }

    private func finish(_ outcome: Outcome?) {
        round &+= 1
        isStarting = false
        work?.cancel()
        work = nil
        target = nil
        model.phase = nil
        panel.ignoresMouseEvents = true
        // The capsule shrinks into the caret before its window goes.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self, self.model.phase == nil else { return }
            self.panel.orderOut(nil)
        }
        if let outcome { onOutcome?(outcome) }
    }

    private func show(_ phase: SelectionRewriteModel.Phase) {
        let size = CGSize(width: Self.width, height: Self.height(for: phase) + CaretPlacement.margin * 2 + 6)
        let placement = anchor.flatMap {
            CaretPlacement.beside(caret: $0, size: size, displays: CaretPlacement.displays())
        }
        if let placement {
            panel.setFrame(placement.frame, display: true)
        } else if let visible = FloatingOverlaySpaces.activeScreen()?.visibleFrame {
            panel.setFrame(
                NSRect(origin: NSPoint(x: visible.midX - size.width / 2, y: visible.minY + 6), size: size), display: true)
        }
        model.placement = placement
        model.phase = phase
        // There is nothing to click until there is a rewrite.
        panel.ignoresMouseEvents = phase == .working
        panel.orderFrontRegardless()
    }

    // MARK: Text

    /// The model answers without the spaces and line breaks around the selection; they stay.
    static func keepingEdges(of original: String, around answer: String) -> String {
        let space = CharacterSet.whitespacesAndNewlines
        func isSpace(_ character: Character) -> Bool { character.unicodeScalars.allSatisfy(space.contains) }
        let head = original.prefix(while: isSpace)
        guard head.count < original.count else { return original }
        let tail = original.reversed().prefix(while: isSpace).reversed()
        return String(head) + answer.trimmingCharacters(in: space) + String(tail)
    }

    /// The model that polishes dictation, with the same checks on what it may change. It is started
    /// when it is not running, and never downloaded. Until it runs, the one in macOS answers.
    static let localRewrite: Rewriter = { text, bundleID in
        let words = text.split(whereSeparator: \.isWhitespace).count
        if await !SpeechRewriter.shared.isRunning, SystemLanguagePolisher.shared.isOpen {
            await SpeechRewriter.shared.prewarm(while: { true })
        } else {
            guard await SpeechRewriter.shared.ensureReady(maxWaitSeconds: 25, allowDownload: false) else { return nil }
        }
        return await DictationRewriter.polishIfAnswered(
            text, style: .forApp(bundleIdentifier: bundleID),
            // Without this a selection of a few words would come back untouched, unread.
            formattingRaw: words < DictationRewriter.minimumPolishWords,
            timeoutSeconds: 20, logsRejectedWords: false, startsEngine: false)
    }

    // MARK: Size

    static let textSize: CGFloat = 13
    static let textInset: CGFloat = 14
    static let footer: CGFloat = 34

    static func textHeight(_ text: String) -> CGFloat {
        let room = width - CaretPlacement.margin * 2 - textInset * 2
        let bounds = (text as NSString).boundingRect(
            with: CGSize(width: room - 2, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: NSFont.systemFont(ofSize: textSize)])
        return min(longestText, ceil(bounds.height) + 4)
    }

    static func height(for phase: SelectionRewriteModel.Phase) -> CGFloat {
        switch phase {
        case .working: return 34
        case .ready(let text): return textHeight(text) + 12 + footer
        }
    }
}

struct SelectionRewriteView: View {
    @ObservedObject var model: SelectionRewriteModel
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var alignment: Alignment { model.placement?.alignment ?? .bottom }

    var body: some View {
        ZStack(alignment: alignment) {
            if let phase = model.phase {
                card(phase).transition(
                    model.placement?.transition(reduceMotion: reduceMotion)
                        ?? .scale(scale: 0.85, anchor: .bottom).combined(with: .opacity))
            }
        }
        .padding(CaretPlacement.margin)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
        .animation(.spring(response: 0.3, dampingFraction: 0.82), value: model.phase)
    }

    private func card(_ phase: SelectionRewriteModel.Phase) -> some View {
        let ink = Palette.ink(scheme)
        let shape = phase == .working
            ? RoundedRectangle(cornerRadius: 17, style: .circular) : RoundedRectangle(cornerRadius: 16, style: .continuous)
        return Group {
            switch phase {
            case .working:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small).scaleEffect(0.8)
                    Text("Rewriting…").font(.system(size: 12.5, weight: .medium)).foregroundStyle(ink)
                }
                .padding(.horizontal, 14)
                .frame(height: 34)
            case .ready(let text):
                VStack(spacing: 0) {
                    ScrollView {
                        Text(text)
                            .font(.system(size: SelectionRewriteCapsule.textSize))
                            .foregroundStyle(ink)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(height: SelectionRewriteCapsule.textHeight(text))
                    .padding(.horizontal, SelectionRewriteCapsule.textInset)
                    .padding(.top, 10)
                    HStack(spacing: 6) {
                        Spacer(minLength: 0)
                        key("Dismiss", "esc", filled: false) { model.onDismiss?() }
                        key("Replace", "return", filled: true) { model.onAccept?() }
                    }
                    .padding(.horizontal, 8)
                    .frame(height: SelectionRewriteCapsule.footer)
                }
            }
        }
        .background(Palette.paper(scheme), in: shape)
        .overlay(shape.strokeBorder(
            scheme == .dark ? Color.white.opacity(0.12) : Color.black.opacity(0.08), lineWidth: 0.5))
        .shadow(color: .black.opacity(scheme == .dark ? 0.35 : 0.16), radius: 9, y: 4)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Rewrite")
    }

    private func key(_ title: String, _ symbol: String, filled: Bool, action: @escaping () -> Void) -> some View {
        let ink = Palette.ink(scheme)
        return Button(action: action) {
            HStack(spacing: 5) {
                Text(title).font(.system(size: 11.5, weight: .semibold))
                Image(systemName: symbol == "esc" ? "escape" : "return").font(.system(size: 9.5, weight: .semibold)).opacity(0.7)
            }
            .fixedSize()
            .foregroundStyle(filled ? Color.white : ink)
            .padding(.horizontal, 9)
            .frame(height: 22)
            .background(Capsule().fill(filled ? Palette.accent : ink.opacity(0.08)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(filled ? "Replace the selection (Return)" : "Keep the original (Esc)")
        .accessibilityLabel(title)
    }
}
