import SwiftUI
import UIKit
import YapCore

// Scratchpad drafts in Yap: the page a keyboard dictation goes on on after "Continue in Yap", and the
// drafts over the wall of notes. They are notes, from the notes' own store (`YapNoteDraft`).

/// A dictation that was started on Yap Keyboard, with the whole screen for its words. It is the same
/// one all along: Yap has had the microphone since it began. Finished, it is a draft, and its page
/// opens in this one's place.
struct YapContinuedDraftView: View {
    @EnvironmentObject private var model: YapAppModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("Draft")
                    .font(.yap(17, .semibold, relativeTo: .headline))
                Spacer(minLength: 0)
                if model.isDictating {
                    YapWaveformView(level: model.audioLevel, isActive: true, barCount: 11, tint: YapTheme.accent, maxBarHeight: 22)
                        .accessibilityHidden(true)
                }
            }
            .frame(minHeight: 44)
            .padding(.horizontal, YapEditorialPalette.margin)

            ScrollView {
                words
                    .font(.yap(24, relativeTo: .title2))
                    .lineSpacing(5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, YapEditorialPalette.margin)
                    .padding(.vertical, 16)
            }
            .yapFollowsSpeech()

            VStack(spacing: 14) {
                Button {
                    YapHaptics.medium()
                    model.stopDictation()
                } label: {
                    Group {
                        if model.isDictating {
                            Image(systemName: "stop.fill").font(.system(size: 24, weight: .semibold))
                        } else {
                            ProgressView().tint(.white)
                        }
                    }
                    .foregroundStyle(.white)
                    .frame(width: 72, height: 72)
                    .background(YapTheme.accent, in: Circle())
                    .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(!model.isDictating)
                .accessibilityLabel(model.isDictating ? "Finish Dictation" : "Writing It Down")
                .accessibilityIdentifier("continued_draft_finish")
                Text(model.isDictating ? "Tap to finish. Or go back: it keeps listening, and the keyboard can finish it." : "Writing it down…")
                    .font(.yap(13, relativeTo: .footnote))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding(.horizontal, 32)
            .padding(.top, 12)
            .padding(.bottom, 24)
        }
        .frame(maxWidth: 720)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .yapEditorialCanvas()
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .accessibilityIdentifier("continued_draft")
    }

    private var words: some View {
        let text = model.livePartialText
        return Text(text.isEmpty ? "Listening…" : text)
            .foregroundStyle(text.isEmpty ? Color.secondary : YapEditorialPalette.ink)
            .accessibilityIdentifier("continued_draft_words")
    }
}

private struct YapContinuedDraftModifier: ViewModifier {
    @EnvironmentObject private var model: YapAppModel
    @State private var presenter = YapContinuedDraftPresenter()

    func body(content: Content) -> some View {
        // Whatever else has not heard yet: under Privacy Lock none of it is on screen.
        let isShown = model.continuedDraft != nil && !model.settings.privacyLockEnabled
        content.onChange(of: isShown, initial: true) { _, isShown in
            if isShown {
                presenter.show(for: model)
            } else {
                presenter.hide(animated: !model.settings.privacyLockEnabled)
            }
        }
    }
}

/// Puts the page over whatever Yap is showing. The microphone is open, and no sheet that was left up
/// may hide that, or the button that ends it.
@MainActor
private final class YapContinuedDraftPresenter {
    private weak var page: UIViewController?
    private var arrival: Task<Void, Never>?

    func show(for model: YapAppModel) {
        guard page == nil else { return }
        arrival?.cancel()
        arrival = Task { [weak self, weak model] in
            // The keyboard's link comes in while Yap is still on its way to the front.
            for _ in 0..<40 {
                guard !Task.isCancelled, let self, let model, model.continuedDraft != nil,
                      !model.settings.privacyLockEnabled else { return }
                if let top = Self.top {
                    let page = UIHostingController(rootView: YapContinuedDraftView().environmentObject(model))
                    // Over, and not instead: the page of a note under it stays open.
                    page.modalPresentationStyle = .overFullScreen
                    page.modalTransitionStyle = UIAccessibility.isReduceMotionEnabled ? .crossDissolve : .coverVertical
                    top.present(page, animated: true)
                    self.page = page
                    return
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    func hide(animated: Bool) {
        arrival?.cancel()
        arrival = nil
        // With whatever is over it.
        page?.presentingViewController?.dismiss(animated: animated)
        page = nil
    }

    private static var top: UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }),
              var top = (scene.keyWindow ?? scene.windows.first)?.rootViewController else { return nil }
        while let next = top.presentedViewController {
            // One that is going cannot be presented on, and goes with it what is.
            guard !next.isBeingDismissed else { return nil }
            top = next
        }
        return top
    }
}

extension View {
    /// Shows a keyboard dictation that goes on in Yap over the app, whatever is up there. Needs the
    /// app model in the environment.
    func yapContinuedDraft() -> some View { modifier(YapContinuedDraftModifier()) }
}

// MARK: - Over the Wall

/// The drafts that are on the keyboard, and behind a line of their own those that are done.
struct NoteDraftsShelf: View {
    @ObservedObject var notes: YapNotesModel
    let open: (UUID) -> Void

    @State private var showsDone = false

    var body: some View {
        let drafts = notes.drafts, done = notes.doneDrafts
        if !drafts.isEmpty || !done.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                if !drafts.isEmpty {
                    Text("Drafts")
                        .font(.yap(13, .semibold, relativeTo: .footnote))
                        .foregroundStyle(.secondary)
                        .accessibilityAddTraits(.isHeader)
                    ForEach(drafts) { row($0) }
                }
                if !done.isEmpty {
                    Button {
                        withAnimation(.snappy(duration: 0.25)) { showsDone.toggle() }
                    } label: {
                        HStack(spacing: 6) {
                            Text("Done Drafts")
                            Text("\(done.count)").monospacedDigit()
                            Image(systemName: "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                                .rotationEffect(.degrees(showsDone ? 90 : 0))
                            Spacer(minLength: 0)
                        }
                        .font(.yap(13, .semibold, relativeTo: .footnote))
                        .foregroundStyle(.secondary)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityValue(showsDone ? "Expanded" : "Collapsed")
                    .accessibilityIdentifier("notes_done_drafts")
                    if showsDone {
                        Text("Kept for 7 days.")
                            .font(.yap(12, relativeTo: .caption1))
                            .foregroundStyle(.secondary)
                        ForEach(done) { row($0) }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .contain)
        }
    }

    private func row(_ note: YapNote) -> some View {
        let summary = YapNoteSummary(note), isDone = note.draft?.state == .done
        return Button {
            YapHaptics.light()
            open(note.id)
        } label: {
            HStack(spacing: 10) {
                Text(summary.title)
                    .font(.yap(15, relativeTo: .subheadline))
                    .foregroundStyle(isDone ? Color.secondary : YapEditorialPalette.ink)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let draft = note.draft, !isDone {
                    Text(YapDraftAge.text(for: draft, updatedAtMillis: note.updatedAtMillis))
                        .font(.yap(12, relativeTo: .caption1))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(minHeight: 48)
            .yapEditorialCard()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button {
                notes.setDraft(note.id, nil)
            } label: {
                Label("Keep as Note", systemImage: "note.text")
            }
            Button {
                notes.setDraft(note.id, isDone ? .open : .done)
            } label: {
                Label(
                    isDone ? "Move Back to Drafts" : "Mark Done",
                    systemImage: isDone ? "arrow.uturn.backward" : "checkmark")
            }
            ShareLink(item: note.forShow().text)
            Button(role: .destructive) {
                notes.remove(note.id)
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
        .accessibilityIdentifier(isDone ? "notes_done_draft_row" : "notes_draft_row")
    }
}
