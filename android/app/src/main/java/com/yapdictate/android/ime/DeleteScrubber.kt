package com.yapdictate.android.ime

import java.text.BreakIterator
import kotlin.math.abs
import kotlin.math.exp

/**
 * Turns a drag on the delete key into "how much text before the cursor to delete".
 *
 *  - Drag slowly and it moves one character at a time.
 *  - Drag fast and it grabs whole words.
 *  - Slow down again and you're back to characters, so one drag can sweep up a sentence and then
 *    settle on the exact letter. Dragging right gives text back.
 *
 * Movement is relative (like a trackpad): reversing direction responds immediately, even after
 * running past either end of the text.
 */
class DeleteScrubber(before: String, private val density: Float) {

    enum class Step { None, Char, Word }

    /** Cut points as distances back from the cursor, ascending, starting at 0. */
    private val charCuts: IntArray = charCuts(before)
    private val wordCuts: IntArray = wordCuts(before)

    /** UTF-16 length currently marked for deletion, measured back from the cursor. */
    var length = 0
        private set

    /** False until the drag has marked something at least once (so a sloppy tap still deletes). */
    var engaged = false
        private set

    private var carryDp = 0f
    private var speed = 0f
    private var fast = false
    private var slowForMs = 0L

    /** Feed one pointer move: [dxPx] is negative when dragging left. */
    fun move(dxPx: Float, dtMs: Long): Step {
        val left = -dxPx / density
        val dt = dtMs.coerceAtLeast(1L)
        speed += (abs(left) / dt * 1000f - speed) * (1f - exp(-dt / SPEED_SMOOTHING_MS))

        var step = Step.None
        if (!fast && speed > FAST_ON) {
            fast = true
            slowForMs = 0
            carryDp = 0f
            // Complete the word we're in the middle of, so a quick flick always takes a whole one.
            if (left > 0 && moveTo(next(wordCuts))) step = Step.Word
            return step
        }
        if (fast) {
            // Leave word mode only after a real slow-down, not the natural easing off before a lift.
            slowForMs = if (speed < FAST_OFF) slowForMs + dt else 0
            if (slowForMs >= SETTLE_MS) {
                fast = false
                carryDp = 0f
            }
        }

        carryDp += left
        val stepDp = if (fast) WORD_STEP_DP else CHAR_STEP_DP
        val cuts = if (fast) wordCuts else charCuts
        // Step a little past half-way to the next cut, so going back takes about as much travel as
        // going forward, with enough slack that a trembling finger doesn't flicker between two.
        while (abs(carryDp) >= stepDp * STEP_AT) {
            val forward = carryDp > 0
            if (!moveTo(if (forward) next(cuts) else previous(cuts))) break
            carryDp += if (forward) -stepDp else stepDp
            step = if (fast) Step.Word else Step.Char
        }
        // At either end, don't bank travel the user would have to undo before it responds again.
        if (carryDp > 0 && next(cuts) == length) carryDp = 0f
        if (carryDp < 0 && previous(cuts) == length) carryDp = 0f
        return step
    }

    private fun moveTo(target: Int): Boolean {
        if (target == length) return false
        length = target
        engaged = true
        return true
    }

    private fun next(cuts: IntArray): Int = cuts.firstOrNull { it > length } ?: length
    private fun previous(cuts: IntArray): Int = cuts.lastOrNull { it < length } ?: length

    companion object {
        const val CHAR_STEP_DP = 9f
        const val WORD_STEP_DP = 30f
        private const val STEP_AT = 0.65f
        private const val FAST_ON = 650f // dp per second
        private const val FAST_OFF = 260f
        private const val SETTLE_MS = 120L
        private const val SPEED_SMOOTHING_MS = 30f

        /** One cut per visible character, so an emoji or accented letter is never split. */
        internal fun charCuts(text: String): IntArray {
            val it = BreakIterator.getCharacterInstance()
            it.setText(text)
            val cuts = ArrayList<Int>(text.length + 1)
            var i = it.last()
            while (i != BreakIterator.DONE) {
                cuts += text.length - i
                i = it.previous()
            }
            return cuts.toIntArray()
        }

        /** How long the last visible character of [text] is: all of 👨‍👩‍👧 or 👍🏽, not a piece of it. */
        internal fun lastCharacter(text: String): Int {
            // Nearly always a plain letter, which nothing before it can be joined to.
            if (text.last().code in 0x20..0x7E) return 1
            val it = BreakIterator.getCharacterInstance()
            it.setText(text)
            val end = it.last()
            return end - it.previous().coerceAtLeast(0)
        }

        /** One cut at the start of each word, going backwards. */
        internal fun wordCuts(text: String): IntArray {
            val cuts = arrayListOf(0)
            var i = text.length
            while (i > 0) {
                while (i > 0 && text[i - 1].isWhitespace()) i--
                while (i > 0 && !text[i - 1].isWhitespace()) i--
                cuts += text.length - i
            }
            return cuts.toIntArray()
        }
    }
}
