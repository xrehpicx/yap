package com.yapdictate.android.ime

import android.content.ClipDescription
import android.content.ClipboardManager
import android.content.Context
import android.os.Build
import com.yapdictate.android.core.YapRepository
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

/**
 * Watches the system clipboard for recent copies and surfaces a one-tap paste pill inside
 * the Yap keyboard toolbar (automatically hiding sensitive/password clips and auto-detecting OTPs).
 *
 * The pill is only ever in memory, and gone after three minutes. What goes into clipboard history,
 * and for how long, is a separate matter: [YapRepository.recordClipboard] turns away codes, card
 * numbers and passwords, and nothing gets that far that an app marked as sensitive.
 *
 * Nothing is read at all until the keyboard has been told about a field: see [ClipIntake].
 */
class YapClipboardMonitor(
    context: Context,
    private val repository: YapRepository,
) {
    private val cm = context.applicationContext.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
    private val intake = ClipIntake { text, copiedAt -> repository.recordClipboard(text, copiedAt) }

    private val _fresh = MutableStateFlow<FreshClip?>(null)
    val fresh: StateFlow<FreshClip?> = _fresh.asStateFlow()

    private val listener = ClipboardManager.OnPrimaryClipChangedListener {
        refreshFromSystem(isNewEvent = true)
    }

    fun start() {
        runCatching { cm.addPrimaryClipChangedListener(listener) }
        refreshFromSystem(isNewEvent = false)
    }

    /**
     * The keyboard is in this field now. It stays the measure after the keyboard has gone, so what
     * you copy from an incognito page after typing in it isn't kept either.
     */
    fun entered(inputType: Int, imeOptions: Int) = intake.entered(inputType, imeOptions)

    /** Re-check current clipboard (Android only lets the active IME or foreground app read it). */
    fun refreshFromSystem(isNewEvent: Boolean = false) {
        repository.purgeClipboard()
        if (intake.context == ClipContext.Unknown) return
        val clip = runCatching { cm.primaryClip }.getOrNull() ?: return
        if (clip.itemCount <= 0) return
        val now = System.currentTimeMillis()
        _fresh.value = intake.take(
            raw = clip.getItemAt(0)?.text?.toString(),
            sensitive = isSensitive(clip.description),
            // After a restart everything looks new, so go by when it was really copied.
            copiedAt = clip.description?.timestamp?.takeIf { it in 1..now } ?: now,
            now = now,
            copiedNow = isNewEvent,
            shown = _fresh.value,
        )
    }

    fun consumeFresh() {
        _fresh.value = null
    }

    fun activeFreshClip(): FreshClip? {
        val cur = _fresh.value ?: return null
        if (!ClipIntake.isFresh(cur.capturedAtMillis, System.currentTimeMillis())) {
            _fresh.value = null
            return null
        }
        return cur
    }

    private fun isSensitive(desc: ClipDescription?): Boolean {
        if (desc == null) return false
        return if (Build.VERSION.SDK_INT >= 33) {
            desc.extras?.getBoolean(ClipDescription.EXTRA_IS_SENSITIVE, false) == true
        } else {
            desc.extras?.getBoolean("android.content.extra.IS_SENSITIVE", false) == true
        }
    }
}
