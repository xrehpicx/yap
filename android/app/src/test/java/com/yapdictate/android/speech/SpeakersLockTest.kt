package com.yapdictate.android.speech

import com.yapdictate.android.core.CapturePass
import com.yapdictate.android.core.YapRepository
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import kotlin.concurrent.thread
import kotlin.math.PI
import kotlin.math.sin

/** Privacy Lock coming on while Yap is working out whose voice it hears. */
class SpeakersLockTest {
    @get:Rule val folder = TemporaryFolder()
    private val repo by lazy { YapRepository(folder.newFolder("repo")) }
    private val store by lazy { File(folder.root, "voices.json") }
    private fun lock(on: Boolean) = repo.updateSettings { it.copy(privacyLockEnabled = on) }

    /** Everything but the model: a voice sounds like [sound], and [whileListening] happens in the slow part. */
    private inner class Ears : Speakers(log = { whileLearning() }) {
        var sound = floatArrayOf(1f, 0f)
        var whileListening = {}
        var listened = 0
        override fun isReady() = true
        override fun voiceprint(voiced: ShortArray): FloatArray { listened++; whileListening(); return sound }
    }
    private var whileLearning = {}
    private val ears by lazy { Ears().apply { open(store) } }

    /** Quiet, then [seconds] of a tone. */
    private fun clip(seconds: Double) = ShortArray((16_000 * (seconds + 1)).toInt()) { if (it < 16_000) 0 else (8_000 * sin(2 * PI * 200 * it / 16_000)).toInt().toShort() }
    private val sentence = clip(3.0)
    private val yeah = clip(0.3)
    private fun hear(pcm: ShortArray, pass: CapturePass) = ears.identify(pcm, pass = pass)

    private data class Voices(val saved: String?, val profiles: List<VoiceProfile>, val session: List<SpeakerCluster>)
    private fun voices() = Voices(store.takeIf { it.exists() }?.readText(), ears.profiles.value, ears.session.value)

    /** Raj is known by name, so everything Raj says is learned from and saved. */
    @Before fun teachAVoice() {
        val who = hear(sentence, repo.openCapture()!!)!!.match
        ears.rename(who.key, "Raj")
        ears.sound = floatArrayOf(0.8f, 0.6f)
    }

    @Test fun aNamedVoiceIsLearnedFromWhileUnlocked() {
        val before = voices()
        assertEquals("Raj", hear(sentence, repo.openCapture()!!)!!.match.label)
        assertNotEquals(before.saved, voices().saved)
        assertEquals(before.profiles.single().samples + 1, ears.profiles.value.single().samples)
    }

    @Test fun nothingIsLearnedWhenTheLockComesOnWhileListening() {
        val before = voices()
        ears.whileListening = { lock(true) }
        assertNull(hear(sentence, repo.openCapture()!!))
        assertEquals(before, voices())

        // Unlocked again by the time the voice has been worked out: still that old capture.
        lock(false)
        ears.whileListening = { lock(true); lock(false) }
        assertNull(hear(sentence, repo.openCapture()!!))
        assertEquals(before, voices())
    }

    @Test fun aStrangerIsntRememberedEither() {
        val before = voices()
        ears.sound = floatArrayOf(0f, -1f)
        ears.whileListening = { lock(true) }
        assertNull(hear(sentence, repo.openCapture()!!))
        assertEquals(before, voices())
    }

    /** Too short to tell the voice, so it never gets to the slow part. In a new session it would add a speaker. */
    @Test fun aShortUtteranceAfterTheLockAddsNobody() {
        val pass = repo.openCapture()!!
        ears.newSession()
        lock(true)
        assertNull(hear(yeah, pass))
        assertEquals(emptyList<SpeakerCluster>(), ears.session.value)
        lock(false)
        assertNull(hear(yeah, pass))
        assertEquals(emptyList<SpeakerCluster>(), ears.session.value)
        assertNotNull(hear(yeah, repo.openCapture()!!))
        assertEquals(1, ears.session.value.size)
    }

    @Test fun aLockedCaptureIsntEvenListenedTo() {
        val pass = repo.openCapture()!!
        pass.end()
        val listened = ears.listened
        assertNull(hear(sentence, pass))
        assertEquals(listened, ears.listened)
    }

    /** The lock comes on in the middle of learning: it waits, and from then on the voices stay as they are. */
    @Test fun learningAndTheLockTakeTurns() {
        val pass = repo.openCapture()!!
        val before = voices()
        var whenLocked: Voices? = null
        var locking: Thread? = null
        whileLearning = {
            if (locking == null) {
                assertEquals("nothing learned yet", before, voices())
                locking = thread { lock(true); whenLocked = voices() }.also { it.join(200) }
                assertTrue("the lock came on in the middle", locking!!.isAlive)
            }
        }
        assertNotNull(hear(sentence, pass))
        locking!!.join()
        assertFalse(pass.isOpen)
        assertNotEquals(before.saved, whenLocked!!.saved)
        assertEquals(whenLocked, voices())
        assertNull(hear(sentence, pass))
        assertEquals(whenLocked, voices())
    }

    /** The service can't run without a phone, so this holds it to the pass by its source. */
    @Test fun captureHandsItsPassOver() {
        val service = File("src/main/java/com/yapdictate/android/service/YapServices.kt").readText()
        assertTrue("YapSpeakers.identify(pcm, bearing, pass)" in service)
        val link = File("src/main/java/com/yapdictate/android/meeting/YapMeetingLink.kt").readText()
        assertTrue("if (id != peerId || isLocked ||" in link.substringAfter("fun onPayloadReceived("))
    }
}
