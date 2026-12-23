package com.yapdictate.android.ui.screens

import android.content.Intent
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.animateColorAsState
import androidx.compose.animation.expandVertically
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.shrinkVertically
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
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.VolumeUp
import androidx.compose.material.icons.rounded.AutoAwesome
import androidx.compose.material.icons.rounded.Close
import androidx.compose.material.icons.rounded.ContentCopy
import androidx.compose.material.icons.rounded.Delete
import androidx.compose.material.icons.rounded.Laptop
import androidx.compose.material.icons.rounded.Mic
import androidx.compose.material.icons.rounded.Search
import androidx.compose.material.icons.rounded.Share
import androidx.compose.material.icons.rounded.Stop
import androidx.compose.material3.AssistChip
import androidx.compose.material3.AssistChipDefaults
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.FilledTonalIconButton
import androidx.compose.material3.FilterChip
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.LoadingIndicator
import androidx.compose.material3.MaterialShapes
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.OutlinedTextFieldDefaults
import androidx.compose.material3.SnackbarDuration
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.SnackbarResult
import androidx.compose.material3.Surface
import androidx.compose.material3.SwipeToDismissBox
import androidx.compose.material3.SwipeToDismissBoxValue
import androidx.compose.material3.Text
import androidx.compose.material3.rememberSwipeToDismissBoxState
import androidx.compose.material3.toShape
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import com.yapdictate.android.MainActivity
import com.yapdictate.android.ai.NanoStatus
import com.yapdictate.android.ai.RewriteStyle
import com.yapdictate.android.ai.YapNano
import com.yapdictate.android.core.YapDictationItem
import com.yapdictate.android.core.YapDictationSource
import com.yapdictate.android.ui.components.pageRoom
import com.yapdictate.android.yap
import kotlinx.coroutines.launch
import java.text.DateFormat
import java.util.Calendar
import java.util.Date

private enum class HistoryFilter(val label: String) {
    ALL("All"),
    KEYBOARD("Keyboard"),
    APP("Yap"),
    MAC("Mac"),
    POLISHED("Polished"),
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
fun HistoryScreen(activity: MainActivity, snackbar: SnackbarHostState? = null) {
    val app = activity.yap
    val colors = MaterialTheme.colorScheme
    val history by app.repository.history.collectAsState()
    val sync by app.repository.syncState.collectAsState()
    val speaking by app.tts.isSpeaking.collectAsState()
    val nano by YapNano.status.collectAsState()
    val scope = rememberCoroutineScope()

    var query by rememberSaveable { mutableStateOf("") }
    var filter by rememberSaveable { mutableStateOf(HistoryFilter.ALL) }
    var expandedId by remember { mutableStateOf<String?>(null) }
    var rewritingKey by remember { mutableStateOf<String?>(null) }

    val filtered = remember(history, query, filter) {
        history.filter { item ->
            val matchesQuery = query.isBlank() || item.formattedText.contains(query, ignoreCase = true)
            val matchesFilter = when (filter) {
                HistoryFilter.ALL -> true
                HistoryFilter.KEYBOARD -> item.source == YapDictationSource.KEYBOARD
                HistoryFilter.APP -> item.source == YapDictationSource.APP || item.source == YapDictationSource.WIDGET || item.source == YapDictationSource.TILE
                HistoryFilter.MAC -> item.source == YapDictationSource.MAC
                HistoryFilter.POLISHED -> item.polished
            }
            matchesQuery && matchesFilter
        }
    }
    val grouped = remember(filtered) { filtered.groupBy { dayLabel(it.createdAtMillis) } }

    LazyColumn(
        Modifier.fillMaxSize().imePadding(),
        contentPadding = pageRoom(horizontal = 16.dp, vertical = 12.dp),
        verticalArrangement = Arrangement.spacedBy(8.dp)
    ) {
        item {
            Text("History", style = MaterialTheme.typography.displaySmall, color = colors.onSurface)
            Spacer(Modifier.height(12.dp))
            OutlinedTextField(
                value = query,
                onValueChange = { query = it },
                leadingIcon = { Icon(Icons.Rounded.Search, null) },
                trailingIcon = {
                    if (query.isNotEmpty()) {
                        IconButton(onClick = { query = "" }) {
                            Icon(Icons.Rounded.Close, "Clear search")
                        }
                    }
                },
                placeholder = { Text("Search what you said") },
                singleLine = true,
                shape = RoundedCornerShape(28.dp),
                colors = OutlinedTextFieldDefaults.colors(
                    unfocusedContainerColor = colors.surfaceContainerHigh,
                    focusedContainerColor = colors.surfaceContainerHigh,
                    unfocusedBorderColor = colors.surfaceContainerHigh,
                ),
                modifier = Modifier.fillMaxWidth()
            )
            Spacer(Modifier.height(8.dp))
            Row(
                Modifier.horizontalScroll(rememberScrollState()),
                horizontalArrangement = Arrangement.spacedBy(8.dp)
            ) {
                HistoryFilter.entries.forEach { f ->
                    FilterChip(
                        selected = filter == f,
                        onClick = {
                            app.haptics.keyTick()
                            filter = f
                        },
                        label = { Text(f.label) }
                    )
                }
            }
            Spacer(Modifier.height(4.dp))
        }

        if (filtered.isEmpty()) {
            item {
                Column(
                    Modifier.fillMaxWidth().padding(top = 56.dp, start = 24.dp, end = 24.dp),
                    horizontalAlignment = Alignment.CenterHorizontally
                ) {
                    Box(
                        Modifier.size(124.dp).clip(MaterialShapes.Ghostish.toShape()).background(colors.secondaryContainer),
                        contentAlignment = Alignment.Center
                    ) {
                        Icon(Icons.Rounded.Mic, null, Modifier.size(44.dp), tint = colors.onSecondaryContainer)
                    }
                    Spacer(Modifier.height(20.dp))
                    Text(
                        if (query.isBlank() && filter == HistoryFilter.ALL) "Nothing here yet" else "No matches",
                        style = MaterialTheme.typography.headlineSmall,
                        color = colors.onSurface
                    )
                    Spacer(Modifier.height(4.dp))
                    Text(
                        "Every dictation from the app, keyboard and widgets lands here.",
                        style = MaterialTheme.typography.bodyMedium,
                        color = colors.onSurfaceVariant,
                        textAlign = TextAlign.Center
                    )
                }
            }
        }

        grouped.forEach { (day, items) ->
            item(key = "h-$day") {
                Text(
                    day,
                    style = MaterialTheme.typography.labelLarge,
                    color = colors.primary,
                    modifier = Modifier.padding(start = 8.dp, top = 12.dp, bottom = 4.dp)
                )
            }
            items(items, key = { it.id }) { item ->
                HistoryRow(
                    item = item,
                    expanded = expandedId == item.id,
                    paired = sync.isPaired,
                    speaking = speaking,
                    nanoReady = nano == NanoStatus.Ready,
                    rewritingStyle = if (rewritingKey?.startsWith(item.id) == true) {
                        RewriteStyle.entries.firstOrNull { rewritingKey == "${item.id}-${it.name}" }
                    } else null,
                    modifier = Modifier.animateItem(),
                    onToggleExpand = {
                        app.haptics.keyTick()
                        expandedId = if (expandedId == item.id) null else item.id
                    },
                    onCopy = {
                        app.copyToClipboard(item.formattedText)
                        app.haptics.lightClick()
                        app.emit("Copied")
                    },
                    onShare = {
                        activity.startActivity(
                            Intent.createChooser(
                                Intent(Intent.ACTION_SEND).setType("text/plain").putExtra(Intent.EXTRA_TEXT, item.formattedText),
                                null
                            )
                        )
                    },
                    onSpeak = { app.tts.toggleSpeak(item.formattedText) },
                    onMac = {
                        app.scope.launch {
                            app.syncClient.pasteToMac(item)
                                .onSuccess { app.emit(if (it.pasted) "Pasted on your Mac" else "Copied on your Mac") }
                                .onFailure { app.emit(it.message ?: "Couldn't reach your Mac") }
                        }
                    },
                    onRewrite = { style ->
                        if (rewritingKey == null) {
                            rewritingKey = "${item.id}-${style.name}"
                            app.scope.launch {
                                val done = app.rewriteDictation(item.id, style)
                                rewritingKey = null
                                app.emit(if (done != null) "${style.label} version copied" else "Gemini Nano couldn't rewrite that")
                            }
                        }
                    },
                    onDelete = {
                        app.repository.deleteDictation(item.id)
                        app.haptics.lightClick()
                        if (snackbar != null) {
                            scope.launch {
                                val res = snackbar.showSnackbar(
                                    message = "Dictation deleted",
                                    actionLabel = "Undo",
                                    duration = SnackbarDuration.Short
                                )
                                if (res == SnackbarResult.ActionPerformed) {
                                    app.repository.restoreDictation(item)
                                }
                            }
                        }
                    }
                )
            }
        }
        item { Spacer(Modifier.height(20.dp)) }
    }
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun HistoryRow(
    item: YapDictationItem,
    expanded: Boolean,
    paired: Boolean,
    speaking: Boolean,
    nanoReady: Boolean,
    rewritingStyle: RewriteStyle?,
    modifier: Modifier,
    onToggleExpand: () -> Unit,
    onCopy: () -> Unit,
    onShare: () -> Unit,
    onSpeak: () -> Unit,
    onMac: () -> Unit,
    onRewrite: (RewriteStyle) -> Unit,
    onDelete: () -> Unit,
) {
    val colors = MaterialTheme.colorScheme
    val dismiss = rememberSwipeToDismissBoxState()
    SwipeToDismissBox(
        state = dismiss,
        modifier = modifier,
        enableDismissFromStartToEnd = false,
        onDismiss = { if (it == SwipeToDismissBoxValue.EndToStart) onDelete() },
        backgroundContent = {
            val bg by animateColorAsState(
                if (dismiss.targetValue == SwipeToDismissBoxValue.EndToStart) colors.errorContainer else colors.surfaceContainer,
                label = "swipeBg"
            )
            Box(
                Modifier.fillMaxSize().clip(RoundedCornerShape(28.dp)).background(bg).padding(horizontal = 24.dp),
                contentAlignment = Alignment.CenterEnd
            ) {
                Icon(Icons.Rounded.Delete, "Delete", tint = colors.onErrorContainer)
            }
        }
    ) {
        Surface(
            onClick = onToggleExpand,
            shape = RoundedCornerShape(28.dp),
            color = if (expanded) colors.surfaceContainerHigh else colors.surfaceContainerLow,
            modifier = Modifier.fillMaxWidth()
        ) {
            Column(Modifier.padding(horizontal = 18.dp, vertical = 14.dp)) {
                Row(verticalAlignment = Alignment.Top) {
                    Text(
                        item.formattedText,
                        style = MaterialTheme.typography.bodyLarge,
                        color = colors.onSurface,
                        modifier = Modifier.weight(1f)
                    )
                    Spacer(Modifier.width(6.dp))
                    IconButton(onClick = onCopy, modifier = Modifier.size(34.dp)) {
                        Icon(Icons.Rounded.ContentCopy, "Copy", Modifier.size(18.dp), tint = colors.onSurfaceVariant)
                    }
                }
                Spacer(Modifier.height(6.dp))
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    Text(
                        item.source.displayLabel,
                        style = MaterialTheme.typography.labelMedium,
                        color = colors.onSecondaryContainer,
                        modifier = Modifier
                            .clip(RoundedCornerShape(50))
                            .background(colors.secondaryContainer)
                            .padding(horizontal = 8.dp, vertical = 2.dp)
                    )
                    if (item.polished) {
                        Text(
                            "\u2728 Polished",
                            style = MaterialTheme.typography.labelMedium,
                            color = colors.onTertiaryContainer,
                            modifier = Modifier
                                .clip(RoundedCornerShape(50))
                                .background(colors.tertiaryContainer)
                                .padding(horizontal = 8.dp, vertical = 2.dp)
                        )
                    }
                    Text(
                        "${DateFormat.getTimeInstance(DateFormat.SHORT).format(Date(item.createdAtMillis))} · ${item.wordCount}w",
                        style = MaterialTheme.typography.labelMedium,
                        color = colors.onSurfaceVariant
                    )
                }

                AnimatedVisibility(
                    visible = expanded,
                    enter = expandVertically() + fadeIn(),
                    exit = shrinkVertically() + fadeOut()
                ) {
                    Column(Modifier.padding(top = 12.dp)) {
                        Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
                            FilledTonalButton(onClick = onCopy, shapes = ButtonDefaults.shapes()) {
                                Icon(Icons.Rounded.ContentCopy, null, Modifier.size(16.dp))
                                Spacer(Modifier.width(6.dp))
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
                            Spacer(Modifier.height(8.dp))
                            Row(
                                Modifier.horizontalScroll(rememberScrollState()),
                                horizontalArrangement = Arrangement.spacedBy(8.dp)
                            ) {
                                RewriteStyle.entries.forEach { style ->
                                    AssistChip(
                                        onClick = { onRewrite(style) },
                                        enabled = rewritingStyle == null || rewritingStyle == style,
                                        label = { Text(style.label) },
                                        leadingIcon = {
                                            if (rewritingStyle == style) {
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
        }
    }
}

private fun dayLabel(millis: Long): String {
    val day = Calendar.getInstance().apply { timeInMillis = millis }
    val today = Calendar.getInstance()
    val sameYear = day.get(Calendar.YEAR) == today.get(Calendar.YEAR)
    val dayDiff = today.get(Calendar.DAY_OF_YEAR) - day.get(Calendar.DAY_OF_YEAR)
    return when {
        sameYear && dayDiff == 0 -> "Today"
        sameYear && dayDiff == 1 -> "Yesterday"
        else -> DateFormat.getDateInstance(DateFormat.MEDIUM).format(Date(millis))
    }
}
