import AppKit
import SwiftUI

// MARK: - Ambient, laid out as a ledger with a contact sheet in the middle

/// Three columns that never change their job: the rail says when, the contact sheet says what
/// happened, and the inspector holds the one thing that is open under the live controls. Opening
/// something never moves the sheet, and changing the day never moves a control.
///
/// Everything here draws what `AmbientTimelineView` hands it. What the Ambient Vault withholds is
/// left out there, before it reaches a card.
struct AmbientLedgerTimelineView<Rail: View, Canvas: View, Inspector: View>: View {
    let railFolded: Bool
    @ViewBuilder var rail: () -> Rail
    @ViewBuilder var canvas: (AmbientLedgerMetrics) -> Canvas
    @ViewBuilder var inspector: () -> Inspector

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        GeometryReader { geo in
            let metrics = AmbientLedgerMetrics.resolve(width: geo.size.width, railFolded: railFolded)
            HStack(spacing: 0) {
                if metrics.showsRail {
                    rail()
                        .frame(width: metrics.railWidth)
                        .background(AmbientLedgerPaint.side(scheme))
                        .overlay(alignment: .trailing) { divider }
                }
                canvas(metrics)
                    .frame(width: metrics.canvasWidth)
                    .frame(maxHeight: .infinity, alignment: .top)
                inspector()
                    .frame(width: metrics.inspectorWidth)
                    .background(AmbientLedgerPaint.side(scheme))
                    .overlay(alignment: .leading) { divider }
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
        }
    }

    private var divider: some View {
        Rectangle().fill(Surface.faintHairline(scheme)).frame(width: 1).accessibilityHidden(true)
    }
}

/// Matte stone: tints of black and white over the window, and one accent.
enum AmbientLedgerPaint {
    static func side(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.black.opacity(0.14) : Color.black.opacity(0.025)
    }

    static func card(_ scheme: ColorScheme, hovering: Bool = false) -> Color {
        if scheme == .dark { return Color.white.opacity(hovering ? 0.085 : 0.055) }
        return Color.white.opacity(hovering ? 0.95 : 0.68)
    }

    static func selected(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.1) : Color.black.opacity(0.065)
    }

    static let radius: CGFloat = 9
}

/// A matte card's fill and its edge: a hairline, or the accent when it is the one that is open.
private struct AmbientLedgerCardSurface: ViewModifier {
    var selected = false
    var hovering = false
    var radius = AmbientLedgerPaint.radius
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .background(shape.fill(AmbientLedgerPaint.card(scheme, hovering: hovering)))
            .clipShape(shape)
            .overlay(
                shape.strokeBorder(
                    selected ? Palette.accent : Surface.hairline(scheme), lineWidth: selected ? 1.5 : 1))
            .contentShape(shape)
    }
}

private extension View {
    func ledgerCard(selected: Bool = false, hovering: Bool = false, radius: CGFloat = AmbientLedgerPaint.radius) -> some View {
        modifier(AmbientLedgerCardSurface(selected: selected, hovering: hovering, radius: radius))
    }
}

/// A small label over a group.
private struct AmbientLedgerCaption: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .onOneLine()
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(.tertiary)
    }
}

/// A quiet square button holding one glyph.
struct AmbientLedgerIconButton: View {
    let symbol: String
    let label: String
    var help: String? = nil
    var active = false
    var size: CGFloat = 22
    let action: () -> Void

    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(active ? Palette.accent : Color.secondary.opacity(isEnabled ? 1 : 0.35))
                .frame(width: size, height: size)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(hovering && isEnabled ? Surface.wash(scheme) : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help ?? label)
        .accessibilityLabel(label)
    }
}

/// `Timeline` or `Deck`, as two glyphs in one track.
struct AmbientLayoutToggle: View {
    @Binding var mode: AmbientLayoutMode
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 1) {
            ForEach(AmbientLayoutMode.allCases) { option in
                let selected = option == mode
                Button { mode = option } label: {
                    Image(systemName: option.symbol)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(selected ? Color.primary : Color.secondary)
                        .frame(width: 22, height: 17)
                        .background(
                            RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                                .fill(selected ? Surface.control(scheme) : .clear))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(option == .timeline ? "Timeline: the day as a contact sheet" : "Deck: the hardware deck beside the day")
                .accessibilityLabel("\(option.title) layout")
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(1.5)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Surface.wash(scheme)))
        .fixedSize()
    }
}

// MARK: - Rail: when, what kind, and who is listening

struct AmbientLedgerRailContent {
    var selectedDay: Date
    var days: [Date]
    var counts: [Date: Int]
    var kind: AmbientLedgerKind
    var kindCounts: [AmbientLedgerKind: Int]
    var deck: AmbientDeckContent
    /// When the paired iPhone last sent something, today or before.
    var phoneLastSeen: Date?
    var listeners: [NearbyAmbientListener] = []
    var mutedPeers: [AmbientMutedPeerSummary] = []
    /// Trace is on, or there is something from when it was.
    var showsActivity = false
}

struct AmbientLedgerRail: View {
    let content: AmbientLedgerRailContent
    let feed: DeckLevelFeed
    let onSelectDay: (Date) -> Void
    let onSelectKind: (AmbientLedgerKind) -> Void
    let onMute: (NearbyAmbientListener, AmbientMuteScope) -> Void
    let onUnmute: (NearbyAmbientListener) -> Void
    let onErase: (NearbyAmbientListener) -> Void

    /// Below this height the month folds into its title, so the days keep their room.
    static let calendarHeight: CGFloat = 480

    @Environment(\.colorScheme) private var scheme
    @State private var month: Date?
    @State private var showsMonth = false

    private var calendar: Calendar { .current }
    private var shownMonth: Date { month ?? content.selectedDay }

    var body: some View {
        GeometryReader { geo in
            let tall = geo.size.height >= Self.calendarHeight
            VStack(alignment: .leading, spacing: 0) {
                monthTitle(tall: tall)
                if tall { monthGrid.padding(.horizontal, 10) }
                dayList
                hairline
                filters
                hairline
                devices
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
        }
        .onChange(of: content.selectedDay) { _, _ in
            month = nil
            showsMonth = false
        }
    }

    private var hairline: some View {
        Rectangle().fill(Surface.faintHairline(scheme)).frame(height: 1)
    }

    // MARK: Days

    private func monthTitle(tall: Bool) -> some View {
        HStack(spacing: 2) {
            if tall {
                monthName
            } else {
                Button { showsMonth.toggle() } label: {
                    HStack(spacing: 4) {
                        monthName
                        Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold)).foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Show the month")
                .popover(isPresented: $showsMonth, arrowEdge: .trailing) {
                    monthGrid.padding(12).frame(width: 206)
                }
            }
            Spacer(minLength: 4)
            AmbientLedgerIconButton(symbol: "chevron.left", label: "Earlier month", size: 20) { step(-1) }
            AmbientLedgerIconButton(symbol: "chevron.right", label: "Later month", size: 20) { step(1) }
                .disabled(calendar.isDate(shownMonth, equalTo: Date(), toGranularity: .month))
        }
        .padding(.leading, 16)
        .padding(.trailing, 8)
        .padding(.top, 12)
        .padding(.bottom, 4)
    }

    private var monthName: some View {
        Text(Self.monthFormatter.string(from: shownMonth))
            .onOneLine()
            .font(.system(size: 12, weight: .semibold))
    }

    private func step(_ delta: Int) {
        month = calendar.date(byAdding: .month, value: delta, to: shownMonth)
    }

    private var monthGrid: some View {
        let days = AmbientMonthGrid.days(of: shownMonth, calendar: calendar)
        let today = calendar.startOfDay(for: Date())
        return VStack(spacing: 1) {
            HStack(spacing: 0) {
                ForEach(Array(AmbientMonthGrid.weekdays(calendar: calendar).enumerated()), id: \.offset) { _, name in
                    Text(name)
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(.tertiary)
                        .frame(maxWidth: .infinity)
                }
            }
            .frame(height: 14)
            .accessibilityHidden(true)
            ForEach(0..<6, id: \.self) { week in
                HStack(spacing: 0) {
                    ForEach(0..<7, id: \.self) { column in
                        if let day = days[week * 7 + column] {
                            dayCell(day, today: today)
                        } else {
                            Color.clear.frame(maxWidth: .infinity).frame(height: 21)
                        }
                    }
                }
            }
        }
    }

    private func dayCell(_ day: Date, today: Date) -> some View {
        let selected = calendar.isDate(day, inSameDayAs: content.selectedDay) && content.kind != .saved
        let isToday = day == today
        let count = content.counts[day] ?? 0
        return Button { onSelectDay(day) } label: {
            Text("\(calendar.component(.day, from: day))")
                .font(.system(size: 10.5, weight: selected || isToday ? .semibold : .regular).monospacedDigit())
                .foregroundStyle(
                    selected && isToday ? Color.white
                        : isToday ? Palette.accent
                        : Color.primary.opacity(day > today ? 0.22 : (count > 0 || selected ? 0.9 : 0.45)))
                .frame(width: 20, height: 20)
                .background(
                    Circle().fill(selected ? (isToday ? Palette.accent : AmbientLedgerPaint.selected(scheme)) : .clear))
                .overlay(alignment: .bottom) {
                    if count > 0, !selected {
                        Circle().fill(isToday ? Palette.accent : Color.primary.opacity(0.4)).frame(width: 2.5, height: 2.5)
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(height: 21)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(day > today)
        .accessibilityLabel(AmbientFormat.shortDay.string(from: day))
        .accessibilityValue(count == 0 ? "Nothing kept" : "\(count) kept")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var dayList: some View {
        ScrollView {
            LazyVStack(spacing: 1) {
                ForEach(content.days, id: \.self) { day in
                    AmbientLedgerRailRow(
                        title: AmbientFormat.relativeDay(day, calendar: calendar), symbol: nil,
                        count: content.counts[day],
                        selected: day == content.selectedDay && content.kind != .saved
                    ) { onSelectDay(day) }
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
        }
        .scrollIndicators(.never)
        .frame(minHeight: 34, maxHeight: .infinity)
        .accessibilityLabel("Days")
    }

    // MARK: Kinds

    private var filters: some View {
        VStack(spacing: 1) {
            ForEach(AmbientLedgerKind.allCases.filter { $0 != .activity || content.showsActivity }) { kind in
                AmbientLedgerRailRow(
                    title: kind.title, symbol: kind.symbol, count: content.kindCounts[kind], selected: content.kind == kind
                ) { onSelectKind(kind) }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 8)
    }

    // MARK: Devices and who is nearby

    private var devices: some View {
        VStack(alignment: .leading, spacing: 7) {
            device("laptopcomputer", "This Mac") {
                if content.deck.isLive {
                    AmbientLedgerMeter(feed: feed)
                } else {
                    trailing(content.deck.statusLabel)
                }
            }
            if let phone = content.deck.phoneName {
                device("iphone", phone) {
                    trailing(content.phoneLastSeen.map(Self.lastSeen) ?? "Paired")
                }
                .help(content.phoneLastSeen.map { "Last synced \(AmbientFormat.relativeDay($0)), \(AmbientFormat.time.string(from: $0))" } ?? "Paired")
            }
            ForEach(content.listeners.prefix(3)) { listener($0) }
            if !content.mutedPeers.isEmpty { AmbientMutedPeersHeaderChip(peers: content.mutedPeers) }
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 12)
    }

    private func device<Trailing: View>(
        _ symbol: String, _ name: String, @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        HStack(spacing: 7) {
            Image(systemName: symbol)
                .font(.system(size: 10.5))
                .foregroundStyle(.tertiary)
                .frame(width: 15)
            Text(name)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 6)
            trailing()
        }
        .frame(height: 16)
        .accessibilityElement(children: .combine)
    }

    private func trailing(_ text: String) -> some View {
        Text(text)
            .onOneLine()
            .font(.system(size: 10.5).monospacedDigit())
            .foregroundStyle(.tertiary)
    }

    /// The time today, else the day.
    static func lastSeen(_ date: Date) -> String {
        Calendar.current.isDateInToday(date)
            ? AmbientFormat.pillTime.string(from: date) : AmbientFormat.monthDay.string(from: date)
    }

    private func listener(_ listener: NearbyAmbientListener) -> some View {
        HStack(spacing: 7) {
            Image(systemName: listener.isConfirmedMuted ? "checkmark.shield" : "person.wave.2")
                .font(.system(size: 10.5))
                .foregroundStyle(listener.isConfirmedMuted ? NearbyAmbientCopy.emerald(scheme) : Color.secondary.opacity(0.6))
                .frame(width: 15)
            Text(listener.displayName)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 6)
            Menu {
                Text(NearbyAmbientCopy.menuStatus(listener))
                if listener.isConfirmedMuted {
                    Button("Unmute Me") { onUnmute(listener) }
                    Button("Erase My Last 5 Minutes") { onErase(listener) }
                } else {
                    Button("Mute Me This Session") { onMute(listener, .session) }
                    Button("Mute Me for 1 Hour") { onMute(listener, .oneHour) }
                    Button("Mute Me for the Rest of Today") { onMute(listener, .today) }
                    Button("Mute Me Until I Unmute") { onMute(listener, .always) }
                }
            } label: {
                Text(listener.isConfirmedMuted ? "Muted" : listener.isPendingMute ? "Muting" : "Nearby")
                    .font(.system(size: 10.5))
            }
            .menuStyle(.borderlessButton)
            .tint(.secondary)
            .fixedSize()
            .disabled(listener.isPendingMute)
            .accessibilityLabel("Mute myself on \(listener.displayName)’s Mac")
        }
        .frame(height: 16)
        .help("\(listener.displayName) · \(NearbyAmbientCopy.menuStatus(listener))")
    }

    private static let monthFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MMMM yyyy"
        return f
    }()
}

/// One row of the rail: a day or a kind, and how many. The count is never cut short.
struct AmbientLedgerRailRow: View {
    let title: String
    let symbol: String?
    let count: Int?
    let selected: Bool
    let action: () -> Void

    @Environment(\.colorScheme) private var scheme
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                if let symbol {
                    Image(systemName: symbol)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(selected ? Palette.accent : Color.secondary)
                        .frame(width: 15)
                }
                Text(title)
                    .font(.system(size: 12, weight: selected ? .medium : .regular))
                    .foregroundStyle(selected ? Color.primary : Color.primary.opacity(0.72))
                    .onOneLine()
                Spacer(minLength: 6)
                if let count, count > 0 {
                    Text("\(count)")
                        .font(.system(size: 10.5).monospacedDigit())
                        .foregroundStyle(.tertiary)
                        .onOneLine()
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 25)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(selected ? AmbientLedgerPaint.selected(scheme) : hovering ? Surface.wash(scheme) : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityLabel(title)
        .accessibilityValue(count.map { "\($0)" } ?? "")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Five small bars that follow this Mac's microphone.
private struct AmbientLedgerMeter: View {
    @ObservedObject var feed: DeckLevelFeed

    var body: some View {
        let lit = Int((min(1, Double(feed.level) * 1.3) * 5).rounded(.up))
        HStack(spacing: 2) {
            ForEach(0..<5, id: \.self) { i in
                RoundedRectangle(cornerRadius: 0.75)
                    .fill(i < lit ? Palette.accent : Color.primary.opacity(0.16))
                    .frame(width: 2, height: 9)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Microphone level")
        .accessibilityValue("\(Int(feed.level * 100)) percent")
    }
}

// MARK: - Header

struct AmbientLedgerHeaderActions {
    var toggleRail: () -> Void = {}
    var earlierDay: (() -> Void)?
    var laterDay: (() -> Void)?
    var openSearch: () -> Void = {}
    var catchUp: (QuickRecapWindow) -> Void = { _ in }
    var forget: (AmbientRecordingController.ForgetWindow) -> Void = { _ in }
}

/// The day, what it held, and the few things done to all of it. Two rows of fixed height: the
/// words give way in steps as it narrows, and nothing in it wraps or is cut short.
struct AmbientLedgerHeader<Sleeve: View, Search: View>: View {
    let title: String
    /// Said beside the title when there is room: `Tue, Dec 22`.
    let date: String
    /// The title alone, when there is not: it still says which day it is.
    let shortTitle: String
    /// What the day held, longest first.
    let summaries: [String]
    let railVisible: Bool
    /// The day arrows stand in for the rail while it is folded away.
    let showsDayArrows: Bool
    let isSearching: Bool
    let actions: AmbientLedgerHeaderActions
    @Binding var mode: AmbientLayoutMode
    @ViewBuilder var sleeve: () -> Sleeve
    @ViewBuilder var search: () -> Search

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                AmbientLedgerIconButton(
                    symbol: "sidebar.left", label: railVisible ? "Hide days" : "Show days", action: actions.toggleRail)
                if showsDayArrows {
                    HStack(spacing: 0) {
                        AmbientLedgerIconButton(symbol: "chevron.left", label: "Earlier day", size: 20) { actions.earlierDay?() }
                            .disabled(actions.earlierDay == nil)
                        AmbientLedgerIconButton(symbol: "chevron.right", label: "Later day", size: 20) { actions.laterDay?() }
                            .disabled(actions.laterDay == nil)
                    }
                }
                if isSearching {
                    search().frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    sleeve()
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            heading(title)
                            if !date.isEmpty {
                                Text(date).onOneLine().font(.system(size: 12)).foregroundStyle(.secondary)
                            }
                        }
                        heading(shortTitle)
                    }
                    Spacer(minLength: 4)
                    AmbientLedgerIconButton(
                        symbol: "magnifyingglass", label: "Search moments", help: "Search moments (⌘F)",
                        action: actions.openSearch)
                }
                AmbientLayoutToggle(mode: $mode)
            }
            .frame(height: 30)

            ViewThatFits(in: .horizontal) {
                secondRow(summaries.first ?? "", compact: false)
                ForEach(Array(summaries.enumerated()), id: \.offset) { _, summary in
                    secondRow(summary, compact: true)
                }
            }
            .frame(height: 22)
        }
    }

    private func heading(_ text: String) -> some View {
        Text(text)
            .onOneLine()
            .font(.system(size: 20, weight: .bold))
            .tracking(-0.4)
            .foregroundStyle(.primary)
            .accessibilityAddTraits(.isHeader)
    }

    private func secondRow(_ summary: String, compact: Bool) -> some View {
        HStack(spacing: 10) {
            Text(summary)
                .onOneLine()
                .font(.system(size: 11.5).monospacedDigit())
                .foregroundStyle(.secondary)
            Spacer(minLength: 6)
            catchUp(compact: compact)
            forgetMenu
        }
    }

    @ViewBuilder
    private func catchUp(compact: Bool) -> some View {
        if compact {
            Menu {
                Section("Catch-Up") {
                    ForEach(QuickRecapWindow.allCases) { window in
                        Button("Last \(window.rawValue) Minutes") { actions.catchUp(window) }
                    }
                }
            } label: {
                Image(systemName: "clock.arrow.circlepath").font(.system(size: 11.5, weight: .medium))
            }
            .menuStyle(.borderlessButton)
            .tint(.secondary)
            .fixedSize()
            .help("Catch up on the last few minutes")
            .accessibilityLabel("Catch-Up")
        } else {
            HStack(spacing: 6) {
                Label("Catch-Up", systemImage: "clock.arrow.circlepath")
                    .onOneLine()
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                HStack(spacing: 1) {
                    ForEach(QuickRecapWindow.allCases) { window in
                        AmbientLedgerCatchUpKey(window: window) { actions.catchUp(window) }
                    }
                }
                .padding(1.5)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Surface.wash(scheme)))
            }
            .fixedSize()
        }
    }

    private var forgetMenu: some View {
        Menu {
            Button("Last 15 Minutes") { actions.forget(.last15Minutes) }
            Button("Last Hour") { actions.forget(.lastHour) }
            Button("Current Episode") { actions.forget(.currentEpisode) }
        } label: {
            Text("Forget").font(.system(size: 11, weight: .medium))
        }
        .menuStyle(.borderlessButton)
        .tint(.secondary)
        .fixedSize()
        .help("Permanently delete recent ambient audio, transcripts, cues and open loops")
    }
}

private struct AmbientLedgerCatchUpKey: View {
    let window: QuickRecapWindow
    let action: () -> Void
    @Environment(\.colorScheme) private var scheme
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text(window.shortLabel)
                .onOneLine()
                .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                .foregroundStyle(hovering ? Color.primary : Color.secondary)
                .padding(.horizontal, 7)
                .frame(height: 17)
                .background(
                    RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                        .fill(hovering ? Surface.control(scheme) : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("What was said in the last \(window.rawValue) minutes")
        .accessibilityLabel("Catch up on the last \(window.rawValue) minutes")
    }
}

// MARK: - Contact sheet

/// Pictures a preview brings with it, and what the vault allows to be drawn.
struct AmbientLedgerPictures {
    var photos: [String: NSImage] = [:]
    var attachments: [String: NSImage] = [:]
    var privacy: AmbientLocalAttachmentPrivacy = .open
}

/// One picture or file, at the size it is given. `large` reads it sharp enough for the inspector.
struct AmbientLedgerPicture: View {
    let visual: DeckVisual
    let width: CGFloat
    let height: CGFloat
    var radius: CGFloat = 0
    var large = false
    let pictures: AmbientLedgerPictures

    var body: some View {
        switch visual {
        case .photo(let photo):
            AmbientPhotoThumbnail(
                photo: photo, width: max(1, width), height: max(1, height), cornerRadius: radius,
                previewImage: pictures.photos[photo.id],
                maxPixels: large ? AmbientPhotoImageCache.lightboxPixels : AmbientPhotoImageCache.thumbnailPixels)
        case .attachment(let attachment):
            AmbientAttachmentThumbnail(
                attachment: attachment, width: max(1, width), height: max(1, height), cornerRadius: radius,
                privacy: pictures.privacy, previewImage: pictures.attachments[attachment.id],
                maxPixels: large ? AmbientAttachmentThumbnailCache.previewPixels : AmbientAttachmentThumbnailCache.thumbnailPixels)
        }
    }
}

/// Lays cards out in justified rows (`AmbientSheetArrangement`).
struct AmbientSheetLayout: Layout {
    struct Basis: LayoutValueKey {
        static let defaultValue = AmbientSheetBasis(width: 200)
    }

    var cardHeight: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.replacingUnspecifiedDimensions(by: CGSize(width: 480, height: 0)).width
        return CGSize(width: width, height: AmbientSheetArrangement.height(of: frames(width, subviews)))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, frame) in zip(subviews, frames(bounds.width, subviews)) {
            view.place(
                at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), proposal: ProposedViewSize(frame.size))
        }
    }

    private func frames(_ width: CGFloat, _ subviews: Subviews) -> [CGRect] {
        AmbientSheetArrangement.frames(subviews.map { $0[Basis.self] }, width: width, height: cardHeight)
    }
}

/// What the sheet needs to draw and open a card.
struct AmbientLedgerSheetContext {
    var pictures = AmbientLedgerPictures()
    /// The id of the card that is open, and of the picture in it when one was picked.
    var openCard: String?
    var openVisual: String?
    var unlockingId: String?
    var unlockError: (id: String, message: String)?
    var face: (AmbientTimelineMoment) -> AmbientLedgerMomentFace
    /// What may be shown of a moment's pictures and files, oldest first.
    var visuals: (AmbientTimelineMoment) -> [DeckVisual]
    /// Whether a cue was heard in a conversation it can open.
    var opensCue: (AmbientTimelineCue) -> Bool
    /// What was going on around a card, when Trace knows: `While at Office · Xcode`.
    var trace: (AmbientLedgerCard) -> String? = { _ in nil }
    var open: (AmbientLedgerCard) -> Void
    var delete: (AmbientLocalAttachment) -> Void
}

/// The day as cards: sections of hours, each a few justified rows.
struct AmbientLedgerSheet: View {
    let sections: [AmbientLedgerSection]
    let cardHeight: CGFloat
    let context: AmbientLedgerSheetContext

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ForEach(sections) { section in
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    Text(section.label)
                        .onOneLine()
                        .font(.system(size: 11, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.secondary)
                    Rectangle().fill(Surface.faintHairline(scheme)).frame(height: 1)
                    if let quiet = section.quietAfter {
                        Text("then \(AmbientFormat.duration(quiet)) quiet")
                            .onOneLine()
                            .font(.system(size: 10.5).monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)
                AmbientSheetLayout(cardHeight: cardHeight) {
                    ForEach(section.cards) { card in
                        view(for: card)
                            .id(card.id)
                            .layoutValue(
                                key: AmbientSheetLayout.Basis.self,
                                value: AmbientSheetArrangement.basis(card, height: cardHeight, pictures: pictureCount(card)))
                    }
                }
            }
            .id(section.id)
            .padding(.bottom, 18)
        }
    }

    private func pictureCount(_ card: AmbientLedgerCard) -> Int {
        guard case .moment(let m) = card else { return 0 }
        return context.visuals(m).count
    }

    @ViewBuilder
    private func view(for card: AmbientLedgerCard) -> some View {
        switch card {
        case .moment(let m):
            AmbientLedgerMomentCard(
                face: context.face(m), trace: context.trace(card), visuals: context.visuals(m), pictures: context.pictures,
                selected: context.openCard == card.id, openVisual: context.openVisual,
                isUnlocking: context.unlockingId == m.id,
                unlockError: context.unlockError?.id == m.id ? context.unlockError?.message : nil,
                onOpen: { context.open(card) },
                onOpenVisual: { context.open(.visual($0, owner: m.id)) })
        case .meeting(let record):
            AmbientLedgerMeetingCard(record: record, trace: context.trace(card), selected: context.openCard == card.id) {
                context.open(card)
            }
        case .visual(let visual, _):
            AmbientLedgerVisualTile(
                visual: visual, pictures: context.pictures, selected: context.openVisual == visual.id,
                onOpen: { context.open(card) }, onDelete: context.delete)
        case .cue(let cue):
            AmbientLedgerCueCard(cue: cue, onOpen: context.opensCue(cue) ? { context.open(card) } : nil)
        case .quote(let quote, let m):
            AmbientLedgerQuoteCard(quote: quote, selected: context.openCard == "m-\(m.id)") { context.open(card) }
        case .trace(let hour):
            AmbientTraceHourCard(hour: hour) { context.open(card) }
        }
    }
}

/// A time as every card prints it.
private struct AmbientLedgerTime: View {
    let text: String

    var body: some View {
        Text(text)
            .onOneLine()
            .font(.system(size: 11, weight: .medium).monospacedDigit())
            .foregroundStyle(.secondary)
    }
}

/// A conversation: when, what about, the opening words and who, with its pictures beside them. A
/// locked one is a lock, its time and nothing else.
struct AmbientLedgerMomentCard: View {
    let face: AmbientLedgerMomentFace
    var trace: String? = nil
    let visuals: [DeckVisual]
    let pictures: AmbientLedgerPictures
    var selected = false
    var openVisual: String? = nil
    var isUnlocking = false
    var unlockError: String? = nil
    let onOpen: () -> Void
    let onOpenVisual: (DeckVisual) -> Void

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    /// The words keep at least this much of the card.
    private static let words: CGFloat = 176

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let pictureWidth = AmbientSheetArrangement.pictureWidth(size.height)
            let room = Int((size.width - Self.words) / (pictureWidth + 6))
            let shown = face.isLocked ? 0 : max(0, min(visuals.count, AmbientSheetArrangement.cardPictures, room))
            HStack(spacing: 6) {
                Button(action: onOpen) {
                    Group {
                        if face.isLocked { locked } else { words(pictures: shown) }
                    }
                    .padding(.vertical, 11)
                    .padding(.leading, 12)
                    .padding(.trailing, shown > 0 ? 6 : 12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(accessibilityLabel)
                .accessibilityHint(face.isLocked ? "Unlocks this moment with Touch ID" : "Opens this moment beside the timeline")
                .accessibilityAddTraits(selected ? .isSelected : [])
                ForEach(Array(visuals.prefix(shown).enumerated()), id: \.element.id) { index, visual in
                    picture(
                        visual, width: pictureWidth, height: size.height - 16,
                        more: index == shown - 1 ? visuals.count - shown : 0)
                }
            }
            .padding(.trailing, shown > 0 ? 8 : 0)
        }
        .ledgerCard(selected: selected, hovering: hovering)
        .onHover { hovering = $0 }
    }

    private func words(pictures shown: Int) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                if face.isLive { AmbientCaret(animate: !reduceMotion) }
                AmbientLedgerTime(text: face.time)
                Text("· \(face.duration)")
                    .onOneLine()
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(.tertiary)
                Spacer(minLength: 4)
                if let mood = face.mood {
                    Circle()
                        .fill(VibePalette.mood(mood, scheme))
                        .frame(width: 5.5, height: 5.5)
                        .help("Mostly \(mood.label.lowercased())")
                }
                if face.isSaved {
                    Image(systemName: "bookmark.fill").font(.system(size: 9)).foregroundStyle(Palette.accent).help("Saved")
                }
            }
            Text(face.title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .padding(.top, 1)
            Text(face.snippet)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .lineLimit(trace == nil ? 2 : 1)
                .multilineTextAlignment(.leading)
            Spacer(minLength: 0)
            if let trace { AmbientLedgerTraceCaption(text: trace) }
            footer(hiddenPictures: shown == 0 ? visuals.count : 0)
        }
    }

    /// Who spoke, then what is in it: counts keep their width and the names give way.
    private func footer(hiddenPictures: Int) -> some View {
        HStack(spacing: 8) {
            if !face.people.isEmpty {
                Text(face.people)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if hiddenPictures > 0 { count(hiddenPictures, "photo", "\(hiddenPictures) attached") }
            if face.openLoops > 0 { count(face.openLoops, "circle.dashed", "\(face.openLoops) open") }
            if face.quotes > 0 { count(face.quotes, "text.quote", "\(face.quotes) saved lines") }
        }
        .frame(height: 13)
    }

    private func count(_ n: Int, _ symbol: String, _ help: String) -> some View {
        HStack(spacing: 3) {
            Image(systemName: symbol).font(.system(size: 9))
            Text("\(n)").font(.system(size: 10.5).monospacedDigit())
        }
        .foregroundStyle(.tertiary)
        .fixedSize()
        .help(help)
    }

    private var locked: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                AmbientLedgerTime(text: face.time)
                Text("· \(face.duration)").onOneLine().font(.system(size: 11).monospacedDigit()).foregroundStyle(.tertiary)
                Spacer(minLength: 0)
            }
            Spacer(minLength: 0)
            HStack(spacing: 8) {
                if isUnlocking {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "lock.fill").font(.system(size: 13)).foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(face.title).onOneLine().font(.system(size: 12.5, weight: .semibold)).foregroundStyle(.primary)
                    Text(unlockError ?? (isUnlocking ? "Waiting for Touch ID…" : "Unlock with Touch ID"))
                        .font(.system(size: 11))
                        .foregroundStyle(unlockError == nil ? Color.secondary : Color.red.opacity(0.85))
                        .lineLimit(1)
                        .help(unlockError ?? "")
                }
            }
            Spacer(minLength: 0)
        }
    }

    private func picture(_ visual: DeckVisual, width: CGFloat, height: CGFloat, more: Int) -> some View {
        Button { onOpenVisual(visual) } label: {
            AmbientLedgerPicture(visual: visual, width: width, height: height, radius: 6, pictures: pictures)
                .overlay {
                    if more > 0 {
                        RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.black.opacity(0.5))
                        Text("+\(more)")
                            .onOneLine()
                            .font(.system(size: 13, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.white)
                    }
                }
                .overlay {
                    if openVisual == visual.id {
                        RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Palette.accent, lineWidth: 1.5)
                    }
                }
        }
        .buttonStyle(.plain)
        .help("\(visual.kindLabel) · \(AmbientFormat.time.string(from: visual.capturedAt))")
        .accessibilityLabel("\(visual.kindLabel) at \(AmbientFormat.time.string(from: visual.capturedAt))")
    }

    private var accessibilityLabel: String {
        if face.isLocked { return "Locked moment at \(face.time), \(face.duration)" }
        return ["\(face.title) at \(face.time), \(face.duration)", face.people, face.isSaved ? "saved" : ""]
            .filter { !$0.isEmpty }.joined(separator: ", ")
    }
}

/// What was going on around a card, on its last line but one.
private struct AmbientLedgerTraceCaption: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 10.5))
            .foregroundStyle(.tertiary)
            .lineLimit(1)
            .truncationMode(.middle)
            .help(text)
    }
}

/// A formal meeting recorded that day. Its transcript stays in Meetings; this points at it.
struct AmbientLedgerMeetingCard: View {
    let record: MeetingSessionRecord
    var trace: String? = nil
    var selected = false
    let onOpen: () -> Void

    @Environment(\.colorScheme) private var scheme
    @State private var hovering = false

    static func title(_ record: MeetingSessionRecord) -> String {
        let title = record.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? "Untitled meeting" : title
    }

    static func people(_ record: MeetingSessionRecord) -> String {
        AmbientLedgerPeople.line(record.speakerNames.filter { !VibeAnalytics.isUnlabeledSpeakerName($0) })
    }

    var body: some View {
        let span = AmbientTimelineStore.meetingSpan(of: record)
        Button(action: onOpen) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    AmbientLedgerTime(text: AmbientFormat.time.string(from: span.lowerBound))
                    Text("· \(AmbientFormat.duration(span.upperBound.timeIntervalSince(span.lowerBound)))")
                        .onOneLine()
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(.tertiary)
                    Spacer(minLength: 4)
                    Image(systemName: "person.2").font(.system(size: 10)).foregroundStyle(.tertiary)
                }
                Text(Self.title(record))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .padding(.top, 1)
                Text(record.previewText)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(trace == nil ? 2 : 1)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
                if let trace { AmbientLedgerTraceCaption(text: trace) }
                HStack(spacing: 8) {
                    Text(Self.people(record))
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    Text("Meeting").onOneLine().font(.system(size: 10.5)).foregroundStyle(.tertiary)
                }
                .frame(height: 13)
            }
            .padding(.vertical, 11)
            .padding(.leading, 15)
            .padding(.trailing, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .overlay(alignment: .leading) {
                // The ink bar a meeting has on the day scrubber.
                Capsule().fill(Palette.ink(scheme).opacity(0.36)).frame(width: 2.5).padding(.vertical, 12).padding(.leading, 6)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .ledgerCard(selected: selected, hovering: hovering)
        .onHover { hovering = $0 }
        .accessibilityLabel("Meeting, \(Self.title(record)), \(AmbientFormat.time.string(from: span.lowerBound))")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// A photo, a whiteboard, a grab or a file, printed edge to edge with its time.
struct AmbientLedgerVisualTile: View {
    let visual: DeckVisual
    let pictures: AmbientLedgerPictures
    var selected = false
    let onOpen: () -> Void
    let onDelete: (AmbientLocalAttachment) -> Void

    @State private var hovering = false

    private var time: String { AmbientFormat.time.string(from: visual.capturedAt) }

    var body: some View {
        Button(action: onOpen) {
            GeometryReader { geo in
                if visual.isDocument { document(geo.size) } else { print(geo.size) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .ledgerCard(selected: selected, hovering: hovering, radius: 7)
        .onHover { hovering = $0 }
        .help("\(visual.kindLabel) · \(time) · \(visual.title)")
        .accessibilityLabel("\(visual.kindLabel) at \(time), \(visual.title)")
        .accessibilityHint("Opens it beside the timeline")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .contextMenu {
            switch visual {
            case .photo(let photo):
                Button("Copy Text") { AmbientPhotoActions.copyText(photo) }
                    .disabled(AmbientPhotoActions.copyableText(photo).isEmpty)
                Button("Show in Finder") { AmbientPhotoActions.revealInFinder(photo) }
            case .attachment(let attachment):
                AmbientAttachmentMenu(attachment: attachment, privacy: pictures.privacy) { onDelete(attachment) }
            }
        }
    }

    private func print(_ size: CGSize) -> some View {
        AmbientLedgerPicture(visual: visual, width: size.width, height: size.height, pictures: pictures)
            .overlay(alignment: .bottom) {
                HStack(spacing: 5) {
                    Text(time).onOneLine().font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                    Spacer(minLength: 2)
                    Image(systemName: visual.kindSymbol).font(.system(size: 9.5, weight: .medium))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 8)
                .padding(.bottom, 6)
                .padding(.top, 20)
                .background(LinearGradient(colors: [.clear, .black.opacity(0.55)], startPoint: .top, endPoint: .bottom))
            }
    }

    private func document(_ size: CGSize) -> some View {
        let page = max(20, size.height - 56)
        return VStack(alignment: .leading, spacing: 2) {
            AmbientLedgerPicture(visual: visual, width: page * 0.78, height: page, radius: 3, pictures: pictures)
            Spacer(minLength: 2)
            Text(visual.title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.middle)
            Text("\(time) · \(visual.kindLabel)")
                .onOneLine()
                .font(.system(size: 10.5).monospacedDigit())
                .foregroundStyle(.tertiary)
        }
        .padding(9)
        .frame(width: size.width, height: size.height, alignment: .topLeading)
    }
}

/// A knock, a ring or a name called. One heard during a conversation opens it there.
struct AmbientLedgerCueCard: View {
    let cue: AmbientTimelineCue
    var onOpen: (() -> Void)? = nil

    var body: some View {
        if let onOpen {
            Button(action: onOpen) { card }
                .buttonStyle(.plain)
                .accessibilityHint("Opens the conversation at this moment")
        } else {
            card
        }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 3) {
            AmbientLedgerTime(text: AmbientFormat.time.string(from: cue.at))
            Spacer(minLength: 0)
            Image(systemName: cue.symbol).font(.system(size: 14)).foregroundStyle(.secondary)
            Text(cue.title)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.primary.opacity(0.85))
                .lineLimit(2)
                .padding(.top, 2)
        }
        .padding(11)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .ledgerCard()
        .help(cue.detail)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(cue.title) at \(AmbientFormat.time.string(from: cue.at))")
    }
}

/// A line that was saved, under the moment it was said in. Opens the moment and plays from it.
struct AmbientLedgerQuoteCard: View {
    let quote: MeetingMoment
    var selected = false
    let onOpen: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: onOpen) {
            VStack(alignment: .leading, spacing: 4) {
                Image(systemName: "quote.opening").font(.system(size: 11, weight: .semibold)).foregroundStyle(Palette.accent)
                Text(quote.displayNote)
                    .font(.system(size: 12))
                    .foregroundStyle(.primary.opacity(0.88))
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
                HStack(spacing: 6) {
                    Text(quote.speakerNames.first ?? "")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    Image(systemName: "play.fill").font(.system(size: 8.5)).foregroundStyle(.tertiary)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .ledgerCard(selected: selected, hovering: hovering)
        .onHover { hovering = $0 }
        .help("Open this moment and play from here")
        .accessibilityLabel("Saved line: \(quote.displayNote)")
    }
}

// MARK: - Inspector: the live controls

/// Whether Ambient is listening, for how long and how loud, and the four things done most.
struct AmbientLedgerLiveCard: View {
    let content: AmbientDeckContent
    let actions: AmbientDeckActions
    /// A line about what it is doing now, such as clips being transcribed.
    let note: String?
    let error: String?
    let feed: DeckLevelFeed

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var ink: Color { Palette.ink(scheme) }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                lamp
                Text(content.statusLabel).onOneLine().font(.system(size: 12, weight: .semibold))
                if let error {
                    Image(systemName: "exclamationmark.circle")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                        .help("Last clip not transcribed: \(error)")
                        .accessibilityLabel("Last clip not transcribed: \(error)")
                }
                Spacer(minLength: 4)
                DeckTicking(previewNow: content.previewNow, live: content.isLive) { now in
                    DeckDotMatrix(
                        text: content.listeningSince == nil ? "00:00" : content.clock(at: now), pitch: 1.75,
                        lit: ink.opacity(content.isLive ? 0.95 : 0.4), unlit: ink.opacity(0.08))
                }
            }
            .frame(height: 16)
            AmbientLedgerWave(feed: feed, live: content.isLive)
                .frame(height: 20)
            HStack(spacing: 6) {
                Text(note ?? " ")
                    .font(.system(size: 10.5).monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                AmbientLedgerIconButton(
                    symbol: content.status == .muted ? "mic.slash.fill" : "mic",
                    label: content.status == .muted ? "Resume listening" : "Mute Ambient",
                    active: content.status == .muted, size: 18, action: actions.toggleMute)
                    .disabled(content.status == .off)
            }
            .frame(height: 16)
            HStack(spacing: 5) {
                AmbientLedgerKey(key: content.snapKey(actions))
                AmbientLedgerKey(key: content.regionKey(actions))
                AmbientLedgerKey(key: content.markKey(actions))
                AmbientLedgerKey(key: content.meetingKey(actions), primary: true)
            }
        }
        .padding(11)
        .ledgerCard()
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Ambient \(content.statusLabel)")
    }

    @ViewBuilder
    private var lamp: some View {
        switch content.status {
        case .capturing: AmbientCaret(animate: !reduceMotion).frame(width: 6)
        case .listening: Circle().fill(Palette.accent).frame(width: 6, height: 6)
        case .meeting: Circle().fill(Palette.accent.opacity(0.6)).frame(width: 6, height: 6)
        case .off, .muted, .paused: Circle().strokeBorder(Color.secondary.opacity(0.7), lineWidth: 1).frame(width: 6, height: 6)
        }
    }
}

private struct AmbientLedgerWave: View {
    @ObservedObject var feed: DeckLevelFeed
    let live: Bool
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        DeckLevelBars(
            levels: live ? feed.history.values : [], color: Palette.ink(scheme).opacity(0.55), accent: Palette.accent,
            accentCount: live ? 3 : 0)
    }
}

/// A matte key: a glyph over its word. The meeting key is the vermilion one, and is filled while a
/// meeting is being recorded.
struct AmbientLedgerKey: View {
    let key: DeckKey
    var primary = false

    @Environment(\.colorScheme) private var scheme
    @State private var hovering = false

    var body: some View {
        let filled = primary && key.lit
        Button(action: key.action) {
            VStack(spacing: 3) {
                Image(systemName: key.symbol).font(.system(size: 12.5, weight: .medium)).frame(height: 15)
                Text(key.label).onOneLine().font(.system(size: 10, weight: .medium))
            }
            .foregroundStyle(filled ? Palette.ink(.light) : primary ? Palette.accent : Color.primary.opacity(0.82))
            .frame(maxWidth: .infinity)
            .frame(height: 42)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(filled ? Palette.accent : Surface.control(scheme, hovering: hovering)))
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(Surface.faintHairline(scheme), lineWidth: 1))
            .opacity(key.enabled ? 1 : 0.4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!key.enabled)
        .onHover { hovering = $0 }
        .help(key.help)
        .accessibilityLabel(key.spoken)
    }
}

// MARK: - Inspector: nothing open

/// What is being said now, what was captured last, and somewhere to drop a file.
struct AmbientLedgerIdlePane: View {
    let content: AmbientDeckContent
    let recent: [DeckVisual]
    /// How many captures the vault withholds: a count, never a name.
    let withheld: Int
    let pictures: AmbientLedgerPictures
    let dropTargeted: Bool
    /// Nil while Trace is off.
    var trace: AmbientTraceModel? = nil
    let onOpen: (DeckVisual) -> Void
    let onChooseFiles: () -> Void

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let trace { AmbientTraceStatusLine(model: trace) }
            if content.vaultLocked || !content.lines.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    AmbientLedgerCaption("Just now")
                    if content.vaultLocked {
                        lockLine("Locked in the Ambient Vault")
                    } else {
                        ForEach(content.lines) { line in
                            VStack(alignment: .leading, spacing: 1) {
                                Text(line.name)
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                Text(line.text)
                                    .font(.system(size: 12))
                                    .foregroundStyle(.primary.opacity(0.85))
                                    .lineLimit(3)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .accessibilityElement(children: .combine)
                        }
                    }
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                AmbientLedgerCaption("Recent captures")
                if !recent.isEmpty {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 3), spacing: 6) {
                        ForEach(recent) { visual in
                            Button { onOpen(visual) } label: {
                                GeometryReader { geo in
                                    AmbientLedgerPicture(
                                        visual: visual, width: geo.size.width, height: geo.size.height, radius: 6,
                                        pictures: pictures)
                                }
                                .frame(height: 52)
                            }
                            .buttonStyle(.plain)
                            .help("\(visual.kindLabel) · \(AmbientFormat.time.string(from: visual.capturedAt))")
                            .accessibilityLabel("\(visual.kindLabel) at \(AmbientFormat.time.string(from: visual.capturedAt))")
                        }
                    }
                }
                if withheld > 0 { lockLine("\(withheld) locked") }
                dropPocket
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 4)
    }

    private func lockLine(_ text: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "lock.fill").font(.system(size: 9.5))
            Text(text).font(.system(size: 11.5)).lineLimit(1)
        }
        .foregroundStyle(.secondary)
    }

    private var dropPocket: some View {
        Button(action: onChooseFiles) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.down.to.line").font(.system(size: 10, weight: .medium))
                Text("Drop files to attach").onOneLine().font(.system(size: 11))
            }
            .foregroundStyle(dropTargeted ? Palette.accent : Color.secondary)
            .frame(maxWidth: .infinity)
            .frame(height: 44)
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(
                        dropTargeted ? Palette.accent.opacity(0.8) : Surface.hairline(scheme),
                        style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Attach files, or drop them anywhere on the timeline")
        .accessibilityLabel("Attach files")
    }
}

// MARK: - Inspector: what is open

/// The picture at the top of the inspector, whole, with a button that opens it large.
struct AmbientLedgerHero: View {
    let visual: DeckVisual
    let pictures: AmbientLedgerPictures
    let onQuickLook: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: onQuickLook) {
            GeometryReader { geo in
                AmbientLedgerPicture(
                    visual: visual, width: geo.size.width, height: geo.size.height, radius: 8, large: true, pictures: pictures)
            }
            .aspectRatio(visual.isDocument ? 1 : 4 / 3, contentMode: .fit)
            .overlay(alignment: .bottomTrailing) {
                Label("Quick Look", systemImage: "eye")
                    .onOneLine()
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .frame(height: 20)
                    .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.black.opacity(hovering ? 0.75 : 0.55)))
                    .padding(8)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Quick Look")
        .accessibilityLabel("Quick Look \(visual.kindLabel)")
    }
}

/// The lines every open thing starts with: what kind it is, its title, when, and who.
struct AmbientLedgerDetailHeading: View {
    let symbol: String
    let kind: String
    let title: String
    let when: String
    var people = ""
    /// `While at Office · Xcode · MediaViewer.swift`.
    var trace: String? = nil
    let onClose: () -> Void

    /// `10:10 – 10:52 AM · Tue, Dec 22`
    static func when(from start: Date, to end: Date) -> String {
        "\(AmbientFormat.pillTime.string(from: start)) – \(AmbientFormat.time.string(from: end)) · \(AmbientFormat.shortDay.string(from: start))"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Image(systemName: symbol).font(.system(size: 10))
                Text(kind).onOneLine().font(.system(size: 10.5, weight: .semibold))
                Spacer(minLength: 4)
                AmbientLedgerIconButton(symbol: "xmark", label: "Close", size: 18, action: onClose)
            }
            .foregroundStyle(.tertiary)
            Text(title)
                .font(.system(size: 15, weight: .semibold))
                .tracking(-0.15)
                .foregroundStyle(.primary)
                .lineLimit(3)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Text(when)
                .onOneLine()
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.secondary)
            if !people.isEmpty {
                Text(people).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
            }
            if let trace { AmbientTraceContextLine(text: trace) }
        }
    }
}

/// A picture or file no moment holds, on its own.
struct AmbientLedgerVisualDetail: View {
    let visual: DeckVisual
    var trace: String? = nil
    let pictures: AmbientLedgerPictures
    let onQuickLook: () -> Void
    let onDelete: (AmbientLocalAttachment) -> Void
    let onClose: () -> Void

    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            AmbientLedgerHero(visual: visual, pictures: pictures, onQuickLook: onQuickLook)
            AmbientLedgerDetailHeading(
                symbol: visual.kindSymbol, kind: "\(visual.kindLabel) · \(visual.sourceLabel)", title: visual.title,
                when: "\(AmbientFormat.time.string(from: visual.capturedAt)) · \(AmbientFormat.shortDay.string(from: visual.capturedAt))",
                trace: trace, onClose: onClose)
            switch visual {
            case .photo(let photo):
                let read = photo.ocrLines.joined(separator: "\n")
                if !read.isEmpty, read != visual.title {
                    VStack(alignment: .leading, spacing: 4) {
                        AmbientLedgerCaption("Text in this picture")
                        Text(read)
                            .font(.system(size: 12))
                            .foregroundStyle(.primary.opacity(0.85))
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                HStack(spacing: 14) {
                    if !AmbientPhotoActions.copyableText(photo).isEmpty {
                        Button(copied ? "Copied" : "Copy Text") {
                            AmbientPhotoActions.copyText(photo)
                            copied = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { copied = false }
                        }
                    }
                    Button("Show in Finder") { AmbientPhotoActions.revealInFinder(photo) }
                }
                .buttonStyle(TimelineActionStyle())
            case .attachment(let attachment):
                Text(attachment.detail).onOneLine().font(.system(size: 11)).foregroundStyle(.secondary)
                HStack(spacing: 14) {
                    Button("Show in Finder") { AmbientAttachmentActions.revealInFinder(attachment, privacy: pictures.privacy) }
                        .buttonStyle(TimelineActionStyle())
                    Spacer(minLength: 0)
                    Button("Delete") { onDelete(attachment) }
                        .buttonStyle(TimelineActionStyle(destructive: true))
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 14)
    }
}

/// A meeting recorded that day, with the way to it.
struct AmbientLedgerMeetingDetail: View {
    let record: MeetingSessionRecord
    var trace: String? = nil
    let onOpen: () -> Void
    let onClose: () -> Void

    var body: some View {
        let span = AmbientTimelineStore.meetingSpan(of: record)
        VStack(alignment: .leading, spacing: 12) {
            AmbientLedgerDetailHeading(
                symbol: "person.2", kind: "Meeting", title: AmbientLedgerMeetingCard.title(record),
                when: AmbientLedgerDetailHeading.when(from: span.lowerBound, to: span.upperBound),
                people: AmbientLedgerMeetingCard.people(record), trace: trace, onClose: onClose)
            if !record.previewText.isEmpty {
                Text(record.previewText)
                    .font(.system(size: 12))
                    .foregroundStyle(.primary.opacity(0.85))
                    .lineLimit(10)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button("Open Meeting", action: onOpen).buttonStyle(MatteButtonStyle())
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 4)
    }
}

/// An open moment: its picture, what it was, what was promised in it, then the player and the
/// transcript (`drawer`).
struct AmbientLedgerMomentDetail<Drawer: View>: View {
    let moment: AmbientTimelineMoment
    let title: String
    let people: String
    var trace: String? = nil
    let visuals: [DeckVisual]
    /// The picture picked in it. Nil shows its first.
    let picked: String?
    let pictures: AmbientLedgerPictures
    let onPick: (DeckVisual) -> Void
    let onQuickLook: (DeckVisual) -> Void
    let onOpenLoop: (AmbientOpenLoop) -> Void
    let onClose: () -> Void
    @ViewBuilder var drawer: () -> Drawer

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let hero = visuals.first(where: { $0.id == picked }) ?? visuals.first {
                AmbientLedgerHero(visual: hero, pictures: pictures) { onQuickLook(hero) }
                if visuals.count > 1 { filmstrip(hero) }
            }
            AmbientLedgerDetailHeading(
                symbol: "waveform", kind: "Moment", title: title, when: AmbientLedgerDetailHeading.when(from: moment.start, to: moment.end),
                people: people, trace: trace, onClose: onClose)
            ForEach(moment.openLoops.prefix(3)) { loop in
                Button { onOpenLoop(loop) } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Circle()
                            .strokeBorder(VibePalette.mood(.surprised, scheme), lineWidth: 1.2)
                            .frame(width: 6, height: 6)
                        Text(loop.text)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.primary.opacity(0.8))
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Open loop from this moment. Click to read the conversation around it")
            }
            drawer()
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 14)
    }

    private func filmstrip(_ hero: DeckVisual) -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: 5) {
                ForEach(visuals) { visual in
                    Button { onPick(visual) } label: {
                        AmbientLedgerPicture(visual: visual, width: 46, height: 34, radius: 5, pictures: pictures)
                            .overlay {
                                if visual.id == hero.id {
                                    RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(Palette.accent, lineWidth: 1.5)
                                }
                            }
                    }
                    .buttonStyle(.plain)
                    .help("\(visual.kindLabel) · \(AmbientFormat.time.string(from: visual.capturedAt))")
                    .accessibilityLabel("\(visual.kindLabel) at \(AmbientFormat.time.string(from: visual.capturedAt))")
                }
            }
        }
        .scrollIndicators(.never)
    }
}

/// A picture or file set into a transcript in the inspector, where it was taken.
struct AmbientLedgerInlineVisual: View {
    let visual: DeckVisual
    let timeLabel: String
    let pictures: AmbientLedgerPictures
    let onOpen: () -> Void

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: 9) {
                AmbientLedgerPicture(visual: visual, width: 56, height: 42, radius: 5, pictures: pictures)
                VStack(alignment: .leading, spacing: 1) {
                    Text(visual.title).font(.system(size: 11.5)).foregroundStyle(.primary.opacity(0.85)).lineLimit(1)
                    Text("\(timeLabel) · \(visual.kindLabel)")
                        .onOneLine()
                        .font(.system(size: 10.5).monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(visual.kindLabel) at \(timeLabel)")
    }
}
