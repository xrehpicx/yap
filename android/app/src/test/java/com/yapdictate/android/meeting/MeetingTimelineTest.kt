package com.yapdictate.android.meeting

import com.yapdictate.android.meeting.MeetingTimeline.Action
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class MeetingTimelineTest {
    private fun heard(id: String, text: String, start: Long, loud: Float, speaker: String? = null, owner: Boolean = false, len: Long = 2_000) =
        Heard(id, text, start, start + len, loud, speaker, owner)

    /** A phone's saved notes, driven by its timeline. */
    private class Phone(val me: String, val peer: String, voices: Boolean = true) {
        val timeline = MeetingTimeline({ peer }, { me }, { voices }, { voices })
        val notes = LinkedHashMap<String, Pair<String, String>>()
        fun apply(a: Action) = when (a) {
            is Action.Add -> { val id = "t${notes.size}"; notes[id] = a.speaker to a.text; timeline.added(id) }
            is Action.Revise -> notes[a.turnId] = a.speaker to a.text
            Action.Ignore -> Unit
        }
    }

    @Test fun bothPhonesEndUpWithTheSameNotesWhateverOrderThingsArrive() {
        for (remoteFirst in listOf(true, false)) {
            val sam = Phone("Sam", "Alex"); val alex = Phone("Alex", "Sam")
            fun said(onSam: Heard, sLabel: String, onAlex: Heard, rLabel: String) {
                if (remoteFirst) { sam.apply(sam.timeline.remote(onAlex)); alex.apply(alex.timeline.remote(onSam)) }
                sam.apply(sam.timeline.local(onSam, sLabel)); alex.apply(alex.timeline.local(onAlex, rLabel))
                if (!remoteFirst) { sam.apply(sam.timeline.remote(onAlex)); alex.apply(alex.timeline.remote(onSam)) }
            }
            said(heard("a", "Let's ship the keyboard on Friday", 0, 30f, owner = true), "You",
                heard("b", "Let's chip the keyboard on Friday", 60, 18f, speaker = "Sam"), "Sam")
            said(heard("c", "I'd rather wait for Monday", 5_000, 15f), "Speaker 1",
                heard("d", "I would rather wait until Monday", 5_040, 31f, owner = true), "You")
            assertEquals(listOf("You" to "Let's ship the keyboard on Friday", "Alex" to "I would rather wait until Monday"), sam.notes.values.toList())
            assertEquals(listOf("Sam" to "Let's ship the keyboard on Friday", "You" to "I would rather wait until Monday"), alex.notes.values.toList())
        }
    }

    @Test fun somethingOnlyTheOtherPhoneHeardIsAdded() {
        val p = Phone("Sam", "Alex")
        p.apply(p.timeline.remote(heard("x", "Can you hear me over there", 0, 25f, owner = true)))
        p.apply(p.timeline.remote(heard("y", "Someone else entirely", 9_000, 12f)))
        assertEquals(listOf("Alex" to "Can you hear me over there", "Someone near Alex" to "Someone else entirely"), p.notes.values.toList())
    }

    @Test fun withoutVoiceprintsTheMuchLouderPhonesOwnerIsAssumed() {
        val p = Phone("Sam", "Alex", voices = false)
        p.apply(p.timeline.local(heard("a", "we should test this tomorrow", 0, 12f), "Speaker 1"))
        p.apply(p.timeline.remote(heard("b", "we should test this tomorrow", 30, 27f)))
        assertEquals(listOf("Alex" to "we should test this tomorrow"), p.notes.values.toList())
    }

    @Test fun differentThingsSaidTogetherStaySeparate() {
        assertFalse(MeetingTimeline.same(heard("a", "book the flight tonight", 0, 20f), heard("b", "my battery is dying", 0, 20f)))
        assertFalse(MeetingTimeline.same(heard("a", "yes", 0, 20f, len = 500), heard("b", "yes", 6_000, 20f, len = 500)))
        assertTrue(MeetingTimeline.same(heard("a", "book the flight tonight", 0, 20f), heard("b", "book a flight tonight", 150, 20f)))
    }

    @Test fun repeatedDeliveryIsIgnored() {
        val p = Phone("Sam", "Alex")
        val h = heard("x", "hello there everyone", 0, 20f)
        p.apply(p.timeline.remote(h)); p.apply(p.timeline.remote(h))
        assertEquals(1, p.notes.size)
    }

    @Test fun messagesSurviveTheTripAndJunkIsRejected() {
        val m = MeetingMessage.Turn("id", "Héllo \"there\" 👋", 1, 2, 20.5f, "Alex", true)
        assertEquals(m, MeetingMessage.decode(MeetingMessage.encode(m)))
        val hello = MeetingMessage.encode(MeetingMessage.Hello("Sam", List(512) { -0.123456789f }))
        assertTrue("${hello.size} bytes is over Nearby's 32 KB message limit", hello.size < 32_000)
        assertEquals(null, MeetingMessage.decode("not json".toByteArray()))
    }

    @Test fun clockOffsetUsesTheQuickestRoundTrip() {
        val c = ClockOffset()
        c.sample(1_000, 6_400, 1_800)  // slow, skewed trip
        c.sample(2_000, 7_010, 2_020)  // quick one: they're 5 s ahead
        c.sample(3_000, 8_300, 3_600)
        assertEquals(5_000L, c.offsetMs)
        assertEquals(10_000L, c.toLocal(15_000))
    }
}
