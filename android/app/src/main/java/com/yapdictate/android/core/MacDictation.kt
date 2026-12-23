package com.yapdictate.android.core

import android.os.Build
import android.os.SystemClock
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.runInterruptible
import kotlinx.coroutines.withContext
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import java.util.Base64
import java.util.UUID
import kotlin.math.log10
import kotlin.math.sqrt

@Serializable
internal data class MacStreamChunk(
    val sessionId: String,
    val seq: Int,
    val mode: String = "dictation",
    val format: String = "pcm16k",
    val sampleRate: Int = MacDictation.SAMPLE_RATE,
    val audioBase64: String,
    /** False lets the Mac pass over silence. */
    val isSpeech: Boolean,
)

/** [partialText]: what the take so far reads as. It may still change. */
@Serializable
internal data class MacStreamHeard(val sessionId: String, val seq: Int, val partialText: String? = null)

/**
 * [applyPolish] stays off: it has the Mac's language model read the text over, which takes seconds
 * where the words take a fifth of one. The phone has its own polish for afterwards.
 */
@Serializable
internal data class MacStreamFinish(val sessionId: String, val mode: String = "dictation", val applyPolish: Boolean = false)

@Serializable
internal data class MacStreamText(val rawText: String? = null)

@Serializable
internal data class MacStreamCancel(val sessionId: String)

/**
 * One dictation on its way to the paired Mac, a second at a time (`/v1/compute/stream/…`), with
 * the words the Mac has so far coming back as you speak.
 *
 * The Mac holds a minute of audio at most, so a longer dictation goes as several takes, each cut
 * at a pause. The first thing that goes wrong ends it, whatever it is: the Mac's owner started
 * dictating there, the Wi-Fi went. Nothing has to be said again: [unread] is all the audio the Mac
 * never gave the final words for, for the phone to read itself.
 */
internal class MacDictation(
    scope: CoroutineScope,
    /** Asks the Mac and waits: path, body, and how long to wait. Throws if there's no good answer. */
    private val ask: (path: String, body: String, timeoutMs: Int) -> String,
    /** All the words so far. Any thread. */
    private val onWords: (String) -> Unit,
    /** The dictation is written. */
    private val onDone: (String) -> Unit,
    private val onFailed: (Exception) -> Unit,
) {
    private class Piece(val samples: ShortArray, val speech: Boolean, val endsTake: Boolean)

    private val lock = Any()
    private val pending = ArrayList<ShortArray>()
    private var pendingSize = 0
    /** Cut but not finished with: the pieces of every take the Mac hasn't given the text of. */
    private val kept = ArrayDeque<Piece>()
    private var takeSize = 0
    private val pieces = Channel<Piece>(Channel.UNLIMITED)

    private val takes = ArrayList<String>()
    private var sessionId = UUID.randomUUID().toString()
    private var seq = 0
    private var sent = 0
    @Volatile private var over = false

    /** The words of the takes the Mac has finished with. */
    val written: String get() = synchronized(lock) { takes.joinToString(" ") }

    private val job: Job = scope.launch(Dispatchers.IO) {
        try {
            for (first in pieces) {
                // If the Mac has fallen behind, everything that's waiting goes at once.
                val batch = arrayListOf(first)
                while (!batch.last().endsTake && batch.size < BATCH) batch += pieces.tryReceive().getOrNull() ?: break
                send(batch)
                if (batch.last().endsTake) finishTake()
            }
            if (seq > 0) finishTake()
            over = true
            onDone(written)
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            over = true
            onFailed(e)
            drop()
        }
    }

    // ---------- audio in ----------

    /** The next audio off the microphone: 16 kHz mono. Returns at once. */
    fun append(samples: ShortArray) = synchronized(lock) {
        pending += samples
        pendingSize += samples.size
        if (pendingSize >= PIECE) cut()
    }

    /** All the audio the Mac hasn't given the final words for, from its first sample to the newest. */
    fun unread(): ShortArray = synchronized(lock) { join(kept.map { it.samples } + pending) }

    /** The audio is all in: send what's left and ask for the text. */
    fun finish() {
        synchronized(lock) {
            // Less than this holds no word, and the Mac refuses it.
            if (pendingSize >= SAMPLE_RATE / 10) cut(last = true)
        }
        pieces.close()
    }

    /** Thrown away, or read elsewhere: the Mac forgets what it holds. */
    fun cancel(scope: CoroutineScope) {
        if (over) return
        over = true
        job.cancel()
        scope.launch(Dispatchers.IO) { drop() }
    }

    private fun cut(last: Boolean = false) {
        val samples = join(pending)
        pending.clear()
        pendingSize = 0
        takeSize += samples.size
        val quiet = loudness(samples, samples.size - SAMPLE_RATE * 3 / 10) < QUIET_DB
        val endsTake = !last && (takeSize >= LONGEST_TAKE || takeSize >= LONG_TAKE && quiet)
        if (endsTake) takeSize = 0
        val piece = Piece(samples, loudness(samples, 0) >= QUIET_DB, endsTake)
        kept += piece
        pieces.trySend(piece)
    }

    // ---------- the Mac ----------

    private suspend fun send(batch: List<Piece>) {
        val samples = join(batch.map { it.samples })
        val audio = ByteArray(samples.size * 2)
        for (i in samples.indices) {
            audio[i * 2] = samples[i].toByte()
            audio[i * 2 + 1] = (samples[i].toInt() shr 8).toByte()
        }
        val body = json.encodeToString(
            MacStreamChunk.serializer(), MacStreamChunk(sessionId, seq, audioBase64 = Base64.getEncoder().encodeToString(audio), isSpeech = batch.any { it.speech })
        )
        // Once more if it goes astray: the Mac takes each piece once, however often it comes.
        val answer = try {
            request(CHUNK, body, PIECE_TIMEOUT_MS)
        } catch (e: java.io.IOException) {
            request(CHUNK, body, PIECE_TIMEOUT_MS)
        }
        val heard = json.decodeFromString(MacStreamHeard.serializer(), answer)
        check(heard.sessionId == sessionId) { "an answer to another dictation" }
        if (heard.seq == seq && !heard.partialText.isNullOrBlank()) {
            onWords((takes + heard.partialText.trim()).joinToString(" "))
        }
        seq++
        sent += samples.size
    }

    private suspend fun finishTake() {
        val body = json.encodeToString(MacStreamFinish.serializer(), MacStreamFinish(sessionId))
        val answer = json.decodeFromString(MacStreamText.serializer(), request(FINISH, body, FINISH_TIMEOUT_MS + sent / SAMPLE_RATE * 50))
        val text = requireNotNull(answer.rawText) { "no text in the answer" }.trim()
        synchronized(lock) {
            if (text.isNotEmpty()) takes += text
            while (kept.isNotEmpty()) if (kept.removeFirst().endsTake) break
        }
        sessionId = UUID.randomUUID().toString()
        seq = 0
        sent = 0
    }

    private suspend fun request(path: String, body: String, timeoutMs: Int): String =
        runInterruptible(Dispatchers.IO) { ask(path, body, timeoutMs) }

    private fun drop() {
        if (seq > 0) runCatching { ask(CANCEL, json.encodeToString(MacStreamCancel.serializer(), MacStreamCancel(sessionId)), PIECE_TIMEOUT_MS) }
    }

    internal companion object {
        const val SAMPLE_RATE = 16_000
        private const val PIECE = SAMPLE_RATE
        /** The Mac takes half a minute in one go; this leaves room. */
        private const val BATCH = 15
        /** The Mac refuses more than 60 s in one take. */
        private const val LONG_TAKE = 40 * SAMPLE_RATE
        private const val LONGEST_TAKE = 56 * SAMPLE_RATE
        private const val QUIET_DB = 42f

        const val CHUNK = "/v1/compute/stream/chunk"
        const val FINISH = "/v1/compute/stream/finish"
        const val CANCEL = "/v1/compute/stream/cancel"
        private const val PIECE_TIMEOUT_MS = 3_000
        private const val FINISH_TIMEOUT_MS = 5_000

        private val json = Json { ignoreUnknownKeys = true; encodeDefaults = true; explicitNulls = false }

        private fun join(parts: List<ShortArray>): ShortArray {
            val all = ShortArray(parts.sumOf { it.size })
            var at = 0
            for (part in parts) {
                part.copyInto(all, at)
                at += part.size
            }
            return all
        }

        /** The loudest tenth of a second from [from] on, in dB over one step of 16-bit audio. */
        internal fun loudness(samples: ShortArray, from: Int): Float {
            val window = SAMPLE_RATE / 10
            var loudest = 0.0
            var at = from.coerceAtLeast(0)
            while (at < samples.size) {
                val end = minOf(at + window, samples.size)
                var sum = 0.0
                for (i in at until end) sum += samples[i].toDouble() * samples[i]
                loudest = maxOf(loudest, sum / (end - at))
                at = end
            }
            return (20 * log10(sqrt(loudest).coerceAtLeast(1.0))).toFloat()
        }
    }
}

/**
 * Whether the paired Mac can read a dictation right now. Asked ahead of time, while a keyboard or
 * the app is in front, so that starting to talk never waits for the network: if the answer isn't
 * already yes, the phone does the work as it always has.
 */
class YapMacCompute(
    private val client: YapMacSyncClient,
    private val repository: YapRepository,
    private val scope: CoroutineScope,
) {
    @Volatile private var readyAt = NEVER
    @Volatile private var askedAt = NEVER

    /** Before Android 13 the phone couldn't read the recording itself if the Mac let go. */
    private val isWanted: Boolean
        get() = Build.VERSION.SDK_INT >= 33 && repository.settings.value.macDictation && repository.syncState.value.isPaired

    val isReady: Boolean get() = isWanted && SystemClock.elapsedRealtime() - readyAt < TRUSTED_MS

    /** Find out, unless that was only just done. */
    fun check() {
        if (!isWanted || SystemClock.elapsedRealtime() - askedAt < ASK_AGAIN_MS) return
        scope.launch { checkNow() }
    }

    suspend fun checkNow(): Boolean {
        if (!isWanted) return false
        askedAt = SystemClock.elapsedRealtime()
        val ready = withContext(Dispatchers.IO) { client.canDictate() }
        readyAt = if (ready) SystemClock.elapsedRealtime() else NEVER
        return ready
    }

    internal fun open(
        onWords: (String) -> Unit, onDone: (String) -> Unit, onFailed: (Exception) -> Unit,
    ) = MacDictation(
        scope, client::ask, onWords, onDone,
        onFailed = {
            // Not again until it has said it's there; often it's back in a moment.
            readyAt = NEVER
            scope.launch {
                delay(LOOK_AGAIN_MS)
                checkNow()
            }
            onFailed(it)
        },
    )

    internal fun cancel(dictation: MacDictation) = dictation.cancel(scope)

    companion object {
        const val KEEP_FRESH_MS = 45_000L
        private const val TRUSTED_MS = 90_000L
        private const val ASK_AGAIN_MS = 10_000L
        private const val LOOK_AGAIN_MS = 3_000L
        private const val NEVER = -10_000_000L
    }
}
