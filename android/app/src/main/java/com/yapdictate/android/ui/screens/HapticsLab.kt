package com.yapdictate.android.ui.screens

import androidx.compose.animation.animateColorAsState
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.spring
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.detectDragGestures
import androidx.compose.foundation.gestures.detectHorizontalDragGestures
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.GraphicEq
import androidx.compose.material.icons.rounded.Mic
import androidx.compose.material.icons.rounded.Stop
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Slider
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.yapdictate.android.MainActivity
import com.yapdictate.android.service.YapHaptic
import com.yapdictate.android.speech.DictationState
import com.yapdictate.android.speech.SpeechPolicy
import com.yapdictate.android.speech.YapSpeechEngine
import com.yapdictate.android.ui.components.YapWaveform
import com.yapdictate.android.yap
import kotlin.math.roundToInt

/** Settings → Haptics: every pattern Yap uses, playable, plus pads to feel the textures live. */
@OptIn(ExperimentalMaterial3ExpressiveApi::class, ExperimentalLayoutApi::class)
@Composable
fun HapticsLab(activity: MainActivity) {
    val app = activity.yap
    val repo = app.repository
    val settings by repo.settings.collectAsState()
    val colors = MaterialTheme.colorScheme
    var lastPlayed by remember { mutableStateOf<YapHaptic?>(null) }
    var strength by remember(settings.hapticStrength) { mutableFloatStateOf(settings.hapticStrength) }

    Surface(shape = RoundedCornerShape(32.dp), color = colors.surfaceContainerLow) {
        Column(Modifier.fillMaxWidth().padding(vertical = 8.dp)) {
            Row(Modifier.fillMaxWidth().padding(start = 20.dp, end = 16.dp, top = 12.dp), verticalAlignment = Alignment.CenterVertically) {
                Column(Modifier.weight(1f)) {
                    Text("Haptics", style = MaterialTheme.typography.titleMedium, color = colors.primary)
                    Text("Every moment in Yap has its own feel.", style = MaterialTheme.typography.bodyMedium, color = colors.onSurfaceVariant)
                }
                Switch(settings.hapticFeedbackEnabled, { v -> repo.updateSettings { it.copy(hapticFeedbackEnabled = v) } })
            }

            if (settings.hapticFeedbackEnabled) {
                // Strength
                Row(Modifier.padding(horizontal = 20.dp, vertical = 4.dp), verticalAlignment = Alignment.CenterVertically) {
                    Text("Strength", style = MaterialTheme.typography.labelLarge, modifier = Modifier.size(width = 72.dp, height = 20.dp))
                    Slider(
                        value = strength,
                        onValueChange = { strength = it },
                        onValueChangeFinished = {
                            repo.updateSettings { it.copy(hapticStrength = strength) }
                            app.haptics.play(YapHaptic.LANDED)
                        },
                        valueRange = 0.3f..1f,
                        steps = 6,
                        modifier = Modifier.weight(1f)
                    )
                    Text("${(strength * 100).roundToInt()}%", style = MaterialTheme.typography.labelLarge, modifier = Modifier.padding(start = 8.dp))
                }

                // Pattern buttons
                Text(
                    "Tap to feel",
                    style = MaterialTheme.typography.labelLarge,
                    color = colors.onSurfaceVariant,
                    modifier = Modifier.padding(start = 20.dp, top = 8.dp, bottom = 6.dp)
                )
                FlowRow(
                    Modifier.padding(horizontal = 16.dp),
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                    verticalArrangement = Arrangement.spacedBy(8.dp)
                ) {
                    YapHaptic.showcase.forEach { h ->
                        val selected = lastPlayed == h
                        FilledTonalButton(
                            onClick = {
                                lastPlayed = h
                                app.haptics.play(h)
                            },
                            shapes = ButtonDefaults.shapes(),
                            colors = if (selected) ButtonDefaults.filledTonalButtonColors(
                                containerColor = colors.tertiaryContainer,
                                contentColor = colors.onTertiaryContainer
                            ) else ButtonDefaults.filledTonalButtonColors()
                        ) { Text(h.label) }
                    }
                }
                Text(
                    lastPlayed?.feel ?: "Each one is composed from the Pixel's motor primitives.",
                    style = MaterialTheme.typography.bodyMedium,
                    color = colors.onSurfaceVariant,
                    modifier = Modifier.padding(horizontal = 20.dp, vertical = 8.dp)
                )

                GlidePad(onCross = { app.haptics.play(YapHaptic.GLIDE_KEY) })
                Spacer(Modifier.height(12.dp))
                RatchetStrip(onDetent = { app.haptics.cursorDetent(it) })
                Spacer(Modifier.height(12.dp))
                VoicePad(activity)
            }
        }
    }
}

/** Slide across the letters: one fine tick per key, like glide typing. */
@Composable
private fun GlidePad(onCross: () -> Unit) {
    val colors = MaterialTheme.colorScheme
    val letters = "glidetyper"
    var active by remember { mutableIntStateOf(-1) }
    Column(Modifier.padding(horizontal = 16.dp)) {
        Text("Glide texture — slide across", style = MaterialTheme.typography.labelLarge, color = colors.onSurfaceVariant,
            modifier = Modifier.padding(start = 4.dp, bottom = 6.dp))
        Row(
            Modifier
                .fillMaxWidth()
                .height(56.dp)
                .pointerInput(Unit) {
                    fun indexAt(x: Float) = (x / size.width * letters.length).toInt().coerceIn(0, letters.length - 1)
                    detectDragGestures(
                        onDragStart = { o ->
                            active = indexAt(o.x)
                            onCross()
                        },
                        onDragEnd = { active = -1 },
                        onDragCancel = { active = -1 },
                        onDrag = { change, _ ->
                            val i = indexAt(change.position.x)
                            if (i != active) {
                                active = i
                                onCross()
                            }
                        }
                    )
                },
            horizontalArrangement = Arrangement.spacedBy(4.dp)
        ) {
            letters.forEachIndexed { i, c ->
                val on = i == active
                val scale by animateFloatAsState(if (on) 1.15f else 1f, spring(dampingRatio = 0.5f, stiffness = 2_000f), label = "padKey")
                val bg by animateColorAsState(if (on) colors.primary else colors.surfaceBright, label = "padBg")
                Box(
                    Modifier
                        .weight(1f)
                        .fillMaxHeight()
                        .graphicsLayer { scaleX = scale; scaleY = scale }
                        .clip(RoundedCornerShape(12.dp))
                        .background(bg),
                    contentAlignment = Alignment.Center
                ) {
                    Text(c.toString(), fontSize = 20.sp, fontWeight = FontWeight.Medium, color = if (on) colors.onPrimary else colors.onSurface)
                }
            }
        }
    }
}

/** Drag sideways: a light detent per character, a heavier notch every five. */
@Composable
private fun RatchetStrip(onDetent: (Int) -> Unit) {
    val colors = MaterialTheme.colorScheme
    var position by remember { mutableIntStateOf(0) }
    var dragging by remember { mutableStateOf(false) }
    Column(Modifier.padding(horizontal = 16.dp)) {
        Text("Cursor ratchet — drag sideways", style = MaterialTheme.typography.labelLarge, color = colors.onSurfaceVariant,
            modifier = Modifier.padding(start = 4.dp, bottom = 6.dp))
        Box(
            Modifier
                .fillMaxWidth()
                .height(52.dp)
                .clip(RoundedCornerShape(26.dp))
                .background(if (dragging) colors.primaryContainer else colors.surfaceBright)
                .pointerInput(Unit) {
                    val step = 12.dp.toPx()
                    var acc = 0f
                    detectHorizontalDragGestures(
                        onDragStart = { dragging = true; acc = 0f },
                        onDragEnd = { dragging = false },
                        onDragCancel = { dragging = false },
                        onHorizontalDrag = { change, dx ->
                            acc += dx
                            while (acc >= step) { acc -= step; position++; onDetent(position) }
                            while (acc <= -step) { acc += step; position--; onDetent(position) }
                            change.consume()
                        }
                    )
                },
            contentAlignment = Alignment.Center
        ) {
            Text(
                if (dragging) "\u2190  $position  \u2192" else "\u2190  drag  \u2192",
                style = MaterialTheme.typography.titleMedium,
                color = if (dragging) colors.onPrimaryContainer else colors.onSurfaceVariant
            )
        }
    }
}

/** Talk and feel each syllable tap back. Uses its own mic session; nothing is saved. */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun VoicePad(activity: MainActivity) {
    val app = activity.yap
    val settings by app.repository.settings.collectAsState()
    val colors = MaterialTheme.colorScheme
    val engine = remember {
        YapSpeechEngine(activity, policy = { SpeechPolicy.of(app.repository.settings.value) }, tag = "lab")
    }
    DisposableEffect(engine) { onDispose { engine.destroy() } }
    val state by engine.state.collectAsState()
    val level by engine.level.collectAsState()
    val listening = state is DictationState.Listening || state is DictationState.Finishing

    Column(Modifier.padding(horizontal = 16.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.padding(start = 4.dp, bottom = 6.dp)) {
            Text("Feel your voice", style = MaterialTheme.typography.labelLarge, color = colors.onSurfaceVariant, modifier = Modifier.weight(1f))
            Switch(settings.voiceHaptics, { v -> app.repository.updateSettings { it.copy(voiceHaptics = v) } })
        }
        Surface(shape = RoundedCornerShape(24.dp), color = if (listening) colors.primaryContainer else colors.surfaceBright) {
            Column(Modifier.fillMaxWidth().padding(14.dp)) {
                YapWaveform(
                    level = level,
                    active = state is DictationState.Listening,
                    color = colors.primary,
                    modifier = Modifier.fillMaxWidth().height(36.dp)
                )
                Spacer(Modifier.height(8.dp))
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text(
                        when (val s = state) {
                            is DictationState.Listening -> if (!s.ready) "Starting mic\u2026" else s.text.ifBlank { "Say something \u2014 feel each syllable" }
                            is DictationState.Finishing -> s.text
                            is DictationState.Done -> s.text
                            is DictationState.Error -> s.message
                            DictationState.Idle -> "You'll feel a heartbeat when the mic goes live."
                        },
                        style = MaterialTheme.typography.bodyMedium,
                        color = if (listening) colors.onPrimaryContainer else colors.onSurfaceVariant,
                        maxLines = if (state is DictationState.Error) Int.MAX_VALUE else 2,
                        modifier = Modifier.weight(1f)
                    )
                    Spacer(Modifier.size(8.dp))
                    Button(
                        onClick = {
                            if (!listening) {
                                if (activity.checkSelfPermission(android.Manifest.permission.RECORD_AUDIO) != android.content.pm.PackageManager.PERMISSION_GRANTED) {
                                    activity.requestMic()
                                } else {
                                    app.haptics.startListening()
                                    engine.reset()
                                    engine.start()
                                }
                            } else engine.stop()
                        },
                        shapes = ButtonDefaults.shapes()
                    ) {
                        Icon(if (listening) Icons.Rounded.Stop else if (state is DictationState.Listening) Icons.Rounded.GraphicEq else Icons.Rounded.Mic, null)
                        Spacer(Modifier.size(6.dp))
                        Text(if (listening) "Stop" else "Talk")
                    }
                }
            }
        }
    }
}
