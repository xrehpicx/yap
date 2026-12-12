import SwiftUI

/// Settings → Resources: Today's resource usage card (`12 AM → Now`) with 4 KPI tiles,
/// an interactive dual-track SwiftUI `Canvas` timeline (Memory + CPU + colored activity spike markers),
/// smooth pointer hover scrub, live refresh while open, and history clearing.
struct ResourceTimelineSection: View {
    enum ChartTrack: String, CaseIterable, Identifiable {
        case both = "Both"
        case memory = "Memory"
        case cpu = "CPU"

        var id: String { rawValue }
    }

    @ObservedObject var monitor: ResourceUsageMonitor
    /// Optional fixed "now" used by off-screen preview tests; nil uses live `Date()`.
    var referenceNow: Date? = nil
    /// Disables the 3-second live refresh loop during off-screen snapshot rendering.
    var isPreview: Bool = false

    @Environment(\.colorScheme) private var scheme
    @State private var selectedTrack: ChartTrack = .both
    @State private var hoveredSample: ResourceSample? = nil
    @State private var hoverNormalizedX: CGFloat? = nil
    @State private var confirmClear = false

    private var summary: ResourceUsageSummary { monitor.summary }
    private var samples: [ResourceSample] { monitor.samples }
    private var effectiveNow: Date {
        referenceNow ?? max(Date(), samples.last?.timestamp ?? Date())
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    private static let cpuLineColor = Color(red: 0.30, green: 0.62, blue: 0.96)

    static func activityColor(_ activity: ResourceActivityTag, scheme: ColorScheme) -> Color {
        switch activity {
        case .idle:
            return scheme == .dark ? Color.white.opacity(0.32) : Color.black.opacity(0.30)
        case .dictation:
            return Palette.accent
        case .ambient:
            return Color(red: 0.24, green: 0.72, blue: 0.56)
        case .meeting:
            return Color(red: 0.30, green: 0.58, blue: 0.94)
        case .mlxLLM:
            return Color(red: 0.88, green: 0.64, blue: 0.22)
        case .imageGen:
            return Color(red: 0.66, green: 0.45, blue: 0.94)
        case .readAloud:
            return Color(red: 0.90, green: 0.44, blue: 0.62)
        }
    }

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 12) {
                headerRow
                kpiStrip
                timelineCard
                footerActionRow
            }
            .padding(.vertical, 4)
        } header: {
            Text("Today’s Resource Usage")
        } footer: {
            Text("Measures physical memory footprint and CPU across Yap and active worker processes (yap-mlx, meeting-finalize, ambient-finalize). Saved locally as ~120 KB/day JSONL and pruned automatically after 7 days.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background {
            if !isPreview {
                ResourceTimelineLiveRefresh(monitor: monitor)
            }
        }
        .alert("Clear Resource History?", isPresented: $confirmClear) {
            Button("Cancel", role: .cancel) {}
            Button("Clear History", role: .destructive) {
                hoveredSample = nil
                hoverNormalizedX = nil
                monitor.clearHistory()
            }
        } message: {
            Text("Removes saved daily resource telemetry files from ~/Library/Application Support/yap/telemetry/. Your dictations, meetings, and models are untouched.")
        }
    }

    // MARK: - Header

    private var headerRow: some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(Self.activityColor(summary.currentActivity, scheme: scheme))
                        .frame(width: 6, height: 6)
                    Text("12 AM → Now")
                        .font(.system(size: 12.5, weight: .semibold))
                    if summary.sampleCount > 0 {
                        Text("· \(summary.currentActivity.displayName)")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                }
                Text("Yap & local AI worker footprint")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            Picker("", selection: $selectedTrack) {
                ForEach(ChartTrack.allCases) { track in
                    Text(track.rawValue).tag(track)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .controlSize(.small)
            .frame(width: 174)
        }
    }

    // MARK: - 4 Compact KPI Tiles

    private var kpiStrip: some View {
        HStack(spacing: 8) {
            kpiTile(
                title: "Current RAM",
                value: summary.sampleCount > 0 ? ResourceUsageFormatting.memory(summary.currentMemoryMB) : "—",
                detail: summary.sampleCount > 0
                    ? "\(ResourceUsageFormatting.cpu(summary.currentCPUPercent)) CPU"
                    : "Sampling…",
                accent: Palette.accent
            )

            kpiTile(
                title: "Today’s Peak",
                value: summary.sampleCount > 0 ? ResourceUsageFormatting.memory(summary.peakMemoryMB) : "—",
                detail: peakDetailText,
                accent: summary.peakMemoryActivity.map { Self.activityColor($0, scheme: scheme) } ?? .secondary
            )

            kpiTile(
                title: "Idle Average",
                value: summary.idleAverageMemoryMB.map { ResourceUsageFormatting.memory($0) } ?? "—",
                detail: "At rest baseline",
                accent: .secondary
            )

            kpiTile(
                title: "Active Compute",
                value: summary.sampleCount > 0 ? ResourceUsageFormatting.activeDuration(summary.activeComputeSeconds) : "—",
                detail: summary.sampleCount > 0
                    ? "\(Int(summary.activeComputePercent.rounded()))% of day"
                    : "No bursts yet",
                accent: Self.cpuLineColor
            )
        }
    }

    private var peakDetailText: String {
        guard summary.sampleCount > 0 else { return "Waiting for data" }
        var parts: [String] = []
        if let ts = summary.peakMemoryTimestamp {
            parts.append(Self.timeFormatter.string(from: ts))
        }
        if let act = summary.peakMemoryActivity, act != .idle {
            parts.append(act.shortLabel)
        } else if summary.peakCPUPercent >= 10 {
            parts.append("CPU \(ResourceUsageFormatting.cpu(summary.peakCPUPercent))")
        }
        return parts.isEmpty ? "Peak today" : parts.joined(separator: " · ")
    }

    private func kpiTile(title: String, value: String, detail: String, accent: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Circle()
                    .fill(accent.opacity(0.85))
                    .frame(width: 4.5, height: 4.5)
                Text(title)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)
            }
            Text(value)
                .font(.system(size: 15, weight: .semibold).monospacedDigit())
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
            Text(detail)
                .font(.system(size: 10).monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 8)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Surface.card(scheme))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Surface.hairline(scheme), lineWidth: 0.6)
        )
    }

    // MARK: - Interactive Day Timeline Card

    private var timelineCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            scrubReadoutBar

            if samples.isEmpty {
                emptyTimelinePlaceholder
            } else {
                timelineCanvas
                    .frame(height: 146)
            }

            activityLegendRow
        }
        .padding(11)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Surface.card(scheme))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Surface.hairline(scheme), lineWidth: 0.6)
        )
    }

    /// Fixed-height readout bar so hovering never shifts layout.
    private var scrubReadoutBar: some View {
        HStack(spacing: 8) {
            if let s = hoveredSample {
                HStack(spacing: 6) {
                    Circle()
                        .fill(Self.activityColor(s.activity, scheme: scheme))
                        .frame(width: 6, height: 6)
                    Text(
                        "\(Self.timeFormatter.string(from: s.timestamp))  ·  \(ResourceUsageFormatting.memory(s.memoryMB))  ·  \(ResourceUsageFormatting.cpu(s.cpuPercent)) CPU  ·  \(s.activity.displayName)"
                    )
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                }
            } else {
                HStack(spacing: 10) {
                    if selectedTrack != .cpu {
                        legendSwatch(color: Palette.accent, label: "Memory")
                    }
                    if selectedTrack != .memory {
                        legendSwatch(color: Self.cpuLineColor, label: "CPU %")
                    }
                }
                Spacer(minLength: 8)
                Text(samples.isEmpty ? "Starts recording automatically" : "Hover timeline to inspect")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 0)
        }
        .frame(height: 16)
    }

    private func legendSwatch(color: Color, label: String) -> some View {
        HStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 1)
                .fill(color)
                .frame(width: 10, height: 2.5)
            Text(label)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.secondary)
        }
    }

    private var emptyTimelinePlaceholder: some View {
        VStack(spacing: 5) {
            Image(systemName: "chart.xyaxis.line")
                .font(.system(size: 18, weight: .light))
                .foregroundStyle(.tertiary)
            Text("Collecting today’s resource timeline…")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.secondary)
            Text("Samples every 30s and on AI bursts since midnight.")
                .font(.system(size: 10.5))
                .foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 146)
    }

    private var timelineCanvas: some View {
        let cal = Calendar.current
        let now = effectiveNow
        let startOfDay = cal.startOfDay(for: now)
        let totalSpan = max(3600.0, now.timeIntervalSince(startOfDay))
        let memMax = niceMemoryCeiling(samples.map(\.memoryMB).max() ?? 512)
        let cpuMax = niceCPUCeiling(samples.map(\.cpuPercent).max() ?? 100)
        let showMem = selectedTrack != .cpu
        let showCPU = selectedTrack != .memory

        return GeometryReader { geo in
            let leftInset: CGFloat = showMem ? 44 : 10
            let rightInset: CGFloat = showCPU ? 34 : 10
            let topInset: CGFloat = 10
            let bottomInset: CGFloat = 20
            let plotRect = CGRect(
                x: leftInset,
                y: topInset,
                width: max(20, geo.size.width - leftInset - rightInset),
                height: max(20, geo.size.height - topInset - bottomInset)
            )

            Canvas { ctx, size in
                let gridColor = scheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.08)
                let labelColor = scheme == .dark ? Color.white.opacity(0.45) : Color.black.opacity(0.45)

                func xFor(_ date: Date) -> CGFloat {
                    let frac = max(0, min(1, date.timeIntervalSince(startOfDay) / totalSpan))
                    return plotRect.minX + CGFloat(frac) * plotRect.width
                }

                func yForMem(_ mb: Double) -> CGFloat {
                    let frac = max(0, min(1, mb / memMax))
                    return plotRect.maxY - CGFloat(frac) * plotRect.height
                }

                func yForCPU(_ pct: Double) -> CGFloat {
                    let frac = max(0, min(1, pct / cpuMax))
                    return plotRect.maxY - CGFloat(frac) * plotRect.height
                }

                // 1. Horizontal gridlines & Y-axis labels
                for step in [0.0, 0.5, 1.0] {
                    let y = plotRect.maxY - CGFloat(step) * plotRect.height
                    var grid = Path()
                    grid.move(to: CGPoint(x: plotRect.minX, y: y))
                    grid.addLine(to: CGPoint(x: plotRect.maxX, y: y))
                    ctx.stroke(
                        grid,
                        with: .color(gridColor),
                        style: StrokeStyle(lineWidth: 0.6, dash: step == 0 ? [] : [2, 3])
                    )

                    if showMem {
                        let label = step == 0 ? "0" : ResourceUsageFormatting.memory(memMax * step)
                        let resolved = ctx.resolve(
                            Text(label)
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundStyle(labelColor)
                        )
                        ctx.draw(resolved, at: CGPoint(x: plotRect.minX - 5, y: y), anchor: .trailing)
                    }

                    if showCPU {
                        let label = "\(Int((cpuMax * step).rounded()))%"
                        let resolved = ctx.resolve(
                            Text(label)
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundStyle(Self.cpuLineColor.opacity(scheme == .dark ? 0.72 : 0.82))
                        )
                        ctx.draw(resolved, at: CGPoint(x: plotRect.maxX + 5, y: y), anchor: .leading)
                    }
                }

                // 2. Subtle vertical activity spike markers (colored by burst tag)
                let spikeGap: CGFloat = 5
                var lastMarkerX: CGFloat = -999
                for sample in samples where sample.activity != .idle {
                    let x = xFor(sample.timestamp)
                    guard x - lastMarkerX >= spikeGap else { continue }
                    lastMarkerX = x
                    let color = Self.activityColor(sample.activity, scheme: scheme)
                    var tick = Path()
                    tick.move(to: CGPoint(x: x, y: plotRect.minY))
                    tick.addLine(to: CGPoint(x: x, y: plotRect.maxY))
                    ctx.stroke(tick, with: .color(color.opacity(scheme == .dark ? 0.22 : 0.20)), lineWidth: 1)

                    let cap = CGRect(x: x - 2, y: plotRect.minY - 1, width: 4, height: 4)
                    ctx.fill(Path(ellipseIn: cap), with: .color(color.opacity(0.9)))
                }

                // Split into contiguous segments (break line across > 10-minute sleep/offline gaps).
                let segments = contiguousSegments(from: samples, maxGap: 600)

                // 3. Memory area + line
                if showMem {
                    let areaGradient = Gradient(colors: [
                        Palette.accent.opacity(scheme == .dark ? 0.28 : 0.22),
                        Palette.accent.opacity(0.01),
                    ])
                    for seg in segments {
                        if seg.count == 1 {
                            let pt = CGPoint(x: xFor(seg[0].timestamp), y: yForMem(seg[0].memoryMB))
                            ctx.fill(
                                Path(ellipseIn: CGRect(x: pt.x - 2.5, y: pt.y - 2.5, width: 5, height: 5)),
                                with: .color(Palette.accent)
                            )
                            continue
                        }
                        var line = Path()
                        var area = Path()
                        for (idx, s) in seg.enumerated() {
                            let pt = CGPoint(x: xFor(s.timestamp), y: yForMem(s.memoryMB))
                            if idx == 0 {
                                line.move(to: pt)
                                area.move(to: CGPoint(x: pt.x, y: plotRect.maxY))
                                area.addLine(to: pt)
                            } else {
                                line.addLine(to: pt)
                                area.addLine(to: pt)
                            }
                        }
                        if let last = seg.last {
                            area.addLine(to: CGPoint(x: xFor(last.timestamp), y: plotRect.maxY))
                            area.closeSubpath()
                        }
                        ctx.fill(
                            area,
                            with: .linearGradient(
                                areaGradient,
                                startPoint: CGPoint(x: 0, y: plotRect.minY),
                                endPoint: CGPoint(x: 0, y: plotRect.maxY)
                            )
                        )
                        ctx.stroke(
                            line,
                            with: .color(Palette.accent),
                            style: StrokeStyle(lineWidth: 1.75, lineCap: .round, lineJoin: .round)
                        )
                    }
                }

                // 4. CPU line (with soft area fill when CPU-only)
                if showCPU {
                    let cpuAreaGradient = Gradient(colors: [
                        Self.cpuLineColor.opacity(scheme == .dark ? 0.24 : 0.18),
                        Self.cpuLineColor.opacity(0.01),
                    ])
                    for seg in segments {
                        if seg.count == 1 {
                            let pt = CGPoint(x: xFor(seg[0].timestamp), y: yForCPU(seg[0].cpuPercent))
                            ctx.fill(
                                Path(ellipseIn: CGRect(x: pt.x - 2, y: pt.y - 2, width: 4, height: 4)),
                                with: .color(Self.cpuLineColor)
                            )
                            continue
                        }
                        var line = Path()
                        var area = Path()
                        for (idx, s) in seg.enumerated() {
                            let pt = CGPoint(x: xFor(s.timestamp), y: yForCPU(s.cpuPercent))
                            if idx == 0 {
                                line.move(to: pt)
                                area.move(to: CGPoint(x: pt.x, y: plotRect.maxY))
                                area.addLine(to: pt)
                            } else {
                                line.addLine(to: pt)
                                area.addLine(to: pt)
                            }
                        }
                        if !showMem, let last = seg.last {
                            area.addLine(to: CGPoint(x: xFor(last.timestamp), y: plotRect.maxY))
                            area.closeSubpath()
                            ctx.fill(
                                area,
                                with: .linearGradient(
                                    cpuAreaGradient,
                                    startPoint: CGPoint(x: 0, y: plotRect.minY),
                                    endPoint: CGPoint(x: 0, y: plotRect.maxY)
                                )
                            )
                        }
                        ctx.stroke(
                            line,
                            with: .color(Self.cpuLineColor.opacity(showMem ? 0.85 : 1.0)),
                            style: StrokeStyle(lineWidth: showMem ? 1.25 : 1.75, lineCap: .round, lineJoin: .round)
                        )
                    }
                }

                // 5. Time axis ticks (12a → 6a → 12p → 6p → Now)
                let tickHours: [(Int, String)] = [(0, "12a"), (6, "6a"), (12, "12p"), (18, "6p")]
                let labelY = plotRect.maxY + 11
                for (hour, title) in tickHours {
                    let offset = TimeInterval(hour * 3600)
                    guard offset < totalSpan else { continue }
                    let x = plotRect.minX + CGFloat(offset / totalSpan) * plotRect.width
                    // Skip ticks that would collide visually with the trailing "Now" label.
                    guard plotRect.maxX - x >= 34 else { continue }
                    let anchor: UnitPoint = hour == 0 ? .leading : .center
                    let resolved = ctx.resolve(
                        Text(title)
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundStyle(labelColor)
                    )
                    ctx.draw(resolved, at: CGPoint(x: x, y: labelY), anchor: anchor)
                }
                let nowResolved = ctx.resolve(
                    Text("Now")
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Palette.accent)
                )
                ctx.draw(nowResolved, at: CGPoint(x: plotRect.maxX, y: labelY), anchor: .trailing)

                // 6. Interactive hover scrub crosshair & glowing points
                if let hovered = hoveredSample {
                    let hx = xFor(hovered.timestamp)
                    var guide = Path()
                    guide.move(to: CGPoint(x: hx, y: plotRect.minY))
                    guide.addLine(to: CGPoint(x: hx, y: plotRect.maxY))
                    ctx.stroke(
                        guide,
                        with: .color(scheme == .dark ? Color.white.opacity(0.32) : Color.black.opacity(0.28)),
                        style: StrokeStyle(lineWidth: 1, dash: [2, 2])
                    )

                    if showMem {
                        let py = yForMem(hovered.memoryMB)
                        ctx.fill(
                            Path(ellipseIn: CGRect(x: hx - 4.5, y: py - 4.5, width: 9, height: 9)),
                            with: .color(Palette.accent.opacity(0.28))
                        )
                        ctx.fill(
                            Path(ellipseIn: CGRect(x: hx - 2.75, y: py - 2.75, width: 5.5, height: 5.5)),
                            with: .color(Palette.accent)
                        )
                    }
                    if showCPU {
                        let cy = yForCPU(hovered.cpuPercent)
                        ctx.fill(
                            Path(ellipseIn: CGRect(x: hx - 4, y: cy - 4, width: 8, height: 8)),
                            with: .color(Self.cpuLineColor.opacity(0.28))
                        )
                        ctx.fill(
                            Path(ellipseIn: CGRect(x: hx - 2.25, y: cy - 2.25, width: 4.5, height: 4.5)),
                            with: .color(Self.cpuLineColor)
                        )
                    }
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let location):
                    let clampedX = max(plotRect.minX, min(plotRect.maxX, location.x))
                    let frac = (clampedX - plotRect.minX) / plotRect.width
                    hoverNormalizedX = frac
                    let targetDate = startOfDay.addingTimeInterval(Double(frac) * totalSpan)
                    hoveredSample = nearestSample(to: targetDate, in: samples)
                case .ended:
                    hoverNormalizedX = nil
                    hoveredSample = nil
                }
            }
        }
    }

    // MARK: - Activity Legend & Footer Actions

    private var activityLegendRow: some View {
        let present = presentBurstActivities
        return Group {
            if !present.isEmpty {
                HStack(spacing: 10) {
                    Text("Spikes")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.tertiary)
                    ForEach(present, id: \.self) { tag in
                        HStack(spacing: 4) {
                            Circle()
                                .fill(Self.activityColor(tag, scheme: scheme))
                                .frame(width: 5, height: 5)
                            Text(tag.displayName)
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                }
            }
        }
    }

    private var presentBurstActivities: [ResourceActivityTag] {
        let seen = Set(samples.map(\.activity).filter { $0 != .idle })
        return ResourceActivityTag.allCases
            .filter { $0 != .idle && seen.contains($0) }
            .sorted { $0.priority > $1.priority }
    }

    private var footerActionRow: some View {
        HStack(spacing: 8) {
            if let updated = monitor.lastUpdated {
                Text("Updated \(Self.timeFormatter.string(from: updated)) · \(summary.sampleCount) sample\(summary.sampleCount == 1 ? "" : "s") today")
                    .font(.system(size: 10.5).monospacedDigit())
                    .foregroundStyle(.tertiary)
            } else {
                Text("Sampling every 30s")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 8)
            Button("Clear history") {
                confirmClear = true
            }
            .buttonStyle(.plain)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(samples.isEmpty ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.secondary))
            .disabled(samples.isEmpty)
        }
    }

    // MARK: - Chart Math Helpers

    private func contiguousSegments(from ordered: [ResourceSample], maxGap: TimeInterval) -> [[ResourceSample]] {
        guard !ordered.isEmpty else { return [] }
        var segments: [[ResourceSample]] = []
        var current: [ResourceSample] = [ordered[0]]
        for i in 1..<ordered.count {
            let dt = ordered[i].timestamp.timeIntervalSince(ordered[i - 1].timestamp)
            if dt > maxGap {
                segments.append(current)
                current = [ordered[i]]
            } else {
                current.append(ordered[i])
            }
        }
        segments.append(current)
        return segments
    }

    private func nearestSample(to target: Date, in ordered: [ResourceSample]) -> ResourceSample? {
        guard !ordered.isEmpty else { return nil }
        var lo = 0
        var hi = ordered.count - 1
        while lo < hi {
            let mid = (lo + hi) / 2
            if ordered[mid].timestamp < target {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        let candidate = ordered[lo]
        if lo > 0 {
            let prev = ordered[lo - 1]
            let dPrev = abs(prev.timestamp.timeIntervalSince(target))
            let dCur = abs(candidate.timestamp.timeIntervalSince(target))
            return dPrev <= dCur ? prev : candidate
        }
        return candidate
    }

    private func niceMemoryCeiling(_ maxMB: Double) -> Double {
        let padded = max(256, maxMB * 1.15)
        let steps: [Double] = [256, 512, 1024, 2048, 4096, 6144, 8192, 12288, 16384, 24576, 32768]
        if let hit = steps.first(where: { $0 >= padded }) {
            return hit
        }
        return ceil(padded / 4096.0) * 4096.0
    }

    private func niceCPUCeiling(_ maxCPU: Double) -> Double {
        let padded = max(50, maxCPU * 1.15)
        let steps: [Double] = [50, 100, 200, 400, 600, 800, 1000, 1200]
        if let hit = steps.first(where: { $0 >= padded }) {
            return hit
        }
        return ceil(padded / 200.0) * 200.0
    }
}

private struct ResourceTimelineLiveRefresh: View {
    let monitor: ResourceUsageMonitor

    var body: some View {
        TabVisibilityReader { isActiveTab, windowOnScreen in
            let liveRefreshActive = isActiveTab && windowOnScreen
            Color.clear
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .task(id: liveRefreshActive) {
                    guard liveRefreshActive else { return }
                    monitor.beginUIObserving()
                    defer { monitor.endUIObserving() }
                    monitor.sampleNow(persist: false)
                    while !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: 3_000_000_000)
                        guard !Task.isCancelled else { break }
                        monitor.sampleNow(persist: false)
                    }
                }
        }
    }
}
