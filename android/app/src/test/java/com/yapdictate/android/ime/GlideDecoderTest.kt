package com.yapdictate.android.ime

import androidx.compose.ui.geometry.Offset
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import kotlin.math.sin

class GlideDecoderTest {

    private companion object {
        val dict = File("src/main/assets/dict")
        val lexicon = GlideLexicon.parse(File(dict, "en_glide.txt").readText())
        val pairs = GlidePairs(File(dict, "en_pairs.txt").readText())
        val decoder = GlideDecoder(listOf(lexicon))

        const val PITCH = 100f
        const val ROW = 138.5f
        val centers: Map<Char, Offset> = buildMap {
            val offsets = floatArrayOf(0f, 0.5f, 1.5f)
            listOf("qwertyuiop", "asdfghjkl", "zxcvbnm").forEachIndexed { r, row ->
                row.forEachIndexed { i, c -> put(c, Offset((i + offsets[r]) * PITCH, r * ROW)) }
            }
        }
        val keys = GlideKeys.from(centers)!!
    }

    /** A steady hand: through the middle of each key, bowing a little on the way. */
    private fun pathFor(word: String, bow: Float = 0f): List<Offset> {
        val stops = GlideLexicon.keyPath(word)!!.map { centers.getValue('a' + it.toInt()) }
        return buildList {
            for ((a, b) in stops.zipWithNext()) for (s in 0 until 12) {
                val t = s / 12f
                add(a + (b - a) * t + Offset(0f, bow * PITCH * sin(t * Math.PI).toFloat()))
            }
            add(stops.last())
        }
    }

    private fun read(word: String, after: String? = null, habits: GlideHabits? = null) =
        decoder.decode(pathFor(word), keys, after?.let(pairs::followers).orEmpty(), habits).map { it.word }

    /** 245 swipes real people made, by people the decoder's weights weren't fitted to. */
    @Test
    fun realSwipesReadAsWhatWasMeant() {
        val swipes = javaClass.getResource("/real_swipes.txt")!!.readText().lines().filter { it.isNotBlank() && it[0] != '#' }
        var first = 0
        var offered = 0
        for (line in swipes) {
            val (word, previous, steps) = line.split('|')
            var x = 0
            var y = 0
            val path = steps.split(' ').map { step ->
                val (dx, dy) = step.split(',').map(String::toInt)
                x += dx
                y += dy
                Offset(x.toFloat(), y.toFloat())
            }
            val guesses = decoder.decode(path, keys, pairs.followers(previous.lowercase())).map { it.word.lowercase() }
            if (guesses.firstOrNull() == word.lowercase()) first++
            if (word.lowercase() in guesses) offered++
        }
        println("real swipes: first ${100 * first / swipes.size}%, offered ${100 * offered / swipes.size}% of ${swipes.size}")
        assertTrue("first guess right on only $first of ${swipes.size}", first > swipes.size * 0.86)
        assertTrue("offered on only $offered of ${swipes.size}", offered > swipes.size * 0.94)
    }

    @Test
    fun aCarefulPathReadsAsItsWord() {
        for (word in listOf("hello", "keyboard", "tomorrow", "thanks", "really", "people", "I'm", "don't", "Monday")) {
            assertEquals(word, read(word).firstOrNull())
            assertEquals(word, decoder.decode(pathFor(word, bow = 0.25f), keys).firstOrNull()?.word)
        }
    }

    @Test
    fun theWordBeforeSettlesACloseCall() {
        val alone = decoder.decode(pathFor("for"), keys).first { it.word == "for" }.score
        val after = decoder.decode(pathFor("for"), keys, pairs.followers("looking")).first { it.word == "for" }.score
        assertTrue(after > alone)
    }

    @Test
    fun scribblesAndNonsenseReadAsNothing() {
        assertTrue(decoder.decode(listOf(Offset(0f, 0f)), keys).isEmpty())
        assertTrue(decoder.decode(listOf(Offset(0f, 0f), Offset(20f, 0f)), keys).isEmpty())
        assertTrue(decoder.decode(listOf(Offset(Float.NaN, 0f), Offset(200f, 0f)), keys).isEmpty())
        assertTrue(decoder.decode(listOf(Offset(0f, 0f), Offset(Float.POSITIVE_INFINITY, 0f)), keys).isEmpty())
        // Back and forth across the whole keyboard fits no word.
        val scribble = (0 until 9).map { Offset(if (it % 2 == 0) -25f else 925f, if (it % 2 == 0) 0f else 2 * ROW) }
        assertEquals(emptyList<String>(), decoder.decode(scribble, keys).map { it.word })
    }

    @Test
    fun correctionsWinNextTime() {
        val (read, other) = read("pit").let { it[0] to it[1] }
        val habits = object : GlideHabits {
            override fun boost(word: String) = 0.0
            override fun corrections(predicted: String) =
                if (predicted == read.lowercase()) mapOf(other.lowercase() to 2.1) else emptyMap()
        }
        assertEquals(other, read("pit", habits = habits).first())
        assertEquals("a swipe that reads as something else is left alone", "hello", read("hello", habits = habits).first())
    }

    @Test
    fun theListKnowsItsWords() {
        assertTrue(lexicon.size > 25_000)
        assertTrue(lexicon.contains("Hello") && lexicon.contains("i'm"))
        assertFalse(lexicon.contains("zzyzx") || lexicon.contains("a") || lexicon.contains("50"))
    }
}
