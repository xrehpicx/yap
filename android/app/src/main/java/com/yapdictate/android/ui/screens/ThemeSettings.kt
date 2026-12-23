package com.yapdictate.android.ui.screens

import androidx.compose.animation.animateColorAsState
import androidx.compose.animation.core.animateDpAsState
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.spring
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.Check
import androidx.compose.material3.ButtonGroupDefaults
import androidx.compose.material3.ColorScheme
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.Icon
import androidx.compose.material3.ListItem
import androidx.compose.material3.ListItemDefaults
import androidx.compose.material3.MaterialShapes
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.ToggleButton
import androidx.compose.material3.toShape
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.luminance
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import com.yapdictate.android.MainActivity
import com.yapdictate.android.core.YapBrightness
import com.yapdictate.android.core.YapThemeGroup
import com.yapdictate.android.core.YapThemeMode
import com.yapdictate.android.ui.theme.isDark
import com.yapdictate.android.ui.theme.yapColorScheme
import com.yapdictate.android.yap

/** Settings → Themes. Each card is drawn in the theme it stands for. */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
fun ThemeSettings(activity: MainActivity) {
    val app = activity.yap
    val repo = app.repository
    val settings by repo.settings.collectAsState()
    val look = settings.look
    val dark = look.isDark()
    val context = LocalContext.current

    Surface(shape = RoundedCornerShape(32.dp), color = MaterialTheme.colorScheme.surfaceContainerLow) {
        Column(Modifier.fillMaxWidth().padding(vertical = 12.dp)) {
            Row(
                Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 4.dp),
                horizontalArrangement = Arrangement.spacedBy(ButtonGroupDefaults.ConnectedSpaceBetween)
            ) {
                YapBrightness.entries.forEachIndexed { i, b ->
                    ToggleButton(
                        checked = look.brightness == b,
                        onCheckedChange = {
                            app.haptics.lightClick()
                            repo.updateSettings { it.copy(brightness = b) }
                        },
                        shapes = when (i) {
                            0 -> ButtonGroupDefaults.connectedLeadingButtonShapes()
                            YapBrightness.entries.lastIndex -> ButtonGroupDefaults.connectedTrailingButtonShapes()
                            else -> ButtonGroupDefaults.connectedMiddleButtonShapes()
                        },
                        modifier = Modifier.weight(1f)
                    ) { Text(b.label) }
                }
            }
            ListItem(
                headlineContent = { Text("True black") },
                supportingContent = {
                    Text(
                        if (look.brightness == YapBrightness.LIGHT) "Works with dark themes"
                        else if (look.trueBlack && look.mode.group == YapThemeGroup.SOAKED) "Turn off to let ${look.mode.label} fill the whole screen"
                        else "Black areas switch off on your AMOLED screen. Works with every theme"
                    )
                },
                trailingContent = { Switch(look.trueBlack, onCheckedChange = null, enabled = look.brightness != YapBrightness.LIGHT) },
                colors = ListItemDefaults.colors(containerColor = Color.Transparent),
                modifier = Modifier.toggleable(
                    value = look.trueBlack, enabled = look.brightness != YapBrightness.LIGHT, role = Role.Switch
                ) { v ->
                    app.haptics.lightClick()
                    repo.updateSettings { it.copy(trueBlack = v) }
                }
            )
        }
    }
    for (group in YapThemeGroup.entries) {
        Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
            Column(Modifier.padding(horizontal = 8.dp)) {
                Text(group.label, style = MaterialTheme.typography.titleLarge, color = MaterialTheme.colorScheme.onSurface)
                Text(
                    if (group == YapThemeGroup.SOAKED && dark && look.trueBlack) "${group.about}, once True black is off" else group.about,
                    style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant
                )
            }
            YapThemeMode.entries.filter { it.group == group }.chunked(3).forEach { row ->
                Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                    row.forEach { mode ->
                        val scheme = remember(mode, look.trueBlack, dark) { yapColorScheme(context, look.copy(mode = mode), dark) }
                        ThemeCard(mode, scheme, selected = look.mode == mode, modifier = Modifier.weight(1f)) {
                            app.haptics.lightClick()
                            repo.updateSettings { it.copy(themeMode = mode) }
                        }
                    }
                    repeat(3 - row.size) { Spacer(Modifier.weight(1f)) }
                }
            }
        }
    }
    Text(
        "Changes Yap, Yap Keyboard and your widgets together.",
        style = MaterialTheme.typography.bodySmall,
        color = MaterialTheme.colorScheme.onSurfaceVariant,
        modifier = Modifier.padding(horizontal = 8.dp)
    )
}

/** The theme's three colours on its own ground, over a row of its keys. */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun ThemeCard(mode: YapThemeMode, c: ColorScheme, selected: Boolean, modifier: Modifier, onClick: () -> Unit) {
    val ring by animateDpAsState(if (selected) 3.dp else 1.dp, label = "ring")
    val ringColor by animateColorAsState(
        if (selected) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.outlineVariant, label = "ringColor"
    )
    // Picked, they give a turn.
    val turn by animateFloatAsState(if (selected) 40f else 0f, spring(dampingRatio = 0.45f, stiffness = 180f), label = "turn")
    val shape = RoundedCornerShape(24.dp)
    // By day the bright ones are in the larger areas; the others are darkened for text.
    val day = c.surface.luminance() > 0.5f
    Column(
        modifier.clip(shape).selectable(selected = selected, role = Role.RadioButton, onClick = onClick),
        horizontalAlignment = Alignment.CenterHorizontally
    ) {
        Column(Modifier.fillMaxWidth().clip(shape).background(c.surface).border(ring, ringColor, shape)) {
            Box(Modifier.fillMaxWidth().height(74.dp)) {
                Box(
                    Modifier.align(Alignment.Center).offset(x = 24.dp, y = (-8).dp).size(34.dp)
                        .graphicsLayer { rotationZ = -turn }.clip(MaterialShapes.Sunny.toShape()).background(if (day) c.tertiaryContainer else c.tertiary)
                )
                Box(Modifier.align(Alignment.Center).offset(x = 20.dp, y = 17.dp).size(width = 38.dp, height = 18.dp).clip(CircleShape).background(if (day) c.secondaryContainer else c.secondary))
                Box(
                    Modifier.align(Alignment.Center).offset(x = (-15).dp, y = 3.dp).size(46.dp)
                        .graphicsLayer { rotationZ = turn }.clip(MaterialShapes.Cookie9Sided.toShape()).background(c.primary)
                )
                if (selected) Icon(
                    Icons.Rounded.Check, null,
                    Modifier.align(Alignment.Center).offset(x = (-15).dp, y = 3.dp).size(22.dp), tint = c.onPrimary
                )
            }
            Row(
                Modifier.fillMaxWidth().background(c.surfaceContainer).padding(start = 9.dp, end = 9.dp, top = 8.dp, bottom = 11.dp),
                horizontalArrangement = Arrangement.spacedBy(4.dp)
            ) {
                @Composable
                fun RowScope.Cap(colour: Color, weight: Float = 1f) =
                    Box(Modifier.weight(weight).height(18.dp).clip(RoundedCornerShape(6.dp)).background(colour))
                Cap(c.secondaryContainer)
                repeat(3) { Cap(c.surfaceContainerHighest) }
                Cap(c.primary, 1.5f)
            }
        }
        Text(
            mode.label,
            style = MaterialTheme.typography.labelLarge,
            fontWeight = if (selected) FontWeight.Bold else FontWeight.Medium,
            color = if (selected) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.onSurfaceVariant,
            maxLines = 1,
            modifier = Modifier.padding(top = 7.dp, bottom = 6.dp)
        )
    }
}
