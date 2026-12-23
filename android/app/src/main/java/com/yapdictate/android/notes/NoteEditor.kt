package com.yapdictate.android.notes

import androidx.compose.animation.animateColorAsState
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.FastOutSlowInEasing
import androidx.compose.animation.core.LinearEasing
import androidx.compose.animation.core.animateDpAsState
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.spring
import androidx.compose.animation.core.tween
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.ScrollState
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.gestures.waitForUpOrCancellation
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.input.TextFieldLineLimits
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.FormatListBulleted
import androidx.compose.material.icons.automirrored.rounded.Undo
import androidx.compose.material.icons.rounded.BorderColor
import androidx.compose.material.icons.rounded.Checklist
import androidx.compose.material.icons.rounded.FormatBold
import androidx.compose.material.icons.rounded.FormatItalic
import androidx.compose.material.icons.rounded.FormatListNumbered
import androidx.compose.material.icons.rounded.FormatUnderlined
import androidx.compose.material.icons.rounded.StrikethroughS
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.BlendMode
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.CompositingStrategy
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.PathMeasure
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.drawscope.DrawScope
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.drawscope.scale
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.FirstBaseline
import androidx.compose.ui.layout.layout
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.text.TextLayoutResult
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.yapdictate.android.core.NoteList
import com.yapdictate.android.core.NoteStyle
import com.yapdictate.android.core.NoteText
import kotlin.math.roundToInt
import kotlinx.coroutines.launch
import kotlin.math.PI
import kotlin.math.cos
import kotlin.math.sin

/** Room enough between lines for a thumb to tell their boxes apart. */
private val LineHeight = 27.sp
private val BoxSide = 18.dp
private val BoxReach = 34.dp

/** Writes in [editing]. The same one in the keyboard's note card and in the app. */
@Composable
fun NoteEditor(
    editing: NoteEditing,
    ink: NoteInk,
    placeholder: String,
    modifier: Modifier = Modifier,
    enabled: Boolean = true,
    focus: FocusRequester = remember { FocusRequester() },
    scroll: ScrollState = rememberScrollState(),
    onTick: (done: Boolean) -> Unit = {},
) {
    var layout by remember { mutableStateOf<(() -> TextLayoutResult?)?>(null) }
    val scope = rememberCoroutineScope()
    val pop = remember { Animatable(1f) }
    var popping by remember { mutableStateOf(-1) }
    val ticked by rememberUpdatedState(onTick)

    val sweep = remember { Animatable(1f) }
    LaunchedEffect(editing.swept) {
        if (editing.swept == null) return@LaunchedEffect
        sweep.snapTo(0f)
        sweep.animateTo(1f, tween(260, easing = FastOutSlowInEasing))
    }

    Box(
        modifier
            .clipToBounds()
            .graphicsLayer { compositingStrategy = if (scroll.value > 0) CompositingStrategy.Offscreen else CompositingStrategy.Auto }
            .drawWithContent {
                drawContent()
                // What's scrolled off fades out at the top, instead of being cut through.
                val edge = 18.dp.toPx()
                val gone = (scroll.value / edge).coerceAtMost(1f)
                if (gone > 0f) drawRect(
                    Brush.verticalGradient(listOf(Color.Black.copy(alpha = 1f - gone), Color.Black), endY = edge),
                    size = Size(size.width, edge), blendMode = BlendMode.DstIn
                )
            }
    ) {
        // The marker, under the words.
        Canvas(Modifier.fillMaxSize()) {
            val result = layout?.invoke() ?: return@Canvas
            val length = result.layoutInput.text.length
            for (m in editing.marks) if (m.style == NoteStyle.Highlight && m.start < length) {
                marker(result, m.start, minOf(m.end, length), if (m == editing.swept) sweep.value else 1f, scroll.value, ink.highlight)
            }
        }
        BasicTextField(
            state = editing.text,
            enabled = enabled,
            inputTransformation = editing.input,
            outputTransformation = remember(editing, ink) { editing.look(ink) },
            textStyle = MaterialTheme.typography.bodyLarge.copy(color = ink.text, fontSize = 16.sp, lineHeight = LineHeight),
            cursorBrush = SolidColor(ink.accent),
            keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.Sentences, autoCorrectEnabled = true),
            lineLimits = TextFieldLineLimits.MultiLine(),
            scrollState = scroll,
            onTextLayout = { layout = it },
            decorator = { field ->
                // Where the title goes, and where the rest does, until there's something there.
                val faint = MaterialTheme.typography.bodyLarge.copy(fontSize = 16.sp, lineHeight = LineHeight, color = ink.text.copy(alpha = 0.45f))
                if (editing.titleIsEmpty) Text(
                    "Title", style = faint.copy(fontSize = 25.sp, fontWeight = FontWeight.Bold, letterSpacing = (-0.3).sp, color = ink.text.copy(alpha = 0.32f)),
                    modifier = Modifier.onLine(scroll) { layout?.invoke()?.getLineBaseline(0) }
                )
                if (editing.bodyIsEmpty) Text(
                    placeholder, style = faint,
                    modifier = Modifier.onLine(scroll) { layout?.invoke()?.let { it.getLineBaseline(it.lineCount - 1) } }
                )
                field()
            },
            modifier = Modifier
                .fillMaxSize()
                .focusRequester(focus)
                .pointerInput(editing) {
                    // A tap on a box ticks it; anything else is for the text.
                    awaitEachGesture {
                        val down = awaitFirstDown(requireUnconsumed = false, pass = PointerEventPass.Initial)
                        val result = layout?.invoke() ?: return@awaitEachGesture
                        val y = down.position.y + scroll.value
                        val line = result.getLineForVerticalPosition(y)
                        val start = result.getLineStart(line)
                        val text = editing.text.text
                        val box = start <= text.length && NoteText.lineStart(text, start) == start &&
                            NoteText.prefix(text, start)?.kind.let { it == NoteList.Todo || it == NoteList.Done } &&
                            y in result.getLineTop(line)..result.getLineBottom(line) && down.position.x < BoxReach.toPx()
                        if (!box) return@awaitEachGesture
                        down.consume()
                        waitForUpOrCancellation(PointerEventPass.Initial)?.let {
                            it.consume()
                            val done = editing.tick(start)
                            popping = start
                            scope.launch {
                                pop.snapTo(0f)
                                pop.animateTo(1f, tween(520, easing = LinearEasing))
                            }
                            ticked(done)
                        }
                    }
                }
        )
        // The boxes, drawn over the characters that stand for them.
        Canvas(Modifier.fillMaxSize()) {
            val result = layout?.invoke() ?: return@Canvas
            val text = editing.text.text
            if (result.layoutInput.text.length != text.length) return@Canvas
            NoteText.eachLine(text) { start, _ ->
                val kind = NoteText.prefix(text, start)?.kind
                if (kind != NoteList.Todo && kind != NoteList.Done) return@eachLine
                // Level with the middle of the small letters beside it.
                val middle = result.getLineBaseline(result.getLineForOffset(start)) - 5.4.sp.toPx()
                val centre = Offset(BoxSide.toPx() / 2 + 1.dp.toPx(), middle - scroll.value)
                if (centre.y < -BoxSide.toPx() || centre.y > size.height + BoxSide.toPx()) return@eachLine
                tickBox(centre, kind == NoteList.Done, if (popping == start) pop.value else 1f, ink)
            }
        }
    }
}

/** Puts a text where the words that replace it will be: on the line whose [baseline] this is. */
private fun Modifier.onLine(scroll: ScrollState, baseline: () -> Float?) = layout { text, constraints ->
    val placed = text.measure(constraints)
    layout(placed.width, placed.height) {
        val at = baseline() ?: return@layout
        placed.place(0, (at - placed[FirstBaseline]).roundToInt() - scroll.value)
    }
}

/** A stroke of the marker behind the words from [start] to [end], drawn [t] of the way. */
private fun DrawScope.marker(result: TextLayoutResult, start: Int, end: Int, t: Float, scroll: Int, colour: Color) {
    val first = result.getLineForOffset(start)
    val last = result.getLineForOffset(end - 1)
    for (line in first..last) {
        val from = maxOf(start, result.getLineStart(line))
        val to = minOf(end, result.getLineEnd(line, visibleEnd = true))
        if (to <= from) continue
        val left = result.getHorizontalPosition(from, true) - 3.dp.toPx()
        val right = result.getBoundingBox(to - 1).right + 3.dp.toPx()
        // As tall as the letters it's behind, whatever the line's height.
        val letters = result.layoutInput.text.spanStyles.lastOrNull { it.start <= from && it.end > from && it.item.fontSize.isSp }?.item?.fontSize ?: 16.sp
        val base = result.getLineBaseline(line) - scroll
        val top = base - letters.toPx() * 0.86f
        // One line after another, as a hand would.
        val along = ((t * (last - first + 1)) - (line - first)).coerceIn(0f, 1f)
        if (along == 0f) return
        drawRoundRect(colour, Offset(left, top), Size((right - left) * along, base + letters.toPx() * 0.3f - top), CornerRadius(5.dp.toPx()))
    }
}

/** A box at [centre], [t] of the way through changing to [done], with a small burst as it's ticked. */
private fun DrawScope.tickBox(centre: Offset, done: Boolean, t: Float, ink: NoteInk) {
    val side = BoxSide.toPx()
    // Squeezed, then sprung a little past its size.
    val spring = if (t >= 1f) 1f else 1f - 0.34f * cos(t * PI.toFloat() * 2.6f) * (1f - t) * (1f - t)
    val filled = if (done) (t / 0.35f).coerceAtMost(1f) else 1f - (t / 0.35f).coerceAtMost(1f)
    val corner = CornerRadius(side * (0.32f + 0.18f * filled))
    val topLeft = centre - Offset(side / 2, side / 2)
    scale(spring, centre) {
        if (filled < 1f) drawRoundRect(ink.text.copy(alpha = 0.6f), topLeft, Size(side, side), corner, style = Stroke(1.8.dp.toPx()))
        if (filled > 0f) {
            scale(0.4f + 0.6f * filled, centre) { drawRoundRect(ink.accent, topLeft, Size(side, side), corner, alpha = filled) }
            val tick = Path().apply {
                moveTo(topLeft.x + side * 0.27f, topLeft.y + side * 0.53f)
                lineTo(topLeft.x + side * 0.43f, topLeft.y + side * 0.69f)
                lineTo(topLeft.x + side * 0.74f, topLeft.y + side * 0.34f)
            }
            val drawn = if (done) ((t - 0.15f) / 0.3f).coerceIn(0f, 1f) else 0f
            val part = Path()
            PathMeasure().apply { setPath(tick, false) }.let { it.getSegment(0f, it.length * drawn, part) }
            drawPath(part, inkOn(ink.accent), style = Stroke(2.2.dp.toPx(), cap = StrokeCap.Round, join = StrokeJoin.Round))
        }
    }
    if (done && t < 1f) {
        val out = 1f - (1f - t) * (1f - t)
        repeat(8) { i ->
            val angle = i * PI.toFloat() / 4 + 0.3f
            val far = side * (0.6f + (if (i % 2 == 0) 0.75f else 0.5f) * out)
            drawCircle(ink.accent, (if (i % 2 == 0) 2.2f else 1.5f).dp.toPx() * (1f - t), centre + Offset(cos(angle), sin(angle)) * far, alpha = 1f - t)
        }
    }
}

private fun inkOn(c: Color) = if (0.299f * c.red + 0.587f * c.green + 0.114f * c.blue > 0.55f) Color.Black.copy(alpha = 0.85f) else Color.White

// ---------- formatting ----------

/**
 * Everything you can do to the text, ten across so each sits over a key of the top row. A button
 * squares off when it's on. Hold undo to go forward again.
 */
@Composable
fun NoteTools(editing: NoteEditing, paper: NotePaper, modifier: Modifier = Modifier, feel: (on: Boolean) -> Unit) {
    val styles = editing.styles
    val list = editing.list
    fun toggle(style: NoteStyle) { feel(style !in styles); editing.toggle(style) }
    fun make(kind: NoteList) { feel(kind != list); editing.setList(kind) }

    Row(modifier, verticalAlignment = Alignment.CenterVertically) {
        val line = when {
            NoteStyle.Title in styles -> 2
            NoteStyle.Heading in styles -> 1
            else -> 0
        }
        Tool(paper, line > 0, listOf("Normal text", "Heading", "Title")[line], onClick = {
            // Normal, then title, then heading, and round again.
            feel(line != 1)
            editing.setLine(when (line) { 0 -> NoteStyle.Title; 2 -> NoteStyle.Heading; else -> null })
        }) { colour ->
            val size by animateFloatAsState(if (line == 2) 19f else if (line == 1) 16f else 13.5f, spring(dampingRatio = 0.45f, stiffness = 700f), label = "Aa")
            Text("Aa", fontSize = size.sp, fontWeight = if (line == 2) FontWeight.Black else if (line == 1) FontWeight.Bold else FontWeight.Medium, color = colour, maxLines = 1)
        }
        IconTool(paper, NoteStyle.Bold in styles, "Bold", Icons.Rounded.FormatBold) { toggle(NoteStyle.Bold) }
        IconTool(paper, NoteStyle.Italic in styles, "Italic", Icons.Rounded.FormatItalic) { toggle(NoteStyle.Italic) }
        IconTool(paper, NoteStyle.Underline in styles, "Underline", Icons.Rounded.FormatUnderlined) { toggle(NoteStyle.Underline) }
        IconTool(paper, NoteStyle.Strike in styles, "Strikethrough", Icons.Rounded.StrikethroughS) { toggle(NoteStyle.Strike) }
        IconTool(paper, NoteStyle.Highlight in styles, "Highlight", Icons.Rounded.BorderColor) { toggle(NoteStyle.Highlight) }
        IconTool(paper, list == NoteList.Bullet, "Bullets", Icons.AutoMirrored.Rounded.FormatListBulleted) { make(NoteList.Bullet) }
        IconTool(paper, list == NoteList.Number, "Numbers", Icons.Rounded.FormatListNumbered) { make(NoteList.Number) }
        IconTool(paper, list == NoteList.Todo || list == NoteList.Done, "Checklist", Icons.Rounded.Checklist) { make(NoteList.Todo) }
        IconTool(
            paper, false, "Undo, hold to redo", Icons.AutoMirrored.Rounded.Undo, enabled = editing.canUndo || editing.canRedo,
            onHold = { if (editing.canRedo) { feel(true); editing.redo() } }
        ) { if (editing.canUndo) { feel(false); editing.undo() } }
    }
}

@Composable
private fun RowScope.IconTool(
    paper: NotePaper, on: Boolean, name: String, icon: ImageVector, enabled: Boolean = true,
    onHold: (() -> Unit)? = null, onClick: () -> Unit,
) = Tool(paper, on, name, onClick, onHold) { colour ->
    Icon(icon, null, Modifier.size(20.dp), tint = if (enabled) colour else colour.copy(alpha = 0.3f))
}

@Composable
private fun RowScope.Tool(
    paper: NotePaper, on: Boolean, name: String, onClick: () -> Unit, onHold: (() -> Unit)? = null,
    content: @Composable (Color) -> Unit,
) {
    var pressed by remember { mutableStateOf(false) }
    val click by rememberUpdatedState(onClick)
    val hold by rememberUpdatedState(onHold)
    val scale by animateFloatAsState(if (pressed) 0.82f else 1f, spring(dampingRatio = 0.42f, stiffness = 1_400f), label = "tool")
    val corner by animateDpAsState(if (on) 10.dp else 17.dp, spring(dampingRatio = 0.5f, stiffness = 900f), label = "corner")
    val back by animateColorAsState(if (on) paper.ink.accent else paper.ink.accent.copy(alpha = 0f), tween(140), label = "back")
    val colour by animateColorAsState(if (on) inkOn(paper.ink.accent) else paper.ink.text.copy(alpha = 0.82f), tween(140), label = "ink")
    Box(
        Modifier
            .weight(1f)
            .fillMaxHeight()
            .pointerInput(Unit) {
                detectTapGestures(
                    onPress = { pressed = true; tryAwaitRelease(); pressed = false },
                    onLongPress = { hold?.invoke() ?: click() },
                    onTap = { click() }
                )
            }
            .clearAndSetSemantics {
                contentDescription = name
                selected = on
                onClick { click(); true }
            },
        contentAlignment = Alignment.Center
    ) {
        Box(
            Modifier
                .size(34.dp)
                .graphicsLayer { scaleX = scale; scaleY = scale }
                .clip(RoundedCornerShape(corner))
                .background(back),
            contentAlignment = Alignment.Center
        ) { content(colour) }
    }
}
