package com.yapdictate.android.service

import android.content.Context
import android.os.Build
import android.os.SystemClock
import android.os.VibrationAttributes
import android.os.VibrationEffect
import android.os.VibrationEffect.Composition.PRIMITIVE_CLICK
import android.os.VibrationEffect.Composition.PRIMITIVE_LOW_TICK
import android.os.VibrationEffect.Composition.PRIMITIVE_QUICK_FALL
import android.os.VibrationEffect.Composition.PRIMITIVE_QUICK_RISE
import android.os.VibrationEffect.Composition.PRIMITIVE_SLOW_RISE
import android.os.VibrationEffect.Composition.PRIMITIVE_SPIN
import android.os.VibrationEffect.Composition.PRIMITIVE_TICK
import android.os.Vibrator
import android.os.VibratorManager
import com.yapdictate.android.core.YapRepository

/** One step of a haptic pattern: a motor primitive, its strength, and the gap before it. */
private data class Step(val primitive: Int, val scale: Float, val delayMs: Int = 0)

/**
 * Yap's haptic vocabulary. The Pixel 9 Pro's actuator has no envelope/frequency control, but it
 * plays all eight primitives with precise scale and timing — so every moment gets its own
 * composed pattern instead of a generic buzz.
 */
enum class YapHaptic(val label: String, val feel: String, private vararg val steps: Step) {
    KEY_PRESS("Key press", "A crisp click on touch-down", Step(PRIMITIVE_CLICK, 0.7f)),
    KEY_REPEAT("Repeat", "Lighter tick for repeats", Step(PRIMITIVE_TICK, 0.5f)),
    MIC_LIVE(
        "Mic is live", "Lub-dub: the moment audio really starts flowing",
        Step(PRIMITIVE_CLICK, 0.9f), Step(PRIMITIVE_CLICK, 0.45f, 110),
    ),
    LIFT_OFF("Start talking", "A quick rise as the orb wakes up", Step(PRIMITIVE_QUICK_RISE, 0.8f)),
    SETTLE("Stop talking", "A soft fall as it lets go", Step(PRIMITIVE_QUICK_FALL, 0.6f)),
    LANDED(
        "Dictation landed", "Swell, then snap — your words are in",
        Step(PRIMITIVE_QUICK_RISE, 0.55f), Step(PRIMITIVE_CLICK, 1f),
    ),
    SPARKLE(
        "Gemini polish", "A decelerating sparkle cascade",
        Step(PRIMITIVE_TICK, 1f), Step(PRIMITIVE_TICK, 0.75f, 35), Step(PRIMITIVE_TICK, 0.55f, 45),
        Step(PRIMITIVE_TICK, 0.4f, 60), Step(PRIMITIVE_TICK, 0.25f, 80),
    ),
    SPIN("Tone rewrite", "A spin as the words turn over", Step(PRIMITIVE_SPIN, 0.7f), Step(PRIMITIVE_TICK, 0.6f, 20)),
    REVEAL(
        "Catch-Up ready", "Slow anticipation, then the reveal",
        Step(PRIMITIVE_SLOW_RISE, 0.45f), Step(PRIMITIVE_CLICK, 0.85f),
    ),
    AUTOCORRECT("Autocorrect", "Tk-tk: a word was fixed", Step(PRIMITIVE_TICK, 0.7f), Step(PRIMITIVE_TICK, 0.7f, 50)),
    UNDO("Undo", "A soft fall back to what you typed", Step(PRIMITIVE_QUICK_FALL, 0.45f)),
    GLIDE_KEY("Glide texture", "A fine tick as your finger crosses each key", Step(PRIMITIVE_LOW_TICK, 0.45f)),
    DETENT("Cursor detent", "A light ratchet per character", Step(PRIMITIVE_TICK, 0.4f)),
    DETENT_MAJOR("Cursor every 5", "A heavier notch every five characters", Step(PRIMITIVE_CLICK, 0.75f)),
    THOCK("Word select", "Thock — a whole word grabbed", Step(PRIMITIVE_CLICK, 0.55f), Step(PRIMITIVE_LOW_TICK, 0.9f, 10)),
    CLUNK("Caps lock", "Clunk — it's locked", Step(PRIMITIVE_CLICK, 0.9f), Step(PRIMITIVE_LOW_TICK, 1f, 40)),
    WOBBLE(
        "Something's wrong", "A fading wobble",
        Step(PRIMITIVE_LOW_TICK, 1f), Step(PRIMITIVE_LOW_TICK, 0.75f, 70), Step(PRIMITIVE_LOW_TICK, 0.5f, 70),
    ),
    SYLLABLE("Feel your voice", "A tap on each syllable while you talk", Step(PRIMITIVE_CLICK, 0.75f));

    internal fun compose(strength: Float, extraScale: Float = 1f): VibrationEffect? {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return null
        val c = VibrationEffect.startComposition()
        for (s in steps) c.addPrimitive(s.primitive, (s.scale * strength * extraScale).coerceIn(0.05f, 1f), s.delayMs)
        return c.compose()
    }

    /** Patterns the lab lets you play on demand. */
    companion object {
        val showcase = listOf(MIC_LIVE, LANDED, SPARKLE, SPIN, REVEAL, AUTOCORRECT, UNDO, THOCK, CLUNK, WOBBLE)
    }
}

class YapHaptics(
    context: Context,
    private val repository: YapRepository
) {
    private val vibrator: Vibrator? = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
        (context.getSystemService(Context.VIBRATOR_MANAGER_SERVICE) as? VibratorManager)?.defaultVibrator
    } else {
        @Suppress("DEPRECATION")
        context.getSystemService(Context.VIBRATOR_SERVICE) as? Vibrator
    }
    private val hasVibrator: Boolean = vibrator?.hasVibrator() == true

    private val touchAttributes: VibrationAttributes? =
        if (Build.VERSION.SDK_INT >= 33) VibrationAttributes.createForUsage(VibrationAttributes.USAGE_TOUCH) else null

    // Precomposed effects, rebuilt only when the strength slider moves.
    private var cacheStrength = -1f
    private val cache = HashMap<YapHaptic, VibrationEffect?>()

    private val settings get() = repository.settings.value
    private fun enabled(): Boolean = hasVibrator && settings.hapticFeedbackEnabled

    private fun effect(h: YapHaptic): VibrationEffect? {
        val strength = settings.hapticStrength
        if (strength != cacheStrength) {
            cache.clear()
            cacheStrength = strength
        }
        return cache.getOrPut(h) { h.compose(strength) }
    }

    private fun vibrate(effect: VibrationEffect?) {
        val v = vibrator ?: return
        val e = effect ?: VibrationEffect.createOneShot(12, 120)
        val attrs = touchAttributes
        if (attrs != null && Build.VERSION.SDK_INT >= 33) v.vibrate(e, attrs) else v.vibrate(e)
    }

    /** Play a named pattern (respects the on/off switch and strength). */
    fun play(h: YapHaptic) {
        if (enabled()) vibrate(effect(h))
    }

    // ---- named moments used around the app ----

    fun keyPress() = play(YapHaptic.KEY_PRESS)
    fun keyTick() = play(YapHaptic.KEY_REPEAT)
    fun lightClick() = play(YapHaptic.KEY_PRESS)
    fun startListening() = play(YapHaptic.LIFT_OFF)
    fun micLive() {
        play(YapHaptic.MIC_LIVE)
        // Let the whole lub-dub play before any syllable taps.
        voiceQuietUntil = SystemClock.uptimeMillis() + 300
    }
    fun dictationLanded() = play(YapHaptic.LANDED)
    fun errorPulse() = play(YapHaptic.WOBBLE)

    /** Space-bar cursor ratchet: light detents, a heavier notch every five characters. */
    fun cursorDetent(position: Int) = play(if (position % 5 == 0) YapHaptic.DETENT_MAJOR else YapHaptic.DETENT)

    // ---- feel your voice ----

    private var noiseFloor = 10f
    private var prevRms = -2f
    private var peakRms = -2f
    private var armed = true
    private var lastTapAt = 0L
    private var voiceQuietUntil = 0L

    fun resetVoice() {
        noiseFloor = 10f // first quiet samples pull it straight down to the room's level
        prevRms = -2f
        peakRms = -2f
        armed = true
    }

    /**
     * Syllable-onset detector on the raw mic level (dB, ~20 samples/s).
     *  - The noise floor follows the room: it drops fast and rises slowly, so steady background
     *    noise never counts as speech.
     *  - A tap fires on a sharp rise well above that floor (a syllable starting), scaled by how
     *    loud it is.
     *  - It re-arms at the dip between syllables (or after a long sustained vowel), and a 150 ms
     *    refractory window keeps the mic from hearing the motor and feeding back.
     */
    fun voiceRms(rms: Float) {
        if (!enabled() || !settings.voiceHaptics) return
        val now = SystemClock.uptimeMillis()
        noiseFloor += (rms - noiseFloor) * (if (rms < noiseFloor) 0.5f else 0.03f)
        val rise = rms - prevRms
        prevRms = rms
        if (!armed) {
            if (rms > peakRms) peakRms = rms
            if (rms < peakRms - 1.5f || now - lastTapAt > 450) armed = true
        }
        if (armed && now >= voiceQuietUntil && now - lastTapAt > 150 && rms > noiseFloor + 2.5f && rise > 0.6f) {
            armed = false
            peakRms = rms
            lastTapAt = now
            val loudness = ((rms - noiseFloor) / 7f).coerceIn(0.35f, 1f)
            vibrate(YapHaptic.SYLLABLE.compose(settings.hapticStrength, loudness))
        }
    }
}
