import SwiftUI

struct YapRootView: View {
    @EnvironmentObject private var model: YapAppModel
    @State private var isShowingOnboarding = false
    @Environment(\.scenePhase) private var scenePhase

    /// A tab stays alive once it has been looked at. What moves in it stands still while
    /// another tab is showing, and everything does while Yap is in the background.
    private func isHidden(_ tab: YapTab) -> Bool {
        scenePhase == .background || model.selectedTab != tab
    }

    var body: some View {
        // Four tabs, Ambient first: it is where Yap opens. Dictation is the second half of
        // the Meetings tab, and the keyboard's page is in Settings, where its sandbox can
        // take the whole screen.
        TabView(selection: $model.selectedTab) {
            AmbientTabView()
                .yapSuspendsMotion(isHidden(.ambient))
                .tint(YapTheme.control)
                .tabItem {
                    Label("Ambient", systemImage: "waveform")
                }
                .tag(YapTab.ambient)

            MeetingsTabView()
                .yapSuspendsMotion(isHidden(.meetings))
                .tint(YapTheme.control)
                .tabItem {
                    Label("Meetings", systemImage: "person.2.wave.2")
                }
                .tag(YapTab.meetings)

            VibesTabView()
                .yapSuspendsMotion(isHidden(.vibes))
                .tint(YapTheme.control)
                .tabItem {
                    Label("Vibes", systemImage: "sparkles")
                }
                .tag(YapTab.vibes)

            SettingsTabView()
                .yapSuspendsMotion(isHidden(.settings))
                .tint(YapTheme.control)
                .tabItem {
                    Label("Settings", systemImage: "gearshape")
                }
                .tag(YapTab.settings)
        }
        // Under a page that covers the screen.
        .yapSuspendsMotion(model.quickDictate != nil || isShowingOnboarding)
        // What the Meetings and Ambient tabs list, built once for both.
        .environmentObject(model.library)
        // The tab bar is the one place the brand orange shows as a tint: it marks the
        // selected tab. Each tab's content is tinted neutral above.
        .tint(YapTheme.accent)
        .toggleStyle(YapSwitchStyle())
        .fullScreenCover(isPresented: Binding(
            get: { model.quickDictate != nil },
            set: { presented in
                if !presented {
                    model.dismissQuickDictate()
                }
            }
        )) {
            QuickDictateView()
                .environmentObject(model)
                .environmentObject(model.sync)
                .tint(YapTheme.control)
                .toggleStyle(YapSwitchStyle())
        }
        // The setup guide, until it has been answered: finished, or left with Skip. That
        // takes in someone who was already using Yap when the guide arrived, and has never
        // been through it. Skip is how they say they don't need it, and it is not shown
        // at launch again.
        //
        // "Auto-Start on App Open" waits for the guide: it is asked once the guide is off
        // the screen, finished or skipped, and not before. Someone who updates with the
        // switch on gets the guide first and Ambient Listening after it. Asking is safe to
        // repeat: it starts nothing that is already on, and only once per launch.
        .fullScreenCover(isPresented: $isShowingOnboarding, onDismiss: {
            model.startAmbientAtLaunchIfAsked()
        }) {
            OnboardingFlowView()
                .environmentObject(model)
                .environmentObject(model.sync)
        }
        .task {
            if model.store.shouldPresentOnboardingAtLaunch() {
                isShowingOnboarding = true
            } else {
                model.startAmbientAtLaunchIfAsked()
            }
        }
        // Yap's camera, wherever it was asked for.
        .modifier(YapCameraCaptureHost())
    }
}

/// The one primary action on a screen: a full-width capsule in the label color, so it reads
/// as the main button in Light and Dark without a colored fill.
struct YapPrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .foregroundStyle(Color(uiColor: .systemBackground))
            .frame(maxWidth: .infinity)
            .frame(height: 50)
            .background(Color(uiColor: .label), in: Capsule())
            .opacity(isEnabled ? (configuration.isPressed ? 0.7 : 1) : 0.35)
            .contentShape(Capsule())
    }
}

/// A secondary action beside it: the same capsule in a quiet system fill.
struct YapSecondaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.medium))
            .foregroundStyle(YapTheme.textPrimary)
            .frame(maxWidth: .infinity)
            .frame(height: 50)
            .background(Color(uiColor: .secondarySystemFill), in: Capsule())
            .opacity(configuration.isPressed ? 0.6 : 1)
            .contentShape(Capsule())
    }
}

/// A list-row label whose symbol stays neutral, so the accent color is left for things you can tap.
struct YapRowLabel: View {
    let title: String
    let systemImage: String

    init(_ title: String, systemImage: String) {
        self.title = title
        self.systemImage = systemImage
    }

    var body: some View {
        Label {
            Text(title)
        } icon: {
            Image(systemName: systemImage)
                .foregroundStyle(.secondary)
        }
    }
}

/// Switches keep the system green instead of picking up the app tint.
struct YapSwitchStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Toggle(isOn: configuration.$isOn) {
            configuration.label
        }
        .toggleStyle(.switch)
        .tint(YapTheme.success)
    }
}
