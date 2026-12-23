package com.yapdictate.android

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.SystemBarStyle
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.LinearEasing
import androidx.compose.animation.core.MutableTransitionState
import androidx.compose.animation.core.Spring
import androidx.compose.animation.core.spring
import androidx.compose.animation.core.tween
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.slideInVertically
import androidx.compose.animation.slideOutVertically
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.AutoAwesome
import androidx.compose.material.icons.rounded.Check
import androidx.compose.material.icons.rounded.Close
import androidx.compose.material.icons.rounded.ContentCopy
import androidx.compose.material.icons.rounded.Laptop
import androidx.compose.material.icons.rounded.Mic
import androidx.compose.material.icons.rounded.Share
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.core.content.ContextCompat
import com.yapdictate.android.core.YapDictationItem
import com.yapdictate.android.core.YapDictationSource
import com.yapdictate.android.speech.DictationState
import com.yapdictate.android.speech.SpeechPolicy
import com.yapdictate.android.speech.YapSpeechEngine
import com.yapdictate.android.ui.components.OrbMode
import com.yapdictate.android.ui.components.YapOrb
import com.yapdictate.android.ui.components.YapWaveform
import com.yapdictate.android.ui.components.orbMode
import com.yapdictate.android.ui.theme.YapTheme
import com.yapdictate.android.ui.theme.isDark

/**
 * Floating sheet launched from widgets and the Quick Settings tile: starts listening
 * immediately, copies the cleaned-up result, and gets out of the way.
 */
class QuickDictateActivity : ComponentActivity() {

    private lateinit var engine: YapSpeechEngine
    private var resultId by mutableStateOf<String?>(null)

    private val micPermission = registerForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
        if (granted) begin() else finish()
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        enableEdgeToEdge()
        super.onCreate(savedInstanceState)
        engine = YapSpeechEngine(this, policy = { SpeechPolicy.of(yap.repository.settings.value) }, tag = "quick", mac = yap.macCompute)

        setContent {
            val settings by yap.repository.settings.collectAsState()
            val history by yap.repository.history.collectAsState()
            val result = resultId?.let { id -> history.firstOrNull { it.id == id } }
            YapTheme(settings.look) {
                val dark = settings.look.isDark()
                // Status and navigation icons follow Yap's brightness, not just the system's.
                LaunchedEffect(dark) {
                    val style = if (dark) SystemBarStyle.dark(android.graphics.Color.TRANSPARENT)
                    else SystemBarStyle.light(android.graphics.Color.TRANSPARENT, android.graphics.Color.TRANSPARENT)
                    enableEdgeToEdge(style, style)
                }
                QuickSheet(
                    engine = engine,
                    result = result,
                    paired = yap.repository.syncState.collectAsState().value.isPaired,
                    onDismiss = ::finish,
                    onCancel = {
                        engine.cancel()
                        finish()
                    },
                    onAgain = {
                        resultId = null
                        begin()
                    },
                    onShare = { text ->
                        startActivity(
                            Intent.createChooser(
                                Intent(Intent.ACTION_SEND).setType("text/plain").putExtra(Intent.EXTRA_TEXT, text),
                                null
                            )
                        )
                    },
                    onDone = { raw ->
                        resultId = yap.commitDictation(raw, YapDictationSource.WIDGET, copyToClipboard = true)?.id
                    }
                )
            }
        }

        if (ContextCompat.checkSelfPermission(this, Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED) {
            begin()
        } else {
            micPermission.launch(Manifest.permission.RECORD_AUDIO)
        }
    }

    private fun begin() {
        yap.haptics.startListening()
        engine.reset()
        engine.start()
    }

    override fun onStop() {
        super.onStop()
        if (engine.isActive) engine.stop()
    }

    override fun onDestroy() {
        engine.destroy()
        super.onDestroy()
    }
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun QuickSheet(
    engine: YapSpeechEngine,
    result: YapDictationItem?,
    paired: Boolean,
    onDismiss: () -> Unit,
    onCancel: () -> Unit,
    onAgain: () -> Unit,
    onShare: (String) -> Unit,
    onDone: (String) -> Unit,
) {
    val colors = MaterialTheme.colorScheme
    val state by engine.state.collectAsState()
    val level by engine.level.collectAsState()
    val visible = remember { MutableTransitionState(false).apply { targetState = true } }
    var touched by remember { mutableStateOf(false) }
    val dismissProgress = remember { Animatable(1f) }

    LaunchedEffect(state) {
        val s = state
        if (s is DictationState.Done) onDone(s.text)
    }

    // Smooth draining progress bar during auto-dismiss; pauses cleanly if the user interacts.
    LaunchedEffect(result?.id, touched) {
        if (result != null && !touched) {
            dismissProgress.snapTo(1f)
            dismissProgress.animateTo(0f, tween(3_200, easing = LinearEasing))
            onDismiss()
        } else {
            dismissProgress.snapTo(1f)
        }
    }

    Box(
        Modifier
            .fillMaxSize()
            .clickable(remember { MutableInteractionSource() }, indication = null) {
                if (engine.isActive) engine.stop() else onDismiss()
            },
        contentAlignment = Alignment.BottomCenter
    ) {
        AnimatedVisibility(
            visibleState = visible,
            enter = slideInVertically(spring(dampingRatio = 0.72f, stiffness = Spring.StiffnessMediumLow)) { it } + fadeIn(),
            exit = slideOutVertically { it } + fadeOut()
        ) {
            Surface(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(12.dp)
                    .navigationBarsPadding()
                    .clickable(remember { MutableInteractionSource() }, indication = null) { touched = true },
                shape = RoundedCornerShape(36.dp),
                color = colors.surfaceContainerHigh,
                tonalElevation = 6.dp,
            ) {
                Column(
                    Modifier.padding(horizontal = 20.dp, vertical = 14.dp),
                    horizontalAlignment = Alignment.CenterHorizontally
                ) {
                    // Subtle top handle / auto-dismiss progress bar
                    Box(
                        Modifier
                            .width(48.dp)
                            .height(4.dp)
                            .clip(CircleShape)
                            .background(colors.outlineVariant.copy(alpha = 0.5f))
                    ) {
                        if (result != null && !touched) {
                            Box(
                                Modifier
                                    .fillMaxHeight()
                                    .fillMaxWidth(dismissProgress.value)
                                    .clip(CircleShape)
                                    .background(colors.primary)
                            )
                        }
                    }

                    Spacer(Modifier.height(10.dp))

                    YapOrb(
                        mode = if (result != null) OrbMode.Done else state.orbMode(),
                        level = level,
                        size = 118.dp,
                        onClick = {
                            touched = true
                            when {
                                result != null -> onAgain()
                                engine.isActive -> engine.stop()
                                else -> onAgain()
                            }
                        }
                    )
                    YapWaveform(
                        level = level,
                        active = state is DictationState.Listening,
                        color = colors.primary,
                        modifier = Modifier.fillMaxWidth(0.68f).height(24.dp)
                    )
                    Spacer(Modifier.height(10.dp))
                    AnimatedContent(
                        targetState = result?.formattedText ?: liveText(state),
                        transitionSpec = { fadeIn() togetherWith fadeOut() },
                        label = "quickText"
                    ) { text ->
                        Text(
                            text,
                            style = when {
                                result != null -> MaterialTheme.typography.titleLarge
                                (state as? DictationState.Error)?.local != null -> MaterialTheme.typography.bodyLarge
                                else -> MaterialTheme.typography.headlineSmall
                            },
                            color = when {
                                state is DictationState.Error && result == null -> colors.error
                                result != null -> colors.onSurface
                                else -> colors.onSurfaceVariant
                            },
                            textAlign = TextAlign.Center,
                            modifier = Modifier.fillMaxWidth().heightIn(min = 52.dp)
                        )
                    }
                    Spacer(Modifier.height(12.dp))
                    if (result != null) {
                        Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                            if (result.polished) QuickBadge(
                                Icons.Rounded.AutoAwesome, "Polished", colors.tertiaryContainer, colors.onTertiaryContainer
                            )
                            QuickBadge(
                                Icons.Rounded.ContentCopy, "Copied", colors.secondaryContainer, colors.onSecondaryContainer
                            )
                            if (paired) QuickBadge(
                                Icons.Rounded.Laptop, "Sent to Mac", colors.primaryContainer, colors.onPrimaryContainer
                            )
                        }
                        Spacer(Modifier.height(12.dp))
                        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            FilledTonalButton(onClick = { touched = true; onShare(result.formattedText) }, shapes = ButtonDefaults.shapes()) {
                                Icon(Icons.Rounded.Share, null, Modifier.size(18.dp))
                                Spacer(Modifier.width(6.dp))
                                Text("Share")
                            }
                            Button(onClick = { touched = true; onAgain() }, shapes = ButtonDefaults.shapes()) {
                                Icon(Icons.Rounded.Mic, null, Modifier.size(18.dp))
                                Spacer(Modifier.width(6.dp))
                                Text("Yap again")
                            }
                        }
                    } else {
                        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            FilledTonalButton(onClick = onCancel, shapes = ButtonDefaults.shapes()) {
                                Icon(Icons.Rounded.Close, null, Modifier.size(18.dp))
                                Spacer(Modifier.width(6.dp))
                                Text("Cancel")
                            }
                            if (state is DictationState.Listening) {
                                Button(onClick = { engine.stop() }, shapes = ButtonDefaults.shapes()) {
                                    Icon(Icons.Rounded.Check, null, Modifier.size(18.dp))
                                    Spacer(Modifier.width(6.dp))
                                    Text("Done")
                                }
                            }
                        }
                    }
                    Spacer(Modifier.height(4.dp))
                }
            }
        }
    }
}

@Composable
private fun QuickBadge(icon: ImageVector, label: String, bg: Color, fg: Color) {
    Row(
        Modifier
            .clip(RoundedCornerShape(50))
            .background(bg)
            .padding(horizontal = 10.dp, vertical = 5.dp),
        verticalAlignment = Alignment.CenterVertically
    ) {
        Icon(icon, null, Modifier.size(14.dp), tint = fg)
        Spacer(Modifier.width(4.dp))
        Text(label, style = MaterialTheme.typography.labelMedium, color = fg)
    }
}

private fun liveText(state: DictationState): String = when (state) {
    is DictationState.Listening -> state.text.ifBlank { if (state.ready) "Listening…" else "Starting mic…" }
    is DictationState.Finishing -> state.text.ifBlank { "Polishing…" }
    is DictationState.Done -> state.text
    is DictationState.Error -> state.message
    DictationState.Idle -> "Getting the mic…"
}
