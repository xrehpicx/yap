package com.yapdictate.android.notes

import androidx.compose.foundation.text.input.TextFieldBuffer
import androidx.compose.foundation.text.input.TextFieldState
import androidx.compose.ui.text.TextRange
import com.yapdictate.android.core.NoteList
import com.yapdictate.android.core.NoteMark
import com.yapdictate.android.core.NoteStyle
import com.yapdictate.android.core.NoteStyle.Bold
import com.yapdictate.android.core.NoteStyle.Highlight
import com.yapdictate.android.core.NoteStyle.Italic
import com.yapdictate.android.core.NoteStyle.Title
import com.yapdictate.android.core.YapNote
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class NoteEditingTest {
    private val start = TextFieldState::class.java.getMethod("startEdit")
    private val commit = TextFieldState::class.java.getMethod("commitEdit", TextFieldBuffer::class.java)
    private val finish = TextFieldState::class.java.getMethod("finishEditing")

    /** One edit as a keyboard makes it, through the transformation the text field runs it through. */
    private fun NoteEditing.change(edit: TextFieldBuffer.() -> Unit) {
        val buffer = start.invoke(text) as TextFieldBuffer
        buffer.edit()
        with(input) { buffer.transformInput() }
        commit.invoke(text, buffer)
        finish.invoke(text)
    }

    private fun NoteEditing.type(what: String) = what.forEach { c ->
        change {
            val at = selection
            replace(at.min, at.max, c.toString())
            selection = TextRange(at.min + 1)
        }
    }

    private fun NoteEditing.backspace(times: Int = 1) = repeat(times) {
        change {
            val at = selection.start
            replace(at - 1, at, "")
            selection = TextRange(at - 1)
        }
    }

    // Most of these are about the words under the title, so places are counted from where those start.
    private val NoteEditing.body get() = text.text.indexOf('\n') + 1
    private fun NoteEditing.select(start: Int, end: Int = start) = body.let { change { selection = TextRange(it + start, it + end) } }
    private fun NoteEditing.swap(start: Int, end: Int, with: String) = body.let {
        change {
            replace(it + start, it + end, with)
            selection = TextRange(it + start + with.length)
        }
    }
    private val NoteEditing.cursor get() = text.selection.start - body
    private val NoteEditing.title get() = text.text.substring(0, body - 1)
    private val NoteEditing.written get() = text.text.substring(body)
    private fun NoteEditing.looks(style: NoteStyle) = marks.filter { it.style == style }.map { text.text.substring(it.start, it.end) }

    private fun note(text: String = "", vararg marks: NoteMark) = NoteEditing(YapNote(text = text, marks = marks.toList()))

    @Test
    fun aShoppingListTypesItself() {
        val note = note()
        note.type("# Shopping\n[] milk\neggs\n\nbye")
        assertEquals("Shopping\n☐ milk\n☐ eggs\nbye", note.written)
        assertEquals(listOf("Shopping"), note.looks(Title))
        assertEquals(null, note.list)
    }

    @Test
    fun numbersCountThemselves() {
        val note = note()
        note.type("1. one\nthree")
        note.select(6)
        note.type("\ntwo")
        assertEquals("1. one\n2. two\n3. three", note.written)
        assertEquals("the cursor stays where you were typing", 13, note.cursor)
    }

    @Test
    fun boldIsForWhatYouTypeNext() {
        val note = note()
        note.type("so ")
        note.toggle(Bold)
        assertTrue(Bold in note.styles)
        note.type("very")
        note.toggle(Bold)
        assertFalse(Bold in note.styles)
        note.type(" good")
        assertEquals("so very good", note.written)
        assertEquals(listOf("very"), note.looks(Bold))
    }

    @Test
    fun choosingAStyleIsForgottenWhenYouGoElsewhere() {
        val note = note("one two")
        note.toggle(Bold)
        note.select(3)
        note.type("x")
        assertTrue(note.looks(Bold).isEmpty())
    }

    @Test
    fun autocorrectKeepsBold() {
        // The keyboard takes the word out and puts the right one in, as one edit.
        val note = note("say teh ", NoteMark(Bold, 4, 7))
        note.swap(4, 7, "the")
        assertEquals("say the ", note.written)
        assertEquals(listOf("the"), note.looks(Bold))
    }

    @Test
    fun selectedWordsChangeTogether() {
        val note = note("one two three")
        note.select(4, 7)
        note.toggle(Highlight)
        note.toggle(Italic)
        assertEquals(setOf(Italic, Highlight), note.styles)
        assertEquals(listOf("two"), note.looks(Highlight))
        note.toggle(Highlight)
        assertTrue(note.looks(Highlight).isEmpty())
        assertEquals(listOf("two"), note.looks(Italic))
    }

    @Test
    fun aTitleBeforeAnythingIsWritten() {
        val note = note()
        note.setLine(Title)
        assertTrue(Title in note.styles)
        note.type("Plan\nthen this")
        assertEquals(listOf("Plan"), note.looks(Title))
        note.select(2)
        note.setLine(null)
        assertTrue(note.looks(Title).isEmpty())
    }

    @Test
    fun tickingLeavesTheCursorAlone() {
        val note = note("☐ milk\n☐ eggs")
        note.select(6)
        assertTrue(note.tick(note.body + 9))
        assertEquals("☐ milk\n☑ eggs", note.written)
        assertEquals(6, note.cursor)
        assertFalse(note.tick(note.body + 7))
        assertEquals("☐ milk\n☐ eggs", note.written)
    }

    @Test
    fun listsMoveTheCursorWithTheWords() {
        val note = note("milk\neggs")
        note.select(2)
        note.setList(NoteList.Bullet)
        assertEquals("• milk\neggs", note.written)
        assertEquals(4, note.cursor)
        note.setList(NoteList.Todo)
        assertEquals("☐ milk\neggs", note.written)
        note.setList(NoteList.Todo)
        assertEquals("milk\neggs", note.written)
        assertEquals(2, note.cursor)
    }

    @Test
    fun undoTakesBackTextAndLooksTogether() {
        val note = note("one two")
        note.select(0, 3)
        note.toggle(Bold)
        note.setList(NoteList.Bullet)
        note.undo()
        assertEquals("one two", note.written)
        assertEquals(listOf("one"), note.looks(Bold))
        note.undo()
        assertTrue(note.marks.isEmpty())
        assertFalse(note.canUndo)
        note.redo()
        note.redo()
        assertEquals("• one two", note.written)
        assertEquals(listOf("one"), note.looks(Bold))
        assertFalse(note.canRedo)
    }

    @Test
    fun undoGoesByWordsNotLetters() {
        val note = note()
        note.type("hello world")
        note.undo()
        assertTrue("left with '${note.written}'", note.written.isNotEmpty() && note.written.length < 11)
        note.undo()
        assertEquals("", note.written)
    }

    @Test
    fun whatYouSayIsOneThingToUndo() {
        val note = note("list ")
        note.select(5)
        note.toggle(Bold)
        note.speaking = true
        var end = 5
        for (guess in listOf("call", "call the", "called a", "call the printer")) {
            note.swap(5, end, guess)
            end = 5 + guess.length
        }
        note.speaking = false
        assertEquals("list call the printer", note.written)
        assertEquals(listOf("call the printer"), note.looks(Bold))
        note.type("s")
        note.undo()
        assertEquals("list call the printer", note.written)
        note.undo()
        assertEquals("list ", note.written)
        assertFalse(note.canUndo)
    }

    @Test
    fun wordsThatComeBackAreNotLeftSelected() {
        val note = note("one two three")
        note.select(3, 7)
        note.swap(3, 7, "")
        note.undo()
        assertEquals("one two three", note.written)
        assertEquals(7, note.cursor)
        assertTrue(note.text.selection.collapsed)
        note.type("!")
        assertEquals("one two! three", note.written)
    }

    @Test
    fun deletingAcrossLinesKeepsMarksInside() {
        val note = note("Plan\nmilk\neggs", NoteMark(Title, 0, 4), NoteMark(Bold, 5, 9))
        note.select(9)
        note.backspace(6)
        assertEquals("mil", note.written)
        assertEquals(listOf("mil"), note.looks(Bold))
        note.backspace(3)
        assertEquals(listOf(NoteMark(Title, 0, 4)), note.marks)
    }

    @Test
    fun onlyWritingMakesANoteNewer() {
        val note = NoteEditing(YapNote(text = "a", createdAtMillis = 1, updatedAtMillis = 1))
        note.paper = 2
        assertEquals(1, note.current(now = 50).updatedAtMillis)
        note.select(1)
        note.type("b")
        assertEquals(60, note.current(now = 60).updatedAtMillis)
        assertEquals("nothing changed since", 60, note.current(now = 70).updatedAtMillis)
    }

    @Test
    fun theSpaceBarMovesTheCursor() {
        val note = note("abc")
        note.moveCursor(-2)
        assertEquals(1, note.cursor)
        note.moveCursor(-9)
        assertEquals("up into the title and no further", 0, note.text.selection.start)
        note.moveCursor(9)
        assertEquals(3, note.cursor)
    }

    // ---------- the title ----------

    @Test
    fun everyNoteHasALineForItsTitle() {
        val clean = note()
        assertEquals("\n", clean.text.text.toString())
        assertEquals("you write under it", 1, clean.text.selection.start)
        assertTrue(clean.titleIsEmpty && clean.bodyIsEmpty)
        assertTrue("still nothing worth keeping", clean.current().isBlank)

        val old = note("milk\neggs", NoteMark(Bold, 5, 9))
        assertEquals("", old.title)
        assertEquals("milk\neggs", old.written)
        assertEquals(listOf("eggs"), old.looks(Bold))
        assertEquals("one that already looked like a title is it", "Plan", note("Plan\nmilk", NoteMark(Title, 0, 4)).title)
        assertEquals("Plan", note("Plan", NoteMark(Title, 0, 4)).title)
    }

    @Test
    fun openingAnOldNoteDoesNotMakeItNewer() {
        val note = NoteEditing(YapNote(text = "milk", createdAtMillis = 1, updatedAtMillis = 1))
        assertEquals(1, note.current(now = 99).updatedAtMillis)
        assertEquals(note.current(), NoteEditing(note.current()).current())
    }

    @Test
    fun enterGoesFromTheTitleToTheNote() {
        val note = note()
        note.startWithTitle()
        assertTrue(Title in note.styles)
        note.type("Trip\npack")
        assertEquals("Trip", note.title)
        assertEquals("pack", note.written)
        assertEquals(listOf("Trip"), note.looks(Title))
        assertFalse(Title in note.styles)
        note.change { selection = TextRange(4) }
        note.type("\n")
        assertEquals("no empty line for coming back to it", "pack", note.written)
        assertEquals(0, note.cursor)
    }

    @Test
    fun deletingBackFromTheNoteGoesUpToTheTitle() {
        val note = note("Trip\npack", NoteMark(Title, 0, 4))
        note.select(0)
        note.backspace()
        assertEquals("Trip", note.title)
        assertEquals("pack", note.written)
        assertEquals("at the end of it", 4, note.text.selection.start)
        note.backspace()
        assertEquals("Tri", note.title)
    }

    @Test
    fun theTitleSurvivesLosingItsLine() {
        val note = note("Trip\npack bags", NoteMark(Title, 0, 4))
        note.change { replace(2, 9, ""); selection = TextRange(2) }
        assertEquals("Tr", note.title)
        assertEquals(" bags", note.written)
        assertEquals(2, note.text.selection.start)
        assertEquals(listOf("Tr"), note.looks(Title))
        note.change { replace(0, length, "x"); selection = TextRange(1) }
        assertEquals("x\n", note.text.text.toString())
        note.change { replace(0, length, ""); selection = TextRange(0) }
        assertEquals("\n", note.text.text.toString())
        note.undo()
        assertEquals("x", note.title)
    }

    @Test
    fun aTitleBrokenInTwoGivesItsEndToTheNote() {
        val note = note("Trip north\npack", NoteMark(Title, 0, 10))
        note.change { selection = TextRange(4) }
        note.type("\n")
        assertEquals("Trip", note.title)
        assertEquals(" north\npack", note.written)
        assertEquals(listOf("Trip"), note.looks(Title))
    }

    @Test
    fun aTitleIsNeverAList() {
        val note = note()
        note.startWithTitle()
        note.type("- Trip")
        assertEquals("- Trip", note.title)
        note.setList(NoteList.Todo)
        note.type("bags")
        assertEquals("- Trip", note.title)
        assertEquals("the list starts under it", "☐ bags", note.written)
    }

    @Test
    fun aNoteToLookAtHasNoGaps() {
        assertEquals("milk", YapNote(text = "\nmilk\n", titled = true).forShow().text)
        assertEquals(listOf(NoteMark(Bold, 0, 4)), YapNote(text = "\nmilk", marks = listOf(NoteMark(Bold, 1, 5)), titled = true).forShow().marks)
        assertEquals("Trip", YapNote(text = "Trip\n", titled = true).forShow().text)
        assertEquals("", YapNote(text = "\n", titled = true).forShow().text)
    }
}
