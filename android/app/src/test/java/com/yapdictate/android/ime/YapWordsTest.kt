package com.yapdictate.android.ime

import androidx.compose.ui.geometry.Offset
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.BeforeClass
import org.junit.Test
import java.io.File
import kotlin.random.Random

class YapWordsTest {

    companion object {
        // Pixel 9 Pro keyboard geometry in px (density 2.25): ~90px wide keys, 54dp tall rows, 6dp gaps.
        private const val KEY_W = 90f
        private const val KEY_H = 121.5f
        private const val ROW_PITCH = 135f
        private val centers: Map<Char, Offset> = buildMap {
            val rows = listOf("qwertyuiop", "asdfghjkl", "zxcvbnm")
            val offsets = floatArrayOf(0f, 0.5f, 1.5f)
            rows.forEachIndexed { r, row ->
                row.forEachIndexed { i, c ->
                    put(c, Offset((i + offsets[r]) * 96f + 45f, r * ROW_PITCH + KEY_H / 2f))
                }
            }
        }

        @JvmStatic
        @BeforeClass
        fun loadDictionary() {
            val dir = File("src/main/assets/dict")
            YapWords.build(File(dir, "en_words.tsv").readLines(), File(dir, "en_shortcuts.tsv").readLines())
            YapWords.useNextWords(File(dir, "en_next.tsv").readBytes())
            YapWords.useGlideWords(File(dir, "en_glide.txt").readText(), File(dir, "en_pairs.txt").readText())
        }

        /** A sloppy human-ish trail through each key of [word]. */
        fun trailFor(word: String, rnd: Random, wobble: Float): List<Offset> {
            val keys = word.lowercase().filter { it in 'a'..'z' }.map { c ->
                val k = centers.getValue(c)
                Offset(k.x + (rnd.nextFloat() - 0.5f) * 2f * wobble * KEY_W, k.y + (rnd.nextFloat() - 0.5f) * 2f * wobble * KEY_H)
            }
            val out = ArrayList<Offset>()
            for (i in 0 until keys.size - 1) {
                val a = keys[i]
                val b = keys[i + 1]
                val steps = 8
                for (s in 0 until steps) out += a + (b - a) * (s / steps.toFloat())
            }
            out += keys.last()
            return out
        }
    }

    @Test
    fun autocorrectsCommonTypos() {
        val cases = mapOf(
            "teh" to "the",
            "recieve" to "receive",
            "dont" to "don't",
            "im" to "I'm",
            "i" to "I",
            "helo" to "hello",
            "keybaord" to "keyboard",
            "tommorow" to "tomorrow",
            "wierd" to "weird",
            "becuase" to "because",
            "thsi" to "this",
        )
        val misses = cases.filter { (typed, want) -> YapWords.suggest(typed).autocorrect != want }
            .map { (typed, want) -> "$typed→${YapWords.suggest(typed).autocorrect} (want $want)" }
        assertTrue("autocorrect misses: $misses", misses.isEmpty())
    }

    @Test
    fun leavesRealWordsAlone() {
        for (w in listOf("hello", "the", "keyboard", "android", "meeting", "lets", "well", "hid")) {
            assertNull("$w should not autocorrect", YapWords.suggest(w).autocorrect)
        }
    }

    @Test
    fun keepsCaseOfTypedWord() {
        assertEquals("The", YapWords.suggest("Teh").autocorrect)
    }

    @Test
    fun completesPrefixes() {
        val c = YapWords.completions("tomo")
        assertTrue("got $c", "tomorrow" in c)
    }

    @Test
    fun predictsFromLearnedText() {
        YapWords.learnText("Let's ship the keyboard on Friday. Let's ship it.")
        assertEquals("ship", YapWords.predict("let's").firstOrNull())
    }

    @Test
    fun glideDecodesCommonWords() {
        val words = listOf(
            "hello", "the", "keyboard", "android", "thanks", "meeting", "tomorrow", "yes", "great",
            "about", "people", "would", "could", "there", "where", "what", "friday", "ship", "today",
            "really", "think", "something", "because", "message", "call", "later", "love", "good",
            "night", "morning", "please", "help", "time", "work", "home", "phone", "with", "your",
        )
        val rnd = Random(7)
        var top1 = 0
        var top3 = 0
        val misses = ArrayList<String>()
        for (w in words) {
            val got = YapWords.glide(trailFor(w, rnd, wobble = 0.28f), centers, prev = null)
            if (got.firstOrNull()?.lowercase() == w) top1++ else misses += "$w→${got.take(3)}"
            if (got.take(3).any { it.lowercase() == w }) top3++
        }
        println("glide top1=$top1/${words.size} top3=$top3/${words.size} misses=$misses")
        assertTrue("glide top-1 too low ($top1/${words.size}): $misses", top1 >= words.size * 0.8)
        assertTrue("glide top-3 too low ($top3/${words.size})", top3 >= words.size * 0.92)
    }

    @Test
    fun vocabularyIsYoursStraightAway() {
        val swipe = trailFor("zorvath", Random(3), wobble = 0.1f)
        assertTrue("Zorvath" !in YapWords.glide(swipe, centers, prev = null))
        YapWords.useVocabulary(listOf("Zorvath Labs", "R2-D2"))
        try {
            assertEquals("Zorvath", YapWords.glide(swipe, centers, prev = null).first())
            // In a private field, none of your own words turn up.
            assertTrue("Zorvath" !in YapWords.glide(swipe, centers, prev = null, personal = false))
            assertEquals("Zorvath", YapWords.suggest("zorvath").autocorrect)
            assertNull(YapWords.suggest("Zorvath").autocorrect)
            assertTrue("Zorvath" in YapWords.completions("zor"))
        } finally {
            YapWords.useVocabulary(emptyList())
        }
    }

    @Test
    fun aSwipePutRightLeansThatWayNextTime() {
        val swipe = trailFor("pit", Random(1), wobble = 0.05f)
        val (read, meant) = YapWords.glide(swipe, centers, prev = null)
        repeat(3) { YapWords.learnSwap(read, meant) }
        assertEquals(meant, YapWords.glide(swipe, centers, prev = null).first())
        repeat(3) { YapWords.learnSwap(meant, read) }
        assertEquals(read, YapWords.glide(swipe, centers, prev = null).first())
    }
}
