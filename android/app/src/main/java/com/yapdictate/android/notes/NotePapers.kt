package com.yapdictate.android.notes

import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.spring
import androidx.compose.animation.core.tween
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.size
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.compositeOver
import androidx.compose.ui.graphics.drawscope.DrawScope
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.luminance
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.boundsInRoot
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.semantics.CustomAccessibilityAction
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.customActions
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.util.lerp
import com.yapdictate.android.core.YapNote
import com.yapdictate.android.service.YapHaptic
import com.yapdictate.android.service.YapHaptics
import com.yapdictate.android.ui.theme.ownPaper
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.drop
import kotlinx.coroutines.launch
import kotlin.math.abs
import kotlin.math.exp

/** What a note is written on, and the colour to pick it by. */
class NotePaper(val sheet: Color, val ink: NoteInk, val swatch: Color)

/** Paper number [index]: the first few follow whichever theme you've picked, the rest are always themselves. */
@Composable
fun notePaper(index: Int): NotePaper {
    val c = MaterialTheme.colorScheme
    val dark = c.surface.luminance() < 0.5f
    fun paper(sheet: Color, text: Color, accent: Color, swatch: Color = if (dark) accent else sheet) =
        NotePaper(sheet, NoteInk(text, accent, accent.copy(alpha = 0.34f)), swatch)
    return when (val i = index.mod(YapNote.PAPERS)) {
        0 -> paper(c.surfaceContainerHighest, c.onSurface, c.primary)
        1 -> paper(c.primaryContainer, c.onPrimaryContainer, c.primary)
        2 -> paper(c.tertiaryContainer, c.onTertiaryContainer, c.tertiary)
        3 -> paper(c.secondaryContainer, c.onSecondaryContainer, c.secondary)
        else -> ownPaper(i - YapNote.THEME_PAPERS, dark).let { paper(it.sheet, it.text, it.accent, it.swatch) }
    }
}

private val names = listOf(
    "Plain", "Theme colour", "Theme's third colour", "Theme's second colour",
    "Red", "Orange", "Gold", "Green", "Mint", "Lagoon", "Sky", "Blue", "Violet", "Magenta", "Pink",
)

/** Choosing [editing]'s paper: a dot that rolls out into all of them. */
@Stable
class PaperPicker internal constructor(internal val editing: NoteEditing, internal val haptics: YapHaptics, private val scope: CoroutineScope) {
    internal var shown by mutableStateOf(false)
        private set
    internal var row by mutableStateOf(Rect.Zero)
    internal var dot by mutableStateOf(Offset.Zero)
    internal var finger by mutableFloatStateOf(0f)
        private set
    internal val unroll = Animatable(0f)
    internal val wave = Animatable(0f)

    internal fun open() {
        if (shown) return
        shown = true
        haptics.play(YapHaptic.SPARKLE)
        scope.launch { unroll.animateTo(1f, spring(dampingRatio = 0.74f, stiffness = 420f)) }
    }

    internal fun close() {
        if (!shown) return
        shown = false
        scope.launch { unroll.animateTo(0f, tween(150)) }
    }

    /** The finger is on the row, at [x] in root coordinates: the note takes that colour at once. */
    internal fun slide(x: Float) {
        finger = x
        if (wave.targetValue != 1f) scope.launch { wave.animateTo(1f, spring(dampingRatio = 0.6f, stiffness = 900f)) }
        if (row.width <= 0f) return
        val now = ((x - row.left) / (row.width / YapNote.PAPERS)).toInt().coerceIn(0, YapNote.PAPERS - 1)
        if (now == editing.paper) return
        editing.paper = now
        haptics.play(YapHaptic.DETENT)
    }

    internal fun lifted(thenClose: Boolean) {
        scope.launch { wave.animateTo(0f, tween(150)) }
        if (thenClose) scope.launch {
            // Long enough to see where it landed.
            delay(110)
            close()
        }
    }
}

@Composable
fun rememberPaperPicker(editing: NoteEditing, haptics: YapHaptics): PaperPicker {
    val scope = rememberCoroutineScope()
    val picker = remember(editing) { PaperPicker(editing, haptics, scope) }
    // Back to writing: out of the way.
    LaunchedEffect(picker) { snapshotFlow { editing.text.text.length to editing.text.selection }.drop(1).collect { picker.close() } }
    return picker
}

/** The note's colour. Tap for the others, or hold and slide to one. */
@Composable
fun PaperButton(picker: PaperPicker, modifier: Modifier, dot: Dp) {
    val paper = notePaper(picker.editing.paper)
    Box(
        modifier
            .onGloballyPositioned { picker.dot = it.boundsInRoot().center }
            .pointerInput(picker) {
                awaitEachGesture {
                    val down = awaitFirstDown()
                    down.consume()
                    val before = picker.editing.paper
                    val origin = picker.dot - Offset(size.width / 2f, size.height / 2f)
                    var sliding = false
                    val change = withTimeoutOrNull(200) {
                        while (true) {
                            val c = awaitPointerEvent().changes.first { it.id == down.id }
                            c.consume()
                            if (!c.pressed || (c.position - down.position).getDistance() > viewConfiguration.touchSlop) return@withTimeoutOrNull c
                        }
                        @Suppress("UNREACHABLE_CODE") null
                    }
                    if (change != null && !change.pressed) {
                        if (picker.shown) picker.close() else picker.open()
                        return@awaitEachGesture
                    }
                    picker.open()
                    while (true) {
                        val c = awaitPointerEvent().changes.firstOrNull { it.id == down.id } ?: break
                        c.consume()
                        if (!c.pressed) break
                        // Nothing changes until the finger leaves the dot it came down on.
                        if (!sliding && abs(c.position.x - down.position.x) > viewConfiguration.touchSlop) sliding = true
                        if (!sliding) continue
                        // Pulled well away is a change of mind.
                        if (abs(c.position.y - size.height / 2f) > 90.dp.toPx()) {
                            if (picker.editing.paper != before) {
                                picker.editing.paper = before
                                picker.haptics.play(YapHaptic.UNDO)
                            }
                        } else picker.slide(origin.x + c.position.x)
                    }
                    // Held and let go without a slide leaves them out to tap.
                    picker.lifted(thenClose = sliding)
                }
            }
            .clearAndSetSemantics {
                contentDescription = "Colour: ${names[picker.editing.paper.mod(YapNote.PAPERS)]}"
                onClick("Show colours") { picker.open(); true }
                customActions = names.mapIndexed { i, name -> CustomAccessibilityAction(name) { picker.editing.paper = i; true } }
            },
        contentAlignment = Alignment.Center
    ) {
        Canvas(Modifier.size(dot)) { paperDot(picker.editing.paper, paper, paper.ink.text, center, size.width / 2, 1f) }
    }
}

/** Every paper, rolled out from the dot over the row it's in. */
@Composable
fun PaperRow(picker: PaperPicker, modifier: Modifier) {
    val paper = notePaper(picker.editing.paper)
    val all = List(YapNote.PAPERS) { notePaper(it) }
    val back = paper.ink.text.copy(alpha = 0.13f).compositeOver(paper.sheet)
    Canvas(
        modifier
            .onGloballyPositioned { picker.row = it.boundsInRoot() }
            .then(
                if (!picker.shown) Modifier
                else Modifier.pointerInput(picker) {
                    awaitEachGesture {
                        val down = awaitFirstDown()
                        down.consume()
                        picker.slide(picker.row.left + down.position.x)
                        while (true) {
                            val c = awaitPointerEvent().changes.firstOrNull { it.id == down.id } ?: break
                            c.consume()
                            if (!c.pressed) break
                            picker.slide(picker.row.left + c.position.x)
                        }
                        picker.lifted(thenClose = true)
                    }
                }
            )
            .clearAndSetSemantics { }
    ) {
        val out = picker.unroll.value
        if (out <= 0.001f) return@Canvas
        val slot = size.width / all.size
        val home = picker.dot.x - picker.row.left
        val from = lerp(home, 0f, out).coerceAtLeast(0f)
        val to = lerp(home, size.width, out).coerceAtMost(size.width)
        drawRoundRect(back, Offset(from, 0f), Size(to - from, size.height), CornerRadius(size.height / 2), alpha = (out * 4f).coerceAtMost(1f))
        val finger = picker.finger - picker.row.left
        val base = minOf(slot * 0.37f, 10.dp.toPx())
        fun one(i: Int) {
            val rest = slot * (i + 0.5f)
            val u = (rest - finger) / slot
            val near = picker.wave.value * exp(-u * u * 0.6f)
            // The far ones arrive last.
            val p = ((out - abs(rest - home) / size.width * 0.45f) / 0.55f).coerceIn(0f, 1.15f)
            val push = picker.wave.value * slot * 0.32f * u * exp(-u * u * 0.25f)
            val r = base * p * (1f + 0.5f * near)
            paperDot(i, all[i], paper.ink.text, Offset((lerp(home, rest, p.coerceAtMost(1f)) + push).coerceIn(r, size.width - r), size.height / 2), r, p.coerceIn(0f, 1f), chosen = i == picker.editing.paper)
        }
        for (i in all.indices) if (i != picker.editing.paper) one(i)
        one(picker.editing.paper.mod(all.size))
    }
}

/** A paper's colour to pick it by: a ring for the plain one, the others full. The chosen one has a dot in it. */
private fun DrawScope.paperDot(index: Int, paper: NotePaper, on: Color, at: Offset, r: Float, alpha: Float, chosen: Boolean = false) {
    if (index.mod(YapNote.PAPERS) == 0) {
        val line = r * 0.32f
        drawCircle(paper.swatch.takeIf { it.luminance() > 0.2f } ?: on, r - line / 2, at, alpha = alpha, style = Stroke(line))
    } else {
        drawCircle(paper.swatch, r, at, alpha = alpha)
        // On a sheet of its own colour it still has an edge.
        drawCircle(on, r - 0.5.dp.toPx(), at, alpha = alpha * 0.3f, style = Stroke(1.dp.toPx()))
    }
    if (chosen) drawCircle(if (index.mod(YapNote.PAPERS) == 0) on else if (paper.swatch.luminance() > 0.35f) Color.Black.copy(alpha = 0.75f) else Color.White, r * 0.34f, at, alpha = alpha)
}
