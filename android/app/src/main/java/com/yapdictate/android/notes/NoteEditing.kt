package com.yapdictate.android.notes

import androidx.compose.foundation.text.input.InputTransformation
import androidx.compose.foundation.text.input.OutputTransformation
import androidx.compose.foundation.text.input.TextFieldBuffer
import androidx.compose.foundation.text.input.TextFieldState
import androidx.compose.foundation.text.input.delete
import androidx.compose.runtime.Stable
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.unit.sp
import com.yapdictate.android.core.NoteEdit
import com.yapdictate.android.core.NoteList
import com.yapdictate.android.core.NoteMark
import com.yapdictate.android.core.NoteStyle
import com.yapdictate.android.core.NoteText
import com.yapdictate.android.core.YapNote

/**
 * One note being written: its text, how it looks, and the way back. The text field only knows
 * plain text; every change to it passes through [input], which moves the formatting along and
 * keeps the title a line of its own.
 */
@Stable
class NoteEditing(note: YapNote) {
    private var note = note.withTitle()
    val id: String get() = note.id
    /** The first line is the title, and there's always a line break after it. */
    val text = TextFieldState(this.note.text, TextRange(this.note.text.length))

    var marks by mutableStateOf(this.note.marks)
        private set
    var paper by mutableStateOf(note.paper)
    var pinned by mutableStateOf(note.pinned)

    /** Chosen with nothing selected: how the next thing typed will look. */
    private var typing by mutableStateOf<Set<NoteStyle>?>(null)
    /** Where [typing] was chosen; it's off again once the cursor goes elsewhere. */
    private var typingAt = -1

    /** The latest stretch gone over with the marker, for the editor to sweep in. */
    var swept by mutableStateOf<NoteMark?>(null)
        private set

    /** What's on for the selection, or for what would be typed. */
    val styles: Set<NoteStyle> by derivedStateOf {
        val at = text.selection
        val here = typing?.takeIf { at.collapsed && at.start == typingAt } ?: NoteText.stylesAt(text.text, marks, at.min, at.max)
        if (at.max <= titleEnd) here - NoteStyle.lines + NoteStyle.Title else here
    }

    private val titleEnd: Int get() = text.text.indexOf('\n')
    val titleIsEmpty: Boolean by derivedStateOf { text.text.startsWith("\n") }
    val bodyIsEmpty: Boolean by derivedStateOf { titleEnd == text.text.length - 1 }

    fun startWithTitle() = text.edit { selection = TextRange(0) }

    val list: NoteList? by derivedStateOf {
        if (text.selection.min <= titleEnd) null
        else NoteText.prefix(text.text, NoteText.lineStart(text.text, text.selection.min))?.kind
    }

    /** The note as it is now, dated [now] if anything about it changed. */
    fun current(now: Long = System.currentTimeMillis()): YapNote {
        val next = note.copy(text = text.text.toString(), marks = marks, paper = paper, pinned = pinned)
        if (next != note) {
            val written = next.text != note.text || next.marks != note.marks
            note = if (written) next.copy(updatedAtMillis = now) else next
        }
        return note
    }

    // ---------- typing ----------

    val input = InputTransformation {
        if (changes.changeCount == 0) {
            if (!selection.collapsed || selection.start != typingAt) typing = null
            return@InputTransformation
        }
        val border = originalText.indexOf('\n')
        if (changes.changeCount == 1) {
            val was = changes.getOriginalRange(0)
            val now = changes.getRange(0)
            val put = asCharSequence().subSequence(now.min, now.max).toString()
            // Enter after the title goes on to the note, and deleting back from there goes up to it.
            val on = put == "\n" && was.collapsed && was.min == border
            val back = put.isEmpty() && was.min == border && was.max == border + 1
            if (on || back) {
                revertAllChanges()
                selection = TextRange(if (on) border + 1 else border)
                return@InputTransformation
            }
        }
        val before = Moment(originalText.toString(), marks, originalSelection)
        var moved = marks
        var last: NoteEdit? = null
        var joined = -1
        for (i in changes.changeCount - 1 downTo 0) {
            val was = changes.getOriginalRange(i)
            val now = changes.getRange(i)
            val edit = NoteEdit(was.min, was.max, asCharSequence().subSequence(now.min, now.max).toString())
            moved = NoteText.after(moved, edit, typing?.takeIf { was.min == typingAt })
            if (last == null) last = edit
            if (was.min <= border && was.max > border && '\n' !in edit.text) joined = now.max
        }
        // The title's line went with what was around it: what's left before the cursor is the title now.
        if (joined >= 0) {
            val at = selection
            moved = make(NoteEdit(joined, joined, "\n"), moved)
            selection = at
        }
        remember(before, last)
        val typed = last?.text.orEmpty()
        val cursor = selection.start
        val inTitle = cursor <= asCharSequence().indexOf('\n')
        if (selection.collapsed && changes.changeCount == 1 && joined < 0 && !inTitle) {
            if (typed == "\n") {
                // Out of the middle of the title there's no list to go on with.
                if (NoteText.lineStart(asCharSequence(), cursor - 1) > 0) NoteText.afterBreak(asCharSequence(), cursor - 1)?.let { moved = make(it, moved) }
                for (edit in NoteText.renumber(asCharSequence(), selection.start)) moved = make(edit, moved)
            } else if (typed.endsWith(" ") && last!!.end == last.start) {
                NoteText.shortcut(asCharSequence(), cursor)?.let { (edit, style) ->
                    moved = make(edit, moved)
                    if (style != null) chooseNext(setOf(style), edit.start) else typing = null
                    marks = settle(asCharSequence(), moved)
                    return@InputTransformation
                }
            }
        }
        // What was chosen for the next letter has been typed: from here on it carries itself.
        if (typed.isNotEmpty()) typing = null else if (typing != null) typingAt = selection.start
        marks = settle(asCharSequence(), moved)
    }

    /** [NoteText.settle], with the first line always the title and nothing else. */
    private fun settle(all: CharSequence, marks: List<NoteMark>): List<NoteMark> {
        val end = all.indexOf('\n')
        val rest = NoteText.settle(all, marks.filterNot { it.style.wholeLine && it.start <= end })
        return if (end > 0) NoteText.tidy(rest + NoteMark(NoteStyle.Title, 0, end)) else rest
    }

    private fun TextFieldBuffer.make(edit: NoteEdit, marks: List<NoteMark>): List<NoteMark> {
        if (edit.text.isEmpty()) delete(edit.start, edit.end) else replace(edit.start, edit.end, edit.text)
        return NoteText.after(marks, edit, if (edit.end == edit.start) emptySet() else null)
    }

    private fun chooseNext(styles: Set<NoteStyle>, at: Int) {
        typing = styles
        typingAt = at
    }

    // ---------- formatting ----------

    fun toggle(style: NoteStyle) {
        val at = text.selection
        val all = text.text
        if (style.wholeLine) return setLine(if (style in styles) null else style)
        if (at.collapsed) {
            val on = styles
            chooseNext(if (style in on) on - style else on + style, at.start)
            return
        }
        remember(Moment(all.toString(), marks, at), null)
        marks = NoteText.toggle(marks, style, at.min, at.max)
        if (style == NoteStyle.Highlight) swept = NoteMark(style, at.min, at.max).takeIf { style in styles }
    }

    /** Title, heading, or neither, for every line the selection touches. */
    fun setLine(style: NoteStyle?) {
        val at = text.selection
        val all = text.text
        if (at.max <= titleEnd) return
        remember(Moment(all.toString(), marks, at), null)
        var next = marks
        var empty = true
        NoteText.eachLine(all, at.min, at.max) { start, end ->
            next = next.filterNot { it.style.wholeLine && it.start < maxOf(end, start + 1) && it.end > start }
            if (end > start) {
                empty = false
                if (style != null) next = next + NoteMark(style, start, end)
            }
        }
        marks = settle(all, next)
        // Nothing on the line to show it yet: it's for what's typed next.
        if (empty) chooseNext(styles - NoteStyle.lines + setOfNotNull(style), at.start) else typing = null
    }

    fun setList(kind: NoteList) {
        // A title can't be a list: asked for there, it starts under it.
        if (text.selection.min <= titleEnd) text.edit { selection = TextRange(titleEnd + 1, maxOf(selection.max, titleEnd + 1)) }
        val at = text.selection
        remember(Moment(text.text.toString(), marks, at), null)
        edit(NoteText.setList(text.text, at.min, at.max, kind))
    }

    /** Ticks or clears the box on the line at [offset]; whether it's now ticked. */
    fun tick(offset: Int): Boolean {
        val start = NoteText.lineStart(text.text, offset)
        val done = NoteText.prefix(text.text, start)?.kind == NoteList.Done
        remember(Moment(text.text.toString(), marks, text.selection), null)
        val at = text.selection
        edit(listOf(NoteEdit(start, start + 2, if (done) NoteText.TODO else NoteText.DONE)))
        text.edit { selection = at }
        return !done
    }

    private fun edit(edits: List<NoteEdit>) {
        var next = marks
        text.edit {
            var at = selection
            for (e in edits) {
                replace(e.start, e.end, e.text)
                next = NoteText.after(next, e, if (e.end == e.start) emptySet() else null)
                fun follow(i: Int) = if (i >= e.end) i + e.change else i.coerceAtMost(e.start + e.text.length)
                at = TextRange(follow(at.start), follow(at.end))
            }
            selection = at
        }
        marks = settle(text.text, next)
    }

    /** The cursor [steps] characters along, for a drag on the space bar. */
    fun moveCursor(steps: Int) = text.edit {
        val to = ((if (steps < 0) selection.min else selection.max) + steps).coerceIn(0, length)
        selection = TextRange(to)
    }

    // ---------- the way back ----------

    private class Moment(val text: String, val marks: List<NoteMark>, val selection: TextRange)

    private val undos = ArrayDeque<Moment>()
    private val redos = ArrayDeque<Moment>()
    private var rememberedAt = 0L

    /** While you're talking into it. The guesses on the way to what you said are one thing to undo. */
    var speaking = false
        set(value) {
            if (value == field) return
            field = value
            heard = false
            rememberedAt = 0
        }
    private var heard = false
    var canUndo by mutableStateOf(false)
        private set
    var canRedo by mutableStateOf(false)
        private set

    /** Remembers [before], unless it's the middle of a word: undo goes a few words at a time. */
    private fun remember(before: Moment, typed: NoteEdit?) {
        val now = System.currentTimeMillis()
        val goesOn = heard || typed != null && typed.text.length == 1 && !typed.text.isBlank() && now - rememberedAt < 1_500
        heard = speaking
        rememberedAt = now
        redos.clear()
        canRedo = false
        if (goesOn && undos.isNotEmpty()) return
        undos.addLast(before)
        if (undos.size > 100) undos.removeFirst()
        canUndo = true
    }

    fun undo() = step(undos, redos)
    fun redo() = step(redos, undos)

    private fun step(from: ArrayDeque<Moment>, to: ArrayDeque<Moment>) {
        val moment = from.removeLastOrNull() ?: return
        val now = text.text.toString()
        to.addLast(Moment(now, marks, text.selection))
        text.edit {
            replace(0, length, moment.text)
            // Words that come back aren't left selected: the next letter would wipe them out again.
            selection = if (moment.text == now) moment.selection else TextRange(moment.selection.max)
        }
        marks = moment.marks
        typing = null
        rememberedAt = 0
        canUndo = undos.isNotEmpty()
        canRedo = redos.isNotEmpty()
    }
}

/** The colours a note is written in. */
data class NoteInk(val text: Color, val accent: Color, val highlight: Color)

private fun NoteStyle.look(ink: NoteInk) = when (this) {
    NoteStyle.Bold -> SpanStyle(fontWeight = FontWeight.ExtraBold)
    NoteStyle.Italic -> SpanStyle(fontStyle = FontStyle.Italic)
    NoteStyle.Underline -> SpanStyle(textDecoration = TextDecoration.Underline)
    NoteStyle.Strike -> SpanStyle(textDecoration = TextDecoration.LineThrough)
    NoteStyle.Highlight -> SpanStyle(background = ink.highlight)
    NoteStyle.Title -> SpanStyle(fontSize = 25.sp, fontWeight = FontWeight.Bold, letterSpacing = (-0.3).sp)
    NoteStyle.Heading -> SpanStyle(fontSize = 19.sp, fontWeight = FontWeight.SemiBold)
}

/** What the text field shows for a note's marks and lists; [add] puts a look on a stretch of [text]. */
fun paint(text: CharSequence, marks: List<NoteMark>, ink: NoteInk, add: (SpanStyle, Int, Int) -> Unit) {
    val struck = marks.filter { it.style == NoteStyle.Strike }
    for (m in marks) {
        val end = m.end.coerceAtMost(text.length)
        if (m.start >= end) continue
        // One decoration would replace the other, so what has both gets them together.
        if (m.style == NoteStyle.Underline && struck.any { it.start < end && it.end > m.start }) {
            add(SpanStyle(textDecoration = TextDecoration.combine(listOf(TextDecoration.Underline, TextDecoration.LineThrough))), m.start, end)
        } else add(m.style.look(ink), m.start, end)
    }
    NoteText.eachLine(text) { start, end ->
        val prefix = NoteText.prefix(text, start) ?: return@eachLine
        when (prefix.kind) {
            // The box itself is drawn over this: see NoteEditor.
            NoteList.Todo, NoteList.Done -> add(SpanStyle(color = Color.Transparent, letterSpacing = 6.sp), start, start + 2)
            else -> add(SpanStyle(color = ink.accent, fontWeight = FontWeight.Bold), start, start + prefix.length)
        }
        if (prefix.kind == NoteList.Done && end > start + 2) {
            add(SpanStyle(color = ink.text.copy(alpha = 0.5f), textDecoration = TextDecoration.LineThrough), start + 2, end)
        }
    }
}

fun NoteEditing.look(ink: NoteInk) = OutputTransformation {
    // Not here: the marker, which is drawn behind the words (see NoteEditor), and an indent for wrapped
    // list items, since a paragraph style of its own gives every item an empty line after it.
    // The title's line is as tall before there's a title on it, cursor and all.
    val end = asCharSequence().indexOf('\n')
    if (end >= 0) addStyle(NoteStyle.Title.look(ink), end, end + 1)
    paint(asCharSequence(), marks.filterNot { it.style == NoteStyle.Highlight }, ink) { style, start, end -> addStyle(style, start, end) }
}
