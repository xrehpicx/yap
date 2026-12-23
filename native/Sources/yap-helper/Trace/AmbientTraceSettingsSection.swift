import AppKit
import SwiftUI

/// Settings → Ambient → Trace.
struct AmbientTraceSettingsSection: View {
    @ObservedObject var store: AppStore
    @ObservedObject var trace: AmbientTraceModel

    @State private var explaining = false
    @State private var confirmsForgetting = false
    @State private var naming = false

    init(store: AppStore) {
        self.store = store
        trace = store.trace
    }

    private var config: Config { store.config }
    private var isPortable: Bool { trace.identity?.deviceClass == .macPortable }

    private func binding<Value>(_ key: WritableKeyPath<Config, Value>) -> Binding<Value> {
        Binding(get: { store.config[keyPath: key] }, set: { value in store.updateConfig { $0[keyPath: key] = value } })
    }

    var body: some View {
        Section {
            Toggle(isOn: Binding(
                get: { config.traceEnabled },
                set: { on in if on { explaining = true } else { store.updateConfig { $0.traceEnabled = false } } }
            )) {
                Text("Ambient Trace")
                Text("Notes which app and document you were in, so a moment can say what was going on around it. A trace, not a recording.")
            }
            .sheet(isPresented: $explaining) {
                AmbientTraceExplainer(
                    onTurnOn: {
                        explaining = false
                        store.updateConfig { $0.traceEnabled = true }
                    },
                    onCancel: { explaining = false })
            }
            if trace.snapshot.cannotLock {
                LabeledContent {
                    Button("Try Again") { trace.lockAgain() }
                        .buttonStyle(MatteButtonStyle())
                        .disabled(trace.isUnlocking)
                } label: {
                    Text("Trace could not be locked")
                    Text("Your Ambient moments are set to lock with Touch ID, but some of Trace may still be unencrypted on this Mac. Nothing more is noted until it is locked.")
                }
            }
            if config.traceEnabled {
                activity
                places
                keeping
            }
        } header: {
            Text("Trace")
        } footer: {
            if let message = trace.message {
                Text(message).font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Mac Activity

    @ViewBuilder
    private var activity: some View {
        LabeledContent {
            HStack(spacing: 6) {
                if trace.isPaused {
                    Button("Resume") { trace.resume() }.buttonStyle(MatteButtonStyle())
                } else {
                    Menu("Pause") {
                        Button("15 minutes") { trace.pause(for: 15 * 60) }
                        Button("1 hour") { trace.pause(for: 60 * 60) }
                        Button("Until tomorrow") { trace.pauseUntilTomorrow() }
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }
            }
        } label: {
            Text("Mac activity")
            Text(trace.statusLine)
        }
        Picker(selection: binding(\.traceTopics)) {
            Text("Titles and topics").tag(true)
            Text("Strict: titles only").tag(false)
        } label: {
            Text("What is noted")
            Text(config.traceTopics
                ? "After 30 seconds, one to three words about what is on screen. The text is read once in memory, never the field you are typing in, and thrown away."
                : "App names and window titles. What is in a window is never read.")
        }
        Toggle(isOn: binding(\.traceWebsiteNames)) {
            Text("Website names")
            Text("Only the name, like github.com, and only in browsers whose private windows Yap can tell apart. There are none yet, so for now all that is noted of a browser, private window or not, is that it was in front.")
        }
        LabeledContent {
            Menu("Add App") {
                ForEach(Self.runningApps(besides: config.traceExcludedApps), id: \.id) { app in
                    Button(app.name) { trace.excludeApp(app.id) }
                }
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        } label: {
            Text("Excluded apps")
            Text("Never noted. Password managers, apps left out of Ambient and password fields never are either.")
        }
        ForEach(config.traceExcludedApps, id: \.self) { id in
            excluded(Self.appName(id)) { store.updateConfig { $0.traceExcludedApps.removeAll { $0 == id } } }
        }
        ForEach(config.traceExcludedHosts, id: \.self) { host in
            excluded(host) { store.updateConfig { $0.traceExcludedHosts.removeAll { $0 == host } } }
        }
    }

    private func excluded(_ name: String, onRemove: @escaping () -> Void) -> some View {
        LabeledContent {
            Button("Remove", action: onRemove).buttonStyle(MatteButtonStyle())
        } label: {
            Text(name).lineLimit(1)
        }
    }

    private static func appName(_ id: String) -> String {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return id }
        return url.deletingPathExtension().lastPathComponent
    }

    private static func runningApps(besides excluded: [String]) -> [(id: String, name: String)] {
        NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }.compactMap { app in
            guard let id = app.bundleIdentifier, let name = app.localizedName, !excluded.contains(id),
                  id != Bundle.main.bundleIdentifier else { return nil }
            return (id, name)
        }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    // MARK: Places

    @ViewBuilder
    private var places: some View {
        if isPortable {
            Toggle(isOn: binding(\.tracePlaces)) {
                Text("Places")
                Text("Checks once where this Mac is when it wakes or changes networks, and keeps only the name of the place. Never a position.")
            }
            if config.tracePlaces {
                Toggle(isOn: binding(\.traceNeighborhoodNames)) {
                    Text("Neighbourhood names")
                    Text("For places you have not named. Sends Apple Maps a position blurred to about a kilometre.")
                }
                LabeledContent {
                    Button("Name Where I Am Now") { naming = true }
                        .buttonStyle(MatteButtonStyle())
                        .popover(isPresented: $naming, arrowEdge: .bottom) {
                            AmbientTracePlaceEditor(title: "Name Where I Am Now") { place in
                                naming = false
                                trace.nameHere(place)
                            }
                        }
                } label: {
                    Text("Named places")
                    Text("A place is named by being there. There is no map and no address to look up.")
                }
            }
        } else {
            LabeledContent {
                TextField("", text: binding(\.traceDeskLabel), prompt: Text("Desk"))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 140)
                    .labelsHidden()
            } label: {
                Text("This Mac’s desk")
                Text("What to call where this Mac stands. It does not move, so it never asks where it is.")
            }
        }
        if trace.snapshot.placesLocked {
            LabeledContent {
                Button("Unlock…") { trace.unlockPlaces() }
                    .buttonStyle(MatteButtonStyle())
                    .disabled(trace.isUnlocking)
            } label: {
                Text("Your places are locked")
                Text("With your Ambient moments, by Touch ID. Never Record and Pause Ambient Here still count.")
            }
        } else if config.ambientEncryptWithSecureEnclave, !trace.snapshot.places.isEmpty {
            LabeledContent {
                Button("Lock") { trace.relock() }.buttonStyle(MatteButtonStyle())
            } label: {
                Text("Your places are unlocked")
            }
            .onDisappear { trace.relock() }
        }
        ForEach(trace.snapshot.places) { place in
            AmbientTracePlaceRow(place: place, trace: trace, canMove: isPortable && config.tracePlaces)
        }
    }

    // MARK: Keeping

    @ViewBuilder
    private var keeping: some View {
        if config.phoneSyncEnabled {
            Toggle(isOn: binding(\.tracePhoneEvents)) {
                Text("iPhone events")
                Text("Snaps, scans, dictations and meetings from a paired iPhone: what kind and when, never what is in them.")
            }
        }
        Picker(selection: binding(\.traceRetentionDays)) {
            Text("Until Yap quits").tag(0)
            Text("7 days").tag(7)
            Text("30 days").tag(30)
        } label: {
            Text("Keep for")
            Text(config.traceRetentionDays == 0
                ? "Only in memory. Nothing is written to disk or sent to an iPhone, and what was kept before is deleted."
                : config.ambientEncryptWithSecureEnclave
                    ? "Locked with Touch ID, like your Ambient moments."
                    : "On this Mac, and on an iPhone you paired.")
        }
        Toggle(isOn: binding(\.traceShowInAll)) {
            Text("Show in All")
            Text("One card for each hour among the day’s moments. Activity has a list of its own either way.")
        }
        LabeledContent {
            Button("Forget All Trace…") { confirmsForgetting = true }
                .buttonStyle(MatteButtonStyle())
                .confirmationDialog("Forget all trace?", isPresented: $confirmsForgetting) {
                    Button("Forget All Trace", role: .destructive) { trace.forgetAll() }
                } message: {
                    Text("Activity and places are deleted from this Mac, and from a paired iPhone the next time it syncs. Named places stay.")
                }
        } label: {
            Text("Forget")
        }
    }
}

/// Said once, before anything is noted.
struct AmbientTraceExplainer: View {
    let onTurnOn: () -> Void
    let onCancel: () -> Void

    private static let points: [(symbol: String, title: String, text: String)] = [
        ("macwindow.on.rectangle", "What is noted", "The app in front, the name of the document or window, and for how long."),
        ("eye.slash", "What never is", "Screenshots, what is on screen, what you type, your clipboard, web addresses, and where you are as a position."),
        ("lock.shield", "What is left out", "Password managers, password fields and any app you exclude. Of a browser, only that it was in front, never the page."),
        ("clock.arrow.circlepath", "How long", "7 days, on this Mac. You can forget one line, one hour or all of it at any time."),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Ambient Trace").font(.system(size: 18, weight: .bold))
                Text("A trace, not a recording.").font(.system(size: 13)).foregroundStyle(.secondary)
            }
            ForEach(Self.points, id: \.title) { point in
                HStack(alignment: .top, spacing: 11) {
                    Image(systemName: point.symbol).font(.system(size: 14)).foregroundStyle(Palette.accent).frame(width: 22)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(point.title).font(.system(size: 12.5, weight: .semibold))
                        Text(point.text).font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            HStack {
                Spacer()
                Button("Not Now", action: onCancel).buttonStyle(MatteButtonStyle()).keyboardShortcut(.cancelAction)
                Button("Turn On", action: onTurnOn).buttonStyle(MatteButtonStyle(prominent: true)).keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 400)
    }
}

private extension AmbientTracePlaceName.Policy {
    var title: String {
        switch self {
        case .record: return "Record"
        case .never: return "Never Record"
        case .pause: return "Pause Ambient Here"
        }
    }
}

private struct AmbientTracePlaceRow: View {
    let place: AmbientTracePlaceName
    let trace: AmbientTraceModel
    let canMove: Bool
    @State private var editing = false
    @State private var confirmsDeleting = false

    var body: some View {
        LabeledContent {
            Menu {
                Picker("When I’m Here", selection: Binding(get: { place.policy }, set: { policy in
                    var next = place
                    next.policy = policy
                    trace.savePlace(next)
                })) {
                    ForEach(AmbientTracePlaceName.Policy.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.inline)
                Divider()
                Button("Rename…") { editing = true }
                if canMove { Button("Update to Where I Am Now") { trace.nameHere(place) } }
                Button("Delete…", role: .destructive) { confirmsDeleting = true }
            } label: {
                Text(place.policy.title)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        } label: {
            Label(place.label, systemImage: place.symbol).lineLimit(1)
        }
        .popover(isPresented: $editing, arrowEdge: .bottom) {
            AmbientTracePlaceEditor(title: "Rename Place", place: place) { next in
                editing = false
                trace.savePlace(next)
            }
        }
        .confirmationDialog("Delete this place?", isPresented: $confirmsDeleting) {
            Button("Delete Place", role: .destructive) { trace.deletePlace(place, forgettingStays: false) }
            Button("Delete and Forget Past Visits", role: .destructive) { trace.deletePlace(place, forgettingStays: true) }
        }
    }
}

struct AmbientTracePlaceEditor: View {
    let title: String
    let onSave: (AmbientTracePlaceName) -> Void
    private let place: AmbientTracePlaceName?
    @State private var label: String
    @State private var symbol: String

    static let symbols = ["house", "building.2", "cup.and.saucer", "dumbbell", "book", "fork.knife", "airplane", "mappin.and.ellipse"]

    init(title: String, place: AmbientTracePlaceName? = nil, onSave: @escaping (AmbientTracePlaceName) -> Void) {
        self.title = title
        self.place = place
        self.onSave = onSave
        _label = State(initialValue: place?.label ?? "")
        _symbol = State(initialValue: place?.symbol ?? "mappin.and.ellipse")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.system(size: 12.5, weight: .semibold))
            TextField("Office", text: $label).textFieldStyle(.roundedBorder).onSubmit(save)
            HStack(spacing: 2) {
                ForEach(Self.symbols, id: \.self) { name in
                    AmbientLedgerIconButton(symbol: name, label: name, active: symbol == name, size: 24) { symbol = name }
                }
            }
            HStack {
                Spacer()
                Button("Save", action: save)
                    .buttonStyle(MatteButtonStyle(prominent: true))
                    .disabled(AmbientTraceSanitizer.label(label) == nil)
            }
        }
        .padding(14)
        .frame(width: 230)
    }

    private func save() {
        guard let clean = AmbientTraceSanitizer.label(label) else { return }
        var next = place ?? AmbientTracePlaceName(label: clean, rev: Date().timeIntervalSince1970)
        next.label = clean
        next.symbol = symbol
        onSave(next)
    }
}
