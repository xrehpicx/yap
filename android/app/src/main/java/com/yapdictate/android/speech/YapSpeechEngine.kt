package com.yapdictate.android.speech

import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.speech.RecognitionListener
import android.speech.RecognizerIntent
import android.speech.SpeechRecognizer
import android.util.Log
import com.yapdictate.android.core.MacDictation
import com.yapdictate.android.core.YapMacCompute
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import java.util.Locale

sealed interface DictationState {
    data object Idle : DictationState
    /** [ready] is false until audio is actually flowing — show "Starting mic…" until then. */
    data class Listening(val text: String, val ready: Boolean = true) : DictationState
    data class Finishing(val text: String) : DictationState
    data class Done(val text: String) : DictationState
    /** [local]: why speech couldn't be read on this phone, when it wasn't allowed to go anywhere else. */
    data class Error(val message: String, val local: LocalSpeechProblem? = null) : DictationState
}

/**
 * Process-wide owner of the microphone. Pixel's on-device recognizer only allows a couple of
 * concurrent sessions, so exactly one Yap surface (app, keyboard, quick sheet, ambient) may hold
 * a recognizer at a time. Starting anywhere hands the mic over; the previous holder keeps the
 * words it already heard.
 */
object YapMic {
    private const val TAG = "YapMic"
    private val _owner = MutableStateFlow<YapSpeechEngine?>(null)
    val owner: StateFlow<YapSpeechEngine?> = _owner.asStateFlow()

    internal fun acquire(engine: YapSpeechEngine) {
        val previous = _owner.value
        _owner.value = engine
        if (previous != null && previous !== engine) {
            Log.d(TAG, "handing mic from ${previous.tag} to ${engine.tag}")
            previous.preempt()
        }
    }

    internal fun release(engine: YapSpeechEngine) {
        if (_owner.value === engine) _owner.value = null
    }

    val isFree: Boolean get() = _owner.value == null

    /** While the system's on-device recognizer is saturated, go straight to the default one, if that's allowed. */
    @Volatile internal var onDeviceBusyUntil = 0L

    /** Raw, unsmoothed mic level (dB) from whoever holds the mic — used for voice haptics. */
    @Volatile var rmsListener: ((YapSpeechEngine, Float) -> Unit)? = null

    internal fun onRawRms(engine: YapSpeechEngine, rmsDb: Float) {
        if (_owner.value === engine) rmsListener?.invoke(engine, rmsDb)
    }
}

/**
 * Tap-to-start / tap-to-stop dictation on top of Android's SpeechRecognizer.
 *
 *  - Holds a recognizer only while listening, and releases it the moment it stops.
 *  - Uses one continuous ("segmented") session on Android 13+, else chains sessions across pauses.
 *  - Survives a busy or wedged recognizer: bounded retries, a fresh instance, then a clear error —
 *    never a silent loop.
 *  - Never lets speech off the phone unasked: only with [SpeechPolicy.allowCloud] is the default
 *    recognizer, which may send audio to Google, ever created or started.
 *  - Lets the paired Mac do the reading when it's known to be ready. If the Mac lets go, the phone
 *    reads the same recording from the first word the Mac hadn't finished with.
 *
 * Must be driven from the main thread.
 */
class YapSpeechEngine(
    context: Context,
    /** Asked again before every session, as the setting and the field you're in can change. */
    policy: () -> SpeechPolicy = { SpeechPolicy() },
    /**
     * Called with each finalized utterance and, when Yap is streaming its own audio, the exact
     * sample range it came from (used by ambient capture to work out who said it).
     */
    private val onSegment: ((String, LongRange?) -> Unit)? = null,
    val tag: String = "speech",
    /** When set, Yap also records the mic itself (for speaker detection, levels). */
    val audioFeed: YapAudioFeed? = null,
    /**
     * Stream that recording into the recognizer instead of letting it open the mic (Android 13+).
     * Off by default: some recognizers show partials but never finalize results from a stream.
     */
    private val streamToRecognizer: Boolean = false,
    private val mac: YapMacCompute? = null,
) {
    private val appContext = context.applicationContext
    private val main = Handler(Looper.getMainLooper())

    private val currentPolicy = policy
    /** What applied when this dictation began; it's never allowed more than that. */
    private var began = SpeechPolicy()
    private fun policy(): SpeechPolicy = currentPolicy().within(began)

    private val _state = MutableStateFlow<DictationState>(DictationState.Idle)
    val state: StateFlow<DictationState> = _state.asStateFlow()

    private val _level = MutableStateFlow(0f)
    val level: StateFlow<Float> = _level.asStateFlow()

    private val _onDevice = MutableStateFlow(false)
    val onDevice: StateFlow<Boolean> = _onDevice.asStateFlow()

    private val _onMac = MutableStateFlow(false)
    /** The paired Mac is reading this dictation. */
    val onMac: StateFlow<Boolean> = _onMac.asStateFlow()

    private var macSession: MacDictation? = null
    private val lazyMacFeed = lazy { YapAudioFeed(queueSeconds = 120) }
    private val macFeed by lazyMacFeed
    /** After the Mac let go: opens the recording for the recognizer here, from where it's needed. */
    private var rereading: (() -> android.os.ParcelFileDescriptor)? = null
    /** This phone has made out something of that recording, so it's never started over. */
    private var heardHere = false
    private var rereadSpeed = YapAudioFeed.CATCH_UP
    /** The recognizer has said it's listening, this session. */
    @Volatile private var recognizerReady = false
    /** The recognizer has given any sign of listening in this dictation, so it may have words to report. */
    private var recognizerHeard = false

    private var route = SpeechRoute.OnDevice
    private var recognizer: SpeechRecognizer? = null
    private var onDeviceRec: SpeechRecognizer? = null
    private var defaultRec: SpeechRecognizer? = null
    private val segments = mutableListOf<String>()
    private var partial = ""
    private var active = false
    private var stopping = false
    private var ready = false

    // Recovery bookkeeping, reset on every start().
    private var useDefaultRecognizer = false
    private var busyRetries = 0
    private var recreated = false
    private var segmentedRejected = false
    private var segmentedSession = false
    private var sawSegment = false
    private var sessionStartedAt = 0L
    private var feedRejected = false
    /** Utterances our VAD cut, oldest first; each one is one recognizer session's audio. */
    private val utterances = ArrayDeque<LongRange>()
    private val streaming: Boolean get() = streamToRecognizer && usingFeed && audioFeed?.isRunning == true
    private val usingFeed: Boolean get() = audioFeed != null && !feedRejected && Build.VERSION.SDK_INT >= 33

    /** True when the last session ended because another Yap surface took the mic. */
    var wasPreempted = false
        private set

    private val finishTimeout = Runnable {
        // It never said it was done, so it may yet.
        val late = recognizerHeard
        finish()
        if (late && !isActive) retireRecognizer()
    }
    private val readyWatchdog = Runnable { onReadyTimeout() }

    val isActive: Boolean get() = active || stopping

    fun toggle() {
        if (active) stop() else if (!stopping) start()
    }

    fun start() {
        if (active || stopping) return
        segments.clear()
        partial = ""
        active = true
        stopping = false
        ready = false
        began = currentPolicy()
        rereading = null
        heardHere = false
        recognizerReady = false
        recognizerHeard = false
        wasPreempted = false
        useDefaultRecognizer = false
        busyRetries = 0
        recreated = false
        _state.value = DictationState.Listening("", ready = false)
        YapMic.acquire(this)
        utterances.clear()
        if (mac?.isReady == true && startOnMac(mac)) return
        if (usingFeed) {
            if (audioFeed!!.start()) {
                audioFeed.onLevel = { db -> main.post { feedLevel(db) } }
                if (streamToRecognizer) audioFeed.onUtterance = { range ->
                    main.post {
                        // A pause where people hand over: close this session here so its result maps
                        // to exactly this stretch of audio; the next session's pipe is already filling.
                        if (active && streaming) {
                            utterances.addLast(range)
                            audioFeed.rotate()
                        }
                    }
                }
            } else {
                feedRejected = true
            }
        }
        createRecognizer()
        listen()
    }

    /** Stop listening and deliver whatever was heard as [DictationState.Done]. */
    fun stop() {
        if (!active) return
        active = false
        stopping = true
        _state.value = DictationState.Finishing(currentText())
        main.removeCallbacks(readyWatchdog)
        main.removeCallbacks(finishTimeout)
        if (macSession != null) {
            macFeed.stop()
            macSession?.finish()
            return
        }
        if (rereading != null) {
            // It may still be catching up with what was said before the Mac let go.
            macFeed.stop()
            main.postDelayed(finishTimeout, REREAD_MS)
            return
        }
        runCatching { recognizer?.stopListening() }
        main.postDelayed(finishTimeout, 1_600)
    }

    // ---------- on the Mac ----------

    private fun startOnMac(mac: YapMacCompute): Boolean {
        var session: MacDictation? = null
        // Only from the dictation that's going on: an answer may come after it was thrown away.
        fun mine(then: () -> Unit) { main.post { if (session != null && macSession === session) then() } }
        session = mac.open(
            onWords = { words -> mine { partial = words; publish() } },
            onDone = { text -> mine { finishOnMac(text) } },
            onFailed = { e -> mine { readHere(e) } },
        )
        macFeed.onAudio = { samples ->
            session.append(samples)
            if (!ready) main.post(::markReady)
        }
        macFeed.onLevel = { db -> main.post { feedLevel(db) } }
        if (!macFeed.start(pipe = false)) {
            mac.cancel(session)
            return false
        }
        Log.d(TAG, "[$tag] listening for the Mac")
        macSession = session
        _onMac.value = true
        return true
    }

    private fun finishOnMac(text: String) {
        val words = text.ifBlank { currentText() }
        Log.d(TAG, "[$tag] the Mac wrote ${words.length} characters")
        clearCallbacks()
        active = false
        stopping = false
        _level.value = 0f
        releaseRecognizer()
        _state.value = if (words.isBlank()) DictationState.Error("Didn't catch that") else DictationState.Done(words)
    }

    /** The Mac let go: read what it hadn't finished with, and whatever comes next, on this phone. */
    private fun readHere(why: Exception) {
        val session = macSession ?: return
        Log.w(TAG, "[$tag] the Mac let go, reading here: ${why.message}")
        macSession = null
        _onMac.value = false
        // Its last reading stays on screen until this phone has one of its own.
        val shown = currentText()
        segments.clear()
        session.written.takeIf { it.isNotBlank() }?.let { segments += it }
        partial = shown.removePrefix(session.written).trim()
        heardHere = false
        rereadSpeed = YapAudioFeed.CATCH_UP
        rereading = {
            when {
                !macFeed.isRunning -> YapAudioFeed.pipeOf(if (heardHere) ShortArray(0) else session.unread(), rereadSpeed) { recognizerReady }
                heardHere -> macFeed.newSession()
                else -> macFeed.replay(rereadSpeed, { recognizerReady }, session::unread)
            }
        }
        if (stopping) main.postDelayed(finishTimeout, REREAD_MS)
        createRecognizer()
        listen()
    }

    /** The recording has been taken in here; it needn't be kept any longer. */
    private fun heardOnThisPhone() {
        if (rereading == null || heardHere) return
        heardHere = true
        macFeed.onAudio = null
    }

    /** Abort without delivering a result. What was said is forgotten, down to the recording. */
    fun cancel() {
        val midSentence = isActive && recognizerHeard
        active = false
        stopping = false
        clearCallbacks()
        _level.value = 0f
        segments.clear()
        partial = ""
        releaseRecognizer()
        if (lazyMacFeed.isInitialized()) macFeed.discard()
        audioFeed?.discard()
        rereading = null
        if (midSentence) retireRecognizer()
        _state.value = DictationState.Idle
    }

    /**
     * Its last words may still be on their way, and a recognizer reports to whoever is listening by
     * then. So the next dictation, which may be in another field, gets a new one. One that never
     * got as far as listening has no words to report, and is better kept: see [createRecognizer].
     */
    private fun retireRecognizer() {
        val old = recognizer ?: return
        recognizer = null
        if (old === onDeviceRec) onDeviceRec = null
        if (old === defaultRec) defaultRec = null
        runCatching { old.setRecognitionListener(Deaf) }
        runCatching { old.destroy() }
    }

    /** Another surface took the mic: keep what we heard (as Done), otherwise go idle. */
    internal fun preempt() {
        if (!active && !stopping) {
            releaseRecognizer()
            return
        }
        wasPreempted = true
        val text = currentText()
        active = false
        stopping = false
        clearCallbacks()
        _level.value = 0f
        releaseRecognizer(releaseMic = false, stopFeed = true)
        _state.value = if (text.isBlank()) DictationState.Idle else DictationState.Done(text)
    }

    /** Acknowledge a Done/Error state so the UI can return to idle. */
    fun reset() {
        if (!active && !stopping) _state.value = DictationState.Idle
    }

    /** Only here are recognizers destroyed: churning create/destroy leaks system session slots. */
    fun destroy() {
        cancel()
        listOfNotNull(onDeviceRec, defaultRec).forEach { runCatching { it.destroy() } }
        onDeviceRec = null
        defaultRec = null
        recognizer = null
    }

    private fun clearCallbacks() {
        main.removeCallbacks(finishTimeout)
        main.removeCallbacks(readyWatchdog)
        main.removeCallbacksAndMessages(RESTART_TOKEN)
    }

    private fun currentText(): String =
        (segments + partial).filter { it.isNotBlank() }.joinToString(" ").trim()

    /**
     * Pick (and lazily create, once) the recognizer to use. Instances are reused for the engine's
     * whole life: on this platform, destroying a recognizer whose start was refused leaks a session
     * slot in the system speech service, and enough leaks make it report "busy" for everyone.
     */
    private fun createRecognizer() {
        runCatching { recognizer?.cancel() }
        recognizer = null
        val allowed = policy()
        val gaveUp = useDefaultRecognizer || android.os.SystemClock.uptimeMillis() <= YapMic.onDeviceBusyUntil
        if (Build.VERSION.SDK_INT >= 31) {
            route = allowed.route(onDeviceUsable = SpeechRecognizer.isOnDeviceRecognitionAvailable(appContext), onDeviceGaveUp = gaveUp)
            if (route == SpeechRoute.OnDevice) {
                recognizer = onDeviceRec ?: runCatching { SpeechRecognizer.createOnDeviceSpeechRecognizer(appContext) }.getOrNull()
                    ?.also { it.setRecognitionListener(listener); onDeviceRec = it; Log.d(TAG, "[$tag] on-device recognizer created") }
            }
        }
        if (recognizer == null) route = allowed.route(onDeviceUsable = false)
        // The only place a recognizer that may use the network is made.
        if (route == SpeechRoute.Cloud) {
            recognizer = defaultRec ?: runCatching { SpeechRecognizer.createSpeechRecognizer(appContext) }.getOrNull()
                ?.also { it.setRecognitionListener(listener); defaultRec = it; Log.d(TAG, "[$tag] default recognizer created") }
        }
        _onDevice.value = route == SpeechRoute.OnDevice
    }

    /**
     * The setting changed: if what's listening now may no longer hear
     * you, it stops at once and this phone takes over, if it can. What was already written is kept.
     */
    fun enforcePolicy() {
        if (!isActive || macSession != null || route != SpeechRoute.Cloud || policy().allowCloud) return
        Log.d(TAG, "[$tag] cloud recognition isn't allowed any more")
        main.removeCallbacksAndMessages(RESTART_TOKEN)
        keepPartial()
        createRecognizer()
        if (stopping) finish() else restartSoon(250)
    }

    /** End the current session (the recognizer instance is kept for reuse). */
    private fun releaseRecognizer(releaseMic: Boolean = true, stopFeed: Boolean = releaseMic) {
        if (stopFeed) audioFeed?.let { f ->
            f.onLevel = null
            f.onUtterance = null
            f.stop()
        }
        if (mac != null && lazyMacFeed.isInitialized()) {
            macSession?.let(mac::cancel)
            macSession = null
            rereading = null
            _onMac.value = false
            macFeed.onAudio = null
            macFeed.onLevel = null
            macFeed.stop()
        }
        runCatching { recognizer?.cancel() }
        if (releaseMic) YapMic.release(this)
    }

    private fun listen() {
        val allowed = policy()
        if (route == SpeechRoute.Cloud && !allowed.allowCloud) createRecognizer()
        val r = recognizer ?: run {
            if (route == SpeechRoute.Refused) giveUp(LocalSpeechProblem.Unavailable) else fail("Speech recognition unavailable")
            return
        }
        recognizerReady = false
        val intent = Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH).apply {
            putExtra(RecognizerIntent.EXTRA_LANGUAGE_MODEL, RecognizerIntent.LANGUAGE_MODEL_FREE_FORM)
            putExtra(RecognizerIntent.EXTRA_LANGUAGE, Locale.getDefault().toLanguageTag())
            putExtra(RecognizerIntent.EXTRA_PARTIAL_RESULTS, true)
            putExtra(RecognizerIntent.EXTRA_MAX_RESULTS, 1)
            putExtra(RecognizerIntent.EXTRA_PREFER_OFFLINE, allowed.preferOnDevice || !allowed.allowCloud)
            if (Build.VERSION.SDK_INT >= 33) {
                putExtra(RecognizerIntent.EXTRA_ENABLE_FORMATTING, RecognizerIntent.FORMATTING_OPTIMIZE_QUALITY)
            }
            segmentedSession = Build.VERSION.SDK_INT >= 33 && _onDevice.value && !segmentedRejected
            val recording = rereading?.invoke() ?: if (streamToRecognizer && usingFeed && audioFeed!!.isRunning) audioFeed.newSession() else null
            if (recording != null) {
                // Our own audio: the session lasts exactly as long as we keep streaming.
                putExtra(RecognizerIntent.EXTRA_AUDIO_SOURCE, recording)
                putExtra(RecognizerIntent.EXTRA_AUDIO_SOURCE_CHANNEL_COUNT, 1)
                putExtra(RecognizerIntent.EXTRA_AUDIO_SOURCE_ENCODING, android.media.AudioFormat.ENCODING_PCM_16BIT)
                putExtra(RecognizerIntent.EXTRA_AUDIO_SOURCE_SAMPLING_RATE, YapAudioFeed.SAMPLE_RATE)
                // Results per utterance for as long as we stream (works with either recognizer).
                segmentedSession = true
                putExtra(RecognizerIntent.EXTRA_SEGMENTED_SESSION, RecognizerIntent.EXTRA_AUDIO_SOURCE)
            } else if (segmentedSession) {
                // Continuous session that ends after 6 s of silence (we restart it while dictating).
                // Never a fixed long minimum: if Yap dies mid-session, the system service would keep
                // an orphaned session alive and report "busy" until it expired.
                putExtra(RecognizerIntent.EXTRA_SEGMENTED_SESSION, RecognizerIntent.EXTRA_SPEECH_INPUT_COMPLETE_SILENCE_LENGTH_MILLIS)
                putExtra(RecognizerIntent.EXTRA_SPEECH_INPUT_COMPLETE_SILENCE_LENGTH_MILLIS, 6_000L)
            } else {
                putExtra(RecognizerIntent.EXTRA_SPEECH_INPUT_COMPLETE_SILENCE_LENGTH_MILLIS, 2_500L)
                putExtra(RecognizerIntent.EXTRA_SPEECH_INPUT_POSSIBLY_COMPLETE_SILENCE_LENGTH_MILLIS, 2_000L)
            }
        }
        sawSegment = false
        sessionStartedAt = System.currentTimeMillis()
        Log.d(TAG, "[$tag] listen segmented=$segmentedSession onDevice=${_onDevice.value} feed=$usingFeed retry=$busyRetries")
        main.removeCallbacks(readyWatchdog)
        if (!ready) main.postDelayed(readyWatchdog, 3_000)
        runCatching { r.startListening(intent) }
            .onFailure {
                Log.w(TAG, "[$tag] startListening threw", it)
                recover("Speech recognition unavailable", LocalSpeechProblem.Failed)
            }
    }

    /** Continuous sessions need a beat for the system to free the slot before the next one. */
    private fun restartSoon(delayMs: Long = if (streaming) 60 else if (segmentedSession) 450 else 150) {
        main.postAtTime({
            if (active || (stopping && rereading != null)) {
                runCatching { recognizer?.cancel() }
                listen()
            }
        }, RESTART_TOKEN, android.os.SystemClock.uptimeMillis() + delayMs)
    }

    /** The mic never opened: rebuild the recognizer once, then give up loudly. */
    private fun onReadyTimeout() {
        if (!active || ready) return
        Log.w(TAG, "[$tag] no audio within 3s")
        // Either is possible: something else has the mic, or the recognizer is stuck.
        recover("Couldn't open the microphone", LocalSpeechProblem.Failed)
    }

    /**
     * Escalating recovery: the default recognizer if you allow it, or else a fresh on-device one,
     * then an error. [problem] is what the recognizer did wrong, or null if it was the microphone.
     */
    private fun recover(finalMessage: String, problem: LocalSpeechProblem?) {
        when (policy().afterFailure(route, problem, recreated)) {
            SpeechRecovery.SwitchToCloud -> {
                useDefaultRecognizer = true
                Log.d(TAG, "[$tag] recovering: switching to default recognizer")
                createRecognizer()
                restartSoon(250)
            }
            SpeechRecovery.TryAgain -> {
                // It seems wedged: replace that one instance, once.
                recreated = true
                Log.d(TAG, "[$tag] recovering: recreating the $route recognizer")
                recognizer?.let { old -> runCatching { old.destroy() } }
                if (route == SpeechRoute.OnDevice) onDeviceRec = null else defaultRec = null
                recognizer = null
                createRecognizer()
                restartSoon(250)
            }
            SpeechRecovery.GiveUp ->
                if (problem != null && route != SpeechRoute.Cloud) giveUp(problem) else stopWith(DictationState.Error(finalMessage))
        }
    }

    /** Nothing on this phone can read it, and it may not go anywhere else: stop, and say what would help. */
    private fun giveUp(problem: LocalSpeechProblem) =
        stopWith(DictationState.Error(policy().explain(problem, macCanHelp = mac != null && Build.VERSION.SDK_INT >= 33), problem))

    /** Over, but for the words there are already. */
    private fun stopWith(error: DictationState.Error) {
        if (currentText().isNotBlank()) {
            stopping = true
            finish()
        } else fail(error)
    }

    /** Level from our own capture (the recognizer may not report RMS for external audio). */
    private fun feedLevel(db: Float) {
        if (!active && !stopping) return
        YapMic.onRawRms(this, db)
        val target = ((db + 2f) / 12f).coerceIn(0f, 1f)
        val prev = _level.value
        _level.value = if (target > prev) prev + (target - prev) * 0.6f else prev + (target - prev) * 0.18f
    }

    private fun publish() {
        val text = currentText()
        if (stopping && rereading != null) {
            // Still getting somewhere: let it.
            main.removeCallbacks(finishTimeout)
            main.postDelayed(finishTimeout, REREAD_MS)
        }
        _state.value = if (stopping) DictationState.Finishing(text) else DictationState.Listening(text, ready)
    }

    private fun markReady() {
        if (ready) return
        ready = true
        busyRetries = 0
        main.removeCallbacks(readyWatchdog)
        if (active) publish()
    }

    private fun finish() {
        clearCallbacks()
        if (!stopping && !active) return
        val text = currentText()
        active = false
        stopping = false
        _level.value = 0f
        releaseRecognizer()
        _state.value = if (text.isBlank()) DictationState.Error("Didn't catch that") else DictationState.Done(text)
    }

    private fun fail(message: String) = fail(DictationState.Error(message))

    private fun fail(error: DictationState.Error) {
        clearCallbacks()
        active = false
        stopping = false
        _level.value = 0f
        releaseRecognizer()
        Log.w(TAG, "[$tag] failed: ${error.message}")
        _state.value = error
    }

    private val listener = object : RecognitionListener {
        override fun onReadyForSpeech(params: Bundle?) {
            recognizerReady = true
            recognizerHeard = true
            markReady()
        }
        override fun onBeginningOfSpeech() {
            recognizerHeard = true
            markReady()
        }
        override fun onBufferReceived(buffer: ByteArray?) {}
        override fun onEvent(eventType: Int, params: Bundle?) {}

        override fun onRmsChanged(rmsdB: Float) {
            recognizerHeard = true
            if (!ready) markReady()
            YapMic.onRawRms(this@YapSpeechEngine, rmsdB)
            val target = ((rmsdB + 2f) / 12f).coerceIn(0f, 1f)
            val prev = _level.value
            // Fast attack, slower release so the orb breathes rather than flickers.
            _level.value = if (target > prev) prev + (target - prev) * 0.6f else prev + (target - prev) * 0.18f
        }

        override fun onEndOfSpeech() {
            _level.value = 0f
        }

        override fun onPartialResults(partialResults: Bundle?) {
            if (!active && !stopping) return
            val text = partialResults?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)?.firstOrNull().orEmpty()
            if (text.isNotBlank()) {
                recognizerHeard = true
                markReady()
                partial = text
                publish()
            }
        }

        override fun onSegmentResults(segmentResults: Bundle) {
            if (!active && !stopping) return
            val text = segmentResults.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)?.firstOrNull().orEmpty().trim()
            sawSegment = true
            if (text.isNotEmpty() || rereading == null) partial = ""
            if (text.isNotEmpty()) heardOnThisPhone()
            if (text.isNotEmpty()) {
                segments += text
                onSegment?.invoke(text, utterances.firstOrNull())
            }
            publish()
        }

        override fun onEndOfSegmentedSession() {
            if (streaming) utterances.removeFirstOrNull()
            Log.d(TAG, "[$tag] end of segmented session stopping=$stopping")
            when {
                stopping -> finish()
                active -> {
                    keepPartial()
                    restartSoon() // session hit its length limit; keep going
                }
            }
        }

        override fun onResults(results: Bundle?) {
            if (!active && !stopping) return
            val text = results?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)?.firstOrNull().orEmpty().trim()
            if (text.isNotEmpty() || rereading == null) partial = ""
            if (text.isNotEmpty()) heardOnThisPhone()
            if (text.isNotEmpty()) {
                segments += text
                onSegment?.invoke(text, utterances.firstOrNull())
            }
            if (streaming) utterances.removeFirstOrNull()
            when {
                stopping -> finish()
                active -> {
                    publish()
                    restartSoon()
                }
            }
        }

        override fun onError(error: Int) {
            Log.d(TAG, "[$tag] onError $error active=$active stopping=$stopping ready=$ready onDevice=${_onDevice.value} text=${currentText().length}")
            if (rereading != null && !heardHere) {
                val silence = error == SpeechRecognizer.ERROR_NO_MATCH || error == SpeechRecognizer.ERROR_SPEECH_TIMEOUT
                when {
                    !silence || currentText().isNotBlank() -> rereadFailed(error)
                    stopping -> finish()
                    active -> restartSoon()
                }
                return
            }
            if (stopping) {
                finish()
                return
            }
            if (!active) return
            when (error) {
                SpeechRecognizer.ERROR_NO_MATCH,
                SpeechRecognizer.ERROR_SPEECH_TIMEOUT -> {
                    // Silence between sentences — keep the session alive.
                    keepPartial()
                    if (streaming) utterances.removeFirstOrNull()
                    restartSoon()
                }

                SpeechRecognizer.ERROR_RECOGNIZER_BUSY -> {
                    // Busy before we ever got audio: the on-device service is saturated system-wide.
                    // Don't make the user wait — one quick retry, then the default recognizer, if it's allowed.
                    if (!ready && _onDevice.value && policy().allowCloud) {
                        busyRetries++
                        if (busyRetries == 1) {
                            runCatching { recognizer?.cancel() }
                            restartSoon(300)
                        } else {
                            Log.w(TAG, "[$tag] on-device recognizer saturated; using default for 60s")
                            YapMic.onDeviceBusyUntil = android.os.SystemClock.uptimeMillis() + 60_000
                            useDefaultRecognizer = true
                            busyRetries = 0
                            createRecognizer()
                            restartSoon(150)
                        }
                        return
                    }
                    // Mid-session restart race: back off a few times, then escalate.
                    busyRetries++
                    if (busyRetries <= 3) {
                        runCatching { recognizer?.cancel() }
                        restartSoon(200L shl busyRetries)
                    } else {
                        busyRetries = 0
                        recover("Speech service is busy — try again in a moment", LocalSpeechProblem.Busy)
                    }
                }

                SpeechRecognizer.ERROR_INSUFFICIENT_PERMISSIONS -> fail("Microphone permission needed")

                SpeechRecognizer.ERROR_AUDIO -> {
                    keepPartial()
                    recover("Microphone is in use by another app", null)
                }

                else -> {
                    if (streamToRecognizer && usingFeed && !sawSegment && System.currentTimeMillis() - sessionStartedAt < 1_500) {
                        Log.w(TAG, "[$tag] recognizer rejected our audio stream ($error); using its own mic")
                        feedRejected = true
                        audioFeed?.let { it.onLevel = null; it.stop() }
                        restartSoon()
                        return
                    }
                    // A segmented session refused outright: drop to classic sessions and retry.
                    if (segmentedSession && !sawSegment && System.currentTimeMillis() - sessionStartedAt < 1_500 &&
                        (error == SpeechRecognizer.ERROR_CLIENT || error == SpeechRecognizer.ERROR_LANGUAGE_NOT_SUPPORTED)
                    ) {
                        Log.w(TAG, "[$tag] segmented session rejected ($error); using classic sessions")
                        segmentedRejected = true
                        restartSoon()
                        return
                    }
                    if (error == SpeechRecognizer.ERROR_CLIENT && (segments.isNotEmpty() || partial.isNotBlank())) {
                        // Session-restart race; the recognizer itself is fine.
                        keepPartial()
                        restartSoon(250)
                        return
                    }
                    keepPartial()
                    recover(
                        describe(error),
                        if (error == SpeechRecognizer.ERROR_LANGUAGE_NOT_SUPPORTED || error == SpeechRecognizer.ERROR_LANGUAGE_UNAVAILABLE)
                            LocalSpeechProblem.LanguageMissing
                        else LocalSpeechProblem.Failed
                    )
                }
            }
        }
    }

    /** The recognizer wouldn't take the recording: try the other one if it's allowed, then slower, then make do with the Mac's last words. */
    private fun rereadFailed(error: Int) {
        if (_onDevice.value && policy().allowCloud) {
            useDefaultRecognizer = true
            if (error == SpeechRecognizer.ERROR_RECOGNIZER_BUSY) {
                YapMic.onDeviceBusyUntil = android.os.SystemClock.uptimeMillis() + 60_000
            }
            createRecognizer()
            restartSoon(200)
            return
        }
        if (rereadSpeed > SLOWER) {
            rereadSpeed = SLOWER
            Log.d(TAG, "[$tag] the recording didn't go down ($error); playing it slower")
            restartSoon(300)
            return
        }
        Log.w(TAG, "[$tag] couldn't read the recording here ($error); keeping what the Mac had")
        rereading = null
        keepPartial()
        if (stopping) {
            finish()
        } else {
            macFeed.onAudio = null
            macFeed.stop()
            restartSoon()
        }
    }

    private fun keepPartial() {
        if (partial.isNotBlank()) {
            segments += partial
            onSegment?.invoke(partial, utterances.firstOrNull())
            partial = ""
        }
    }

    private fun describe(error: Int): String = when (error) {
        SpeechRecognizer.ERROR_NETWORK, SpeechRecognizer.ERROR_NETWORK_TIMEOUT -> "Network unavailable"
        SpeechRecognizer.ERROR_AUDIO -> "Microphone is busy"
        SpeechRecognizer.ERROR_TOO_MANY_REQUESTS -> "Recognizer is rate limited"
        SpeechRecognizer.ERROR_LANGUAGE_NOT_SUPPORTED,
        SpeechRecognizer.ERROR_LANGUAGE_UNAVAILABLE -> "Language pack not installed"
        else -> "Speech recognition failed ($error)"
    }

    /** Hears nothing: for a recognizer that's done with. */
    private object Deaf : RecognitionListener {
        override fun onReadyForSpeech(params: Bundle?) = Unit
        override fun onBeginningOfSpeech() = Unit
        override fun onRmsChanged(rmsdB: Float) = Unit
        override fun onBufferReceived(buffer: ByteArray?) = Unit
        override fun onEndOfSpeech() = Unit
        override fun onError(error: Int) = Unit
        override fun onResults(results: Bundle?) = Unit
        override fun onPartialResults(partialResults: Bundle?) = Unit
        override fun onEvent(eventType: Int, params: Bundle?) = Unit
    }

    private companion object {
        const val TAG = "YapSpeech"
        /** How long reading what the Mac didn't finish may go without a new word once you've stopped. */
        const val REREAD_MS = 8_000L
        const val SLOWER = 1.5f
        val RESTART_TOKEN = Any()
    }
}
