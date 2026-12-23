import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// A clip on the pasteboard of a drag: its words as text and as Markdown for an app that takes
/// those, and a file for one that takes files. All three are made when they are asked for, and the
/// gate is asked again for each.
final class TranscriptClipPromise: NSFilePromiseProvider, NSFilePromiseProviderDelegate {
    static let markdownType = NSPasteboard.PasteboardType("net.daringfireball.markdown")
    private static let textTypes: [NSPasteboard.PasteboardType] = [markdownType, .string]
    private static let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "yap.transcript.clip"
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 1
        return queue
    }()

    private var clip: TranscriptClip?
    private var gate = TranscriptGate.shared

    /// Nil when the clip may not be dragged.
    static func make(_ clip: TranscriptClip, gate: TranscriptGate = .shared) -> TranscriptClipPromise? {
        guard gate.refusal(for: clip.session, isAmbient: clip.isAmbient) == nil, let clip = clip.settled() else { return nil }
        let promise = TranscriptClipPromise()
        promise.clip = clip
        promise.gate = gate
        promise.fileType = (clip.hasAudio ? UTType.wav : .plainText).identifier
        promise.delegate = promise
        return promise
    }

    private var isAllowed: Bool {
        clip.map { gate.refusal(for: $0.session, isAmbient: $0.isAmbient) == nil } ?? false
    }

    // MARK: Text

    override func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        super.writableTypes(for: pasteboard) + Self.textTypes
    }

    override func writingOptions(
        forType type: NSPasteboard.PasteboardType, pasteboard: NSPasteboard
    ) -> NSPasteboard.WritingOptions {
        Self.textTypes.contains(type) ? .promised : super.writingOptions(forType: type, pasteboard: pasteboard)
    }

    override func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        guard Self.textTypes.contains(type) else { return super.pasteboardPropertyList(forType: type) }
        guard isAllowed, let clip = clip?.refreshed() else { return nil }
        return type == .string ? clip.plainText : clip.markdown
    }

    // MARK: The file

    func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        clip?.fileName ?? "Yap"
    }

    func operationQueue(for provider: NSFilePromiseProvider) -> OperationQueue { Self.queue }

    func filePromiseProvider(
        _ provider: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping (Error?) -> Void
    ) {
        do {
            try fulfil(at: url)
            completionHandler(nil)
        } catch {
            // The kind of failure only.
            Log.info("transcript clip: not exported (\(error is TranscriptGate.Refusal ? "locked" : "failed"))")
            completionHandler(error)
        }
    }

    func fulfil(at url: URL) throws {
        guard let clip else { throw TranscriptClip.Failure.gone }
        try gate.check(clip.session, isAmbient: clip.isAmbient)
        let data = try clip.export()
        try gate.check(clip.session, isAmbient: clip.isAmbient)
        try TranscriptClip.write(data, to: url, isAllowed: { isAllowed })
    }
}

/// The grip at the end of a transcript line: drag it out of the window, or Force Click it to
/// bookmark the line.
struct TranscriptDragHandle: NSViewRepresentable {
    let clip: TranscriptClip
    var onForceClick: () -> Void = {}

    static let size = CGSize(width: 14, height: 14)

    func makeNSView(context: Context) -> TranscriptDragView { TranscriptDragView() }

    func updateNSView(_ view: TranscriptDragView, context: Context) {
        view.clip = clip
        view.action = onForceClick
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: TranscriptDragView, context: Context) -> CGSize? { Self.size }
}

final class TranscriptDragView: ForceClickView, NSDraggingSource {
    var clip: TranscriptClip?
    private var pressedAt: NSPoint?
    private static let symbol = NSImage(systemSymbolName: "line.3.horizontal", accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: 9.5, weight: .regular).applying(.init(paletteColors: [.secondaryLabelColor])))

    override init(frame: NSRect) {
        super.init(frame: frame)
        toolTip = "Drag this line into another app, or Force Click to bookmark it"
        setAccessibilityElement(true)
        setAccessibilityRole(.handle)
        setAccessibilityLabel("Drag line out")
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let symbol = Self.symbol else { return }
        let size = symbol.size
        symbol.draw(in: NSRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2, width: size.width, height: size.height))
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        pressedAt = event.locationInWindow
    }

    override func mouseUp(with event: NSEvent) { pressedAt = nil }

    override func pressed(stage: Int) {
        // A deep press is not the start of a drag.
        if stage >= 2 { pressedAt = nil }
        super.pressed(stage: stage)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let from = pressedAt, hypot(event.locationInWindow.x - from.x, event.locationInWindow.y - from.y) > 3 else { return }
        pressedAt = nil
        guard let clip, let promise = TranscriptClipPromise.make(clip) else { return NSSound.beep() }
        let item = NSDraggingItem(pasteboardWriter: promise)
        let icon = NSWorkspace.shared.icon(for: UTType(promise.fileType) ?? .plainText)
        let place = convert(event.locationInWindow, from: nil)
        item.setDraggingFrame(NSRect(x: place.x - 16, y: place.y - 16, width: 32, height: 32), contents: icon)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    func draggingSession(
        _ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        // Not onto Yap's own decks, which would take it for a new attachment.
        context == .outsideApplication ? .copy : []
    }
}
