package com.yapdictate.android.ui.components

import androidx.compose.foundation.Canvas
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.runtime.withFrameMillis
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.unit.dp
import kotlin.math.PI
import kotlin.math.sin

/**
 * Scrolling voice waveform: each bar is a sample of the mic level, newest on the right,
 * with a gentle idle shimmer so it never looks dead while waiting for speech.
 */
@Composable
fun YapWaveform(
    level: Float,
    active: Boolean,
    color: Color,
    modifier: Modifier = Modifier,
    bars: Int = 36,
) {
    val currentLevel by rememberUpdatedState(level)
    val currentActive by rememberUpdatedState(active)
    val samples = remember(bars) { FloatArray(bars) }
    var tick by remember { mutableIntStateOf(0) }

    LaunchedEffect(bars) {
        var last = 0L
        while (true) {
            withFrameMillis { now ->
                if (now - last >= 45) {
                    last = now
                    System.arraycopy(samples, 1, samples, 0, bars - 1)
                    val shimmer = (sin(now / 180.0) * 0.5 + 0.5).toFloat() * 0.08f
                    samples[bars - 1] = if (currentActive) (currentLevel + shimmer).coerceIn(0.04f, 1f) else 0f
                    tick++
                }
            }
        }
    }

    Canvas(modifier) {
        if (tick < 0) return@Canvas // reading tick subscribes this draw pass to new samples
        val gap = 3.dp.toPx()
        val barW = ((size.width - gap * (bars - 1)) / bars).coerceAtLeast(1f)
        val minH = barW
        for (i in 0 until bars) {
            val fade = 0.35f + 0.65f * (i.toFloat() / bars)
            val envelope = sin(PI * (i + 0.5) / bars).toFloat().coerceAtLeast(0.25f)
            val h = (minH + (size.height - minH) * samples[i] * envelope).coerceAtMost(size.height)
            val x = i * (barW + gap)
            drawRoundRect(
                color = color.copy(alpha = color.alpha * fade),
                topLeft = Offset(x, (size.height - h) / 2f),
                size = Size(barW, h),
                cornerRadius = CornerRadius(barW / 2f, barW / 2f)
            )
        }
    }
}
