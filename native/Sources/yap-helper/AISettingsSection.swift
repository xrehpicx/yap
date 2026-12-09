import AppKit
import SwiftUI

/// Settings → AI section: dead-simple one-click global skill install by default,
/// with a fully configurable detection & targeting engine tucked behind an opt-in Advanced disclosure.
struct AISettingsSection: View {
    @ObservedObject var store: AppStore
    @State private var showAdvanced = false
    @State private var showSkillPreview = false
    @State private var editingPathAgentID: String? = nil
    @State private var pathDraft: String = ""
    @State private var canonicalDraft: String = ""
    @State private var extraSearchPathDraft: String = ""
    @State private var customNameDraft: String = ""
    @State private var customSkillsPathDraft: String = ""
    @State private var customDetectPathDraft: String = ""
    @State private var copiedSkillNotice = false
    @State private var showHooksSheet = false
    @State private var copiedHookExample = false
    @Environment(\.colorScheme) private var scheme

    private var statuses: [AgentSkillManager.AgentStatus] {
        store.agentSkillStatuses
    }

    private var targetedAgents: [AgentSkillManager.AgentStatus] {
        statuses.filter(\.isTargeted)
    }

    private var installedTargetsCount: Int {
        targetedAgents.filter { $0.installState == .installed }.count
    }

    private var outdatedTargetsCount: Int {
        targetedAgents.filter { $0.installState == .outdated }.count
    }

    private var anyInstalledAnywhere: Bool {
        statuses.contains { $0.installState == .installed || $0.installState == .outdated }
            || store.canonicalSkillState == .installed
            || store.canonicalSkillState == .outdated
    }

    private var allTargetsUpToDate: Bool {
        if targetedAgents.isEmpty {
            return store.canonicalSkillState == .installed
        }
        return targetedAgents.allSatisfy { $0.installState == .installed }
    }

    private var hasOutdated: Bool {
        outdatedTargetsCount > 0 || store.canonicalSkillState == .outdated
    }

    private var hasCustomConfiguration: Bool {
        store.config.agentSkills != AgentSkillConfig()
    }

    private var orderedAllAgents: [AgentSkillManager.AgentStatus] {
        let builtIns = statuses.filter { !$0.isCustom }
        let detected = builtIns.filter { $0.detected || $0.isTargeted || $0.installState != .notInstalled }
        let rest = builtIns.filter { !($0.detected || $0.isTargeted || $0.installState != .notInstalled) }
        return detected + rest
    }

    /// The hooks row stays out of sight until a hook exists or something needs the user.
    private var showsHooksRow: Bool {
        store.hooksSnapshot.hasAnything
    }

    var body: some View {
        primarySection
        if showsHooksRow {
            Section {
                HooksSummaryRow(store: store) { showHooksSheet = true }
            }
        }
        advancedSection
    }

    // MARK: - Default Simple UX

    private var primarySection: some View {
        Section {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Yap Skill")
                            .font(.system(size: 13.5, weight: .semibold))
                        Text("Teach your coding agents to search meetings, read transcripts, and run Yap locally.")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Spacer(minLength: 8)

                    primaryActionControls
                }

                Divider()
                    .opacity(0.45)

                detectedAgentsSummary

                if let error = store.agentSkillErrorMessage, !error.isEmpty {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.orange)
                        Text(error)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else if let notice = store.agentSkillStatusMessage, !notice.isEmpty {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.green)
                        Text(notice)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(.vertical, 2)
        } header: {
            Text("Coding Agents")
        } footer: {
            Text("Installs a single local SKILL.md — nothing leaves this Mac. Works with Claude Code, Codex, Cursor, Antigravity, OpenCode, Gemini CLI, and more.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onAppear {
            canonicalDraft = store.config.agentSkills.canonicalSkillsDir
            if store.agentSkillStatuses.isEmpty {
                store.refreshAgentSkills()
            }
            if store.previewExpandAIAdvanced {
                showAdvanced = true
            }
        }
        .onChange(of: store.config.agentSkills.canonicalSkillsDir) {
            if canonicalDraft != store.config.agentSkills.canonicalSkillsDir {
                canonicalDraft = store.config.agentSkills.canonicalSkillsDir
            }
        }
        .sheet(isPresented: $showSkillPreview) {
            skillPreviewSheet
        }
    }

    @ViewBuilder
    private var primaryActionControls: some View {
        HStack(spacing: 6) {
            if allTargetsUpToDate {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.green)
                    Text("Installed")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 9)
                .frame(height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Surface.control(scheme))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(Surface.hairline(scheme), lineWidth: 0.5)
                )

                Button("Uninstall") {
                    store.uninstallAllAgentSkills()
                }
                .buttonStyle(QuietButtonStyle())
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .disabled(store.isBusyWithAgentSkills)
            } else {
                Button {
                    store.installAllAgentSkills()
                } label: {
                    HStack(spacing: 5) {
                        if store.isBusyWithAgentSkills {
                            ProgressView()
                                .controlSize(.small)
                        }
                        Text(hasOutdated ? "Update Skill" : "Install Globally")
                    }
                }
                .buttonStyle(MatteButtonStyle(prominent: true))
                .disabled(store.isBusyWithAgentSkills)

                if anyInstalledAnywhere {
                    Button("Uninstall") {
                        store.uninstallAllAgentSkills()
                    }
                    .buttonStyle(QuietButtonStyle())
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .disabled(store.isBusyWithAgentSkills)
                }
            }
        }
    }

    private var detectedAgentsSummary: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Text(summaryLabel)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)

                Spacer()

                Button {
                    store.refreshAgentSkills()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(QuietButtonStyle())
                .help("Rescan for installed coding agents")
                .accessibilityLabel("Rescan for coding agents")
            }

            if targetedAgents.isEmpty {
                Text("No coding agents detected automatically. One-click install writes to \(store.config.agentSkills.canonicalSkillsDir), or configure custom agents under Advanced.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                FlowLayout(spacing: 6) {
                    ForEach(targetedAgents) { agent in
                        agentChip(agent)
                    }
                }
            }
        }
    }

    private var summaryLabel: String {
        let count = targetedAgents.count
        if count == 0 { return "No agents detected" }
        if installedTargetsCount == count {
            return "Active in \(count) \(count == 1 ? "agent" : "agents")"
        }
        if installedTargetsCount > 0 {
            return "\(installedTargetsCount) of \(count) agents installed"
        }
        return "Detected \(count) \(count == 1 ? "agent" : "agents")"
    }

    private func agentChip(_ agent: AgentSkillManager.AgentStatus) -> some View {
        let (dotColor, iconName): (Color, String?) = {
            switch agent.installState {
            case .installed: return (.green, "checkmark.circle.fill")
            case .outdated: return (.orange, "arrow.triangle.2.circlepath")
            case .conflict: return (.orange, "exclamationmark.triangle.fill")
            case .notInstalled: return (.secondary.opacity(0.45), nil)
            }
        }()

        return HStack(spacing: 5) {
            if let iconName {
                Image(systemName: iconName)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(dotColor)
            } else {
                Circle()
                    .fill(dotColor)
                    .frame(width: 5.5, height: 5.5)
            }
            Text(agent.name)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.primary.opacity(0.88))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3.5)
        .background(
            Capsule(style: .continuous)
                .fill(Surface.control(scheme))
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(Surface.faintHairline(scheme), lineWidth: 0.5)
        )
        .help("\(agent.displaySkillsPath)\(agent.detectedVia.map { " · Found via \($0)" } ?? "")")
    }

    // MARK: - Opt-in Advanced Configuration

    private var advancedSection: some View {
        advancedSectionContent
            .sheet(isPresented: $showHooksSheet) {
                HooksManagerSheet(store: store) { showHooksSheet = false }
            }
    }

    private var advancedSectionContent: some View {
        Section {
            VStack(alignment: .leading, spacing: 0) {
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        showAdvanced.toggle()
                    }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(showAdvanced ? 90 : 0))
                            .frame(width: 12, alignment: .center)
                        Text("Advanced")
                            .font(.system(size: 12.5, weight: .medium))
                        Text("Detection rules, install mode, paths & custom agents")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        if hasCustomConfiguration {
                            Text("Customized")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(Palette.accent)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(
                                    Capsule().fill(Palette.accent.opacity(scheme == .dark ? 0.18 : 0.12))
                                )
                        }
                    }
                    .padding(.vertical, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if showAdvanced {
                    VStack(alignment: .leading, spacing: 14) {
                        installOptionsBlock
                        Divider().opacity(0.45)
                        detectionSourcesBlock
                        Divider().opacity(0.45)
                        allAgentsBlock
                        Divider().opacity(0.45)
                        customAgentsBlock
                        Divider().opacity(0.45)
                        eventHooksBlock
                        Divider().opacity(0.45)
                        advancedUtilityFooter
                    }
                    .padding(.top, 10)
                    .padding(.bottom, 2)
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
        }
    }

    private var installOptionsBlock: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Install mode")
                    .font(.system(size: 12, weight: .medium))
                Spacer()
                Picker("Install mode", selection: Binding(
                    get: { store.config.agentSkills.installMethod },
                    set: { method in
                        store.updateConfig { $0.agentSkills.installMethod = method }
                        store.refreshAgentSkills()
                    }
                )) {
                    ForEach(AgentSkillConfig.InstallMethod.allCases) { method in
                        Text(method.label).tag(method)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 170)
            }

            Text(store.config.agentSkills.installMethod.detail)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 5) {
                Text("Canonical skills directory")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    TextField("", text: $canonicalDraft, prompt: Text("~/.agents/skills"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11.5, design: .monospaced))
                        .onSubmit { commitCanonicalDir() }

                    Button("Browse…") {
                        if let picked = pickFolder(initialPath: canonicalDraft) {
                            canonicalDraft = picked
                            commitCanonicalDir()
                        }
                    }
                    .controlSize(.small)

                    Button("Reveal") {
                        let url = AgentSkillManager().canonicalSkillsDirectory(for: store.config.agentSkills)
                        if FileManager.default.fileExists(atPath: url.path) {
                            NSWorkspace.shared.activateFileViewerSelecting([url])
                        } else {
                            NSWorkspace.shared.open(url.deletingLastPathComponent())
                        }
                    }
                    .controlSize(.small)
                }
            }
        }
    }

    private var detectionSourcesBlock: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Detection sources")
                .font(.system(size: 12, weight: .medium))

            VStack(alignment: .leading, spacing: 6) {
                Toggle("Config directories (~/.claude, ~/.cursor, ~/.codex, …)", isOn: Binding(
                    get: { store.config.agentSkills.detection.checkConfigDirs },
                    set: { v in
                        store.updateConfig { $0.agentSkills.detection.checkConfigDirs = v }
                        store.refreshAgentSkills()
                    }
                ))
                .toggleStyle(.checkbox)
                .font(.system(size: 12))

                Toggle("Installed macOS apps (/Applications & ~/Applications)", isOn: Binding(
                    get: { store.config.agentSkills.detection.checkApplications },
                    set: { v in
                        store.updateConfig { $0.agentSkills.detection.checkApplications = v }
                        store.refreshAgentSkills()
                    }
                ))
                .toggleStyle(.checkbox)
                .font(.system(size: 12))

                Toggle("CLI binaries on $PATH & Homebrew", isOn: Binding(
                    get: { store.config.agentSkills.detection.checkCLIPath },
                    set: { v in
                        store.updateConfig { $0.agentSkills.detection.checkCLIPath = v }
                        store.refreshAgentSkills()
                    }
                ))
                .toggleStyle(.checkbox)
                .font(.system(size: 12))

                Toggle("Always install into universal root (\(store.config.agentSkills.canonicalSkillsDir))", isOn: Binding(
                    get: { store.config.agentSkills.detection.includeUniversalRoot },
                    set: { v in
                        store.updateConfig { $0.agentSkills.detection.includeUniversalRoot = v }
                        store.refreshAgentSkills()
                    }
                ))
                .toggleStyle(.checkbox)
                .font(.system(size: 12))
            }

            // Extra search paths for power users (Nix, Volta, mise, custom bin/app dirs)
            VStack(alignment: .leading, spacing: 5) {
                Text("Extra binary or app search paths")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    TextField("", text: $extraSearchPathDraft, prompt: Text("e.g. ~/.nix-profile/bin or ~/Apps"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11.5, design: .monospaced))
                        .onSubmit { addExtraSearchPath() }
                    Button("Add") { addExtraSearchPath() }
                        .controlSize(.small)
                        .disabled(extraSearchPathDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                if !store.config.agentSkills.detection.extraSearchPaths.isEmpty {
                    FlowLayout(spacing: 5) {
                        ForEach(store.config.agentSkills.detection.extraSearchPaths, id: \.self) { extraPath in
                            HStack(spacing: 4) {
                                Text(extraPath)
                                    .font(.system(size: 11, design: .monospaced))
                                    .lineLimit(1)
                                RemoveButton(label: "Remove \(extraPath)") {
                                    store.updateConfig { cfg in
                                        cfg.agentSkills.detection.extraSearchPaths.removeAll { $0 == extraPath }
                                    }
                                    store.refreshAgentSkills()
                                }
                            }
                            .padding(.leading, 7)
                            .padding(.trailing, 3)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Surface.control(scheme)))
                            .overlay(Capsule().strokeBorder(Surface.faintHairline(scheme), lineWidth: 0.5))
                        }
                    }
                }
            }
            .padding(.top, 2)
        }
    }

    private var allAgentsBlock: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Built-in coding agents")
                    .font(.system(size: 12, weight: .medium))
                Spacer()
                Text("\(targetedAgents.filter { !$0.isCustom }.count) enabled")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            }

            VStack(spacing: 4) {
                ForEach(orderedAllAgents) { agent in
                    builtInAgentRow(agent)
                }
            }
        }
    }

    private func builtInAgentRow(_ agent: AgentSkillManager.AgentStatus) -> some View {
        let isEditingPath = editingPathAgentID == agent.id

        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Toggle("", isOn: Binding(
                    get: { agent.isTargeted },
                    set: { enabled in
                        store.setAgentTargeted(
                            id: agent.id,
                            isCustom: false,
                            detected: agent.detected,
                            enabled: enabled
                        )
                    }
                ))
                .labelsHidden()
                .toggleStyle(.checkbox)

                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(agent.name)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(agent.isTargeted ? .primary : .secondary)

                        if agent.isOverriddenOn {
                            microBadge("Forced on", color: Palette.accent)
                        } else if agent.isOverriddenOff {
                            microBadge("Excluded", color: .secondary)
                        } else if let via = agent.detectedVia {
                            Text("via \(via)")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        } else {
                            Text("Not detected")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.tertiary)
                        }
                    }

                    Text(agent.displaySkillsPath)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(agent.hasPathOverride ? Palette.accent : .secondary.opacity(0.8))
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                installStateBadge(for: agent)

                Button {
                    if isEditingPath {
                        editingPathAgentID = nil
                    } else {
                        pathDraft = agent.configuredSkillsPath
                        editingPathAgentID = agent.id
                    }
                } label: {
                    Image(systemName: isEditingPath ? "checkmark" : "pencil")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(QuietButtonStyle())
                .help("Override skills directory for \(agent.name)")

                if agent.installState == .installed {
                    Button("Remove") {
                        store.uninstallSingleAgentSkill(id: agent.id)
                    }
                    .buttonStyle(QuietButtonStyle())
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                } else if agent.isTargeted {
                    Button(agent.installState == .outdated ? "Update" : "Install") {
                        store.installSingleAgentSkill(id: agent.id)
                    }
                    .buttonStyle(QuietButtonStyle())
                    .font(.system(size: 11))
                    .foregroundStyle(Palette.accent)
                }
            }

            if isEditingPath {
                HStack(spacing: 6) {
                    TextField("", text: $pathDraft, prompt: Text(agent.defaultSkillsPath))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11, design: .monospaced))
                        .onSubmit { savePathOverride(for: agent) }

                    Button("Browse…") {
                        if let picked = pickFolder(initialPath: pathDraft) {
                            pathDraft = picked
                        }
                    }
                    .controlSize(.small)

                    Button("Save") { savePathOverride(for: agent) }
                        .controlSize(.small)

                    if agent.hasPathOverride {
                        Button("Reset") {
                            store.updateConfig { $0.agentSkills.pathOverrides.removeValue(forKey: agent.id) }
                            editingPathAgentID = nil
                            store.refreshAgentSkills()
                        }
                        .controlSize(.small)
                    }
                }
                .padding(.leading, 22)
            }
        }
        .padding(.vertical, 3.5)
        .padding(.horizontal, 6)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isEditingPath ? Surface.control(scheme).opacity(0.6) : Color.clear)
        )
    }

    private var customAgentsBlock: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Custom agents")
                .font(.system(size: 12, weight: .medium))

            let customStatuses = statuses.filter(\.isCustom)
            if !customStatuses.isEmpty {
                VStack(spacing: 4) {
                    ForEach(customStatuses) { agent in
                        HStack(spacing: 8) {
                            Toggle("", isOn: Binding(
                                get: { !agent.isOverriddenOff },
                                set: { enabled in
                                    store.setAgentTargeted(
                                        id: agent.id,
                                        isCustom: true,
                                        detected: agent.detected,
                                        enabled: enabled
                                    )
                                }
                            ))
                            .labelsHidden()
                            .toggleStyle(.checkbox)

                            VStack(alignment: .leading, spacing: 1) {
                                Text(agent.name)
                                    .font(.system(size: 12, weight: .medium))
                                Text(agent.displaySkillsPath)
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }

                            Spacer(minLength: 4)

                            installStateBadge(for: agent)

                            RemoveButton(label: "Remove \(agent.name)") {
                                store.updateConfig { cfg in
                                    cfg.agentSkills.customAgents.removeAll { $0.id == agent.id }
                                }
                                store.refreshAgentSkills()
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    TextField("", text: $customNameDraft, prompt: Text("Agent name"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11.5))
                        .frame(width: 125)

                    TextField("", text: $customSkillsPathDraft, prompt: Text("Skills path (e.g. ~/.my-agent/skills)"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11.5, design: .monospaced))

                    Button("Browse…") {
                        if let picked = pickFolder(initialPath: customSkillsPathDraft) {
                            customSkillsPathDraft = picked
                        }
                    }
                    .controlSize(.small)
                }

                HStack(spacing: 6) {
                    TextField("", text: $customDetectPathDraft, prompt: Text("Optional detect path (e.g. ~/.my-agent)"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11.5, design: .monospaced))
                        .onSubmit { addCustomAgent() }

                    Button("Add Agent") { addCustomAgent() }
                        .controlSize(.small)
                        .disabled(!canAddCustomAgent)
                }
            }
        }
    }

    /// One quiet entry for event hooks: a pointer to the CLI when there are none, else a way in.
    private var eventHooksBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Event hooks")
                .font(.system(size: 12, weight: .medium))
            Text(
                store.hooksSnapshot.document.hooks.isEmpty
                    ? "No hooks configured. Register local hooks with yap hook add."
                    : "\(store.hooksSnapshot.document.hooks.count) configured in ~/.config/yap/hooks.json."
            )
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                if store.hooksSnapshot.document.hooks.isEmpty {
                    Button(copiedHookExample ? "Copied!" : "Copy CLI example") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(HookUIFormat.cliExample, forType: .string)
                        copiedHookExample = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copiedHookExample = false }
                    }
                    .controlSize(.small)
                } else {
                    Button("Manage Hooks…") { showHooksSheet = true }
                        .controlSize(.small)
                }
                Button("Open hooks.json") {
                    if FileManager.default.fileExists(atPath: Paths.hooks.path) {
                        NSWorkspace.shared.open(Paths.hooks)
                    } else {
                        NSWorkspace.shared.open(Paths.hooks.deletingLastPathComponent())
                    }
                }
                .controlSize(.small)
            }
        }
    }

    private var advancedUtilityFooter: some View {
        HStack(spacing: 8) {
            Button("Preview SKILL.md") {
                showSkillPreview = true
            }
            .controlSize(.small)

            Button(copiedSkillNotice ? "Copied!" : "Copy SKILL.md") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(AgentSkillManager.skillMarkdown, forType: .string)
                copiedSkillNotice = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    copiedSkillNotice = false
                }
            }
            .controlSize(.small)

            Button("Open config.json") {
                if !FileManager.default.fileExists(atPath: Paths.config.path) {
                    store.config.save()
                }
                NSWorkspace.shared.open(Paths.config)
            }
            .controlSize(.small)

            Spacer()

            if hasCustomConfiguration {
                Button("Reset Defaults") {
                    store.updateConfig { $0.agentSkills = AgentSkillConfig() }
                    canonicalDraft = AgentSkillConfig().canonicalSkillsDir
                    editingPathAgentID = nil
                    store.refreshAgentSkills()
                }
                .controlSize(.small)
            }
        }
    }

    private var skillPreviewSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Yap SKILL.md")
                        .font(.system(size: 14, weight: .semibold))
                    Text("Version \(AgentSkillManager.skillVersion) · Installed to \(store.config.agentSkills.canonicalSkillsDir)/\(store.config.agentSkills.skillName)/SKILL.md")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(AgentSkillManager.skillMarkdown, forType: .string)
                }
                .controlSize(.small)
                Button("Done") { showSkillPreview = false }
                    .buttonStyle(MatteButtonStyle(prominent: true))
            }

            ScrollView {
                Text(AgentSkillManager.skillMarkdown)
                    .font(.system(size: 11.5, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Surface.control(scheme))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Surface.faintHairline(scheme), lineWidth: 0.5)
            )
        }
        .padding(16)
        .frame(width: 560, height: 460)
    }

    // MARK: - Helpers

    @ViewBuilder
    private func installStateBadge(for agent: AgentSkillManager.AgentStatus) -> some View {
        switch agent.installState {
        case .installed:
            microBadge(agent.isSymlink ? "Linked" : "Installed", color: .green)
        case .outdated:
            microBadge("Update", color: .orange)
        case .conflict:
            microBadge("Conflict", color: .orange)
        case .notInstalled:
            EmptyView()
        }
    }

    private func microBadge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(color)
            .padding(.horizontal, 5.5)
            .padding(.vertical, 1.5)
            .background(
                Capsule().fill(color.opacity(scheme == .dark ? 0.18 : 0.12))
            )
    }

    private var canAddCustomAgent: Bool {
        !customNameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !customSkillsPathDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func commitCanonicalDir() {
        let trimmed = canonicalDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolved = trimmed.isEmpty ? "~/.agents/skills" : trimmed
        canonicalDraft = resolved
        store.updateConfig { $0.agentSkills.canonicalSkillsDir = resolved }
        store.refreshAgentSkills()
    }

    private func addExtraSearchPath() {
        let trimmed = extraSearchPathDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        store.updateConfig { cfg in
            if !cfg.agentSkills.detection.extraSearchPaths.contains(trimmed) {
                cfg.agentSkills.detection.extraSearchPaths.append(trimmed)
            }
        }
        extraSearchPathDraft = ""
        store.refreshAgentSkills()
    }

    private func savePathOverride(for agent: AgentSkillManager.AgentStatus) {
        let trimmed = pathDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        store.updateConfig { cfg in
            if trimmed.isEmpty || trimmed == agent.defaultSkillsPath {
                cfg.agentSkills.pathOverrides.removeValue(forKey: agent.id)
            } else {
                cfg.agentSkills.pathOverrides[agent.id] = trimmed
            }
        }
        editingPathAgentID = nil
        store.refreshAgentSkills()
    }

    private func addCustomAgent() {
        let name = customNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let path = customSkillsPathDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !path.isEmpty else { return }
        let detectPaths = customDetectPathDraft
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let entry = AgentSkillConfig.CustomAgent(
            name: name,
            skillsPath: path,
            detectPaths: detectPaths,
            enabled: true
        )
        store.updateConfig { $0.agentSkills.customAgents.append(entry) }
        customNameDraft = ""
        customSkillsPathDraft = ""
        customDetectPathDraft = ""
        store.refreshAgentSkills()
    }

    private func pickFolder(initialPath: String) -> String? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.prompt = "Choose"
        let trimmed = initialPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            let expanded = AgentSkillManager().expandPath(trimmed)
            if FileManager.default.fileExists(atPath: expanded.path) {
                panel.directoryURL = expanded
            } else if FileManager.default.fileExists(atPath: expanded.deletingLastPathComponent().path) {
                panel.directoryURL = expanded.deletingLastPathComponent()
            }
        }
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return AgentSkillManager().abbreviatePath(url)
    }
}
