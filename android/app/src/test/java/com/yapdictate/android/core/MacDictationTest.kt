package com.yapdictate.android.core

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.serialization.json.Json
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.IOException
import java.util.Base64
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlin.math.PI
import kotlin.math.sin

class MacDictationTest {
    private val json = Json { ignoreUnknownKeys = true }
    private val rate = MacDictation.SAMPLE_RATE

    /** Gathers audio as Yap for Mac does, and "reads" it as how many seconds it was. */
    private inner class PretendMac {
        val held = ConcurrentHashMap<String, ArrayList<Short>>()
        val sizes = ArrayList<Int>()
        val speech = ArrayList<Boolean>()
        val cancelled = ArrayList<String>()
        /** Its owner starts dictating once this many takes are written. */
        var busyAfter = Int.MAX_VALUE
        var loseOnce = -1
        val seqs = ConcurrentHashMap<String, Int>()
        var pause: () -> Unit = {}
        var pieces = 0

        fun ask(path: String, body: String): String = when (path) {
            MacDictation.CHUNK -> {
                val chunk = json.decodeFromString(MacStreamChunk.serializer(), body)
                val mine = held.getOrPut(chunk.sessionId) { ArrayList() }
                val bytes = Base64.getDecoder().decode(chunk.audioBase64)
                if (sizes.size >= busyAfter) throw IllegalStateException("busy")
                pause()
                // The Mac takes a piece it already has as said, and doesn't add it again.
                if (seqs.put(chunk.sessionId, chunk.seq) != chunk.seq) {
                    for (i in bytes.indices step 2) mine += ((bytes[i].toInt() and 0xFF) or (bytes[i + 1].toInt() shl 8)).toShort()
                    speech += chunk.isSpeech
                }
                if (pieces++ == loseOnce) throw IOException("the answer went astray")
                check(mine.size <= 60 * rate) { "a dictation holds at most 60 seconds" }
                """{"sessionId":"${chunk.sessionId}","seq":${chunk.seq},"partialText":"${mine.size / rate}s so far","acceptedBytes":1}"""
            }
            MacDictation.FINISH -> {
                val id = json.decodeFromString(MacStreamFinish.serializer(), body).sessionId
                val size = held.remove(id)!!.size
                sizes += size
                """{"sessionId":"$id","rawText":"um ${size / rate}s","polishedText":null}"""
            }
            else -> "{}".also { cancelled += json.decodeFromString(MacStreamCancel.serializer(), body).sessionId }
        }
    }

    private val mac = PretendMac()
    private val words = ArrayList<String>()
    private var text: String? = null
    private var failure: Exception? = null
    private val over = CountDownLatch(1)
    private val scope = CoroutineScope(Dispatchers.Default)

    private fun dictation() = MacDictation(
        scope, { path, body, _ -> mac.ask(path, body) },
        onWords = { synchronized(words) { words += it } },
        onDone = { text = it; over.countDown() },
        onFailed = { failure = it; over.countDown() },
    )

    private fun tone(seconds: Double, loud: Boolean = true) =
        ShortArray((seconds * rate).toInt()) { (sin(2 * PI * 220 * it / rate) * if (loud) 6_000 else 12).toInt().toShort() }

    /** Fed as the microphone does, 20 ms at a time. */
    private fun MacDictation.say(samples: ShortArray) = samples.asList().chunked(320).forEach { append(it.toShortArray()) }
    private fun awaitEnd() = assertTrue("still going", over.await(10, TimeUnit.SECONDS))

    @Test
    fun wordsComeAsYouSpeakAndThenTheText() {
        val dictation = dictation()
        dictation.say(tone(2.5))
        dictation.finish()
        awaitEnd()
        assertEquals("um 2s", text)
        assertEquals("2s so far", words.last())
        assertEquals(listOf((2.5 * rate).toInt()), mac.sizes)
        assertEquals("nothing left to read here", 0, dictation.unread().size)
    }

    @Test
    fun aMacThatFellBehindGetsTheRestAtOnce() {
        val busy = CountDownLatch(1)
        mac.pause = { busy.await(5, TimeUnit.SECONDS) }
        dictation().apply { say(tone(8.0)); finish() }
        busy.countDown()
        awaitEnd()
        assertEquals("um 8s", text)
        assertTrue("sent in ${mac.pieces} pieces", mac.pieces <= 2)
    }

    @Test
    fun aLongDictationIsCutAtAPause() {
        val dictation = dictation()
        dictation.say(tone(43.0))
        dictation.say(tone(1.0, loud = false))
        dictation.say(tone(90.0)) // Never pauses: it has to be cut somewhere.
        dictation.finish()
        awaitEnd()
        assertEquals(listOf(44, 56, 34), mac.sizes.map { it / rate })
        assertEquals("um 44s um 56s um 34s", text)
        assertTrue("later words follow the earlier takes", words.last().startsWith("um 44s um 56s "))
    }

    @Test
    fun silenceIsMarkedSoTheMacCanSkipIt() {
        val dictation = dictation()
        dictation.say(tone(1.0))
        while (synchronized(words) { words.isEmpty() }) Thread.sleep(5)
        dictation.say(tone(1.0, loud = false))
        dictation.finish()
        awaitEnd()
        assertEquals(listOf(true, false), mac.speech)
    }

    @Test
    fun whateverTheMacDidNotFinishIsStillHere() {
        mac.busyAfter = 1
        val first = tone(43.0) + tone(1.0, loud = false)
        val second = ShortArray(5 * rate + 100) { (it % 9_000).toShort() }
        val dictation = dictation()
        dictation.say(first)
        dictation.say(second)
        awaitEnd()
        assertEquals("busy", failure?.message)
        assertEquals("um 44s", dictation.written)
        assertArrayEquals(second, dictation.unread())
        // The microphone goes on, and none of it is lost.
        dictation.say(tone(0.5))
        assertEquals(second.size + rate / 2, dictation.unread().size)
        assertEquals(null, text)
    }

    @Test
    fun aLostAnswerIsAskedForAgainOnce() {
        mac.loseOnce = 0
        dictation().apply { say(tone(3.0)); finish() }
        awaitEnd()
        assertEquals("um 3s", text)
        assertEquals(listOf(3 * rate), mac.sizes)
    }

    @Test
    fun thrownAwayMeansTheMacForgetsIt() {
        val dictation = dictation()
        dictation.say(tone(1.0))
        while (synchronized(words) { words.isEmpty() }) Thread.sleep(5)
        dictation.cancel(scope)
        for (i in 0 until 200) if (mac.cancelled.isEmpty()) Thread.sleep(5)
        assertEquals(mac.held.keys.toList(), mac.cancelled)
        assertFalse(over.await(50, TimeUnit.MILLISECONDS))
    }
}
