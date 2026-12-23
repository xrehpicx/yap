import SwiftUI
import YapCore

/// A line of the timeline from Ambient Trace: an arrival, a place over what was done there, or a
/// span of work.
struct AmbientTraceRowView: View {
    let row: YapAmbientTraceRow
    @ObservedObject private var trace = YapTraceService.shared

    var body: some View {
        switch row {
        case .arrived(let stay):
            AmbientRailBreak(time: row.start) { AmbientQuietRule(label: "Arrived at \(stay.label)") }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("ambient_trace_arrived")
        case .left(let stay, _):
            AmbientRailBreak(time: row.start) { AmbientQuietRule(label: "Left \(stay.label)") }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("ambient_trace_left")
        case .place(let stay, _): placeHeader(stay)
        case .work(let event): workRow(event)
        }
    }

    private func placeHeader(_ stay: YapTraceStay) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            // In the gutter, where the times are: the rail goes on between it and the name.
            Image(systemName: "mappin.and.ellipse")
                .font(.yap(12, .medium, relativeTo: .caption1, limit: 1.3))
                .foregroundStyle(.secondary)
                .frame(width: AmbientRailMetrics.gutter, alignment: .trailing)
                .padding(.trailing, AmbientRailMetrics.contentX - AmbientRailMetrics.gutter - 8)
                .accessibilityHidden(true)
            Text(stay.label)
                .font(.yap(14, .semibold, relativeTo: .subheadline))
                .foregroundStyle(YapEditorialPalette.ink)
                .lineLimit(1)
            Text(Self.hours(stay))
                .font(.yap(12, relativeTo: .caption1).monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.top, 16)
        .padding(.bottom, 4)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
        .accessibilityIdentifier("ambient_trace_place")
    }

    /// `9:14 AM – 6:40 PM`, or `since 9:14 AM`.
    static func hours(_ stay: YapTraceStay) -> String {
        let start = Date(timeIntervalSince1970: stay.start).formatted(date: .omitted, time: .shortened)
        guard let end = stay.end else { return "since \(start)" }
        return "\(start) – \(Date(timeIntervalSince1970: end).formatted(date: .omitted, time: .shortened))"
    }

    private func workRow(_ event: YapTraceEvent) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            Text(YapEditorialFormat.railTime(row.start))
                .font(.yap(11, mono: true, relativeTo: .caption2, limit: 1.2))
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(width: AmbientRailMetrics.gutter, alignment: .trailing)
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(Self.title(event))
                    .font(.yap(14, .medium, relativeTo: .subheadline))
                    .foregroundStyle(YapEditorialPalette.ink)
                    .lineLimit(1)
                    .layoutPriority(1)
                Text(Self.detail(event))
                    .font(.yap(14, relativeTo: .subheadline))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                if event.kind == .work, let end = event.end {
                    Text(YapTraceCoalescer.duration(end - event.start))
                        .font(.yap(12, relativeTo: .caption1).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .fixedSize()
                }
                Image(systemName: Self.symbol(event))
                    .font(.yap(11, relativeTo: .caption2, limit: 1.2))
                    .foregroundStyle(.tertiary)
                    .frame(width: 18)
                    .accessibilityHidden(true)
            }
            .padding(.leading, AmbientRailMetrics.contentX - AmbientRailMetrics.gutter)
        }
        .frame(minHeight: 34)
        .contentShape(Rectangle())
        .contextMenu {
            Button(role: .destructive) { trace.forget(event) } label: { Label("Forget This", systemImage: "eraser") }
            Button(role: .destructive) { trace.forgetHour(of: event) } label: {
                Label("Forget This Hour", systemImage: "clock.arrow.circlepath")
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel([Self.title(event), Self.detail(event), event.deviceName].filter { !$0.isEmpty }.joined(separator: ", "))
        .accessibilityIdentifier("ambient_trace_work")
    }

    static func title(_ event: YapTraceEvent) -> String {
        if let work = event.work { return work.app }
        switch event.device?.type {
        case .snap: return "Snap"
        case .scan: return "Scan"
        case .dictation: return "Dictation"
        case .episode: return "Ambient Moment"
        case .meeting: return "Meeting"
        case nil: return ""
        }
    }

    static func detail(_ event: YapTraceEvent) -> String {
        if let work = event.work { return work.title ?? work.host ?? work.topic ?? "" }
        guard let words = event.device?.words, words > 0 else { return "" }
        return YapEditorialFormat.count(words, "word")
    }

    static func symbol(_ event: YapTraceEvent) -> String {
        switch event.deviceClass {
        case .mac: return "desktopcomputer"
        case .macPortable: return "laptopcomputer"
        case .iphone: return "iphone"
        case .ipad: return "ipad"
        }
    }
}
