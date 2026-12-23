package com.yapdictate.android.ime

import android.text.InputType.TYPE_CLASS_TEXT
import android.text.InputType.TYPE_TEXT_VARIATION_PASSWORD
import android.view.inputmethod.EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING
import com.yapdictate.android.core.YapSettings
import com.yapdictate.android.speech.LocalSpeechProblem
import com.yapdictate.android.speech.SpeechPolicy
import com.yapdictate.android.speech.SpeechRecovery
import com.yapdictate.android.speech.SpeechRoute
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.withContext
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

class EditorSessionTest {
    private val ordinary = describeField(TYPE_CLASS_TEXT, 0)
    private val incognito = describeField(TYPE_CLASS_TEXT, IME_FLAG_NO_PERSONALIZED_LEARNING)
    private val password = describeField(TYPE_CLASS_TEXT or TYPE_TEXT_VARIATION_PASSWORD, 0)

    /** A keyboard without the keys: which app connection it has, and what has come of what was said and swiped. */
    private inner class Keyboard {
        var connection: Any = Any()
        val editors = EditorSessions(CoroutineScope(Dispatchers.Unconfined + Job())) { connection }
        val typed = mutableListOf<String>()
        val history = mutableListOf<String>()
        val learned = mutableListOf<String>()

        fun go(field: FieldInfo, to: Any = Any()) { connection = to; editors.enter(field) }

        /** The same steps as the keyboard's commitVoice. */
        fun land(ticket: DictationTicket, words: String) = ticket.redeem {
            typed += words
            if (it.mayKeep) history += words
            if (it.mayLearn) learned += words
        }
        fun assertUntouched(why: String) {
            assertEquals(why, emptyList<String>(), typed + history + learned)
        }
    }

    /** Every way out of a field there is. */
    private val waysOut: Map<String, Keyboard.() -> Unit> = mapOf(
        "to an ordinary field" to { go(ordinary) },
        "to an incognito field" to { go(incognito) },
        "to a password" to { go(password) },
        "the same field starts over" to { go(ordinary, connection) },
        "the same field starts over as a private one" to { go(incognito, connection) },
        "the field finishes" to { editors.leave() },
        "finishes, then another starts" to { editors.leave(); go(ordinary) },
        "the connection changes before anyone says so" to { connection = Any() },
    )

    @Test fun suggestionsAndSwipesDontFollowYouToAnotherField() {
        for ((way, leave) in waysOut) for (stubborn in listOf(false, true)) {
            val keyboard = Keyboard().apply { go(ordinary) }
            val decoded = CompletableDeferred<String>()
            keyboard.editors.current.launch { editor ->
                // A decoder in the middle of a word doesn't hear that it has been cancelled.
                val word = editor.still { if (stubborn) withContext(NonCancellable) { decoded.await() } else decoded.await() }
                keyboard.typed += word
                if (editor.mayLearn) keyboard.learned += word
            }
            keyboard.leave()
            decoded.complete("word")
            keyboard.assertUntouched("$way, stubborn=$stubborn")
        }
    }

    @Test fun theyDoLandWhenYouStay() {
        val keyboard = Keyboard().apply { go(ordinary) }
        val decoded = CompletableDeferred<String>()
        keyboard.editors.current.launch { editor -> keyboard.typed += editor.still { decoded.await() } }
        decoded.complete("word")
        assertEquals(listOf("word"), keyboard.typed)
    }

    @Test fun aSwipeBegunInOneFieldIsNothingInTheNext() {
        val keyboard = Keyboard().apply { go(incognito) }
        val fingerDown = keyboard.editors.current
        keyboard.go(ordinary)
        fingerDown.launch { keyboard.typed += "swiped" }
        assertFalse(fingerDown.mayLearn)
        keyboard.assertUntouched("lifted in another field")
    }

    @Test fun lateWordsOfADictationAreDropped() {
        for (from in listOf(ordinary, incognito)) for ((way, leave) in waysOut) {
            val keyboard = Keyboard().apply { go(from) }
            val ticket = DictationTicket(keyboard.editors.current)
            keyboard.leave()
            assertFalse(way, ticket.isGood)
            assertFalse(way, keyboard.land(ticket, "what was said"))
            keyboard.assertUntouched(way)
        }
    }

    @Test fun whatIsSaidInPrivateIsTypedAndNothingElse() {
        val keyboard = Keyboard().apply { go(incognito) }
        assertTrue(keyboard.land(DictationTicket(keyboard.editors.current), "in private"))
        assertEquals(listOf("in private"), keyboard.typed)
        assertEquals(emptyList<String>(), keyboard.history + keyboard.learned)

        keyboard.go(ordinary)
        assertTrue(keyboard.land(DictationTicket(keyboard.editors.current), "in the open"))
        assertEquals(listOf("in the open"), keyboard.history)
        assertEquals(listOf("in the open"), keyboard.learned)
    }

    @Test fun aDictationLandsOnce() {
        val keyboard = Keyboard().apply { go(ordinary) }
        val ticket = DictationTicket(keyboard.editors.current)
        assertTrue(keyboard.land(ticket, "once"))
        assertFalse(keyboard.land(ticket, "twice"))
        assertEquals(listOf("once"), keyboard.typed)
    }

    /** What was said in a private field is still in the recording when the recognizer fails. */
    @Test fun aRecoveryNeverTakesPrivateSpeechToTheCloud() {
        val keyboard = Keyboard()
        val consenting = YapSettings(allowCloudRecognition = true)
        fun policy() = SpeechPolicy.of(consenting, privateField = !keyboard.editors.current.mayUseCloud)

        keyboard.go(incognito)
        val began = policy()
        assertFalse(began.allowCloud)
        for ((way, leave) in waysOut) {
            keyboard.go(incognito)
            keyboard.leave()
            val now = policy().within(began)
            for (usable in listOf(true, false)) assertNotEquals(way, SpeechRoute.Cloud, now.route(usable, onDeviceGaveUp = true))
            for (problem in LocalSpeechProblem.entries + null) for (again in listOf(true, false)) {
                assertNotEquals(way, SpeechRecovery.SwitchToCloud, now.afterFailure(SpeechRoute.OnDevice, problem, again))
            }
        }
        // And the other way round: consent for an ordinary field ends with it.
        keyboard.go(ordinary)
        val open = policy()
        assertTrue(open.allowCloud)
        keyboard.go(incognito)
        assertFalse(policy().within(open).allowCloud)
        keyboard.editors.leave()
        assertFalse(policy().within(open).allowCloud)
    }

    @Test fun aFieldThatsOverAllowsNothing() {
        val keyboard = Keyboard()
        fun assertNothing(e: EditorSession) = assertFalse(e.isCurrent || e.mayDictate || e.maySuggest || e.mayLearn || e.mayKeep || e.mayUseCloud)
        assertNothing(keyboard.editors.current)
        keyboard.go(ordinary)
        val first = keyboard.editors.current
        assertTrue(first.mayDictate && first.maySuggest && first.mayLearn && first.mayKeep && first.mayUseCloud)
        keyboard.go(ordinary, keyboard.connection)
        assertNothing(first)
        assertNotEquals(first.id, keyboard.editors.current.id)
        val second = keyboard.editors.current
        keyboard.editors.leave()
        assertNothing(second)
        assertNothing(keyboard.editors.current)
    }

    @Test fun passwordsArentDictated() {
        val keyboard = Keyboard().apply { go(password) }
        assertFalse(keyboard.editors.current.mayDictate)
        assertFalse(keyboard.editors.current.mayUseCloud)
    }

    /** The keyboard itself can't run without a phone, so this holds it to the sessions by its source. */
    @Test fun theKeyboardGoesThroughTheSession() {
        val source = File("src/main/java/com/yapdictate/android/ime/YapInputMethodService.kt").readText()
        fun body(of: String) = source.substringAfter("fun $of(").substringBefore("\n    }\n")
        for (boundary in listOf("onStartInput", "onStartInputView", "onFinishInput", "onFinishInputView", "writeInNote", "leaveNote")) {
            assertTrue(boundary, "leaveField()" in body(boundary))
        }
        for (ends in listOf("editors.leave()", "speech.cancel()", "dictation = null", "strip = null", "lastSuggest = null", "pendingPolish = null")) {
            assertTrue(ends, ends in body("leaveField"))
        }
        assertEquals(2, Regex("""yap\.commitDictation\([^\n]*keep = editor\.mayKeep\)""").findAll(source).count())
        assertEquals(2, Regex("""yap\.commitDictation\(""").findAll(source).count())
        assertFalse("field.allowLearning" in source || "field.keepsNothing" in source || "field.forbidsCloudSpeech" in source)
        assertTrue("dictation?.takeIf { it.isGood } ?: return" in body("onSpeechState"))
        assertTrue("editor.still {" in body("refreshSuggestions") && "editor.still {" in body("commitGlide") && "editor.still {" in body("offerPolish"))
    }
}
