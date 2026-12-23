import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Meetings → Apps in Recordings: whom a recording hears, and which apps it never does.
struct RecordedAppsSettings: View {
    @ObservedObject var store: AppStore

    enum Rule: String, CaseIterable, Identifiable {
        case exclude, mute
        var id: String { rawValue }
        var title: String { self == .exclude ? "Exclude" : "Mute while recording" }
    }

    var body: some View {
        Section {
            Toggle(isOn: Binding(
                get: { store.config.system.captureHardware.recordsCallsAlone },
                set: { on in store.updateConfig { $0.system.captureHardware.recordsCallsAlone = on } }
            )) {
                Text("Record only the call during a call")
                Text("While Zoom, Teams, FaceTime or a page in your browser is on a call, other sounds this Mac plays stay out of the recording.")
            }
            ForEach(Self.apps(in: store.config), id: \.self) { app in row(app) }
            LabeledContent {
                Button("Add App…") { choose() }.buttonStyle(MatteButtonStyle())
            } label: {
                Text("Apps left out of recordings")
                Text("Excluded apps are never recorded, in meetings or by Ambient, and never watched for slides. Muted ones are also silent on this Mac while a meeting records, unless you are on a call in them.")
            }
        } header: {
            Text("Apps in Recordings")
        }
    }

    /// Every app with a rule, by name. One that is both is excluded.
    static func apps(in config: Config) -> [String] {
        var seen: Set<String> = [""]
        let all = config.ambientExcludedApps + config.system.captureHardware.mutedWhileRecording
        return all.filter { seen.insert($0).inserted }.sorted { name($0).localizedCaseInsensitiveCompare(name($1)) == .orderedAscending }
    }

    static func rule(for app: String, in config: Config) -> Rule { config.ambientExcludedApps.contains(app) ? .exclude : .mute }

    /// Gives `app` one rule, or none.
    static func set(_ rule: Rule?, for app: String, in config: inout Config) {
        if rule != .exclude { config.ambientExcludedApps.removeAll { $0 == app } }
        if rule != .mute { config.system.captureHardware.mutedWhileRecording.removeAll { $0 == app } }
        switch rule {
        case .exclude where !config.ambientExcludedApps.contains(app): config.ambientExcludedApps.append(app)
        case .mute where !config.system.captureHardware.mutedWhileRecording.contains(app):
            config.system.captureHardware.mutedWhileRecording.append(app)
        default: break
        }
    }

    private static func name(_ app: String) -> String {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: app) else { return app }
        return url.deletingPathExtension().lastPathComponent
    }

    private func row(_ app: String) -> some View {
        LabeledContent {
            HStack(spacing: 8) {
                Picker("Rule", selection: Binding(
                    get: { Self.rule(for: app, in: store.config) },
                    set: { rule in store.updateConfig { Self.set(rule, for: app, in: &$0) } }
                )) {
                    ForEach(Rule.allCases) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
                Button { store.updateConfig { Self.set(nil, for: app, in: &$0) } } label: { Image(systemName: "minus.circle") }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Remove")
                    .accessibilityLabel("Remove \(Self.name(app))")
            }
        } label: {
            Text(Self.name(app))
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.title = "Choose an App to Leave Out"
        panel.prompt = "Add"
        panel.allowedContentTypes = [.applicationBundle]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.begin { response in
            guard response == .OK, let url = panel.url, let app = Bundle(url: url)?.bundleIdentifier else { return }
            store.updateConfig { config in
                guard !Self.apps(in: config).contains(app) else { return }
                Self.set(.exclude, for: app, in: &config)
            }
        }
    }
}
