import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

/// The cards of this Mac: one window for a Glimpse, a Postcard or a Day Sheet. There is no leave to make one
/// while Privacy Mute, the Ambient Vault or the screen lock is on, and the first of them, or a Forget, takes
/// the window away with everything that was made in it.
@MainActor
final class DayCardDesk: NSObject, ObservableObject, NSWindowDelegate {
    static let shared = DayCardDesk()

    /// Leave to make a card, asked anew each time. None until the app has said how to ask.
    var pass: () -> MacPrivacyPass? = { nil }
    /// Goes up when something was locked or forgotten, for the chord in the timeline to go too.
    @Published private(set) var closings = 0
    private(set) var model: DayCardModel?
    private var panel: NSPanel?

    var isOpen: Bool { panel?.isVisible ?? false }

    /// Main thread. Something was locked or forgotten.
    func privacyClosed() {
        closings += 1
        model?.end()
        panel?.close()
        DayCardStaging.removeAll()
    }

    func open(_ subject: DayCardModel.Subject, previews: [String: YapCardImage] = [:], store: AppStore?) {
        guard let pass = pass() else { return NSSound.beep() }
        panel?.close()
        let model = DayCardModel(subject, pass: pass, previews: previews, store: store)
        model.onEnd = { [weak self] in self?.panel?.close() }
        self.model = model
        let panel = DayCardPanel(isSheet: model.kind == .daySheet)
        FloatingOverlaySpaces.shared.adopt(panel, as: .card)
        panel.delegate = self
        panel.contentView = NSHostingView(rootView: DayCardView(model: model))
        panel.center()
        self.panel = panel
        panel.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        model?.onEnd = nil
        model?.end()
        model = nil
        panel?.contentView = nil
        panel?.delegate = nil
        panel = nil
        DayCardStaging.removeAll()
    }
}

private final class DayCardPanel: NSPanel {
    init(isSheet: Bool) {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: isSheet ? 620 : 600, height: isSheet ? 860 : 720),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView, .nonactivatingPanel], backing: .buffered, defer: true)
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        becomesKeyOnlyIfNeeded = false
        isReleasedWhenClosed = false
        minSize = NSSize(width: 480, height: 520)
        animationBehavior = .documentWindow
        title = isSheet ? "Day Sheet" : "Card"
    }

    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { close() }
}

// MARK: - Model

@MainActor
final class DayCardModel: ObservableObject {
    enum Kind: String, CaseIterable, Identifiable, Sendable {
        case glimpse, postcard, daySheet

        var id: String { rawValue }
        var title: String {
            switch self {
            case .glimpse: return "Glimpse"
            case .postcard: return "Postcard"
            case .daySheet: return "Day Sheet"
            }
        }
        var file: YapCardFile {
            switch self {
            case .glimpse: return .glimpse
            case .postcard: return .postcard
            case .daySheet: return .daySheet
            }
        }
    }

    enum Subject {
        /// `place` is where it was, when Trace knows, and whether that is a town.
        case photo(DayCardSource.Picture, as: Kind, place: (label: String, isTown: Bool)?)
        case day(DayCardSource)
    }

    @Published var kind: Kind { didSet { if kind != oldValue { redraw() } } }
    @Published var words = "" { didSet { if words != oldValue { redraw(after: 0.2) } } }
    @Published var place = "" { didSet { if place != oldValue { redraw(after: 0.2) } } }
    @Published var showsWords = true { didSet { if showsWords != oldValue { redraw() } } }
    /// One, or a postcard's front and back.
    @Published private(set) var faces: [NSImage] = []
    @Published private(set) var isFailed = false
    @Published private(set) var isOver = false
    @Published private(set) var isBusy = false
    @Published private(set) var notice: String?
    var onEnd: (() -> Void)?

    private(set) var knownPlace: String?
    let hasWords: Bool
    private let pass: MacPrivacyPass
    private var subject: Subject?
    private var previews: [String: YapCardImage]
    /// What the page that is shown is made of: what is exported is that, and nothing newer or older.
    private var made: Made?
    private var drawing: Task<Void, Never>?
    private var work: Task<Void, Never>?
    private weak var savePanel: NSSavePanel?
    private var watching: Set<AnyCancellable> = []

    private enum Made: Sendable {
        case photo(YapPhotoCard, YapCardImage, Kind)
        case day(YapDaySheet, [YapCardImage])

        func faces(_ scale: YapCardRenderer.Scale) -> [CGImage] {
            switch self {
            case .photo(let card, let photo, .postcard):
                return YapCardRenderer.Side.allCases.compactMap { YapCardRenderer.postcard(card, photo: photo.image, side: $0, scale: scale) }
            case .photo(let card, let photo, _):
                return [YapCardRenderer.glimpse(card, photo: photo.image, scale: scale)].compactMap { $0 }
            case .day(let sheet, let photos):
                return [YapCardRenderer.daySheet(sheet, photos: photos.map(\.image), scale: scale)].compactMap { $0 }
            }
        }

        func files(pdf: Bool) -> [Data] {
            if pdf, case .day(let sheet, let photos) = self {
                return [YapCardRenderer.daySheetPDF(sheet, photos: photos.map(\.image))].compactMap { $0 }
            }
            return faces(.print).compactMap(YapCardRenderer.png)
        }
    }

    init(_ subject: Subject, pass: MacPrivacyPass, previews: [String: YapCardImage] = [:], store: AppStore? = nil) {
        self.subject = subject
        self.pass = pass
        self.previews = previews
        let sessions: Set<String>, ids: Set<String>
        switch subject {
        case .photo(let picture, let kind, let place):
            self.kind = kind == .daySheet ? .glimpse : kind
            words = YapCardWords.clean(picture.caption) ?? ""
            knownPlace = place?.label
            self.place = place?.isTown == true ? place?.label ?? "" : ""
            hasWords = false
            sessions = []
            ids = [picture.id]
        case .day(let source):
            kind = .daySheet
            knownPlace = nil
            hasWords = source.hasWords
            sessions = source.sessionIDs
            ids = Set(source.pictures.map(\.id))
        }
        // A photo that is locked, redacted or forgotten while it is on a card takes the card with it.
        // A picture attached on this Mac is told of by its own name.
        for name in [AmbientPhotoImageCache.withdrawn, AmbientAttachmentThumbnailCache.withdrawn] {
            NotificationCenter.default.publisher(for: name)
                .sink { @Sendable [weak self] note in
                    guard let gone = note.object as? Set<String>, !gone.isDisjoint(with: ids) else { return }
                    Self.onMain { [weak self] in self?.end() }
                }
                .store(in: &watching)
        }
        // So does a moment that is sealed or deleted.
        store?.$meetingSessions.dropFirst().sink { @Sendable [weak self] next in
            let open = Set(next.lazy.filter { !$0.isEncrypted }.map(\.id))
            if !sessions.isSubset(of: open) { Self.onMain { [weak self] in self?.end() } }
        }
        .store(in: &watching)
        redraw()
    }

    /// At once on the main thread, so that nothing is drawn in between, and as soon as it can be from another.
    private nonisolated static func onMain(_ work: @escaping @MainActor @Sendable () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated { work() }
        } else {
            DispatchQueue.main.async { MainActor.assumeIsolated { work() } }
        }
    }

    private var mayGoOn: Bool {
        guard !isOver, pass.isValid else {
            end()
            return false
        }
        return true
    }

    /// Drops every picture, word and file, and has the window closed.
    func end() {
        guard !isOver else { return }
        isOver = true
        drawing?.cancel()
        work?.cancel()
        savePanel?.cancel(nil)
        watching = []
        subject = nil
        made = nil
        previews = [:]
        faces = []
        words = ""
        place = ""
        knownPlace = nil
        notice = nil
        onEnd?()
    }

    // MARK: Drawing

    private func redraw(after wait: Double = 0) {
        drawing?.cancel()
        // What is shared is never older than what is shown.
        made = nil
        guard !isOver, let subject, mayGoOn else { return }
        let kind = kind, words = words, place = place, showsWords = showsWords, pass = pass, previews = previews
        drawing = Task { [weak self] in
            if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
            guard !Task.isCancelled else { return }
            let result = await Task.detached(priority: .userInitiated) { () -> (Made, [YapCardImage])? in
                func read(_ picture: DayCardSource.Picture) -> YapCardImage? {
                    guard pass.isValid, !picture.isLocked else { return nil }
                    return previews[picture.id] ?? picture.read(maxPixels: 2_048).map(YapCardImage.init(image:))
                }
                let made: Made
                switch subject {
                case .photo(let picture, _, _):
                    guard let photo = read(picture) else { return nil }
                    let date = YapCardDate(picture.capturedAt, hasTime: true)
                    made = .photo(YapPhotoCard(date: date, place: place, words: YapCardWords(caption: words)), photo, kind)
                case .day(let source):
                    // One that cannot be read is left out, and the day still has its page.
                    let photos = source.picked.compactMap(read)
                    let chord = YapDayChord(samples: photos.map { YapCardRenderer.samples($0.image) }, events: source.events, on: source.day)
                    made = .day(source.sheet(chord: chord, hasQuote: showsWords), photos)
                }
                guard pass.isValid else { return nil }
                return (made, made.faces(.preview).map(YapCardImage.init(image:)))
            }.value
            guard let self, !Task.isCancelled, self.mayGoOn else { return }
            self.made = result?.0
            self.faces = result?.1.map { MediaImages.nsImage($0.image) } ?? []
            self.isFailed = self.faces.isEmpty
        }
    }

    // MARK: Ways out

    private var fileName: String {
        switch subject {
        case .photo(let picture, _, _): return kind.file.name(day: YapCardDate(picture.capturedAt, hasTime: false).day)
        case .day(let source): return kind.file.name(day: YapCardDate(source.day, hasTime: false).day)
        case nil: return kind.file.rawValue
        }
    }

    /// Makes the files and hands them over, unless something was locked by then.
    private func export(pdf: Bool = false, _ then: @escaping @MainActor (DayCardModel, [Data]) -> Void) {
        guard !isBusy, mayGoOn, let made else { return }
        isBusy = true
        work = Task { [weak self] in
            let files = await Task.detached(priority: .userInitiated) { made.files(pdf: pdf) }.value
            guard let self, !Task.isCancelled else { return }
            self.isBusy = false
            guard self.mayGoOn else { return }
            guard !files.isEmpty else { return self.say("That couldn’t be made") }
            then(self, files)
        }
    }

    func share(pdf: Bool = false, from view: NSView) {
        let name = fileName
        export(pdf: pdf) { [weak view] model, files in
            guard let view, view.window != nil, let urls = DayCardStaging.stage(files, name: name, ext: pdf ? "pdf" : "png") else { return }
            NSSharingServicePicker(items: urls).show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
        }
    }

    /// Onto this Mac's clipboard and no other device's: one picture, the side that is shown.
    func copy(back: Bool = false) {
        export { model, files in
            guard let data = back ? files.last : files.first else { return }
            NSPasteboard.general.prepareForNewContents(with: .currentHostOnly)
            NSPasteboard.general.setData(data, forType: .png)
            model.say("Copied")
        }
    }

    func save(pdf: Bool = false) {
        guard mayGoOn else { return }
        let panel = NSSavePanel(), ext = pdf ? "pdf" : "png"
        panel.nameFieldStringValue = "\(fileName).\(ext)"
        if let type = UTType(filenameExtension: ext) { panel.allowedContentTypes = [type] }
        savePanel = panel
        panel.begin { [weak self] response in
            MainActor.assumeIsolated {
                guard let self, response == .OK, let url = panel.url else { return }
                self.export(pdf: pdf) { model, files in
                    // The back of a postcard goes beside its front.
                    let back = url.deletingPathExtension().lastPathComponent + "-back.\(ext)"
                    let places = [url, url.deletingLastPathComponent().appendingPathComponent(back, isDirectory: false)]
                    let isSaved = zip(files, places).allSatisfy { data, place in
                        (try? data.write(to: place, options: place == url ? .atomic : [.withoutOverwriting])) != nil
                    }
                    model.say(isSaved ? "Saved" : "Yap couldn’t save it there")
                }
            }
        }
    }

    private func say(_ text: String) {
        notice = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in if self?.notice == text { self?.notice = nil } }
    }
}

// MARK: - View

struct DayCardView: View {
    @ObservedObject var model: DayCardModel
    @State private var showsBack = false
    @State private var anchor = DayCardAnchor.Holder()
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isDay: Bool { model.kind == .daySheet }
    private var back: NSImage? { model.faces.count > 1 ? model.faces[1] : nil }

    var body: some View {
        VStack(spacing: 0) {
            Group {
                if isDay {
                    Text("Day Sheet").font(.system(size: 13, weight: .semibold))
                } else {
                    Picker("Card", selection: $model.kind) {
                        Text("Glimpse").tag(DayCardModel.Kind.glimpse)
                        Text("Postcard").tag(DayCardModel.Kind.postcard)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                }
            }
            .frame(height: 40)
            preview
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.horizontal, 28)
                .padding(.vertical, 14)
            Rectangle().fill(Surface.hairline(scheme)).frame(height: 1)
            VStack(spacing: 10) {
                if isDay {
                    if model.hasWords { Toggle("Show what was said", isOn: $model.showsWords).toggleStyle(.checkbox).frame(maxWidth: .infinity, alignment: .leading) }
                } else {
                    fields
                }
                actions
            }
            .font(.system(size: 12.5))
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
        }
        .background(Palette.paper(scheme).ignoresSafeArea())
        .ignoresSafeArea(edges: .top)
        .onChange(of: model.kind) { _, _ in showsBack = false }
    }

    @ViewBuilder
    private var preview: some View {
        if let front = model.faces.first {
            let flipped = showsBack && back != nil
            ZStack {
                face(front)
                    .opacity(flipped ? 0 : 1)
                    .rotation3DEffect(.degrees(!reduceMotion && flipped ? 180 : 0), axis: (0, 1, 0), perspective: 0.35)
                if let back {
                    face(back)
                        .opacity(flipped ? 1 : 0)
                        .rotation3DEffect(.degrees(!reduceMotion && !flipped ? -180 : 0), axis: (0, 1, 0), perspective: 0.35)
                }
            }
            .onTapGesture { turn() }
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isImage)
            .accessibilityLabel(model.kind.title + (back == nil ? "" : showsBack ? ", back" : ", front"))
        } else if model.isFailed {
            Text("This photo can’t be read right now.").foregroundStyle(.secondary)
        } else {
            Color.clear
        }
    }

    private func face(_ image: NSImage) -> some View {
        Image(nsImage: image)
            .resizable()
            .interpolation(.high)
            .aspectRatio(contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 3, style: .continuous).strokeBorder(Color.black.opacity(0.08), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.16), radius: 10, y: 4)
    }

    private func turn() {
        guard back != nil else { return }
        withAnimation(reduceMotion ? .easeInOut(duration: 0.2) : .spring(duration: 0.5, bounce: 0.12)) { showsBack.toggle() }
    }

    private var fields: some View {
        HStack(spacing: 8) {
            TextField("Add a line", text: $model.words)
                .accessibilityLabel("Words on the card")
            TextField("Add a place", text: $model.place)
                .frame(width: 150)
                .accessibilityLabel("Place on the card")
            if let known = model.knownPlace, model.place != known {
                Button(known) { model.place = known }
                    .buttonStyle(QuietButtonStyle())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help("Put \(known) on the card")
            }
        }
        .textFieldStyle(.roundedBorder)
    }

    private var actions: some View {
        HStack(spacing: 8) {
            if model.kind == .postcard {
                Button(showsBack ? "Show Front" : "Show Back") { turn() }.buttonStyle(MatteButtonStyle()).disabled(back == nil)
            }
            if let notice = model.notice { Text(notice).foregroundStyle(.secondary).lineLimit(1) }
            Spacer(minLength: 8)
            Button("Copy") { model.copy(back: showsBack) }.buttonStyle(MatteButtonStyle()).keyboardShortcut("c", modifiers: [.command, .shift])
            Button("Save…") { model.save() }.buttonStyle(MatteButtonStyle())
            if isDay { Button("Save PDF…") { model.save(pdf: true) }.buttonStyle(MatteButtonStyle()) }
            Button("Share") { if let view = anchor.view { model.share(from: view) } }
                .buttonStyle(MatteButtonStyle(prominent: true))
                .background { DayCardAnchor(holder: anchor) }
        }
        .disabled(model.isBusy || model.faces.isEmpty)
    }
}

/// The view the share sheet points at.
private struct DayCardAnchor: NSViewRepresentable {
    final class Holder { weak var view: NSView? }
    let holder: Holder

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        holder.view = view
        return view
    }
    func updateNSView(_ view: NSView, context: Context) { holder.view = view }
}

// MARK: - In the Timeline

/// The Day Chord over the day's cards, and the way to its Day Sheet. It takes no room while something is
/// locked.
struct DayChordLine: View {
    let source: DayCardSource
    var previews: [String: YapCardImage] = [:]
    /// Muted or sealed, as far as the page knows. The pass is asked as well.
    let isLocked: Bool
    let onOpen: () -> Void

    @ObservedObject private var desk = DayCardDesk.shared
    @State private var chord: (key: String, value: YapDayChord)?
    @Environment(\.colorScheme) private var scheme

    private var key: String { "\(source.key)|\(isLocked)|\(desk.closings)" }

    var body: some View {
        // Never another day's, not for one frame, and nothing from before the last lock.
        let shown = chord.flatMap { $0.key == key ? $0.value : nil }
        Group {
            if let shown, !isLocked {
                HStack(spacing: 12) {
                    YapDayChordStrip(shown, ink: Color.primary, band: 4) { name in
                        MeetingEmotion(rawValue: name).map { VibePalette.mood($0, scheme) }
                    }
                    .frame(height: 24)
                    Button("Day Sheet", action: onOpen)
                        .buttonStyle(QuietButtonStyle())
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .fixedSize()
                        .help("The day on one page, to share, print or keep")
                }
            } else {
                Color.clear.frame(height: 0)
            }
        }
        .task(id: key) {
            let wanted = key, source = source, previews = previews
            guard !isLocked, let pass = desk.pass() else { return chord = nil }
            let made = await Task.detached(priority: .utility) { source.chord(previews: previews) { pass.isValid && !Task.isCancelled } }.value
            guard !Task.isCancelled, pass.isValid else { return }
            chord = made.map { (wanted, $0) }
        }
    }
}
