package com.yapdictate.android.ime

import android.graphics.Paint
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.Spring
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.spring
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.waitForUpOrCancellation
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.Backspace
import androidx.compose.material.icons.rounded.ChevronLeft
import androidx.compose.material.icons.rounded.EmojiEmotions
import androidx.compose.material.icons.rounded.EmojiEvents
import androidx.compose.material.icons.rounded.EmojiFlags
import androidx.compose.material.icons.rounded.EmojiFoodBeverage
import androidx.compose.material.icons.rounded.EmojiNature
import androidx.compose.material.icons.rounded.EmojiObjects
import androidx.compose.material.icons.rounded.EmojiPeople
import androidx.compose.material.icons.rounded.EmojiSymbols
import androidx.compose.material.icons.rounded.EmojiTransportation
import androidx.compose.material.icons.outlined.PushPin
import androidx.compose.material.icons.rounded.PushPin
import androidx.compose.material.icons.rounded.Schedule
import androidx.compose.material.icons.rounded.Search
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.drawscope.drawIntoCanvas
import androidx.compose.ui.graphics.drawscope.scale
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.nativeCanvas
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.input.pointer.PointerEventTimeoutCancellationException
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.layout.positionInRoot
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.zIndex
import com.yapdictate.android.service.YapHaptic
import com.yapdictate.android.yap
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.drop
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlin.math.roundToInt

private val CellHeight = 48.dp
private val MinCellWidth = 48.dp
private val HeaderHeight = 26.dp
private val BarHeight = 44.dp
private val ToneItem = 42.dp
private const val HOLD_MS = 320L

/** What's offered over a held emoji: its skin tones, or three at once, and after those a pin. */
data class TonePopupState(val anchor: Rect, val options: List<String>, val selected: Int, val pinned: Boolean)

private val groupIcons: Map<EmojiGroup, ImageVector> = mapOf(
    EmojiGroup.Recent to Icons.Rounded.Schedule,
    EmojiGroup.Smileys to Icons.Rounded.EmojiEmotions,
    EmojiGroup.People to Icons.Rounded.EmojiPeople,
    EmojiGroup.Animals to Icons.Rounded.EmojiNature,
    EmojiGroup.Food to Icons.Rounded.EmojiFoodBeverage,
    EmojiGroup.Activities to Icons.Rounded.EmojiEvents,
    EmojiGroup.Travel to Icons.Rounded.EmojiTransportation,
    EmojiGroup.Objects to Icons.Rounded.EmojiObjects,
    EmojiGroup.Symbols to Icons.Rounded.EmojiSymbols,
    EmojiGroup.Flags to Icons.Rounded.EmojiFlags,
)

/** A line of the drawer: a group's title, or a row of its emoji. */
private class Line(val group: EmojiGroup, val emoji: List<Emoji>?)

/**
 * Every emoji in one long scroll, with the groups along the bottom. Tap for one, or hold to pin it,
 * pick its skin tone, or get three. Slide along the groups to fly through.
 */
@Composable
internal fun EmojiDrawer(ime: YapInputMethodService, onTones: (TonePopupState?) -> Unit) {
    val catalog = EmojiCatalog.shared.collectAsState().value ?: return
    var tone by remember { mutableIntStateOf(EmojiHistory.tone) }
    var pinned by remember { mutableStateOf(EmojiHistory.pinned) }
    val list = rememberLazyListState()
    val scope = rememberCoroutineScope()

    Column(Modifier.fillMaxSize()) {
        BoxWithConstraints(Modifier.weight(1f).fillMaxWidth()) {
            val columns = ((maxWidth - 8.dp) / MinCellWidth).toInt().coerceIn(6, 18)
            val lines = remember(catalog, columns, pinned) {
                buildList {
                    // As it was on opening: nothing moves under your finger while you pick.
                    val shelf = EmojiHistory.shelf(columns * 2).mapNotNull(catalog::find).distinct()
                    for (group in EmojiGroup.entries) {
                        val emoji = if (group == EmojiGroup.Recent) shelf else catalog.groups[group].orEmpty()
                        if (emoji.isEmpty()) continue
                        add(Line(group, null))
                        emoji.chunked(columns).forEach { add(Line(group, it)) }
                    }
                }
            }
            val starts = remember(lines) {
                lines.withIndex().filter { it.value.emoji == null }.associate { it.value.group to it.index }
            }
            val current by remember(lines) { derivedStateOf { lines[list.firstVisibleItemIndex.coerceIn(lines.indices)].group } }

            LaunchedEffect(lines) {
                snapshotFlow { current }.drop(1).collect { ime.yap.haptics.play(YapHaptic.DETENT) }
            }

            Column(Modifier.fillMaxSize()) {
                LazyColumn(
                    state = list,
                    modifier = Modifier.weight(1f).fillMaxWidth(),
                    contentPadding = PaddingValues(horizontal = 4.dp),
                ) {
                    items(lines.size, contentType = { lines[it].emoji == null }) { i ->
                        val line = lines[i]
                        if (line.emoji == null) GroupTitle(line.group, pinned.isNotEmpty())
                        else EmojiRow(
                            ime, line.emoji, columns, tone, onTones,
                            marked = if (line.group == EmojiGroup.Recent) pinned else emptyList(),
                            onTone = {
                                tone = it
                                EmojiHistory.preferTone(it)
                            },
                            onPin = {
                                ime.yap.haptics.play(if (EmojiHistory.togglePin(it)) YapHaptic.CLUNK else YapHaptic.UNDO)
                                pinned = EmojiHistory.pinned
                            }
                        )
                    }
                }
                EmojiBar(ime, starts.keys.toList(), current) { group ->
                    scope.launch { list.scrollToItem(starts.getValue(group)) }
                }
            }
        }
    }
}

@Composable
private fun GroupTitle(group: EmojiGroup, pins: Boolean) {
    Box(Modifier.fillMaxWidth().height(HeaderHeight).padding(horizontal = 10.dp), contentAlignment = Alignment.CenterStart) {
        Text(
            // Until you've used some, the first row is everyone's favourites, not yours.
            when {
                group != EmojiGroup.Recent -> group.title
                pins -> "Pinned & recent"
                EmojiHistory.recent.isEmpty() -> "Popular"
                else -> group.title
            },
            style = MaterialTheme.typography.labelMedium,
            fontWeight = FontWeight.SemiBold,
            color = MaterialTheme.colorScheme.onSurfaceVariant
        )
    }
}

/** One row, drawn and touched as a whole so a fast fling has next to nothing to build. */
@Composable
private fun EmojiRow(
    ime: YapInputMethodService,
    emoji: List<Emoji>,
    columns: Int,
    tone: Int,
    onTones: (TonePopupState?) -> Unit,
    marked: List<String>,
    onTone: (Int) -> Unit,
    onPin: (String) -> Unit,
) {
    val scope = rememberCoroutineScope()
    val pop = remember { Animatable(1f) }
    var held by remember { mutableIntStateOf(-1) }
    var pressing by remember { mutableStateOf(false) }
    var origin by remember { mutableStateOf(Offset.Zero) }
    val currentTone by rememberUpdatedState(tone)
    val paint = emojiPaint(30f)
    val highlight = MaterialTheme.colorScheme.primary.copy(alpha = 0.14f)
    val pinColour = MaterialTheme.colorScheme.primary

    /** Squash, then spring back past full size. */
    fun bounce() = scope.launch {
        pop.snapTo(0.72f)
        pop.animateTo(1f, spring(dampingRatio = 0.38f, stiffness = 900f))
    }

    Row(
        Modifier
            .fillMaxWidth()
            .height(CellHeight)
            .onGloballyPositioned { origin = it.positionInRoot() }
            .drawBehind {
                val cell = size.width / columns
                val baseline = size.height / 2 - (paint.descent() + paint.ascent()) / 2
                drawIntoCanvas { canvas ->
                    emoji.forEachIndexed { i, e ->
                        val x = cell * (i + 0.5f)
                        if (e.text in marked) drawCircle(pinColour, 3.dp.toPx(), Offset(x + 17.dp.toPx(), size.height / 2 - 16.dp.toPx()))
                        val text = e.inTone(tone)
                        if (i != held) canvas.nativeCanvas.drawText(text, x, baseline, paint)
                        else {
                            val s = pop.value
                            if (pressing) drawCircle(highlight, radius = size.height * 0.48f, center = Offset(x, size.height / 2))
                            scale(s, Offset(x, size.height / 2)) { canvas.nativeCanvas.drawText(text, x, baseline, paint) }
                        }
                    }
                }
            }
            .pointerInput(emoji, columns) {
                awaitEachGesture {
                    val down = awaitFirstDown()
                    val cell = size.width / columns.toFloat()
                    val i = (down.position.x / cell).toInt()
                    val picked = emoji.getOrNull(i) ?: return@awaitEachGesture
                    held = i
                    pressing = true
                    scope.launch { pop.animateTo(0.82f, spring(stiffness = 3_000f)) }

                    val up = try {
                        withTimeout(HOLD_MS) { waitForUpOrCancellation() }
                    } catch (_: PointerEventTimeoutCancellationException) {
                        // Held. From here the row has the finger, so the list stays put.
                        pressing = false
                        ime.yap.haptics.play(YapHaptic.THOCK)
                        val anchor = Rect(origin + Offset(cell * i, 0f), Size(cell, size.height.toFloat()))
                        val options = if (picked.hasTones) List(Emoji.TONES, picked::inTone) else listOf(picked.text, picked.text.repeat(3))
                        val pin = options.size
                        val isPinned = picked.text in EmojiHistory.pinned
                        val item = ToneItem.toPx()
                        val left = toneTrayLeft(anchor.center.x, item, options.size + 1, size.width + 2 * origin.x)
                        var selected = if (picked.hasTones) currentTone else 0
                        onTones(TonePopupState(anchor, options, selected, isPinned))
                        val lifted = holdUntilLifted { x ->
                            val over = ((x + origin.x - left) / item).toInt().coerceIn(0, pin)
                            // Nothing changes until the finger moves off the emoji it came down on.
                            if (over != selected && kotlin.math.abs(x - down.position.x) > viewConfiguration.touchSlop) {
                                selected = over
                                onTones(TonePopupState(anchor, options, selected, isPinned))
                                ime.yap.haptics.play(YapHaptic.DETENT)
                            }
                        }
                        onTones(null)
                        if (lifted && selected == pin) onPin(picked.text)
                        else if (lifted) {
                            if (picked.hasTones) onTone(selected)
                            ime.insertEmoji(options[selected])
                        }
                        bounce()
                        return@awaitEachGesture
                    }
                    pressing = false
                    if (up != null) {
                        up.consume()
                        ime.insertEmoji(picked.inTone(currentTone))
                        bounce()
                    } else scope.launch { pop.animateTo(1f) }
                }
            }
    ) {
        // The row draws itself; these are what TalkBack finds.
        for (e in emoji) Box(
            Modifier.width(0.dp).weight(1f).fillMaxHeight().clearAndSetSemantics {
                contentDescription = e.name
                onClick { ime.insertEmoji(e.inTone(tone)); true }
            }
        )
        if (emoji.size < columns) Spacer(Modifier.weight((columns - emoji.size).toFloat()))
    }
}

/** Keeps every move of a held finger from the list below; true if it lifted and wasn't taken away. */
private suspend fun androidx.compose.ui.input.pointer.AwaitPointerEventScope.holdUntilLifted(onMove: (Float) -> Unit): Boolean {
    while (true) {
        val change = awaitPointerEvent().changes.first()
        val taken = change.isConsumed
        change.consume()
        if (!change.pressed) return !taken
        onMove(change.position.x)
    }
}

/** Back to the letters, the groups, and delete, where the thumb already is. */
@Composable
private fun EmojiBar(ime: YapInputMethodService, groups: List<EmojiGroup>, current: EmojiGroup, onGroup: (EmojiGroup) -> Unit) {
    val colors = MaterialTheme.colorScheme
    Row(
        Modifier.fillMaxWidth().height(BarHeight).padding(horizontal = 4.dp, vertical = 4.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(4.dp)
    ) {
        Box(
            Modifier
                .width(52.dp)
                .fillMaxHeight()
                .clip(RoundedCornerShape(12.dp))
                .background(colors.secondaryContainer)
                .clickable(onClickLabel = "Back to letters") {
                    ime.haptic()
                    ime.closeDrawer()
                },
            contentAlignment = Alignment.Center
        ) {
            Text("ABC", style = MaterialTheme.typography.labelLarge, fontWeight = FontWeight.SemiBold, color = colors.onSecondaryContainer)
        }

        val at = groups.indexOf(current).coerceAtLeast(0)
        val slide by animateFloatAsState(at.toFloat(), spring(dampingRatio = 0.7f, stiffness = Spring.StiffnessMedium), label = "group")
        val pick by rememberUpdatedState(onGroup)
        val shown by rememberUpdatedState(at)
        Row(
            Modifier
                .weight(1f)
                .fillMaxHeight()
                .drawBehind {
                    val w = size.width / groups.size
                    val side = minOf(w + 4.dp.toPx(), size.height)
                    drawRoundRect(
                        colors.primaryContainer,
                        topLeft = Offset(w * (slide + 0.5f) - side / 2, (size.height - side) / 2),
                        size = Size(side, side),
                        cornerRadius = androidx.compose.ui.geometry.CornerRadius(side / 2)
                    )
                }
                .pointerInput(groups) {
                    awaitEachGesture {
                        var last = -1
                        fun go(x: Float) {
                            val i = (x / (size.width / groups.size)).toInt().coerceIn(groups.indices)
                            if (i == last) return
                            // The drawer ticks as a new group arrives; tapping the same one again ticks here.
                            if (i == shown) ime.tick()
                            last = i
                            pick(groups[i])
                        }
                        val down = awaitFirstDown()
                        down.consume()
                        go(down.position.x)
                        holdUntilLifted(::go)
                    }
                },
            verticalAlignment = Alignment.CenterVertically
        ) {
            for (group in groups) {
                Box(
                    Modifier.weight(1f).fillMaxHeight().clearAndSetSemantics {
                        contentDescription = group.title
                        onClick { onGroup(group); true }
                    },
                    contentAlignment = Alignment.Center
                ) {
                    Icon(
                        groupIcons.getValue(group), null, Modifier.size(20.dp),
                        tint = if (group == current) colors.onPrimaryContainer else colors.onSurfaceVariant
                    )
                }
            }
        }

        val scope = rememberCoroutineScope()
        var deleting by remember { mutableStateOf(false) }
        Box(
            Modifier
                .width(52.dp)
                .fillMaxHeight()
                .clip(RoundedCornerShape(12.dp))
                .background(if (deleting) colors.errorContainer else colors.secondaryContainer)
                .pointerInput(ime) {
                    awaitEachGesture {
                        awaitFirstDown().consume()
                        deleting = true
                        ime.haptic()
                        ime.backspace()
                        val repeating = scope.launch {
                            delay(380)
                            while (true) {
                                ime.backspace()
                                ime.tick()
                                delay(70)
                            }
                        }
                        try {
                            holdUntilLifted { }
                        } finally {
                            repeating.cancel()
                            deleting = false
                        }
                    }
                }
                .clearAndSetSemantics {
                    contentDescription = "Delete"
                    onClick { ime.backspace(); true }
                },
            contentAlignment = Alignment.Center
        ) {
            Icon(
                Icons.AutoMirrored.Outlined.Backspace, null, Modifier.size(19.dp),
                tint = if (deleting) colors.onErrorContainer else colors.onSecondaryContainer
            )
        }
    }
}

/** Where the tone tray starts, centred over the emoji but kept on screen. */
private fun toneTrayLeft(center: Float, item: Float, count: Int, screen: Float): Float {
    val width = item * count
    return (center - width / 2).coerceIn(item * 0.2f, maxOf(item * 0.2f, screen - width - item * 0.2f))
}

@Composable
internal fun ToneTray(tray: TonePopupState, origin: Offset, widthPx: Int) {
    val colors = MaterialTheme.colorScheme
    val density = LocalDensity.current
    val item = with(density) { ToneItem.toPx() }
    val height = 52.dp
    val x = toneTrayLeft(tray.anchor.center.x, item, tray.options.size + 1, widthPx.toFloat()) - origin.x
    val y = (tray.anchor.top - origin.y - with(density) { (height + 6.dp).toPx() }).coerceAtLeast(with(density) { 4.dp.toPx() })
    Row(
        Modifier
            .offset { IntOffset(x.roundToInt(), y.roundToInt()) }
            .height(height)
            .zIndex(12f)
            .shadow(10.dp, RoundedCornerShape(20.dp))
            .clip(RoundedCornerShape(20.dp))
            .background(colors.surfaceContainerHighest),
        verticalAlignment = Alignment.CenterVertically
    ) {
        tray.options.forEachIndexed { i, option ->
            val selected = i == tray.selected
            val scale by animateFloatAsState(if (selected) 1.18f else 0.94f, spring(dampingRatio = 0.5f, stiffness = 1_400f), label = "tone")
            // Three at once have to share the space of one.
            val paint = emojiPaint(if (i == 1 && tray.options.size == 2) 13f else 28f)
            Box(
                Modifier
                    .size(ToneItem)
                    .padding(2.dp)
                    .clip(RoundedCornerShape(14.dp))
                    .background(if (selected) colors.primaryContainer else Color.Transparent)
                    .drawBehind {
                        scale(scale) {
                            drawIntoCanvas {
                                it.nativeCanvas.drawText(option, size.width / 2, size.height / 2 - (paint.descent() + paint.ascent()) / 2, paint)
                            }
                        }
                    }
            )
        }
        val onPin = tray.selected == tray.options.size
        val grow by animateFloatAsState(if (onPin) 1.18f else 1f, spring(dampingRatio = 0.5f, stiffness = 1_400f), label = "pin")
        Box(
            Modifier.size(ToneItem).padding(2.dp).clip(RoundedCornerShape(14.dp)).background(if (onPin) colors.primaryContainer else Color.Transparent),
            contentAlignment = Alignment.Center
        ) {
            Icon(
                if (tray.pinned) Icons.Rounded.PushPin else Icons.Outlined.PushPin, null,
                Modifier.size(20.dp).graphicsLayer { scaleX = grow; scaleY = grow },
                tint = if (onPin) colors.onPrimaryContainer else colors.primary
            )
        }
    }
}

/** What to tap to look for an emoji. */
@Composable
internal fun EmojiSearchPill(ime: YapInputMethodService) {
    val colors = MaterialTheme.colorScheme
    Row(
        Modifier
            .fillMaxWidth()
            .height(36.dp)
            .clip(CircleShape)
            .background(colors.surfaceContainerHighest)
            .clickable(onClickLabel = "Search emoji") { ime.searchEmoji() }
            .padding(horizontal = 12.dp),
        verticalAlignment = Alignment.CenterVertically
    ) {
        Icon(Icons.Rounded.Search, null, Modifier.size(18.dp), tint = colors.onSurfaceVariant)
        Spacer(Modifier.width(8.dp))
        Text("Search emoji", style = MaterialTheme.typography.bodyMedium, color = colors.onSurfaceVariant, maxLines = 1)
    }
}

/** What's being typed to find an emoji, and what it finds, over the letters. */
@Composable
internal fun EmojiSearchRow(ime: YapInputMethodService, query: String) {
    val colors = MaterialTheme.colorScheme
    val catalog by EmojiCatalog.shared.collectAsState()
    var found by remember { mutableStateOf<List<Emoji>?>(null) }
    val row = rememberLazyListState()
    LaunchedEffect(query, catalog) {
        val c = catalog ?: return@LaunchedEffect
        found = withContext(Dispatchers.Default) {
            if (query.isBlank()) EmojiHistory.shelf(16).mapNotNull(c::find) else c.search(query, EmojiHistory.recent)
        }
        row.scrollToItem(0)
    }
    Row(Modifier.fillMaxSize(), verticalAlignment = Alignment.CenterVertically) {
        Box(
            Modifier.fillMaxHeight().width(32.dp).clip(RoundedCornerShape(14.dp)).clickable {
                ime.haptic()
                ime.closeEmojiSearch()
            },
            contentAlignment = Alignment.Center
        ) {
            Icon(Icons.Rounded.ChevronLeft, "Back to all emoji", Modifier.size(22.dp), tint = colors.onSurfaceVariant)
        }
        Row(
            Modifier
                .height(36.dp)
                .widthIn(min = 76.dp, max = 150.dp)
                .clip(CircleShape)
                .background(colors.surfaceContainerHighest)
                .padding(horizontal = 12.dp),
            verticalAlignment = Alignment.CenterVertically
        ) {
            if (query.isEmpty()) {
                Caret()
                Text("Search", style = MaterialTheme.typography.bodyMedium, color = colors.onSurfaceVariant.copy(alpha = 0.7f), maxLines = 1)
            } else {
                Text(
                    query, style = MaterialTheme.typography.bodyMedium, color = colors.onSurface,
                    maxLines = 1, overflow = TextOverflow.StartEllipsis, modifier = Modifier.weight(1f, fill = false)
                )
                Caret()
            }
        }
        val results = found
        if (results != null && results.isEmpty()) {
            Text(
                "Nothing for that",
                style = MaterialTheme.typography.bodyMedium,
                color = colors.onSurfaceVariant,
                maxLines = 1,
                modifier = Modifier.padding(start = 12.dp)
            )
        } else LazyRow(state = row, modifier = Modifier.weight(1f), contentPadding = PaddingValues(horizontal = 4.dp)) {
            items(results.orEmpty(), key = { it.text }) { emoji ->
                val text = emoji.inTone(EmojiHistory.tone)
                val paint = emojiPaint(27f)
                Box(
                    Modifier
                        .animateItem()
                        .size(42.dp, 44.dp)
                        .clip(RoundedCornerShape(14.dp))
                        .clickable(onClickLabel = emoji.name) { ime.insertEmoji(text) }
                        .drawBehind {
                            drawIntoCanvas {
                                it.nativeCanvas.drawText(text, size.width / 2, size.height / 2 - (paint.descent() + paint.ascent()) / 2, paint)
                            }
                        }
                        .clearAndSetSemantics {
                            contentDescription = emoji.name
                            onClick { ime.insertEmoji(text); true }
                        }
                )
            }
        }
    }
}

@Composable
private fun Caret() = Box(
    Modifier.padding(horizontal = 1.dp).size(2.dp, 17.dp).clip(CircleShape).background(MaterialTheme.colorScheme.primary)
)

@Composable
internal fun emojiPaint(sp: Float): Paint {
    val px = with(LocalDensity.current) { sp.sp.toPx() }
    return remember(px) {
        Paint(Paint.ANTI_ALIAS_FLAG).apply {
            textSize = px
            textAlign = Paint.Align.CENTER
        }
    }
}
