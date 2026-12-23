package com.yapdictate.android.core

import kotlinx.serialization.Serializable
import java.util.UUID

@Serializable
enum class YapDictationSource(val wireValue: String, val displayLabel: String) {
    APP("app", "Yap"),
    KEYBOARD("keyboard", "Keyboard"),
    WIDGET("actionButton", "Widget"),
    TILE("actionButton", "Quick Tile"),
    MAC("mac", "Mac");

    companion object {
        fun fromWire(value: String): YapDictationSource = when (value.lowercase()) {
            "keyboard" -> KEYBOARD
            "actionbutton", "widget", "tile" -> WIDGET
            "mac" -> MAC
            else -> APP
        }
    }
}

@Serializable
enum class YapTurnSource(val wireValue: String, val displayLabel: String) {
    AMBIENT("ambient", "Ambient"),
    MEETING("meeting", "Meeting");

    companion object {
        fun fromWire(value: String): YapTurnSource =
            if (value.equals("meeting", ignoreCase = true)) MEETING else AMBIENT
    }
}

@Serializable
enum class YapSoundTag(val label: String) {
    DECISION("Decision"),
    ACTION_ITEM("Action"),
    QUESTION("Question"),
    FOCUS("Focus")
}

@Serializable
enum class YapCatchUpWindow(val minutes: Int, val shortLabel: String, val displayTitle: String) {
    FIVE(5, "5m", "5 min"),
    TEN(10, "10m", "10 min"),
    FIFTEEN(15, "15m", "15 min");

    val millis: Long get() = minutes * 60_000L
}

enum class YapThemeGroup(val label: String, val about: String) {
    ELECTRIC("Electric", "Colours that clash on purpose"),
    SOAKED("Soaked", "One colour floods the whole screen"),
    SOFTER("Softer", "Just as many colours, turned down a little"),
    ORIGINAL("Originals", "One colour each, and your wallpaper's"),
}

@Serializable
enum class YapThemeMode(val label: String, val group: YapThemeGroup = YapThemeGroup.ORIGINAL) {
    // Names are saved in settings, so they stay put; labels are free to change.
    YAP_ORANGE("Signature"),
    DYNAMIC("Wallpaper"),
    OCEAN("Ocean"),
    MINT("Mint"),
    GRAPE("Grape"),
    ROSE("Rose"),
    CITRUS("Citrus"),
    MONO("Mono"),

    NEON("Neon", YapThemeGroup.ELECTRIC),
    ACID("Acid", YapThemeGroup.ELECTRIC),
    ARCADE("Arcade", YapThemeGroup.ELECTRIC),
    VOLCANO("Volcano", YapThemeGroup.ELECTRIC),
    AURORA("Aurora", YapThemeGroup.ELECTRIC),
    MIAMI("Miami", YapThemeGroup.ELECTRIC),

    COBALT("Cobalt", YapThemeGroup.SOAKED),
    CHERRY("Cherry", YapThemeGroup.SOAKED),
    JUNGLE("Jungle", YapThemeGroup.SOAKED),
    ULTRAVIOLET("Ultraviolet", YapThemeGroup.SOAKED),
    TANGERINE("Tangerine", YapThemeGroup.SOAKED),
    LAGOON("Lagoon", YapThemeGroup.SOAKED),

    BUBBLEGUM("Bubblegum", YapThemeGroup.SOFTER),
    SUNSET("Sunset", YapThemeGroup.SOFTER),
    SUNFLOWER("Sunflower", YapThemeGroup.SOFTER),
    SHERBET("Sherbet", YapThemeGroup.SOFTER),
    PEACOCK("Peacock", YapThemeGroup.SOFTER),
    MATCHA("Matcha", YapThemeGroup.SOFTER),
}

@Serializable
enum class YapBrightness(val label: String) { SYSTEM("Auto"), LIGHT("Light"), DARK("Dark") }

/** Everything that decides Yap's colours. */
data class YapLook(
    val mode: YapThemeMode = YapThemeMode.DYNAMIC,
    val brightness: YapBrightness = YapBrightness.SYSTEM,
    val trueBlack: Boolean = false,
)

/** Which way the keyboard's top corners go. */
@Serializable
enum class KeyboardCurve(val label: String, val subtitle: String) {
    INWARD("Inward", "The keyboard's corners are rounded off"),
    OUTWARD("Outward", "The keyboard curves up around the app"),
}

@Serializable
enum class AdaptiveKeyMode(val label: String, val subtitle: String) {
    OFF("Off", "Uniform standard key widths"),
    HITBOX_ONLY("Smart hitboxes", "Invisible touch targets adapt to your thumbs"),
    ORGANIC("Organic sizing", "Keys subtly grow and shrink to fit your reach")
}

/** How long clipboard history holds on to what you copied. */
@Serializable
enum class ClipboardKeep(val label: String, val millis: Long) {
    NOTHING("Off", 0),
    HOUR("1 hour", 60 * 60_000L),
    DAY("24 hours", 24 * 60 * 60_000L),
    WEEK("7 days", 7 * 24 * 60 * 60_000L),
}

@Serializable
data class YapClipboardItem(
    val id: String = UUID.randomUUID().toString().uppercase(),
    val text: String,
    val createdAtMillis: Long = System.currentTimeMillis(),
    val pinned: Boolean = false,
)

@Serializable
data class YapDictationItem(
    val id: String = UUID.randomUUID().toString().uppercase(),
    val formattedText: String,
    val rawText: String = formattedText,
    val createdAtMillis: Long = System.currentTimeMillis(),
    val source: YapDictationSource = YapDictationSource.APP,
    val wordCount: Int = countWords(formattedText),
    /** True once Gemini Nano has proofread this dictation. */
    val polished: Boolean = false,
) {
    companion object {
        fun countWords(text: String): Int =
            text.trim().split(Regex("\\s+")).count { it.isNotBlank() }
    }
}

@Serializable
data class YapTranscriptTurn(
    val id: String = UUID.randomUUID().toString().uppercase(),
    val speaker: String = "You",
    val text: String,
    val timestampMillis: Long = System.currentTimeMillis(),
    val source: YapTurnSource = YapTurnSource.AMBIENT,
    val soundTags: List<YapSoundTag> = emptyList(),
    /** Stable id of the voice cluster this turn was attributed to (null = not diarized). */
    val speakerKey: String? = null,
)

@Serializable
data class YapMomentBookmark(
    val id: String = UUID.randomUUID().toString().uppercase(),
    val timestampMillis: Long = System.currentTimeMillis(),
    val offsetSeconds: Int = 0,
    val source: YapTurnSource = YapTurnSource.AMBIENT,
    val note: String = ""
) {
    val offsetLabel: String
        get() {
            val mins = offsetSeconds / 60
            val secs = offsetSeconds % 60
            return "%02d:%02d".format(mins, secs)
        }
}

@Serializable
data class YapVocabularyEntry(
    val id: String = UUID.randomUUID().toString().uppercase(),
    val spokenForm: String,
    val replacement: String,
    val updatedAtSeconds: Double = System.currentTimeMillis() / 1000.0,
    val isDeleted: Boolean = false
)

@Serializable
data class YapSnippet(
    val id: String = UUID.randomUUID().toString().uppercase(),
    val trigger: String,
    val expansion: String,
    val updatedAtSeconds: Double = System.currentTimeMillis() / 1000.0,
    val isDeleted: Boolean = false
)

@Serializable
data class YapFormattingConfig(
    val removeFillerWords: Boolean = true,
    val cleanSelfRepairs: Boolean = true,
    val smartPunctuation: Boolean = true,
    val autoCapitalize: Boolean = true
)

@Serializable
data class YapSettings(
    val formatting: YapFormattingConfig = YapFormattingConfig(),
    val defaultCatchUpWindow: YapCatchUpWindow = YapCatchUpWindow.TEN,
    val privacyLockEnabled: Boolean = false,
    val autoCopyDictations: Boolean = true,
    val autoSyncEnabled: Boolean = true,
    val autoPasteToMacEnabled: Boolean = true,
    /** Let the paired Mac's speech model read dictations when it's there and free. */
    val macDictation: Boolean = true,
    val preferOnDeviceRecognition: Boolean = true,
    /**
     * You've agreed that speech may go to the phone's default recognizer, which can send it to
     * Google. Off, nothing but on-device recognition and your own Mac ever hears you.
     */
    val allowCloudRecognition: Boolean = false,
    val hapticFeedbackEnabled: Boolean = true,
    /** 0.3–1.0 multiplier applied to every haptic pattern. */
    val hapticStrength: Float = 1f,
    /** Soft taps on each syllable while dictating. */
    val voiceHaptics: Boolean = true,
    val keyboardSuggestions: Boolean = true,
    val keyboardAutocorrect: Boolean = true,
    val keyboardGlideTyping: Boolean = true,
    val keyboardAdaptiveMode: AdaptiveKeyMode = AdaptiveKeyMode.ORGANIC,
    val keyboardCurve: KeyboardCurve = KeyboardCurve.INWARD,
    val keyboardKeyPreview: Boolean = true,
    val keyboardClipboardStrip: Boolean = true,
    val clipboardKeep: ClipboardKeep = ClipboardKeep.DAY,
    /** Pinned clips go when their time is up, like the rest. */
    val clipboardPinsExpire: Boolean = false,
    val aiPolishDictations: Boolean = true,
    val aiCatchUp: Boolean = true,
    /** Lift the phone to your ear to dictate; lower it to finish. */
    val raiseToTalk: Boolean = true,
    /** Turn the phone face down to pause listening; turn it back up to resume. */
    val flipToPause: Boolean = true,
    /** Use both microphones to tell speakers apart by direction. */
    val speakerDirection: Boolean = true,
    /** How you appear on another phone in a shared meeting. */
    val ownerName: String = "",
    val themeMode: YapThemeMode = YapThemeMode.DYNAMIC,
    val brightness: YapBrightness = YapBrightness.SYSTEM,
    /** Pure black backgrounds in dark themes, for AMOLED screens. */
    val trueBlack: Boolean = false,
    val macCompanionHost: String = "",
    val macCompanionPort: Int = 48391,
    val vocabulary: List<YapVocabularyEntry> = defaultVocabulary(),
    val snippets: List<YapSnippet> = defaultSnippets()
) {
    val look: YapLook get() = YapLook(themeMode, brightness, trueBlack)
    val activeVocabulary: List<YapVocabularyEntry> get() = vocabulary.filter { !it.isDeleted }
    val activeSnippets: List<YapSnippet> get() = snippets.filter { !it.isDeleted }

    companion object {
        fun defaultVocabulary(): List<YapVocabularyEntry> = listOf(
            YapVocabularyEntry(
                id = "DEFAULT-VOCAB-1",
                spokenForm = "yap",
                replacement = "Yap",
                updatedAtSeconds = 1_700_000_000.0
            ),
            YapVocabularyEntry(
                id = "DEFAULT-VOCAB-2",
                spokenForm = "parakeet",
                replacement = "Parakeet",
                updatedAtSeconds = 1_700_000_000.0
            ),
            YapVocabularyEntry(
                id = "DEFAULT-VOCAB-3",
                spokenForm = "tailscale",
                replacement = "Tailscale",
                updatedAtSeconds = 1_700_000_000.0
            )
        )

        fun defaultSnippets(): List<YapSnippet> = listOf(
            YapSnippet(
                id = "DEFAULT-SNIP-1",
                trigger = "on my way",
                expansion = "On my way — be there in 10 minutes!",
                updatedAtSeconds = 1_700_000_000.0
            ),
            YapSnippet(
                id = "DEFAULT-SNIP-2",
                trigger = "my calendar",
                expansion = "Let's grab 15 minutes this week — send me a slot that works for you.",
                updatedAtSeconds = 1_700_000_000.0
            )
        )
    }
}

@Serializable
data class YapSyncState(
    val deviceId: String = UUID.randomUUID().toString().uppercase(),
    val macName: String? = null,
    val host: String? = null,
    val port: Int = 48391,
    val token: String? = null,
    /** Names the pairing's key once the Mac has proved it encrypts: from then on, nothing else will do. */
    val sealedKey: String? = null,
    val lastSyncedAtSeconds: Double? = null,
    val lastErrorMessage: String? = null,
    val deletedDictationIds: List<String> = emptyList()
) {
    val isPaired: Boolean get() = !token.isNullOrBlank() && !host.isNullOrBlank()
    val isSealed: Boolean get() = isPaired && sealedKey != null
    val endpointDisplay: String get() = if (host.isNullOrBlank()) "" else "$host:$port"
}

data class YapCatchUpSummary(
    val window: YapCatchUpWindow,
    val generatedAtMillis: Long,
    val headline: String,
    val bullets: List<String>,
    val turnCount: Int,
    val speakerCount: Int,
    val speakers: List<String>,
    val timeSpanDescription: String,
    val engineDescription: String,
    val isPrivacyLocked: Boolean
) {
    val isEmpty: Boolean get() = bullets.isEmpty()

    val shareableText: String
        get() = buildString {
            appendLine(headline)
            bullets.forEach { appendLine("• $it") }
            append(timeSpanDescription)
        }
}
