import SwiftUI

/// ⌘K: one field over whatever page is open, and under it what was found, best first.
struct YapGlobalSearchOverlay: View {
    @ObservedObject var model: YapGlobalSearchModel
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let width: CGFloat = 620
    static let height: CGFloat = 520

    var body: some View {
        GeometryReader { space in
            if model.isPresented {
                ZStack(alignment: .top) {
                    Color.black.opacity(0.18)
                        .contentShape(Rectangle())
                        .onTapGesture { model.close() }
                        .accessibilityHidden(true)
                    YapGlobalSearchPanel(model: model)
                        .frame(width: min(Self.width, space.size.width - 40))
                        .frame(maxHeight: min(Self.height, space.size.height - 72), alignment: .top)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 48)
                }
                .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: model.isPresented)
        .allowsHitTesting(model.isPresented)
    }
}

private struct YapGlobalSearchPanel: View {
    @ObservedObject var model: YapGlobalSearchModel
    @Environment(\.colorScheme) private var scheme
    @FocusState private var isTyping: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        VStack(alignment: .leading, spacing: 0) {
            field
            pills
            Rectangle().fill(Surface.hairline(scheme)).frame(height: 0.5)
            results
        }
        .background {
            ZStack {
                VisualEffectSurface(material: .popover, blendingMode: .withinWindow)
                Surface.card(scheme).opacity(scheme == .dark ? 0.72 : 0.82)
            }
            .clipShape(shape)
        }
        .overlay(shape.strokeBorder(Surface.hairline(scheme), lineWidth: 0.5))
        .shadow(color: .black.opacity(scheme == .dark ? 0.5 : 0.22), radius: 24, y: 10)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Search everything")
        .accessibilityAddTraits(.isModal)
        .onAppear { DispatchQueue.main.async { isTyping = true } }
    }

    private var field: some View {
        HStack(spacing: 9) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.secondary)
            StablePlaceholderTextField(placeholder: "Search everything", text: $model.query, font: .system(size: 16))
                .focused($isTyping)
                .onSubmit { model.choose() }
                .onKeyPress(.downArrow) { model.move(by: 1); return .handled }
                .onKeyPress(.upArrow) { model.move(by: -1); return .handled }
                .onKeyPress(keys: [.tab]) { press in
                    model.stepScope(by: press.modifiers.contains(.shift) ? -1 : 1)
                    return .handled
                }
                .onKeyPress(.escape) { model.escape(); return .handled }
                .onExitCommand { model.escape() }
            if !model.query.isEmpty {
                Button { model.query = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 46)
    }

    private var pills: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(YapSearchScope.allCases) { scope in
                    Button(scope.rawValue) { model.scope = scope }
                        .buttonStyle(ChipButtonStyle(selected: model.scope == scope))
                        .accessibilityAddTraits(model.scope == scope ? .isSelected : [])
                }
            }
            .padding(.horizontal, 12)
        }
        .frame(height: 24)
        .padding(.bottom, 9)
    }

    @ViewBuilder
    private var results: some View {
        if !model.trimmedQuery.isEmpty {
            AskMakimaRow(question: model.trimmedQuery) { model.askMakima() }.padding(.horizontal, 10).padding(.vertical, 4)
        }
        if model.trimmedQuery.isEmpty {
            start
        } else if model.hits.isEmpty {
            // Until there is an answer there is nothing to say.
            note(model.answered == model.trimmedQuery ? nothing : " ")
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(model.sections) { section in
                            if model.scope == .all { heading(section.scope.rawValue) }
                            ForEach(section.hits) { row($0) }
                            if model.scope == .all, section.total > section.hits.count {
                                Button("Show all \(section.total) in \(section.scope.rawValue)") { model.scope = section.scope }
                                    .buttonStyle(QuietButtonStyle())
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                    .padding(.leading, 28)
                            }
                        }
                        if !model.related.isEmpty {
                            heading("Related").help("About the same thing, in other words")
                            ForEach(model.related) { row($0) }
                        }
                        if model.isStillReading { stillReading }
                    }
                    .padding(.horizontal, 8)
                    .padding(.bottom, 10)
                }
                .onChange(of: model.selection) { _, selection in
                    if let selection { proxy.scrollTo(selection) }
                }
                .onChange(of: model.answered) { _, _ in
                    if let first = model.hits.first { proxy.scrollTo(first.uid, anchor: .bottom) }
                }
            }
        }
    }

    private var nothing: String {
        let place = model.scope == .all ? "" : " in \(model.scope.rawValue)"
        return "Nothing\(place) matches “\(model.trimmedQuery)”." + (model.isStillReading ? "\nYap is still reading older days." : "")
    }

    private var stillReading: some View {
        Text("Still reading older days…")
            .font(.system(size: 11))
            .foregroundStyle(.tertiary)
            .padding(.leading, 34)
            .padding(.top, 8)
    }

    /// Before anything is typed: the last searches, and what there is to search.
    private var start: some View {
        VStack(alignment: .leading, spacing: 1) {
            ForEach(model.recent, id: \.self) { text in
                Button { model.query = text } label: {
                    Label(text, systemImage: "clock.arrow.circlepath")
                        .font(.system(size: 12.5))
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(QuietButtonStyle())
            }
            Text("Every Ambient day, meeting, picture, dictation and person.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 6)
                .padding(.vertical, 6)
        }
        .padding(10)
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 26)
            .padding(.horizontal, 20)
    }

    private func heading(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.secondary)
            .padding(.leading, 8)
            .padding(.top, 10)
            .padding(.bottom, 2)
            .accessibilityAddTraits(.isHeader)
    }

    private func row(_ hit: YapSearchHit) -> some View {
        YapSearchHitRow(hit: hit, isSelected: model.selection == hit.uid) { model.choose(hit) }
            .id(hit.uid)
    }
}

/// One thing that was found: the words with what matched in them marked, and when, who and where.
/// In the overlay and under ⌘F on the Ambient tab.
struct YapSearchHitRow: View {
    let hit: YapSearchHit
    /// Off where the day is already said above it.
    var showsDay = true
    var isSelected = false
    let onOpen: () -> Void
    @Environment(\.colorScheme) private var scheme
    @State private var isHovering = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        Button(action: onOpen) {
            HStack(alignment: .firstTextBaseline, spacing: 9) {
                Image(systemName: Self.symbol(for: hit))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .frame(width: 16)
                VStack(alignment: .leading, spacing: 2) {
                    Text(YapSnippetHighlight.attributed(Self.lead(of: hit)))
                        .font(.system(size: 12.5))
                        .lineLimit(2)
                    Text(details)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if isSelected {
                    Image(systemName: "return")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(shape.fill(isSelected ? Palette.accent.opacity(scheme == .dark ? 0.18 : 0.12)
                : isHovering ? Surface.wash(scheme) : .clear))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var details: AttributedString {
        let parts = Self.details(of: hit, showsDay: showsDay)
        return parts.enumerated().reduce(into: AttributedString()) { text, part in
            if part.offset > 0 { text += AttributedString(" · ") }
            text += YapSnippetHighlight.attributed(part.element)
        }
    }

    static func symbol(for hit: YapSearchHit) -> String {
        switch hit.kind {
        case .ambientTurn: return "waveform"
        case .meetingTurn: return "text.bubble"
        case .sessionMeta: return hit.isAmbient ? "waveform" : "person.2"
        case .visual: return "photo"
        case .bookmark: return hit.itemID.hasPrefix("l-") ? "circle" : hit.itemID.hasPrefix("c-") ? "bell" : "bookmark"
        case .dictation: return "mic"
        case .person: return "person"
        }
    }

    /// The words that say why it is here.
    static func lead(of hit: YapSearchHit) -> String {
        switch hit.kind {
        case .sessionMeta, .visual, .person, .bookmark:
            if YapSnippetHighlight.isMarked(hit.titleSnippet) { return hit.titleSnippet }
            if YapSnippetHighlight.isMarked(hit.bodySnippet) || hit.title.isEmpty { break }
            return hit.title
        case .ambientTurn, .meetingTurn, .dictation: break
        }
        return hit.bodySnippet.isEmpty ? (hit.isAmbient ? "Conversation" : "Meeting") : hit.bodySnippet
    }

    /// `Today`, `2:14 PM`, `Maya`, `Weekly planning`.
    static func details(of hit: YapSearchHit, showsDay: Bool, calendar: Calendar = .current) -> [String] {
        if hit.kind == .person {
            let body = lead(of: hit) == hit.bodySnippet ? hit.title : hit.bodySnippet
            return [hit.subtitle, body].filter { !$0.isEmpty }
        }
        var parts: [String] = []
        if hit.timestamp > 0 {
            if showsDay {
                let sameYear = calendar.isDate(hit.date, equalTo: Date(), toGranularity: .year)
                parts.append(AmbientFormat.relativeDay(hit.date, calendar: calendar)
                    + (sameYear ? "" : " \(calendar.component(.year, from: hit.date))"))
            }
            parts.append(AmbientFormat.time.string(from: hit.date))
        }
        if hit.kind != .sessionMeta || YapSnippetHighlight.isMarked(hit.speakerSnippet) {
            parts.append(YapSnippetHighlight.isMarked(hit.speakerSnippet) ? hit.speakerSnippet : hit.speaker)
        }
        // A session's own subtitle only spells out its date, for the search.
        if hit.kind != .sessionMeta { parts.append(hit.subtitle) }
        parts.append(hit.context)
        if [.sessionMeta, .visual, .bookmark].contains(hit.kind), lead(of: hit) == hit.bodySnippet { parts.append(hit.title) }
        return parts.filter { !$0.isEmpty }
    }
}
