package com.yapdictate.android.ime

import android.view.inputmethod.EditorInfo
import androidx.compose.animation.animateColorAsState
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.animateDpAsState
import androidx.compose.animation.core.spring
import androidx.compose.animation.core.tween
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.Orientation
import androidx.compose.foundation.gestures.draggable
import androidx.compose.foundation.gestures.rememberDraggableState
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.foundation.pager.HorizontalPager
import androidx.compose.foundation.pager.rememberPagerState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.PushPin
import androidx.compose.material.icons.rounded.Add
import androidx.compose.material.icons.rounded.ArrowUpward
import androidx.compose.material.icons.rounded.DeleteOutline
import androidx.compose.material.icons.rounded.GridView
import androidx.compose.material.icons.rounded.OpenInFull
import androidx.compose.material.icons.rounded.PushPin
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.ExperimentalComposeUiApi
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.TransformOrigin
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.InterceptPlatformTextInput
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.platform.PlatformTextInputInterceptor
import androidx.compose.ui.platform.WindowInfo
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.yapdictate.android.core.NoteText
import com.yapdictate.android.notes.NoteEditor
import com.yapdictate.android.notes.NotePaper
import com.yapdictate.android.notes.NoteTools
import com.yapdictate.android.notes.PaperButton
import com.yapdictate.android.notes.PaperPicker
import com.yapdictate.android.notes.PaperRow
import com.yapdictate.android.notes.notePaper
import com.yapdictate.android.notes.rememberPaperPicker
import com.yapdictate.android.service.YapHaptic
import com.yapdictate.android.yap
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.flow.drop
import kotlinx.coroutines.launch

/** Room kept over the keyboard while a note is out, for it to be pulled up into. */
internal val NoteSpace = 400.dp
internal val NoteGap = 6.dp
/** The least room it can do with, where there isn't much screen. */
internal val NoteTight = 90.dp
private val NoteLeast = 150.dp
internal val NoteUsual = 206.dp
private val HeaderHeight = 38.dp

/** The keyboard's window never has the focus, but a note in it is what you're writing in. */
private object Focused : WindowInfo {
    override val isWindowFocused = true
}

/**
 * A note over the app you're in, with this keyboard writing in it: words, swipes, emoji and voice
 * all go here while it's out. Swipe sideways for the others, pull its top edge to size it, and
 * throw it down to put it away.
 */
@OptIn(ExperimentalComposeUiApi::class)
@Composable
internal fun NoteCard(ime: YapInputMethodService, bottom: Dp) {
    val density = LocalDensity.current
    val scope = rememberCoroutineScope()
    val desk = ime.desk
    val pager = rememberPagerState(initialPage = ime.firstNote) { desk.pages.size }
    val rise = remember { Animatable(0f) }
    var height by remember { mutableFloatStateOf(ime.noteHeight.value) }
    /** The size it was last left at, to come back at after being thrown down. */
    val kept = remember { floatArrayOf(height) }

    LaunchedEffect(Unit) { rise.animateTo(1f, spring(dampingRatio = 0.68f, stiffness = 420f)) }
    LaunchedEffect(ime.noteLeaving) {
        if (!ime.noteLeaving) return@LaunchedEffect
        rise.animateTo(0f, tween(150))
        ime.noteHeight = kept[0].dp
        ime.noteGone()
    }
    // A note picked from the grid, or a clean sheet asked for.
    LaunchedEffect(ime.noteAsked) {
        val asked = ime.noteAsked ?: return@LaunchedEffect
        val page = desk.pages.indexOf(asked)
        // In its own time: clearing the request ends this effect, and would stop the page halfway.
        if (page >= 0) scope.launch { if (kotlin.math.abs(page - pager.currentPage) <= 3) pager.animateScrollToPage(page) else pager.scrollToPage(page) }
        ime.noteAsked = null
    }
    LaunchedEffect(pager) {
        snapshotFlow { pager.currentPage }.drop(1).collect { ime.yap.haptics.play(YapHaptic.THOCK) }
    }

    val most = (ime.noteSpace - NoteGap).value
    val least = minOf(NoteLeast.value, most)
    val shown = height.coerceIn(least * 0.6f, most).dp
    fun size(to: Float) {
        height = to
        ime.noteHeight = to.coerceIn(least, most).dp
    }

    CompositionLocalProvider(LocalWindowInfo provides Focused) {
        // The text field asks for a keyboard, and gets this one: no detour through the system.
        val keys = remember(ime) {
            PlatformTextInputInterceptor { request, _ ->
                val info = EditorInfo()
                val connection = request.createInputConnection(info)
                ime.writeInNote(connection, info)
                try {
                    awaitCancellation()
                } finally {
                    ime.leaveNote(connection)
                }
            }
        }
        InterceptPlatformTextInput(keys) {
            HorizontalPager(
                state = pager,
                key = { desk.pages[it] },
                contentPadding = PaddingValues(horizontal = NoteGap),
                pageSpacing = 10.dp,
                modifier = Modifier
                    .fillMaxWidth()
                    .height(shown)
                    .offset { IntOffset(0, (bottom - shown).roundToPx()) }
                    .graphicsLayer {
                        // Up out of its button.
                        transformOrigin = TransformOrigin(0.36f, 1.1f)
                        val r = rise.value
                        scaleX = 0.7f + 0.3f * r
                        scaleY = 0.7f + 0.3f * r
                        translationY = (1f - r) * 60.dp.toPx()
                        alpha = (r * 1.6f).coerceIn(0f, 1f)
                    }
            ) { page ->
                val id = desk.pages[page]
                val editing = desk.editing(id)
                val paper = notePaper(editing.paper)
                val sheet by animateColorAsState(paper.sheet, tween(150), label = "sheet")
                val papers = rememberPaperPicker(editing, ime.yap.haptics)
                val focus = remember(id) { FocusRequester() }
                val here = pager.settledPage == page
                LaunchedEffect(here, id) {
                    if (!here) return@LaunchedEffect
                    runCatching { focus.requestFocus() }
                    ime.noteWritten = editing
                    ime.firstNote = page
                    snapshotFlow { editing.text.selection to editing.text.text.length }.collect { (at, _) -> ime.onNoteCursor(at.min, at.max) }
                }
                LaunchedEffect(id) {
                    snapshotFlow { listOf(editing.text.text.toString(), editing.marks, editing.paper, editing.pinned) }.drop(1).collect { desk.keep(id) }
                }
                Column(
                    Modifier
                        .fillMaxSize()
                        .shadow(10.dp, RoundedCornerShape(26.dp))
                        .clip(RoundedCornerShape(26.dp))
                        .background(sheet)
                ) {
                    Header(
                        ime, paper, papers, page, desk.pages.size,
                        modifier = Modifier.draggable(
                            rememberDraggableState { dy -> size(height - with(density) { dy.toDp() }.value) },
                            Orientation.Vertical,
                            onDragStopped = { speed ->
                                val start = height
                                if (start < least * 0.86f || speed > 2_600f) ime.closeNote()
                                else scope.launch {
                                    Animatable(start).animateTo(start.coerceIn(least, most), spring(dampingRatio = 0.6f, stiffness = 500f)) { size(value) }
                                    kept[0] = height
                                    ime.noteSized()
                                }
                            }
                        )
                    )
                    NoteEditor(
                        editing, paper.ink,
                        placeholder = if (page == 0) "A clean sheet" else "Write something",
                        enabled = here,
                        focus = focus,
                        onTick = { done -> ime.yap.haptics.play(if (done) YapHaptic.SPARKLE else YapHaptic.DETENT) },
                        modifier = Modifier.weight(1f).fillMaxWidth().padding(horizontal = 16.dp)
                    )
                    // Sideways the words come first; "# " and "[] " still work there.
                    if (most > 130f) NoteTools(editing, paper, Modifier.fillMaxWidth().height(42.dp).padding(horizontal = 4.dp)) { on ->
                        ime.yap.haptics.play(if (on) YapHaptic.THOCK else YapHaptic.DETENT)
                    }
                }
            }
        }
    }
}

/** All notes and the paper on one side, making it bigger and sending it off on the other, where you are in between. */
@Composable
private fun Header(ime: YapInputMethodService, paper: NotePaper, papers: PaperPicker, page: Int, pages: Int, modifier: Modifier) = Box(modifier.fillMaxWidth().height(HeaderHeight)) {
    val ink = paper.ink
    Row(Modifier.fillMaxSize().padding(horizontal = 6.dp), verticalAlignment = Alignment.CenterVertically) {
        HeaderButton(Icons.Rounded.GridView, "All notes", if (ime.drawer == KeyboardDrawer.Notes) ink.accent else ink.text) { ime.toggleDrawer(KeyboardDrawer.Notes) }
        PaperButton(papers, Modifier.size(36.dp), dot = 16.dp)

        Row(Modifier.weight(1f), horizontalArrangement = Arrangement.Center, verticalAlignment = Alignment.CenterVertically) {
            // The clean sheet is a plus: tap it from anywhere to start another.
            Box(
                Modifier.size(30.dp).clip(CircleShape).clickable(onClickLabel = "New note") {
                    ime.yap.haptics.lightClick()
                    ime.noteAsked = ime.desk.pages.first()
                },
                contentAlignment = Alignment.Center
            ) { Icon(Icons.Rounded.Add, "New note", Modifier.size(17.dp), tint = if (page == 0) ink.accent else ink.text.copy(alpha = 0.55f)) }
            val last = pages - 1
            val from = (page - 3).coerceIn(1, maxOf(1, last - 5))
            for (i in from..minOf(last, from + 5)) {
                val width by animateDpAsState(if (i == page) 16.dp else 6.dp, spring(dampingRatio = 0.55f, stiffness = 700f), label = "dot")
                val colour by animateColorAsState(if (i == page) ink.accent else ink.text.copy(alpha = 0.28f), label = "dotInk")
                Box(Modifier.padding(horizontal = 2.5.dp).size(width, 6.dp).clip(CircleShape).background(colour))
            }
        }

        HeaderButton(Icons.Rounded.OpenInFull, "Open in Yap", ink.text) { ime.openNoteInApp() }
        HeaderButton(Icons.Rounded.ArrowUpward, "Put in the app", ink.text) { ime.sendNote() }
    }
    PaperRow(papers, Modifier.matchParentSize().padding(horizontal = 6.dp, vertical = 2.dp))
}

@Composable
private fun HeaderButton(icon: ImageVector, name: String, tint: Color, onClick: () -> Unit) {
    Box(Modifier.size(36.dp).clip(CircleShape).clickable(onClick = onClick), contentAlignment = Alignment.Center) {
        Icon(icon, name, Modifier.size(18.dp), tint = tint.copy(alpha = 0.85f))
    }
}

/** Every note in place of the keys, to pick from, pin or throw away. */
@Composable
internal fun NotesDrawer(ime: YapInputMethodService) {
    val notes by ime.yap.notes.notes.collectAsState()
    LazyVerticalGrid(
        columns = GridCells.Fixed(2),
        modifier = Modifier.fillMaxSize(),
        contentPadding = PaddingValues(horizontal = 6.dp, vertical = 8.dp),
        horizontalArrangement = Arrangement.spacedBy(6.dp),
        verticalArrangement = Arrangement.spacedBy(6.dp)
    ) {
        item(key = "new") {
            val colors = MaterialTheme.colorScheme
            Surface(
                onClick = { ime.pickNote(ime.desk.pages.firstOrNull()) },
                shape = RoundedCornerShape(18.dp), color = colors.surfaceContainerHigh,
                modifier = Modifier.height(74.dp).animateItem()
            ) {
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.Center) {
                    Icon(Icons.Rounded.Add, null, Modifier.size(20.dp), tint = colors.primary)
                    Text("New note", Modifier.padding(start = 6.dp), style = MaterialTheme.typography.labelLarge, color = colors.onSurface)
                }
            }
        }
        items(notes, key = { it.id }) { note ->
            val paper = notePaper(note.paper)
            Surface(
                onClick = { ime.pickNote(note.id) },
                shape = RoundedCornerShape(18.dp), color = paper.sheet,
                modifier = Modifier.height(74.dp).animateItem()
            ) {
                Row(Modifier.padding(start = 12.dp, top = 9.dp, bottom = 6.dp, end = 4.dp)) {
                    Column(Modifier.weight(1f)) {
                        val title = NoteText.title(note.text)
                        Text(title.ifEmpty { "Empty note" }, maxLines = 1, overflow = TextOverflow.Ellipsis, style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight.Bold, color = paper.ink.text)
                        Text(
                            NoteText.progress(note.text)?.let { (done, all) -> "$done of $all done" }
                                ?: note.text.substringAfter(title, "").trim().replace('\n', ' ').ifEmpty { note.text.split(Regex("\\s+")).count { it.isNotEmpty() }.let { if (it == 1) "1 word" else "$it words" } },
                            maxLines = 2, overflow = TextOverflow.Ellipsis, fontSize = 12.sp, lineHeight = 15.sp, color = paper.ink.text.copy(alpha = 0.65f)
                        )
                    }
                    Column {
                        HeaderIcon(if (note.pinned) Icons.Rounded.PushPin else Icons.Outlined.PushPin, "Pin", paper.ink.text) {
                            ime.yap.haptics.keyTick()
                            ime.desk.pin(note.id)
                        }
                        HeaderIcon(Icons.Rounded.DeleteOutline, "Delete", paper.ink.text) { ime.deleteNote(note.id) }
                    }
                }
            }
        }
    }
}

@Composable
private fun HeaderIcon(icon: ImageVector, name: String, tint: Color, onClick: () -> Unit) =
    Box(Modifier.size(28.dp).clip(CircleShape).clickable(onClick = onClick), contentAlignment = Alignment.Center) {
        Icon(icon, name, Modifier.size(15.dp), tint = tint.copy(alpha = 0.7f))
    }
