import SwiftUI
import YapCore

/// A gap in a timeline that says what it is: "On a call · 12 min" set into a hairline.
///
/// Quiet on purpose. It is there for whoever wonders why nothing was recorded, and is
/// passed over by everybody else. Give it gaps from `YapTimelineGapSpan.coalesced`, which
/// leaves out the ones too short to mention; `YapAppModel.timelineGaps` already has.
struct YapTimelineGapHairlineView: View {
    let gap: YapTimelineGapSpan

    var body: some View {
        HStack(spacing: 10) {
            hairline
            Text(gap.label)
                .font(.yap(11, relativeTo: .caption2, limit: 1.4).monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .layoutPriority(1)
            hairline
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(gap.accessibilityLabel)
        .accessibilityIdentifier("timeline_gap_hairline")
    }

    private var hairline: some View {
        Rectangle()
            .fill(YapEditorialPalette.hairline)
            .frame(minWidth: 12)
            .frame(height: 0.5)
    }
}

#Preview {
    let now = Date()
    VStack(spacing: 12) {
        ForEach([
            YapTimelineGapSpan(startDate: now, endDate: now + 720, reason: .interruption),
            YapTimelineGapSpan(startDate: now, endDate: now + 2700, reason: .lidClosed),
            YapTimelineGapSpan(startDate: now, endDate: now + 480, reason: .user)
        ]) { YapTimelineGapHairlineView(gap: $0) }
    }
    .padding(YapEditorialPalette.margin)
    .background(YapEditorialPalette.canvas)
}
