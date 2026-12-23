import AppKit
import SwiftUI

// MARK: - The Activity list

/// A day as places and what was worked on there. A list and not a contact sheet: a span is one line.
struct AmbientTraceList: View {
    let sections: [AmbientTraceSection]
    let lockedCount: Int
    let isUnlocking: Bool
    let message: String?
    let openID: String?
    let onOpen: (AmbientTraceEvent) -> Void
    let onUnlock: () -> Void

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            if lockedCount > 0 { locked }
            ForEach(sections) { section in
                VStack(alignment: .leading, spacing: 1) {
                    if let stay = section.stay { header(stay) } else { hairline.padding(.vertical, 6) }
                    ForEach(section.rows) { event in
                        AmbientTraceRow(event: event, selected: openID == event.id) { onOpen(event) }
                            .id("t-\(event.id)")
                    }
                }
                .padding(.bottom, 12)
            }
        }
    }

    private var hairline: some View { Rectangle().fill(Surface.faintHairline(scheme)).frame(height: 1) }

    private func header(_ stay: AmbientTraceStay) -> some View {
        HStack(spacing: 7) {
            Image(systemName: "mappin.and.ellipse").font(.system(size: 10)).foregroundStyle(.tertiary)
            Text(stay.label).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(.primary.opacity(0.85)).lineLimit(1)
            Text(Self.hours(stay))
                .onOneLine()
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.secondary)
            hairline
        }
        .frame(height: 24)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    /// `9:14 AM – 6:40 PM`, or `since 9:14 AM`.
    static func hours(_ stay: AmbientTraceStay) -> String {
        let start = AmbientFormat.time.string(from: Date(timeIntervalSince1970: stay.start))
        guard let end = stay.end else { return "since \(start)" }
        return "\(start) – \(AmbientFormat.time.string(from: Date(timeIntervalSince1970: end)))"
    }

    private var locked: some View {
        HStack(spacing: 8) {
            Image(systemName: "lock.fill").font(.system(size: 11)).foregroundStyle(.secondary)
            Text("Locked · \(lockedCount) span\(lockedCount == 1 ? "" : "s")")
                .onOneLine()
                .font(.system(size: 12, weight: .medium).monospacedDigit())
            if let message {
                Text(message).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1).help(message)
            }
            Spacer(minLength: 8)
            if isUnlocking {
                ProgressView().controlSize(.small)
            } else {
                Button("Unlock", action: onUnlock).buttonStyle(MatteButtonStyle()).help("Show this day with Touch ID")
            }
        }
        .frame(minHeight: 34)
        .padding(.bottom, 10)
    }
}

/// `Xcode · MediaViewer.swift · 14m · Mac Studio`, 28 points tall.
struct AmbientTraceRow: View {
    let event: AmbientTraceEvent
    let selected: Bool
    let onOpen: () -> Void

    @Environment(\.colorScheme) private var scheme
    @State private var hovering = false

    var body: some View {
        let detail = AmbientTraceLedger.detail(event)
        Button(action: onOpen) {
            HStack(spacing: 8) {
                Text(AmbientFormat.time.string(from: Date(timeIntervalSince1970: event.start)))
                    .onOneLine()
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .frame(width: 58, alignment: .trailing)
                AmbientTraceIcon(event: event)
                Text(AmbientTraceLedger.title(event)).font(.system(size: 12, weight: .medium)).lineLimit(1).layoutPriority(1)
                Text(detail).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 6)
                if event.kind == .work, let end = event.end {
                    Text(AmbientTraceCoalescer.duration(end - event.start))
                        .onOneLine()
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Image(systemName: AmbientTraceLedger.symbol(event.deviceClass))
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .frame(width: 15)
                    .help(event.deviceName)
            }
            .padding(.horizontal, 6)
            .frame(height: 28)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(selected ? AmbientLedgerPaint.selected(scheme) : hovering ? Surface.wash(scheme) : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityLabel([AmbientTraceLedger.title(event), detail, event.deviceName].filter { !$0.isEmpty }.joined(separator: ", "))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct AmbientTraceIcon: View {
    let event: AmbientTraceEvent
    private static let cache = NSCache<NSString, NSImage>()

    private var appIcon: NSImage? {
        guard let id = event.work?.appId else { return nil }
        if let known = Self.cache.object(forKey: id as NSString) { return known }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return nil }
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        Self.cache.setObject(icon, forKey: id as NSString)
        return icon
    }

    var body: some View {
        Group {
            if let appIcon {
                Image(nsImage: appIcon).resizable().interpolation(.high)
            } else {
                Image(systemName: AmbientTraceLedger.symbol(event)).font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
        .frame(width: 16, height: 16)
        .accessibilityHidden(true)
    }
}

// MARK: - In All: an hour on one card

struct AmbientTraceHourCard: View {
    let hour: AmbientTraceHour
    let onOpen: () -> Void

    @Environment(\.colorScheme) private var scheme
    @State private var hovering = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: AmbientLedgerPaint.radius, style: .continuous)
        Button(action: onOpen) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text(AmbientFormat.time.string(from: hour.start))
                        .onOneLine()
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Image(systemName: AmbientLedgerKind.activity.symbol).font(.system(size: 10)).foregroundStyle(.tertiary)
                }
                Spacer(minLength: 0)
                ForEach(Array(hour.parts.enumerated()), id: \.offset) { _, part in
                    Text(part).font(.system(size: 11.5, weight: .medium)).foregroundStyle(.primary.opacity(0.85)).lineLimit(1)
                }
            }
            .padding(11)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(shape.fill(AmbientLedgerPaint.card(scheme, hovering: hovering)))
            .overlay(shape.strokeBorder(Surface.hairline(scheme), lineWidth: 1))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Show this day’s activity")
        .accessibilityLabel("Activity at \(AmbientFormat.time.string(from: hour.start)): \(hour.parts.joined(separator: ", "))")
    }
}

/// The line under a heading: where this was, and beside what.
struct AmbientTraceContextLine: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityLabel(text)
    }
}

// MARK: - Inspector: one span

struct AmbientTraceDetail: View {
    let event: AmbientTraceEvent
    let place: String?
    /// The moments said while it went on.
    let moments: [(id: String, title: String, time: String)]
    let onOpenMoment: (String) -> Void
    let model: AmbientTraceModel
    let onClose: () -> Void

    private var start: Date { Date(timeIntervalSince1970: event.start) }
    private var end: Date { Date(timeIntervalSince1970: event.end ?? event.start) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            AmbientLedgerDetailHeading(
                symbol: AmbientTraceLedger.symbol(event), kind: event.kind == .work ? "Activity" : "iPhone",
                title: AmbientTraceLedger.title(event),
                when: end > start
                    ? AmbientLedgerDetailHeading.when(from: start, to: end)
                    : "\(AmbientFormat.time.string(from: start)) · \(AmbientFormat.shortDay.string(from: start))",
                onClose: onClose)
            VStack(alignment: .leading, spacing: 5) {
                if let work = event.work {
                    fact("Document", work.title)
                    fact("Website", work.host)
                    fact("Topic", work.topic)
                    fact("Time", event.end.map { AmbientTraceCoalescer.duration($0 - event.start) })
                } else {
                    fact("What", AmbientTraceLedger.detail(event))
                }
                fact("Device", event.deviceName)
                fact("Place", place)
            }
            if !moments.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Said meanwhile").onOneLine().font(.system(size: 10.5, weight: .semibold)).foregroundStyle(.tertiary)
                    ForEach(moments, id: \.id) { moment in
                        Button { onOpenMoment(moment.id) } label: {
                            HStack(spacing: 6) {
                                Text(moment.time).onOneLine().font(.system(size: 11).monospacedDigit()).foregroundStyle(.tertiary)
                                Text(moment.title).font(.system(size: 11.5)).foregroundStyle(.primary.opacity(0.85)).lineLimit(1)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 14) {
                    Button("Forget This") {
                        model.forget(event)
                        onClose()
                    }
                    Button("Forget This Hour") {
                        model.forgetHour(of: event)
                        onClose()
                    }
                }
                .buttonStyle(TimelineActionStyle(destructive: true))
                if let work = event.work {
                    Button("Exclude \(work.app)") { model.excludeApp(work.appId) }
                        .help("Trace never notes this app again. What is recorded in Ambient does not change.")
                    if let host = work.host { Button("Exclude \(host)") { model.excludeHost(host) } }
                }
            }
            .buttonStyle(TimelineActionStyle())
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func fact(_ name: String, _ value: String?) -> some View {
        if let value, !value.isEmpty {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(name).onOneLine().font(.system(size: 11)).foregroundStyle(.tertiary).frame(width: 62, alignment: .leading)
                Text(value)
                    .font(.system(size: 12))
                    .foregroundStyle(.primary.opacity(0.88))
                    .lineLimit(3)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
        }
    }
}

// MARK: - Live controls

/// `Activity on · Xcode`, with a way to pause it or leave this app out, in one click.
struct AmbientTraceStatusLine: View {
    @ObservedObject var model: AmbientTraceModel

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: model.isPaused ? "pause.circle" : AmbientLedgerKind.activity.symbol)
                .font(.system(size: 10.5))
                .foregroundStyle(.tertiary)
            Text(model.statusLine).font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(1)
            Spacer(minLength: 4)
            Menu {
                if model.isPaused {
                    Button("Resume Activity") { model.resume() }
                } else {
                    Button("Pause for 15 Minutes") { model.pause(for: 15 * 60) }
                    Button("Pause for 1 Hour") { model.pause(for: 60 * 60) }
                    Button("Pause Until Tomorrow") { model.pauseUntilTomorrow() }
                }
                Divider()
                Button("Forget Last 15 Minutes") { model.forgetLast(15 * 60) }
                Button("Forget Last Hour") { model.forgetLast(60 * 60) }
            } label: {
                Image(systemName: "ellipsis").font(.system(size: 11, weight: .medium))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .tint(.secondary)
            .fixedSize()
            .accessibilityLabel("Activity controls")
        }
        .frame(height: 18)
    }
}
