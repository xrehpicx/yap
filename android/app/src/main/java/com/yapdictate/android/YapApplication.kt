package com.yapdictate.android

import android.app.Application
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.os.Build
import android.os.PersistableBundle
import android.content.ClipDescription
import com.yapdictate.android.core.YapDictationItem
import com.yapdictate.android.core.YapDictationSource
import com.yapdictate.android.core.YapMacCompute
import com.yapdictate.android.core.YapMacSyncClient
import com.yapdictate.android.core.YapNotes
import com.yapdictate.android.core.YapRepository
import com.yapdictate.android.ai.NanoStatus
import com.yapdictate.android.ai.RewriteStyle
import com.yapdictate.android.ai.YapNano
import com.yapdictate.android.speech.YapSpeechSupport
import com.yapdictate.android.speech.YapMic
import com.yapdictate.android.gestures.YapGestures
import com.yapdictate.android.meeting.YapMeetingLink
import com.yapdictate.android.speech.YapSpeakers
import com.yapdictate.android.speech.DictationState
import com.yapdictate.android.ime.YapClipboardMonitor
import com.yapdictate.android.ime.YapKeyReachability
import com.yapdictate.android.service.YapHaptic
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.drop
import kotlinx.coroutines.flow.map
import com.yapdictate.android.service.YapHaptics
import com.yapdictate.android.service.YapTtsSpeaker
import com.yapdictate.android.widget.YapWidgets
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.launch

class YapApplication : Application() {
    lateinit var repository: YapRepository
        private set
    lateinit var syncClient: YapMacSyncClient
        private set
    lateinit var macCompute: YapMacCompute
        private set
    lateinit var notes: YapNotes
        private set
    lateinit var haptics: YapHaptics
        private set
    lateinit var tts: YapTtsSpeaker
        private set
    lateinit var clipboard: YapClipboardMonitor
        private set

    lateinit var gestures: YapGestures
        private set
    lateinit var meetingLink: YapMeetingLink
        private set

    val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)

    private val _events = MutableSharedFlow<String>(extraBufferCapacity = 8)
    /** Short user-facing status messages ("Pasted on Mac", …) for snackbars. */
    val events: SharedFlow<String> = _events.asSharedFlow()

    override fun onCreate() {
        super.onCreate()
        repository = YapRepository(this)
        syncClient = YapMacSyncClient(this, repository)
        macCompute = YapMacCompute(syncClient, repository, scope)
        notes = YapNotes(this, scope)
        haptics = YapHaptics(this, repository)
        tts = YapTtsSpeaker(this)
        clipboard = YapClipboardMonitor(this, repository).also { it.start() }
        YapKeyReachability.init(this)
        scope.launch {
            YapNano.refresh(this@YapApplication)
            if (YapNano.status.value == NanoStatus.Downloadable) YapNano.download(this@YapApplication, scope)
        }
        gestures = YapGestures(this, repository, scope)
        meetingLink = YapMeetingLink(this, repository, scope)
        YapSpeechSupport.restore(this)
        feelTheMic()
        // Widgets live on the home screen, so they need telling when the theme changes.
        scope.launch {
            repository.settings.map { it.look }.distinctUntilChanged().drop(1).collect { YapWidgets.refresh(this@YapApplication) }
        }
        // Cloud recognition was switched off: whoever is using it stops now, not at the next pause.
        scope.launch {
            repository.settings.map { it.allowCloudRecognition }.distinctUntilChanged().drop(1).collect { YapMic.owner.value?.enforcePolicy() }
        }
        // What's in clipboard history goes when its time is up, whether or not anyone looks.
        scope.launch(Dispatchers.IO) {
            while (true) {
                delay(YapRepository.CLIPBOARD_SWEEP_MS)
                repository.purgeClipboard()
            }
        }
        YapSpeakers.init(this)
    }

    /**
     * Whoever holds the mic, you feel it: a heartbeat the instant audio is live, then a soft tap
     * on each syllable you speak. (Ambient capture stays silent — it runs in the background.)
     */
    private fun feelTheMic() {
        scope.launch {
            // Raw dB straight from the recognizer callback: no smoothing, no dropped samples.
            YapMic.rmsListener = { engine, rms -> if (engine.tag != "ambient") haptics.voiceRms(rms) }
            YapMic.owner.collectLatest { engine ->
                haptics.resetVoice()
                if (engine == null || engine.tag == "ambient") return@collectLatest
                var wasLive = false
                engine.state.collect { s ->
                    val live = s is DictationState.Listening && s.ready
                    if (live && !wasLive) haptics.micLive()
                    wasLive = live
                }
            }
        }
    }

    /**
     * Everything that happens after speech lands, from any surface: format, save, copy,
     * hand off to the Mac, and refresh widgets.
     */
    fun commitDictation(
        raw: String,
        source: YapDictationSource,
        copyToClipboard: Boolean = repository.settings.value.autoCopyDictations,
        polish: Boolean = true,
        /** Off for a private field: the words go into it and nowhere else. */
        keep: Boolean = true,
    ): YapDictationItem? {
        val formatted = repository.formatDictation(raw)
        if (formatted.isBlank()) return null
        if (!keep) {
            haptics.dictationLanded()
            return YapDictationItem(formattedText = formatted, rawText = raw, source = source)
        }
        val item = repository.addDictation(raw, formatted, source)
        haptics.dictationLanded()
        if (copyToClipboard) copyToClipboard(formatted)

        val settings = repository.settings.value
        val paired = repository.syncState.value.isPaired
        scope.launch {
            YapWidgets.refresh(this@YapApplication)
            // Gemini Nano proofreading. The keyboard offers its own "Polish" chip instead, since the
            // text is already in someone else's field.
            var final = item
            if (polish && settings.aiPolishDictations && source != YapDictationSource.KEYBOARD) {
                YapNano.polish(this@YapApplication, formatted)?.let { better ->
                    repository.updateDictation(item.id) {
                        it.copy(formattedText = better, wordCount = YapDictationItem.countWords(better), polished = true)
                    }?.let { final = it }
                    if (copyToClipboard) copyToClipboard(better)
                    haptics.play(YapHaptic.SPARKLE)
                    YapWidgets.refresh(this@YapApplication)
                }
            }
            if (paired && settings.autoPasteToMacEnabled) {
                syncClient.pasteToMac(final)
                    .onSuccess { if (it.pasted) _events.tryEmit("Pasted on your Mac") }
            }
            if (paired && settings.autoSyncEnabled) syncClient.syncNow()
        }
        return item
    }

    fun copyToClipboard(text: String, sensitive: Boolean = false) {
        val cm = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
        val clip = ClipData.newPlainText("Yap", text)
        if (sensitive && Build.VERSION.SDK_INT >= 33) {
            clip.description.extras = PersistableBundle().apply {
                putBoolean(ClipDescription.EXTRA_IS_SENSITIVE, true)
            }
        }
        cm.setPrimaryClip(clip)
    }

    /** Rewrite a saved dictation in a new tone with Gemini Nano; updates history and the clipboard. */
    suspend fun rewriteDictation(id: String, style: RewriteStyle): YapDictationItem? {
        val item = repository.history.value.firstOrNull { it.id == id } ?: return null
        val rewritten = YapNano.rewrite(this, item.formattedText, style) ?: return null
        val updated = repository.updateDictation(id) {
            it.copy(formattedText = rewritten, wordCount = YapDictationItem.countWords(rewritten), polished = true)
        }
        copyToClipboard(rewritten)
        haptics.play(YapHaptic.SPIN)
        YapWidgets.refresh(this)
        return updated
    }

    fun emit(message: String) {
        _events.tryEmit(message)
    }
}

val Context.yap: YapApplication get() = applicationContext as YapApplication
