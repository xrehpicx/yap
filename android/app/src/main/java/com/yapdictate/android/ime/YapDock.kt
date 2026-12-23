package com.yapdictate.android.ime

import androidx.compose.animation.animateColorAsState
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.LinearEasing
import androidx.compose.animation.core.animateDpAsState
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.spring
import androidx.compose.animation.core.tween
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.waitForUpOrCancellation
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.StickyNote2
import androidx.compose.material.icons.rounded.AutoAwesome
import androidx.compose.material.icons.rounded.Bolt
import androidx.compose.material.icons.rounded.ContentPaste
import androidx.compose.material.icons.rounded.Mic
import androidx.compose.material.icons.rounded.Mood
import androidx.compose.material.icons.rounded.Tune
import androidx.compose.material.icons.rounded.ChevronLeft
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.layout.positionInRoot
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.dp
import androidx.compose.ui.zIndex
import com.yapdictate.android.service.YapHaptic
import com.yapdictate.android.yap
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlin.math.abs
import kotlin.math.exp
import kotlin.math.roundToInt

/** What the bar offers before you type: three either side of the microphone. */
internal enum class DockTool(val label: String, val icon: ImageVector) {
    Emoji("Emoji", Icons.Rounded.Mood),
    Clipboard("Clipboard", Icons.Rounded.ContentPaste),
    Notes("Notes", Icons.AutoMirrored.Rounded.StickyNote2),
    Snippets("Snippets", Icons.Rounded.Bolt),
    CatchUp("Catch-Up", Icons.Rounded.AutoAwesome),
    Settings("Settings", Icons.Rounded.Tune),
    /** In place of Settings while there are suggestions to go back to. */
    Words("Back to words", Icons.Rounded.ChevronLeft),
}

private const val SLOTS = 7
private const val MIC = SLOTS / 2
private val OffBar = 40.dp
/** How long to hold the emoji button for your favourites. */
internal const val HOLD_FOR_RIBBON_MS = 260L

/** The tool's name, over the bar at [x] in root coordinates. */
data class DockLabel(val text: String, val x: Float)

/** Where a finger is on the bar, shared with the microphone so it swells along with the rest. */
@Stable
internal class DockTouch {
    var x by mutableFloatStateOf(0f)
    var slot by mutableIntStateOf(-1)
}

/**
 * Tap a tool, or slide along the bar and let go on one: they swell under the finger, with their
 * names over it. Every slot is as wide as the others, so the row rests level over the keys with
 * the microphone, which is drawn by the toolbar, in the middle.
 */
@Composable
internal fun Dock(
    ime: YapInputMethodService,
    touch: DockTouch,
    hasWords: Boolean,
    onWords: () -> Unit,
    onLabel: (DockLabel?) -> Unit,
    ribbon: EmojiRibbon,
) {
    val colors = MaterialTheme.colorScheme
    val scope = rememberCoroutineScope()
    val tools = remember(hasWords) {
        listOf(
            DockTool.Emoji, DockTool.Clipboard, DockTool.Notes, null,
            DockTool.Snippets, DockTool.CatchUp, if (hasWords) DockTool.Words else DockTool.Settings
        )
    }
    // They come out from behind the microphone each time the bar does.
    val land = remember { Animatable(0f) }
    LaunchedEffect(ime.timesShown) {
        land.snapTo(0f)
        land.animateTo(1f, tween(460, easing = LinearEasing))
    }
    val lift = remember { Animatable(0f) }
    var origin by remember { mutableStateOf(Offset.Zero) }
    var width by remember { mutableIntStateOf(1) }
    val shown by rememberUpdatedState(tools)
    val back by rememberUpdatedState(onWords)

    fun use(slot: Int) {
        when (shown.getOrNull(slot)) {
            DockTool.Emoji -> ime.toggleDrawer(KeyboardDrawer.Emoji)
            DockTool.Clipboard -> ime.toggleDrawer(KeyboardDrawer.Clipboard)
            DockTool.Notes -> ime.toggleNote()
            DockTool.Snippets -> ime.toggleDrawer(KeyboardDrawer.Snippets)
            DockTool.CatchUp -> ime.toggleDrawer(KeyboardDrawer.CatchUp)
            DockTool.Settings -> { ime.yap.haptics.lightClick(); ime.openApp() }
            DockTool.Words -> { ime.yap.haptics.lightClick(); back() }
            null -> if (slot == MIC) ime.startVoice()
        }
    }

    Row(
        Modifier
            .fillMaxSize()
            .onGloballyPositioned { origin = it.positionInRoot() }
            .onSizeChanged { width = it.width.coerceAtLeast(1) }
            .pointerInput(ime) {
                awaitEachGesture {
                    val down = awaitFirstDown(requireUnconsumed = false)
                    fun slotAt(x: Float) = (x / size.width * SLOTS).toInt().coerceIn(0, SLOTS - 1)
                    fun name(slot: Int) = onLabel(
                        DockLabel(shown[slot]?.label ?: "Talk", origin.x + size.width / SLOTS.toFloat() * (slot + 0.5f))
                    )
                    touch.x = down.position.x
                    touch.slot = slotAt(down.position.x)
                    ime.haptic()
                    val rise = scope.launch { lift.animateTo(1f, spring(dampingRatio = 0.6f, stiffness = 1_100f)) }
                    // Held still, it tells you its name. The emoji button has something better.
                    val telling = scope.launch {
                        if (shown.getOrNull(touch.slot) != DockTool.Emoji) {
                            delay(350)
                            name(touch.slot)
                            return@launch
                        }
                        delay(HOLD_FOR_RIBBON_MS)
                        val bar = Rect(origin, Size(size.width.toFloat(), size.height.toFloat()))
                        if (ribbon.open(bar, origin.x + size.width / SLOTS.toFloat() * (touch.slot + 0.5f))) touch.slot = -1
                    }
                    var sliding = false
                    var chosen = false
                    try {
                        while (true) {
                            val change = awaitPointerEvent().changes.firstOrNull { it.id == down.id } ?: break
                            if (ribbon.isHeld) {
                                if (change.pressed) ribbon.move(origin + change.position) else ribbon.lift(cancelled = change.isConsumed)
                                change.consume()
                                if (change.pressed) continue else break
                            }
                            val moved = change.position - down.position
                            if (!sliding && abs(moved.y) > viewConfiguration.touchSlop && abs(moved.y) > abs(moved.x)) break // Pulled down to hide the keyboard.
                            if (!change.pressed) { chosen = !change.isConsumed; change.consume(); break }
                            if (!sliding && abs(moved.x) > viewConfiguration.touchSlop) {
                                sliding = true
                                // Already on its way somewhere: this isn't a hold.
                                if (shown.getOrNull(touch.slot) == DockTool.Emoji) telling.cancel()
                            }
                            if (!sliding) continue
                            change.consume()
                            touch.x = change.position.x
                            // Well off the bar is a change of mind.
                            val off = change.position.y < -OffBar.toPx() || change.position.y > size.height + OffBar.toPx()
                            val slot = if (off) -1 else slotAt(change.position.x)
                            if (slot != touch.slot) {
                                touch.slot = slot
                                telling.cancel()
                                if (off) onLabel(null) else {
                                    ime.yap.haptics.play(YapHaptic.DETENT)
                                    name(slot)
                                }
                            }
                        }
                    } finally {
                        // However it ended, even with the bar gone from under the finger.
                        telling.cancel()
                        ribbon.lift(cancelled = true)
                    }
                    rise.cancel()
                    onLabel(null)
                    val slot = touch.slot
                    scope.launch {
                        lift.animateTo(0f, tween(130))
                        touch.slot = -1
                    }
                    if (chosen && slot >= 0) use(slot)
                }
            },
        verticalAlignment = Alignment.CenterVertically
    ) {
        tools.forEachIndexed { slot, tool ->
            Box(
                Modifier
                    .weight(1f)
                    .fillMaxHeight()
                    .then(
                        if (tool == null) Modifier.clearAndSetSemantics { }
                        else Modifier.clearAndSetSemantics {
                            contentDescription = tool.label
                            onClick { use(slot); true }
                        }
                    ),
                contentAlignment = Alignment.Center
            ) {
                if (tool == null) return@Box
                // The one you'd get lights up; nothing's drawn round it for it to outgrow.
                val on = touch.slot == slot || tool == DockTool.Notes && ime.noteOpen
                val ink by animateColorAsState(if (on) colors.primary else colors.onSurfaceVariant, tween(90), label = "tool")
                Icon(
                    tool.icon, null,
                    Modifier
                        .size(22.dp)
                        .graphicsLayer {
                            val slotWidth = width / SLOTS.toFloat()
                            // The nearest go first, and each overshoots a touch.
                            val p = ((land.value - (abs(slot - MIC) - 1) * 0.13f) / 0.62f).coerceIn(0f, 1f)
                            val out = overshoot(p)
                            val near = lift.value * nearness(touch.x, slotWidth * (slot + 0.5f), slotWidth)
                            translationX = (MIC - slot) * slotWidth * (1f - out)
                            translationY = -7.dp.toPx() * near
                            alpha = (p * 2.4f).coerceAtMost(1f)
                            val s = (0.5f + 0.5f * out) * (1f + 0.55f * near)
                            scaleX = s
                            scaleY = s
                        },
                    tint = ink
                )
            }
        }
    }
}

/** 1 right under the finger, falling off over the slots beside it. */
internal fun nearness(finger: Float, centre: Float, slot: Float): Float {
    val d = (finger - centre) / slot
    return exp(-d * d * 1.3f)
}

internal fun overshoot(p: Float): Float {
    val q = p - 1f
    return 1f + 2.4f * q * q * q + 1.4f * q * q
}

/**
 * Tap to talk hands-free, or hold and let go to insert. In the middle of the bar when nothing is
 * typed, and out of the words' way at its right when something is.
 */
@Composable
internal fun MicButton(ime: YapInputMethodService, centred: Boolean, touch: DockTouch, modifier: Modifier = Modifier) {
    val colors = MaterialTheme.colorScheme
    val scope = rememberCoroutineScope()
    var pressed by remember { mutableStateOf(false) }
    val lit = pressed || centred && touch.slot == MIC
    val scale by animateFloatAsState(if (lit) 1.16f else 1f, spring(dampingRatio = 0.5f, stiffness = 1_600f), label = "mic")
    val size by animateDpAsState(if (centred) 42.dp else 38.dp, spring(dampingRatio = 0.6f, stiffness = 600f), label = "micSize")
    val back by animateColorAsState(if (lit) colors.primary else if (centred) colors.primaryContainer else colors.secondaryContainer, tween(140), label = "micBack")
    val ink by animateColorAsState(if (lit) colors.onPrimary else if (centred) colors.onPrimaryContainer else colors.onSecondaryContainer, tween(140), label = "micInk")
    Box(
        modifier
            .size(48.dp)
            .pointerInput(ime) {
                awaitEachGesture {
                    awaitFirstDown(requireUnconsumed = false).consume()
                    pressed = true
                    var holding = false
                    val hold = scope.launch {
                        delay(320)
                        holding = true
                        ime.startVoice()
                    }
                    val up = waitForUpOrCancellation()
                    pressed = false
                    hold.cancel()
                    if (holding) ime.stopVoice() else if (up != null) ime.startVoice()
                }
            },
        contentAlignment = Alignment.Center
    ) {
        Box(
            Modifier.graphicsLayer { scaleX = scale; scaleY = scale }.size(size).clip(CircleShape).background(back),
            contentAlignment = Alignment.Center
        ) {
            Icon(Icons.Rounded.Mic, "Dictate (tap or hold)", Modifier.size(if (centred) 22.dp else 20.dp), tint = ink)
        }
    }
}

/** A tool's name, in the clear space over the keyboard. */
@Composable
internal fun DockLabelBubble(label: DockLabel, origin: Offset, top: androidx.compose.ui.unit.Dp) {
    val colors = MaterialTheme.colorScheme
    var width by remember(label.text) { mutableIntStateOf(0) }
    Box(
        Modifier
            .offset { IntOffset((label.x - origin.x - width / 2f).roundToInt().coerceAtLeast(6.dp.roundToPx()), top.roundToPx()) }
            .onSizeChanged { width = it.width }
            .graphicsLayer { alpha = if (width == 0) 0f else 1f }
            .zIndex(12f)
            .height(23.dp)
            .clip(CircleShape)
            .background(colors.inverseSurface)
            .padding(horizontal = 11.dp),
        contentAlignment = Alignment.Center
    ) {
        Text(label.text, style = MaterialTheme.typography.labelMedium, fontWeight = FontWeight.SemiBold, color = colors.inverseOnSurface, maxLines = 1)
    }
}
