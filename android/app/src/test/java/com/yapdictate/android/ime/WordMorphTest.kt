package com.yapdictate.android.ime

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class WordMorphTest {
    private val m = WordMorph()
    private fun shown(t: Long) = m.glyphs.map { it.text to it.presence.at(t) }

    @Test fun sharedLettersStayWhileNewOnesSwellIn() {
        m.set("the", 700f, 0); assertTrue(m.settled(1_000))
        val before = m.glyphs.toList()
        m.set("they", 700f, 1_000)
        assertEquals(before, m.glyphs.take(3))           // the very same letters, untouched
        assertEquals(700f, m.glyphs[0].weight.at(1_010), 0f)
        val y = m.glyphs[3]
        assertTrue(y.weight.at(1_010) < 250f)            // hairline at first
        assertTrue((1_000L..1_240L step 8).maxOf { y.weight.at(it) } > 750f) // runs past bold…
        assertEquals(700f, y.weight.at(1_300), 0f)       // …and settles
    }

    @Test fun replacedLettersThinOutThenDisappear() {
        m.set("teh", 700f, 0); m.settled(1_000)
        m.set("the", 860f, 1_000)
        assertEquals("the", m.word)
        assertTrue(m.glyphs.any { it.leaving })
        assertFalse(m.settled(1_050))
        assertTrue(m.settled(1_400))
        assertEquals(listOf("t" to 1f, "h" to 1f, "e" to 1f), shown(1_400))
        assertTrue(m.glyphs.all { it.weight.at(1_400) == 860f })
    }

    @Test fun typingFasterThanTheAnimationNeverJumpsOrPilesUp() {
        var t = 0L
        val previous = HashMap<WordMorph.Glyph, Float>()
        for (w in listOf("k", "ke", "key", "keep", "keyb", "keyboard", "keyboards", "keyboard")) {
            m.glyphs.forEach { previous[it] = it.presence.at(t) }
            m.set(w, 700f, t)
            m.glyphs.forEach { g -> previous[g]?.let { assertEquals("${g.text} jumped", it, g.presence.at(t), 0.001f) } }
            assertEquals(w, m.word)
            t += 45
        }
        assertTrue(m.settled(t + 500))
        assertEquals("keyboard".length, m.glyphs.size)
    }

    @Test fun sameWordAgainDoesNothingAndEmptyClearsIt() {
        m.set("hello", 700f, 0); m.settled(1_000)
        m.set("hello", 700f, 1_000); assertTrue(m.settled(1_000))
        m.set("", 700f, 1_000); assertTrue(m.settled(1_400)); assertTrue(m.glyphs.isEmpty())
    }

    @Test fun matchingKeepsLettersInOrder() {
        // "teh" -> "the": t stays, and exactly one of e/h can stay without crossing the other.
        val swap = WordMorph.match("teh".map { it.toString() }, "the".map { it.toString() })
        assertEquals(0, swap[0])
        assertEquals(2, swap.count { it >= 0 })
        assertArrayEquals(intArrayOf(-1, -1), WordMorph.match(listOf("a", "b"), listOf("x")))
        val r = WordMorph.match("tomorow".map { it.toString() }, "tomorrow".map { it.toString() })
        assertTrue(r.all { it >= 0 }); assertEquals(r.sorted(), r.toList())
    }

    @Test fun onlySimpleLettersAreDrawnOneByOne() {
        listOf("don't", "café", "Alex\u2019s", "").forEach { assertTrue(it, WordMorph.canMorph(it)) }
        listOf("नमस्ते", "👍", "שלום").forEach { assertFalse(it, WordMorph.canMorph(it)) }
    }
}
