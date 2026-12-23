package com.yapdictate.android.ime

import android.graphics.Paint
import android.graphics.Typeface
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.withFrameMillis
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.drawscope.drawIntoCanvas
import androidx.compose.ui.graphics.nativeCanvas
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.sp
import kotlin.math.roundToInt

/**
 * One word turning into another. Letters the two share stay put and slide; the rest thin away
 * while their replacements swell from hairline to bold, one after another.
 *
 * Pure timing and bookkeeping (times in ms); [MorphingWord] draws it.
 */
internal class WordMorph {
    /** A value easing from where it is now to a new target. */
    class Track(private var from: Float, private var to: Float, private var start: Long, private var duration: Long, private var swell: Boolean = false) {
        val target get() = to
        fun at(t: Long): Float {
            if (t <= start) return from
            if (t >= start + duration) return to
            val p = (t - start).toFloat() / duration - 1f
            // Swell runs a little past the target and settles back, like ink filling the letter.
            val eased = if (swell) 1f + (SWELL + 1f) * p * p * p + SWELL * p * p else 1f + p * p * p
            return from + (to - from) * eased
        }
        fun done(t: Long) = t >= start + duration
        fun retarget(target: Float, t: Long, ms: Long, delay: Long = 0) {
            if (target == to) return
            from = at(t); to = target; start = t + delay; duration = ms; swell = false
        }
    }

    class Glyph(val text: String, val weight: Track, val presence: Track) {
        var leaving = false
    }

    val glyphs = ArrayList<Glyph>()

    /** The word on its way in, ignoring letters still thinning out. */
    val word: String get() = glyphs.filterNot { it.leaving }.joinToString("") { it.text }

    fun set(next: String, weight: Float, t: Long) {
        val old = glyphs.toList()
        val letters = next.map { it.toString() }
        val kept = match(old.filterNot { it.leaving }.map { it.text }, letters)
        glyphs.clear()
        var emitted = 0
        var fresh = 0
        fun bringIn(until: Int) {
            while (emitted < until) {
                val delay = (fresh++ * STAGGER_MS).coerceAtMost(MAX_STAGGER_MS)
                glyphs += Glyph(
                    letters[emitted++],
                    weight = Track(HAIRLINE, weight, t + delay, ENTER_MS, swell = true),
                    presence = Track(0f, 1f, t + delay, ENTER_MS * 2 / 3),
                )
            }
        }
        var alive = 0
        for (g in old) {
            if (g.leaving) {
                if (!g.presence.done(t)) glyphs += g
                continue
            }
            val at = kept[alive++]
            if (at >= 0) {
                bringIn(at)
                g.weight.retarget(weight, t, SETTLE_MS)
                emitted = at + 1
            } else {
                g.leaving = true
                g.weight.retarget(HAIRLINE, t, LEAVE_MS)
                g.presence.retarget(0f, t, LEAVE_MS)
            }
            glyphs += g
        }
        bringIn(letters.size)
    }

    fun settled(t: Long): Boolean {
        glyphs.removeAll { it.leaving && it.presence.done(t) }
        return glyphs.all { it.weight.done(t) && it.presence.done(t) }
    }

    companion object {
        const val HAIRLINE = 120f
        const val ENTER_MS = 240L
        const val LEAVE_MS = 130L
        const val SETTLE_MS = 200L
        const val STAGGER_MS = 16L
        const val MAX_STAGGER_MS = 96L
        private const val SWELL = 2f

        /** For each letter of [a], its place in [b] along their longest common run, or -1. */
        internal fun match(a: List<String>, b: List<String>): IntArray {
            val best = Array(a.size + 1) { IntArray(b.size + 1) }
            for (i in a.indices.reversed()) for (j in b.indices.reversed()) {
                best[i][j] = if (a[i].equals(b[j])) best[i + 1][j + 1] + 1 else maxOf(best[i + 1][j], best[i][j + 1])
            }
            val out = IntArray(a.size) { -1 }
            var i = 0; var j = 0
            while (i < a.size && j < b.size) {
                if (a[i] == b[j]) out[i++] = j++
                else if (best[i + 1][j] >= best[i][j + 1]) i++ else j++
            }
            return out
        }

        /** Simple left-to-right letters can be drawn one by one; anything else keeps normal text. */
        fun canMorph(text: String) = text.length <= 32 && text.all { it.code in 0x20..0x24F || it == '\u2019' }
    }
}

/** One ready-made paint per step of weight, so drawing a frame never has to build a font. */
internal object FlexPaints {
    private const val STEP = 20
    private val paints = arrayOfNulls<Paint>(1000 / STEP + 1)
    private val family by lazy { Typeface.create("google-sans-flex", Typeface.NORMAL) }

    fun at(weight: Float): Paint {
        val i = (weight / STEP).roundToInt().coerceIn(1, paints.lastIndex)
        return paints[i] ?: Paint(Paint.ANTI_ALIAS_FLAG or Paint.SUBPIXEL_TEXT_FLAG).apply {
            typeface = family
            // Heavier letters are also a touch wider, which keeps their counters open.
            fontVariationSettings = "'wght' ${i * STEP}, 'wdth' ${88 + i * STEP / 55}, 'ROND' 100"
        }.also { paints[i] = it }
    }
}

/** The keyboard's main guess. [weight] says how sure Yap is of it. */
@Composable
internal fun MorphingWord(text: String, weight: Float, color: Color, modifier: Modifier = Modifier) {
    if (!WordMorph.canMorph(text)) {
        Text(
            text, modifier = modifier, color = color, maxLines = 1, overflow = TextOverflow.Ellipsis,
            style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight(weight.roundToInt()),
        )
        return
    }
    val morph = remember { WordMorph() }
    var frame by remember { mutableLongStateOf(0L) }
    LaunchedEffect(text, weight) {
        withFrameMillis { now ->
            morph.set(text, weight, now)
            frame = now
        }
        while (!morph.settled(frame)) withFrameMillis { frame = it }
    }
    // Only this canvas redraws while letters move; nothing is recomposed or laid out again.
    Canvas(modifier.fillMaxSize().semantics { contentDescription = text }) {
        val now = frame
        val textSize = 15.sp.toPx()
        val argb = color.toArgb()
        val glyphs = morph.glyphs
        val widths = FloatArray(glyphs.size)
        var total = 0f
        for (i in glyphs.indices) {
            val paint = FlexPaints.at(glyphs[i].weight.at(now))
            paint.textSize = textSize
            paint.textScaleX = 1f
            widths[i] = paint.measureText(glyphs[i].text) * glyphs[i].presence.at(now).coerceIn(0f, 1f)
            total += widths[i]
        }
        if (total <= 0f) return@Canvas
        val scale = (size.width / total).coerceIn(0.66f, 1f)
        val reference = FlexPaints.at(600f).apply { this.textSize = textSize }
        val baseline = -(reference.ascent() + reference.descent()) / 2f
        drawIntoCanvas { canvas ->
            val c = canvas.nativeCanvas
            c.save()
            c.clipRect(0f, 0f, size.width, size.height)
            c.translate(((size.width - total * scale) / 2f).coerceAtLeast(0f), size.height / 2f)
            c.scale(scale, scale)
            var x = 0f
            for (i in glyphs.indices) {
                val shown = glyphs[i].presence.at(now).coerceIn(0f, 1f)
                val paint = FlexPaints.at(glyphs[i].weight.at(now))
                if (shown < 0.04f) { x += widths[i]; continue }
                paint.textSize = textSize
                // Squeezed to exactly the room it has, so coming and going letters never overlap.
                paint.textScaleX = shown
                paint.color = argb
                paint.alpha = ((argb ushr 24) * shown).roundToInt()
                c.drawText(glyphs[i].text, x, baseline, paint)
                x += widths[i]
            }
            c.restore()
        }
    }
}
