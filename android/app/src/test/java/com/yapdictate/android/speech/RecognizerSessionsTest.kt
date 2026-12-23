package com.yapdictate.android.speech

import android.os.Bundle
import android.speech.RecognitionListener
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotSame
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

class RecognizerSessionsTest {
    /** Android's recognizer, as far as this goes: it tells whoever is listening by then. */
    private class Recognizer(val name: String) {
        var listener: RecognitionListener? = null
        /** Every listener it ever had, as a report may already be on its way to an old one. */
        val listeners = mutableListOf<RecognitionListener>()
        var isDestroyed = false
    }

    /** What the engine hears: which callback, by name. */
    private val heard = mutableListOf<String>()
    private val engine = object : RecognitionListener {
        override fun onReadyForSpeech(params: Bundle?) { heard += "ready" }
        override fun onBeginningOfSpeech() { heard += "beginning" }
        override fun onRmsChanged(rmsdB: Float) { heard += "level" }
        override fun onBufferReceived(buffer: ByteArray?) { heard += "buffer" }
        override fun onEndOfSpeech() { heard += "end of speech" }
        override fun onError(error: Int) { heard += "error" }
        override fun onResults(results: Bundle?) { heard += "results" }
        override fun onPartialResults(partialResults: Bundle?) { heard += "partial" }
        override fun onEvent(eventType: Int, params: Bundle?) { heard += "event" }
        override fun onEndOfSegmentedSession() { heard += "end of session" }
    }
    private val underway: List<RecognitionListener.() -> Unit> = listOf(
        { onReadyForSpeech(null) }, { onBeginningOfSpeech() }, { onRmsChanged(3f) }, { onBufferReceived(null) }, { onEndOfSpeech() },
        { onPartialResults(null) }, { onEvent(1, null) },
    )
    private val ends: List<RecognitionListener.() -> Unit> = listOf({ onEndOfSegmentedSession() }, { onResults(null) }, { onError(7) })
    private val everything = underway + ends

    private var made = 0
    private val generations = mutableListOf<Long>()
    private val sessions: RecognizerSessions<Recognizer> = RecognizerSessions(
        attach = { r, id -> generations += id; listenTo(r, id) },
        rest = {},
        destroy = { it.isDestroyed = true },
    )
    private fun listenTo(r: Recognizer, id: Long) {
        r.listener = SessionListener(id, sessions, engine).also { r.listeners += it }
    }
    private fun dictate(route: SpeechRoute = SpeechRoute.OnDevice) = sessions.open(route) { Recognizer("${++made}") }!!.also { sessions.begin() }

    @Test fun whatTheRecognizerSaysDuringADictationIsHeard() {
        for (end in ends) {
            heard.clear()
            val r = dictate()
            underway.forEach { r.listener!!.it() }
            r.listener!!.end()
            assertEquals(underway.size + 1, heard.size)
        }
    }

    /** The engine tries again on the same recognizer, without opening it anew: "busy", say, or a pause. */
    @Test fun aRetryDoesntHearTheAttemptBeforeIt() {
        for (end in ends) {
            val r = dictate()
            val first = r.listener!!
            first.end()
            heard.clear()
            everything.forEach { first.it() }
            assertEquals("it had ended, and the retry hasn't started", emptyList<String>(), heard)

            sessions.begin()
            assertSame(r, sessions.current)
            val second = r.listener!!
            assertNotSame(first, second)
            everything.forEach { first.it() }
            assertEquals("the retry has started", emptyList<String>(), heard)
            assertTrue("nor does a late end stop the retry", sessions.isRunning)
            second.onPartialResults(null)
            second.onResults(null)
            assertEquals(listOf("partial", "results"), heard)
            sessions.close()
            assertFalse(r.isDestroyed)
        }
    }

    @Test fun everyAttemptIsAGenerationOfItsOwn() {
        val r = dictate()
        repeat(3) {
            r.listener!!.onError(8)
            sessions.begin()
        }
        assertEquals(4, generations.distinct().size)
        assertEquals(4, r.listeners.distinct().size)
        r.listeners.dropLast(1).forEach { old -> everything.forEach { old.it() } }
        assertEquals(List(3) { "error" }, heard)
        assertTrue(sessions.isRunning)
    }

    @Test fun anErrorIsOnlyReportedOnce() {
        val r = dictate()
        r.listener!!.onError(7)
        r.listener!!.onError(7)
        r.listener!!.onResults(null)
        assertEquals(listOf("error"), heard)
    }

    @Test fun oneThatWasOnlyOpenedIsntHeard() {
        val r = dictate()
        r.listener!!.onResults(null)
        heard.clear()
        assertSame(r, sessions.open(SpeechRoute.OnDevice) { null })
        assertFalse(sessions.isRunning)
        everything.forEach { r.listener!!.it() }
        assertEquals(emptyList<String>(), heard)
    }

    /** Cancelled before the recognizer had given any sign of listening, which says nothing about what it heard. */
    @Test fun wordsAfterACancelAreDroppedEvenIfItNeverSaidItWasListening() {
        val old = dictate()
        assertEquals("nothing heard yet", emptyList<String>(), heard)
        sessions.retireAll()
        assertTrue(old.isDestroyed)
        assertNull(sessions.current)
        everything.forEach { old.listener!!.it() }
        assertEquals(emptyList<String>(), heard)

        val new = dictate()
        assertNotSame(old, new)
        everything.forEach { old.listener!!.it() }
        assertEquals("nor by the next dictation", emptyList<String>(), heard)
        new.listener!!.onPartialResults(null)
        assertEquals(listOf("partial"), heard)
    }

    /** A late "I'm done" from the old one mustn't make the new one look finished, and so worth keeping. */
    @Test fun aLateEndDoesntEndTheNextOne() {
        val old = dictate()
        sessions.retireAll()
        val new = dictate()
        old.listener!!.onResults(null)
        old.listener!!.onError(7)
        sessions.close()
        assertTrue(new.isDestroyed)
    }

    @Test fun aCancelLeavesNoRecognizerBehind() {
        val local = dictate().also { it.listener!!.onResults(null) }
        val cloud = dictate(SpeechRoute.Cloud).also { it.listener!!.onResults(null) }
        sessions.close()
        assertFalse(local.isDestroyed || cloud.isDestroyed)
        sessions.retireAll()
        assertTrue(local.isDestroyed && cloud.isDestroyed)
    }

    /** Timed out, handed the microphone over, or failed on Yap's side: the recognizer doesn't know yet. */
    @Test fun oneThatNeverSaidItWasDoneIsntUsedAgain() {
        val old = dictate()
        old.listener!!.onReadyForSpeech(null)
        sessions.close()
        assertTrue(old.isDestroyed)
        assertNotSame(old, dictate())
    }

    @Test fun oneThatIsDoneIsKeptButHeardAfresh() {
        for (end in listOf<RecognitionListener.() -> Unit>({ onResults(null) }, { onError(8) }, { onEndOfSegmentedSession() })) {
            val r = dictate()
            r.listener!!.end()
            sessions.close()
            assertFalse(r.isDestroyed)
            assertSame(r, dictate())
            val (before, now) = r.listeners.takeLast(2)
            heard.clear()
            everything.forEach { before.it() }
            assertEquals(emptyList<String>(), heard)
            now.onResults(null)
            assertEquals(listOf("results"), heard)
        }
    }

    @Test fun switchingRecognizersSilencesTheFirst() {
        val local = dictate()
        val cloud = dictate(SpeechRoute.Cloud)
        assertTrue(local.isDestroyed)
        local.listener!!.onPartialResults(null)
        assertEquals(emptyList<String>(), heard)
        cloud.listener!!.onPartialResults(null)
        assertEquals(listOf("partial"), heard)
    }

    @Test fun aGenerationIsNeverUsedTwice() {
        repeat(3) { dictate(); sessions.retireAll(); dictate().listener!!.onResults(null); sessions.close(); dictate(); sessions.retire() }
        assertEquals(generations.sorted().distinct(), generations)
        assertEquals(9, generations.size)
    }

    /** The engine can't run without a phone, so this holds it to its sessions by its source. */
    @Test fun theEngineOnlyListensThroughASession() {
        val source = File("src/main/java/com/yapdictate/android/speech/YapSpeechEngine.kt").readText()
        fun body(of: String) = source.substringAfter("fun $of(").substringBefore("\n    }\n")
        assertEquals(listOf("setRecognitionListener(listenerFor(generationId))"), Regex("""setRecognitionListener\(.*?\)\)""").findAll(source).map { it.value }.toList())
        assertTrue("listenerFor(generationId: Long): RecognitionListener = SessionListener(generationId, recognizers, listener)" in source)
        assertTrue(Regex("""\n        recognizers\.retireAll\(\)\n""").containsMatchIn(body("cancel")))
        assertTrue("fun destroy() = cancel()" in source)
        assertTrue("recognizers.close()" in body("releaseRecognizer") && "recognizers.close()" in body("createRecognizer"))
        assertTrue(Regex("""recognizers\.begin\(\)\s+runCatching \{ r\.startListening""").containsMatchIn(body("listen")))
        assertEquals(1, Regex("""startListening\(""").findAll(source).count())
        assertTrue("one start at a time", body("restartSoon").substringAfter("{\n").trimStart().startsWith("main.removeCallbacksAndMessages(RESTART_TOKEN)"))
        // The error an idle recognizer answers "stop" with isn't heard, so stopping mustn't wait for it.
        assertTrue(Regex("""if \(!recognizers\.isRunning\) \{[^}]*main\.post\(finishTimeout\)\s+return\s+\}\s+runCatching \{ recognizer\?\.stopListening""").containsMatchIn(body("stop")))

        val listener = File("src/main/java/com/yapdictate/android/speech/RecognizerSessions.kt").readText().substringAfter("class SessionListener(")
        val callbacks = Regex("""override fun (on\w+)\(.*""").findAll(listener).toList()
        assertEquals(11, callbacks.size)
        callbacks.forEach { assertTrue(it.value, Regex(""" = pass(\(last = true\))? \{ ${it.groupValues[1]}\(""").containsMatchIn(it.value)) }
    }
}
