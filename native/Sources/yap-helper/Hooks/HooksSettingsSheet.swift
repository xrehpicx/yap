import AppKit
import SwiftUI

/// Shared formatting for the hooks UI.
enum HookUIFormat {
    static func relative(_ date: Date?, now: Date = Date()) -> String? {
        guard let date else { return nil }
        if now.timeIntervalSince(date) < 45 { return "just now" }
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .abbreviated
        return f.localizedString(for: date, relativeTo: now)
    }

    static func duration(_ ms: Int) -> String {
        ms < 1000 ? "\(ms) ms" : String(format: "%.1f s", Double(ms) / 1000)
    }

    /// Healthy and idle states stay ink; attention (pending, failures) is caret orange.
    static func color(for status: HookRunStatus, scheme: ColorScheme) -> Color {
        switch status {
        case .succeeded: return Palette.ink(scheme).opacity(0.45)
        case .failed, .timedOut, .launchError, .skippedUnapproved: return Palette.accent
        case .skippedDepth, .skippedQueueFull: return Palette.ink(scheme).opacity(0.25)
        }
    }

    /// One line for the Settings → Agents summary row.
    static func summary(_ snapshot: HookEngineSnapshot, now: Date = Date()) -> String {
        if snapshot.failedClosed { return "hooks.json needs attention" }
        let pending = snapshot.pendingHooks.count
        if pending > 0 {
            let base = pending == 1 ? "1 hook waiting for approval" : "\(pending) hooks waiting for approval"
            return snapshot.approvedHooks.isEmpty ? base : "\(snapshot.activeHookCount) active · \(base)"
        }
        if !snapshot.document.enabled { return "Off · \(snapshot.document.hooks.count) configured" }
        var parts = ["\(snapshot.activeHookCount) active"]
        if let last = snapshot.recentRuns.first(where: { !$0.isTestRun && !$0.status.isSkip }),
           let rel = relative(last.startedDate, now: now)
        {
            parts.append(last.status.isFailure ? "last run failed \(rel)" : "last run \(rel)")
        }
        return parts.joined(separator: " · ")
    }

    static func needsAttention(_ snapshot: HookEngineSnapshot) -> Bool {
        if snapshot.failedClosed || !snapshot.pendingHooks.isEmpty { return true }
        if snapshot.document.hooks.contains(where: { $0.autoDisabledReason != nil }) { return true }
        if let last = snapshot.recentRuns.first(where: { !$0.isTestRun && !$0.status.isSkip }) {
            return last.status.isFailure
        }
        return false
    }

    static let cliExample =
        #"yap hook add --id summarize-meeting --event meeting.finalized --cmd "$HOME/bin/summarize-meeting.sh" --min-duration 60"#
}

/// Event-type pill.
struct HookEventPill: View {
    let event: HookEventType
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Text(event.rawValue)
            .font(.system(size: 10, weight: .medium, design: .monospaced))
            .foregroundStyle(Palette.ink(scheme).opacity(0.75))
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(Capsule(style: .continuous).fill(Surface.control(scheme)))
            .overlay(Capsule(style: .continuous).strokeBorder(Surface.faintHairline(scheme), lineWidth: 0.5))
            .help(event.label)
    }
}

/// Approval, visibility, kill switch, testing and logs for local event hooks. Hooks are authored
/// with `yap hook add` or `hooks.json`; there is deliberately no shell-command editor here.
struct HooksManagerSheet: View {
    @ObservedObject var store: AppStore
    var onDone: (() -> Void)? = nil
    @Environment(\.colorScheme) private var scheme
    @State private var showRuns = true
    @State private var expandedRunIds: Set<String> = []
    @State private var pendingRemoveId: String? = nil

    private var snapshot: HookEngineSnapshot { store.hooksSnapshot }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.horizontal, 18)
                .padding(.top, 16)
                .padding(.bottom, 12)
            Rectangle().fill(Surface.faintHairline(scheme)).frame(height: 0.5)
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if snapshot.failedClosed {
                        notice(
                            title: "Hooks are paused",
                            text: snapshot.loadError ?? "hooks.json could not be read safely.")
                    } else if snapshot.invalidEntryCount > 0 {
                        notice(
                            title: "\(snapshot.invalidEntryCount) entr\(snapshot.invalidEntryCount == 1 ? "y" : "ies") ignored",
                            text: "Some entries in hooks.json are malformed. They are kept on disk but never run.")
                    }
                    if let error = store.hookActionError {
                        notice(title: "Couldn’t save", text: error)
                    }
                    if !snapshot.pendingHooks.isEmpty {
                        section("Waiting for approval") {
                            ForEach(snapshot.pendingHooks) { hook in pendingCard(hook) }
                        }
                    }
                    if !snapshot.approvedHooks.isEmpty {
                        section("Approved") {
                            VStack(spacing: 0) {
                                ForEach(Array(snapshot.approvedHooks.enumerated()), id: \.element.id) { index, hook in
                                    if index > 0 {
                                        Rectangle().fill(Surface.faintHairline(scheme)).frame(height: 0.5)
                                    }
                                    approvedRow(hook)
                                }
                            }
                            .background(cardShape.fill(Surface.card(scheme)))
                            .overlay(cardShape.strokeBorder(Surface.hairline(scheme), lineWidth: 0.5))
                        }
                    }
                    if snapshot.document.hooks.isEmpty && !snapshot.failedClosed {
                        emptyState
                    }
                    recentRuns
                }
                .padding(18)
            }
        }
        .frame(width: 620, height: 520)
        .background(Palette.paper(scheme).opacity(scheme == .dark ? 1 : 0.6))
        .confirmationDialog(
            "Remove this hook?",
            isPresented: Binding(get: { pendingRemoveId != nil }, set: { if !$0 { pendingRemoveId = nil } })
        ) {
            Button("Remove", role: .destructive) {
                if let id = pendingRemoveId { store.onRemoveHook?(id) }
                pendingRemoveId = nil
            }
        } message: {
            Text("It is deleted from hooks.json. Agents can add it again, but it will need approval.")
        }
    }

    private var cardShape: RoundedRectangle { RoundedRectangle(cornerRadius: 9, style: .continuous) }

    // MARK: Header

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Event Hooks")
                    .font(.system(size: 14, weight: .semibold))
                Text("Local commands Yap runs when meetings and dictations happen. Nothing runs until you approve it here.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Toggle(
                "Enable event hooks",
                isOn: Binding(
                    get: { snapshot.document.enabled && store.config.hooksEnabled },
                    set: { store.onSetHooksEnabled?($0) })
            )
            .toggleStyle(.switch)
            .controlSize(.small)
            .font(.system(size: 12))
            .disabled(snapshot.failedClosed)
            if let onDone {
                Button("Done", action: onDone)
                    .buttonStyle(MatteButtonStyle())
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    // MARK: Sections

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
            content()
        }
    }

    private func notice(title: String, text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Rectangle().fill(Palette.accent).frame(width: 2)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 12, weight: .semibold))
                Text(text)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            .padding(.vertical, 7)
            Spacer(minLength: 0)
        }
        .padding(.trailing, 10)
        .background(cardShape.fill(Palette.accent.opacity(scheme == .dark ? 0.12 : 0.07)))
        .clipShape(cardShape)
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("No hooks yet")
                .font(.system(size: 12.5, weight: .semibold))
            Text("Coding agents and scripts register hooks from the terminal. They show up here for approval.")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
            Text(HookUIFormat.cliExample)
                .font(.system(size: 11, design: .monospaced))
                .textSelection(.enabled)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Surface.control(scheme)))
        }
    }

    private func commandBox(_ command: String, lineLimit: Int? = nil) -> some View {
        Text(command)
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(Palette.ink(scheme).opacity(0.88))
            .lineLimit(lineLimit)
            .truncationMode(.middle)
            .textSelection(.enabled)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Surface.control(scheme)))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Surface.faintHairline(scheme), lineWidth: 0.5))
            .help(command)
    }

    private func eventsRow(_ hook: EventHook) -> some View {
        FlowLayout(spacing: 4) {
            ForEach(hook.events) { HookEventPill(event: $0) }
        }
    }

    private func detailLine(_ hook: EventHook) -> String {
        var parts: [String] = []
        if let by = hook.createdBy, !by.isEmpty { parts.append("Added by \(by)") }
        if let cwd = hook.workingDirectory, !cwd.isEmpty { parts.append("in \(cwd)") }
        if let filter = hook.filter, !filter.isEmpty {
            var f: [String] = []
            if let d = filter.minDurationSeconds { f.append("≥ \(Int(d)) s") }
            if let w = filter.minWordCount { f.append("≥ \(w) words") }
            if let apps = filter.appBundleIDs, !apps.isEmpty { f.append(apps.joined(separator: ", ")) }
            if let panels = filter.panelIds, !panels.isEmpty { f.append("panels \(panels.joined(separator: ", "))") }
            if let kinds = filter.kinds, !kinds.isEmpty { f.append(kinds.joined(separator: ", ")) }
            if let speakers = filter.speakers, !speakers.isEmpty { f.append("with \(speakers.joined(separator: ", "))") }
            if let c = filter.minConfidence { f.append("≥ \(Int((c * 100).rounded()))% sure") }
            if filter.includeUnsure == false { f.append("confirmed speakers") }
            if let sources = filter.sources, !sources.isEmpty { f.append(sources.joined(separator: ", ")) }
            if let hours = filter.hours { f.append(hours.label) }
            parts.append("only " + f.joined(separator: ", "))
        }
        if let t = hook.timeoutSeconds { parts.append("timeout \(t) s") }
        if let cd = hook.cooldownSeconds, cd > 0 { parts.append("at most every \(Int(cd)) s") }
        if hook.allowWhenHistoryOff { parts.append("runs with history off") }
        if let actions = hook.actions, !actions.isEmpty {
            parts.append("may " + actions.map { $0.label.lowercased() }.joined(separator: ", "))
        }
        if hook.allowAmbientText { parts.append("sees ambient speech") }
        return parts.joined(separator: " · ")
    }

    // MARK: Pending

    private func pendingCard(_ hook: EventHook) -> some View {
        let status = snapshot.approvals[hook.id] ?? .pending
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(hook.displayName)
                    .font(.system(size: 12.5, weight: .semibold))
                if hook.name != nil {
                    Text(hook.id)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }
                Spacer(minLength: 4)
                Text(status == .invalidSeal ? "Changed since approval" : "New")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Palette.accent)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Capsule().fill(Palette.accent.opacity(scheme == .dark ? 0.18 : 0.12)))
            }
            eventsRow(hook)
            commandBox(hook.command)
            let details = detailLine(hook)
            if !details.isEmpty {
                Text(details)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                Button("Approve") { store.onApproveHook?(hook.id) }
                    .buttonStyle(MatteButtonStyle(prominent: true))
                testButton(hook)
                Spacer()
                Button("Remove") { pendingRemoveId = hook.id }
                    .buttonStyle(QuietButtonStyle())
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
            testResult(hook)
        }
        .padding(12)
        .background(cardShape.fill(Surface.card(scheme)))
        .overlay(cardShape.strokeBorder(Palette.accent.opacity(0.35), lineWidth: 0.75))
    }

    // MARK: Approved

    private func approvedRow(_ hook: EventHook) -> some View {
        let lastRun = snapshot.recentRuns.first { $0.hookId == hook.id && !$0.status.isSkip }
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 8) {
                Toggle(
                    "", isOn: Binding(get: { hook.enabled }, set: { store.onSetHookEnabled?(hook.id, $0) }))
                    .labelsHidden()
                    .toggleStyle(.checkbox)
                    .disabled(hook.autoDisabledReason != nil)
                Text(hook.displayName)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(hook.enabled && hook.autoDisabledReason == nil ? .primary : .secondary)
                    .lineLimit(1)
                eventsRow(hook)
                Spacer(minLength: 4)
                if snapshot.runningHookIds.contains(hook.id) {
                    ProgressView().controlSize(.mini)
                } else if let lastRun {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(HookUIFormat.color(for: lastRun.status, scheme: scheme))
                            .frame(width: 5, height: 5)
                        Text(
                            [HookUIFormat.duration(lastRun.durationMs), HookUIFormat.relative(lastRun.startedDate)]
                                .compactMap { $0 }.joined(separator: " · "))
                            .font(.system(size: 10.5).monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                    .help(lastRun.status.label)
                }
                testButton(hook)
                Button("Remove") { pendingRemoveId = hook.id }
                    .buttonStyle(QuietButtonStyle())
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
            commandBox(hook.command, lineLimit: 1)
                .padding(.leading, 22)
            if let reason = hook.autoDisabledReason {
                HStack(spacing: 6) {
                    Text("Paused: \(reason).")
                        .font(.system(size: 11))
                        .foregroundStyle(Palette.accent)
                    Button("Re-enable") { store.onSetHookEnabled?(hook.id, true) }
                        .buttonStyle(QuietButtonStyle())
                        .font(.system(size: 11, weight: .medium))
                }
                .padding(.leading, 22)
            }
            testResult(hook)
                .padding(.leading, 22)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    // MARK: Testing

    private func testButton(_ hook: EventHook) -> some View {
        let testing = store.testingHookIds.contains(hook.id)
        return Button {
            store.onTestHook?(hook.id)
        } label: {
            HStack(spacing: 4) {
                if testing { ProgressView().controlSize(.mini) }
                Text(testing ? "Testing…" : "Test")
            }
        }
        .buttonStyle(QuietButtonStyle())
        .font(.system(size: 11.5, weight: .medium))
        .disabled(testing)
        .help("Run now against your latest meeting (or a sample), with YAP_IS_TEST=1")
    }

    @ViewBuilder
    private func testResult(_ hook: EventHook) -> some View {
        if let record = store.hookTestResults[hook.id] {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 5) {
                    Circle().fill(HookUIFormat.color(for: record.status, scheme: scheme)).frame(width: 5, height: 5)
                    Text("Test \(record.status.label.lowercased())")
                        .font(.system(size: 11, weight: .medium))
                    Text(
                        (record.exitCode.map { "exit \($0) · " } ?? "") + HookUIFormat.duration(record.durationMs))
                        .font(.system(size: 10.5).monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                if let hint = record.diagnosticHint {
                    Text(hint)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                outputBlock(record)
            }
        }
    }

    @ViewBuilder
    private func outputBlock(_ record: HookRunRecord) -> some View {
        let parts = [("stdout", record.stdoutSnippet), ("stderr", record.stderrSnippet)]
            .compactMap { label, text in text.flatMap { $0.isEmpty ? nil : (label, $0) } }
        if !parts.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(parts, id: \.0) { label, text in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(label)
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.tertiary)
                        Text(text.trimmingCharacters(in: .whitespacesAndNewlines))
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(Palette.ink(scheme).opacity(0.8))
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Surface.control(scheme)))
        }
    }

    // MARK: Recent runs

    private var recentRuns: some View {
        let runs = snapshot.recentRuns
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button {
                    withAnimation(.easeOut(duration: 0.16)) { showRuns.toggle() }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 8, weight: .semibold))
                            .rotationEffect(.degrees(showRuns ? 90 : 0))
                        Text("Recent runs")
                            .font(.system(size: 11, weight: .semibold))
                        Text("\(runs.count)")
                            .font(.system(size: 10.5).monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                    .foregroundStyle(.secondary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Spacer()
                if !runs.isEmpty {
                    Button("Clear Log") { store.onClearHookHistory?() }
                        .buttonStyle(QuietButtonStyle())
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
            if showRuns {
                if runs.isEmpty {
                    Text("No runs yet.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.tertiary)
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(runs.enumerated()), id: \.element.id) { index, run in
                            if index > 0 {
                                Rectangle().fill(Surface.faintHairline(scheme)).frame(height: 0.5)
                            }
                            runRow(run)
                        }
                    }
                    .background(cardShape.fill(Surface.card(scheme)))
                    .overlay(cardShape.strokeBorder(Surface.hairline(scheme), lineWidth: 0.5))
                }
            }
        }
    }

    private func runRow(_ run: HookRunRecord) -> some View {
        let expanded = expandedRunIds.contains(run.id)
        let hasOutput = (run.stdoutSnippet ?? "").isEmpty == false || (run.stderrSnippet ?? "").isEmpty == false
            || run.diagnosticHint != nil
        return VStack(alignment: .leading, spacing: 5) {
            Button {
                guard hasOutput else { return }
                withAnimation(.easeOut(duration: 0.14)) {
                    if expanded { expandedRunIds.remove(run.id) } else { expandedRunIds.insert(run.id) }
                }
            } label: {
                HStack(spacing: 7) {
                    Circle().fill(HookUIFormat.color(for: run.status, scheme: scheme)).frame(width: 5, height: 5)
                    Text(run.hookName)
                        .font(.system(size: 11.5, weight: .medium))
                        .lineLimit(1)
                    Text(run.event.rawValue)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                    if run.isTestRun {
                        Text("test")
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 4)
                            .background(Capsule().fill(Surface.control(scheme)))
                    }
                    Spacer(minLength: 4)
                    Text(run.status.label)
                        .font(.system(size: 10.5))
                        .foregroundStyle(run.status.isFailure ? Palette.accent : Color.secondary)
                    Text(
                        [run.status.isSkip ? nil : HookUIFormat.duration(run.durationMs), HookUIFormat.relative(run.startedDate)]
                            .compactMap { $0 }.joined(separator: " · "))
                        .font(.system(size: 10.5).monospacedDigit())
                        .foregroundStyle(.tertiary)
                    if hasOutput {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 7.5, weight: .semibold))
                            .foregroundStyle(.tertiary)
                            .rotationEffect(.degrees(expanded ? 90 : 0))
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if expanded {
                VStack(alignment: .leading, spacing: 4) {
                    if let hint = run.diagnosticHint {
                        Text(hint)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                    outputBlock(run)
                }
                .padding(.leading, 12)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
    }
}

/// Compact Settings → Agents row shown only when at least one hook exists (or needs attention).
struct HooksSummaryRow: View {
    @ObservedObject var store: AppStore
    var onManage: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let snapshot = store.hooksSnapshot
        let attention = HookUIFormat.needsAttention(snapshot)
        HStack(alignment: .center, spacing: 10) {
            Circle()
                .fill(attention ? Palette.accent : Palette.ink(scheme).opacity(0.6))
                .frame(width: 6, height: 6)
            VStack(alignment: .leading, spacing: 2) {
                Text("Event Hooks")
                    .font(.system(size: 13, weight: .semibold))
                Text(HookUIFormat.summary(snapshot))
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Button(snapshot.pendingHooks.isEmpty ? "Manage…" : "Review…", action: onManage)
                .buttonStyle(MatteButtonStyle(prominent: !snapshot.pendingHooks.isEmpty))
        }
        .padding(.vertical, 2)
    }
}
