package com.yapdictate.android.ai

import android.content.Context
import android.util.Log
import com.google.mlkit.genai.common.DownloadCallback
import com.google.mlkit.genai.common.DownloadStatus
import com.google.mlkit.genai.common.FeatureStatus
import com.google.mlkit.genai.common.GenAiException
import com.google.mlkit.genai.prompt.Generation
import com.google.mlkit.genai.prompt.GenerativeModel
import com.google.mlkit.genai.prompt.SystemInstruction
import com.google.mlkit.genai.prompt.TextPart
import com.google.mlkit.genai.prompt.generateContentRequest
import com.google.mlkit.genai.proofreading.Proofreader
import com.google.mlkit.genai.proofreading.ProofreaderOptions
import com.google.mlkit.genai.proofreading.Proofreading
import com.google.mlkit.genai.proofreading.ProofreadingRequest
import com.google.mlkit.genai.rewriting.Rewriter
import com.google.mlkit.genai.rewriting.RewriterOptions
import com.google.mlkit.genai.rewriting.Rewriting
import com.google.mlkit.genai.rewriting.RewritingRequest
import com.yapdictate.android.core.YapCatchUpSummary
import com.yapdictate.android.core.YapCatchUpWindow
import com.yapdictate.android.core.YapQuickRecapEngine
import com.yapdictate.android.core.YapTranscriptTurn
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.guava.await
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withTimeoutOrNull

sealed interface NanoStatus {
    data object Checking : NanoStatus
    data class Unavailable(val reason: String) : NanoStatus
    data object Downloadable : NanoStatus
    data class Downloading(val downloadedBytes: Long, val totalBytes: Long) : NanoStatus {
        val fraction: Float get() = if (totalBytes > 0) (downloadedBytes.toFloat() / totalBytes).coerceIn(0f, 1f) else 0f
    }
    data object Ready : NanoStatus
}

enum class RewriteStyle(val label: String, val outputType: Int) {
    PROFESSIONAL("Professional", RewriterOptions.OutputType.PROFESSIONAL),
    FRIENDLY("Friendly", RewriterOptions.OutputType.FRIENDLY),
    SHORTEN("Shorter", RewriterOptions.OutputType.SHORTEN),
    EMOJIFY("Emojify", RewriterOptions.OutputType.EMOJIFY),
}

/**
 * Gemini Nano on the Pixel's AICore, through ML Kit GenAI. Everything runs on-device:
 *  - proofreading tuned for voice transcripts (dictation polish),
 *  - tone rewrites,
 *  - abstractive Catch-Up summaries via the Prompt API.
 * Every call falls back to Yap's rule-based behaviour when Nano isn't ready.
 */
object YapNano {
    private const val TAG = "YapNano"

    private val _status = MutableStateFlow<NanoStatus>(NanoStatus.Checking)
    val status: StateFlow<NanoStatus> = _status.asStateFlow()

    val isReady: Boolean get() = _status.value == NanoStatus.Ready

    private var model: GenerativeModel? = null
    private var proofreader: Proofreader? = null
    private val rewriters = HashMap<RewriteStyle, Rewriter>()
    private val lock = Mutex()
    private var downloading = false

    private fun model(): GenerativeModel = model ?: Generation.getClient().also { model = it }

    private fun proofreader(context: Context): Proofreader = proofreader ?: Proofreading.getClient(
        ProofreaderOptions.builder(context.applicationContext)
            .setInputType(ProofreaderOptions.InputType.VOICE)
            .setLanguage(ProofreaderOptions.Language.ENGLISH)
            .build()
    ).also { proofreader = it }

    private fun rewriter(context: Context, style: RewriteStyle): Rewriter = rewriters.getOrPut(style) {
        Rewriting.getClient(
            RewriterOptions.builder(context.applicationContext)
                .setOutputType(style.outputType)
                .setLanguage(RewriterOptions.Language.ENGLISH)
                .build()
        )
    }

    /** Ask AICore whether Gemini Nano is on this device and ready to run. */
    suspend fun refresh(context: Context) = lock.withLock {
        if (downloading) return@withLock
        _status.value = runCatching {
            when (model().checkStatus()) {
                FeatureStatus.AVAILABLE -> NanoStatus.Ready
                FeatureStatus.DOWNLOADABLE -> NanoStatus.Downloadable
                FeatureStatus.DOWNLOADING -> NanoStatus.Downloading(0, 0)
                else -> NanoStatus.Unavailable("Gemini Nano isn't supported on this device")
            }
        }.getOrElse {
            Log.w(TAG, "status check failed", it)
            NanoStatus.Unavailable(it.message ?: "AICore unavailable")
        }
        Log.d(TAG, "status=${_status.value}")
        if (_status.value == NanoStatus.Ready) warmFeatures(context)
    }

    /** Download the base model (and the proofreading/rewriting adapters) in the background. */
    fun download(context: Context, scope: CoroutineScope) {
        if (downloading || _status.value == NanoStatus.Ready) return
        downloading = true
        scope.launch(Dispatchers.Default) {
            runCatching {
                model().download().collect { s ->
                    _status.value = when (s) {
                        is DownloadStatus.DownloadStarted -> NanoStatus.Downloading(0, s.bytesToDownload)
                        is DownloadStatus.DownloadProgress -> NanoStatus.Downloading(
                            s.totalBytesDownloaded,
                            (_status.value as? NanoStatus.Downloading)?.totalBytes ?: 0
                        )
                        is DownloadStatus.DownloadCompleted -> NanoStatus.Ready
                        is DownloadStatus.DownloadFailed -> NanoStatus.Unavailable(s.e.message ?: "Download failed")
                        else -> _status.value
                    }
                }
            }.onFailure { _status.value = NanoStatus.Unavailable(it.message ?: "Download failed") }
            downloading = false
            if (_status.value == NanoStatus.Ready) warmFeatures(context)
        }
    }

    /** Make sure the task adapters are present so the first polish/rewrite is fast. */
    private suspend fun warmFeatures(context: Context) {
        val features = listOf(proofreader(context)) // rewriters download lazily on first use
        for (f in features) {
            runCatching {
                when (f.checkFeatureStatus().await()) {
                    FeatureStatus.DOWNLOADABLE -> f.downloadFeature(NoopDownload).await()
                    FeatureStatus.AVAILABLE -> f.prepareInferenceEngine().await()
                    else -> Unit
                }
            }.onFailure { Log.w(TAG, "proofreader warmup failed", it) }
        }
    }

    private object NoopDownload : DownloadCallback {
        override fun onDownloadStarted(bytesToDownload: Long) {}
        override fun onDownloadProgress(totalBytesDownloaded: Long) {}
        override fun onDownloadCompleted() {}
        override fun onDownloadFailed(e: GenAiException) {}
    }

    /**
     * Fix grammar, punctuation and misheard words in a voice transcript. Returns null when
     * Nano isn't ready, times out, or has nothing to change.
     */
    suspend fun polish(context: Context, text: String, timeoutMs: Long = 4_000): String? {
        if (!isReady || text.isBlank() || text.length > 4_000) return null
        return withTimeoutOrNull(timeoutMs) {
            runCatching {
                val p = proofreader(context)
                if (p.checkFeatureStatus().await() != FeatureStatus.AVAILABLE) return@runCatching null
                val result = p.runInference(ProofreadingRequest.builder(text).build()).await()
                result.results.firstOrNull()?.text?.trim()?.takeIf { it.isNotBlank() && it != text.trim() }
            }.onFailure { Log.w(TAG, "polish failed", it) }.getOrNull()
        }
    }

    suspend fun rewrite(context: Context, text: String, style: RewriteStyle): String? {
        if (!isReady || text.isBlank()) return null
        return withTimeoutOrNull(20_000) {
            runCatching {
                val r = rewriter(context, style)
                when (r.checkFeatureStatus().await()) {
                    FeatureStatus.AVAILABLE -> Unit
                    FeatureStatus.DOWNLOADABLE, FeatureStatus.DOWNLOADING -> r.downloadFeature(NoopDownload).await()
                    else -> return@runCatching null
                }
                r.runInference(RewritingRequest.builder(text).build()).await()
                    .results.firstOrNull()?.text?.trim()?.takeIf { it.isNotBlank() }
            }.onFailure { Log.w(TAG, "rewrite failed", it) }.getOrNull()
        }
    }

    private val catchUpInstruction = SystemInstruction(
        "You help someone catch up on a conversation they half-missed. Use only facts stated in the " +
            "transcript. Never invent names, dates, or numbers. Be brief and concrete."
    )

    /**
     * Abstractive Catch-Up with Gemini Nano. Lines are tagged so the UI can colour decisions,
     * actions and open questions. Falls back to null (caller keeps the extractive summary).
     */
    suspend fun catchUp(
        turns: List<YapTranscriptTurn>,
        window: YapCatchUpWindow,
        nowMillis: Long = System.currentTimeMillis(),
    ): YapCatchUpSummary? {
        if (!isReady) return null
        val filtered = YapQuickRecapEngine.filterAndDeduplicate(turns, window, nowMillis)
        if (filtered.isEmpty()) return null
        val transcript = filtered.joinToString("\n") { "${it.speaker}: ${it.text.trim()}" }.takeLast(6_000)
        val prompt = """
            Transcript from the last ${window.displayTitle}:
            $transcript

            Reply in exactly this format, with no other text:
            Headline: <at most 8 words>
            - Decision: <what was decided>
            - Action: <who will do what>
            - Question: <what is still open>
            - Context: <other key point>
            Use 2 to 4 bullet lines and only the kinds that actually occur. Each bullet under 20 words.
        """.trimIndent()

        val text = withTimeoutOrNull(25_000) {
            runCatching {
                model().generateContent(
                    generateContentRequest(catchUpInstruction, TextPart(prompt)) {
                        temperature = 0.2f
                        topK = 16
                        maxOutputTokens = 256
                    }
                ).candidates.firstOrNull()?.text
            }.onFailure { Log.w(TAG, "catch-up failed", it) }.getOrNull()
        } ?: return null

        var headline: String? = null
        val bullets = ArrayList<String>()
        for (raw in text.lines()) {
            val line = raw.trim().trimStart('-', '•', '*', ' ')
            if (line.isBlank()) continue
            when {
                line.startsWith("Headline:", ignoreCase = true) -> headline = line.substringAfter(':').trim()
                line.startsWith("Decision:", ignoreCase = true) -> bullets += "Decision: " + line.substringAfter(':').trim()
                line.startsWith("Action:", ignoreCase = true) -> bullets += "Action: " + line.substringAfter(':').trim()
                line.startsWith("Question:", ignoreCase = true) -> bullets += "Open Q: " + line.substringAfter(':').trim()
                line.startsWith("Context:", ignoreCase = true) -> bullets += line.substringAfter(':').trim()
            }
        }
        if (bullets.isEmpty()) return null

        val base = YapQuickRecapEngine.summarize(turns, window, nowMillis)
        return base.copy(
            headline = headline?.takeIf { it.isNotBlank() } ?: base.headline,
            bullets = bullets.take(4),
            engineDescription = "Gemini Nano · on-device",
        )
    }
}
