import SwiftUI
import YapCore

/// Everything that can be done to the text, ten across, so that each sits over a key of the
/// keyboard's top row. A button squares off when it is on. Hold Undo to go forward again.
struct NoteToolsBar: View {
    let editing: YapNoteEditing
    let paper: YapNotePaper
    let edit: ((inout YapNoteEditing) -> Void) -> Void

    static let height: CGFloat = 46

    var body: some View {
        let styles = editing.styles
        let list = editing.list
        HStack(spacing: 0) {
            lineTool(styles)
            styleTool(.bold, "Bold", "bold", styles)
            styleTool(.italic, "Italic", "italic", styles)
            styleTool(.underline, "Underline", "underline", styles)
            styleTool(.strike, "Strikethrough", "strikethrough", styles)
            styleTool(.highlight, "Highlight", "highlighter", styles)
            listTool(.bullet, "Bulleted List", "list.bullet", isOn: list == .bullet)
            listTool(.number, "Numbered List", "list.number", isOn: list == .number)
            listTool(.todo, "Checklist", "checklist", isOn: list?.isBox == true)
            undoTool
        }
        // As far from the edges as the keys are.
        .padding(.horizontal, 3)
        .frame(height: Self.height)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("note_tools")
    }

    /// Normal, then title, then heading, and round again.
    private func lineTool(_ styles: Set<YapNoteStyle>) -> some View {
        let isTitle = styles.contains(.title), isHeading = styles.contains(.heading)
        return NoteTool(
            paper: paper, isOn: isTitle || isHeading, name: "Text Style", id: "line",
            value: isTitle ? "Title" : isHeading ? "Heading" : "Normal"
        ) {
            edit { $0.setLine(isTitle ? .heading : isHeading ? nil : .title) }
        } label: {
            Text("Aa")
                .font(.system(size: isTitle ? 19 : isHeading ? 16 : 14, weight: isTitle ? .black : isHeading ? .bold : .medium))
                .lineLimit(1)
                .fixedSize()
        }
    }

    private func styleTool(_ style: YapNoteStyle, _ name: String, _ symbol: String, _ styles: Set<YapNoteStyle>) -> some View {
        NoteTool(paper: paper, isOn: styles.contains(style), name: name, id: style.rawValue) {
            edit { $0.toggle(style) }
        } label: {
            Image(systemName: symbol)
        }
    }

    private func listTool(_ kind: YapNoteList, _ name: String, _ symbol: String, isOn: Bool) -> some View {
        NoteTool(paper: paper, isOn: isOn, name: name, id: "\(kind)") {
            edit { $0.setList(kind) }
        } label: {
            Image(systemName: symbol)
        }
    }

    private var undoTool: some View {
        NoteTool(
            paper: paper, isOn: false, name: "Undo", id: "undo", isEnabled: editing.canUndo || editing.canRedo,
            holdName: "Redo", onHold: { if editing.canRedo { edit { $0.redo() } } }
        ) {
            if editing.canUndo { edit { $0.undo() } }
        } label: {
            Image(systemName: "arrow.uturn.backward")
        }
    }
}

private struct NoteTool<Label: View>: View {
    let paper: YapNotePaper
    let isOn: Bool
    let name: String
    let id: String
    var value: String?
    var isEnabled = true
    var holdName: String?
    var onHold: (() -> Void)?
    let action: () -> Void
    @ViewBuilder let label: Label

    @State private var isPressed = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        label
            .font(.system(size: 16, weight: .medium))
            .foregroundStyle((isOn ? paper.accent.ink : paper.text).color.opacity(isEnabled ? (isOn ? 1 : 0.82) : 0.3))
            .frame(width: 34, height: 34)
            .background {
                RoundedRectangle(cornerRadius: isOn ? 10 : 17, style: .continuous)
                    .fill(paper.accent.color.opacity(isOn ? 1 : 0))
            }
            .scaleEffect(isPressed && !reduceMotion ? 0.84 : 1)
            .animation(.spring(response: 0.24, dampingFraction: 0.55), value: isPressed)
            .animation(.spring(response: 0.26, dampingFraction: 0.6), value: isOn)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .onTapGesture {
                guard isEnabled else { return }
                YapHaptics.light()
                action()
            }
            // Always there, so the button is the same view whether or not it can be held.
            .onLongPressGesture(minimumDuration: 0.4) {
                guard isEnabled else { return }
                YapHaptics.medium()
                (onHold ?? action)()
            } onPressingChanged: { isPressed = $0 && isEnabled }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(name)
            .accessibilityValue(value ?? "")
            .accessibilityAddTraits(isOn ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { if isEnabled { action() } }
            .accessibilityActions {
                if let holdName, let onHold { Button(holdName, action: onHold) }
            }
            .accessibilityIdentifier("note_tool_\(id)")
            .disabled(!isEnabled)
    }
}
