package com.yapdictate.android.ime

import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class YapKeyReachabilityTest {

    @Test
    fun `row weights stay normalized and missed keys grow while thieves shrink`() {
        val stats = mapOf(
            't' to KeyReachStats(hits = 20, misses = 12, stolen = 0, biasX = -0.22f),
            'r' to KeyReachStats(hits = 40, misses = 0, stolen = 10, biasX = 0.0f),
            'b' to KeyReachStats(hits = 15, misses = 10, stolen = 0, biasX = 0.25f),
            'n' to KeyReachStats(hits = 35, misses = 0, stolen = 8, biasX = 0.0f),
        )
        val weights = YapKeyReachability.computeTargetWeights(stats)

        // Each row's weights sum back to the exact number of keys in that row.
        for (row in YapKeyReachability.rows) {
            val sum = row.sumOf { (weights[it] ?: 0f).toDouble() }
            assertEquals("Row $row should sum to ${row.length}", row.length.toDouble(), sum, 0.02)
        }

        assertTrue("Missed key 't' should grow above 1.0", (weights['t'] ?: 0f) > 1.08f)
        assertTrue("Thief key 'r' should shrink below 't'", (weights['r'] ?: 0f) < (weights['t'] ?: 0f))
        assertTrue("Missed key 'b' should grow above 1.0", (weights['b'] ?: 0f) > 1.08f)
        assertTrue("Thief key 'n' should shrink below 'b'", (weights['n'] ?: 0f) < (weights['b'] ?: 0f))
    }

    @Test
    fun `neighbor detection matches qwerty geometry`() {
        assertTrue(YapKeyReachability.isNeighbor('r', 't'))
        assertTrue(YapKeyReachability.isNeighbor('v', 'b'))
        assertTrue(YapKeyReachability.isNeighbor('g', 't'))
        assertFalse(YapKeyReachability.isNeighbor('q', 'p'))
        assertFalse(YapKeyReachability.isNeighbor('a', 'm'))
    }

    @Test
    fun `adaptive hitbox bends toward learned thumb drift`() {
        YapKeyReachability.reset()
        val rect = Rect(100f, 100f, 200f, 200f)
        // Simulate 12 taps consistently landing toward the right side of 't'.
        repeat(12) {
            YapKeyReachability.recordTap('t', Offset(185f, 150f), rect)
        }
        // A touch just outside the right edge should now be closer to 't' than an unlearned touch on the left.
        val rightEdgeTouch = Offset(208f, 150f)
        val leftEdgeTouch = Offset(92f, 150f)
        val dRight = YapKeyReachability.effectiveDistanceSq('t', rightEdgeTouch, rect)
        val dLeft = YapKeyReachability.effectiveDistanceSq('t', leftEdgeTouch, rect)
        assertTrue("Right edge should pull stronger after right-shifted taps ($dRight < $dLeft)", dRight < dLeft)
        YapKeyReachability.reset()
    }
}
