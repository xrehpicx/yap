package com.yapdictate.android.ime

import android.text.InputType
import com.yapdictate.android.core.ClipSecrets

data class FreshClip(
    val text: String,
    /** The one-time code in the clip, if there is one. It's then all of the clip that's kept. */
    val otpCode: String? = null,
    val capturedAtMillis: Long = System.currentTimeMillis(),
) {
    val pasteValue: String get() = otpCode ?: text
    val displayPreview: String
        get() = otpCode ?: text.replace('\n', ' ').replace(Regex("\\s+"), " ").trim()
}

/** What is known about the field the keyboard was last in. */
enum class ClipContext {
    /** Yap has only just started. Until a field says otherwise, treat it as private. */
    Unknown,
    /** A password or incognito field, or one that wants nothing kept. */
    Private,
    Ordinary,
}

/** Decides what becomes of a copy: into history, onto the paste pill, or neither. */
class ClipIntake(private val record: (text: String, copiedAt: Long) -> Unit) {
    @Volatile var context = ClipContext.Unknown
        private set
    private var lastSeen: String? = null

    fun entered(inputType: Int, imeOptions: Int) {
        when {
            describeField(inputType, imeOptions).keepsNothing -> context = ClipContext.Private
            // Not a field at all, but the page around it, say: that tells nothing new.
            inputType == InputType.TYPE_NULL -> Unit
            else -> context = ClipContext.Ordinary
        }
    }

    /**
     * What the pill shows from now on, given what it [shown] until now.
     *
     * @param sensitive the app that copied it marked it so
     * @param copiedNow this is about a copy made this moment, not a look at what's there
     */
    fun take(raw: String?, sensitive: Boolean, copiedAt: Long, now: Long, copiedNow: Boolean, shown: FreshClip?): FreshClip? {
        // Not even noted as seen: the first field that's known will have it as new.
        if (context == ClipContext.Unknown || sensitive) return null
        val text = raw?.trim().orEmpty()
        if (text.isEmpty() || text.length > LONGEST) return shown
        if (text == lastSeen && !copiedNow) return shown?.takeIf { isFresh(it.capturedAtMillis, now) }
        lastSeen = text
        if (context == ClipContext.Ordinary) record(text, copiedAt)
        return if (isFresh(copiedAt, now)) pillFor(text, copiedAt) else null
    }

    companion object {
        const val FRESH_MS = 3 * 60_000L
        private const val LONGEST = 4_000

        fun isFresh(at: Long, now: Long) = now - at <= FRESH_MS

        /** A code is there to be typed in, so it's offered, on its own. No other secret is put on screen. */
        internal fun pillFor(text: String, copiedAt: Long): FreshClip? {
            val code = ClipSecrets.codeToOffer(text)
            return when {
                code != null -> FreshClip(code, code, copiedAt)
                ClipSecrets.isSecret(text) -> null
                else -> FreshClip(text, null, copiedAt)
            }
        }
    }
}
