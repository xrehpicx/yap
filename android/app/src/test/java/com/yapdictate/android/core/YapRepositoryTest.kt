package com.yapdictate.android.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.util.concurrent.CyclicBarrier
import java.util.concurrent.atomic.AtomicReference
import kotlin.concurrent.thread

class YapRepositoryTest {
    @get:Rule val folder = TemporaryFolder()
    private var now = 1_800_000_000_000L
    private fun repository() = YapRepository(folder.root) { now }
    private val clipboardFile get() = File(folder.root, "clipboard.json")
    private fun YapRepository.clips() = clipboardHistory.value.map { it.text }

    // ---------- clipboard ----------

    @Test fun secretsNeverReachTheDisk() {
        val repo = repository()
        for (clip in listOf("482913", "Your code is 482913", "4111 1111 1111 1111", "Tr0ub4dor&3")) assertNull(clip, repo.recordClipboard(clip))
        assertNotNull(repo.recordClipboard("see you at seven"))
        assertEquals(listOf("see you at seven"), repo.clips())
        val written = clipboardFile.readText()
        for (clip in listOf("482913", "4111", "Tr0ub4dor")) assertFalse(clip, clip in written)
    }

    @Test fun clipsGoWhenTheirTimeIsUp() {
        val repo = repository()
        repo.recordClipboard("old")
        now += ClipboardKeep.DAY.millis - 1
        repo.recordClipboard("new")
        assertEquals(listOf("new", "old"), repo.clips())
        now += 1
        repo.purgeClipboard()
        assertEquals(listOf("new"), repo.clips())
        assertFalse("old" in clipboardFile.readText())
    }

    @Test fun startingAgainPurgesWhatRanOutMeanwhile() {
        repository().recordClipboard("old")
        now += ClipboardKeep.DAY.millis
        assertTrue("old" in clipboardFile.readText())
        assertEquals(emptyList<String>(), repository().clips())
        assertFalse("old" in clipboardFile.readText())
    }

    @Test fun startingAgainPurgesSecretsAnOlderYapKept() {
        clipboardFile.writeText("""[{"id":"A","text":"482913","createdAtMillis":$now},{"id":"B","text":"lunch at one","createdAtMillis":$now}]""")
        assertEquals(listOf("lunch at one"), repository().clips())
        assertFalse("482913" in clipboardFile.readText())
    }

    /** The clip still on the system clipboard looks new to every new process. */
    @Test fun seeingACopyAgainDoesntMakeItYounger() {
        val copiedAt = now
        repository().recordClipboard("still there", copiedAt)
        now += ClipboardKeep.DAY.millis - 1
        assertNotNull(repository().recordClipboard("still there", copiedAt))
        now += 1
        val repo = repository()
        assertNull(repo.recordClipboard("still there", copiedAt))
        assertEquals(emptyList<String>(), repo.clips())
    }

    @Test fun pinnedClipsStayUnlessToldToExpire() {
        val repo = repository()
        val id = repo.recordClipboard("my address")!!.id
        repo.togglePinClipboard(id)
        now += 30 * ClipboardKeep.DAY.millis
        repo.purgeClipboard()
        assertEquals(listOf("my address"), repo.clips())
        repo.updateSettings { it.copy(clipboardPinsExpire = true) }
        assertEquals(emptyList<String>(), repo.clips())
    }

    @Test fun takingThePinOutOfAnOldClipDropsIt() {
        val repo = repository()
        val id = repo.recordClipboard("my address")!!.id
        repo.togglePinClipboard(id)
        now += ClipboardKeep.DAY.millis
        repo.togglePinClipboard(id)
        assertEquals(emptyList<String>(), repo.clips())
        assertFalse("my address" in clipboardFile.readText())
    }

    /** It gets what's left of its day, not a new one. */
    @Test fun takingThePinOutDoesntRenewAClip() {
        val repo = repository()
        val id = repo.recordClipboard("my address")!!.id
        repo.togglePinClipboard(id)
        now += ClipboardKeep.DAY.millis - 1
        repo.togglePinClipboard(id)
        assertEquals(listOf("my address"), repo.clips())
        now += 1
        repo.purgeClipboard()
        assertEquals(emptyList<String>(), repo.clips())
    }

    @Test fun takingThePinOutOfASecretAnOlderYapKeptDropsIt() {
        clipboardFile.writeText(
            """[{"id":"A","text":"Tr0ub4dor&3","createdAtMillis":$now,"pinned":true},{"id":"B","text":"Account number: 000123456789","createdAtMillis":$now,"pinned":true},{"id":"C","text":"lunch at one","createdAtMillis":$now,"pinned":true}]"""
        )
        val repo = repository()
        assertEquals(3, repo.clips().size)
        for (id in listOf("A", "B", "C")) repo.togglePinClipboard(id)
        assertEquals(listOf("lunch at one"), repo.clips())
        val written = clipboardFile.readText()
        assertFalse("Tr0ub4dor" in written || "000123456789" in written)
    }

    @Test fun aShorterTimeOrNoneAtAllAppliesAtOnce() {
        val repo = repository()
        repo.recordClipboard("two hours ago")
        now += 2 * ClipboardKeep.HOUR.millis
        repo.recordClipboard("just now")
        repo.updateSettings { it.copy(clipboardKeep = ClipboardKeep.HOUR) }
        assertEquals(listOf("just now"), repo.clips())
        repo.updateSettings { it.copy(clipboardKeep = ClipboardKeep.NOTHING) }
        assertEquals(emptyList<String>(), repo.clips())
        assertNull(repo.recordClipboard("not kept"))
        assertFalse("not kept" in clipboardFile.readText())
    }

    @Test fun clearingEverythingTakesPinsToo() {
        val repo = repository()
        repo.togglePinClipboard(repo.recordClipboard("pinned")!!.id)
        repo.recordClipboard("loose")
        repo.clearUnpinnedClipboard()
        assertEquals(listOf("pinned"), repo.clips())
        repo.clearClipboard()
        assertEquals("[]", clipboardFile.readText())
    }

    // ---------- settings ----------

    @Test fun settingsFromBeforeKeepSpeechOnThePhone() {
        File(folder.root, "settings.json").writeText("""{"preferOnDeviceRecognition":false,"trueBlack":true}""")
        val settings = repository().settings.value
        assertTrue(settings.trueBlack)
        assertFalse(settings.allowCloudRecognition)
        assertEquals(ClipboardKeep.DAY, settings.clipboardKeep)
    }

    // ---------- many at once ----------

    /** A sync merging on one thread, and the app and keyboard writing on others: nothing may go missing. */
    @Test fun changesMadeAtTheSameMomentAreAllKept() {
        val repo = repository()
        val rounds = 40
        fun remote(i: Int) = YapSyncResponse(
            dictations = listOf(YapSyncDictationWire("REMOTE-$i", "remote $i", "remote $i", (now + i) / 1000.0, "mac", 2)),
            vocabulary = listOf(YapSyncVocabularyWire("RV-$i", "spoken $i", "Written $i", 1.0)),
            ambientTurns = listOf(YapSyncAmbientTurnWire("RT-$i", "Sam", "remote turn $i", (now + i) / 1000.0, "ambient")),
            serverTime = 5.0,
        )
        val work = listOf<(Int) -> Unit>(
            { repo.mergeSyncResponse(remote(it)) },
            { repo.addDictation("local $it", "local $it", YapDictationSource.KEYBOARD) },
            { i -> repo.updateSettings { it.copy(vocabulary = it.vocabulary + YapVocabularyEntry(id = "LV-$i", spokenForm = "a", replacement = "b")) } },
            { repo.addTurn("local turn $it", timestampMillis = now + it) },
            { i -> repo.updateSyncState { it.copy(deletedDictationIds = it.deletedDictationIds + "GONE-$i") } },
            { repo.togglePinClipboard(repo.recordClipboard("clip number $it of these")!!.id) },
        )
        val start = CyclicBarrier(work.size)
        val broke = AtomicReference<Throwable>()
        work.map { step ->
            thread {
                runCatching {
                    repeat(rounds) {
                        start.await()
                        step(it)
                    }
                }.onFailure { broke.set(it); start.reset() }
            }
        }.forEach { it.join() }
        broke.get()?.let { throw it }

        // In memory, and read back from the disk by the next Yap to start.
        for (seen in listOf(repo, repository())) {
            val dictations = seen.history.value.map { it.formattedText }.toSet()
            val words = seen.settings.value.vocabulary.map { it.id }.toSet()
            val turns = seen.turns.value.map { it.text }.toSet()
            for (i in 0 until rounds) {
                assertTrue("remote $i", "remote $i" in dictations)
                assertTrue("local $i", "local $i" in dictations)
                assertTrue("RV-$i", "RV-$i" in words)
                assertTrue("LV-$i", "LV-$i" in words)
                assertTrue("remote turn $i", "remote turn $i" in turns)
                assertTrue("local turn $i", "local turn $i" in turns)
                assertTrue("GONE-$i", "GONE-$i" in seen.syncState.value.deletedDictationIds)
                assertTrue("clip $i", "clip number $i of these" in seen.clips())
            }
        }
    }

    @Test fun aDeletedDictationDoesntComeBackWithTheNextSync() {
        val repo = repository()
        val item = repo.addDictation("gone", "gone", YapDictationSource.APP)
        repo.deleteDictation(item.id)
        repo.mergeSyncResponse(YapSyncResponse(dictations = listOf(YapSyncDictationWire(item.id, "gone", "gone", now / 1000.0, "app", 1))))
        assertEquals(emptyList<YapDictationItem>(), repo.history.value)
    }
}
