package com.yapdictate.android.ime

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.io.File

class NextWordsTest {
    private val file = File("src/main/assets/dict/en_next.tsv")
    private val bytes = file.readBytes()
    private val table = NextWords(bytes)

    @Before fun load() = YapWords.useNextWords(bytes)

    @Test fun findsEveryContextInTheFile() {
        val lines = file.readLines()
        assertTrue(lines.size > 50_000)
        // First, last, and an even spread between them.
        for (i in lines.indices step 37) check(lines[i])
        check(lines.last())
    }

    private fun check(line: String) {
        val (context, cells) = line.split('\t')
        assertEquals(context, cells.split(' ').filterIndexed { i, _ -> i % 2 == 0 }, table[context]?.map { it.first })
    }

    @Test fun unknownContextsAreNull() {
        listOf("", "zzzz", "th\u00e9", "looking forwar", "looking forwardx", "\u0928\u092e", "!", "~").forEach { assertNull(it, table[it]) }
        assertNull(NextWords(ByteArray(0))["the"])
    }

    @Test fun twoWordsOfContextBeatOne() {
        assertEquals("to", YapWords.predict("forward", "looking").first())
        assertEquals("you", YapWords.predict("Are", "How").first())
        assertEquals("know", YapWords.predict("me", "let").first())
    }

    @Test fun thereIsAlwaysAGuessAfterAWord() {
        listOf("Priya", "qwrtp", "the", "caf\u00e9").forEach { assertEquals(it, 3, YapWords.predict(it).size) }
        assertEquals(emptyList<String>(), YapWords.predict(null))
    }

    @Test fun yourHabitsTakeOverFromTheSecondTime() {
        val usual = YapWords.predict("good", "very")
        YapWords.learn("vibes", "good")
        assertEquals("once is not a habit", usual.first(), YapWords.predict("good", "very").first())
        repeat(3) { YapWords.learn("vibes", "good") }
        assertEquals("vibes", YapWords.predict("good", "very").first())
        assertFalse(YapWords.predict("good", "very").drop(1).contains("vibes"))
    }

    @Test fun guessesNeverRepeatInAnotherCase() {
        repeat(2) { YapWords.learn("You", "thank") }
        val g = YapWords.predict("thank")
        assertEquals(g.size, g.map { it.lowercase() }.toSet().size)
        assertEquals("you", g.first())
    }
}
