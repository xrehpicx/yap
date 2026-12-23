package com.yapdictate.android.widget

import android.content.Context
import android.os.Build
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.ui.unit.DpSize
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.glance.ColorFilter
import androidx.glance.GlanceId
import androidx.glance.GlanceModifier
import androidx.glance.GlanceTheme
import androidx.glance.Image
import androidx.glance.ImageProvider
import androidx.glance.LocalContext
import androidx.glance.LocalSize
import androidx.glance.material3.ColorProviders
import androidx.glance.action.ActionParameters
import androidx.glance.action.actionParametersOf
import androidx.glance.action.actionStartActivity
import androidx.glance.action.clickable
import androidx.glance.appwidget.GlanceAppWidget
import androidx.glance.appwidget.GlanceAppWidgetReceiver
import androidx.glance.appwidget.SizeMode
import androidx.glance.appwidget.action.ActionCallback
import androidx.glance.appwidget.action.actionRunCallback
import androidx.glance.appwidget.cornerRadius
import androidx.glance.appwidget.provideContent
import androidx.glance.appwidget.updateAll
import androidx.glance.background
import androidx.glance.layout.Alignment
import androidx.glance.layout.Box
import androidx.glance.layout.Column
import androidx.glance.layout.Row
import androidx.glance.layout.Spacer
import androidx.glance.layout.fillMaxHeight
import androidx.glance.layout.fillMaxSize
import androidx.glance.layout.fillMaxWidth
import androidx.glance.layout.height
import androidx.glance.layout.padding
import androidx.glance.layout.size
import androidx.glance.layout.width
import androidx.glance.text.FontWeight
import androidx.glance.text.Text
import androidx.glance.text.TextStyle
import com.yapdictate.android.MainActivity
import com.yapdictate.android.QuickDictateActivity
import com.yapdictate.android.R
import com.yapdictate.android.core.YapCatchUpWindow
import com.yapdictate.android.core.YapDictationItem
import com.yapdictate.android.core.YapBrightness
import com.yapdictate.android.core.YapLook
import com.yapdictate.android.core.YapQuickRecapEngine
import com.yapdictate.android.core.YapThemeMode
import com.yapdictate.android.ui.theme.yapColorScheme
import com.yapdictate.android.service.YapAmbientService
import com.yapdictate.android.yap
import java.util.Calendar

object YapWidgets {
    suspend fun refresh(context: Context) {
        runCatching { YapPillWidget().updateAll(context) }
        runCatching { YapDashboardWidget().updateAll(context) }
    }

    fun wordsToday(items: List<YapDictationItem>): Int {
        val start = Calendar.getInstance().apply {
            set(Calendar.HOUR_OF_DAY, 0); set(Calendar.MINUTE, 0)
            set(Calendar.SECOND, 0); set(Calendar.MILLISECOND, 0)
        }.timeInMillis
        return items.filter { it.createdAtMillis >= start }.sumOf { it.wordCount }
    }
}

/** The same colours as the app and keyboard. Wallpaper mode keeps following the system by itself. */
@Composable
private fun YapWidgetTheme(look: YapLook, content: @Composable () -> Unit) {
    val context = LocalContext.current
    if (look == YapLook(YapThemeMode.DYNAMIC) && Build.VERSION.SDK_INT >= 31) {
        GlanceTheme(content = content)
        return
    }
    val light = yapColorScheme(context, look, dark = false)
    val dark = yapColorScheme(context, look, dark = true)
    GlanceTheme(
        colors = when (look.brightness) {
            YapBrightness.SYSTEM -> ColorProviders(light = light, dark = dark)
            YapBrightness.LIGHT -> ColorProviders(light)
            YapBrightness.DARK -> ColorProviders(dark)
        },
        content = content
    )
}

private val quickDictate get() = actionStartActivity<QuickDictateActivity>()

@Composable
private fun CookieMic(size: Int, burst: Boolean = false) {
    Box(
        modifier = GlanceModifier.size(size.dp).clickable(quickDictate),
        contentAlignment = Alignment.Center
    ) {
        Image(
            provider = ImageProvider(if (burst) R.drawable.widget_burst else R.drawable.widget_cookie),
            contentDescription = null,
            colorFilter = ColorFilter.tint(GlanceTheme.colors.primary),
            modifier = GlanceModifier.fillMaxSize()
        )
        Image(
            provider = ImageProvider(R.drawable.ic_yap_mic),
            contentDescription = "Dictate",
            colorFilter = ColorFilter.tint(GlanceTheme.colors.onPrimary),
            modifier = GlanceModifier.size((size * 0.42f).dp)
        )
    }
}

/** 4×1 pill: one tap to talk, shows what you said last. */
class YapPillWidget : GlanceAppWidget() {
    override val sizeMode = SizeMode.Responsive(
        setOf(DpSize(110.dp, 48.dp), DpSize(200.dp, 56.dp), DpSize(280.dp, 72.dp))
    )

    override suspend fun provideGlance(context: Context, id: GlanceId) {
        val repo = context.yap.repository
        provideContent {
            // Collected, not read once: a widget that's already running then follows every change.
            val history by repo.history.collectAsState()
            val settings by repo.settings.collectAsState()
            YapWidgetTheme(settings.look) {
                PillContent(history.firstOrNull(), YapWidgets.wordsToday(history), settings.trueBlack)
            }
        }
    }

    @Composable
    private fun PillContent(last: YapDictationItem?, wordsToday: Int, trueBlack: Boolean) {
        val size = LocalSize.current
        val c = GlanceTheme.colors
        val text = if (trueBlack) c.onSurface else c.onPrimaryContainer
        val compact = size.width < 180.dp
        val micSize = (size.height.value - 8f).coerceIn(40f, 64f).toInt()
        Row(
            modifier = GlanceModifier
                .fillMaxSize()
                .background(if (trueBlack) c.surface else c.primaryContainer)
                .cornerRadius(999.dp)
                .padding(horizontal = 4.dp)
                .clickable(quickDictate),
            verticalAlignment = Alignment.CenterVertically
        ) {
            CookieMic(micSize)
            if (!compact) {
                Spacer(GlanceModifier.width(10.dp))
                Column(GlanceModifier.defaultWeight()) {
                    Text(
                        text = "Tap to Yap",
                        maxLines = 1,
                        style = TextStyle(
                            color = text,
                            fontSize = 17.sp,
                            fontWeight = FontWeight.Bold
                        )
                    )
                    Text(
                        text = last?.formattedText ?: "Dictation lands on your clipboard",
                        maxLines = 1,
                        style = TextStyle(color = text, fontSize = 12.sp)
                    )
                }
                if (wordsToday > 0 && size.width >= 260.dp) {
                    Text(
                        text = "$wordsToday",
                        modifier = GlanceModifier.padding(horizontal = 14.dp),
                        style = TextStyle(
                            color = text,
                            fontSize = 22.sp,
                            fontWeight = FontWeight.Bold
                        )
                    )
                }
            }
        }
    }
}

/** 4×2 dashboard: dictate, copy your last dictation, and a live Catch-Up headline. */
class YapDashboardWidget : GlanceAppWidget() {
    override val sizeMode = SizeMode.Exact

    override suspend fun provideGlance(context: Context, id: GlanceId) {
        val repo = context.yap.repository
        provideContent {
            val history by repo.history.collectAsState()
            val settings by repo.settings.collectAsState()
            val listening by repo.isAmbientListening.collectAsState()
            val sync by repo.syncState.collectAsState()
            val turns by repo.turns.collectAsState()
            val recap = YapQuickRecapEngine.summarize(
                turns = turns,
                window = settings.defaultCatchUpWindow,
                privacyLockEnabled = settings.privacyLockEnabled
            )
            YapWidgetTheme(settings.look) {
                DashboardContent(
                    last = history.firstOrNull(),
                    wordsToday = YapWidgets.wordsToday(history),
                    dictations = history.size,
                    ambientListening = listening,
                    macPaired = sync.isPaired,
                    recapHeadline = recap.headline,
                    recapLine = recap.bullets.lastOrNull() ?: recap.timeSpanDescription,
                    window = settings.defaultCatchUpWindow
                )
            }
        }
    }

    @Composable
    private fun DashboardContent(
        last: YapDictationItem?,
        wordsToday: Int,
        dictations: Int,
        ambientListening: Boolean,
        macPaired: Boolean,
        recapHeadline: String,
        recapLine: String,
        window: YapCatchUpWindow,
    ) {
        val c = GlanceTheme.colors
        val tall = LocalSize.current.height >= 170.dp
        Column(
            modifier = GlanceModifier
                .fillMaxSize()
                .background(c.surface)
                .cornerRadius(28.dp)
                .padding(12.dp)
        ) {
            Row(GlanceModifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                CookieMic(60, burst = true)
                Spacer(GlanceModifier.width(12.dp))
                Column(GlanceModifier.defaultWeight()) {
                    Text(
                        "$wordsToday",
                        style = TextStyle(color = c.onSurface, fontSize = 28.sp, fontWeight = FontWeight.Bold)
                    )
                    Text(
                        buildString {
                            append("words today · $dictations saved")
                            if (macPaired) append(" · Mac")
                        },
                        maxLines = 1,
                        style = TextStyle(color = c.onSurfaceVariant, fontSize = 12.sp)
                    )
                }
                Box(
                    modifier = GlanceModifier
                        .size(42.dp)
                        .background(if (ambientListening) c.primary else c.secondaryContainer)
                        .cornerRadius(15.dp)
                        .clickable(actionRunCallback<ToggleAmbientAction>()),
                    contentAlignment = Alignment.Center
                ) {
                    Image(
                        ImageProvider(R.drawable.ic_yap_wave),
                        contentDescription = if (ambientListening) "Stop ambient" else "Start ambient",
                        colorFilter = ColorFilter.tint(if (ambientListening) c.onPrimary else c.onSecondaryContainer),
                        modifier = GlanceModifier.size(20.dp)
                    )
                }
                Spacer(GlanceModifier.width(6.dp))
                Box(
                    modifier = GlanceModifier
                        .size(42.dp)
                        .background(c.secondaryContainer)
                        .cornerRadius(15.dp)
                        .clickable(actionRunCallback<CopyLastDictationAction>()),
                    contentAlignment = Alignment.Center
                ) {
                    Image(
                        ImageProvider(R.drawable.ic_yap_copy),
                        contentDescription = "Copy last dictation",
                        colorFilter = ColorFilter.tint(c.onSecondaryContainer),
                        modifier = GlanceModifier.size(19.dp)
                    )
                }
            }
            Spacer(GlanceModifier.height(10.dp))
            Box(
                modifier = GlanceModifier
                    .fillMaxWidth()
                    .defaultWeight()
                    .background(c.secondaryContainer)
                    .cornerRadius(20.dp)
                    .padding(horizontal = 14.dp, vertical = 10.dp)
                    .clickable(quickDictate)
            ) {
                Text(
                    text = last?.formattedText ?: "Tap the mic and start talking. Yap cleans it up and copies it for you.",
                    maxLines = if (tall) 4 else 2,
                    style = TextStyle(color = c.onSecondaryContainer, fontSize = 14.sp)
                )
            }
            if (tall) {
                Spacer(GlanceModifier.height(8.dp))
                Row(
                    modifier = GlanceModifier
                        .fillMaxWidth()
                        .background(c.tertiaryContainer)
                        .cornerRadius(20.dp)
                        .padding(horizontal = 14.dp, vertical = 8.dp)
                        .clickable(
                            actionStartActivity<MainActivity>(
                                actionParametersOf(MainActivity.TabKey to MainActivity.TAB_CATCH_UP)
                            )
                        ),
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Text(
                        window.shortLabel,
                        style = TextStyle(color = c.onTertiaryContainer, fontSize = 18.sp, fontWeight = FontWeight.Bold)
                    )
                    Spacer(GlanceModifier.width(10.dp))
                    Column(GlanceModifier.defaultWeight()) {
                        Text(
                            recapHeadline, maxLines = 1,
                            style = TextStyle(color = c.onTertiaryContainer, fontSize = 13.sp, fontWeight = FontWeight.Medium)
                        )
                        Text(
                            recapLine, maxLines = 1,
                            style = TextStyle(color = c.onTertiaryContainer, fontSize = 12.sp)
                        )
                    }
                }
            }
        }
    }
}

class CopyLastDictationAction : ActionCallback {
    override suspend fun onAction(context: Context, glanceId: GlanceId, parameters: ActionParameters) {
        val app = context.yap
        val last = app.repository.history.value.firstOrNull() ?: return
        app.copyToClipboard(last.formattedText)
        app.haptics.lightClick()
    }
}

class ToggleAmbientAction : ActionCallback {
    override suspend fun onAction(context: Context, glanceId: GlanceId, parameters: ActionParameters) {
        val app = context.yap
        if (app.repository.isAmbientListening.value) {
            YapAmbientService.stop(context)
        } else if (!app.repository.settings.value.privacyLockEnabled) {
            YapAmbientService.start(context, meeting = false)
        }
        app.haptics.lightClick()
        YapWidgets.refresh(context)
    }
}

class YapQuickDictateWidgetReceiver : GlanceAppWidgetReceiver() {
    override val glanceAppWidget: GlanceAppWidget = YapPillWidget()
}

class YapDashboardWidgetReceiver : GlanceAppWidgetReceiver() {
    override val glanceAppWidget: GlanceAppWidget = YapDashboardWidget()
}
