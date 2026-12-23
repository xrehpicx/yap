package com.yapdictate.android.ui.screens

import androidx.compose.animation.core.Spring
import androidx.compose.animation.core.animateDpAsState
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.spring
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.ButtonGroupDefaults
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.ListItem
import androidx.compose.material3.ListItemDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.ToggleButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.yapdictate.android.MainActivity
import com.yapdictate.android.SetupStatus
import com.yapdictate.android.core.AdaptiveKeyMode
import com.yapdictate.android.core.ClipboardKeep
import com.yapdictate.android.core.KeyboardCurve
import com.yapdictate.android.ime.KeyReachStats
import com.yapdictate.android.ime.YapKeyReachability
import com.yapdictate.android.ime.outwardCurve
import com.yapdictate.android.yap
import kotlin.math.roundToInt

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun KeyboardSettingsContent(activity: MainActivity, setup: SetupStatus) {
    val app = activity.yap
    val repo = app.repository
    val settings by repo.settings.collectAsState()
    val weights by YapKeyReachability.displayWeights.collectAsState()
    val stats by YapKeyReachability.statsSnapshot.collectAsState()
    val colors = MaterialTheme.colorScheme
    var sandboxText by remember { mutableStateOf("") }

    // 1. Setup & Activation
    SettingsCard("Activation") {
        ListItem(
            headlineContent = { Text(if (setup.keyboardEnabled) "Yap Keyboard is enabled" else "Keyboard is off") },
            supportingContent = {
                Text(
                    when {
                        setup.keyboardSelected -> "Active as your current keyboard"
                        setup.keyboardEnabled -> "Switch to Yap from any text field"
                        else -> "Enable Yap Keyboard in Android settings to type and dictate anywhere"
                    }
                )
            },
            colors = ListItemDefaults.colors(containerColor = Color.Transparent)
        )
        Row(Modifier.padding(horizontal = 16.dp, vertical = 4.dp), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            if (!setup.keyboardEnabled) {
                Button(onClick = activity::openKeyboardSettings, shapes = ButtonDefaults.shapes()) { Text("Enable") }
            } else if (!setup.keyboardSelected) {
                Button(onClick = activity::showKeyboardPicker, shapes = ButtonDefaults.shapes()) { Text("Switch to Yap") }
            }
            OutlinedButton(onClick = activity::openKeyboardSettings, shapes = ButtonDefaults.shapes()) { Text("System settings") }
        }
        Spacer(Modifier.height(8.dp))
    }

    SettingsCard("Keyboard style") {
        Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 4.dp), horizontalArrangement = Arrangement.spacedBy(10.dp)) {
            for (curve in KeyboardCurve.entries) CurveTile(curve, settings.keyboardCurve == curve, Modifier.weight(1f)) {
                app.haptics.lightClick()
                repo.updateSettings { it.copy(keyboardCurve = curve) }
            }
        }
        Text(
            settings.keyboardCurve.subtitle,
            style = MaterialTheme.typography.labelMedium,
            color = colors.primary,
            modifier = Modifier.padding(horizontal = 20.dp, vertical = 6.dp)
        )
    }

    // 2. Organic Reachability Key Sizing + Visual Heatmap
    SettingsCard("Adaptive key reachability") {
        Text(
            "Yap observes which letters you miss or clip with your thumbs and adapts touch targets — and can organically grow hard-to-reach keys between sessions.",
            style = MaterialTheme.typography.bodyMedium,
            color = colors.onSurfaceVariant,
            modifier = Modifier.padding(horizontal = 20.dp, vertical = 4.dp)
        )
        Spacer(Modifier.height(8.dp))
        Row(
            Modifier.fillMaxWidth().padding(horizontal = 16.dp),
            horizontalArrangement = Arrangement.spacedBy(ButtonGroupDefaults.ConnectedSpaceBetween)
        ) {
            AdaptiveKeyMode.entries.forEachIndexed { i, mode ->
                ToggleButton(
                    checked = settings.keyboardAdaptiveMode == mode,
                    onCheckedChange = {
                        app.haptics.lightClick()
                        repo.updateSettings { it.copy(keyboardAdaptiveMode = mode) }
                    },
                    shapes = when (i) {
                        0 -> ButtonGroupDefaults.connectedLeadingButtonShapes()
                        AdaptiveKeyMode.entries.lastIndex -> ButtonGroupDefaults.connectedTrailingButtonShapes()
                        else -> ButtonGroupDefaults.connectedMiddleButtonShapes()
                    },
                    modifier = Modifier.weight(1f).height(46.dp)
                ) {
                    Text(
                        when (mode) {
                            AdaptiveKeyMode.OFF -> "Off"
                            AdaptiveKeyMode.HITBOX_ONLY -> "Hitbox"
                            AdaptiveKeyMode.ORGANIC -> "Organic"
                        },
                        style = MaterialTheme.typography.labelLarge
                    )
                }
            }
        }
        Text(
            settings.keyboardAdaptiveMode.subtitle,
            style = MaterialTheme.typography.labelMedium,
            color = colors.primary,
            modifier = Modifier.padding(horizontal = 20.dp, vertical = 6.dp)
        )

        ReachabilityMapPreview(
            weights = if (settings.keyboardAdaptiveMode == AdaptiveKeyMode.ORGANIC) weights else emptyMap(),
            stats = stats,
            modifier = Modifier.padding(horizontal = 14.dp, vertical = 6.dp)
        )

        val obs = remember(stats) { stats.values.sumOf { it.hits + it.misses } }
        Row(
            Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 6.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp)
        ) {
            Text(
                if (obs == 0) "Learning as you type" else "$obs taps observed",
                style = MaterialTheme.typography.labelMedium,
                color = colors.onSurfaceVariant,
                modifier = Modifier.weight(1f)
            )
            TextButton(onClick = {
                app.haptics.lightClick()
                YapKeyReachability.loadSampleReachProfile()
                repo.updateSettings { it.copy(keyboardAdaptiveMode = AdaptiveKeyMode.ORGANIC) }
                app.emit("Sample thumb reach profile applied")
            }) { Text("Preview fit") }
            TextButton(
                onClick = {
                    app.haptics.lightClick()
                    YapKeyReachability.reset()
                    app.emit("Key sizes reset to uniform")
                },
                enabled = obs > 0
            ) { Text("Reset") }
        }
    }

    // 3. Typing & Toolbar Preferences
    SettingsCard("Typing & toolbar") {
        SettingsSwitch("Clipboard paste bar", "Shows what you copied for a moment, then clears. Tap it to paste", settings.keyboardClipboardStrip) { v ->
            repo.updateSettings { it.copy(keyboardClipboardStrip = v) }
        }
        SettingsSwitch("Key press pop-up", "Float a crisp letter preview above your thumb", settings.keyboardKeyPreview) { v ->
            repo.updateSettings { it.copy(keyboardKeyPreview = v) }
        }
        SettingsSwitch("Word suggestions", "Completions and next-word predictions", settings.keyboardSuggestions) { v ->
            repo.updateSettings { it.copy(keyboardSuggestions = v) }
        }
        SettingsSwitch("Autocorrect", "Fixes typos on space; backspace once to undo", settings.keyboardAutocorrect) { v ->
            repo.updateSettings { it.copy(keyboardAutocorrect = v) }
        }
        SettingsSwitch("Glide typing", "Slide across letters to type words", settings.keyboardGlideTyping) { v ->
            repo.updateSettings { it.copy(keyboardGlideTyping = v) }
        }
        Text(
            "Tips: long-press top row for numbers, hold comma or the emoji button and slide to a favourite (stay on one to pin it), long-press period for ? ! ' \" - / @, drag spacebar to move cursor, drag left from delete to erase exactly what you want (slow for letters, fast for words), hold mic for push-to-talk.",
            style = MaterialTheme.typography.bodySmall,
            color = colors.onSurfaceVariant,
            modifier = Modifier.padding(horizontal = 20.dp, vertical = 8.dp)
        )
    }

    SettingsCard("Clipboard history") {
        Text(
            "Keep what you copy for",
            style = MaterialTheme.typography.bodyLarge,
            modifier = Modifier.padding(horizontal = 20.dp, vertical = 4.dp)
        )
        Row(
            Modifier.fillMaxWidth().padding(horizontal = 16.dp),
            horizontalArrangement = Arrangement.spacedBy(ButtonGroupDefaults.ConnectedSpaceBetween)
        ) {
            ClipboardKeep.entries.forEachIndexed { i, keep ->
                ToggleButton(
                    checked = settings.clipboardKeep == keep,
                    onCheckedChange = {
                        app.haptics.lightClick()
                        repo.updateSettings { it.copy(clipboardKeep = keep) }
                    },
                    shapes = when (i) {
                        0 -> ButtonGroupDefaults.connectedLeadingButtonShapes()
                        ClipboardKeep.entries.lastIndex -> ButtonGroupDefaults.connectedTrailingButtonShapes()
                        else -> ButtonGroupDefaults.connectedMiddleButtonShapes()
                    },
                    contentPadding = PaddingValues(horizontal = 4.dp),
                    modifier = Modifier.weight(1f).height(46.dp)
                ) { Text(keep.label, style = MaterialTheme.typography.labelMedium, maxLines = 1) }
            }
        }
        SettingsSwitch(
            "Pinned clips expire too",
            if (settings.clipboardPinsExpire) "Pinned clips go after the same time" else "Pinned clips stay until you unpin or clear them",
            settings.clipboardPinsExpire
        ) { v ->
            repo.updateSettings { it.copy(clipboardPinsExpire = v) }
        }
        Text(
            "One-time codes, card and bank account numbers, passwords, and anything an app marks as sensitive are never kept. Yap tells most of them by how they look, so clear the history if one slips through.",
            style = MaterialTheme.typography.bodySmall,
            color = colors.onSurfaceVariant,
            modifier = Modifier.padding(horizontal = 20.dp, vertical = 4.dp)
        )
        OutlinedButton(
            onClick = {
                app.haptics.keyTick()
                repo.clearClipboard()
                app.emit("Clipboard history cleared")
            },
            shapes = ButtonDefaults.shapes(),
            modifier = Modifier.padding(horizontal = 16.dp, vertical = 8.dp)
        ) { Text("Clear all, pinned too") }
    }

    // 4. Built-in Sandbox to test the keyboard right away!
    SettingsCard("Try the keyboard") {
        OutlinedTextField(
            value = sandboxText,
            onValueChange = { sandboxText = it },
            placeholder = { Text("Tap here to test Yap Keyboard, clipboard bar & organic keys…") },
            shape = RoundedCornerShape(20.dp),
            minLines = 2,
            maxLines = 4,
            modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 8.dp)
        )
        if (sandboxText.isNotEmpty()) {
            FilledTonalButton(
                onClick = { sandboxText = "" },
                shapes = ButtonDefaults.shapes(),
                modifier = Modifier.padding(start = 16.dp, bottom = 10.dp)
            ) { Text("Clear") }
        }
    }
}

@Composable
private fun ReachabilityMapPreview(
    weights: Map<Char, Float>,
    stats: Map<Char, KeyReachStats>,
    modifier: Modifier = Modifier,
) {
    val colors = MaterialTheme.colorScheme
    Column(
        modifier = modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(20.dp))
            .background(colors.surfaceContainerHighest.copy(alpha = 0.7f))
            .padding(horizontal = 8.dp, vertical = 10.dp),
        verticalArrangement = Arrangement.spacedBy(5.dp)
    ) {
        YapKeyReachability.rows.forEachIndexed { rowIdx, row ->
            Row(
                Modifier.fillMaxWidth().height(34.dp),
                horizontalArrangement = Arrangement.spacedBy(3.dp)
            ) {
                if (rowIdx == 1) Spacer(Modifier.weight(0.45f))
                if (rowIdx == 2) Spacer(Modifier.weight(1.2f))
                row.forEach { ch ->
                    val targetW = weights[ch] ?: 1f
                    val animW by animateFloatAsState(
                        targetW,
                        spring(dampingRatio = 0.75f, stiffness = Spring.StiffnessMediumLow),
                        label = "prev-$ch"
                    )
                    val deltaPct = ((targetW - 1f) * 100f).roundToInt()
                    val grown = deltaPct >= 4
                    val trimmed = deltaPct <= -4
                    val bg = when {
                        grown -> colors.primaryContainer
                        trimmed -> colors.surfaceContainerLow
                        else -> colors.surfaceContainerHigh
                    }
                    val fg = when {
                        grown -> colors.onPrimaryContainer
                        trimmed -> colors.onSurfaceVariant
                        else -> colors.onSurface
                    }
                    Box(
                        Modifier
                            .weight(animW.coerceAtLeast(0.6f))
                            .fillMaxHeight()
                            .clip(RoundedCornerShape(8.dp))
                            .background(bg),
                        contentAlignment = Alignment.Center
                    ) {
                        Column(horizontalAlignment = Alignment.CenterHorizontally) {
                            Text(
                                ch.uppercaseChar().toString(),
                                fontSize = 11.sp,
                                fontWeight = if (grown) FontWeight.Bold else FontWeight.Medium,
                                color = fg,
                                lineHeight = 11.sp
                            )
                            if (grown || trimmed) {
                                Text(
                                    if (deltaPct > 0) "+$deltaPct%" else "$deltaPct%",
                                    fontSize = 7.5.sp,
                                    color = fg.copy(alpha = 0.85f),
                                    lineHeight = 8.sp
                                )
                            }
                        }
                    }
                }
                if (rowIdx == 1) Spacer(Modifier.weight(0.45f))
                if (rowIdx == 2) Spacer(Modifier.weight(1.2f))
            }
        }
    }
}

@Composable
internal fun SettingsCard(title: String, content: @Composable () -> Unit) {
    Surface(shape = RoundedCornerShape(30.dp), color = MaterialTheme.colorScheme.surfaceContainerLow) {
        Column(Modifier.fillMaxWidth().padding(vertical = 8.dp)) {
            Text(
                title,
                style = MaterialTheme.typography.titleMedium,
                color = MaterialTheme.colorScheme.primary,
                modifier = Modifier.padding(start = 20.dp, top = 10.dp, bottom = 4.dp)
            )
            content()
        }
    }
}

@Composable
internal fun SettingsSwitch(title: String, subtitle: String?, checked: Boolean, onChange: (Boolean) -> Unit) {
    ListItem(
        headlineContent = { Text(title) },
        supportingContent = subtitle?.let { { Text(it) } },
        trailingContent = { Switch(checked = checked, onCheckedChange = onChange) },
        colors = ListItemDefaults.colors(containerColor = Color.Transparent),
        modifier = Modifier.clip(RoundedCornerShape(20.dp))
    )
}

/** The keyboard under an app, in small, with its corners going the way [curve] does. */
@Composable
private fun CurveTile(curve: KeyboardCurve, chosen: Boolean, modifier: Modifier, onClick: () -> Unit) {
    val colors = MaterialTheme.colorScheme
    val bend by animateFloatAsState(if (chosen) 1f else 0.7f, spring(dampingRatio = 0.4f, stiffness = 380f), label = "bend")
    val ring by animateDpAsState(if (chosen) 2.5.dp else 0.dp, label = "ring")
    val shape = RoundedCornerShape(20.dp)
    Column(
        modifier.clip(shape).selectable(chosen, role = Role.RadioButton, onClick = onClick),
        horizontalAlignment = Alignment.CenterHorizontally
    ) {
        Canvas(
            Modifier.fillMaxWidth().height(104.dp).clip(shape).background(colors.surfaceContainerHighest)
                .then(if (ring > 0.dp) Modifier.border(ring, colors.primary, shape) else Modifier)
        ) {
            val top = size.height * 0.46f
            val radius = 20.dp.toPx() * bend
            // A few lines of the app above it.
            for (i in 0..1) drawRoundRect(
                colors.onSurfaceVariant.copy(alpha = 0.35f), Offset(size.width * 0.24f, 14.dp.toPx() + i * 11.dp.toPx()),
                Size(size.width * (if (i == 0) 0.52f else 0.34f), 5.dp.toPx()), CornerRadius(3.dp.toPx())
            )
            if (curve == KeyboardCurve.OUTWARD) {
                outwardCurve(colors.primaryContainer, radius, top)
                drawRect(colors.primaryContainer, Offset(0f, top), Size(size.width, size.height - top))
            } else {
                drawRoundRect(colors.primaryContainer, Offset(0f, top), Size(size.width, size.height), CornerRadius(radius))
            }
            val gap = 5.dp.toPx()
            val side = 16.dp.toPx()
            for (row in 0..1) {
                val keys = 6 - row
                val width = (size.width - 2 * side - gap * 5) / 6
                val from = side + row * (width + gap) / 2
                for (i in 0 until keys) drawRoundRect(
                    colors.onPrimaryContainer.copy(alpha = 0.3f), Offset(from + i * (width + gap), top + 15.dp.toPx() + row * 17.dp.toPx()),
                    Size(width, 12.dp.toPx()), CornerRadius(4.dp.toPx())
                )
            }
        }
        Text(
            curve.label,
            style = MaterialTheme.typography.labelLarge,
            fontWeight = if (chosen) FontWeight.Bold else FontWeight.Medium,
            color = if (chosen) colors.primary else colors.onSurfaceVariant,
            modifier = Modifier.padding(vertical = 8.dp)
        )
    }
}
