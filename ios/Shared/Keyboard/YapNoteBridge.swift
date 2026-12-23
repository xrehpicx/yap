import Foundation
import YapCore

/// Between the typing engine and the text field, as `YapEmojiSearchBridge` is. While a line is
/// written for a note the keys type into it here, and the app in front hears nothing of it.
/// Otherwise everything goes on to the field as it is.
///
/// To the typing engine the line is a document of its own, one that words are corrected in and
/// where nothing is learned (`YapKeyboardTypingSession.beginJotting`). It is in memory only, until
/// Return or the end of the writing puts it in the note.
final class YapNoteBridge: YapTextInputBridge {
    /// Of one line. It ends with a new one, not with letters that are dropped.
    static let longestLine = 1_000
    static let traits = YapTextFieldTraits(autocapitalizationKind: .sentences)

    private let field: YapEmojiSearchBridge
    /// `nil` when nothing is written.
    private var line: YapInMemoryTextBridge?
    /// The keys changed the line, or moved the cursor in it.
    var onChange: ((_ before: String, _ after: String) -> Void)?
    /// Return: the line is done, as `onChange` last had it.
    var onReturn: (() -> Void)?

    init(_ field: YapEmojiSearchBridge) { self.field = field }

    var isWriting: Bool { line != nil }
    /// The field's own, whatever the keys type into.
    var fieldIdentifier: String? { field.fieldIdentifier }
    func begin() { line = Self.emptyLine() }
    func end() { line = nil }

    private static func emptyLine() -> YapInMemoryTextBridge {
        let line = YapInMemoryTextBridge(documentIdentifier: "yap.note")
        line.maximumLength = longestLine
        return line
    }

    var documentContextBeforeInput: String? { line.map(\.textBeforeCursor) ?? field.documentContextBeforeInput }
    var documentContextAfterInput: String? { line.map(\.textAfterCursor) ?? field.documentContextAfterInput }
    var selectedText: String? { isWriting ? nil : field.selectedText }
    var hasText: Bool { line?.hasText ?? field.hasText }
    var documentIdentifier: String? { line?.documentIdentifier ?? field.documentIdentifier }

    func insertText(_ text: String) {
        guard line != nil else { return field.insertText(text) }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        for (index, words) in lines.enumerated() {
            if index > 0 {
                onReturn?()
                // Whoever took the line may have been the end of it.
                guard line != nil else { return }
                line = Self.emptyLine()
            }
            if !words.isEmpty {
                line?.insertText(String(words))
                changed()
            }
        }
    }

    /// At the start of the line there is nothing more to delete: never the text in the field.
    func deleteBackward() {
        guard let line else { return field.deleteBackward() }
        guard !line.textBeforeCursor.isEmpty else { return }
        line.deleteBackward()
        changed()
    }

    func adjustTextPosition(byCharacterOffset offset: Int) {
        guard let line else { return field.adjustTextPosition(byCharacterOffset: offset) }
        line.adjustTextPosition(byCharacterOffset: offset)
        changed()
    }

    private func changed() {
        if let line { onChange?(line.textBeforeCursor, line.textAfterCursor) }
    }

    var supportsMarkedText: Bool { !isWriting && field.supportsMarkedText }
    func setMarkedText(_ markedText: String, selectedRange: NSRange) {
        if !isWriting { field.setMarkedText(markedText, selectedRange: selectedRange) }
    }
    func unmarkText() {
        if !isWriting { field.unmarkText() }
    }
}
