package com.yapdictate.android.speech

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import kotlin.math.PI
import kotlin.math.sin
import kotlin.random.Random

class MicDirectionTest {
    private val rate = 16_000

    /** Speech-like sound (harmonics + breath noise, in bursts), sampled [delay] samples later. */
    private fun voice(seconds: Double, delay: Double, noise: Double, seed: Int): ShortArray {
        val rnd = Random(seed)
        val phases = DoubleArray(40) { Random(it).nextDouble() * 2 * PI }
        return ShortArray((seconds * rate).toInt()) { i ->
            val t = (i - delay) / rate
            val burst = if (sin(2 * PI * 3 * t) > -0.3) 1.0 else 0.02
            var s = 0.0
            for (h in 1..25) s += sin(2 * PI * (137.0 * h + 40 * sin(2 * PI * 2.1 * t)) * t + phases[h]) / h.toDouble().coerceAtMost(6.0)
            (s * 1_500 * burst + (rnd.nextDouble() - 0.5) * noise).toInt().toShort()
        }
    }

    @Test fun findsTheDelayToAFractionOfASample() {
        for (d in listOf(-6.0, -2.5, 0.75, 3.0, 5.5)) {
            val b = MicDirection.estimate(voice(1.0, 0.0, 200.0, 1), voice(1.0, d, 200.0, 2))!!
            assertEquals("delay $d", d.toFloat(), b.lag, 0.3f)
            assertTrue("confidence ${b.confidence}", b.confidence > MicDirection.MIN_CONFIDENCE)
        }
    }

    @Test fun shortYeahIsEnough() {
        val b = MicDirection.estimate(voice(0.35, 0.0, 300.0, 3), voice(0.35, 4.0, 300.0, 4))!!
        assertEquals(4f, b.lag, 0.5f)
    }

    @Test fun unrelatedNoiseIsNotConfident() {
        val a = ShortArray(rate) { Random(it).nextInt(-3000, 3000).toShort() }
        val c = ShortArray(rate) { Random(it + 999_983).nextInt(-3000, 3000).toShort() }
        assertTrue(MicDirection.estimate(a, c)!!.confidence < MicDirection.MIN_CONFIDENCE)
    }

    @Test fun oneMicCopiedToBothChannelsGivesNothing() {
        val a = voice(1.0, 0.0, 200.0, 1)
        assertNull(MicDirection.estimate(a, a.copyOf()))
    }

    @Test fun directionNudgesButNeverDecidesAlone() {
        assertEquals(0f, YapSpeakers.directionBonus(null, 2f), 0f)
        assertTrue(YapSpeakers.directionBonus(2f, 2.5f) > 0f)
        assertTrue(YapSpeakers.directionBonus(-3f, 3f) < 0f)
        assertTrue(YapSpeakers.directionBonus(-3f, 3f) > -0.1f)
    }

    @Test fun aShortReplyGoesToTheOnePersonSittingThere() {
        assertEquals(1, YapSpeakers.nearestDirection(listOf(-3f, 2f, null), 1.8f))
        assertNull("two people in line", YapSpeakers.nearestDirection(listOf(1.5f, 2f), 1.8f))
        assertNull("nobody there", YapSpeakers.nearestDirection(listOf(-3f, 4f), 0.5f))
        assertNull(YapSpeakers.nearestDirection(listOf(null, null), 0.5f))
    }
}
