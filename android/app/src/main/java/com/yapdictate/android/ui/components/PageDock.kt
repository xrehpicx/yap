package com.yapdictate.android.ui.components

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.animateColorAsState
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.spring
import androidx.compose.animation.core.tween
import androidx.compose.animation.expandHorizontally
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.scaleIn
import androidx.compose.animation.scaleOut
import androidx.compose.animation.shrinkHorizontally
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.calculateEndPadding
import androidx.compose.foundation.layout.calculateStartPadding
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.Add
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.FilledIconButton
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.Stable
import androidx.compose.runtime.compositionLocalOf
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
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.TransformOrigin
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.nestedscroll.NestedScrollConnection
import androidx.compose.ui.input.nestedscroll.NestedScrollSource
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.layout
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.layout.positionInRoot
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.rememberTextMeasurer
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.util.lerp
import com.yapdictate.android.YapTab
import com.yapdictate.android.ime.DockLabel
import com.yapdictate.android.ime.DockLabelBubble
import com.yapdictate.android.ime.nearness
import com.yapdictate.android.service.YapHaptic
import com.yapdictate.android.service.YapHaptics
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlin.math.abs
import kotlin.math.ceil
import kotlin.math.floor
import kotlin.math.roundToInt

private val Slot = 50.dp
private val Rim = 4.dp
private val DockHeight = Slot + Rim * 2
private val BubbleRoom = 30.dp

/** What the dock takes up over the system's strip, for pages to end above. */
val DockRoom = DockHeight + 20.dp

/** What a page keeps clear at its edges when it's at rest. It scrolls on behind the clock and the dock. */
val LocalPageRoom = compositionLocalOf { PaddingValues() }

/** [LocalPageRoom] with the page's own margins added. */
@Composable
fun pageRoom(horizontal: Dp, vertical: Dp): PaddingValues {
    val room = LocalPageRoom.current
    val way = LocalLayoutDirection.current
    return PaddingValues(
        start = room.calculateStartPadding(way) + horizontal, end = room.calculateEndPadding(way) + horizontal,
        top = room.calculateTopPadding() + vertical, bottom = room.calculateBottomPadding() + vertical
    )
}

/** A page that scrolls from one end of the screen to the other. */
@Composable
fun Modifier.scrollingPage(): Modifier = imePadding().verticalScroll(rememberScrollState()).padding(LocalPageRoom.current)

/** Folds the dock away as you read on, and brings it back when you turn round or get to an end. */
@Stable
class PageDockState(private val reach: Float) {
    var folded by mutableStateOf(false)
    private var run = 0f

    val scrolls = object : NestedScrollConnection {
        override fun onPostScroll(consumed: Offset, available: Offset, source: NestedScrollSource): Offset {
            val y = consumed.y
            if (y != 0f) {
                if (y * run < 0f) run = 0f
                run += y
                if (run < -reach) folded = true else if (run > reach) folded = false
            } else if (available.y != 0f) {
                run = 0f
                folded = false
            }
            return Offset.Zero
        }
    }
}

@Composable
fun rememberPageDockState(): PageDockState {
    val reach = with(LocalDensity.current) { 28.dp.toPx() }
    return remember { PageDockState(reach) }
}

/**
 * The way between pages: a pill that floats over them, and works like the keyboard's bar. Tap a
 * page, or slide along and let go on one. Reading on folds it down to the page you're on, and a
 * tap or a slide opens it out again.
 */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
fun PageDock(
    tab: YapTab,
    onTab: (YapTab) -> Unit,
    state: PageDockState,
    visible: Boolean,
    haptics: YapHaptics,
    onNewNote: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val away by animateFloatAsState(if (visible) 0f else 1f, spring(dampingRatio = 0.82f, stiffness = 480f), label = "away")
    if (!visible && away >= 0.999f) return

    val colors = MaterialTheme.colorScheme
    val density = LocalDensity.current
    val scope = rememberCoroutineScope()
    val tabs = YapTab.entries
    val slot = with(density) { Slot.toPx() }
    val rim = with(density) { Rim.toPx() }
    val style = MaterialTheme.typography.labelLarge.copy(fontWeight = FontWeight.Bold)
    val measurer = rememberTextMeasurer()
    // Its name, and a little room after it.
    val names = remember(style, density) { tabs.map { measurer.measure(it.label, style, maxLines = 1).size.width + with(density) { 12.dp.toPx() } } }

    var over by remember { mutableIntStateOf(-1) }
    var finger by remember { mutableFloatStateOf(0f) }
    val lift = remember { Animatable(0f) }
    var origin by remember { mutableStateOf(Offset.Zero) }
    var pillAt by remember { mutableStateOf(Offset.Zero) }
    var label by remember { mutableStateOf<DockLabel?>(null) }

    val fold = animateFloatAsState(if (state.folded) 1f else 0f, spring(dampingRatio = 0.76f, stiffness = 420f), label = "fold")
    val shares = tabs.map { animateFloatAsState(if (it == tab) 1f else 0f, spring(dampingRatio = 0.82f, stiffness = 620f), label = "share") }
    // The spot stretches on its way: one end sets off quicker than the other.
    val at = tab.ordinal.toFloat()
    val lead = animateFloatAsState(at, spring(dampingRatio = 0.8f, stiffness = 1_100f), label = "lead")
    val trail = animateFloatAsState(at, spring(dampingRatio = 0.86f, stiffness = 380f), label = "trail")

    fun widthOf(i: Int): Float {
        val share = shares[i].value
        return lerp(slot + share * names[i], slot * share, fold.value).coerceAtLeast(0f)
    }
    fun startOf(i: Int): Float = (0 until i).fold(0f) { sum, j -> sum + widthOf(j) }
    fun slotAt(x: Float): Int = tabs.indices.firstOrNull { x < rim + startOf(it) + widthOf(it) } ?: tabs.lastIndex

    val choose by rememberUpdatedState(onTab)

    Box(
        modifier
            .fillMaxWidth()
            .height(BubbleRoom + DockHeight)
            .onGloballyPositioned { origin = it.positionInRoot() }
            .graphicsLayer {
                translationY = away * (DockHeight + 60.dp).toPx()
                alpha = 1f - away * 0.6f
            },
        contentAlignment = Alignment.BottomCenter
    ) {
        Box(Modifier.matchParentSize()) { label?.let { DockLabelBubble(it, origin, top = 0.dp) } }
        Row(
            // Folded, it's out of the way: smaller, and closer to the edge.
            Modifier.graphicsLayer {
                transformOrigin = TransformOrigin(0.5f, 1f)
                scaleX = 1f - 0.2f * fold.value
                scaleY = scaleX
                translationY = 4.dp.toPx() * fold.value
            },
            verticalAlignment = Alignment.CenterVertically
        ) {
            Row(
                Modifier
                    .onGloballyPositioned { pillAt = it.positionInRoot() }
                    .shadow(12.dp, CircleShape)
                    .background(colors.surfaceContainerHigh, CircleShape)
                    .border(1.dp, colors.outlineVariant.copy(alpha = 0.35f), CircleShape)
                    .drawBehind {
                        fun edge(i: Float, end: Boolean): Float {
                            val from = floor(i).toInt().coerceIn(0, tabs.lastIndex)
                            val to = ceil(i).toInt().coerceIn(0, tabs.lastIndex)
                            fun of(k: Int) = startOf(k) + if (end) widthOf(k) else 0f
                            return lerp(of(from), of(to), (i - from).coerceIn(0f, 1f))
                        }
                        val left = rim + minOf(edge(lead.value, false), edge(trail.value, false))
                        val right = rim + maxOf(edge(lead.value, true), edge(trail.value, true))
                        drawRoundRect(colors.primaryContainer, Offset(left, rim), Size(right - left, slot), CornerRadius(slot / 2))
                    }
                    .pointerInput(state) {
                        awaitEachGesture {
                            val down = awaitFirstDown(requireUnconsumed = false)
                            down.consume()
                            val wasFolded = state.folded
                            fun name(i: Int) {
                                label = DockLabel(tabs[i].label, pillAt.x + rim + startOf(i) + widthOf(i) / 2)
                            }
                            finger = down.position.x
                            if (!wasFolded) over = slotAt(finger)
                            haptics.keyTick()
                            val rise = scope.launch { lift.animateTo(1f, spring(dampingRatio = 0.6f, stiffness = 1_100f)) }
                            // Held still, it tells you its name.
                            val telling = scope.launch {
                                delay(350)
                                if (wasFolded) state.folded = false else name(over)
                            }
                            var sliding = false
                            var chosen = false
                            while (true) {
                                val change = awaitPointerEvent().changes.firstOrNull { it.id == down.id } ?: break
                                if (!change.pressed) { chosen = !change.isConsumed; change.consume(); break }
                                val moved = change.position - down.position
                                if (!sliding && maxOf(abs(moved.x), abs(moved.y)) > viewConfiguration.touchSlop) {
                                    sliding = true
                                    state.folded = false
                                }
                                if (!sliding) continue
                                change.consume()
                                finger = change.position.x
                                // Well off the dock is a change of mind.
                                val off = change.position.y < -56.dp.toPx() || change.position.y > size.height + 56.dp.toPx()
                                val now = if (off) -1 else slotAt(finger)
                                if (now != over) {
                                    over = now
                                    telling.cancel()
                                    if (off) label = null else haptics.play(YapHaptic.DETENT)
                                }
                                if (now >= 0) name(now)
                            }
                            telling.cancel()
                            rise.cancel()
                            label = null
                            val picked = over
                            over = -1
                            scope.launch { lift.animateTo(0f, tween(140)) }
                            if (!chosen) return@awaitEachGesture
                            if (wasFolded && !sliding) state.folded = false
                            else if (picked >= 0) choose(tabs[picked])
                        }
                    }
                    .padding(Rim)
            ) {
                tabs.forEachIndexed { i, t ->
                    // The one you'd get lights up where it is; the spot goes there once you let go.
                    val ink by animateColorAsState(
                        if (t == tab) colors.onPrimaryContainer else if (over == i) colors.primary else colors.onSurfaceVariant, tween(90), label = "page"
                    )
                    Box(
                        Modifier
                            .clearAndSetSemantics {
                                contentDescription = t.label
                                role = Role.Tab
                                selected = t == tab
                                onClick { if (state.folded) state.folded = false else choose(t); true }
                            }
                            .layout { inside, _ ->
                                val full = (slot + names[i]).roundToInt()
                                val placed = inside.measure(Constraints.fixed(full, slot.roundToInt()))
                                layout(widthOf(i).roundToInt(), slot.roundToInt()) { placed.place(0, 0) }
                            }
                    ) {
                        Box(
                            Modifier.size(Slot).graphicsLayer {
                                val share = shares[i].value
                                val near = lift.value * nearness(finger, rim + startOf(i) + slot / 2, slot)
                                val here = 1f - fold.value.coerceIn(0f, 1f) * (1f - share)
                                scaleX = (1f + 0.45f * near) * here
                                scaleY = scaleX
                                translationY = -6.dp.toPx() * near
                                alpha = here
                            },
                            contentAlignment = Alignment.Center
                        ) { Icon(if (t == tab) t.selectedIcon else t.icon, null, Modifier.size(23.dp), tint = ink) }
                        Text(
                            t.label, style = style, color = ink, maxLines = 1, softWrap = false,
                            modifier = Modifier
                                .align(Alignment.CenterStart)
                                .offset(x = Slot - 5.dp)
                                .graphicsLayer { alpha = ((shares[i].value - 0.45f) / 0.55f).coerceIn(0f, 1f) * (1f - fold.value * 1.6f).coerceIn(0f, 1f) }
                        )
                    }
                }
            }
            AnimatedVisibility(
                tab == YapTab.Notes,
                enter = expandHorizontally(spring(dampingRatio = 0.8f, stiffness = 500f), clip = false) + scaleIn(spring(dampingRatio = 0.55f, stiffness = 500f)) + fadeIn(),
                exit = shrinkHorizontally(spring(stiffness = 700f), clip = false) + scaleOut() + fadeOut(tween(90))
            ) {
                FilledIconButton(
                    onClick = onNewNote,
                    shapes = IconButtonDefaults.shapes(shape = RoundedCornerShape(20.dp), pressedShape = RoundedCornerShape(12.dp)),
                    modifier = Modifier.padding(start = 8.dp).size(DockHeight).shadow(12.dp, RoundedCornerShape(20.dp))
                ) { Icon(Icons.Rounded.Add, "New note", Modifier.size(26.dp)) }
            }
        }
    }
}
