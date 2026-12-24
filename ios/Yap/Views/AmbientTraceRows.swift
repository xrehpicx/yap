import SwiftUI
import YapCore

/// A line of the timeline from Ambient Trace: a place over what was done there, or a span of work.
struct AmbientTraceRowView: View {
    let row: YapAmbientTraceRow
    @ObservedObject private var trace = YapTraceService.shared

    var body: some View {
        switch row {
        case .place(let stay, _): placeHeader(stay)
        case .work(let event): workRow(event)
        // These are in an interlude (`YapAmbientInterlude`).
        case .arrived, .left: EmptyView()
        }
    }

    private func placeHeader(_ stay: YapTraceStay) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(stay.label)
                .font(.yap(15, .semibold, relativeTo: .subheadline, limit: 2.4))
                .foregroundStyle(YapEditorialPalette.ink)
            Text(Self.hours(stay))
                .font(YapJournalType.meta)
                .foregroundStyle(YapEditorialPalette.ink2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 14)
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
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(Self.title(event))
                .font(.yap(15, .medium, relativeTo: .subheadline, limit: 2.4))
                .foregroundStyle(YapEditorialPalette.ink)
                .lineLimit(1)
                .layoutPriority(1)
            Text(Self.detail(event))
                .font(YapJournalType.excerpt)
                .foregroundStyle(YapEditorialPalette.ink2)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 4)
            if event.kind == .work, let end = event.end {
                Text(YapTraceCoalescer.duration(end - event.start))
                    .font(YapJournalType.meta)
                    .foregroundStyle(YapEditorialPalette.ink2)
                    .fixedSize()
                    .layoutPriority(2)
            }
        }
        .frame(minHeight: 40)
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
}
