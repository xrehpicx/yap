package com.yapdictate.android.core

import com.yapdictate.android.meeting.MeetingMessage
import com.yapdictate.android.meeting.maySend
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.util.concurrent.CountDownLatch
import kotlin.concurrent.thread

/** Privacy Lock coming on in the middle of a capture. */
class CapturePassTest {
    @get:Rule val folder = TemporaryFolder()
    private val repo by lazy { YapRepository(folder.root) }
    private fun lock(on: Boolean) = repo.updateSettings { it.copy(privacyLockEnabled = on) }
    private fun heard() = repo.turns.value.map { it.text }

    @Test fun whatsHeardAfterTheLockIsntSaved() {
        val pass = repo.openCapture()!!
        assertNotNull(pass.keep { repo.addTurn("before") })
        lock(true)
        assertFalse(pass.isOpen)
        assertNull(pass.keep { repo.addTurn("after") })
        assertEquals(listOf("before"), heard())
        assertFalse("after" in File(folder.root, "turns.json").readText())
    }

    /** Said before the lock, and recognized after it came off again. */
    @Test fun unlockingDoesntLetTheOldCaptureCarryOn() {
        val pass = repo.openCapture()!!
        lock(true)
        lock(false)
        assertFalse(pass.isOpen)
        assertNull(pass.keep { repo.addTurn("said before the lock") })
        assertNotNull(repo.openCapture()!!.keep { repo.addTurn("a new capture") })
        assertEquals(listOf("a new capture"), heard())
    }

    @Test fun nothingStartsWhileLocked() {
        lock(true)
        assertNull(repo.openCapture())
        lock(false)
        assertNotNull(repo.openCapture())
    }

    @Test fun aCaptureThatEndedStaysEnded() {
        val pass = repo.openCapture()!!
        pass.end()
        assertNull(pass.keep { repo.addTurn("late") })
        assertEquals(emptyList<String>(), heard())
    }

    @Test fun otherSettingsDontEndIt() {
        val pass = repo.openCapture()!!
        repo.updateSettings { it.copy(trueBlack = true) }
        lock(false)
        assertTrue(pass.isOpen)
    }

    /** [CapturePass.end] and a save take turns too, whoever calls it. */
    @Test fun endingWaitsForWhatsBeingSaved() {
        val pass = repo.openCapture()!!
        val saving = CountDownLatch(1)
        val carryOn = CountDownLatch(1)
        val saver = thread { pass.keep { saving.countDown(); carryOn.await(); repo.addTurn("halfway") } }
        saving.await()
        var savedByTheEnd: List<String>? = null
        val ender = thread { pass.end(); savedByTheEnd = heard() }
        ender.join(200)
        assertTrue("it ended in the middle of a save", ender.isAlive)
        carryOn.countDown()
        listOf(saver, ender).forEach { it.join() }
        assertEquals(listOf("halfway"), savedByTheEnd)
        assertNull(pass.keep { repo.addTurn("late") })
    }

    @Test fun nothingIsSavedOnceEndHasReturned() {
        repeat(50) { round ->
            val pass = repo.openCapture()!!
            val going = CountDownLatch(1)
            val speaking = thread { repeat(40) { i -> pass.keep { repo.addTurn("$round-$i") }; if (i == 3) going.countDown() } }
            going.await()
            pass.end()
            val atTheEnd = repo.turns.value.size
            speaking.join()
            assertEquals(atTheEnd, repo.turns.value.size)
            repo.clearTimeline()
        }
    }

    /** The lock waits for a turn that's being written, and no turn gets in behind it. */
    @Test fun theLockAndATurnCantCross() {
        repeat(50) { round ->
            lock(false)
            val pass = repo.openCapture()!!
            val going = CountDownLatch(1)
            var lockedAt = -1
            val speaking = thread {
                repeat(40) { i ->
                    pass.keep { repo.addTurn("$round-$i") }
                    if (i == 3) going.countDown()
                }
            }
            going.await()
            lock(true)
            lockedAt = repo.turns.value.size
            speaking.join()
            assertEquals(lockedAt, repo.turns.value.size)
            repo.clearTimeline()
        }
    }

    // ---------- the other phone ----------

    private val turn = MeetingMessage.Turn("a", "what I said", 0, 1, 20f, owner = true)
    private val voice = MeetingMessage.Hello("Raj", listOf(0.1f, 0.2f))

    @Test fun aMeetingIsOpenOnlyWhileItsOnAndUnlocked() {
        assertFalse(repo.isMeetingOpen)
        repo.setAmbientState(true, null)
        assertFalse("listening for yourself", repo.isMeetingOpen)
        repo.setAmbientState(true, 1_000L)
        assertTrue(repo.isMeetingOpen)
        lock(true)
        assertFalse("locked", repo.isMeetingOpen)
        lock(false)
        repo.setAmbientState(false, null)
        assertFalse("over", repo.isMeetingOpen)
    }

    @Test fun wordsAndVoiceOnlyGoOutInAnOpenMeeting() {
        for (m in listOf(turn, voice)) {
            assertTrue(maySend(m, meetingOpen = true, locked = false))
            assertFalse(maySend(m, meetingOpen = false, locked = false))
        }
        assertTrue(maySend(MeetingMessage.Hello("Raj"), meetingOpen = false, locked = false))
        assertTrue(maySend(MeetingMessage.Ping(1), meetingOpen = false, locked = false))
    }

    @Test fun nothingAtAllGoesOutWhileLocked() {
        for (m in listOf(turn, voice, MeetingMessage.Hello("Raj"), MeetingMessage.Ping(1), MeetingMessage.Pong(1, 2))) for (open in listOf(true, false)) {
            assertFalse(maySend(m, meetingOpen = open, locked = true))
        }
    }

    /** The service and the link need a phone to run, so this holds them to it by their source. */
    @Test fun captureAndSharingWatchTheLock() {
        val service = File("src/main/java/com/yapdictate/android/service/YapServices.kt").readText()
        assertTrue(Regex("""it\.privacyLockEnabled \}\.distinctUntilChanged\(\)\.collect \{ locked -> if \(locked\) lockDown\(\) \}""").containsMatchIn(service))
        val lockDown = service.substringAfter("fun lockDown()").substringBefore("\n    }\n")
        for (step in listOf("pass?.end()", "engine?.destroy()", "stopSelf()")) assertTrue(step, step in lockDown)
        for (saving in Regex("""repo\.(addTurn|mergeSpeakers)\(|meetingLink\.localTurn\(""").findAll(service)) {
            assertTrue(service.substring(saving.range.first, saving.range.first + 60), "pass.keep {" in service.substring(maxOf(0, saving.range.first - 900), saving.range.first))
        }

        val link = File("src/main/java/com/yapdictate/android/meeting/YapMeetingLink.kt").readText()
        assertEquals("one way out", 1, Regex("""sendPayload\(""").findAll(link).count())
        assertTrue(Regex("""if \(!maySend\(m, repository\.isMeetingOpen, isLocked\)\) return\s+peerId\?\.let \{ client\.sendPayload""").containsMatchIn(link))
    }
}
