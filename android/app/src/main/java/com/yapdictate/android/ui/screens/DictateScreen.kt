package com.yapdictate.android.ui.screens

import android.content.Intent
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.RepeatMode
import androidx.compose.animation.core.Spring
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.spring
import androidx.compose.animation.core.tween
import androidx.compose.animation.expandVertically
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.shrinkVertically
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.background
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.VolumeUp
import androidx.compose.material.icons.rounded.AutoAwesome
import androidx.compose.material.icons.rounded.Check
import androidx.compose.material.icons.rounded.Close
import androidx.compose.material.icons.rounded.ContentCopy
import androidx.compose.material.icons.rounded.GraphicEq
import androidx.compose.material.icons.rounded.History
import androidx.compose.material.icons.rounded.Keyboard
import androidx.compose.material.icons.rounded.Laptop
import androidx.compose.material.icons.rounded.Memory
import androidx.compose.material.icons.rounded.Mic
import androidx.compose.material.icons.rounded.Share
import androidx.compose.material.icons.rounded.Stop
import androidx.compose.material3.AssistChip
import androidx.compose.material3.AssistChipDefaults
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.FilledTonalIconButton
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.LoadingIndicator
import androidx.compose.material3.MaterialShapes
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.toShape
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Shape
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.dp
import com.yapdictate.android.MainActivity
import com.yapdictate.android.SetupStatus
import com.yapdictate.android.ai.NanoStatus
import com.yapdictate.android.ai.RewriteStyle
import com.yapdictate.android.ai.YapNano
import com.yapdictate.android.core.YapDictationItem
import com.yapdictate.android.core.YapDictationSource
import com.yapdictate.android.speech.DictationState
import com.yapdictate.android.ui.components.OrbMode
import com.yapdictate.android.ui.components.YapOrb
import com.yapdictate.android.ui.components.YapWaveform
import com.yapdictate.android.ui.components.orbMode
import com.yapdictate.android.ui.components.scrollingPage
import com.yapdictate.android.widget.YapWidgets
import com.yapdictate.android.yap
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
fun DictateScreen(
    activity: MainActivity,
    setup: SetupStatus,
    onOpenHistory: () -> Unit = {},
) {
    val app = activity.yap
    val colors = MaterialTheme.colorScheme
    val engine = activity.engine
    val state by engine.state.collectAsState()
    val level by engine.level.collectAsState()
    val onDevice by engine.onDevice.collectAsState()
    val onMac by engine.onMac.collectAsState()
    val history by app.repository.history.collectAsState()
    val sync by app.repository.syncState.collectAsState()
    val speaking by app.tts.isSpeaking.collectAsState()
    var latestId by remember { mutableStateOf<String?>(null) }
    var rewriting by remember { mutableStateOf<RewriteStyle?>(null) }
    val nano by YapNano.status.collectAsState()

    LaunchedEffect(state) {
        when (val s = state) {
            is DictationState.Done -> {
                latestId = app.commitDictation(s.text, YapDictationSource.APP)?.id
                delay(900)
                engine.reset()
            }
            is DictationState.Error -> {
                app.haptics.errorPulse()
                delay(if (s.local != null) LOCAL_ONLY_SHOWN_MS else 1_800)
                engine.reset()
            }
            else -> Unit
        }
    }

    val shown = history.firstOrNull { it.id == latestId } ?: history.firstOrNull()
    val streamingWords = when (val s = state) {
        is DictationState.Listening -> s.text
        is DictationState.Finishing -> s.text
        else -> ""
    }

    Column(
        Modifier
            .fillMaxSize()
            .scrollingPage()
            .padding(horizontal = 20.dp),
        horizontalAlignment = Alignment.CenterHorizontally
    ) {
        Spacer(Modifier.height(12.dp))
        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
            Text("yap", style = MaterialTheme.typography.displayMedium, color = colors.primary)
            Spacer(Modifier.weight(1f))
            if (sync.isPaired) {
                StatusPill(Icons.Rounded.Laptop, sync.macName ?: "Mac", colors.tertiaryContainer, colors.onTertiaryContainer)
                Spacer(Modifier.size(6.dp))
            }
            StatusPill(
                if (onMac) Icons.Rounded.Laptop else Icons.Rounded.Memory,
                if (onMac) "On your Mac" else if (onDevice || state == DictationState.Idle) "On-device" else "Cloud",
                colors.secondaryContainer, colors.onSecondaryContainer
            )
        }

        AnimatedVisibility(
            visible = !setup.complete,
            enter = expandVertically() + fadeIn(),
            exit = shrinkVertically() + fadeOut()
        ) {
            SetupCard(activity, setup, Modifier.padding(top = 16.dp))
        }

        Spacer(Modifier.height(18.dp))
        YapOrb(
            mode = state.orbMode(),
            level = level,
            size = 186.dp,
            onClick = {
                if (!setup.micGranted) {
                    activity.requestMic()
                    return@YapOrb
                }
                when (state.orbMode()) {
                    OrbMode.Listening -> engine.stop()
                    OrbMode.Thinking -> Unit
                    else -> {
                        app.haptics.startListening()
                        engine.reset()
                        engine.start()
                    }
                }
            }
        )
        YapWaveform(
            level = level,
            active = state is DictationState.Listening,
            color = colors.primary,
            modifier = Modifier.fillMaxWidth(0.58f).height(28.dp)
        )
        Spacer(Modifier.height(10.dp))

        // Smooth switch between centered prompt and left-aligned live transcript card with blinking caret.
        AnimatedContent(
            targetState = streamingWords.isNotBlank(),
            transitionSpec = { fadeIn(tween(180)) togetherWith fadeOut(tween(120)) },
            label = "liveTranscript"
        ) { hasLiveWords ->
            if (hasLiveWords) {
                LiveTranscriptBox(
                    text = streamingWords,
                    listening = state is DictationState.Listening
                )
            } else {
                Text(
                    headline(state),
                    style = if ((state as? DictationState.Error)?.local != null) MaterialTheme.typography.bodyLarge else MaterialTheme.typography.headlineSmall,
                    color = if (state is DictationState.Error) colors.error else colors.onSurface,
                    textAlign = TextAlign.Center,
                    modifier = Modifier.fillMaxWidth().heightIn(min = 64.dp)
                )
            }
        }

        // Fixed-height action slot so starting/stopping never causes a jarring layout jump.
        Box(
            Modifier.fillMaxWidth().height(54.dp),
            contentAlignment = Alignment.Center
        ) {
            androidx.compose.animation.AnimatedVisibility(
                visible = engine.isActive,
                enter = fadeIn(spring(stiffness = Spring.StiffnessMediumLow)),
                exit = fadeOut(tween(140))
            ) {
                Row(horizontalArrangement = Arrangement.spacedBy(10.dp), verticalAlignment = Alignment.CenterVertically) {
                    FilledTonalButton(
                        onClick = { engine.cancel(); app.haptics.lightClick() },
                        shapes = ButtonDefaults.shapes()
                    ) {
                        Icon(Icons.Rounded.Close, null, Modifier.size(18.dp))
                        Spacer(Modifier.width(6.dp))
                        Text("Cancel")
                    }
                    Button(
                        onClick = { engine.stop() },
                        shapes = ButtonDefaults.shapes()
                    ) {
                        Icon(Icons.Rounded.Check, null, Modifier.size(18.dp))
                        Spacer(Modifier.width(6.dp))
                        Text("Done")
                    }
                }
            }
        }

        Spacer(Modifier.height(6.dp))
        StatsRow(
            wordsToday = YapWidgets.wordsToday(history),
            saved = history.size,
            onOpenHistory = onOpenHistory,
        )

        if (shown != null) {
            Spacer(Modifier.height(14.dp))
            LatestCard(
                item = shown,
                speaking = speaking,
                paired = sync.isPaired,
                onCopy = {
                    app.copyToClipboard(shown.formattedText)
                    app.haptics.lightClick()
                    app.emit("Copied")
                },
                onShare = {
                    activity.startActivity(
                        Intent.createChooser(
                            Intent(Intent.ACTION_SEND).setType("text/plain").putExtra(Intent.EXTRA_TEXT, shown.formattedText),
                            null
                        )
                    )
                },
                onSpeak = { app.tts.toggleSpeak(shown.formattedText) },
                onMac = {
                    app.scope.launch {
                        app.syncClient.pasteToMac(shown)
                            .onSuccess { app.emit(if (it.pasted) "Pasted on your Mac" else "Copied on your Mac") }
                            .onFailure { app.emit(it.message ?: "Couldn't reach your Mac") }
                    }
                },
                nanoReady = nano == NanoStatus.Ready,
                rewriting = rewriting,
                onRewrite = { style ->
                    if (rewriting == null) {
                        rewriting = style
                        app.scope.launch {
                            val done = app.rewriteDictation(shown.id, style)
                            rewriting = null
                            app.emit(if (done != null) "${style.label} version copied" else "Gemini Nano couldn't rewrite that")
                        }
                    }
                }
            )
        }
        Spacer(Modifier.height(28.dp))
    }
}

/** Time to read why Yap wouldn't use the cloud, and what to do about it. */
private const val LOCAL_ONLY_SHOWN_MS = 12_000L

@Composable
private fun LiveTranscriptBox(text: String, listening: Boolean) {
    val colors = MaterialTheme.colorScheme
    val blink = rememberInfiniteTransition(label = "caret")
    val caretAlpha by blink.animateFloat(
        initialValue = 1f,
        targetValue = 0.12f,
        animationSpec = infiniteRepeatable(tween(520), RepeatMode.Reverse),
        label = "caretAlpha"
    )
    Surface(
        modifier = Modifier.fillMaxWidth().heightIn(min = 64.dp),
        shape = RoundedCornerShape(24.dp),
        color = colors.surfaceContainerHigh
    ) {
        Text(
            text = buildAnnotatedString {
                append(text)
                if (listening) {
                    withStyle(SpanStyle(color = colors.primary.copy(alpha = caretAlpha), fontWeight = FontWeight.Bold)) {
                        append(" ▎")
                    }
                }
            },
            style = MaterialTheme.typography.titleMedium,
            color = colors.onSurface,
            modifier = Modifier.padding(horizontal = 18.dp, vertical = 14.dp)
        )
    }
}

private fun headline(state: DictationState): String = when (state) {
    DictationState.Idle -> "Tap and talk.\nYap cleans it up."
    is DictationState.Listening -> if (state.ready) "Listening…" else "Starting mic…"
    is DictationState.Finishing -> "Polishing…"
    is DictationState.Done -> "Copied ✓"
    is DictationState.Error -> state.message
}

@Composable
private fun StatusPill(icon: ImageVector, label: String, bg: Color, fg: Color) {
    Row(
        Modifier
            .clip(RoundedCornerShape(50))
            .background(bg)
            .padding(horizontal = 10.dp, vertical = 6.dp),
        verticalAlignment = Alignment.CenterVertically
    ) {
        Icon(icon, null, Modifier.size(14.dp), tint = fg)
        Spacer(Modifier.size(4.dp))
        Text(label, style = MaterialTheme.typography.labelMedium, color = fg)
    }
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun SetupCard(activity: MainActivity, setup: SetupStatus, modifier: Modifier = Modifier) {
    val colors = MaterialTheme.colorScheme
    Surface(
        modifier = modifier.fillMaxWidth(),
        shape = RoundedCornerShape(32.dp),
        color = colors.primaryContainer,
    ) {
        Column(Modifier.padding(20.dp)) {
            Text("Let's get you yapping", style = MaterialTheme.typography.titleLarge, color = colors.onPrimaryContainer)
            Spacer(Modifier.height(4.dp))
            Text(
                "Two quick steps and Yap works everywhere you type.",
                style = MaterialTheme.typography.bodyMedium,
                color = colors.onPrimaryContainer.copy(alpha = 0.8f)
            )
            Spacer(Modifier.height(16.dp))
            SetupStep(
                number = 1,
                shape = MaterialShapes.Cookie4Sided.toShape(),
                title = "Allow the microphone",
                done = setup.micGranted,
                action = "Allow",
                onAction = activity::requestMic
            )
            Spacer(Modifier.height(10.dp))
            SetupStep(
                number = 2,
                shape = MaterialShapes.Clover4Leaf.toShape(),
                title = "Turn on Yap Keyboard",
                done = setup.keyboardEnabled,
                action = "Open",
                onAction = activity::openKeyboardSettings
            )
        }
    }
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun SetupStep(number: Int, shape: Shape, title: String, done: Boolean, action: String, onAction: () -> Unit) {
    val colors = MaterialTheme.colorScheme
    Row(verticalAlignment = Alignment.CenterVertically) {
        Box(
            Modifier.size(40.dp).clip(shape).background(if (done) colors.primary else colors.surface),
            contentAlignment = Alignment.Center
        ) {
            Text(
                if (done) "✓" else "$number",
                style = MaterialTheme.typography.titleMedium,
                color = if (done) colors.onPrimary else colors.onSurface
            )
        }
        Spacer(Modifier.size(12.dp))
        Text(title, style = MaterialTheme.typography.titleMedium, color = colors.onPrimaryContainer, modifier = Modifier.weight(1f))
        if (!done) {
            Button(onClick = onAction, shapes = ButtonDefaults.shapes()) { Text(action) }
        }
    }
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun StatsRow(wordsToday: Int, saved: Int, onOpenHistory: () -> Unit) {
    val colors = MaterialTheme.colorScheme
    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(12.dp)) {
        StatTile(
            value = "$wordsToday",
            label = "words today",
            icon = Icons.Rounded.GraphicEq,
            shape = MaterialShapes.Sunny.toShape(),
            bg = colors.secondaryContainer,
            fg = colors.onSecondaryContainer,
            onClick = onOpenHistory,
            modifier = Modifier.weight(1f)
        )
        StatTile(
            value = "$saved",
            label = "saved",
            icon = Icons.Rounded.History,
            shape = MaterialShapes.Cookie9Sided.toShape(),
            bg = colors.tertiaryContainer,
            fg = colors.onTertiaryContainer,
            onClick = onOpenHistory,
            modifier = Modifier.weight(1f)
        )
    }
}

@Composable
private fun StatTile(
    value: String,
    label: String,
    icon: ImageVector,
    shape: Shape,
    bg: Color,
    fg: Color,
    onClick: () -> Unit,
    modifier: Modifier,
) {
    Surface(onClick = onClick, modifier = modifier, shape = RoundedCornerShape(28.dp), color = bg) {
        Row(Modifier.padding(16.dp), verticalAlignment = Alignment.CenterVertically) {
            Box(
                Modifier.size(40.dp).clip(shape).background(fg.copy(alpha = 0.14f)),
                contentAlignment = Alignment.Center
            ) {
                Icon(icon, null, Modifier.size(19.dp), tint = fg)
            }
            Spacer(Modifier.size(12.dp))
            Column {
                Text(value, style = MaterialTheme.typography.headlineMedium, color = fg)
                Text(label, style = MaterialTheme.typography.labelMedium, color = fg.copy(alpha = 0.8f))
            }
        }
    }
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun LatestCard(
    item: YapDictationItem,
    speaking: Boolean,
    paired: Boolean,
    onCopy: () -> Unit,
    onShare: () -> Unit,
    onSpeak: () -> Unit,
    onMac: () -> Unit,
    nanoReady: Boolean,
    rewriting: RewriteStyle?,
    onRewrite: (RewriteStyle) -> Unit,
) {
    val colors = MaterialTheme.colorScheme
    Surface(
        modifier = Modifier.fillMaxWidth(),
        shape = RoundedCornerShape(32.dp),
        color = colors.surfaceContainerHigh,
    ) {
        Column(Modifier.padding(20.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                StatusPill(
                    icon = if (item.source == YapDictationSource.KEYBOARD) Icons.Rounded.Keyboard else Icons.Rounded.Mic,
                    label = item.source.displayLabel,
                    bg = colors.surfaceContainerHighest,
                    fg = colors.onSurfaceVariant
                )
                if (item.polished) {
                    Spacer(Modifier.size(6.dp))
                    StatusPill(
                        icon = Icons.Rounded.AutoAwesome,
                        label = "Gemini Nano",
                        bg = colors.tertiaryContainer,
                        fg = colors.onTertiaryContainer
                    )
                }
                Spacer(Modifier.weight(1f))
                Text(relativeTime(item.createdAtMillis), style = MaterialTheme.typography.labelMedium, color = colors.onSurfaceVariant)
            }
            Spacer(Modifier.height(12.dp))
            AnimatedContent(
                targetState = item.formattedText,
                transitionSpec = { fadeIn() togetherWith fadeOut() },
                label = "latestText"
            ) { text ->
                Text(text, style = MaterialTheme.typography.bodyLarge, color = colors.onSurface)
            }
            Spacer(Modifier.height(16.dp))
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
                FilledTonalButton(onClick = onCopy, shapes = ButtonDefaults.shapes()) {
                    Icon(Icons.Rounded.ContentCopy, null, Modifier.size(18.dp))
                    Spacer(Modifier.size(6.dp))
                    Text("Copy")
                }
                FilledTonalIconButton(onClick = onShare, shapes = IconButtonDefaults.shapes()) {
                    Icon(Icons.Rounded.Share, "Share")
                }
                FilledTonalIconButton(onClick = onSpeak, shapes = IconButtonDefaults.shapes()) {
                    Icon(if (speaking) Icons.Rounded.Stop else Icons.AutoMirrored.Rounded.VolumeUp, "Read aloud")
                }
                if (paired) {
                    FilledTonalIconButton(onClick = onMac, shapes = IconButtonDefaults.shapes()) {
                        Icon(Icons.Rounded.Laptop, "Paste on Mac")
                    }
                }
            }
            if (nanoReady) {
                Spacer(Modifier.height(10.dp))
                Row(
                    Modifier.horizontalScroll(rememberScrollState()),
                    horizontalArrangement = Arrangement.spacedBy(8.dp)
                ) {
                    RewriteStyle.entries.forEach { style ->
                        AssistChip(
                            onClick = { onRewrite(style) },
                            enabled = rewriting == null || rewriting == style,
                            label = { Text(style.label) },
                            leadingIcon = {
                                if (rewriting == style) {
                                    LoadingIndicator(Modifier.size(AssistChipDefaults.IconSize))
                                } else {
                                    Icon(Icons.Rounded.AutoAwesome, null, Modifier.size(AssistChipDefaults.IconSize))
                                }
                            }
                        )
                    }
                }
            }
        }
    }
}

fun relativeTime(millis: Long): String {
    val diff = (System.currentTimeMillis() - millis).coerceAtLeast(0)
    return when {
        diff < 60_000 -> "just now"
        diff < 3_600_000 -> "${diff / 60_000}m ago"
        diff < 86_400_000 -> "${diff / 3_600_000}h ago"
        else -> "${diff / 86_400_000}d ago"
    }
}
