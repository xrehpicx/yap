import SwiftUI
import YapCore

/// The icon of a Settings row: a symbol in a soft gray rounded square, the same for every
/// row. Never colored. The dot marks something not seen yet, and is the one place a row
/// shows the accent.
struct YapSettingsBadge: View {
    let systemImage: String
    var showUnreadDot: Bool = false

    var body: some View {
        ZStack(alignment: .topTrailing) {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color(uiColor: .tertiarySystemFill))
                .frame(width: 28, height: 28)
                .overlay {
                    Image(systemName: systemImage)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(YapTheme.textPrimary)
                }
            if showUnreadDot {
                Circle()
                    .fill(YapTheme.accent)
                    .frame(width: 8, height: 8)
                    .offset(x: 2, y: -2)
            }
        }
        .accessibilityHidden(true)
    }
}

/// What a row of the Settings hub shows: the badge, the name of the page, and a short word
/// on the right about how it is set.
struct YapSettingsRowLabel<Value: View>: View {
    let title: String
    let systemImage: String
    var showUnreadDot: Bool = false
    @ViewBuilder var value: Value

    var body: some View {
        LabeledContent {
            value
                .lineLimit(1)
                .monospacedDigit()
        } label: {
            Label {
                Text(title)
                    .foregroundStyle(YapTheme.textPrimary)
            } icon: {
                YapSettingsBadge(systemImage: systemImage, showUnreadDot: showUnreadDot)
            }
        }
    }
}

extension YapSettingsRowLabel where Value == Text {
    init(_ title: String, systemImage: String, value: String = "", showUnreadDot: Bool = false) {
        self.title = title
        self.systemImage = systemImage
        self.showUnreadDot = showUnreadDot
        self.value = Text(value)
    }
}

/// One row of the hub: a link to a page of Settings.
struct YapSettingsLink<Value: View>: View {
    let route: YapSettingsRoute
    let title: String
    let systemImage: String
    let identifier: String
    @ViewBuilder var value: Value

    var body: some View {
        NavigationLink(value: route) {
            YapSettingsRowLabel(title: title, systemImage: systemImage) {
                value
            }
        }
        .accessibilityIdentifier(identifier)
    }
}

extension YapSettingsLink where Value == Text {
    init(_ route: YapSettingsRoute, _ title: String, systemImage: String, value: String, identifier: String) {
        self.route = route
        self.title = title
        self.systemImage = systemImage
        self.identifier = identifier
        self.value = Text(value)
    }
}

/// A numbered step in a setup guide, the number in a neutral circle.
struct YapGuideStep: View {
    let number: Int
    let text: String

    var body: some View {
        Label {
            Text(text)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "\(number).circle")
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Step \(number). \(text)")
    }
}

extension YapAppModel {
    /// A switch bound to one of the settings, saved as it is flipped.
    func settingBinding(_ keyPath: WritableKeyPath<YapSettings, Bool>) -> Binding<Bool> {
        Binding(
            get: { self.settings[keyPath: keyPath] },
            set: { newValue in
                guard self.settings[keyPath: keyPath] != newValue else { return }
                self.settings[keyPath: keyPath] = newValue
                self.saveSettings()
            }
        )
    }

    /// A switch bound to one of Yap Keyboard's preferences, saved and sent to the keyboard
    /// as it is flipped.
    func keyboardBinding<Value: Equatable>(_ keyPath: WritableKeyPath<YapKeyboardPreferences, Value>) -> Binding<Value> {
        Binding(
            get: { self.keyboardPreferences[keyPath: keyPath] },
            set: { newValue in
                self.updateKeyboardPreferences { $0[keyPath: keyPath] = newValue }
            }
        )
    }
}

// MARK: - Sets, Presets and the Registry

/// What sets and presets add to the settings, read from the shared store once.
@MainActor
private enum YapSettingsTuningCache {
    private static var saved: YapSettingsTuning??

    static func tuning(in store: YapSharedStore) -> YapSettingsTuning? {
        if let saved { return saved }
        let loaded = store.loadSettingsTuning()
        saved = .some(loaded)
        return loaded
    }

    static func save(_ tuning: YapSettingsTuning, in store: YapSharedStore) {
        saved = .some(tuning)
        store.saveSettingsTuning(tuning)
    }
}

extension YapAppModel {
    /// Every setting as one value, which is what the catalog reads.
    var settingsState: YapSettingsState {
        YapSettingsState(
            settings: settings, keyboard: keyboardPreferences, tuning: YapSettingsTuningCache.tuning(in: store)
        )
    }

    /// Changes settings through `YapSettingsState`: a deck with what follows it, or a switch
    /// found by search. Each part is saved the way its own page saves it, so Privacy Lock and
    /// the alerts do everything they do from there.
    func changeSettings(_ change: (inout YapSettingsState) -> Void) {
        // First, or `next` would have in it what is replaced as its parts are saved.
        adoptStoredSettingsIfWaiting()
        let before = settingsState
        var next = before
        change(&next)
        guard next != before else { return }
        if next.tuning != before.tuning {
            objectWillChange.send()
            YapSettingsTuningCache.save(next.tuning, in: store)
        }
        setHardwareDeckStyle(next.settings.hardwareDeckStyle)
        // Only when it was switched: told that it is off, it goes off in every saved copy.
        if next.settings.privacyLockEnabled != before.settings.privacyLockEnabled {
            setPrivacyLockEnabled(next.settings.privacyLockEnabled)
        }
        setAmbientAlerts(next.settings.ambientAlerts)
        // Saving may have found the lock on. It is only switched above.
        next.settings.privacyLockEnabled = settings.privacyLockEnabled
        if settings != next.settings {
            settings = next.settings
            saveSettings()
        }
        updateKeyboardPreferences { $0 = next.keyboard }
    }
}

// MARK: - Motion

/// How Settings may move just now. Views read it here and pass nothing in, so none can leave out
/// Reduce Motion.
@propertyWrapper
struct YapSettingsMotionReader: DynamicProperty {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var wrappedValue: YapSettingsMotion { YapSettingsMotion(reduceMotion: reduceMotion) }
}

extension Animation {
    init(_ curve: YapSettingsMotion.Curve) {
        switch curve {
        case .standard: self = .default
        case .easeOut(let seconds): self = .easeOut(duration: seconds)
        case .snappy(let seconds): self = .snappy(duration: seconds)
        }
    }
}

/// Makes a change with the animation `YapSettingsMotion` gave for it. Without one nothing moves,
/// whatever animations the views in it ask for.
@MainActor
func withSettingsCurve(_ curve: YapSettingsMotion.Curve?, _ change: () -> Void) {
    var transaction = Transaction(animation: curve.map(Animation.init))
    transaction.disablesAnimations = curve == nil
    withTransaction(transaction, change)
}

// MARK: - Landing on a Row

private struct YapFocusedSettingRowKey: EnvironmentKey {
    static let defaultValue: String? = nil
}

extension EnvironmentValues {
    /// The row search just led to, for as long as it is lit.
    var yapFocusedSettingRow: String? {
        get { self[YapFocusedSettingRowKey.self] }
        set { self[YapFocusedSettingRowKey.self] = newValue }
    }
}

private struct YapSettingRowModifier: ViewModifier {
    let row: String
    @Environment(\.yapFocusedSettingRow) private var focusedRow

    func body(content: Content) -> some View {
        content
            .accessibilityIdentifier(row)
            .id(row)
            .listRowBackground(focusedRow == row ? YapFocusedRowBackground() : nil)
    }
}

/// The row's own background with a wash of the accent over it.
private struct YapFocusedRowBackground: View {
    var body: some View {
        Color(uiColor: .secondarySystemGroupedBackground)
            .overlay(YapTheme.accent.opacity(0.16))
    }
}

private struct YapSettingsPageModifier: ViewModifier {
    @Environment(\.yapFocusedSettingRow) private var focusedRow
    @YapSettingsMotionReader private var motion

    func body(content: Content) -> some View {
        ScrollViewReader { proxy in
            content
                .task(id: focusedRow) {
                    guard let focusedRow else { return }
                    try? await YapSettingsLanding.scroll(
                        to: focusedRow, motion: motion, sleep: { try await Task.sleep(for: $0) }
                    ) { row, curve in
                        withSettingsCurve(curve) { proxy.scrollTo(row, anchor: .center) }
                    }
                }
        }
    }
}

extension View {
    /// Names a row of Settings, for search to land on and for UI tests. The name is the row's in
    /// `YapSettingsCatalog.target(for:)`.
    func yapSettingRow(_ row: String) -> some View {
        modifier(YapSettingRowModifier(row: row))
    }

    /// Lets search scroll this page to one of its rows.
    func yapSettingsPage() -> some View {
        modifier(YapSettingsPageModifier())
    }
}

/// The finer points of a page, closed until asked for: "Fine-Tune", or "Fine-Tune · 2 changed".
/// Opens by itself when search leads to a row inside it.
struct YapFineTuneSection<Rows: View, Footer: View>: View {
    let page: YapSettingsPage
    @ViewBuilder var rows: Rows
    @ViewBuilder var footer: Footer

    @EnvironmentObject private var model: YapAppModel
    @Environment(\.yapFocusedSettingRow) private var focusedRow
    @YapSettingsMotionReader private var motion
    @State private var isExpanded = false

    /// A tap on the group opens it with an animation of its own, which Reduce Motion takes out.
    private var expansion: Binding<Bool> {
        guard motion.curve(for: .fineTune) == nil else { return $isExpanded }
        return Binding(
            get: { isExpanded },
            set: { newValue in
                withSettingsCurve(nil) { isExpanded = newValue }
            }
        )
    }

    var body: some View {
        Section {
            DisclosureGroup(isExpanded: expansion) {
                rows
            } label: {
                Text(YapSettingsCatalog.shown.fineTuneLabel(
                    for: page, in: model.settingsState, comparedTo: .defaults
                ))
                .monospacedDigit()
                .accessibilityIdentifier(page.fineTuneRow)
            }
            .id(page.fineTuneRow)
        } footer: {
            if isExpanded {
                footer
            }
        }
        .onChange(of: focusedRow, initial: true) { _, row in
            guard YapSettingsLanding.opensFineTune(of: page, for: row) else { return }
            expansion.wrappedValue = true
        }
    }
}

/// The app's version and build, as Settings shows them.
enum YapAppVersion {
    static var version: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—"
    }

    static var build: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "—"
    }

    /// "Yap 0.1.87 (8)".
    static var display: String {
        "Yap \(version) (\(build))"
    }
}
