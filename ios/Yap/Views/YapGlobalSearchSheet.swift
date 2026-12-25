import SwiftUI
import YapCore
import YapSearch
import YapSemantics

/// The search of everything: every day of Ambient, meetings from here and from the Mac, photos and
/// what they say, marks, what was shared, notes, dictations and people. From the magnifying glass at
/// the top of a tab, or Command-K.
///
/// It cannot be opened under Privacy Lock, goes away when the lock comes on, and shows nothing in
/// between.
struct YapGlobalSearchSheet: View {
    @ObservedObject var search: YapGlobalSearchModel
    @ObservedObject private var board: YapSearchBoard
    @EnvironmentObject private var model: YapAppModel
    @FocusState private var isFocused: Bool

    init(search: YapGlobalSearchModel) {
        self.search = search
        board = search.everything
    }

    private var query: Binding<String> {
        Binding(get: { board.query }, set: { search.searchEverything(for: $0) })
    }

    var body: some View {
        VStack(spacing: 0) {
            if !search.isLocked, !model.settings.privacyLockEnabled {
                YapEditorialSearchField(
                    prompt: board.scope == .all ? "Search everything" : board.scope == .whileLocked
                        ? "Search photos taken while locked" : "Search \(board.scope.rawValue.lowercased())", text: query, isFocused: $isFocused,
                    onCancel: { model.isShowingGlobalSearch = false }
                )
                .accessibilityIdentifier("global_search_field")
                .padding(.horizontal, YapEditorialPalette.margin)
                .padding(.top, 18)
                YapSearchScopeStrip(scopes: YapSearchScope.everything, board: board)
                    .overlay(alignment: .bottom) { YapHairline() }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) { content }
                        .padding(.horizontal, YapEditorialPalette.margin)
                        .padding(.bottom, 32)
                }
                .scrollDismissesKeyboard(.interactively)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background { YapEditorialPalette.canvas.ignoresSafeArea() }
        .background {
            // The key that opened it closes it.
            YapSearchKey(title: "Close Search") { model.isShowingGlobalSearch = false }
        }
        .presentationDragIndicator(.visible)
        .onAppear {
            search.everythingAppeared()
            isFocused = true
        }
        .onDisappear { search.everythingDisappeared() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("global_search_sheet")
    }

    @ViewBuilder
    private var content: some View {
        if board.isAsking, !board.words.isEmpty { YapAskMakimaRow(question: board.words).padding(.vertical, 4) }
        if !board.isAsking {
            start
        } else if board.isUnavailable {
            YapSearchNote(title: "Search Isn’t Ready", detail: "Yap is still putting its index together. Try again in a moment.")
        } else if let results = board.results {
            if results.isEmpty, relatedHits.isEmpty {
                if board.isAnswered {
                    YapSearchNote(
                        title: board.words.isEmpty ? "Nothing Yet" : "No Matches",
                        detail: board.words.isEmpty ? YapSearchNote.nothingWhileLocked
                            : "Nothing \(board.scope == .whileLocked ? "taken while locked" : "in \(board.scope == .all ? "Yap" : board.scope.rawValue)") matches “\(board.words)”.")
                        .accessibilityIdentifier("global_search_empty")
                }
            } else {
                ForEach(results.sections) { group in
                    if board.scope == .all { header(group) }
                    rows(group.hits)
                }
                if board.scope == .all || board.scope == .ambient || board.scope == .meetings {
                    related
                }
            }
        }
    }

    /// Before anything is typed.
    @ViewBuilder
    private var start: some View {
        if board.recents.isEmpty {
            YapSearchNote(
                title: "Find Anything You Heard",
                detail: "Every day of Ambient, your meetings, photos and what they say, bookmarks, notes and people.")
        } else {
            YapSearchHeader(title: "Recent")
            ForEach(board.recents, id: \.self) { words in
                Button { search.searchEverything(for: words) } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.yap(13, relativeTo: .footnote, limit: 1.2))
                            .foregroundStyle(.tertiary)
                        Text(words)
                            .font(.yap(15, relativeTo: .subheadline))
                            .foregroundStyle(YapEditorialPalette.ink)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func header(_ group: YapSearchSectionGroup) -> some View {
        HStack(alignment: .firstTextBaseline) {
            YapSearchHeader(title: group.section.title)
            Spacer(minLength: 8)
            if group.total > group.hits.count {
                Button("Show All \(group.total)") { board.show(YapSearchScope(group.section)) }
                    .buttonStyle(YapQuietActionStyle())
                    .accessibilityLabel("Show all \(group.total) in \(group.section.title)")
                    .accessibilityIdentifier("global_search_all_\(group.section.title.lowercased())")
            }
        }
    }

    private func rows(_ hits: [YapSearchHit]) -> some View {
        ForEach(hits) { hit in
            YapSearchHitRow(hit: hit, showsDay: true) { open(hit) }
        }
    }

    /// Of what the chip is about. A photo is only found by its words.
    private var relatedHits: [YapSearchHit] {
        search.related.filter { board.scope == .all || $0.kind.section == board.scope.section }
    }

    @ViewBuilder
    private var related: some View {
        if !relatedHits.isEmpty {
            YapRelatedHeader()
            rows(relatedHits)
        }
    }

    private func open(_ hit: YapSearchHit) {
        YapHaptics.light()
        board.rememberQuery()
        isFocused = false
        model.jumpToSearchHit(hit)
    }
}

/// Command-K, which has to be a button's to be anybody's. It is listed under the Command key and is
/// nowhere on the screen, nor there for VoiceOver.
private struct YapSearchKey: View {
    let title: LocalizedStringKey
    let action: () -> Void

    var body: some View {
        Button(title, action: action)
            .keyboardShortcut("k", modifiers: .command)
            .labelStyle(.titleOnly)
            .frame(width: 0, height: 0)
            .clipped()
            .opacity(0)
            .allowsHitTesting(false)
            .accessibilityElement(children: .ignore)
            .accessibilityHidden(true)
    }
}

/// Presents the search of everything over the whole app, and has its key.
struct YapGlobalSearchHost: ViewModifier {
    @EnvironmentObject private var model: YapAppModel

    private var isLocked: Bool { model.isSearchLocked || model.settings.privacyLockEnabled }

    func body(content: Content) -> some View {
        content
            .background {
                if !isLocked {
                    YapSearchKey(title: "Search Everything") { model.showGlobalSearch() }
                }
            }
            .sheet(
                isPresented: Binding(
                    get: { model.isShowingGlobalSearch && !isLocked },
                    set: { model.isShowingGlobalSearch = $0 }),
                onDismiss: { model.globalSearchDismissed() }
            ) {
                YapGlobalSearchSheet(search: model.search)
                    .environmentObject(model)
                    .tint(YapTheme.control)
            }
    }
}

/// The magnifying glass at the top of a tab. Not there under Privacy Lock.
struct YapGlobalSearchButton: View {
    /// What the sheet looks in first.
    var scope = YapSearchScope.all
    @EnvironmentObject private var model: YapAppModel

    var body: some View {
        if !model.isSearchLocked, !model.settings.privacyLockEnabled {
            Button {
                YapHaptics.light()
                model.showGlobalSearch(in: scope)
            } label: {
                Image(systemName: "magnifyingglass")
            }
            .accessibilityLabel(scope == .all ? "Search Everything" : "Search \(scope.rawValue)")
        }
    }
}

// MARK: - Pieces

/// What the search is about: a chip each, 44 pt to a thumb.
struct YapSearchScopeStrip: View {
    let scopes: [YapSearchScope]
    @ObservedObject var board: YapSearchBoard
    /// How far the first chip is from the edge the strip scrolls under.
    var inset = YapEditorialPalette.margin
    @ObservedObject private var visual = YapVisualCaptureService.shared

    /// Who has never used the locked camera has no chip for it.
    private var shown: [YapSearchScope] {
        let hasWhileLocked = visual.moments.contains { $0.capturedWhileLocked && !$0.isLocked }
        return scopes.filter { $0 != .whileLocked || hasWhileLocked || board.scope == .whileLocked }
    }

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                ForEach(shown) { scope in
                    Button(scope.rawValue) { board.show(scope) }
                        .buttonStyle(YapChipButtonStyle(selected: board.scope == scope))
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                        .accessibilityAddTraits(board.scope == scope ? .isSelected : [])
                        .accessibilityIdentifier("search_scope_\(scope.rawValue.lowercased().replacingOccurrences(of: " ", with: "_"))")
                }
            }
            .padding(.horizontal, inset)
        }
        .scrollIndicators(.never)
        .padding(.vertical, 4)
    }
}

struct YapSearchHeader: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.yap(12, .semibold, relativeTo: .caption1, limit: 1.3))
            .foregroundStyle(.secondary)
            .padding(.top, 18)
            .padding(.bottom, 4)
            .accessibilityAddTraits(.isHeader)
    }
}

struct YapSearchNote: View {
    let title: String
    let detail: String

    static let nothingWhileLocked = "Photos and clips you take with your iPhone locked are listed here."

    var body: some View {
        VStack(spacing: 6) {
            Text(title)
                .font(.yap(16, .semibold, relativeTo: .headline))
                .foregroundStyle(YapEditorialPalette.ink)
            Text(detail)
                .font(.yap(14, relativeTo: .subheadline))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 20)
        .padding(.top, 44)
        .accessibilityElement(children: .combine)
    }
}

/// One thing that was found: the line itself with the words in it marked, and under it when it was,
/// who said it and what it is part of.
struct YapSearchHitRow: View {
    let hit: YapSearchHit
    /// Not under a heading that says the day.
    var showsDay = false
    let onOpen: () -> Void

    @ObservedObject private var visual = YapVisualCaptureService.shared
    @Environment(\.colorScheme) private var scheme

    /// A line somebody said, as against something with a title.
    private var isLine: Bool { [.ambientTurn, .meetingTurn, .bookmark, .dictation].contains(hit.kind) }

    var body: some View {
        Button(action: onOpen) {
            HStack(alignment: .top, spacing: 12) {
                mark
                    .frame(width: 36, alignment: .leading)
                VStack(alignment: .leading, spacing: 3) {
                    if isLine || hit.title.isEmpty {
                        words(hit.body.isEmpty ? plain(fallback) : hit.body, size: 15)
                            .foregroundStyle(YapEditorialPalette.ink)
                            .lineLimit(3)
                    } else {
                        words(hit.title, size: 15, weight: .semibold)
                            .foregroundStyle(YapEditorialPalette.ink)
                            .lineLimit(2)
                        if !hit.body.isEmpty {
                            words(hit.body, size: 13)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                    Text(meta)
                        .font(.yap(12, relativeTo: .caption1).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // Past the mark, so that the marks stand in one column.
        .overlay(alignment: .bottom) { YapHairline(faint: true).padding(.leading, 48) }
        .accessibilityElement(children: .combine)
        .accessibilityHint("Shows it where it is")
        .accessibilityIdentifier("search_hit_row")
    }

    @ViewBuilder
    private var mark: some View {
        if hit.kind == .visual, let moment = visual.moment(hit.itemUUID), !visual.isPrivacyLocked, !moment.isLocked {
            YapDeckVisualThumb(moment: moment, width: 36, height: 36, radius: 6, showsDuration: false)
                .padding(.top, 2)
        } else {
            Image(systemName: symbol)
                .font(.yap(14, .medium, relativeTo: .subheadline, limit: 1.2))
                .foregroundStyle(.secondary)
                .frame(height: 22)
                .accessibilityHidden(true)
        }
    }

    private var symbol: String {
        switch hit.kind {
        case .ambientTurn: return "waveform"
        case .macMoment: return "desktopcomputer"
        case .meetingTurn, .meeting: return "person.2.wave.2"
        case .visual: return "photo"
        case .bookmark: return "bookmark"
        case .dictation: return "mic"
        case .saved: return "tray.and.arrow.down"
        case .note: return "note.text"
        case .person: return "person.crop.circle"
        }
    }

    private var fallback: String { hit.context.isEmpty ? hit.kind.section.title : hit.context }

    /// "Yesterday, 2:14 PM · Maya · Budget Review".
    private var meta: String {
        var parts: [String] = []
        if hit.kind == .person {
            // Somebody whose voice is known and who was not in a conversation since.
            if hit.date.timeIntervalSince1970 > 0 { parts.append("Last heard \(YapMeetingLibrary.dayLabel(hit.day))") }
        } else {
            let time = hit.date.formatted(date: .omitted, time: .shortened)
            parts.append(showsDay ? "\(YapMeetingLibrary.dayLabel(hit.day)), \(time)" : time)
        }
        if !hit.speaker.isEmpty { parts.append(hit.speaker) }
        if !hit.context.isEmpty { parts.append(hit.context) }
        if hit.capturedWhileLocked { parts.append(YapLockedCaptureCopy.badge) }
        if hit.isFromMac, hit.kind != .dictation { parts.append("From Mac") }
        return parts.joined(separator: " · ")
    }

    private func plain(_ text: String) -> YapSearchSnippet { YapSnippetParser.parse(text) }

    private func words(_ snippet: YapSearchSnippet, size: CGFloat, weight: Font.Weight = .regular) -> Text {
        var line = AttributedString()
        for run in snippet.runs {
            var piece = AttributedString(run.text)
            if run.isMatch {
                piece.font = .yap(size, .semibold, relativeTo: .subheadline)
                // The orange itself is too light to read on paper.
                piece.foregroundColor = scheme == .dark ? YapEditorialPalette.accent : Color(hex: 0xB23A0C)
            }
            line += piece
        }
        return Text(line).font(.yap(size, weight, relativeTo: .subheadline))
    }
}
