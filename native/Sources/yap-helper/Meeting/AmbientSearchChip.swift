import AppKit
import SwiftUI

struct AmbientSearchSettings: View {
    @ObservedObject var store: AppStore
    @State private var downloading = false
    @State private var failed = false
    @State private var installed = AmbientSearchModel.installed

    private var owner: String? {
        guard #available(macOS 15, *) else { return nil }
        return MakimaSpeaker.available(in: store.speakerProfiles).first(where: \.isSelfProfile)?.id
    }

    var body: some View {
        Toggle(isOn: Binding(get: { store.config.ambientLiveSearch }, set: { enabled in
            store.updateConfig { $0.ambientLiveSearch = enabled }
        })) {
            Text("Live search · Beta")
            Text("Shows an expandable answer chip for short English questions. Uses local references and your answer settings.")
        }
        .disabled(!installed && !store.config.ambientLiveSearch)
        if !installed || store.ambientSearchStatus.hasPrefix("Model unavailable") {
            LabeledContent {
                Button(downloading ? "Downloading…" : "Download model") {
                    downloading = true
                    failed = false
                    Task {
                        do {
                            try await AmbientSearchModel.install()
                            installed = AmbientSearchModel.installed
                            if store.config.ambientLiveSearch { store.onReloadAmbientSearch?() }
                        } catch { failed = true }
                        downloading = false
                    }
                }
                .disabled(downloading)
            } label: {
                Text("Local speech model · 214 MB")
                Text(failed ? "Download failed. Check your connection and try again." : "One-time Parakeet download from Hugging Face. Audio stays on this Mac.")
            }
        }
        if store.config.ambientLiveSearch && installed {
            Toggle(isOn: Binding(get: { store.config.ambientSearchTopics }, set: { enabled in
                store.updateConfig { $0.ambientSearchTopics = enabled }
            })) {
                Text("Also suggest related topics")
                Text("Show matches for phrases even without a question. Only direct questions qualify for automatic web answers.")
            }
            Toggle(isOn: Binding(get: { !store.config.ambientSearchOwnerID.isEmpty }, set: { enabled in
                store.updateConfig { $0.ambientSearchOwnerID = enabled ? (owner ?? "") : "" }
            })) {
                Text("Only my voice · Include saved conversations")
                Text("Requires your Voice ID and macOS 15. Also searches recent pinned Ambient recordings and bookmarked turns outside the vault. Open a match to read it in Yap.")
            }
            .disabled(owner == nil && store.config.ambientSearchOwnerID.isEmpty)
            Toggle(isOn: Binding(get: { store.config.ambientLocalAnswers }, set: { enabled in
                store.updateConfig { $0.ambientLocalAnswers = enabled }
            })) {
                Text("On-device answers")
                Text("Gemma 4 E2B can answer offline when selected and downloaded. Other models can summarize web sources. AI can be wrong.")
            }
            Picker("Web search", selection: Binding(get: {
                !store.config.ambientWebSearch ? 0 : store.config.ambientWebAnswers ? 2 : 1
            }, set: { mode in
                store.updateConfig {
                    $0.ambientWebSearch = mode != 0
                    $0.ambientWebAnswers = mode == 2
                }
            })) {
                Text("Off").tag(0)
                Text("On click").tag(1)
                Text("Automatic answers").tag(2)
            }
            Text(store.config.ambientWebAnswers
                ? "Yap sends eligible spoken questions to DuckDuckGo and Wikipedia automatically. Nearby voices can trigger searches. The chip shows a source and, when available, a local AI summary."
                : "Automatic answers send spoken questions to DuckDuckGo and Wikipedia, including nearby voices. On click only opens a search when you approve it.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if store.config.ambientWebSearch {
                Picker("Open full results with", selection: Binding(get: { store.config.ambientWebEngine }, set: { engine in
                    store.updateConfig { $0.ambientWebEngine = engine }
                })) {
                    ForEach(AmbientWebEngine.allCases, id: \.self) { Text($0.name).tag($0) }
                }
            }
            let mismatch = !store.config.ambientSearchOwnerID.isEmpty && owner != store.config.ambientSearchOwnerID
            let paused = !store.ambientSnapshot.isActivelyListening || store.ambientSnapshot.isDeferredByThermalOrBattery
            Text(mismatch ? "Paused. Reconnect your Voice ID or turn off Only my voice."
                 : paused ? "Paused until Ambient can process speech." : store.ambientSearchStatus)
                .font(.callout).foregroundStyle(.secondary)
        }
    }
}

struct AmbientSearchCard: View {
    let hit: AmbientSearchHit
    let expanded: Bool
    var toggle: () -> Void
    var close: () -> Void
    var open: () -> Void
    var answer: AmbientLocalAnswer.State = .idle
    var search: () -> Void = {}

    private var source: String {
        switch answer {
        case .answer: return "On-device AI · May be inaccurate"
        case .web(let result): return result.summary == nil ? "Wikipedia · Search result" : "Wikipedia · AI summary"
        case .searching: return "Searching the web…"
        default: return hit.source
        }
    }

    private var showingWeb: Bool {
        if case .web = answer { return true }
        return false
    }

    private var summary: String {
        switch answer {
        case .answer(let text): return text
        case .web(let result): return result.summary ?? result.source.passage
        case .searching: return hit.detail.isEmpty ? "Looking for a source…" : hit.detail
        case .thinking: return hit.detail.isEmpty ? "Thinking on this Mac…" : hit.detail
        case .unavailable, .idle:
            if !hit.detail.isEmpty { return hit.detail }
            return hit.prompt?.engine == nil ? "No local answer available." : "Expand to review the web search."
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .top, spacing: 6) {
                Button(action: toggle) {
                    HStack(spacing: 10) {
                        Image(systemName: hit.bookmark == nil ? "text.magnifyingglass" : "bookmark.fill")
                            .foregroundStyle(Palette.accent).font(.system(size: 16))
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: source).font(.caption).foregroundStyle(.secondary)
                            Text(verbatim: hit.title).font(.system(size: 13, weight: .semibold))
                                .lineLimit(expanded ? nil : 2).fixedSize(horizontal: false, vertical: true)
                            if !expanded && hit.bookmark == nil {
                                Text(verbatim: summary).font(.callout).lineLimit(2).foregroundStyle(.secondary)
                            }
                        }
                        Spacer(minLength: 0)
                        Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.caption)
                    }
                    .multilineTextAlignment(.leading).contentShape(Rectangle())
                }
                .accessibilityHint(expanded ? "Collapse result" : "Expand result")
                Button(action: close) {
                    Image(systemName: "xmark").frame(width: 20, height: 20).contentShape(Rectangle())
                }.accessibilityLabel("Dismiss live search result")
            }
            if expanded {
                Divider()
                if !hit.detail.isEmpty && !showingWeb {
                    Text(verbatim: hit.detail).font(.callout).fixedSize(horizontal: false, vertical: true)
                }
                if let prompt = hit.prompt, prompt.text != hit.title {
                    Divider()
                    Text(verbatim: prompt.text).font(.callout.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
                }
                switch answer {
                case .searching: Text("Looking for a source…").foregroundStyle(.secondary)
                case .web(let result):
                    if let summary = result.summary {
                        Text(verbatim: summary).font(.callout).fixedSize(horizontal: false, vertical: true)
                    }
                    Link(destination: result.source.url) {
                        Label(result.source.title, systemImage: "book.closed")
                            .font(.callout.weight(.medium)).lineLimit(2)
                    }.foregroundStyle(Palette.accent)
                    Text(verbatim: result.source.passage).font(.callout).foregroundStyle(.secondary)
                        .lineLimit(5).fixedSize(horizontal: false, vertical: true)
                case .thinking: Text("Thinking on this Mac…").foregroundStyle(.secondary)
                case .answer(let text):
                    Text(verbatim: text).font(.callout).fixedSize(horizontal: false, vertical: true)
                case .unavailable where hit.detail.isEmpty:
                    Text(hit.prompt?.automatic == true ? "No reliable web answer found." : "No local answer available.").foregroundStyle(.secondary)
                default: EmptyView()
                }
                if hit.bookmark == nil, let engine = hit.prompt?.engine {
                    Button(action: search) {
                        Label("Search with \(engine.name)", systemImage: "arrow.up.right")
                    }
                    .accessibilityHint("Opens this search in your browser")
                    .foregroundStyle(Palette.accent)
                }
                if hit.bookmark != nil {
                    Button(action: open) { Label("Open saved moment", systemImage: "arrow.up.right") }
                        .foregroundStyle(Palette.accent)
                }
            }
        }
        .buttonStyle(.plain)
        .padding(14).frame(width: 348, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(.primary.opacity(0.1)))
    }
}

/// A separate non-activating panel never replaces the dictation HUD or posts
/// a notification. Expansion holds a reference in place until closed or revoked.
final class AmbientSearchChip {
    var onOpen: ((AmbientSearchHit.Bookmark) -> Void)?
    var onSearch: ((AmbientSearchPrompt) -> Void)?
    private let answer = AmbientLocalAnswer()
    var onDismiss: (() -> Void)?
    var canExpand: ((AmbientSearchHit) -> Bool)?
    private var panel: NSPanel?
    /// The match the chip was last placed for: a new one shows on the display in use.
    private var placed: (hit: AmbientSearchHit, screen: NSScreen)?
    private(set) var expanded = false
    private var latest: AmbientSearchHit?
    private(set) var current: AmbientSearchHit?

    func update(_ hit: AmbientSearchHit?) {
        latest = hit
        guard hit != current else { return }
        if expanded && current?.bookmark == nil {
            // A pinned card may keep a completed answer, but a revised partial
            // must still cancel its pending automatic transmission.
            if answer.state == .searching && current?.prompt != hit?.prompt {
                answer.cancel()
                draw()
            }
            return
        }
        expanded = false
        present(hit)
    }

    private func present(_ hit: AmbientSearchHit?) {
        current = hit
        answer.request(hit?.prompt, allowed: { [weak self] in
            guard let self, let hit, self.current == hit else { return false }
            return self.canExpand?(hit) == true
        }, refresh: { [weak self] in
            guard let self else { return }
            if self.answer.state == .unavailable, self.current?.detail.isEmpty == true,
               self.current?.prompt?.engine == nil, !self.expanded {
                // Keep the failed question as current to avoid retrying every audio block.
                self.panel?.orderOut(nil)
            } else {
                self.draw()
            }
        })
        draw()
    }

    func hide() {
        answer.cancel()
        latest = nil
        current = nil
        expanded = false
        panel?.orderOut(nil)
        panel?.contentView = nil
        panel = nil
        placed = nil
    }

    private func draw() {
        guard let hit = current, let screen = screen(for: hit) else { hide(); return }
        let card = AmbientSearchCard(hit: hit, expanded: expanded, toggle: { [weak self] in
            guard let self, self.current == hit, self.canExpand?(hit) == true else { self?.hide(); return }
            self.expanded.toggle()
            if !self.expanded && self.current != self.latest { self.present(self.latest); return }
            self.draw()
        }, close: { [weak self] in self?.onDismiss?() }, open: { [weak self] in
            guard let self, self.current == hit, self.expanded, let target = hit.bookmark else { return }
            self.onOpen?(target)
        }, answer: answer.state, search: { [weak self] in
            guard let self, self.current == hit, self.expanded, hit.bookmark == nil,
                  let prompt = hit.prompt, prompt.engine != nil else { return }
            self.onSearch?(prompt)
        })
        let host = FirstClickHostingView(rootView: card)
        let size = host.fittingSize
        let frame = screen.visibleFrame
        let window = panel ?? Self.makePanel()
        window.contentView = host
        window.setFrame(NSRect(x: frame.maxX - size.width - 18, y: frame.minY + 18,
                               width: size.width, height: size.height), display: true)
        window.orderFrontRegardless()
        panel = window
        placed = (hit, screen)
    }

    /// The display the pointer is on, but a chip that is already up does not jump between displays
    /// while it is being read or its answer comes in.
    private func screen(for hit: AmbientSearchHit) -> NSScreen? {
        if panel?.isVisible == true, let placed, expanded || placed.hit == hit,
           NSScreen.screens.contains(placed.screen) { return placed.screen }
        return FloatingOverlaySpaces.activeScreen()
    }

    static func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.sharingType = .none
        FloatingOverlaySpaces.shared.adopt(panel, as: .chip)
        return panel
    }
}
