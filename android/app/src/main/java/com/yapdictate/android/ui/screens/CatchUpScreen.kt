package com.yapdictate.android.ui.screens

import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.expandVertically
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.shrinkVertically
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.VolumeUp
import androidx.compose.material.icons.rounded.Bookmark
import androidx.compose.material.icons.rounded.BookmarkAdd
import androidx.compose.material.icons.rounded.ContentCopy
import androidx.compose.material.icons.rounded.Edit
import androidx.compose.material.icons.rounded.Groups
import androidx.compose.material.icons.rounded.Hearing
import androidx.compose.material.icons.rounded.Lock
import androidx.compose.material.icons.rounded.Stop
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.ButtonGroupDefaults
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.FilledTonalIconButton
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.ListItem
import androidx.compose.material3.ListItemDefaults
import androidx.compose.material3.LoadingIndicator
import androidx.compose.material3.MaterialShapes
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.ToggleButton
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.material3.toShape
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.yapdictate.android.MainActivity
import com.yapdictate.android.ai.NanoStatus
import com.yapdictate.android.ai.YapNano
import com.yapdictate.android.core.YapCatchUpSummary
import com.yapdictate.android.core.YapCatchUpWindow
import com.yapdictate.android.core.YapMomentBookmark
import com.yapdictate.android.core.YapQuickRecapEngine
import com.yapdictate.android.core.YapSoundTag
import com.yapdictate.android.core.YapTranscriptTurn
import com.yapdictate.android.core.YapTurnSource
import com.yapdictate.android.service.YapAmbientService
import com.yapdictate.android.service.YapHaptic
import com.yapdictate.android.speech.YapSpeakers
import com.yapdictate.android.ui.components.YapWaveform
import com.yapdictate.android.ui.components.scrollingPage
import com.yapdictate.android.yap
import kotlinx.coroutines.delay
import java.text.DateFormat
import java.util.Date

private enum class CatchUpMode { Summary, Transcript }

private sealed interface TimelineItem {
    val timeMillis: Long
    data class Turn(val turn: YapTranscriptTurn) : TimelineItem {
        override val timeMillis: Long get() = turn.timestampMillis
    }
    data class Bookmark(val bookmark: YapMomentBookmark) : TimelineItem {
        override val timeMillis: Long get() = bookmark.timestampMillis
    }
}

private data class SpeakerStat(
    val name: String,
    val turnCount: Int,
    val key: String?,
)

private data class ParsedBullet(
    val tag: String?,
    val speaker: String?,
    val body: String,
)

private val taggedBulletRegex = Regex("""^(Decision|Action|Open Q)\s*\(([^)]+)\):\s*(.+)$""")
private val speakerBulletRegex = Regex("""^([^:]{1,28}):\s+(.+)$""")

private fun parseBullet(raw: String): ParsedBullet {
    taggedBulletRegex.matchEntire(raw)?.let { m ->
        return ParsedBullet(tag = m.groupValues[1], speaker = m.groupValues[2].trim(), body = m.groupValues[3].trim())
    }
    speakerBulletRegex.matchEntire(raw)?.let { m ->
        return ParsedBullet(tag = null, speaker = m.groupValues[1].trim(), body = m.groupValues[2].trim())
    }
    return ParsedBullet(tag = null, speaker = null, body = raw.trim())
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class, ExperimentalMaterial3Api::class)
@Composable
fun CatchUpScreen(activity: MainActivity) {
    val app = activity.yap
    val repo = app.repository
    val colors = MaterialTheme.colorScheme
    val settings by repo.settings.collectAsState()
    val turns by repo.turns.collectAsState()
    val bookmarks by repo.bookmarks.collectAsState()
    val listening by repo.isAmbientListening.collectAsState()
    val meetingStart by repo.activeMeetingStartedAt.collectAsState()
    val capturePaused by repo.isAmbientPaused.collectAsState()
    val liveText by repo.ambientLiveText.collectAsState()
    val liveLevel by repo.ambientAudioLevel.collectAsState()
    val speaking by app.tts.isSpeaking.collectAsState()
    val window = settings.defaultCatchUpWindow

    var viewMode by rememberSaveable { mutableStateOf(CatchUpMode.Summary) }
    var showAllSpeakers by remember { mutableStateOf(false) }

    val extractive = remember(turns, window, settings.privacyLockEnabled) {
        YapQuickRecapEngine.summarize(turns, window, privacyLockEnabled = settings.privacyLockEnabled)
    }
    val nano by YapNano.status.collectAsState()
    var aiSummary by remember { mutableStateOf<YapCatchUpSummary?>(null) }
    var aiBusy by remember { mutableStateOf(false) }
    val aiKey = "${window.name}-${turns.size}-${turns.lastOrNull()?.id}-${settings.aiCatchUp}-${settings.privacyLockEnabled}-$nano"
    LaunchedEffect(aiKey) {
        aiSummary = null
        if (nano != NanoStatus.Ready || !settings.aiCatchUp || settings.privacyLockEnabled || extractive.isEmpty) return@LaunchedEffect
        delay(400)
        aiBusy = true
        try {
            aiSummary = YapNano.catchUp(turns, window)
            if (aiSummary != null) app.haptics.play(YapHaptic.REVEAL)
        } finally {
            aiBusy = false
        }
    }
    val summary = aiSummary ?: extractive

    // Rank speakers in this window: named people first, then most active speakers.
    val speakerStats = remember(turns, window, summary.speakers) {
        val cutoff = System.currentTimeMillis() - window.millis
        val windowTurns = turns.filter { it.timestampMillis >= cutoff }
        val byName = windowTurns.groupBy { it.speaker }
        summary.speakers.map { name ->
            val group = byName[name].orEmpty()
            SpeakerStat(
                name = name,
                turnCount = group.size,
                key = group.lastOrNull { it.speakerKey != null }?.speakerKey
            )
        }.sortedWith(
            compareBy<SpeakerStat> { it.name.startsWith("Speaker ") }
                .thenByDescending { it.turnCount }
        )
    }

    var renaming by remember { mutableStateOf<Pair<String?, String>?>(null) }
    renaming?.let { (explicitKey, oldLabel) ->
        RenameSpeakerDialog(
            current = oldLabel,
            onDismiss = { renaming = null },
            onSave = { name ->
                val key = explicitKey ?: YapSpeakers.session.value.firstOrNull { it.label == oldLabel }?.key
                if (key != null) YapSpeakers.rename(key, name)
                repo.renameSpeaker(key, oldLabel, name)
                app.haptics.play(YapHaptic.LANDED)
                app.emit(if (key != null) "Got it — Yap will recognise $name's voice" else "Renamed to $name")
                renaming = null
            }
        )
    }

    if (showAllSpeakers) {
        val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
        ModalBottomSheet(
            onDismissRequest = { showAllSpeakers = false },
            sheetState = sheetState,
            containerColor = colors.surfaceContainerHigh,
        ) {
            Column(Modifier.fillMaxWidth().padding(bottom = 24.dp)) {
                Text(
                    "Voices in this window (${speakerStats.size})",
                    style = MaterialTheme.typography.titleLarge,
                    color = colors.onSurface,
                    modifier = Modifier.padding(horizontal = 24.dp, vertical = 4.dp)
                )
                Text(
                    "Tap any voice to name it — Yap remembers named voices locally.",
                    style = MaterialTheme.typography.bodyMedium,
                    color = colors.onSurfaceVariant,
                    modifier = Modifier.padding(horizontal = 24.dp, vertical = 4.dp)
                )
                Spacer(Modifier.height(8.dp))
                LazyColumn(Modifier.fillMaxWidth().height(340.dp)) {
                    items(speakerStats, key = { it.name }) { stat ->
                        val (chipBg, chipFg) = speakerChipColors(stat.name)
                        ListItem(
                            leadingContent = {
                                Box(
                                    Modifier.size(36.dp).clip(CircleShape).background(chipBg),
                                    contentAlignment = Alignment.Center
                                ) {
                                    Text(
                                        stat.name.firstOrNull()?.uppercaseChar()?.toString() ?: "?",
                                        style = MaterialTheme.typography.titleSmall,
                                        color = chipFg
                                    )
                                }
                            },
                            headlineContent = { Text(stat.name) },
                            supportingContent = { Text("${stat.turnCount} turn${if (stat.turnCount == 1) "" else "s"}") },
                            trailingContent = {
                                Icon(Icons.Rounded.Edit, "Rename", Modifier.size(18.dp), tint = colors.onSurfaceVariant)
                            },
                            colors = ListItemDefaults.colors(containerColor = Color.Transparent),
                            modifier = Modifier.clickable {
                                showAllSpeakers = false
                                renaming = stat.key to stat.name
                            }
                        )
                    }
                }
            }
        }
    }

    val timeline = remember(turns, bookmarks) {
        (turns.map { TimelineItem.Turn(it) } + bookmarks.map { TimelineItem.Bookmark(it) })
            .sortedByDescending { it.timeMillis }
    }

    Column(
        Modifier
            .fillMaxSize()
            .scrollingPage()
            .padding(horizontal = 18.dp, vertical = 12.dp)
    ) {
        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.Bottom) {
            Column(Modifier.weight(1f)) {
                Text("Catch-Up", style = MaterialTheme.typography.displaySmall, color = colors.onSurface)
                Text(
                    "Ambient & meeting notes, on-device.",
                    style = MaterialTheme.typography.bodyMedium,
                    color = colors.onSurfaceVariant
                )
            }
            if (listening) {
                Row(
                    Modifier
                        .clip(RoundedCornerShape(50))
                        .background(colors.primaryContainer)
                        .padding(horizontal = 10.dp, vertical = 5.dp),
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Box(Modifier.size(7.dp).clip(CircleShape).background(colors.primary))
                    Spacer(Modifier.width(6.dp))
                    Text(
                        if (capturePaused) "Paused · face down" else if (meetingStart != null) "Meeting live" else "Listening",
                        style = MaterialTheme.typography.labelMedium,
                        color = colors.onPrimaryContainer
                    )
                }
            }
        }

        Spacer(Modifier.height(14.dp))

        // Capture controls right at the top.
        Surface(
            shape = RoundedCornerShape(28.dp),
            color = if (listening) colors.primaryContainer else colors.surfaceContainerHigh,
            modifier = Modifier.fillMaxWidth()
        ) {
            Column(Modifier.padding(16.dp)) {
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
                    if (listening) {
                        Button(
                            onClick = { YapAmbientService.stop(activity) },
                            shapes = ButtonDefaults.shapes(),
                            modifier = Modifier.weight(1f)
                        ) {
                            Icon(Icons.Rounded.Stop, null, Modifier.size(18.dp))
                            Spacer(Modifier.width(6.dp))
                            Text("Stop capture")
                        }
                        FilledTonalButton(
                            onClick = {
                                repo.addBookmark()
                                app.haptics.lightClick()
                                app.emit("Moment bookmarked")
                            },
                            shapes = ButtonDefaults.shapes()
                        ) {
                            Icon(Icons.Rounded.BookmarkAdd, null, Modifier.size(18.dp))
                            Spacer(Modifier.width(6.dp))
                            Text("Mark")
                        }
                    } else {
                        Button(
                            onClick = {
                                if (settings.privacyLockEnabled) {
                                    app.emit("Turn off Privacy Lock in Settings first")
                                } else {
                                    activity.requestNotifications()
                                    YapAmbientService.start(activity, meeting = false)
                                }
                            },
                            shapes = ButtonDefaults.shapes(),
                            modifier = Modifier.weight(1f)
                        ) {
                            Icon(Icons.Rounded.Hearing, null, Modifier.size(18.dp))
                            Spacer(Modifier.width(6.dp))
                            Text("Start listening")
                        }
                        FilledTonalButton(
                            onClick = {
                                if (settings.privacyLockEnabled) {
                                    app.emit("Turn off Privacy Lock in Settings first")
                                } else {
                                    activity.requestNotifications()
                                    YapAmbientService.start(activity, meeting = true)
                                }
                            },
                            shapes = ButtonDefaults.shapes()
                        ) {
                            Icon(Icons.Rounded.Groups, null, Modifier.size(18.dp))
                            Spacer(Modifier.width(6.dp))
                            Text("Meeting")
                        }
                    }
                }
                SharedMeetingRow(activity)
                AnimatedVisibility(listening && !capturePaused, enter = expandVertically() + fadeIn(), exit = shrinkVertically() + fadeOut()) {
                    Column {
                        Spacer(Modifier.height(10.dp))
                        YapWaveform(
                            level = liveLevel,
                            active = true,
                            color = colors.primary,
                            modifier = Modifier.fillMaxWidth().height(30.dp)
                        )
                        if (liveText.isNotBlank()) {
                            Spacer(Modifier.height(6.dp))
                            Text(
                                "…$liveText",
                                style = MaterialTheme.typography.bodyMedium,
                                color = colors.onPrimaryContainer,
                                maxLines = 2
                            )
                        }
                    }
                }
            }
        }

        Spacer(Modifier.height(14.dp))

        // Summary | Transcript switch
        Row(
            Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.spacedBy(ButtonGroupDefaults.ConnectedSpaceBetween)
        ) {
            ToggleButton(
                checked = viewMode == CatchUpMode.Summary,
                onCheckedChange = {
                    app.haptics.keyTick()
                    viewMode = CatchUpMode.Summary
                },
                shapes = ButtonGroupDefaults.connectedLeadingButtonShapes(),
                modifier = Modifier.weight(1f).height(46.dp)
            ) {
                Text("Summary", style = MaterialTheme.typography.titleSmall)
            }
            ToggleButton(
                checked = viewMode == CatchUpMode.Transcript,
                onCheckedChange = {
                    app.haptics.keyTick()
                    viewMode = CatchUpMode.Transcript
                },
                shapes = ButtonGroupDefaults.connectedTrailingButtonShapes(),
                modifier = Modifier.weight(1f).height(46.dp)
            ) {
                Text(
                    if (turns.isEmpty()) "Transcript" else "Transcript (${turns.size})",
                    style = MaterialTheme.typography.titleSmall
                )
            }
        }

        Spacer(Modifier.height(14.dp))

        AnimatedContent(
            targetState = viewMode,
            transitionSpec = { fadeIn() togetherWith fadeOut() },
            label = "catchUpMode"
        ) { mode ->
            if (mode == CatchUpMode.Summary) {
                Column {
                    // 5 / 10 / 15 minute window selector
                    Row(
                        Modifier.fillMaxWidth(),
                        horizontalArrangement = Arrangement.spacedBy(ButtonGroupDefaults.ConnectedSpaceBetween)
                    ) {
                        YapCatchUpWindow.entries.forEachIndexed { i, w ->
                            ToggleButton(
                                checked = w == window,
                                onCheckedChange = {
                                    app.haptics.lightClick()
                                    repo.updateSettings { it.copy(defaultCatchUpWindow = w) }
                                },
                                shapes = when (i) {
                                    0 -> ButtonGroupDefaults.connectedLeadingButtonShapes()
                                    YapCatchUpWindow.entries.lastIndex -> ButtonGroupDefaults.connectedTrailingButtonShapes()
                                    else -> ButtonGroupDefaults.connectedMiddleButtonShapes()
                                },
                                modifier = Modifier.weight(1f).height(44.dp)
                            ) {
                                Text(w.displayTitle, style = MaterialTheme.typography.labelLarge)
                            }
                        }
                    }

                    Spacer(Modifier.height(14.dp))

                    Surface(shape = RoundedCornerShape(30.dp), color = colors.surfaceContainerHigh, modifier = Modifier.fillMaxWidth()) {
                        Column(Modifier.padding(20.dp)) {
                            // Calm, structured header
                            Row(verticalAlignment = Alignment.CenterVertically) {
                                Box(
                                    Modifier.size(42.dp).clip(MaterialShapes.SoftBurst.toShape()).background(colors.primaryContainer),
                                    contentAlignment = Alignment.Center
                                ) {
                                    Icon(
                                        if (summary.isPrivacyLocked) Icons.Rounded.Lock else Icons.Rounded.Groups,
                                        null,
                                        Modifier.size(20.dp),
                                        tint = colors.onPrimaryContainer
                                    )
                                }
                                Spacer(Modifier.width(12.dp))
                                Column(Modifier.weight(1f)) {
                                    Text(
                                        text = when {
                                            summary.isPrivacyLocked -> "Privacy Lock active"
                                            summary.isEmpty -> "Quiet last ${window.displayTitle}"
                                            else -> "${summary.turnCount} turns · ${summary.speakerCount} voice${if (summary.speakerCount == 1) "" else "s"}"
                                        },
                                        style = MaterialTheme.typography.titleMedium,
                                        color = colors.onSurface,
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis
                                    )
                                    Row(verticalAlignment = Alignment.CenterVertically) {
                                        Text(
                                            summary.timeSpanDescription,
                                            style = MaterialTheme.typography.labelMedium,
                                            color = colors.onSurfaceVariant
                                        )
                                        if (!summary.isPrivacyLocked && !summary.isEmpty) {
                                            Text(" · ", style = MaterialTheme.typography.labelMedium, color = colors.onSurfaceVariant)
                                            if (aiBusy) {
                                                LoadingIndicator(Modifier.size(13.dp), color = colors.primary)
                                                Spacer(Modifier.width(4.dp))
                                                Text("Summarizing…", style = MaterialTheme.typography.labelMedium, color = colors.primary)
                                            } else {
                                                Text(
                                                    if (aiSummary != null) "\u2728 Gemini Nano" else "On-device",
                                                    style = MaterialTheme.typography.labelMedium,
                                                    color = if (aiSummary != null) colors.primary else colors.onSurfaceVariant
                                                )
                                            }
                                        }
                                    }
                                }
                            }

                            // Single-line sleek speaker strip (max 3 chips + "+N" sheet trigger, never a crowded wall!)
                            if (speakerStats.isNotEmpty()) {
                                Spacer(Modifier.height(14.dp))
                                val shownSpeakers = speakerStats.take(3)
                                val hiddenCount = (speakerStats.size - shownSpeakers.size).coerceAtLeast(0)
                                Row(
                                    Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()),
                                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                                    verticalAlignment = Alignment.CenterVertically
                                ) {
                                    shownSpeakers.forEach { stat ->
                                        CompactSpeakerPill(
                                            name = stat.name,
                                            onClick = { renaming = stat.key to stat.name }
                                        )
                                    }
                                    if (hiddenCount > 0) {
                                        Box(
                                            Modifier
                                                .clip(RoundedCornerShape(50))
                                                .background(colors.secondaryContainer)
                                                .clickable { showAllSpeakers = true }
                                                .padding(horizontal = 11.dp, vertical = 6.dp)
                                        ) {
                                            Text(
                                                "+$hiddenCount more",
                                                style = MaterialTheme.typography.labelMedium,
                                                fontWeight = FontWeight.SemiBold,
                                                color = colors.onSecondaryContainer
                                            )
                                        }
                                    }
                                }
                            }

                            Spacer(Modifier.height(16.dp))

                            if (summary.bullets.isEmpty()) {
                                Text(
                                    if (summary.isPrivacyLocked) "Turn off Privacy Lock in Settings to see summaries."
                                    else "Nothing captured in the last ${window.displayTitle}. Tap Start listening above, or sync from your Mac.",
                                    style = MaterialTheme.typography.bodyLarge,
                                    color = colors.onSurfaceVariant
                                )
                            } else {
                                Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
                                    summary.bullets.forEachIndexed { idx, raw ->
                                        if (idx > 0) {
                                            HorizontalDivider(color = colors.outlineVariant.copy(alpha = 0.35f))
                                        }
                                        EditorialBullet(raw)
                                    }
                                }
                            }

                            Spacer(Modifier.height(18.dp))
                            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                FilledTonalButton(
                                    onClick = { app.tts.toggleSpeak(summary.shareableText) },
                                    enabled = !summary.isEmpty,
                                    shapes = ButtonDefaults.shapes()
                                ) {
                                    Icon(if (speaking) Icons.Rounded.Stop else Icons.AutoMirrored.Rounded.VolumeUp, null, Modifier.size(18.dp))
                                    Spacer(Modifier.width(6.dp))
                                    Text(if (speaking) "Stop" else "Read aloud")
                                }
                                FilledTonalIconButton(
                                    onClick = {
                                        app.copyToClipboard(summary.shareableText)
                                        app.emit("Catch-Up copied")
                                    },
                                    enabled = !summary.isEmpty,
                                    shapes = IconButtonDefaults.shapes()
                                ) { Icon(Icons.Rounded.ContentCopy, "Copy") }
                            }
                        }
                    }
                }
            } else {
                if (timeline.isEmpty()) {
                    Surface(shape = RoundedCornerShape(30.dp), color = colors.surfaceContainerLow, modifier = Modifier.fillMaxWidth()) {
                        Column(
                            Modifier.fillMaxWidth().padding(28.dp),
                            horizontalAlignment = Alignment.CenterHorizontally
                        ) {
                            Text("No transcript yet", style = MaterialTheme.typography.titleMedium, color = colors.onSurface)
                            Spacer(Modifier.height(4.dp))
                            Text(
                                "Start listening above to see speaker-labeled turns arrive live.",
                                style = MaterialTheme.typography.bodyMedium,
                                color = colors.onSurfaceVariant
                            )
                        }
                    }
                } else {
                    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                        timeline.take(80).forEach { entry ->
                            when (entry) {
                                is TimelineItem.Bookmark -> BookmarkRow(entry.bookmark)
                                is TimelineItem.Turn -> TranscriptTurnRow(
                                    turn = entry.turn,
                                    onRenameSpeaker = { renaming = entry.turn.speakerKey to entry.turn.speaker }
                                )
                            }
                        }
                    }
                }
            }
        }

        Spacer(Modifier.height(8.dp))
        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.Center) {
            if (turns.isEmpty()) {
                TextButton(onClick = { repo.seedSampleConversation() }) { Text("Load a sample conversation") }
            } else {
                TextButton(onClick = { repo.clearTimeline() }) { Text("Clear timeline (${turns.size} turns)") }
            }
        }
        Spacer(Modifier.height(24.dp))
    }
}

@Composable
private fun CompactSpeakerPill(name: String, onClick: () -> Unit) {
    val colors = MaterialTheme.colorScheme
    val unnamed = name.startsWith("Speaker ")
    Row(
        Modifier
            .clip(RoundedCornerShape(50))
            .background(colors.surfaceContainerHighest)
            .clickable(onClick = onClick)
            .padding(start = 6.dp, end = 10.dp, top = 5.dp, bottom = 5.dp),
        verticalAlignment = Alignment.CenterVertically
    ) {
        val (dotBg, dotFg) = speakerChipColors(name)
        Box(
            Modifier.size(20.dp).clip(CircleShape).background(dotBg),
            contentAlignment = Alignment.Center
        ) {
            Text(
                name.firstOrNull()?.uppercaseChar()?.toString() ?: "?",
                style = MaterialTheme.typography.labelSmall,
                color = dotFg
            )
        }
        Spacer(Modifier.width(6.dp))
        Text(
            name,
            style = MaterialTheme.typography.labelMedium,
            color = colors.onSurface,
            maxLines = 1
        )
        if (unnamed) {
            Spacer(Modifier.width(4.dp))
            Icon(Icons.Rounded.Edit, "Rename", Modifier.size(12.dp), tint = colors.onSurfaceVariant)
        }
    }
}

@Composable
private fun EditorialBullet(raw: String) {
    val colors = MaterialTheme.colorScheme
    val parsed = remember(raw) { parseBullet(raw) }
    val tagColors: Pair<Color, Color>? = when (parsed.tag) {
        "Decision" -> colors.primaryContainer to colors.onPrimaryContainer
        "Action" -> colors.secondaryContainer to colors.onSecondaryContainer
        "Open Q" -> colors.tertiaryContainer to colors.onTertiaryContainer
        else -> null
    }

    Column(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(5.dp)) {
        if (parsed.tag != null || parsed.speaker != null) {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp)
            ) {
                if (parsed.tag != null && tagColors != null) {
                    Text(
                        if (parsed.tag == "Open Q") "Question" else parsed.tag,
                        style = MaterialTheme.typography.labelSmall,
                        fontWeight = FontWeight.SemiBold,
                        color = tagColors.second,
                        modifier = Modifier
                            .clip(RoundedCornerShape(6.dp))
                            .background(tagColors.first)
                            .padding(horizontal = 7.dp, vertical = 2.dp)
                    )
                }
                if (parsed.speaker != null) {
                    Text(
                        parsed.speaker,
                        style = MaterialTheme.typography.labelMedium,
                        color = colors.onSurfaceVariant
                    )
                }
            }
        }
        Text(
            parsed.body,
            style = MaterialTheme.typography.bodyLarge,
            color = colors.onSurface
        )
    }
}

@Composable
private fun TranscriptTurnRow(turn: YapTranscriptTurn, onRenameSpeaker: () -> Unit) {
    val colors = MaterialTheme.colorScheme
    val time = remember(turn.timestampMillis) {
        DateFormat.getTimeInstance(DateFormat.SHORT).format(Date(turn.timestampMillis))
    }
    Surface(
        shape = RoundedCornerShape(24.dp),
        color = colors.surfaceContainerLow,
        modifier = Modifier.fillMaxWidth()
    ) {
        Column(Modifier.padding(horizontal = 16.dp, vertical = 12.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                CompactSpeakerPill(name = turn.speaker, onClick = onRenameSpeaker)
                Spacer(Modifier.weight(1f))
                Text(
                    "${if (turn.source == YapTurnSource.MEETING) "Meeting" else "Ambient"} · $time",
                    style = MaterialTheme.typography.labelSmall,
                    color = colors.onSurfaceVariant
                )
            }
            Spacer(Modifier.height(8.dp))
            Text(turn.text, style = MaterialTheme.typography.bodyLarge, color = colors.onSurface)
            if (turn.soundTags.isNotEmpty()) {
                Spacer(Modifier.height(6.dp))
                Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    turn.soundTags.forEach { tag ->
                        val (bg, fg) = when (tag) {
                            YapSoundTag.DECISION -> colors.primaryContainer to colors.onPrimaryContainer
                            YapSoundTag.ACTION_ITEM -> colors.secondaryContainer to colors.onSecondaryContainer
                            YapSoundTag.QUESTION -> colors.tertiaryContainer to colors.onTertiaryContainer
                            YapSoundTag.FOCUS -> colors.surfaceContainerHighest to colors.onSurfaceVariant
                        }
                        Text(
                            tag.label,
                            style = MaterialTheme.typography.labelSmall,
                            color = fg,
                            modifier = Modifier
                                .clip(RoundedCornerShape(6.dp))
                                .background(bg)
                                .padding(horizontal = 7.dp, vertical = 2.dp)
                        )
                    }
                }
            }
        }
    }
}

@Composable
private fun BookmarkRow(bookmark: YapMomentBookmark) {
    val colors = MaterialTheme.colorScheme
    val time = remember(bookmark.timestampMillis) {
        DateFormat.getTimeInstance(DateFormat.SHORT).format(Date(bookmark.timestampMillis))
    }
    Row(
        Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(18.dp))
            .background(colors.secondaryContainer.copy(alpha = 0.6f))
            .padding(horizontal = 14.dp, vertical = 10.dp),
        verticalAlignment = Alignment.CenterVertically
    ) {
        Icon(Icons.Rounded.Bookmark, null, Modifier.size(16.dp), tint = colors.onSecondaryContainer)
        Spacer(Modifier.width(8.dp))
        Text(
            "Moment marked · ${bookmark.offsetLabel}",
            style = MaterialTheme.typography.labelLarge,
            color = colors.onSecondaryContainer,
            modifier = Modifier.weight(1f)
        )
        Text(time, style = MaterialTheme.typography.labelSmall, color = colors.onSecondaryContainer.copy(alpha = 0.8f))
    }
}

@Composable
private fun speakerChipColors(speaker: String): Pair<Color, Color> {
    val c = MaterialTheme.colorScheme
    return when (Math.abs(speaker.lowercase().hashCode()) % 3) {
        0 -> c.primaryContainer to c.onPrimaryContainer
        1 -> c.secondaryContainer to c.onSecondaryContainer
        else -> c.tertiaryContainer to c.onTertiaryContainer
    }
}

@Composable
private fun RenameSpeakerDialog(current: String, onDismiss: () -> Unit, onSave: (String) -> Unit) {
    var name by remember { mutableStateOf(if (current.startsWith("Speaker ")) "" else current) }
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("Who is $current?") },
        text = {
            Column {
                Text(
                    "Yap learns this voice and labels it automatically from now on.",
                    style = MaterialTheme.typography.bodyMedium
                )
                Spacer(Modifier.height(12.dp))
                OutlinedTextField(name, { name = it }, label = { Text("Name") }, singleLine = true)
            }
        },
        confirmButton = {
            TextButton(onClick = { onSave(name.trim()) }, enabled = name.isNotBlank()) { Text("Save") }
        },
        dismissButton = {
            TextButton(onClick = { onSave("You") }) { Text("That's me") }
        }
    )
}
