import AppKit
import SwiftUI

// MARK: - Companion rail

/// The 288pt right rail of a saved meeting. With no renderable agent panels it is exactly the
/// Notes pane (zero extra chrome). With panels, a quiet two-segment header switches between the
/// agent's panels and the user's Notes; the Notes editor keeps its identity (and focus) whenever
/// panels arrive or change in the background.
struct MeetingCompanionRail: View {
    @ObservedObject var store: AppStore
    var headerHeight: CGFloat = 32
    /// When true, renders flush with a crisp 0.5 pt leading hairline and subtle translucent surface
    /// so the full-width Meeting Detail cover backdrop flows seamlessly behind the rail.
    var translucentOverCover: Bool = false
    var onCollapse: (() -> Void)? = nil
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let hasPanels = store.selectedMeetingHasAgentPanels
        let showAgent = hasPanels && store.companionRailTab == .agent
        let content = VStack(alignment: .leading, spacing: 0) {
            if hasPanels {
                header
                Rectangle()
                    .fill(Surface.faintHairline(scheme))
                    .frame(height: 0.5)
            }
            if showAgent {
                MeetingAgentPanelsView(store: store)
            } else {
                MeetingSideNotesPane(
                    store: store,
                    onCollapse: onCollapse,
                    showsHeader: !hasPanels,
                    drawsCard: false,
                    headerHeight: headerHeight
                )
            }
        }
        if translucentOverCover {
            content
                .background(scheme == .dark ? Color.black.opacity(0.14) : Color.white.opacity(0.28))
                .overlay(alignment: .leading) {
                    Rectangle()
                        .fill(Surface.hairline(scheme))
                        .frame(width: 0.5)
                }
        } else {
            let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
            content
                .background(shape.fill(Surface.card(scheme)))
                .clipShape(shape)
                .overlay(shape.strokeBorder(Surface.hairline(scheme), lineWidth: 0.5))
        }
    }

    private var agentSegmentTitle: String {
        let panels = store.selectedMeetingRenderablePanels
        guard panels.count == 1 else { return "Agent" }
        let title = panels[0].title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return "Agent" }
        return title.count > 14 ? String(title.prefix(13)) + "…" : title
    }

    private var header: some View {
        HStack(spacing: 2) {
            segment(
                agentSegmentTitle, tab: .agent,
                dot: store.hasUnseenAgentPanelsUpdate && store.companionRailTab != .agent ? Palette.accent : nil)
            segment(
                "Notes", tab: .notes,
                dot: store.selectedMeetingHasNotesOrMoments ? Palette.ink(scheme).opacity(0.35) : nil)
            Spacer(minLength: 4)
            if let onCollapse {
                Button(action: onCollapse) {
                    Image(systemName: "sidebar.right")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(QuietButtonStyle())
                .help("Hide Panel")
                .accessibilityLabel("Hide Panel")
            }
        }
        .padding(.leading, 8)
        .padding(.trailing, 8)
        .frame(height: headerHeight)
    }

    private func segment(_ title: String, tab: CompanionRailTab, dot: Color?) -> some View {
        let active = store.companionRailTab == tab
        return Button {
            withAnimation(.easeOut(duration: 0.14)) { store.selectCompanionRailTab(tab) }
        } label: {
            HStack(spacing: 4) {
                Text(title)
                    .font(.system(size: 12, weight: active ? .semibold : .medium))
                    .foregroundStyle(active ? Palette.ink(scheme) : Palette.ink(scheme).opacity(0.5))
                    .lineLimit(1)
                if let dot {
                    Circle().fill(dot).frame(width: 4.5, height: 4.5)
                }
            }
            .padding(.horizontal, 7)
            .frame(height: 22)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(active ? Surface.wash(scheme) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

// MARK: - Panels

struct MeetingAgentPanelsView: View {
    @ObservedObject var store: AppStore
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let panels = store.selectedMeetingRenderablePanels
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(panels.enumerated()), id: \.element.id) { index, panel in
                    if index > 0 {
                        Rectangle()
                            .fill(Surface.faintHairline(scheme))
                            .frame(height: 0.5)
                            .padding(.horizontal, 12)
                    }
                    AgentPanelCard(store: store, panel: panel)
                }
            }
            .padding(.vertical, 2)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

/// One agent panel: a collapsible section (state persisted in `agent_panel_state.json`).
struct AgentPanelCard: View {
    @ObservedObject var store: AppStore
    let panel: AgentPanel
    @Environment(\.colorScheme) private var scheme
    @State private var hoveringHeader = false

    private var collapsed: Bool { store.selectedMeetingAgentPanelState.collapsedPanelIds.contains(panel.id) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeOut(duration: 0.16)) { store.toggleAgentPanelCollapsed(panel.id) }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(collapsed ? 0 : 90))
                    Text(panel.title)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Palette.ink(scheme))
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Spacer(minLength: 4)
                    if let progress = panel.checklistProgress {
                        Text("\(progress.done)/\(progress.total)")
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(.tertiary)
                    }
                }
                .padding(.vertical, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(panel.title), \(collapsed ? "collapsed" : "expanded")")

            if !collapsed {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(panel.blocks.filter(\.isRenderable)) { block in
                        AgentBlockView(store: store, panelId: panel.id, block: block)
                    }
                }
                .padding(.leading, 14)
                .padding(.bottom, 4)
                .transition(.opacity)

                if let source = panel.source {
                    Text(attribution(source))
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                        .padding(.leading, 14)
                        .padding(.top, 4)
                        .padding(.bottom, 2)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
        .contextMenu {
            Button("Copy Section") {
                var single = MeetingAgentSurface(panels: [panel])
                single.updatedAt = ""
                let text = MeetingAgentPanelMarkdown.render(single, state: MeetingAgentPanelState())
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text + "\n", forType: .string)
            }
        }
    }

    private func attribution(_ source: AgentPanelSource) -> String {
        guard let raw = source.updatedAt, let date = HookClock.parse(raw) else { return source.agent }
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .abbreviated
        return "\(source.agent) · \(f.localizedString(for: date, relativeTo: Date()))"
    }
}

struct AgentBlockView: View {
    @ObservedObject var store: AppStore
    let panelId: String
    let block: AgentBlock

    var body: some View {
        switch block {
        case .markdown(let b):
            AgentMarkdownView(store: store, text: b.text)
        case .checklist(let b):
            ChecklistBlockView(store: store, panelId: panelId, block: b)
        case .list(let b):
            ListBlockView(store: store, block: b)
        case .facts(let b):
            FactsBlockView(store: store, block: b)
        case .callout(let b):
            CalloutBlockView(store: store, block: b)
        case .unknown:
            EmptyView()
        }
    }
}

// MARK: - Inline text (Markdown subset + timestamp links)

enum AgentInlineText {
    static let timestampScheme = "yap-ts"

    /// Inline Markdown with `[MM:SS]` turned into accent timestamp links and disallowed links made inert.
    static func attributed(_ raw: String, customSchemes: [String]) -> AttributedString {
        var source = ""
        var cursor = raw.startIndex
        for match in AgentTimestamp.matches(in: raw) {
            source += raw[cursor..<match.range.lowerBound]
            let label = String(raw[match.range]).dropFirst().dropLast()
            // Skip `[01:12](url)`: that is already a Markdown link with a clock label.
            if raw[match.range.upperBound...].hasPrefix("(") {
                source += raw[match.range]
            } else {
                source += "[\(label)](\(timestampScheme):\(Int(match.seconds)))"
            }
            cursor = match.range.upperBound
        }
        source += raw[cursor...]
        var attributed = (try? AttributedString(
            markdown: source,
            options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(raw)
        for run in attributed.runs {
            guard let url = run.link else { continue }
            if url.scheme == timestampScheme {
                attributed[run.range].font = .system(size: 11, weight: .semibold).monospacedDigit()
                attributed[run.range].foregroundColor = Palette.accent
            } else if !AgentURLPolicy.isAllowed(url, customSchemes: customSchemes) {
                attributed[run.range].link = nil
            } else {
                attributed[run.range].foregroundColor = Palette.accent
            }
        }
        return attributed
    }

    static func seconds(fromTimestampURL url: URL) -> Double? {
        guard url.scheme == timestampScheme else { return nil }
        return Double(url.absoluteString.dropFirst(timestampScheme.count + 1))
    }
}

/// Opens timestamp links in the transcript and safe links in the browser; refuses everything else.
private struct AgentLinkHandling: ViewModifier {
    @ObservedObject var store: AppStore

    func body(content: Content) -> some View {
        content
            .tint(Palette.accent)
            .environment(\.openURL, OpenURLAction { url in
                if let seconds = AgentInlineText.seconds(fromTimestampURL: url) {
                    if let id = store.selectedMeetingId {
                        store.meetingMomentJump = MeetingMomentJump(meetingId: id, timestampSeconds: seconds, segmentId: nil)
                    }
                    return .handled
                }
                guard AgentURLPolicy.isAllowed(url, customSchemes: store.config.allowedAgentURLSchemes) else {
                    return .discarded
                }
                NSWorkspace.shared.open(url)
                return .handled
            })
    }
}

/// Inline-formatted text sized for the 264pt rail column.
struct AgentInlineTextView: View {
    @ObservedObject var store: AppStore
    let text: String
    var size: CGFloat = 12
    var color: Color? = nil

    var body: some View {
        Text(AgentInlineText.attributed(text, customSchemes: store.config.allowedAgentURLSchemes))
            .font(.system(size: size))
            .foregroundStyle(color ?? Color.primary.opacity(0.9))
            .lineSpacing(1.5)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .modifier(AgentLinkHandling(store: store))
    }
}

/// Paragraphs, `###` headings, and single-level `-` / `1.` lists.
struct AgentMarkdownView: View {
    @ObservedObject var store: AppStore
    let text: String

    enum Line: Equatable {
        case heading(String)
        case bullet(String)
        case numbered(String, String)
        case paragraph(String)
        case gap
    }

    static func parse(_ text: String) -> [Line] {
        var out: [Line] = []
        for rawLine in text.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty {
                if let last = out.last, last != .gap { out.append(.gap) }
                continue
            }
            if line.hasPrefix("#") {
                let stripped = line.drop(while: { $0 == "#" })
                if stripped.hasPrefix(" ") {
                    out.append(.heading(stripped.trimmingCharacters(in: .whitespaces)))
                    continue
                }
            }
            if line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("• ") {
                out.append(.bullet(String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces)))
                continue
            }
            if let dot = line.firstIndex(where: { $0 == "." || $0 == ")" }), dot > line.startIndex,
               line[line.startIndex..<dot].allSatisfy(\.isNumber), line[line.index(after: dot)...].hasPrefix(" ")
            {
                out.append(.numbered(String(line[line.startIndex..<dot]), String(line[line.index(after: dot)...]).trimmingCharacters(in: .whitespaces)))
                continue
            }
            if case .paragraph(let previous)? = out.last {
                out[out.count - 1] = .paragraph(previous + " " + line)
            } else {
                out.append(.paragraph(line))
            }
        }
        while out.last == .gap { out.removeLast() }
        return out
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(Self.parse(text).enumerated()), id: \.offset) { _, line in
                switch line {
                case .heading(let t):
                    AgentInlineTextView(store: store, text: t, size: 12)
                        .fontWeight(.semibold)
                        .padding(.top, 2)
                case .bullet(let t):
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("•").font(.system(size: 12)).foregroundStyle(.tertiary)
                        AgentInlineTextView(store: store, text: t)
                    }
                case .numbered(let n, let t):
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Text("\(n).").font(.system(size: 11.5).monospacedDigit()).foregroundStyle(.secondary)
                        AgentInlineTextView(store: store, text: t)
                    }
                case .paragraph(let t):
                    AgentInlineTextView(store: store, text: t)
                case .gap:
                    Color.clear.frame(height: 2)
                }
            }
        }
    }
}

// MARK: - Shared bits

/// `[MM:SS]` chip, same look as the Moments list: plays audio and highlights the transcript turn.
struct AgentTimestampChip: View {
    @ObservedObject var store: AppStore
    let seconds: Double
    @Environment(\.colorScheme) private var scheme
    @State private var hovering = false

    var body: some View {
        let label = MeetingFormatting.clock(seconds)
        Button {
            if let id = store.selectedMeetingId {
                store.meetingMomentJump = MeetingMomentJump(meetingId: id, timestampSeconds: seconds, segmentId: nil)
            }
        } label: {
            Text(label)
                .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                .foregroundStyle(hovering ? Palette.accent : Palette.ink(scheme).opacity(0.78))
                .padding(.horizontal, 5.5)
                .frame(height: 18)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(hovering ? Palette.accent.opacity(scheme == .dark ? 0.20 : 0.12) : Surface.control(scheme))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(hovering ? Palette.accent.opacity(0.5) : Surface.hairline(scheme), lineWidth: 0.5)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Play from \(label) and show it in the transcript")
        .accessibilityLabel("Jump to \(label)")
    }
}

/// Small external-link affordance; renders nothing for disallowed schemes.
struct AgentLinkIcon: View {
    @ObservedObject var store: AppStore
    let raw: String?

    var body: some View {
        if let url = AgentURLPolicy.safeURL(raw, customSchemes: store.config.allowedAgentURLSchemes) {
            Button {
                NSWorkspace.shared.open(url)
            } label: {
                Image(systemName: "arrow.up.right.square")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help(AgentURLPolicy.helpText(for: url))
            .accessibilityLabel("Open link")
        }
    }
}

private struct AgentBlockTitle: View {
    let title: String?
    var trailing: String? = nil

    var body: some View {
        if let title, !title.isEmpty {
            HStack(spacing: 6) {
                Text(title)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                if let trailing {
                    Text(trailing)
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }
}

// MARK: - Block views

struct ChecklistBlockView: View {
    @ObservedObject var store: AppStore
    let panelId: String
    let block: ChecklistBlock
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            let done = block.items.filter(\.checked).count
            AgentBlockTitle(title: block.title, trailing: "\(done)/\(block.items.count)")
            ForEach(block.items) { item in
                row(item)
            }
        }
    }

    private func row(_ item: ChecklistItem) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Button {
                withAnimation(.easeOut(duration: 0.12)) {
                    store.toggleAgentChecklistItem(panelId: panelId, blockId: block.id, itemId: item.id)
                }
            } label: {
                AgentCheckbox(checked: item.checked)
                    .padding(.top, 1.5)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(item.text)
            .accessibilityValue(item.checked ? "Done" : "Not done")

            VStack(alignment: .leading, spacing: 3) {
                Text(AgentInlineText.attributed(item.text, customSchemes: store.config.allowedAgentURLSchemes))
                    .font(.system(size: 12))
                    .foregroundStyle(item.checked ? Color.secondary : Color.primary.opacity(0.9))
                    .strikethrough(item.checked, color: .secondary.opacity(0.6))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .modifier(AgentLinkHandling(store: store))
                if hasMeta(item) {
                    HStack(spacing: 5) {
                        if let assignee = item.assignee, !assignee.isEmpty {
                            Text(assignee)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(Palette.ink(scheme).opacity(0.72))
                                .lineLimit(1)
                                .padding(.horizontal, 6)
                                .frame(height: 16)
                                .background(Capsule().fill(Surface.control(scheme)))
                                .overlay(Capsule().strokeBorder(Surface.faintHairline(scheme), lineWidth: 0.5))
                        }
                        if let due = item.due, !due.isEmpty {
                            Text(due)
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        if let t = item.timestampSeconds {
                            AgentTimestampChip(store: store, seconds: t)
                        }
                        AgentLinkIcon(store: store, raw: item.url)
                    }
                }
            }
        }
    }

    private func hasMeta(_ item: ChecklistItem) -> Bool {
        !(item.assignee ?? "").isEmpty || !(item.due ?? "").isEmpty || item.timestampSeconds != nil
            || AgentURLPolicy.safeURL(item.url, customSchemes: store.config.allowedAgentURLSchemes) != nil
    }
}

/// Crisp 14pt square: caret-orange with a white check when done, a hairline outline otherwise.
struct AgentCheckbox: View {
    let checked: Bool
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 3.5, style: .continuous)
        ZStack {
            if checked {
                shape.fill(Palette.accent)
                Image(systemName: "checkmark")
                    .font(.system(size: 8, weight: .heavy))
                    .foregroundStyle(.white)
            } else {
                shape.fill(Surface.control(scheme))
                shape.strokeBorder(Palette.ink(scheme).opacity(scheme == .dark ? 0.32 : 0.28), lineWidth: 1)
            }
        }
        .frame(width: 14, height: 14)
    }
}

struct ListBlockView: View {
    @ObservedObject var store: AppStore
    let block: ListBlock

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            AgentBlockTitle(title: block.title)
            ForEach(Array(block.items.enumerated()), id: \.element.id) { index, item in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    leading(index: index, item: item)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            AgentInlineTextView(store: store, text: item.text)
                            AgentLinkIcon(store: store, raw: item.url)
                        }
                        if let detail = item.detail, !detail.isEmpty {
                            AgentInlineTextView(store: store, text: detail, size: 10.5, color: .secondary)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func leading(index: Int, item: ListItem) -> some View {
        switch block.style {
        case .timestamp:
            if let t = item.timestampSeconds {
                AgentTimestampChip(store: store, seconds: t)
            } else {
                Text("•").font(.system(size: 12)).foregroundStyle(.tertiary)
            }
        case .numbered:
            Text("\(index + 1).")
                .font(.system(size: 11.5).monospacedDigit())
                .foregroundStyle(.secondary)
        case .bullet:
            if let t = item.timestampSeconds {
                AgentTimestampChip(store: store, seconds: t)
            } else {
                Text("•").font(.system(size: 12)).foregroundStyle(.tertiary)
            }
        }
    }
}

struct FactsBlockView: View {
    @ObservedObject var store: AppStore
    let block: FactsBlock

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            AgentBlockTitle(title: block.title)
            ForEach(Array(block.items.enumerated()), id: \.offset) { _, item in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(item.label)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .frame(width: 86, alignment: .leading)
                    if let url = AgentURLPolicy.safeURL(item.url, customSchemes: store.config.allowedAgentURLSchemes) {
                        Button {
                            NSWorkspace.shared.open(url)
                        } label: {
                            Text(item.value)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(Palette.accent)
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .buttonStyle(.plain)
                        .help(AgentURLPolicy.helpText(for: url))
                    } else {
                        Text(item.value)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Color.primary.opacity(0.9))
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                    Spacer(minLength: 0)
                }
            }
        }
    }
}

struct CalloutBlockView: View {
    @ObservedObject var store: AppStore
    let block: CalloutBlock
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        let accent = block.tone == .accent
        HStack(alignment: .top, spacing: 0) {
            if accent {
                Rectangle().fill(Palette.accent).frame(width: 2)
            }
            VStack(alignment: .leading, spacing: 3) {
                if let title = block.title, !title.isEmpty {
                    Text(title)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(Palette.ink(scheme))
                }
                if !block.text.isEmpty {
                    AgentInlineTextView(store: store, text: block.text, size: 11.5)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 7)
            Spacer(minLength: 0)
        }
        .background(
            shape.fill(accent ? Palette.accent.opacity(scheme == .dark ? 0.13 : 0.08) : Surface.control(scheme))
        )
        .clipShape(shape)
        .overlay(shape.strokeBorder(accent ? Palette.accent.opacity(0.22) : Surface.faintHairline(scheme), lineWidth: 0.5))
    }
}
