package com.yapdictate.android.core

import com.yapdictate.android.core.NoteStyle.Bold
import com.yapdictate.android.core.NoteStyle.Heading
import com.yapdictate.android.core.NoteStyle.Highlight
import com.yapdictate.android.core.NoteStyle.Italic
import com.yapdictate.android.core.NoteStyle.Title
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class NoteTextTest {
    private fun bold(start: Int, end: Int) = listOf(NoteMark(Bold, start, end))
    private fun String.with(edits: List<NoteEdit>) = edits.fold(this) { t, e -> t.replaceRange(e.start, e.end, e.text) }
    private fun String.with(edit: NoteEdit?) = with(listOfNotNull(edit))

    // "one TWO three", with TWO in bold
    private val two = bold(4, 7)

    @Test
    fun formattingStaysOnItsWords() {
        assertEquals("typed before", bold(6, 9), NoteText.after(two, NoteEdit(0, 0, "a ")))
        assertEquals("typed after", two, NoteText.after(two, NoteEdit(9, 9, "xx")))
        assertEquals("typed inside", bold(4, 9), NoteText.after(two, NoteEdit(5, 5, "xx")))
        assertEquals("carries on at its end", bold(4, 8), NoteText.after(two, NoteEdit(7, 7, "x")))
        assertEquals("doesn't creep in from the front", bold(5, 8), NoteText.after(two, NoteEdit(4, 4, "x")))
    }

    @Test
    fun deletingShrinksIt() {
        assertEquals(bold(4, 6), NoteText.after(two, NoteEdit(6, 7, "")))
        assertEquals("its start and what's before it", bold(2, 4), NoteText.after(two, NoteEdit(2, 5, "")))
        assertEquals("its end and what's after it", bold(4, 5), NoteText.after(two, NoteEdit(5, 10, "")))
        assertTrue(NoteText.after(two, NoteEdit(3, 8, "")).isEmpty())
    }

    @Test
    fun autocorrectKeepsTheLook() {
        assertEquals(bold(4, 9), NoteText.after(two, NoteEdit(4, 7, "tooth")))
        assertEquals("only part was bold", bold(2, 4), NoteText.after(bold(2, 4), NoteEdit(4, 8, "x"), emptySet()))
    }

    @Test
    fun whatYouSwitchOnIsWhatYouType() {
        assertEquals(listOf(NoteMark(Italic, 3, 5)), NoteText.after(emptyList(), NoteEdit(3, 3, "hi"), setOf(Italic)))
        assertEquals("not the space a swipe puts first", listOf(NoteMark(Italic, 4, 6)), NoteText.after(emptyList(), NoteEdit(3, 3, " hi"), setOf(Italic)))
        assertEquals("switched off at the end of bold", two, NoteText.after(two, NoteEdit(7, 7, "x"), emptySet()))
        assertEquals("switched off in the middle", bold(4, 5) + NoteMark(Bold, 6, 8), NoteText.after(two, NoteEdit(5, 5, "x"), emptySet()))
    }

    @Test
    fun togglingFillsGapsAndThenClears() {
        val gappy = bold(0, 3) + NoteMark(Bold, 5, 8)
        assertEquals(bold(0, 8), NoteText.toggle(gappy, Bold, 0, 8))
        assertTrue(NoteText.toggle(bold(0, 8), Bold, 0, 8).isEmpty())
        assertEquals(bold(0, 2) + NoteMark(Bold, 4, 8), NoteText.toggle(bold(0, 8), Bold, 2, 4))
        assertEquals("other styles are left alone", 2, NoteText.toggle(two + NoteMark(Highlight, 4, 7), Bold, 4, 7).size + 1)
    }

    @Test
    fun knowsWhatIsOnAtTheCursor() {
        val text = "Plan\nbuy milk"
        val marks = listOf(NoteMark(Title, 0, 4), NoteMark(Bold, 9, 13))
        assertEquals(setOf(Title), NoteText.stylesAt(text, marks, 2, 2))
        assertEquals(setOf(Title), NoteText.stylesAt(text, marks, 0, 0))
        assertEquals(emptySet<NoteStyle>(), NoteText.stylesAt(text, marks, 9, 9))
        assertEquals(setOf(Bold), NoteText.stylesAt(text, marks, 13, 13))
        assertEquals(emptySet<NoteStyle>(), NoteText.stylesAt(text, marks, 5, 13))
        assertEquals(setOf(Bold), NoteText.stylesAt(text, marks, 10, 12))
    }

    @Test
    fun aTitleIsOneLine() {
        // Enter at the end of a title: what follows is ordinary.
        val typed = NoteText.after(listOf(NoteMark(Title, 0, 4)), NoteEdit(4, 4, "\nnext"))
        assertEquals(listOf(NoteMark(Title, 0, 4)), NoteText.settle("Plan\nnext", typed))
        // Typing on a title, or joining a line to it, takes all of the line.
        assertEquals(listOf(NoteMark(Title, 0, 9)), NoteText.settle("Plan next", listOf(NoteMark(Title, 0, 4))))
        // Two heading lines are two marks, not one over the break.
        assertEquals(2, NoteText.settle("a\nb", listOf(NoteMark(Heading, 0, 3))).size)
        assertEquals("one look for a line", listOf(NoteMark(Title, 0, 3)), NoteText.settle("abc", listOf(NoteMark(Title, 0, 1), NoteMark(Heading, 1, 3))))
    }

    @Test
    fun listsGoOnAndLetYouOut() {
        fun enter(before: String) = (before + "\n").with(NoteText.afterBreak(before + "\n", before.length))
        assertEquals("• milk\n• ", enter("• milk"))
        assertEquals("☐ ", enter("☑ done\n☐ ").removePrefix("☑ done\n").ifEmpty { "☐ " })
        assertEquals("☑ done\n☐ ", enter("☑ done"))
        assertEquals("1. a\n2. b\n3. ", enter("1. a\n2. b"))
        assertEquals("nothing in it: out of the list", "• milk\n", enter("• milk\n• "))
        assertNull(NoteText.afterBreak("plain\n", 5))
        assertNull("before the item", NoteText.afterBreak("\n• milk", 0))
    }

    @Test
    fun numbersStayInOrder() {
        val text = "1. a\n2. new\n2. b\n3. c\nend\n7. other"
        assertEquals("1. a\n2. new\n3. b\n4. c\nend\n7. other", text.with(NoteText.renumber(text, 6)))
        assertTrue(NoteText.renumber("plain\n1. a", 0).isEmpty())
    }

    @Test
    fun linesBecomeListsAndBack() {
        val text = "milk\neggs\nbread"
        fun make(from: String, kind: NoteList, start: Int = 0, end: Int = from.length) = from.with(NoteText.setList(from, start, end, kind))
        val bullets = make(text, NoteList.Bullet)
        assertEquals("• milk\n• eggs\n• bread", bullets)
        assertEquals("1. milk\n2. eggs\n3. bread", make(bullets, NoteList.Number))
        assertEquals("off again", text, make(bullets, NoteList.Bullet))
        assertEquals("only the line the cursor's on", "milk\n☐ eggs\nbread", make(text, NoteList.Todo, 6, 6))
        assertEquals("ticks survive", "☑ milk\n☐ eggs", make("☑ milk\neggs", NoteList.Todo))
        assertEquals("milk", make("☑ milk", NoteList.Todo))
        assertEquals("an empty note", "• ", make("", NoteList.Bullet))
    }

    @Test
    fun shortcutsWork() {
        fun type(text: String) = NoteText.shortcut(text, text.length)?.let { (edit, style) -> text.with(edit) to style }
        assertEquals("• " to null, type("- "))
        assertEquals("a\n☐ " to null, type("a\n[] "))
        assertEquals("" to Title, type("# "))
        assertEquals("a\n" to Heading, type("a\n## "))
        assertNull(type("a - "))
        assertNull(type("-"))
    }

    @Test
    fun saysWhatANoteIsAbout() {
        assertEquals("milk", NoteText.title("\n  \n☐ milk\n☐ eggs"))
        assertEquals("", NoteText.title("• \n"))
        assertEquals(1 to 3, NoteText.progress("☑ a\n☐ b\ntext\n☐ c"))
        assertNull(NoteText.progress("• a"))
    }
}
