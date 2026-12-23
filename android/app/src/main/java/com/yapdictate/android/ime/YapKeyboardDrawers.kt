package com.yapdictate.android.ime

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.AutoAwesome
import androidx.compose.material.icons.rounded.Bolt
import androidx.compose.material.icons.rounded.ContentPaste
import androidx.compose.material.icons.rounded.DeleteOutline
import androidx.compose.material.icons.rounded.Lock
import androidx.compose.material.icons.rounded.PushPin
import androidx.compose.material.icons.outlined.PushPin
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.yapdictate.android.core.YapQuickRecapEngine
import com.yapdictate.android.yap

@Composable
internal fun ClipboardDrawer(ime: YapInputMethodService) {
    val colors = MaterialTheme.colorScheme
    val repo = ime.yap.repository
    val clips by repo.clipboardHistory.collectAsState()

    if (clips.isEmpty()) {
        EmptyDrawerState(
            icon = Icons.Rounded.ContentPaste,
            title = "Clipboard is empty",
            subtitle = "What you copy shows up here for a while, and in the top bar for one-tap paste. Codes and passwords aren't kept."
        )
        return
    }

    LazyVerticalGrid(
        columns = GridCells.Fixed(2),
        modifier = Modifier.fillMaxSize(),
        contentPadding = PaddingValues(horizontal = 10.dp, vertical = 8.dp),
        horizontalArrangement = Arrangement.spacedBy(8.dp),
        verticalArrangement = Arrangement.spacedBy(8.dp)
    ) {
        items(clips, key = { it.id }) { clip ->
            Surface(
                onClick = { ime.pasteClip(clip.text) },
                shape = RoundedCornerShape(18.dp),
                color = if (clip.pinned) colors.secondaryContainer else colors.surfaceContainerHigh,
            ) {
                Column(Modifier.padding(start = 12.dp, end = 6.dp, top = 10.dp, bottom = 6.dp)) {
                    Text(
                        clip.text,
                        maxLines = 3,
                        overflow = TextOverflow.Ellipsis,
                        style = MaterialTheme.typography.bodyMedium,
                        color = if (clip.pinned) colors.onSecondaryContainer else colors.onSurface,
                        modifier = Modifier.fillMaxWidth().padding(end = 6.dp)
                    )
                    Spacer(Modifier.height(4.dp))
                    Row(
                        Modifier.fillMaxWidth(),
                        horizontalArrangement = Arrangement.End,
                        verticalAlignment = Alignment.CenterVertically
                    ) {
                        IconButton(
                            onClick = {
                                ime.yap.haptics.keyTick()
                                repo.togglePinClipboard(clip.id)
                            },
                            modifier = Modifier.size(28.dp)
                        ) {
                            Icon(
                                if (clip.pinned) Icons.Rounded.PushPin else Icons.Outlined.PushPin,
                                "Pin",
                                modifier = Modifier.size(15.dp),
                                tint = if (clip.pinned) colors.primary else colors.onSurfaceVariant
                            )
                        }
                        IconButton(
                            onClick = {
                                ime.yap.haptics.keyTick()
                                repo.deleteClipboard(clip.id)
                            },
                            modifier = Modifier.size(28.dp)
                        ) {
                            Icon(
                                Icons.Rounded.DeleteOutline,
                                "Remove",
                                modifier = Modifier.size(15.dp),
                                tint = colors.onSurfaceVariant
                            )
                        }
                    }
                }
            }
        }
    }
}

@Composable
internal fun SnippetsDrawer(ime: YapInputMethodService) {
    val colors = MaterialTheme.colorScheme
    val settings by ime.yap.repository.settings.collectAsState()
    val snippets = settings.activeSnippets

    if (snippets.isEmpty()) {
        EmptyDrawerState(
            icon = Icons.Rounded.Bolt,
            title = "No snippets yet",
            subtitle = "Add triggers in Yap Settings to drop full replies in one tap."
        )
        return
    }

    LazyColumn(
        modifier = Modifier.fillMaxSize(),
        contentPadding = PaddingValues(horizontal = 10.dp, vertical = 8.dp),
        verticalArrangement = Arrangement.spacedBy(8.dp)
    ) {
        items(snippets, key = { it.id }) { s ->
            Surface(
                onClick = { ime.pasteClip(s.expansion, consumeFresh = false) },
                shape = RoundedCornerShape(18.dp),
                color = colors.surfaceContainerHigh,
                modifier = Modifier.fillMaxWidth()
            ) {
                Column(Modifier.padding(horizontal = 14.dp, vertical = 10.dp)) {
                    Text(
                        s.trigger,
                        style = MaterialTheme.typography.labelLarge,
                        color = colors.primary,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis
                    )
                    Spacer(Modifier.height(2.dp))
                    Text(
                        s.expansion,
                        style = MaterialTheme.typography.bodyMedium,
                        color = colors.onSurface,
                        maxLines = 2,
                        overflow = TextOverflow.Ellipsis
                    )
                }
            }
        }
    }
}

@Composable
internal fun CatchUpDrawer(ime: YapInputMethodService) {
    val colors = MaterialTheme.colorScheme
    val repo = ime.yap.repository
    val settings by repo.settings.collectAsState()
    val turns by repo.turns.collectAsState()
    val summary = remember(turns, settings.defaultCatchUpWindow, settings.privacyLockEnabled) {
        YapQuickRecapEngine.summarize(
            turns = turns,
            window = settings.defaultCatchUpWindow,
            privacyLockEnabled = settings.privacyLockEnabled
        )
    }

    if (summary.isPrivacyLocked) {
        EmptyDrawerState(
            icon = Icons.Rounded.Lock,
            title = "Privacy Lock is on",
            subtitle = "Turn off Privacy Lock in Settings to insert Catch-Up notes."
        )
        return
    }

    if (summary.isEmpty) {
        EmptyDrawerState(
            icon = Icons.Rounded.AutoAwesome,
            title = "Quiet last ${settings.defaultCatchUpWindow.displayTitle}",
            subtitle = "Recent ambient & meeting takeaways appear here for one-tap insert."
        )
        return
    }

    LazyColumn(
        modifier = Modifier.fillMaxSize(),
        contentPadding = PaddingValues(horizontal = 10.dp, vertical = 8.dp),
        verticalArrangement = Arrangement.spacedBy(6.dp)
    ) {
        item {
            Row(
                Modifier.fillMaxWidth().padding(horizontal = 4.dp, vertical = 2.dp),
                verticalAlignment = Alignment.CenterVertically
            ) {
                Text(
                    summary.headline,
                    style = MaterialTheme.typography.labelLarge,
                    color = colors.onSurfaceVariant,
                    modifier = Modifier.weight(1f),
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis
                )
                Box(
                    Modifier
                        .clip(RoundedCornerShape(50))
                        .background(colors.primaryContainer)
                        .clickable { ime.pasteClip(summary.shareableText, consumeFresh = false) }
                        .padding(horizontal = 12.dp, vertical = 5.dp)
                ) {
                    Text(
                        "Insert all",
                        style = MaterialTheme.typography.labelMedium,
                        fontWeight = FontWeight.SemiBold,
                        color = colors.onPrimaryContainer
                    )
                }
            }
        }
        items(summary.bullets) { bullet ->
            Surface(
                onClick = { ime.pasteClip(bullet, consumeFresh = false) },
                shape = RoundedCornerShape(16.dp),
                color = colors.surfaceContainerHigh,
                modifier = Modifier.fillMaxWidth()
            ) {
                Text(
                    bullet,
                    style = MaterialTheme.typography.bodyMedium,
                    color = colors.onSurface,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.padding(horizontal = 14.dp, vertical = 10.dp)
                )
            }
        }
    }
}

@Composable
private fun EmptyDrawerState(
    icon: androidx.compose.ui.graphics.vector.ImageVector,
    title: String,
    subtitle: String,
) {
    val colors = MaterialTheme.colorScheme
    Column(
        Modifier.fillMaxSize().padding(horizontal = 28.dp),
        verticalArrangement = Arrangement.Center,
        horizontalAlignment = Alignment.CenterHorizontally
    ) {
        Icon(icon, null, Modifier.size(28.dp), tint = colors.onSurfaceVariant.copy(alpha = 0.7f))
        Spacer(Modifier.height(8.dp))
        Text(title, style = MaterialTheme.typography.titleMedium, color = colors.onSurface)
        Spacer(Modifier.height(4.dp))
        Text(
            subtitle,
            style = MaterialTheme.typography.bodySmall,
            color = colors.onSurfaceVariant,
            textAlign = androidx.compose.ui.text.style.TextAlign.Center
        )
    }
}
