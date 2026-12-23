package com.yapdictate.android.gestures

import com.yapdictate.android.gestures.PoseDetector.Event
import org.junit.Assert.assertEquals
import org.junit.Test

class PoseDetectorTest {
    private val d = PoseDetector()
    private var t = 10_000L
    private val events = ArrayList<Event>()

    /** Hold a pose for [ms], with gravity samples every 60 ms like the real sensor. */
    private fun hold(x: Float, y: Float, z: Float, ms: Long) {
        val end = t + ms
        while (t < end) { d.gravity(x, y, z, t)?.let(events::add); t += 60 }
    }
    private fun looking(ms: Long = 1_000) = hold(0f, 6.5f, 7f, ms)
    private fun atEar(ms: Long = 1_000) = hold(5f, 8f, 1f, ms)
    private fun near(v: Boolean) = d.proximity(v, t)

    @Test fun liftingToTheEarRaisesAndLoweringEnds() {
        near(false); looking(); atEar(200); near(true); atEar()
        assertEquals(listOf(Event.Raised), events)
        near(false); looking(600)
        assertEquals(listOf(Event.Raised, Event.Lowered), events)
    }

    @Test fun briefProximityFlickerDoesNotEndIt() {
        near(false); looking(); near(true); atEar(600)
        near(false); atEar(120); near(true); atEar(600)
        assertEquals(listOf(Event.Raised), events)
    }

    @Test fun goingIntoAPocketUpsideDownDoesNothing() {
        near(false); looking(); near(true); hold(1f, -9.5f, 1f, 2_000)
        assertEquals(emptyList<Event>(), events)
    }

    @Test fun alreadyCoveredInABagDoesNothing() {
        near(true); atEar(3_000)
        assertEquals(emptyList<Event>(), events)
    }

    @Test fun coveringTheSensorWhileReadingDoesNothing() {
        near(false); looking(); near(true); looking(2_000)
        assertEquals(emptyList<Event>(), events)
    }

    @Test fun holdingUprightLongAfterLookingDoesNothing() {
        near(false); looking(); atEar(4_000); near(true); atEar(1_000)
        assertEquals(emptyList<Event>(), events)
    }

    @Test fun flippingFaceDownThenUp() {
        near(false); looking(); near(true); hold(0f, 0f, -9.8f, 1_000)
        near(false); hold(0f, 0f, 9.8f, 1_000)
        assertEquals(listOf(Event.FaceDown, Event.FaceUp), events)
    }

    @Test fun startingFaceDownIsNotAFlip() {
        near(true); hold(0f, 0f, -9.8f, 3_000)
        assertEquals(emptyList<Event>(), events)
    }
}
