package com.yapdictate.android.ime

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class DeleteScrubberTest {
    private val density = 2.25f // Pixel 9 Pro
    private val text = "one two three four five"

    /** Drag [dp] (positive = left) at [dpPerSecond], in 120 Hz pointer samples. */
    private fun DeleteScrubber.drag(dp: Float, dpPerSecond: Float) {
        val frame = 8L
        val perFrame = dpPerSecond * frame / 1000f
        var left = kotlin.math.abs(dp)
        val sign = if (dp > 0) -1f else 1f
        while (left > 0f) {
            val d = minOf(perFrame, left)
            move(sign * d * density, frame)
            left -= d
        }
    }

    private fun scrubber(t: String = text) = DeleteScrubber(t, density)

    @Test
    fun slowDragMovesOneCharacterAtATime() {
        val s = scrubber()
        for (n in 1..12) {
            s.drag(DeleteScrubber.CHAR_STEP_DP + 0.01f, 90f)
            assertEquals("after $n steps", n, s.length)
        }
    }

    @Test
    fun draggingBackReturnsCharactersImmediately() {
        val s = scrubber()
        s.drag(50f, 90f)
        assertEquals(5, s.length)
        s.drag(-20f, 90f)
        assertEquals(3, s.length)
        s.drag(-200f, 90f) // far past the start…
        assertEquals(0, s.length)
        s.drag(10f, 90f) // …and leftwards still responds on the very next step
        assertEquals(1, s.length)
    }

    @Test
    fun quickFlickTakesWholeWords() {
        val s = scrubber()
        s.drag(45f, 1_000f)
        assertTrue("length ${s.length}", s.length in setOf("five".length, "four five".length))
    }

    @Test
    fun easingOffAtTheEndOfAFlickDoesNotNibbleExtraCharacters() {
        val s = scrubber()
        s.drag(45f, 1_000f)
        s.drag(8f, 400f)
        s.drag(6f, 150f)
        assertTrue("length ${s.length} is not a word boundary", s.length in DeleteScrubber.wordCuts(text).toSet())
    }

    @Test
    fun slowingDownSwitchesFromWordsToCharacters() {
        val s = scrubber()
        s.drag(75f, 1_000f)
        val afterSweep = s.length
        assertTrue(afterSweep in DeleteScrubber.wordCuts(text).toSet())
        s.move(0f, 200) // pause
        s.drag(DeleteScrubber.CHAR_STEP_DP * 2 + 0.1f, 80f)
        assertEquals(afterSweep + 2, s.length)
        s.drag(-DeleteScrubber.CHAR_STEP_DP * 3 - 0.1f, 80f)
        assertEquals(afterSweep - 1, s.length)
    }

    @Test
    fun stopsAtTheStartOfTheTextAndReversesCleanly() {
        val s = scrubber("abc")
        s.drag(300f, 90f)
        assertEquals(3, s.length)
        s.drag(-10f, 90f)
        assertEquals(2, s.length)
    }

    @Test
    fun aTinyWobbleIsNotAScrub() {
        val s = scrubber()
        s.drag(5f, 90f)
        assertFalse(s.engaged)
        assertEquals(0, s.length)
    }

    @Test
    fun neverSplitsAnEmojiOrAccent() {
        // 👍 is two UTF-16 units; "e" + combining acute is one visible letter.
        assertArrayEquals(intArrayOf(0, 2, 4, 5), DeleteScrubber.charCuts("ae\u0301\uD83D\uDC4D"))
    }

    @Test
    fun wordCutsKeepTheSpaceBeforeTheWord() {
        assertArrayEquals(intArrayOf(0, 4, 9), DeleteScrubber.wordCuts("four five"))
        assertArrayEquals(intArrayOf(0, 5), DeleteScrubber.wordCuts("five "))
        assertArrayEquals(intArrayOf(0), DeleteScrubber.wordCuts(""))
    }
}
