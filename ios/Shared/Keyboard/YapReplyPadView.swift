import SwiftUI
import YapCore

/// What a lane shows in the keys' place: the Reply Pad, or the Pocket. The way back to the letters
/// is where it is in the drawers, and Insert is where Return was.
struct YapSilentPanelView: View {
    let panel: YapSilentTypingCoordinator.Panel
    @ObservedObject var silent: YapSilentTypingCoordinator
    let palette: YapKeyboardPalette
    let feedback: YapKeyboardFeedbackController

    var body: some View {
        VStack(spacing: 0) {
            Group {
                switch (panel, silent.eyesFree) {
                case (.replyPad, let lane?): YapReplyPad(model: lane.reply, palette: palette, feedback: feedback)
                case (.pocket, let lane?):
                    YapPocketPanel(pocket: lane.pocket, palette: palette, feedback: feedback) { lane.insertDraft($0) }
                case (_, nil): Color.clear
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            HStack(spacing: 6) {
                Button {
                    feedback.keyDown(.modifier)
                    silent.show(nil)
                } label: {
                    Text("ABC")
                        .font(.system(size: 16))
                        .foregroundStyle(palette.label)
                        .frame(width: 60, height: 42)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Letters")
                .accessibilityIdentifier("yap_silent_panel_close")
                Spacer(minLength: 0)
                if panel == .replyPad, let lane = silent.eyesFree {
                    YapReplyInsertKey(model: lane.reply, palette: palette) { lane.insertReply() }
                }
            }
            .padding(.horizontal, 3)
            .padding(.bottom, 2)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(panel == .replyPad ? "yap_reply_pad" : "yap_pocket_panel")
    }
}

// MARK: - The Reply Pad

/// What was copied and where the finger is, for as long as the pad is up.
@MainActor
final class YapReplyPadModel: ObservableObject {
    enum Phase: Equatable {
        /// The clipboard is being read. iOS may be asking the user whether it may.
        case reading
        /// There is nothing to answer. `isPrivate` for a password or a code, which is not kept.
        case nothing(isPrivate: Bool)
        case ready
    }

    @Published private(set) var phase = Phase.reading
    @Published private(set) var grid = YapStanceGrid()
    /// The message, on one line.
    @Published private(set) var message = ""
    /// Something Ambient heard that is about it.
    @Published var heard: String? {
        didSet { topic = heard.flatMap { YapStanceReplies.topic(of: source, heard: $0) } }
    }
    /// The message, all of it.
    private(set) var source = ""
    /// What the model wrote, and for which place.
    @Published private var written: (cell: YapStanceCell, text: String)?
    /// Which copy the message is.
    private(set) var copy: Int?
    /// Goes up each time the pad opens or closes: an answer to an earlier one is not for this one.
    private(set) var round = 0
    private var kind = YapStanceMessageKind.other
    /// What both of them are about: the pad's own replies name it.
    private var topic: String?

    var cell: YapStanceCell { grid.cell }

    /// The reply as it would go in. `nil` until there is something to answer.
    var text: String? {
        guard phase == .ready else { return nil }
        if let written, written.cell == cell { return written.text }
        return YapStanceReplies.reply(for: kind, about: topic, at: cell)
    }

    func begin() { clear() }

    /// Nothing of what was copied stays.
    func reset() { clear() }

    private func clear() {
        round += 1
        copy = nil
        kind = .other
        source = ""
        if written != nil { written = nil }
        // Asked for as the panel changes: what is so already is not said again.
        if phase != .reading { phase = .reading }
        if grid != YapStanceGrid() { grid = YapStanceGrid() }
        if !message.isEmpty { message = "" }
        if heard != nil { heard = nil }
    }

    func received(_ text: String, copy: Int) {
        self.copy = copy
        source = text
        kind = YapStanceMessageKind(message: text)
        message = YapStanceReplies.preview(of: text)
        phase = .ready
    }

    /// Shown once the finger is in that place.
    func wrote(_ text: String, for cell: YapStanceCell) {
        if phase == .ready { written = (cell, text) }
    }

    func receivedNothing(isPrivate: Bool) { phase = .nothing(isPrivate: isPrivate) }

    /// Returns whether it is another place now.
    func steer(to point: CGPoint, in size: CGSize) -> Bool {
        var next = grid
        guard next.steer(to: point, in: size) else { return false }
        grid = next
        return true
    }

    func move(answer: Int = 0, tone: Int = 0) { grid = YapStanceGrid(cell: cell.moved(answer: answer, tone: tone)) }
}

private struct YapReplyPad: View {
    @ObservedObject var model: YapReplyPadModel
    let palette: YapKeyboardPalette
    let feedback: YapKeyboardFeedbackController

    var body: some View {
        switch model.phase {
        case .reading:
            ProgressView().tint(palette.secondaryLabel)
        case .nothing(let isPrivate):
            VStack(spacing: 6) {
                Image(systemName: isPrivate ? "lock" : "doc.on.clipboard")
                    .font(.system(size: 22))
                Text(isPrivate ? "What You Copied Looks Private" : "Copy a Message First")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(palette.label)
                Text(isPrivate ? "Yap doesn’t read passwords or codes." : "Then tap Reply to answer it here.")
                    .font(.system(size: 13))
            }
            .foregroundStyle(palette.secondaryLabel)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 20)
            .accessibilityElement(children: .combine)
        case .ready:
            VStack(spacing: 5) {
                VStack(alignment: .leading, spacing: 1) {
                    line("arrowshape.turn.up.left", model.message, "Message")
                    if let heard = model.heard { line("waveform", heard, "Heard nearby") }
                }
                Text(model.text ?? "")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(palette.label)
                    .lineLimit(2)
                    .minimumScaleFactor(0.8)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, minHeight: 38)
                    .accessibilityLabel("Reply: \(model.text ?? "")")
                    .accessibilityIdentifier("yap_reply_text")
                YapStancePad(model: model, palette: palette, feedback: feedback)
            }
            .padding(.horizontal, 8)
            .padding(.top, 4)
        }
    }

    private func line(_ symbol: String, _ text: String, _ label: String) -> some View {
        Label(text, systemImage: symbol)
            .font(.system(size: 12))
            .foregroundStyle(palette.secondaryLabel)
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(label): \(text)")
    }
}

/// Nine places. A finger steers from wherever it lands, and where it lifts the reply stays.
private struct YapStancePad: View {
    @ObservedObject var model: YapReplyPadModel
    let palette: YapKeyboardPalette
    let feedback: YapKeyboardFeedbackController

    private static let gap: CGFloat = 4

    var body: some View {
        GeometryReader { proxy in
            VStack(spacing: Self.gap) {
                ForEach(YapStanceCell.Tone.allCases.reversed(), id: \.self) { tone in
                    HStack(spacing: Self.gap) {
                        ForEach(YapStanceCell.Answer.allCases, id: \.self) { place(YapStanceCell($0, tone)) }
                    }
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                if model.steer(to: drag.location, in: proxy.size) {
                    feedback.selectionChanged(now: YapKeyboardTypingSession.now())
                }
            })
        }
        // No is on the left in every language: the finger learns the place, and not the word.
        .environment(\.layoutDirection, .leftToRight)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Stance")
        .accessibilityValue(model.cell.title)
        .accessibilityHint("Swipe up or down for yes or no. Actions make it warmer or briefer.")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: model.move(answer: 1)
            case .decrement: model.move(answer: -1)
            @unknown default: break
            }
        }
        .accessibilityAction(named: "Warmer") { model.move(tone: 1) }
        .accessibilityAction(named: "Briefer") { model.move(tone: -1) }
        .accessibilityIdentifier("yap_stance_grid")
    }

    private func place(_ cell: YapStanceCell) -> some View {
        let isHere = cell == model.cell
        return RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(isHere ? palette.label : palette.key)
            .overlay {
                // The four ends say what the ways are, and the place the finger is on what it is.
                Text(isHere ? cell.title(isShort: true) : Self.name(of: cell))
                    .font(.system(size: 13, weight: isHere ? .semibold : .regular))
                    .foregroundStyle(isHere ? palette.backdrop : palette.keySecondaryLabel)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
    }

    private static func name(of cell: YapStanceCell) -> String {
        switch (cell.answer, cell.tone) {
        case (.no, .plain): return "No"
        case (.yes, .plain): return "Yes"
        case (.open, .warm): return "Warm"
        case (.open, .brief): return "Brief"
        case (.open, .plain): return "Maybe"
        default: return ""
        }
    }
}

/// In Return's place, and as wide.
private struct YapReplyInsertKey: View {
    @ObservedObject var model: YapReplyPadModel
    let palette: YapKeyboardPalette
    let insert: () -> Void

    var body: some View {
        Button(action: insert) {
            Text("Insert")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(palette.backdrop)
                .frame(width: 92, height: 38)
                .background(RoundedRectangle(cornerRadius: palette.cornerRadius, style: .continuous).fill(palette.label))
                .frame(height: 42)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(model.text == nil)
        .opacity(model.text == nil ? 0.35 : 1)
        .accessibilityIdentifier("yap_reply_insert")
    }
}
