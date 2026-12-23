package com.yapdictate.android.ui.components

import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.animateColorAsState
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.Spring
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.spring
import androidx.compose.animation.core.tween
import androidx.compose.animation.scaleIn
import androidx.compose.animation.scaleOut
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.collectIsPressedAsState
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.size
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.Check
import androidx.compose.material.icons.rounded.ErrorOutline
import androidx.compose.material.icons.rounded.GraphicEq
import androidx.compose.material.icons.rounded.Mic
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.Icon
import androidx.compose.material3.LoadingIndicator
import androidx.compose.material3.MaterialShapes
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.toPath
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Matrix
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.drawscope.DrawScope
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.graphics.shapes.Morph
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import com.yapdictate.android.speech.DictationState

enum class OrbMode { Idle, Listening, Thinking, Done, Error }

fun DictationState.orbMode(): OrbMode = when (this) {
    DictationState.Idle -> OrbMode.Idle
    is DictationState.Listening -> OrbMode.Listening
    is DictationState.Finishing -> OrbMode.Thinking
    is DictationState.Done -> OrbMode.Done
    is DictationState.Error -> OrbMode.Error
}

/** Accumulating rotation whose speed can change smoothly without jumps. */
@Composable
fun rememberSpin(degreesPerSecond: Float): Float {
    val speed by animateFloatAsState(degreesPerSecond, spring(stiffness = Spring.StiffnessVeryLow), label = "spin")
    val currentSpeed by rememberUpdatedState(speed)
    var angle by remember { mutableFloatStateOf(0f) }
    LaunchedEffect(Unit) {
        var last = 0L
        while (true) {
            withFrameNanos { now ->
                if (last != 0L) angle = (angle + currentSpeed * (now - last) / 1_000_000_000f) % 360f
                last = now
            }
        }
    }
    return angle
}

private fun Path.placeUnitPath(center: Offset, size: Float, rotation: Float): Path {
    val m = Matrix()
    m.translate(center.x, center.y)
    m.rotateZ(rotation)
    m.scale(size, size)
    m.translate(-0.5f, -0.5f)
    transform(m)
    return this
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
private fun DrawScope.drawMorph(
    morph: Morph,
    progress: Float,
    scale: Float,
    rotation: Float,
    color: Color,
    stroke: Float? = null
) {
    val path = morph.toPath(progress.coerceIn(0f, 1f), Path())
        .placeUnitPath(center, size.minDimension * scale, rotation)
    if (stroke != null) drawPath(path, color, style = Stroke(width = stroke)) else drawPath(path, color)
}

/**
 * Yap's hero control: a Material 3 Expressive shape that morphs from a calm cookie into a
 * sunburst as you talk, spins up with your voice, and throws off echo rings.
 */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
fun YapOrb(
    mode: OrbMode,
    level: Float,
    modifier: Modifier = Modifier,
    size: Dp = 196.dp,
    onClick: () -> Unit,
) {
    val colors = MaterialTheme.colorScheme
    val interaction = remember { MutableInteractionSource() }
    val pressed by interaction.collectIsPressedAsState()

    val bodyMorph = remember { Morph(MaterialShapes.Cookie9Sided, MaterialShapes.SoftBurst) }
    val haloMorph = remember { Morph(MaterialShapes.Cookie12Sided, MaterialShapes.Sunny) }
    val doneMorph = remember { Morph(MaterialShapes.Cookie9Sided, MaterialShapes.Circle) }

    val listening = mode == OrbMode.Listening
    val morphTarget = when (mode) {
        OrbMode.Listening -> 0.45f + level * 0.55f
        OrbMode.Thinking -> 0.3f
        else -> 0f
    }
    val morphProgress by animateFloatAsState(
        morphTarget,
        spring(dampingRatio = 0.45f, stiffness = Spring.StiffnessMediumLow),
        label = "morph"
    )
    val doneProgress by animateFloatAsState(
        if (mode == OrbMode.Done) 1f else 0f,
        spring(dampingRatio = 0.5f, stiffness = Spring.StiffnessLow),
        label = "done"
    )
    val pressScale by animateFloatAsState(
        if (pressed) 0.88f else 1f,
        spring(dampingRatio = 0.4f, stiffness = Spring.StiffnessMedium),
        label = "press"
    )
    val voiceScale by animateFloatAsState(
        if (listening) 1f + level * 0.12f else 1f,
        spring(dampingRatio = 0.5f, stiffness = Spring.StiffnessMedium),
        label = "voice"
    )
    val haloScale by animateFloatAsState(
        if (listening) 1.18f + level * 0.4f else 1.06f,
        spring(dampingRatio = 0.55f, stiffness = Spring.StiffnessLow),
        label = "halo"
    )
    val spin = rememberSpin(
        when (mode) {
            OrbMode.Listening -> 40f + level * 160f
            OrbMode.Thinking -> 220f
            else -> 9f
        }
    )

    val body by animateColorAsState(
        when (mode) {
            OrbMode.Listening, OrbMode.Thinking -> colors.primary
            OrbMode.Done -> colors.tertiary
            OrbMode.Error -> colors.error
            OrbMode.Idle -> colors.primaryContainer
        },
        label = "body"
    )
    val onBody by animateColorAsState(
        when (mode) {
            OrbMode.Listening, OrbMode.Thinking -> colors.onPrimary
            OrbMode.Done -> colors.onTertiary
            OrbMode.Error -> colors.onError
            OrbMode.Idle -> colors.onPrimaryContainer
        },
        label = "onBody"
    )
    val halo by animateColorAsState(
        if (mode == OrbMode.Error) colors.errorContainer else colors.primaryContainer,
        label = "halo"
    )

    // Echo rings that ripple out while listening.
    val rings = remember { List(3) { Animatable(0f) } }
    LaunchedEffect(listening) {
        if (!listening) {
            rings.forEach { it.snapTo(0f) }
            return@LaunchedEffect
        }
        var i = 0
        while (true) {
            val ring = rings[i % rings.size]
            ring.snapTo(0f)
            launch { ring.animateTo(1f, tween(1_800)) }
            i++
            delay(600)
        }
    }

    Box(
        modifier = modifier
            .size(size * 1.5f)
            .graphicsLayer {
                scaleX = pressScale
                scaleY = pressScale
            }
            .clickable(
                interactionSource = interaction,
                indication = null,
                role = Role.Button,
                onClick = onClick
            ),
        contentAlignment = Alignment.Center
    ) {
        Canvas(Modifier.fillMaxSize()) {
            val base = size.toPx() / this.size.minDimension
            rings.forEach { ring ->
                val p = ring.value
                if (p > 0f && p < 1f) {
                    drawMorph(
                        haloMorph, 0.6f, base * (1f + p * 0.55f), -spin * 0.5f,
                        colors.primary.copy(alpha = (1f - p) * 0.35f), stroke = 3.dp.toPx()
                    )
                }
            }
            drawMorph(haloMorph, morphProgress, base * haloScale, -spin * 0.6f, halo.copy(alpha = 0.55f))
            if (doneProgress > 0.01f) {
                drawMorph(doneMorph, doneProgress, base * voiceScale, spin, body)
            } else {
                drawMorph(bodyMorph, morphProgress, base * voiceScale, spin, body)
            }
        }
        AnimatedContent(
            targetState = mode,
            transitionSpec = {
                (scaleIn(spring(dampingRatio = 0.45f, stiffness = Spring.StiffnessMediumLow), initialScale = 0.4f) + fadeIn())
                    .togetherWith(scaleOut(targetScale = 0.4f) + fadeOut())
            },
            label = "orbIcon"
        ) { m ->
            val iconSize = size * 0.3f
            when (m) {
                OrbMode.Idle -> Icon(Icons.Rounded.Mic, "Start dictation", Modifier.size(iconSize), tint = onBody)
                OrbMode.Listening -> Icon(Icons.Rounded.GraphicEq, "Stop dictation", Modifier.size(iconSize), tint = onBody)
                OrbMode.Thinking -> LoadingIndicator(Modifier.size(iconSize * 1.3f), color = onBody)
                OrbMode.Done -> Icon(Icons.Rounded.Check, "Done", Modifier.size(iconSize), tint = onBody)
                OrbMode.Error -> Icon(Icons.Rounded.ErrorOutline, "Error", Modifier.size(iconSize), tint = onBody)
            }
        }
    }
}
