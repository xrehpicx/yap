import AVFoundation
import AVKit
import SwiftUI
import UIKit
import YapCore

// The microphone on a live deck: which one is in use and how loud it is, and one tap to use
// another. The tap opens iOS's own input picker (`AVInputPickerInteraction`, iOS 26 and later).
// Before that, and whenever iOS has no microphone to list, it opens Yap's own list.
//
// AVKit stays in the app: the keyboard and the other extensions do not link it for this.

/// `[mic] iPhone Microphone ▂▅▃`: on the live meeting, and with less of it on the Ambient console.
struct YapLiveMicButton: View {
    let deck: YapDeck
    /// Nothing is being taken in: paused, muted, or a call has the microphone.
    let isHeld: Bool
    var isMuted = false
    var showsName = true

    @ObservedObject private var route = YapLiveMicRoute.shared
    @State private var isShowingList = false
    @StateObject private var system = YapSystemMicPicker()

    var body: some View {
        Button(action: open) {
            HStack(spacing: 6) {
                Image(systemName: isMuted ? "mic.slash.fill" : (route.current?.symbolName ?? "mic"))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(isMuted ? YapDeckInk.amber : deck.ink2)
                if showsName {
                    YapDeckLegend(name, size: 13, color: deck.ink2, weight: .regular, fitted: true)
                }
                YapLiveMicLevel(color: deck.ink2, isHeld: isHeld)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(deck.ink3)
            }
            .frame(minHeight: 24)
            // A thumb gets 44 pt of it, and the row is no taller for that.
            .contentShape(Rectangle().inset(by: -10))
        }
        .buttonStyle(YapDeckPressStyle())
        .background(YapSystemMicPickerAnchor(picker: system))
        .onAppear { route.refresh() }
        .sheet(isPresented: $isShowingList) {
            YapLiveMicList(isHeld: isHeld, isMuted: isMuted)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel("Microphone")
        .accessibilityValue(isMuted ? "\(name), muted" : name)
        .accessibilityHint("Chooses another microphone")
        .accessibilityIdentifier("live_mic_button")
    }

    private var name: String {
        route.current?.displayName ?? "Microphone"
    }

    private func open() {
        YapHaptics.light()
        route.refresh()
        // With no session that records, iOS's picker would come up empty.
        if !route.inputs.isEmpty, system.present() {
            route.leaveChoiceToSystemPicker()
        } else {
            isShowingList = true
        }
    }
}

/// Five bars of the newest level. A view of its own, so that five readings a second redraw this
/// and not the deck.
private struct YapLiveMicLevel: View {
    let color: Color
    let isHeld: Bool

    @ObservedObject private var meter = YapDeckMeter.shared

    var body: some View {
        YapDeckLevelBars(
            levels: isHeld ? [] : meter.history.levels, color: color, barWidth: 2, gap: 2, accentCount: 1
        )
        .frame(width: 22, height: 14)
    }
}

// MARK: - iOS's Picker

/// Holds iOS's own picker for the button that opens it.
@MainActor
private final class YapSystemMicPicker: ObservableObject {
    fileprivate weak var anchor: UIView?
    /// An `AVInputPickerInteraction`, which only iOS 26 and later has.
    private var interaction: (any UIInteraction)?

    /// Shows it. `false` when this iOS has none, or there is nothing to show it from.
    func present() -> Bool {
        guard #available(iOS 26.0, *), let anchor, anchor.window != nil else { return false }
        let picker: AVInputPickerInteraction
        if let shown = interaction as? AVInputPickerInteraction, shown.view === anchor {
            picker = shown
        } else {
            picker = AVInputPickerInteraction(audioSession: .sharedInstance())
            anchor.addInteraction(picker)
            interaction = picker
        }
        guard !picker.isPresented else { return true }
        picker.present()
        return true
    }
}

/// The view that iOS's picker comes out of, behind the button.
private struct YapSystemMicPickerAnchor: UIViewRepresentable {
    let picker: YapSystemMicPicker

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        view.isAccessibilityElement = false
        picker.anchor = view
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        picker.anchor = view
    }
}

// MARK: - Yap's Own List

/// The microphones iOS has for Yap, the one in use, and how loud it is.
struct YapLiveMicList: View {
    let isHeld: Bool
    let isMuted: Bool

    @ObservedObject private var route = YapLiveMicRoute.shared
    @ObservedObject private var meter = YapDeckMeter.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 12) {
                        Image(systemName: isMuted ? "mic.slash.fill" : "mic.fill")
                            .foregroundStyle(isMuted ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                        YapDeckLevelBars(levels: isHeld ? [] : meter.history.levels, color: .primary)
                            .frame(height: 28)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Input level")
                    .accessibilityValue(isHeld ? status : "\(Int(meter.level * 100)) percent")
                } footer: {
                    if isHeld { Text(status) }
                }
                Section {
                    row(
                        title: "Automatic", detail: "iOS chooses", symbol: "wand.and.stars",
                        isPicked: route.pickedID == nil, id: "live_mic_automatic"
                    ) { route.select(nil) }
                    ForEach(route.inputs) { input in
                        row(
                            title: input.displayName,
                            detail: input.id == route.current?.id ? "\(input.kind.label) · In use" : input.kind.label,
                            symbol: input.symbolName, isPicked: route.pickedID == input.id,
                            id: "live_mic_input"
                        ) { route.select(input) }
                    }
                } header: {
                    Text("Microphone")
                } footer: {
                    Text(footer)
                }
            }
            .navigationTitle("Microphone")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .onAppear {
            YapDeckMeter.shared.watch()
            route.refresh()
        }
        .onDisappear { YapDeckMeter.shared.unwatch() }
        .accessibilityIdentifier("live_mic_list")
    }

    private var status: String {
        isMuted ? "Muted. Nothing is being recorded." : "Paused. Nothing is being recorded."
    }

    private var footer: String {
        if route.wasRefused { return "iOS couldn’t switch to that microphone. Yap is still on the one in use." }
        if route.inputs.isEmpty { return "No microphones to choose from right now." }
        return "The recording goes on while you switch."
    }

    private func row(
        title: String, detail: String, symbol: String, isPicked: Bool, id: String, action: @escaping () -> Void
    ) -> some View {
        Button {
            YapHaptics.light()
            action()
        } label: {
            HStack(spacing: 12) {
                Image(systemName: symbol)
                    .foregroundStyle(.secondary)
                    .frame(width: 26)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).foregroundStyle(.primary)
                    Text(detail).font(.footnote).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                if isPicked {
                    Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(.tint)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isPicked ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier(id)
    }
}
