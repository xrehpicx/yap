import Foundation

/// Pack 1, System Craft: Apple's on-device model as a bridge, the Services menu, lines dragged out
/// of a transcript, trackpad feedback, and Read Aloud in a Personal Voice.
final class SystemCraftPack: MacSystemPack {
    private let reader = PersonalVoiceReader()
    private var servicesProvider: MacServicesProvider?
    /// Read where the main thread is not, right when the model is asked.
    private let bridgeIsOn = PhoneSyncLiveFlag(false)

    func install(_ actions: MacSystemActions, config: Config) {
        let privacy = actions.privacy
        SystemLanguagePolisher.shared.open(SystemLanguagePolisher.systemClient()) { [bridgeIsOn] in
            guard bridgeIsOn.isOn else { return true }
            let now = privacy()
            return now.privacyLocked || now.macLocked
        }
        TranscriptGate.shared.open(privacy)
        reader.onActive = { isActive in
            actions.setReadBackActive(isActive)
            if isActive { actions.notify("person.wave.2.fill", "Reading in your Personal Voice", "Esc to stop") }
        }
        reader.onRefusal = { refusal in
            let message = refusal.message
            actions.notify("person.wave.2", message.title, message.detail)
        }
        let provider = MacServicesProvider(MacServices(actions))
        provider.register()
        servicesProvider = provider
        apply(config)
    }

    func configChanged(from old: Config, to new: Config) { apply(new) }

    private func apply(_ config: Config) {
        let craft = config.system.craft
        bridgeIsOn.set(craft.systemLanguageModel && !config.paused)
        TrackpadHaptics.shared.isEnabled = craft.trackpadFeedback
        reader.isEnabled = craft.personalVoiceReadBack
        servicesProvider?.services.isOff = config.paused
    }

    func dictationWillBegin(config: Config) {
        if config.localPolish, config.system.craft.systemLanguageModel { SystemLanguagePolisher.shared.prewarm() }
    }

    func readAloud(_ text: String) -> Bool { reader.read(text) }
    func stopSpeaking() -> Bool { reader.stop() }

    func shutdown() {
        reader.stop()
        servicesProvider?.unregister()
        servicesProvider = nil
        TranscriptGate.shared.close()
        SystemLanguagePolisher.shared.close()
        TrackpadHaptics.shared.isEnabled = false
    }
}
