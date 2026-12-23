import SwiftUI
import YapCore
import YapTrace

/// Settings → Ambient & Meetings → Trace.
struct TraceSettingsView: View {
    @EnvironmentObject private var model: YapAppModel
    @ObservedObject private var trace = YapTraceService.shared
    @State private var isExplaining = false
    @State private var isConfirmingForget = false
    @State private var isConfirmingDelete = false

    private func binding<Value>(_ key: WritableKeyPath<YapTraceSettings, Value>) -> Binding<Value> {
        Binding(get: { trace.settings[keyPath: key] }, set: { value in trace.update { $0[keyPath: key] = value } })
    }

    var body: some View {
        Form {
            if trace.isDamaged { damagedSection }
            Section {
                Toggle("Ambient Trace", isOn: Binding(
                    get: { trace.settings.isOn },
                    set: { isOn in if isOn { isExplaining = true } else { trace.update { $0.isOn = false } } }
                ))
                .disabled(trace.isDamaged && !trace.settings.isOn)
                .accessibilityIdentifier("trace_settings_on")
            } footer: {
                Text("A trace, not a recording. Shows where you were and what you were working on around a moment: names and times, and nothing else.")
            }
            if trace.settings.isOn {
                placesSection
                eventsSection
                keepingSection
                forgetSection
            }
        }
        .yapSettingsPage()
        .navigationTitle("Trace")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $isExplaining) {
            TraceExplainerView(
                onTurnOn: {
                    isExplaining = false
                    trace.update { $0.isOn = true }
                },
                onCancel: { isExplaining = false }
            )
            .presentationDetents([.medium, .large])
        }
    }

    private var damagedSection: some View {
        Section {
            Button("Delete Damaged Files", role: .destructive) { isConfirmingDelete = true }
                .accessibilityIdentifier("trace_settings_damaged")
                .confirmationDialog("Delete Damaged Files?", isPresented: $isConfirmingDelete, titleVisibility: .visible) {
                    Button("Delete Damaged Files", role: .destructive) { trace.deleteDamaged() }
                } message: {
                    Text("What was in them is gone. If your settings or named places were, they start again: off, kept for 7 days, and with no places.")
                }
        } footer: {
            Text("Some of what Trace kept is damaged. Yap has left it as it is, and Trace may note and show nothing until it is deleted.")
        }
    }

    private var placesSection: some View {
        Section {
            Toggle("Places", isOn: Binding(get: { trace.settings.places }, set: { trace.setPlaces($0) }))
                .accessibilityIdentifier("trace_settings_places")
            if trace.settings.places {
                NavigationLink { TracePlacesView() } label: {
                    // How many there are says nothing about where. Under Privacy Lock not even that.
                    LabeledContent("Named Places", value: model.settings.privacyLockEnabled ? "" : "\(trace.places.count)")
                }
                .accessibilityIdentifier("trace_settings_named_places")
                Toggle("Neighbourhood Names", isOn: binding(\.neighborhoodNames))
                    .accessibilityIdentifier("trace_settings_neighbourhoods")
                switch trace.access {
                case .denied:
                    Button("Allow Location in Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                    }
                case .notAsked, .whileUsing:
                    Button("Allow While Yap Is Closed") { trace.requestAccess() }
                case .always: EmptyView()
                }
            }
        } header: {
            Text("Places")
        } footer: {
            Text(trace.settings.places
                ? "Yap notes when you arrive at a place and leave it, by name. Your position is never kept or sent to your Mac. Neighbourhood Names sends Apple Maps a position blurred to about a kilometre, for places you haven’t named."
                    + (trace.access == .whileUsing ? " With While Using, only visits made while Yap is open are noted." : "")
                : "Off, Yap never asks where this iPhone is.")
        }
    }

    private var eventsSection: some View {
        Section {
            Toggle("What I Make Here", isOn: binding(\.deviceEvents))
                .accessibilityIdentifier("trace_settings_events")
            Toggle("Arrivals in All", isOn: binding(\.showsPlacesInAll))
            Toggle("Mac Work in All", isOn: binding(\.showsWorkInAll))
        } header: {
            Text("Timeline")
        } footer: {
            Text("Snaps, scans, saved dictations, moments and meetings: which kind and when, never what is in them. What you worked on comes from a paired Mac with Trace on."
                + (trace.isMacLocked ? " Your Mac’s Ambient Vault is on, so it keeps that to itself." : ""))
        }
    }

    private var keepingSection: some View {
        Section {
            Picker("Keep For", selection: binding(\.retentionDays)) {
                Text("Until Yap Quits").tag(0)
                Text("7 Days").tag(7)
                Text("30 Days").tag(30)
            }
            .accessibilityIdentifier("trace_settings_keep")
        } footer: {
            Text(trace.settings.isSession
                ? "Only in memory: nothing is written or sent to your Mac. What was kept before is deleted."
                : "On this iPhone and your paired Mac, and in no backup. While Privacy Lock is on, all of it is hidden and nothing is noted or sent.")
        }
    }

    private var forgetSection: some View {
        Section {
            Button("Forget All Trace", role: .destructive) { isConfirmingForget = true }
                .accessibilityIdentifier("trace_settings_forget")
                .confirmationDialog("Forget All Trace?", isPresented: $isConfirmingForget, titleVisibility: .visible) {
                    Button("Forget All Trace", role: .destructive) { trace.forgetAll() }
                } message: {
                    Text("Activity and places are deleted from this iPhone, and from your Mac the next time it syncs. Named places stay.")
                }
        }
    }
}

/// Said once, before anything is noted.
private struct TraceExplainerView: View {
    let onTurnOn: () -> Void
    let onCancel: () -> Void

    private static let points: [(symbol: String, title: String, text: String)] = [
        ("macwindow.on.rectangle", "What Is Noted", "The app and document in front on your Mac, what you made on this iPhone, and with Places on, where you were by name."),
        ("eye.slash", "What Never Is", "Screenshots, what is on a screen, what you type, web addresses, and your position."),
        ("clock.arrow.circlepath", "How Long", "7 days. You can forget one line, an hour or all of it at any time."),
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Ambient Trace").font(.yap(24, .bold, relativeTo: .title2))
                    Text("A trace, not a recording.").font(.yap(16, relativeTo: .callout)).foregroundStyle(.secondary)
                }
                ForEach(Self.points, id: \.title) { point in
                    HStack(alignment: .top, spacing: 14) {
                        Image(systemName: point.symbol)
                            .font(.yap(17, relativeTo: .body, limit: 1.3))
                            .foregroundStyle(YapEditorialPalette.accent)
                            .frame(width: 28)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(point.title).font(.yap(15, .semibold, relativeTo: .subheadline))
                            Text(point.text).font(.yap(15, relativeTo: .subheadline)).foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(24)
        }
        .safeAreaInset(edge: .bottom) {
            HStack(spacing: 12) {
                Button("Not Now", action: onCancel).buttonStyle(YapMatteButtonStyle())
                Button("Turn On", action: onTurnOn)
                    .buttonStyle(YapMatteButtonStyle())
                    .accessibilityIdentifier("trace_explainer_turn_on")
            }
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity)
            .background(YapEditorialPalette.canvas)
        }
        .background(YapEditorialPalette.canvas)
    }
}
