import SwiftUI
import YapCore

/// The places that have a name. One is named by being there: there is no map and no search, so an
/// address is never typed or kept.
struct TracePlacesView: View {
    @EnvironmentObject private var model: YapAppModel
    @ObservedObject private var trace = YapTraceService.shared
    @State private var editing: Editing?
    @State private var deleting: YapTracePlaceName?

    private enum Editing: Identifiable {
        case new
        case place(YapTracePlaceName)

        var id: String {
            switch self {
            case .new: return "new"
            case .place(let place): return place.id
            }
        }
    }

    var body: some View {
        Form {
            if model.settings.privacyLockEnabled {
                // Where somebody lives and works is what the lock is for.
                Section {
                    Label("Hidden by Privacy Lock", systemImage: "lock.fill").foregroundStyle(.secondary)
                }
            } else {
                unlocked
            }
        }
        .yapSettingsPage()
        .navigationTitle("Named Places")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: model.settings.privacyLockEnabled) { _, isLocked in
            if isLocked { (editing, deleting) = (nil, nil) }
        }
        .sheet(item: $editing) { editing in
            switch editing {
            case .new:
                TracePlaceEditor(title: "Name Where I Am Now", place: nil) { trace.nameHere($0) }
            case .place(let place):
                TracePlaceEditor(title: "Edit Place", place: place) { trace.savePlace($0) }
            }
        }
        .confirmationDialog(
            "Delete This Place?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
            titleVisibility: .visible, presenting: deleting
        ) { place in
            Button("Delete Place", role: .destructive) { trace.deletePlace(place, forgettingStays: false) }
            Button("Delete and Forget Past Visits", role: .destructive) { trace.deletePlace(place, forgettingStays: true) }
        }
    }

    @ViewBuilder
    private var unlocked: some View {
        Section {
            Button {
                editing = .new
            } label: {
                HStack {
                    Label("Name Where I Am Now", systemImage: "mappin.and.ellipse")
                    if trace.isNaming {
                        Spacer()
                        ProgressView()
                    }
                }
            }
            .disabled(trace.isNaming || trace.access == .denied || trace.access == .notAsked)
            .accessibilityIdentifier("trace_places_name_here")
        } footer: {
            Text(trace.message ?? "A place is named by being there. Yap keeps a code only this iPhone can read to know it again, and no address or position.")
        }
        if !trace.places.isEmpty {
            Section {
                ForEach(trace.places) { place in
                    Button { editing = .place(place) } label: {
                        LabeledContent {
                            Text(place.policy.title)
                        } label: {
                            Label(place.label, systemImage: place.symbol).foregroundStyle(YapEditorialPalette.ink)
                        }
                    }
                    .swipeActions {
                        Button("Delete", role: .destructive) { deleting = place }
                            .tint(.red)
                        Button("Move Here") { trace.nameHere(place) }.tint(.gray)
                    }
                    .contextMenu {
                        Button { trace.nameHere(place) } label: { Label("Update to Where I Am Now", systemImage: "location") }
                        Button(role: .destructive) { deleting = place } label: { Label("Delete", systemImage: "trash") }
                    }
                }
            } footer: {
                Text("Never Record leaves nothing at all of a visit. Pause Ambient ends Ambient Listening when you arrive; it is back when you open Yap after leaving.")
            }
        }
    }
}

private extension YapTracePlaceName.Policy {
    var title: String {
        switch self {
        case .record: return "Record"
        case .never: return "Never Record"
        case .pause: return "Pause Ambient"
        }
    }
}

private struct TracePlaceEditor: View {
    let title: String
    let place: YapTracePlaceName?
    let onSave: (YapTracePlaceName) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var label: String
    @State private var symbol: String
    @State private var policy: YapTracePlaceName.Policy

    private static let symbols: [(name: String, label: String)] = [
        ("house", "House"), ("building.2", "Office"), ("cup.and.saucer", "Café"), ("dumbbell", "Gym"), ("book", "Library"),
        ("fork.knife", "Restaurant"), ("airplane", "Airport"), ("mappin.and.ellipse", "Pin"),
    ]

    init(title: String, place: YapTracePlaceName?, onSave: @escaping (YapTracePlaceName) -> Void) {
        self.title = title
        self.place = place
        self.onSave = onSave
        _label = State(initialValue: place?.label ?? "")
        _symbol = State(initialValue: place?.symbol ?? YapTraceSanitizer.defaultSymbol)
        _policy = State(initialValue: place?.policy ?? .record)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Office", text: $label).accessibilityIdentifier("trace_place_label")
                    Picker("Symbol", selection: $symbol) {
                        ForEach(Self.symbols, id: \.name) { Label($0.label, systemImage: $0.name).tag($0.name) }
                    }
                }
                Section {
                    Picker("When I’m Here", selection: $policy) {
                        ForEach(YapTracePlaceName.Policy.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.inline)
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        guard let clean = YapTraceSanitizer.label(label) else { return }
                        var next = place ?? YapTracePlaceName(label: clean, rev: Date().timeIntervalSince1970)
                        next.label = clean
                        next.symbol = symbol
                        next.policy = policy
                        onSave(next)
                        dismiss()
                    }
                    .disabled(YapTraceSanitizer.label(label) == nil)
                    .accessibilityIdentifier("trace_place_save")
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
