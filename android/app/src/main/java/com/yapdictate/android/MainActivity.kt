package com.yapdictate.android

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Bundle
import android.provider.Settings
import android.view.inputmethod.InputMethodManager
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.SystemBarStyle
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.core.animateDpAsState
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.spring
import androidx.compose.animation.core.tween
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.slideInHorizontally
import androidx.compose.animation.slideOutHorizontally
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.asPaddingValues
import androidx.compose.foundation.layout.calculateEndPadding
import androidx.compose.foundation.layout.calculateStartPadding
import androidx.compose.foundation.layout.displayCutout
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.ime
import androidx.compose.foundation.layout.isImeVisible
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.systemBars
import androidx.compose.foundation.layout.union
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.StickyNote2
import androidx.compose.material.icons.automirrored.rounded.StickyNote2
import androidx.compose.material.icons.outlined.AutoAwesome
import androidx.compose.material.icons.outlined.History
import androidx.compose.material.icons.outlined.Mic
import androidx.compose.material.icons.outlined.Tune
import androidx.compose.material.icons.rounded.AutoAwesome
import androidx.compose.material.icons.rounded.History
import androidx.compose.material.icons.rounded.Mic
import androidx.compose.material.icons.rounded.Tune
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.SnackbarDuration
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.Surface
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.unit.dp
import androidx.core.content.ContextCompat
import androidx.glance.action.ActionParameters
import com.yapdictate.android.speech.SpeechPolicy
import com.yapdictate.android.speech.YapSpeechEngine
import com.yapdictate.android.speech.DictationState
import com.yapdictate.android.core.LOCAL_NETWORK_PERMISSION
import com.yapdictate.android.core.YapMacCompute
import com.yapdictate.android.ui.components.DockRoom
import com.yapdictate.android.ui.components.LocalPageRoom
import com.yapdictate.android.ui.components.PageDock
import com.yapdictate.android.ui.components.rememberPageDockState
import com.yapdictate.android.ui.screens.freshNote
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import androidx.lifecycle.repeatOnLifecycle
import androidx.lifecycle.lifecycleScope
import androidx.lifecycle.Lifecycle
import com.yapdictate.android.gestures.YapGestures
import kotlinx.coroutines.CompletableDeferred
import com.yapdictate.android.ui.screens.CatchUpScreen
import com.yapdictate.android.ui.screens.DictateScreen
import com.yapdictate.android.ui.screens.HistoryScreen
import com.yapdictate.android.ui.screens.NotesScreen
import com.yapdictate.android.ui.screens.SettingsScreen
import com.yapdictate.android.ui.theme.YapTheme
import com.yapdictate.android.ui.theme.isDark

enum class YapTab(val label: String, val icon: ImageVector, val selectedIcon: ImageVector) {
    Dictate("Yap", Icons.Outlined.Mic, Icons.Rounded.Mic),
    Notes("Notes", Icons.AutoMirrored.Outlined.StickyNote2, Icons.AutoMirrored.Rounded.StickyNote2),
    History("History", Icons.Outlined.History, Icons.Rounded.History),
    CatchUp("Catch-Up", Icons.Outlined.AutoAwesome, Icons.Rounded.AutoAwesome),
    Settings("Settings", Icons.Outlined.Tune, Icons.Rounded.Tune),
}

/** Snapshot of the one-time setup steps, refreshed every time the app resumes. */
data class SetupStatus(
    val micGranted: Boolean,
    val keyboardEnabled: Boolean,
    val keyboardSelected: Boolean,
) {
    val complete: Boolean get() = micGranted && keyboardEnabled
}

class MainActivity : ComponentActivity() {

    companion object {
        val TabKey = ActionParameters.Key<String>("yap.tab")
        const val TAB_CATCH_UP = "catchup"
        const val EXTRA_REQUEST_MIC = "yap.requestMic"
        const val EXTRA_NOTE = "yap.note"
        const val EXTRA_CAPTURE_REFUSED = "yap.captureRefused"
    }

    lateinit var engine: YapSpeechEngine
        private set

    private var tab by mutableStateOf(YapTab.Dictate)
    private var setup by mutableStateOf(SetupStatus(false, false, false))
    private var resumeTick by mutableIntStateOf(0)

    private val micPermission = registerForActivityResult(ActivityResultContracts.RequestPermission()) {
        refreshSetup()
    }
    private val notificationPermission = registerForActivityResult(ActivityResultContracts.RequestPermission()) {}

    override fun onCreate(savedInstanceState: Bundle?) {
        enableEdgeToEdge()
        super.onCreate(savedInstanceState)
        engine = YapSpeechEngine(this, policy = { SpeechPolicy.of(yap.repository.settings.value) }, tag = "app", mac = yap.macCompute)
        // Turned round, it's the same intent as before: already dealt with.
        if (savedInstanceState == null) handleIntent(intent)
        lifecycleScope.launch {
            repeatOnLifecycle(Lifecycle.State.RESUMED) {
                while (true) {
                    yap.macCompute.check()
                    delay(YapMacCompute.KEEP_FRESH_MS)
                }
            }
        }

        setContent {
            val settings by yap.repository.settings.collectAsState()
            YapTheme(settings.look) {
                val dark = settings.look.isDark()
                val backdrop = MaterialTheme.colorScheme.surface
                // Status and navigation icons follow Yap's brightness, not just the system's.
                LaunchedEffect(dark, backdrop) {
                    val style = if (dark) SystemBarStyle.dark(android.graphics.Color.TRANSPARENT)
                    else SystemBarStyle.light(android.graphics.Color.TRANSPARENT, android.graphics.Color.TRANSPARENT)
                    enableEdgeToEdge(style, style)
                    window.setBackgroundDrawable(android.graphics.drawable.ColorDrawable(backdrop.toArgb()))
                }
                YapRoot(
                    tab = tab,
                    onTab = {
                        if (it != tab) yap.haptics.lightClick()
                        tab = it
                    },
                    setup = setup,
                    resumeTick = resumeTick,
                    activity = this
                )
            }
        }
    }

    /** Turning the phone keeps you where you were. */
    override fun onSaveInstanceState(outState: Bundle) {
        super.onSaveInstanceState(outState)
        outState.putString("tab", tab.name)
        outState.putString("note", openNote)
    }

    override fun onRestoreInstanceState(savedInstanceState: Bundle) {
        super.onRestoreInstanceState(savedInstanceState)
        savedInstanceState.getString("tab")?.let { name -> tab = YapTab.entries.firstOrNull { it.name == name } ?: tab }
        openNote = savedInstanceState.getString("note")
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        handleIntent(intent)
    }

    /** Raise to talk while Yap is open: dictate on the Yap tab, finish when lowered. */
    private val gestures = object : YapGestures.Target {
        override fun onRaised(): Boolean {
            if (!setup.micGranted || engine.isActive) return false
            tab = YapTab.Dictate
            yap.haptics.startListening()
            engine.reset()
            engine.start()
            return true
        }
        override fun onLowered(heardNothing: Boolean) { if (heardNothing) engine.cancel() else engine.stop() }
        override fun heardAnything(): Boolean = (engine.state.value as? DictationState.Listening)?.text?.isNotBlank() ?: true
        override fun onFaceDown() { if (engine.isActive) engine.stop() }
    }

    private var pendingPermissions: CompletableDeferred<Boolean>? = null
    private val permissionRequest = registerForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) { result ->
        pendingPermissions?.complete(result.values.all { it })
    }

    /** Ask for whatever is missing from [permissions]; true once they're all granted. */
    suspend fun ensurePermissions(permissions: List<String>): Boolean {
        val missing = permissions.filter { ContextCompat.checkSelfPermission(this, it) != PackageManager.PERMISSION_GRANTED }
        if (missing.isEmpty()) return true
        val answer = CompletableDeferred<Boolean>()
        pendingPermissions = answer
        permissionRequest.launch(missing.toTypedArray())
        return answer.await()
    }

    suspend fun ensureLocalNetwork(): Boolean =
        android.os.Build.VERSION.SDK_INT < 37 || ensurePermissions(listOf(LOCAL_NETWORK_PERMISSION))

    fun openAppSettings() {
        startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, android.net.Uri.fromParts("package", packageName, null)))
    }

    override fun onPause() {
        yap.gestures.detach(gestures)
        super.onPause()
    }

    override fun onResume() {
        super.onResume()
        yap.gestures.attach(gestures, YapGestures.PRIORITY_APP)
        refreshSetup()
        resumeTick++
    }

    override fun onStop() {
        super.onStop()
        if (engine.isActive) engine.stop()
    }

    override fun onDestroy() {
        engine.destroy()
        super.onDestroy()
    }

    /** The note on screen in the Notes tab, or none for all of them. */
    var openNote by mutableStateOf<String?>(null)

    /** Something to say as soon as there's a screen to say it on. */
    var notice by mutableStateOf<String?>(null)

    private fun handleIntent(intent: Intent?) {
        if (intent?.getStringExtra(TabKey.name) == TAB_CATCH_UP) tab = YapTab.CatchUp
        if (intent?.data?.host == "catchup") tab = YapTab.CatchUp
        intent?.getStringExtra(EXTRA_NOTE)?.let {
            tab = YapTab.Notes
            openNote = it
        }
        if (intent?.getBooleanExtra(EXTRA_REQUEST_MIC, false) == true) requestMic()
        if (intent?.getBooleanExtra(EXTRA_CAPTURE_REFUSED, false) == true) {
            notice = "Android only allows the microphone while Yap is on screen. Tap Start listening."
        }
    }

    fun refreshSetup() {
        val imm = getSystemService(InputMethodManager::class.java)
        val enabled = imm.enabledInputMethodList.any { it.packageName == packageName }
        val current = Settings.Secure.getString(contentResolver, Settings.Secure.DEFAULT_INPUT_METHOD).orEmpty()
        setup = SetupStatus(
            micGranted = ContextCompat.checkSelfPermission(this, Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED,
            keyboardEnabled = enabled,
            keyboardSelected = current.startsWith("$packageName/"),
        )
    }

    fun requestMic() = micPermission.launch(Manifest.permission.RECORD_AUDIO)

    fun requestNotifications() {
        if (android.os.Build.VERSION.SDK_INT >= 33 &&
            ContextCompat.checkSelfPermission(this, Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        ) {
            notificationPermission.launch(Manifest.permission.POST_NOTIFICATIONS)
        }
    }

    fun openKeyboardSettings() {
        startActivity(Intent(Settings.ACTION_INPUT_METHOD_SETTINGS))
    }

    fun showKeyboardPicker() {
        getSystemService(InputMethodManager::class.java).showInputMethodPicker()
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun YapRoot(
    tab: YapTab,
    onTab: (YapTab) -> Unit,
    setup: SetupStatus,
    resumeTick: Int,
    activity: MainActivity,
) {
    val snackbar = remember { SnackbarHostState() }
    LaunchedEffect(Unit) {
        activity.yap.events.collect { snackbar.showSnackbar(it) }
    }
    LaunchedEffect(activity.notice) {
        val notice = activity.notice ?: return@LaunchedEffect
        snackbar.showSnackbar(notice, duration = SnackbarDuration.Long)
        activity.notice = null
    }

    val colors = MaterialTheme.colorScheme
    val dock = rememberPageDockState()
    val typing = WindowInsets.isImeVisible
    // A note has the whole screen to itself.
    val inNote = tab == YapTab.Notes && activity.openNote != null
    val docked = !inNote && !typing
    LaunchedEffect(tab) { dock.folded = false }

    val edges = WindowInsets.systemBars.union(WindowInsets.displayCutout).asPaddingValues()
    val way = LocalLayoutDirection.current
    val room = PaddingValues(
        start = edges.calculateStartPadding(way), end = edges.calculateEndPadding(way), top = edges.calculateTopPadding(),
        bottom = if (typing) 12.dp else edges.calculateBottomPadding() + DockRoom
    )

    Surface(color = colors.surface, contentColor = colors.onSurface) {
        Box(Modifier.fillMaxSize().nestedScroll(dock.scrolls)) {
            CompositionLocalProvider(LocalPageRoom provides room) {
                AnimatedContent(
                    targetState = tab,
                    transitionSpec = {
                        // The way you went along the dock.
                        val on = if (targetState > initialState) 1 else -1
                        (fadeIn(tween(170)) + slideInHorizontally(spring(dampingRatio = 0.86f, stiffness = 520f)) { on * it / 9 })
                            .togetherWith(fadeOut(tween(80)) + slideOutHorizontally(tween(120)) { -on * it / 16 })
                    },
                    label = "tab"
                ) { t ->
                    when (t) {
                        YapTab.Dictate -> DictateScreen(activity, setup, onOpenHistory = { onTab(YapTab.History) })
                        YapTab.Notes -> NotesScreen(activity, snackbar, activity.openNote, onOpen = { activity.openNote = it })
                        YapTab.History -> HistoryScreen(activity, snackbar)
                        YapTab.CatchUp -> CatchUpScreen(activity)
                        YapTab.Settings -> SettingsScreen(activity, setup, resumeTick)
                    }
                }
            }

            // Off at once for a note, and back only when it's out of the way again.
            val shade = if (inNote) tween<Float>(90) else tween(220, delayMillis = 280)
            // What scrolls up behind the clock thins out, so the time stays readable.
            val veil by animateFloatAsState(if (inNote) 0f else 1f, shade, label = "veil")
            Box(
                Modifier.fillMaxWidth().height(edges.calculateTopPadding() + 8.dp).graphicsLayer { alpha = veil }
                    .background(Brush.verticalGradient(0f to colors.surface.copy(alpha = 0.94f), 0.55f to colors.surface.copy(alpha = 0.75f), 1f to colors.surface.copy(alpha = 0f)))
            )

            val under by animateFloatAsState(if (docked && !dock.folded) 1f else 0f, shade, label = "under")
            Box(
                Modifier.align(Alignment.BottomCenter).fillMaxWidth().height(edges.calculateBottomPadding() + DockRoom + 12.dp).graphicsLayer { alpha = under }
                    .background(Brush.verticalGradient(0f to colors.surface.copy(alpha = 0f), 0.5f to colors.surface.copy(alpha = 0.7f), 1f to colors.surface.copy(alpha = 0.94f)))
            )

            val clear by animateDpAsState(if (docked) DockRoom else if (inNote) 60.dp else 8.dp, label = "clear")
            SnackbarHost(
                snackbar,
                Modifier.align(Alignment.BottomCenter).windowInsetsPadding(WindowInsets.ime.union(WindowInsets.navigationBars)).padding(bottom = clear)
            )
            PageDock(
                tab, onTab, dock, visible = docked, haptics = activity.yap.haptics,
                onNewNote = {
                    activity.yap.haptics.lightClick()
                    activity.openNote = freshNote(activity.yap.notes)
                },
                modifier = Modifier.align(Alignment.BottomCenter).padding(bottom = edges.calculateBottomPadding() + 6.dp)
            )
        }
    }
}
