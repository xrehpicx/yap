package com.yapdictate.android.speech

import com.yapdictate.android.core.YapSettings

/** Who may read what the microphone hears, when it isn't the paired Mac. */
enum class SpeechRoute {
    /** Android's on-device recognizer. The audio stays on this phone. */
    OnDevice,
    /** The phone's default recognizer, which may stream the audio to Google. */
    Cloud,
    /** Nobody: there's no recognizer here that is known to keep the audio on the phone. */
    Refused,
}

/** What to do after a recognizer let us down. */
enum class SpeechRecovery { SwitchToCloud, TryAgain, GiveUp }

/** Why on-device recognition couldn't do it. */
enum class LocalSpeechProblem(val lasting: Boolean) {
    /** There's no on-device recognizer, or it can't be opened. */
    Unavailable(true),
    /** There is one, but not for this language yet. */
    LanguageMissing(true),
    Busy(false),
    Failed(false),
}

/**
 * The one place that decides whether speech may leave the phone. Every surface that listens (the
 * app, the keyboard, Quick Dictate, Catch-Up, the Haptics Lab) goes through it, and the default is
 * no: without [allowCloud] there is no road to [SpeechRoute.Cloud], whatever has gone wrong.
 */
data class SpeechPolicy(
    val preferOnDevice: Boolean = true,
    /** You've said audio may go to Google, and the field you're in doesn't forbid it. */
    val allowCloud: Boolean = false,
    /** A password or incognito field: the setting doesn't count here. */
    val privateField: Boolean = false,
) {
    fun route(onDeviceUsable: Boolean, onDeviceGaveUp: Boolean = false): SpeechRoute = when {
        !allowCloud -> if (onDeviceUsable) SpeechRoute.OnDevice else SpeechRoute.Refused
        preferOnDevice && onDeviceUsable && !onDeviceGaveUp -> SpeechRoute.OnDevice
        else -> SpeechRoute.Cloud
    }

    /**
     * This policy for a dictation that began under [start]. Consent can be taken back while you
     * speak, but never given: what was said before is still in the recording, and a recovery would
     * send that along. So a dictation that began in private stays private to its last word.
     */
    fun within(start: SpeechPolicy) = copy(
        allowCloud = allowCloud && start.allowCloud,
        privateField = privateField || start.privateField,
    )

    /**
     * @param route the recognizer that failed
     * @param problem what was wrong with it, or null if it was the microphone
     * @param triedAgain it has been replaced by a fresh one already
     */
    fun afterFailure(route: SpeechRoute, problem: LocalSpeechProblem?, triedAgain: Boolean): SpeechRecovery = when {
        route == SpeechRoute.OnDevice && allowCloud -> SpeechRecovery.SwitchToCloud
        route == SpeechRoute.Refused -> SpeechRecovery.GiveUp
        // A new one won't have the language either, and opening more of them makes a busy service busier.
        route == SpeechRoute.OnDevice && (problem?.lasting == true || problem == LocalSpeechProblem.Busy) -> SpeechRecovery.GiveUp
        triedAgain -> SpeechRecovery.GiveUp
        else -> SpeechRecovery.TryAgain
    }

    /** What to tell someone whose dictation stopped because it wasn't allowed to leave the phone. */
    fun explain(problem: LocalSpeechProblem, macCanHelp: Boolean): String {
        val what = when (problem) {
            LocalSpeechProblem.Unavailable -> "Offline speech isn't available on this phone"
            LocalSpeechProblem.LanguageMissing -> "Your language isn't downloaded for offline speech"
            LocalSpeechProblem.Busy -> "Offline speech is busy"
            LocalSpeechProblem.Failed -> "Offline speech stopped working"
        }
        val ways = buildList {
            if (problem.lasting) add("get offline speech in Yap Settings → On-device AI & Voices") else add("try again in a moment")
            if (macCanHelp) add("pair your Mac")
            if (!privateField) add("allow cloud recognition in Dictation & Formatting")
        }
        val stopped = if (privateField) "Yap never uses the cloud in a private field" else "Yap didn't send your voice to the cloud"
        val list = if (ways.size < 2) ways.joinToString() else ways.dropLast(1).joinToString(", ") + ", or " + ways.last()
        return "$what. $stopped. ${list.replaceFirstChar { it.uppercase() }}."
    }

    companion object {
        fun of(settings: YapSettings, privateField: Boolean = false) = SpeechPolicy(
            preferOnDevice = settings.preferOnDeviceRecognition,
            allowCloud = settings.allowCloudRecognition && !privateField,
            privateField = privateField,
        )
    }
}
