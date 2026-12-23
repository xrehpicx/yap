package com.yapdictate.android.ime

import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.LinearEasing
import androidx.compose.animation.core.spring
import androidx.compose.animation.core.tween
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.Mood
import androidx.compose.material.icons.rounded.PushPin
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ColorFilter
import androidx.compose.ui.graphics.drawscope.drawIntoCanvas
import androidx.compose.ui.graphics.drawscope.scale
import androidx.compose.ui.graphics.drawscope.translate
import androidx.compose.ui.graphics.nativeCanvas
import androidx.compose.ui.graphics.vector.rememberVectorPainter
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.dp
import androidx.compose.ui.util.lerp
import androidx.compose.ui.zIndex
import com.yapdictate.android.service.YapHaptic
import com.yapdictate.android.yap
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlin.math.abs
import kotlin.math.exp

private val SlotWidth = 44.dp
/** How big the one under the finger gets. */
private const val RISEN = 1.75f
private const val PIN_AFTER_MS = 600L
private const val PIN_TAKES_MS = 650

/**
 * What goes where in a row of [slots] opened at [anchor]: the first of [favourites] right beside the
 * finger, the rest following on, and what's left over on the other side. The finger's own slot is
 * null: it's the way to every other emoji.
 */
internal fun <T : Any> ribbonSlots(slots: Int, anchor: Int, favourites: List<T>): List<T?> {
    val order = (anchor + 1 until slots) + (anchor - 1 downTo 0)
    val row = arrayOfNulls<Any>(slots)
    order.zip(favourites).forEach { (slot, emoji) -> row[slot] = emoji }
    @Suppress("UNCHECKED_CAST")
    return row.toList() as List<T?>
}

/**
 * Your favourite emoji, rolled out over the row the held button is in. The finger that opened it
 * slides to one and lets go. Staying on one pins it, or takes its pin out.
 */
@Stable
class EmojiRibbon internal constructor(private val ime: YapInputMethodService, private val scope: CoroutineScope, private val density: Density) {
    /** The row it covers, in root coordinates, for as long as there's anything to draw. */
    internal var row by mutableStateOf<Rect?>(null)
        private set
    internal var emoji by mutableStateOf<List<Emoji?>>(emptyList())
        private set
    internal var pinned by mutableStateOf<Set<String>>(emptySet())
        private set
    internal var anchor = 0
        private set
    /** The one under the finger; -1 when it has gone somewhere else. */
    internal var slot by mutableIntStateOf(-1)
        private set
    internal var finger by mutableFloatStateOf(0f)
        private set
    /** The one that was let go on, on its way out. */
    internal var picked by mutableIntStateOf(-1)
        private set
    internal val unroll = Animatable(0f)
    internal val land = Animatable(0f)
    internal val leave = Animatable(0f)
    internal val wave = Animatable(0f)
    /** How far a pin has come down onto the one you're staying on, or up off it. */
    internal val pinning = Animatable(0f)

    private var held = false
    private var moving: Job? = null
    private var staying: Job? = null
    private var justPinned = -1

    val isHeld: Boolean get() = held

    /** Whether there are keys under it to hide, corners and all. */
    internal var overKeys = false
        private set

    /** Rolls out over [over] from [at], the middle of the button, both in root coordinates. False if there's nothing to show yet. */
    fun open(over: Rect, at: Float, overKeys: Boolean = false): Boolean {
        val catalog = EmojiCatalog.shared.value ?: return false
        val slots = (over.width / with(density) { SlotWidth.toPx() }).toInt().coerceIn(6, 16)
        anchor = ((at - over.left) / (over.width / slots)).toInt().coerceIn(0, slots - 1)
        emoji = ribbonSlots(slots, anchor, EmojiHistory.favourites(slots + 8).mapNotNull(catalog::find).distinct())
        pinned = EmojiHistory.pinned.toSet()
        finger = at
        slot = anchor
        picked = -1
        justPinned = -1
        held = true
        this.overKeys = overKeys
        row = over
        moving?.cancel()
        moving = scope.launch {
            leave.snapTo(0f)
            unroll.snapTo(0f)
            land.snapTo(0f)
            wave.snapTo(0f)
            launch { unroll.animateTo(1f, spring(dampingRatio = 0.72f, stiffness = 520f)) }
            launch { land.animateTo(1f, tween(360, easing = LinearEasing)) }
            launch { wave.animateTo(1f, spring(dampingRatio = 0.6f, stiffness = 700f)) }
        }
        // A tick for each as they land.
        ime.yap.haptics.play(YapHaptic.SPARKLE)
        return true
    }

    /** The finger is at [to], in root coordinates. */
    fun move(to: Offset) {
        val over = row ?: return
        if (!held) return
        finger = to.x
        val reach = with(density) { 84.dp.toPx() }
        val now = if (to.y < over.top - reach || to.y > over.bottom + reach) -1
        else ((to.x - over.left) / (over.width / emoji.size)).toInt().coerceIn(emoji.indices)
        if (now == slot) return
        slot = now
        justPinned = -1
        ime.yap.haptics.play(YapHaptic.DETENT)
        staying?.cancel()
        staying = scope.launch {
            pinning.snapTo(0f)
            val text = emoji.getOrNull(now)?.text ?: return@launch
            delay(PIN_AFTER_MS)
            pinning.animateTo(1f, tween(PIN_TAKES_MS, easing = LinearEasing))
            val on = EmojiHistory.togglePin(text)
            pinned = EmojiHistory.pinned.toSet()
            pinning.snapTo(0f)
            justPinned = now
            ime.yap.haptics.play(if (on) YapHaptic.CLUNK else YapHaptic.UNDO)
        }
    }

    /** Let go. Types the emoji under the finger, or opens the rest if it never left the button. */
    fun lift(cancelled: Boolean = false) {
        if (!held) return
        held = false
        staying?.cancel()
        val on = slot
        val chosen = emoji.getOrNull(on)
        // Whoever just pinned one was after the pin, not the emoji.
        val type = !cancelled && chosen != null && justPinned != on
        picked = if (type) on else -1
        moving?.cancel()
        moving = scope.launch {
            pinning.snapTo(0f)
            leave.animateTo(1f, tween(if (type) 240 else 150))
            row = null
            slot = -1
        }
        if (type) ime.insertEmoji(chosen!!.inTone(EmojiHistory.tone))
        else if (!cancelled && on == anchor) ime.toggleDrawer(KeyboardDrawer.Emoji)
    }
}

@Composable
internal fun rememberEmojiRibbon(ime: YapInputMethodService): EmojiRibbon {
    val scope = rememberCoroutineScope()
    val density = LocalDensity.current
    return remember(ime, density) { EmojiRibbon(ime, scope, density) }
}

@Composable
internal fun EmojiRibbonRow(ribbon: EmojiRibbon, origin: Offset) {
    val row = ribbon.row ?: return
    val colors = MaterialTheme.colorScheme
    val paint = emojiPaint(27f)
    val all = rememberVectorPainter(Icons.Rounded.Mood)
    val pin = rememberVectorPainter(Icons.Rounded.PushPin)
    Canvas(Modifier.fillMaxSize().zIndex(14f)) {
        val top = row.top - origin.y
        val left = row.left - origin.x
        val count = ribbon.emoji.size
        val slot = row.width / count
        val middle = top + row.height / 2
        val leave = ribbon.leave.value
        val home = left + slot * (ribbon.anchor + 0.5f)

        // The row itself, out from under the button and back into it.
        val reach = ribbon.unroll.value * (1f - leave)
        val tall = minOf(row.height, 48.dp.toPx())
        val from = lerp(home - slot / 2, left, reach).coerceAtLeast(left - 2.dp.toPx())
        val to = lerp(home + slot / 2, left + row.width, reach).coerceAtMost(left + row.width + 2.dp.toPx())
        val seen = (1f - leave * leave).coerceIn(0f, 1f)
        if (ribbon.overKeys) drawRect(colors.surfaceContainer, Offset(from - 3.dp.toPx(), top - 1.dp.toPx()), Size(to - from + 6.dp.toPx(), row.height + 2.dp.toPx()), alpha = seen)
        drawRoundRect(colors.surfaceContainerHighest, Offset(from, middle - tall / 2), Size(to - from, tall), CornerRadius(tall / 2), alpha = seen)

        // As high as there's room for, so what you're on is clear of your thumb.
        val chip = 18.dp.toPx()
        val lift = minOf(46.dp.toPx(), middle - chip * RISEN - 1.dp.toPx())
        val finger = ribbon.finger - origin.x
        val wave = if (ribbon.slot >= 0) ribbon.wave.value * (1f - leave) else 0f
        val ink = middle - (paint.descent() + paint.ascent()) / 2

        fun one(i: Int) {
            val rest = left + slot * (i + 0.5f)
            // One after another, each a touch too big at first.
            val p = ((ribbon.land.value - abs(i - ribbon.anchor) * 0.055f) / 0.5f).coerceIn(0f, 1f)
            val grown = overshoot(p)
            val u = (rest - finger) / slot
            // The button itself stays where it is; only emoji rise.
            val near = if (i == ribbon.anchor) 0f else wave * exp(-u * u * 0.95f)
            val on = i == ribbon.slot
            val flying = i == ribbon.picked
            val push = wave * slot * 0.42f * u * exp(-u * u * 0.5f)
            val grownX = lerp(home, rest, grown) + push + if (flying) 0f else (home - rest) * leave * 0.6f
            // At either end of the row, a big one still fits on the screen.
            val side = chip * (0.6f + (RISEN - 0.6f) * near)
            val x = grownX.coerceIn(left + side, left + row.width - side)
            val y = -lift * near - if (flying) (lift * 0.9f * (1f - near) + 26.dp.toPx() * leave) else 0f
            val size = (0.3f + 0.7f * grown) * (1f + (RISEN - 1f) * near) * if (flying) 1.5f - 0.4f * leave else (1f - 0.7f * leave) * if (on && i == ribbon.anchor) 1f + 0.22f * wave else 1f
            val alpha = (if (flying) 1f - leave * leave * leave else 1f - leave).coerceIn(0f, 1f) * (p * 3f).coerceAtMost(1f)
            if (alpha <= 0f) return
            translate(x - rest, y) {
                scale(size, Offset(rest, middle)) {
                    val emoji = ribbon.emoji[i]
                    if (emoji != null) {
                        // It's in the air: a soft shadow, and nothing round it.
                        if (near > 0.3f) {
                            val under = Offset(rest, middle + 5.dp.toPx())
                            drawCircle(
                                Brush.radialGradient(listOf(Color.Black.copy(alpha = 0.34f * near * alpha), Color.Transparent), under, chip * 1.15f),
                                chip * 1.15f, under
                            )
                        }
                        paint.alpha = (alpha * 255).toInt()
                        drawIntoCanvas { it.nativeCanvas.drawText(emoji.inTone(EmojiHistory.tone), rest, ink, paint) }
                        paint.alpha = 255
                        // Stay on one and a pin comes down onto it, or lifts off.
                        val stuck = emoji.text in ribbon.pinned
                        val fall = if (on && !flying) ribbon.pinning.value else 0f
                        val down = if (stuck) 1f - fall else fall
                        if (down > 0f) {
                            val badge = 13.dp.toPx()
                            val high = (1f - down) * (1f - down) * 15.dp.toPx()
                            translate(rest + 7.dp.toPx(), middle - 19.dp.toPx() - high) {
                                val seenPin = alpha * (down * 1.6f).coerceAtMost(1f)
                                drawCircle(colors.primary, badge / 2, Offset(badge / 2, badge / 2), alpha = seenPin)
                                translate(badge * 0.16f, badge * 0.16f) {
                                    with(pin) { draw(Size(badge * 0.68f, badge * 0.68f), seenPin, ColorFilter.tint(colors.onPrimary)) }
                                }
                            }
                        }
                    } else if (i == ribbon.anchor) {
                        val side = 23.dp.toPx()
                        translate(rest - side / 2, middle - side / 2) {
                            with(all) { draw(Size(side, side), alpha, ColorFilter.tint(if (on) colors.primary else colors.onSurfaceVariant)) }
                        }
                    }
                }
            }
        }
        // The one you're on goes over its neighbours.
        for (i in 0 until count) if (i != ribbon.slot && i != ribbon.picked) one(i)
        if (ribbon.slot >= 0) one(ribbon.slot) else if (ribbon.picked >= 0) one(ribbon.picked)
    }
}
