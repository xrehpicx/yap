import SwiftUI
import UIKit
import YapCore

/// A photo as a card to give to somebody: a Glimpse, or a Postcard with two sides. What is typed here is on
/// the card and nowhere else; the photo keeps its own caption.
struct YapPostcardComposer: View {
    @EnvironmentObject private var model: YapAppModel
    private let moment: YapVisualMoment
    private let kind: YapPhotoCardKind

    /// For any photo or clip that is here and is not behind a lock, open or not: a card is made to leave.
    static func isOffered(for moment: YapVisualMoment) -> Bool { !moment.isLocked }

    init(moment: YapVisualMoment, kind: YapPhotoCardKind) {
        self.moment = moment
        self.kind = kind
    }

    var body: some View {
        YapPhotoCardPage(session: YapPhotoCardSession(moment, kind: kind, app: model))
    }
}

/// `Glimpse…` and `Postcard…`, in a photo's menus.
struct YapCardButtons: View {
    let make: (YapPhotoCardKind) -> Void

    var body: some View {
        Button("Glimpse…", systemImage: "photo.artframe") { make(.glimpse) }
            .accessibilityIdentifier("visual_detail_glimpse")
        Button("Postcard…", systemImage: "envelope") { make(.postcard) }
            .accessibilityIdentifier("visual_detail_postcard")
    }
}

private struct YapPhotoCardPage: View {
    @StateObject private var session: YapPhotoCardSession
    @State private var showsBack = false
    @FocusState private var isWriting: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(session: @autoclosure @escaping () -> YapPhotoCardSession) {
        _session = StateObject(wrappedValue: session())
    }

    var body: some View {
        YapCardPage(session: session, title: session.kind.title) {
            Picker("Card", selection: $session.kind) {
                ForEach(YapPhotoCardKind.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("card_kind")

            preview
            if session.kind == .postcard {
                Button { turn() } label: {
                    Label(showsBack ? "Show Front" : "Show Back", systemImage: "arrow.triangle.2.circlepath")
                        .font(.yap(15, .medium, relativeTo: .subheadline, limit: 1.8))
                        .foregroundStyle(YapEditorialPalette.ink)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("card_turn_over")
            }
            fields
        } actions: {
            Button { session.share() } label: { YapCardShareLabel() }
                .accessibilityIdentifier("card_share")
        }
        .onChange(of: session.kind) { _, _ in showsBack = false }
    }

    private func turn() {
        YapHaptics.light()
        withAnimation(reduceMotion ? .easeInOut(duration: 0.2) : .spring(duration: 0.5, bounce: 0.12)) { showsBack.toggle() }
    }

    @ViewBuilder
    private var preview: some View {
        let front = session.faces.first, back = session.faces.count > 1 ? session.faces[1] : nil
        YapCardPreview(image: front, back: back, showsBack: showsBack && back != nil, isFailed: session.isFailed)
            // An upright one leaves room for what is written on it.
            .frame(maxHeight: 372)
            .onTapGesture { if back != nil { turn() } }
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isImage)
            .accessibilityLabel(session.kind.title + (back == nil ? "" : showsBack ? ", back" : ", front"))
            .accessibilityValue([session.words, session.place].filter { !$0.isEmpty }.joined(separator: ", "))
            .accessibilityIdentifier("card_preview")
    }

    private var fields: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 4) {
                TextField("Add a line", text: $session.words, axis: .vertical)
                    .lineLimit(1...4)
                    .focused($isWriting)
                    .padding(.vertical, 12)
                    .accessibilityLabel("Words on the card")
                    .accessibilityIdentifier("card_words")
                if !session.lines.isEmpty {
                    Menu {
                        Section("Said Around This") {
                            ForEach(session.lines, id: \.self) { line in
                                Button { session.pick(line) } label: {
                                    Text(line.text)
                                    if let speaker = line.speaker { Text(speaker) }
                                }
                            }
                        }
                    } label: {
                        Image(systemName: "quote.opening")
                            .foregroundStyle(YapEditorialPalette.ink2)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Use Something Said")
                    .accessibilityIdentifier("card_quotes")
                }
            }
            YapHairline()
            HStack(spacing: 4) {
                TextField("Add a place", text: $session.place)
                    .focused($isWriting)
                    .frame(minHeight: 44)
                    .accessibilityLabel("Place on the card")
                    .accessibilityIdentifier("card_place")
                if let known = session.knownPlace, session.place != known {
                    Button { session.place = known } label: {
                        Label(known, systemImage: "mappin.and.ellipse")
                            .lineLimit(1)
                            .font(.yap(14, .medium, relativeTo: .subheadline, limit: 1.6))
                            .foregroundStyle(YapEditorialPalette.ink2)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Use \(known)")
                    .accessibilityIdentifier("card_known_place")
                }
            }
        }
        .font(YapJournalType.reading)
        .foregroundStyle(YapEditorialPalette.ink)
        .submitLabel(.done)
        .padding(.leading, 14)
        .padding(.trailing, 6)
        .yapEditorialCard()
        // Return is done: a card has one line of words, however many it takes to print them. There was a
        // `.keyboard` toolbar for it, and with a field in use the page hung as its accessibility tree was
        // read (iOS 27.3). Without the toolbar it did not.
        .onChange(of: session.words) { _, words in
            guard words.contains(where: \.isNewline) else { return }
            session.words = words.split(whereSeparator: \.isNewline).joined(separator: " ")
            isWriting = false
        }
    }
}

// MARK: - The Page Under Every Card

/// Paper with the card on it, and the ways out at its foot. It goes, with all that is on it, the moment
/// the session is over.
struct YapCardPage<Content: View, Actions: View>: View {
    @ObservedObject var session: YapCardSession
    let title: String
    @ViewBuilder let content: () -> Content
    @ViewBuilder let actions: () -> Actions

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if session.isOver {
                    Color.clear
                } else {
                    ScrollView {
                        VStack(spacing: 14) { content() }
                            .padding(.horizontal, YapEditorialPalette.margin)
                            .padding(.vertical, 14)
                            .frame(maxWidth: 620)
                            .frame(maxWidth: .infinity)
                    }
                    .scrollDismissesKeyboard(.interactively)
                    .safeAreaInset(edge: .bottom, spacing: 0) { foot }
                }
            }
            .background(YapEditorialPalette.canvas.ignoresSafeArea())
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("card_done")
                }
            }
        }
        .presentationBackground(YapEditorialPalette.canvas)
        .background { YapCardPresenter(session: session) }
        .onAppear { if session.isOver { dismiss() } }
        .onChange(of: session.isOver) { _, isOver in
            // At once: nothing of the card is to be seen sliding away.
            guard isOver else { return }
            var now = Transaction()
            now.disablesAnimations = true
            withTransaction(now) { dismiss() }
        }
        .onDisappear { if session.presenter?.presentedViewController == nil { session.end() } }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("card_page")
    }

    private var foot: some View {
        VStack(spacing: 10) {
            if let notice = session.notice {
                YapEditorialToast(message: notice)
                    .transition(.opacity)
                    .accessibilityIdentifier("card_notice")
            }
            HStack(spacing: 10) {
                actions()
                key("Copy", "doc.on.doc", action: session.copy)
                    .accessibilityIdentifier("card_copy")
                key("Save to Photos", "square.and.arrow.down", action: session.saveToPhotos)
                    .accessibilityIdentifier("card_save")
            }
            .buttonStyle(.plain)
            .disabled(session.isBusy)
            .opacity(session.isBusy ? 0.5 : 1)
        }
        .padding(.horizontal, YapEditorialPalette.margin)
        .padding(.vertical, 10)
        .frame(maxWidth: 620)
        .frame(maxWidth: .infinity)
        .background(YapEditorialPalette.canvas)
        .overlay(alignment: .top) { YapHairline() }
        .animation(.easeOut(duration: 0.18), value: session.notice)
    }

    private func key(_ label: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(YapEditorialPalette.ink)
                .frame(width: 52, height: 50)
                .background(YapEditorialPalette.control, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .contentShape(Rectangle())
        }
        .accessibilityLabel(label)
    }
}

/// The one key that is ink.
struct YapCardShareLabel: View {
    var body: some View {
        Label("Share", systemImage: "square.and.arrow.up")
            .font(.yap(17, .semibold, relativeTo: .headline, limit: 1.3))
            .foregroundStyle(YapEditorialPalette.canvas)
            .frame(maxWidth: .infinity, minHeight: 50)
            .background(YapEditorialPalette.ink, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .contentShape(Rectangle())
    }
}

/// A card as it will be, lying on the page. A postcard turns over.
struct YapCardPreview: View {
    let image: UIImage?
    var back: UIImage?
    var showsBack = false
    var isFailed = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if let image {
                face(image)
                    .opacity(showsBack ? 0 : 1)
                    .rotation3DEffect(.degrees(!reduceMotion && showsBack ? 180 : 0), axis: (0, 1, 0), perspective: 0.35)
                if let back {
                    face(back)
                        .opacity(showsBack ? 1 : 0)
                        .rotation3DEffect(.degrees(!reduceMotion && !showsBack ? -180 : 0), axis: (0, 1, 0), perspective: 0.35)
                }
            } else {
                RoundedRectangle(cornerRadius: 3).fill(YapEditorialPalette.stage)
                    .aspectRatio(0.9, contentMode: .fit)
                    .overlay {
                        if isFailed {
                            Text("This photo can’t be read right now.")
                                .font(YapJournalType.excerpt)
                                .foregroundStyle(YapEditorialPalette.ink2)
                        }
                    }
            }
        }
        .contentShape(Rectangle())
    }

    private func face(_ image: UIImage) -> some View {
        Image(uiImage: image)
            .resizable()
            .aspectRatio(contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: 3, style: .continuous).strokeBorder(.black.opacity(0.08), lineWidth: 0.5) }
            .shadow(color: .black.opacity(0.14), radius: 10, y: 4)
    }
}

/// Tells the session which page its share sheet goes over.
private struct YapCardPresenter: UIViewRepresentable {
    let session: YapCardSession

    func makeUIView(context: Context) -> Finder { Finder(session) }
    func updateUIView(_ view: Finder, context: Context) {}

    final class Finder: UIView {
        private weak var session: YapCardSession?

        init(_ session: YapCardSession) {
            self.session = session
            super.init(frame: .zero)
            isUserInteractionEnabled = false
        }

        required init?(coder: NSCoder) { nil }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            var next: UIResponder? = self
            while let here = next, !(here is UIViewController) { next = here.next }
            session?.presenter = next as? UIViewController
        }
    }
}
