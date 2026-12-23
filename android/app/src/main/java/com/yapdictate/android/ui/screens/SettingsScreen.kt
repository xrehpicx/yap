package com.yapdictate.android.ui.screens

import android.app.StatusBarManager
import android.appwidget.AppWidgetManager
import android.content.ComponentName
import android.graphics.drawable.Icon as AndroidIcon
import android.os.Build
import androidx.activity.compose.BackHandler
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.slideInHorizontally
import androidx.compose.animation.slideOutHorizontally
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.ArrowBack
import androidx.compose.material.icons.rounded.Add
import androidx.compose.material.icons.rounded.AutoAwesome
import androidx.compose.material.icons.rounded.ChevronRight
import androidx.compose.material.icons.rounded.Close
import androidx.compose.material.icons.rounded.Info
import androidx.compose.material.icons.rounded.Keyboard
import androidx.compose.material.icons.rounded.Laptop
import androidx.compose.material.icons.rounded.Mic
import androidx.compose.material.icons.rounded.Spellcheck
import androidx.compose.material.icons.rounded.Vibration
import androidx.compose.material.icons.rounded.Warning
import androidx.compose.material.icons.rounded.Widgets
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.ButtonGroupDefaults
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.FilledTonalIconButton
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LinearWavyProgressIndicator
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
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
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
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import com.yapdictate.android.BuildConfig
import com.yapdictate.android.MainActivity
import com.yapdictate.android.R
import com.yapdictate.android.SetupStatus
import com.yapdictate.android.ai.NanoStatus
import com.yapdictate.android.ai.YapNano
import com.yapdictate.android.core.DiscoveryStatus
import com.yapdictate.android.core.SyncActivity
import com.yapdictate.android.core.YapSnippet
import com.yapdictate.android.core.YapBrightness
import androidx.compose.material.icons.rounded.Palette
import com.yapdictate.android.core.YapVocabularyEntry
import com.yapdictate.android.service.YapQuickTileService
import com.yapdictate.android.speech.OfflineSpeech
import com.yapdictate.android.speech.YapSpeakers
import com.yapdictate.android.speech.YapSpeechSupport
import com.yapdictate.android.ui.components.scrollingPage
import com.yapdictate.android.widget.YapDashboardWidgetReceiver
import com.yapdictate.android.widget.YapQuickDictateWidgetReceiver
import com.yapdictate.android.yap
import kotlinx.coroutines.launch
import kotlin.math.roundToInt

private enum class SettingsPage(val title: String) {
    Hub("Settings"),
    Keyboard("Yap Keyboard"),
    Haptics("Haptics Lab"),
    AiAndVoices("On-device AI & Voices"),
    MacSync("Your Mac"),
    Dictation("Dictation & Formatting"),
    VocabAndSnippets("Vocabulary & Snippets"),
    Widgets("Widgets & Shortcuts"),
    Themes("Themes"),
    About("About & Licenses"),
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
fun SettingsScreen(activity: MainActivity, setup: SetupStatus, resumeTick: Int) {
    val app = activity.yap
    var page by rememberSaveable { mutableStateOf(SettingsPage.Hub) }

    BackHandler(enabled = page != SettingsPage.Hub) {
        app.haptics.keyTick()
        page = SettingsPage.Hub
    }

    AnimatedContent(
        targetState = page,
        transitionSpec = {
            if (targetState != SettingsPage.Hub) {
                (slideInHorizontally { it / 4 } + fadeIn()) togetherWith (slideOutHorizontally { -it / 6 } + fadeOut())
            } else {
                (slideInHorizontally { -it / 4 } + fadeIn()) togetherWith (slideOutHorizontally { it / 6 } + fadeOut())
            }
        },
        label = "settingsPage"
    ) { current ->
        if (current == SettingsPage.Hub) {
            SettingsHub(
                activity = activity,
                setup = setup,
                resumeTick = resumeTick,
                onOpen = {
                    app.haptics.lightClick()
                    page = it
                }
            )
        } else {
            SettingsSubPage(
                title = current.title,
                onBack = {
                    app.haptics.keyTick()
                    page = SettingsPage.Hub
                }
            ) {
                when (current) {
                    SettingsPage.Keyboard -> KeyboardSettingsContent(activity, setup)
                    SettingsPage.Haptics -> HapticsLab(activity)
                    SettingsPage.AiAndVoices -> {
                        AiSection(activity, resumeTick)
                        VoicesSection()
                    }
                    SettingsPage.MacSync -> MacSection(activity)
                    SettingsPage.Dictation -> DictationSection(activity)
                    SettingsPage.VocabAndSnippets -> VocabAndSnippetsSection(activity)
                    SettingsPage.Widgets -> WidgetsSection(activity)
                    SettingsPage.Themes -> ThemeSettings(activity)
                    SettingsPage.About -> AboutAndLicenses()
                    SettingsPage.Hub -> Unit
                }
            }
        }
    }
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun SettingsHub(
    activity: MainActivity,
    setup: SetupStatus,
    resumeTick: Int,
    onOpen: (SettingsPage) -> Unit,
) {
    val app = activity.yap
    val repo = app.repository
    val settings by repo.settings.collectAsState()
    val sync by repo.syncState.collectAsState()
    val nano by YapNano.status.collectAsState()
    val voices by YapSpeakers.profiles.collectAsState()
    val colors = MaterialTheme.colorScheme

    LaunchedEffect(resumeTick) { YapNano.refresh(app) }

    Column(
        Modifier
            .fillMaxSize()
            .scrollingPage()
            .padding(horizontal = 16.dp, vertical = 12.dp),
        verticalArrangement = Arrangement.spacedBy(14.dp)
    ) {
        Text("Settings", style = MaterialTheme.typography.displaySmall, modifier = Modifier.padding(start = 4.dp))

        // Group 1: Core Experience
        Surface(shape = RoundedCornerShape(30.dp), color = colors.surfaceContainerLow) {
            Column(Modifier.fillMaxWidth().padding(vertical = 6.dp)) {
                HubRow(
                    icon = Icons.Rounded.Keyboard,
                    iconBg = colors.primaryContainer,
                    iconFg = colors.onPrimaryContainer,
                    title = "Yap Keyboard",
                    subtitle = buildString {
                        append(
                            when {
                                setup.keyboardSelected -> "Active"
                                setup.keyboardEnabled -> "Enabled"
                                else -> "Off"
                            }
                        )
                        append(" · ${settings.keyboardAdaptiveMode.label}")
                    },
                    onClick = { onOpen(SettingsPage.Keyboard) }
                )
                HubRow(
                    icon = Icons.Rounded.Mic,
                    iconBg = colors.secondaryContainer,
                    iconFg = colors.onSecondaryContainer,
                    title = "Dictation & Formatting",
                    subtitle = buildList {
                        if (settings.formatting.removeFillerWords) add("Fillers")
                        if (settings.formatting.cleanSelfRepairs) add("Restarts")
                        if (settings.formatting.smartPunctuation) add("Punctuation")
                    }.ifEmpty { listOf("Raw output") }.joinToString(" · "),
                    onClick = { onOpen(SettingsPage.Dictation) }
                )
                HubRow(
                    icon = Icons.Rounded.Spellcheck,
                    iconBg = colors.tertiaryContainer,
                    iconFg = colors.onTertiaryContainer,
                    title = "Vocabulary & Snippets",
                    subtitle = "${settings.activeVocabulary.count()} terms · ${settings.activeSnippets.count()} snippets",
                    onClick = { onOpen(SettingsPage.VocabAndSnippets) }
                )
            }
        }

        // Group 2: Intelligence, Feel & Devices
        Surface(shape = RoundedCornerShape(30.dp), color = colors.surfaceContainerLow) {
            Column(Modifier.fillMaxWidth().padding(vertical = 6.dp)) {
                HubRow(
                    icon = Icons.Rounded.AutoAwesome,
                    iconBg = colors.tertiaryContainer,
                    iconFg = colors.onTertiaryContainer,
                    title = "On-device AI & Voices",
                    subtitle = buildString {
                        append(
                            when (nano) {
                                NanoStatus.Ready -> "Gemini Nano ready"
                                NanoStatus.Downloadable -> "Gemini Nano available"
                                is NanoStatus.Downloading -> "Downloading Gemini Nano…"
                                NanoStatus.Checking -> "Checking AICore…"
                                is NanoStatus.Unavailable -> "Rule-based mode"
                            }
                        )
                        if (voices.isNotEmpty()) append(" · ${voices.size} voice${if (voices.size == 1) "" else "s"}")
                    },
                    onClick = { onOpen(SettingsPage.AiAndVoices) }
                )
                HubRow(
                    icon = Icons.Rounded.Vibration,
                    iconBg = colors.primaryContainer,
                    iconFg = colors.onPrimaryContainer,
                    title = "Haptics Lab",
                    subtitle = if (settings.hapticFeedbackEnabled) {
                        "On · ${(settings.hapticStrength * 100).roundToInt()}%" + if (settings.voiceHaptics) " · voice taps" else ""
                    } else "Off",
                    onClick = { onOpen(SettingsPage.Haptics) }
                )
                HubRow(
                    icon = Icons.Rounded.Laptop,
                    iconBg = colors.secondaryContainer,
                    iconFg = colors.onSecondaryContainer,
                    title = "Your Mac",
                    subtitle = if (sync.isPaired) {
                        "Paired with ${sync.macName ?: "Mac"}" + if (settings.autoPasteToMacEnabled) " · auto-paste" else ""
                    } else "Not paired · local Wi-Fi or Tailscale",
                    onClick = { onOpen(SettingsPage.MacSync) }
                )
                HubRow(
                    icon = Icons.Rounded.Widgets,
                    iconBg = colors.surfaceContainerHighest,
                    iconFg = colors.onSurface,
                    title = "Widgets & Shortcuts",
                    subtitle = "Home screen pill, dashboard & Quick Settings tile",
                    onClick = { onOpen(SettingsPage.Widgets) }
                )
            }
        }

        // Group 3: Quick Look & Feel + Privacy directly on the hub
        Section("Look & privacy") {
            HubRow(
                icon = Icons.Rounded.Palette,
                iconBg = colors.primary,
                iconFg = colors.onPrimary,
                title = "Themes",
                subtitle = settings.themeMode.label + if (settings.trueBlack && settings.brightness != YapBrightness.LIGHT) " · True black" else "",
                onClick = { onOpen(SettingsPage.Themes) }
            )
            SwitchRow("Privacy Lock", "Hide Catch-Up summaries, and stop capture and meeting sharing", settings.privacyLockEnabled) { v ->
                repo.updateSettings { it.copy(privacyLockEnabled = v) }
            }
        }

        Surface(shape = RoundedCornerShape(30.dp), color = colors.surfaceContainerLow) {
            Column(Modifier.fillMaxWidth().padding(vertical = 6.dp)) {
                HubRow(
                    icon = Icons.Rounded.Info,
                    iconBg = colors.surfaceContainerHighest,
                    iconFg = colors.onSurface,
                    title = "About & Licenses",
                    subtitle = "Yap for Android · ${BuildConfig.VERSION_NAME}",
                    onClick = { onOpen(SettingsPage.About) }
                )
            }
        }
        Spacer(Modifier.height(10.dp))
    }
}

@Composable
private fun HubRow(
    icon: ImageVector,
    iconBg: Color,
    iconFg: Color,
    title: String,
    subtitle: String,
    onClick: () -> Unit,
) {
    ListItem(
        leadingContent = {
            Box(
                Modifier.size(40.dp).clip(RoundedCornerShape(14.dp)).background(iconBg),
                contentAlignment = Alignment.Center
            ) {
                Icon(icon, null, Modifier.size(20.dp), tint = iconFg)
            }
        },
        headlineContent = { Text(title, style = MaterialTheme.typography.titleMedium) },
        supportingContent = { Text(subtitle, maxLines = 1) },
        trailingContent = {
            Icon(Icons.Rounded.ChevronRight, null, tint = MaterialTheme.colorScheme.onSurfaceVariant)
        },
        colors = transparentItem(),
        modifier = Modifier
            .padding(horizontal = 4.dp)
            .clip(RoundedCornerShape(22.dp))
            .clickable(onClick = onClick)
    )
}

@Composable
private fun SettingsSubPage(
    title: String,
    onBack: () -> Unit,
    content: @Composable ColumnScope.() -> Unit,
) {
    Column(
        Modifier
            .fillMaxSize()
            .scrollingPage()
            .padding(horizontal = 16.dp, vertical = 12.dp),
        verticalArrangement = Arrangement.spacedBy(16.dp)
    ) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            FilledTonalIconButton(onClick = onBack) {
                Icon(Icons.AutoMirrored.Rounded.ArrowBack, "Back")
            }
            Spacer(Modifier.width(12.dp))
            Text(title, style = MaterialTheme.typography.headlineMedium, color = MaterialTheme.colorScheme.onSurface)
        }
        content()
        Spacer(Modifier.height(24.dp))
    }
}

@Composable
private fun DictationSection(activity: MainActivity) {
    val repo = activity.yap.repository
    val settings by repo.settings.collectAsState()
    val f = settings.formatting
    Section("Formatting & cleanup") {
        SwitchRow("Remove filler words", "um, uh, you know, like", f.removeFillerWords) { v ->
            repo.updateSettings { it.copy(formatting = it.formatting.copy(removeFillerWords = v)) }
        }
        SwitchRow("Fix self-corrections", "\"at 3 — no wait, 4\" becomes \"at 4\"", f.cleanSelfRepairs) { v ->
            repo.updateSettings { it.copy(formatting = it.formatting.copy(cleanSelfRepairs = v)) }
        }
        SwitchRow("Smart punctuation", null, f.smartPunctuation) { v ->
            repo.updateSettings { it.copy(formatting = it.formatting.copy(smartPunctuation = v)) }
        }
        SwitchRow("Auto-capitalize", null, f.autoCapitalize) { v ->
            repo.updateSettings { it.copy(formatting = it.formatting.copy(autoCapitalize = v)) }
        }
    }
    Section("Gestures") {
        SwitchRow("Raise to talk", "Lift the phone to your ear to dictate, lower it to finish. Works in Yap and with Yap Keyboard open", settings.raiseToTalk) { v ->
            repo.updateSettings { it.copy(raiseToTalk = v) }
        }
        SwitchRow("Flip to pause", "Turn the phone face down to pause Catch-Up, face up to resume", settings.flipToPause) { v ->
            repo.updateSettings { it.copy(flipToPause = v) }
        }
    }
    Section("Behavior") {
        SwitchRow("Copy dictations automatically", null, settings.autoCopyDictations) { v ->
            repo.updateSettings { it.copy(autoCopyDictations = v) }
        }
    }
    SpeechPrivacySection(activity)
}

/** Whether speech may ever leave the phone for anywhere but your own Mac. It takes a yes to a plain question. */
@Composable
private fun SpeechPrivacySection(activity: MainActivity) {
    val repo = activity.yap.repository
    val settings by repo.settings.collectAsState()
    var asking by remember { mutableStateOf(false) }

    Section("Speech privacy") {
        SwitchRow(
            "Allow cloud recognition",
            if (settings.allowCloudRecognition) "On: what you say may be sent to Google. Never used in password or incognito fields"
            else "Off: speech is only read on this phone, or by your paired Mac",
            settings.allowCloudRecognition
        ) { v ->
            if (v) asking = true else repo.updateSettings { it.copy(allowCloudRecognition = false) }
        }
        if (settings.allowCloudRecognition) {
            SwitchRow("Prefer on-device recognition", "Only use the cloud when this phone can't do it", settings.preferOnDeviceRecognition) { v ->
                repo.updateSettings { it.copy(preferOnDeviceRecognition = v) }
            }
        }
    }
    if (asking) {
        AlertDialog(
            onDismissRequest = { asking = false },
            icon = { Icon(Icons.Rounded.Warning, null) },
            title = { Text("Send speech to the cloud?") },
            text = {
                Text(
                    "When this phone can't recognize speech itself, Yap would use Android's default recognizer. " +
                        "It may send the audio of what you say, and of people near you during Catch-Up, to Google.\n\n" +
                        "To stay offline, download your language in On-device AI & Voices, or pair your Mac."
                )
            },
            confirmButton = {
                TextButton(onClick = {
                    repo.updateSettings { it.copy(allowCloudRecognition = true) }
                    asking = false
                }) { Text("Allow") }
            },
            dismissButton = { TextButton(onClick = { asking = false }) { Text("Keep it off") } }
        )
    }
}

@Composable
private fun VocabAndSnippetsSection(activity: MainActivity) {
    val repo = activity.yap.repository
    val settings by repo.settings.collectAsState()

    WordListSection(
        title = "Personal vocabulary",
        hint = "Teach Yap names and jargon (syncs with Mac)",
        entries = settings.activeVocabulary.map { Triple(it.id, it.spokenForm, it.replacement) },
        firstLabel = "When I say",
        secondLabel = "Write",
        onAdd = { a, b ->
            repo.updateSettings { it.copy(vocabulary = it.vocabulary + YapVocabularyEntry(spokenForm = a, replacement = b)) }
        },
        onDelete = { id ->
            repo.updateSettings { s ->
                s.copy(vocabulary = s.vocabulary.map {
                    if (it.id == id) it.copy(isDeleted = true, updatedAtSeconds = System.currentTimeMillis() / 1000.0) else it
                })
            }
        }
    )

    WordListSection(
        title = "Snippets",
        hint = "Say a trigger or tap it from the keyboard Snippets drawer",
        entries = settings.activeSnippets.map { Triple(it.id, it.trigger, it.expansion) },
        firstLabel = "Trigger",
        secondLabel = "Expands to",
        onAdd = { a, b ->
            repo.updateSettings { it.copy(snippets = it.snippets + YapSnippet(trigger = a, expansion = b)) }
        },
        onDelete = { id ->
            repo.updateSettings { s ->
                s.copy(snippets = s.snippets.map {
                    if (it.id == id) it.copy(isDeleted = true, updatedAtSeconds = System.currentTimeMillis() / 1000.0) else it
                })
            }
        }
    )
}

@Composable
private fun WidgetsSection(activity: MainActivity) {
    Section("Home screen & shade") {
        ActionRow("Quick Dictate pill", "One tap from your home screen", "Add") {
            pinWidget(activity, YapQuickDictateWidgetReceiver::class.java)
        }
        ActionRow("Voice & Catch-Up dashboard", "Words today, last dictation, Ambient toggle & Catch-Up", "Add") {
            pinWidget(activity, YapDashboardWidgetReceiver::class.java)
        }
        if (Build.VERSION.SDK_INT >= 33) {
            ActionRow("Quick Settings tile", "Dictate from the notification shade", "Add") {
                val sbm = activity.getSystemService(StatusBarManager::class.java)
                sbm.requestAddTileService(
                    ComponentName(activity, YapQuickTileService::class.java),
                    activity.getString(R.string.tile_dictate_label),
                    AndroidIcon.createWithResource(activity, R.drawable.ic_yap_mic),
                    activity.mainExecutor
                ) {}
            }
        }
    }
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun AiSection(activity: MainActivity, resumeTick: Int) {
    val app = activity.yap
    val repo = app.repository
    val settings by repo.settings.collectAsState()
    val nano by YapNano.status.collectAsState()
    val speech by YapSpeechSupport.state.collectAsState()
    LaunchedEffect(resumeTick) { YapNano.refresh(app) }

    Section("On-device AI") {
        ListItem(
            headlineContent = { Text("Gemini Nano") },
            supportingContent = {
                Column {
                    Text(
                        when (val n = nano) {
                            NanoStatus.Checking -> "Checking AICore…"
                            NanoStatus.Ready -> "Ready · polishes dictation, rewrites tone, writes Catch-Up summaries"
                            NanoStatus.Downloadable -> "Available for this Pixel — download once, then it runs offline"
                            is NanoStatus.Downloading -> if (n.totalBytes > 0)
                                "Downloading ${(n.fraction * 100).toInt()}% of ${n.totalBytes / 1_000_000} MB"
                            else "Downloading…"
                            is NanoStatus.Unavailable -> n.reason
                        }
                    )
                    (nano as? NanoStatus.Downloading)?.let { d ->
                        Spacer(Modifier.height(8.dp))
                        if (d.totalBytes > 0) LinearWavyProgressIndicator(progress = { d.fraction }, modifier = Modifier.fillMaxWidth())
                        else LinearWavyProgressIndicator(modifier = Modifier.fillMaxWidth())
                    }
                }
            },
            trailingContent = {
                if (nano == NanoStatus.Downloadable) {
                    FilledTonalButton(onClick = { YapNano.download(app, app.scope) }, shapes = ButtonDefaults.shapes()) { Text("Get") }
                }
            },
            colors = transparentItem()
        )
        SwitchRow("Polish dictations", "Fixes grammar and misheard words after you speak", settings.aiPolishDictations) { v ->
            repo.updateSettings { it.copy(aiPolishDictations = v) }
        }
        SwitchRow("AI Catch-Up", "Summaries with decisions, actions and open questions", settings.aiCatchUp) { v ->
            repo.updateSettings { it.copy(aiCatchUp = v) }
        }
        ListItem(
            headlineContent = { Text("Offline speech") },
            supportingContent = {
                Text(
                    when (val sp = speech) {
                        OfflineSpeech.Unknown -> "Tap Check to see if your language works offline"
                        is OfflineSpeech.Installed -> "${sp.language} installed · dictation works with no network"
                        is OfflineSpeech.Downloading -> "Downloading ${sp.language}" + (sp.percent?.let { " · $it%" } ?: "")
                        is OfflineSpeech.Downloadable -> "${sp.language} isn't downloaded yet"
                        is OfflineSpeech.Unsupported -> sp.reason
                    }
                )
            },
            trailingContent = {
                if (speech is OfflineSpeech.Downloadable) {
                    FilledTonalButton(onClick = { YapSpeechSupport.download(activity) }, shapes = ButtonDefaults.shapes()) { Text("Get") }
                } else {
                    TextButton(onClick = { YapSpeechSupport.check(activity) }) { Text("Check") }
                }
            },
            colors = transparentItem()
        )
    }
}

@Composable
private fun VoicesSection() {
    val voices by YapSpeakers.profiles.collectAsState()
    Section("Voices Yap knows") {
        Text(
            if (voices.isEmpty()) "Name a speaker in Catch-Up and Yap will recognise their voice on-device from then on."
            else "Recognised automatically in Catch-Up. Voice prints never leave your phone.",
            style = MaterialTheme.typography.bodyMedium,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
            modifier = Modifier.padding(horizontal = 20.dp, vertical = 4.dp)
        )
        voices.forEach { v ->
            ListItem(
                headlineContent = { Text(v.name) },
                supportingContent = { Text("Learned from ${v.samples} utterance${if (v.samples == 1) "" else "s"}") },
                trailingContent = { IconButton(onClick = { YapSpeakers.forget(v.id) }) { Icon(Icons.Rounded.Close, "Forget voice") } },
                colors = transparentItem()
            )
        }
        Spacer(Modifier.height(8.dp))
    }
}

private fun pinWidget(activity: MainActivity, receiver: Class<*>) {
    val mgr = AppWidgetManager.getInstance(activity)
    if (mgr.isRequestPinAppWidgetSupported) {
        mgr.requestPinAppWidget(ComponentName(activity, receiver), null, null)
    } else {
        activity.yap.emit("Long-press your home screen → Widgets → Yap")
    }
}

@Composable
private fun Section(title: String, content: @Composable ColumnScope.() -> Unit) {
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
private fun transparentItem() = ListItemDefaults.colors(containerColor = Color.Transparent)

@Composable
private fun SwitchRow(title: String, subtitle: String?, checked: Boolean, onChange: (Boolean) -> Unit) {
    ListItem(
        headlineContent = { Text(title) },
        supportingContent = subtitle?.let { { Text(it) } },
        trailingContent = { Switch(checked = checked, onCheckedChange = onChange) },
        colors = transparentItem(),
        modifier = Modifier.clip(RoundedCornerShape(20.dp))
    )
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun ActionRow(title: String, subtitle: String, action: String, onClick: () -> Unit) {
    ListItem(
        headlineContent = { Text(title) },
        supportingContent = { Text(subtitle) },
        trailingContent = { FilledTonalButton(onClick = onClick, shapes = ButtonDefaults.shapes()) { Text(action) } },
        colors = transparentItem()
    )
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun MacSection(activity: MainActivity) {
    val app = activity.yap
    val repo = app.repository
    val sync by repo.syncState.collectAsState()
    val settings by repo.settings.collectAsState()
    val discovered by app.syncClient.discovered.collectAsState()
    val discoveryStatus by app.syncClient.discoveryStatus.collectAsState()
    val activityState by app.syncClient.activity.collectAsState()
    val scope = rememberCoroutineScope()
    var host by remember { mutableStateOf(settings.macCompanionHost) }
    var pin by remember { mutableStateOf("") }
    var busy by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    var blocked by remember { mutableStateOf(false) }

    // Android 17 needs your OK before an app may talk to anything on your Wi-Fi.
    suspend fun allowed(): Boolean {
        val ok = activity.ensureLocalNetwork()
        blocked = !ok
        if (!ok) error = "Yap can't reach your Mac until you allow access to nearby devices."
        return ok
    }

    DisposableEffect(Unit) {
        onDispose { app.syncClient.stopDiscovery() }
    }

    Section("Mac connection") {
        if (sync.isPaired) {
            ListItem(
                leadingContent = {
                    Box(
                        Modifier.size(40.dp).clip(RoundedCornerShape(14.dp)).background(MaterialTheme.colorScheme.tertiaryContainer),
                        contentAlignment = Alignment.Center
                    ) { Icon(Icons.Rounded.Laptop, null, tint = MaterialTheme.colorScheme.onTertiaryContainer) }
                },
                headlineContent = { Text(sync.macName ?: "Mac") },
                supportingContent = {
                    Text(
                        when (val a = activityState) {
                            SyncActivity.Syncing -> "Syncing…"
                            is SyncActivity.Failed -> a.message
                            SyncActivity.Idle -> (sync.lastSyncedAtSeconds?.let {
                                "Synced ${relativeTime((it * 1000).toLong())} · ${sync.endpointDisplay}"
                            } ?: sync.endpointDisplay) +
                                if (sync.isSealed) "\nEnd-to-end encrypted" else "\nNot encrypted: that needs a newer Yap on your Mac"
                        }
                    )
                },
                colors = transparentItem()
            )
            SwitchRow("Dictate with your Mac", "When it's in reach, its speech model writes what you say. Otherwise this phone does", settings.macDictation) { v ->
                repo.updateSettings { it.copy(macDictation = v) }
            }
            SwitchRow("Auto-paste on Mac", "Dictations appear where your Mac cursor is", settings.autoPasteToMacEnabled) { v ->
                repo.updateSettings { it.copy(autoPasteToMacEnabled = v) }
            }
            SwitchRow("Sync automatically", "History, vocabulary and snippets", settings.autoSyncEnabled) { v ->
                repo.updateSettings { it.copy(autoSyncEnabled = v) }
            }
            Row(Modifier.padding(horizontal = 16.dp, vertical = 8.dp), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                Button(
                    onClick = { scope.launch { if (allowed()) app.syncClient.syncNow() } },
                    enabled = activityState != SyncActivity.Syncing,
                    shapes = ButtonDefaults.shapes()
                ) { Text("Sync now") }
                if (activityState is SyncActivity.Failed) {
                    FilledTonalButton(
                        onClick = {
                            scope.launch {
                                if (allowed() && !app.syncClient.findPairedMacAgain()) app.emit("Couldn't find ${sync.macName ?: "your Mac"} on this Wi-Fi")
                            }
                        },
                        shapes = ButtonDefaults.shapes()
                    ) { Text("Find it again") }
                }
                OutlinedButton(onClick = { app.syncClient.unpair() }, shapes = ButtonDefaults.shapes()) { Text("Unpair") }
            }
        } else {
            PairingWarning()
            Text(
                "On your Mac, open Yap → Settings → iPhone Sync, turn it ON, and click Pair iPhone to show a 6-digit PIN. Android uses the same protocol.",
                style = MaterialTheme.typography.bodyMedium,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
                modifier = Modifier.padding(horizontal = 20.dp, vertical = 4.dp)
            )
            Row(
                Modifier.padding(horizontal = 16.dp, vertical = 6.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp)
            ) {
                FilledTonalButton(
                    onClick = {
                        error = null
                        scope.launch {
                            if (allowed()) app.syncClient.scanWifiForMacs().singleOrNull()?.let { host = "${it.host}:${it.port}" }
                        }
                    },
                    enabled = discoveryStatus != DiscoveryStatus.Scanning,
                    shapes = ButtonDefaults.shapes(),
                ) {
                    Text(if (discoveryStatus == DiscoveryStatus.Scanning) "Scanning Wi-Fi…" else "Scan Wi-Fi for Mac")
                }
            }
            if (discoveryStatus == DiscoveryStatus.Scanning) {
                LinearWavyProgressIndicator(
                    modifier = Modifier.fillMaxWidth().padding(horizontal = 20.dp, vertical = 4.dp)
                )
            }
            when (val ds = discoveryStatus) {
                DiscoveryStatus.FinishedEmpty -> Text(
                    "No Mac found on this Wi-Fi. Make sure iPhone Sync is turned ON in Yap on your Mac, or enter your Mac's IP below.",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    modifier = Modifier.padding(horizontal = 20.dp, vertical = 4.dp)
                )
                is DiscoveryStatus.Error -> Text(
                    ds.message,
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.error,
                    modifier = Modifier.padding(horizontal = 20.dp, vertical = 4.dp)
                )
                else -> Unit
            }
            discovered.forEach { mac ->
                val statusTag = when (mac.pairingActive) {
                    true -> " · Pairing active"
                    false -> " · Click Pair on Mac"
                    null -> ""
                }
                ListItem(
                    leadingContent = {
                        Box(
                            Modifier.size(36.dp).clip(RoundedCornerShape(12.dp)).background(MaterialTheme.colorScheme.primaryContainer),
                            contentAlignment = Alignment.Center
                        ) { Icon(Icons.Rounded.Laptop, null, Modifier.size(18.dp), tint = MaterialTheme.colorScheme.onPrimaryContainer) }
                    },
                    headlineContent = { Text(mac.serviceName) },
                    supportingContent = { Text("${mac.host}:${mac.port}$statusTag") },
                    trailingContent = {
                        FilledTonalButton(
                            onClick = {
                                host = "${mac.host}:${mac.port}"
                                error = null
                            },
                            shapes = ButtonDefaults.shapes()
                        ) { Text("Select") }
                    },
                    colors = transparentItem()
                )
            }
            Column(Modifier.padding(horizontal = 16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                OutlinedTextField(
                    value = host,
                    onValueChange = { host = it },
                    label = { Text("Mac address (LAN or Tailscale)") },
                    singleLine = true,
                    shape = RoundedCornerShape(20.dp),
                    modifier = Modifier.fillMaxWidth()
                )
                OutlinedTextField(
                    value = pin,
                    onValueChange = { pin = it.filter(Char::isDigit).take(6) },
                    label = { Text("6-digit PIN") },
                    singleLine = true,
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.NumberPassword),
                    shape = RoundedCornerShape(20.dp),
                    modifier = Modifier.fillMaxWidth()
                )
                error?.let { Text(it, color = MaterialTheme.colorScheme.error, style = MaterialTheme.typography.bodySmall) }
                if (blocked) {
                    TextButton(onClick = { activity.openAppSettings() }) { Text("Open permission settings") }
                }
                Button(
                    onClick = {
                        val parsed = app.syncClient.parseHostAndPort(host)
                        if (parsed == null) {
                            error = "Enter your Mac's IP or hostname"
                            return@Button
                        }
                        busy = true
                        error = null
                        repo.updateSettings { it.copy(macCompanionHost = host) }
                        scope.launch {
                            if (!allowed()) {
                                busy = false
                                return@launch
                            }
                            app.syncClient.pair(parsed.first, parsed.second, pin)
                                .onSuccess {
                                    app.emit("Paired with ${it.macName}")
                                    app.syncClient.syncNow(full = true)
                                }
                                .onFailure { error = it.message ?: "Pairing failed" }
                            busy = false
                        }
                    },
                    enabled = !busy && pin.length == 6 && host.isNotBlank(),
                    shapes = ButtonDefaults.shapes(),
                    modifier = Modifier.padding(bottom = 12.dp)
                ) { Text(if (busy) "Pairing…" else "Pair") }
            }
        }
    }
}

/** Pairing happens before there's a key to encrypt with, so it's only as private as the network. */
@Composable
private fun PairingWarning() {
    val colors = MaterialTheme.colorScheme
    Surface(
        shape = RoundedCornerShape(22.dp),
        color = colors.errorContainer,
        contentColor = colors.onErrorContainer,
        modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 8.dp)
    ) {
        Row(Modifier.padding(16.dp), horizontalArrangement = Arrangement.spacedBy(12.dp)) {
            Icon(Icons.Rounded.Warning, null, Modifier.size(22.dp))
            Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                Text("Pair only on a network you trust", style = MaterialTheme.typography.titleSmall)
                Text(
                    "Pairing itself isn't encrypted: the PIN and this phone's new key cross the network once, and anyone listening could take them. " +
                        "Use your home Wi-Fi, your own hotspot or Tailscale, never public Wi-Fi. " +
                        "Once paired, everything is end-to-end encrypted, as long as Yap on your Mac is up to date.",
                    style = MaterialTheme.typography.bodySmall
                )
            }
        }
    }
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun WordListSection(
    title: String,
    hint: String,
    entries: List<Triple<String, String, String>>,
    firstLabel: String,
    secondLabel: String,
    onAdd: (String, String) -> Unit,
    onDelete: (String) -> Unit,
) {
    var adding by remember { mutableStateOf(false) }
    Section(title) {
        Text(
            hint,
            style = MaterialTheme.typography.bodyMedium,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
            modifier = Modifier.padding(horizontal = 20.dp)
        )
        entries.forEach { (id, a, b) ->
            ListItem(
                headlineContent = { Text(a) },
                supportingContent = { Text("→ $b", maxLines = 2) },
                trailingContent = {
                    IconButton(onClick = { onDelete(id) }) { Icon(Icons.Rounded.Close, "Remove") }
                },
                colors = transparentItem()
            )
        }
        FilledTonalButton(
            onClick = { adding = true },
            shapes = ButtonDefaults.shapes(),
            modifier = Modifier.padding(horizontal = 16.dp, vertical = 8.dp)
        ) {
            Icon(Icons.Rounded.Add, null)
            Spacer(Modifier.size(6.dp))
            Text("Add")
        }
    }
    if (adding) {
        var a by remember { mutableStateOf("") }
        var b by remember { mutableStateOf("") }
        AlertDialog(
            onDismissRequest = { adding = false },
            title = { Text(title) },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    OutlinedTextField(a, { a = it }, label = { Text(firstLabel) }, singleLine = true)
                    OutlinedTextField(b, { b = it }, label = { Text(secondLabel) })
                }
            },
            confirmButton = {
                TextButton(
                    onClick = {
                        onAdd(a.trim(), b.trim())
                        adding = false
                    },
                    enabled = a.isNotBlank() && b.isNotBlank()
                ) { Text("Save") }
            },
            dismissButton = { TextButton(onClick = { adding = false }) { Text("Cancel") } }
        )
    }
}
