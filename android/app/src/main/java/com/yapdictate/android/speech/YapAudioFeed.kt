package com.yapdictate.android.speech

import android.annotation.SuppressLint
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.MediaRecorder
import android.os.ParcelFileDescriptor
import android.os.SystemClock
import android.system.ErrnoException
import android.system.Os
import android.system.OsConstants
import android.util.Log
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import kotlin.math.log10
import kotlin.math.sqrt

/**
 * Yap owns the microphone: 16 kHz mono PCM from AudioRecord is
 *  1) streamed into the speech recognizer through a pipe (RecognizerIntent.EXTRA_AUDIO_SOURCE),
 *  2) kept in a rolling buffer so we can work out *who* said each utterance,
 *  3) watched by a voice-activity detector that marks utterance boundaries (the pauses where
 *     people hand over), so each recognized utterance maps to exactly one stretch of audio.
 *
 * The pipe is written from its own thread, so a slow recognizer can never stall capture; on a
 * boundary the next pipe is opened immediately and audio queues in it until the recognizer's next
 * session starts reading.
 */
class YapAudioFeed(
    private val stereo: Boolean = false,
    /** How far behind the recognizer may fall before the oldest audio is dropped. */
    queueSeconds: Int = 8,
) {
    companion object {
        const val SAMPLE_RATE = 16_000

        /** How many times faster than speech a recording is played to the recognizer. */
        const val CATCH_UP = 4f

        /** The read end of a pipe with just [samples] in it. */
        fun pipeOf(samples: ShortArray, speed: Float, ready: () -> Boolean): ParcelFileDescriptor {
            val (read, write) = ParcelFileDescriptor.createPipe()
            Thread({ Sink(write, speed, ready).run { write(bytesOf(samples)); close() } }, "yap-replay").start()
            return read
        }

        private fun bytesOf(samples: ShortArray) = ByteArray(samples.size * 2) { i ->
            (samples[i / 2].toInt() shr (8 * (i % 2))).toByte()
        }

        private const val FRAME = 320 // 20 ms
        private const val BUFFER_SECONDS = 90
        private const val TAG = "YapAudioFeed"

        // Utterance segmentation (frames of 20 ms)
        private const val START_FRAMES = 3         // 60 ms of speech starts an utterance
        private const val END_SILENCE_FRAMES = 17  // ~340 ms pause ends it
        private const val MIN_UTTERANCE_FRAMES = 30 // ≥ 0.6 s, else keep going
        private const val MAX_UTTERANCE_FRAMES = 600 // 12 s hard cut
    }

    private val ring = ShortArray(SAMPLE_RATE * BUFFER_SECONDS)
    /** The second microphone, kept only for working out where a voice came from. */
    private val ring2: ShortArray? = if (stereo) ShortArray(SAMPLE_RATE * BUFFER_SECONDS) else null
    @Volatile private var channels = 1
    /** Total samples ever captured; ring index = written % ring.size. */
    @Volatile var written = 0L
        private set

    @Volatile private var running = false
    private var record: AudioRecord? = null
    private var captureThread: Thread? = null
    private var writerThread: Thread? = null
    /** Counts recordings, so a writer still draining the last one keeps its hands off this one. */
    @Volatile private var recording = 0

    private sealed interface Item
    private class Chunk(val bytes: ByteArray) : Item
    private class SwitchTo(val out: Sink?) : Item

    /**
     * The writing end of a recognizer's pipe. A recognizer that turns a session down may keep the
     * other end open without ever reading it, and a plain write would wait on it for good, with
     * all later audio stuck behind. This one gives up when told to, or when nothing moves.
     *
     * It also takes its time: a recognizer handed ten seconds of audio at once overflows and stops,
     * and one that isn't [ready] yet keeps only the last second or so of what it's given.
     */
    private class Sink(private val pipe: ParcelFileDescriptor, private val speed: Float, private val ready: () -> Boolean) {
        @Volatile var abandoned = false
        private var startedAt = 0L
        private var written = 0L

        init {
            runCatching { Os.fcntlInt(pipe.fileDescriptor, OsConstants.F_SETFL, OsConstants.O_NONBLOCK) }
        }

        /** False once there's no point in writing more. */
        fun write(bytes: ByteArray): Boolean {
            if (startedAt == 0L) {
                val askedAt = SystemClock.elapsedRealtime()
                while (!ready() && !abandoned && SystemClock.elapsedRealtime() - askedAt < READY_MS) Thread.sleep(WAIT_MS.toLong())
                startedAt = SystemClock.elapsedRealtime()
            }
            var at = 0
            var stuckMs = 0
            while (at < bytes.size) {
                if (abandoned || stuckMs >= STUCK_MS) return false
                val ahead = (written / BYTES_PER_MS - HEAD_START_MS) / speed - (SystemClock.elapsedRealtime() - startedAt)
                if (ahead > 0) {
                    Thread.sleep(ahead.toLong().coerceIn(1, 100))
                    continue
                }
                try {
                    val n = Os.write(pipe.fileDescriptor, bytes, at, minOf(bytes.size - at, SLICE))
                    at += n
                    written += n
                    stuckMs = 0
                } catch (e: ErrnoException) {
                    if (e.errno != OsConstants.EAGAIN) return false
                    Thread.sleep(WAIT_MS.toLong())
                    stuckMs += WAIT_MS
                }
            }
            return true
        }

        fun close() { runCatching { pipe.close() } }

        private companion object {
            const val BYTES_PER_MS = SAMPLE_RATE * 2 / 1000f
            const val SLICE = SAMPLE_RATE * 2 / 10 // a tenth of a second
            const val HEAD_START_MS = 300
            const val READY_MS = 2_000
            const val WAIT_MS = 10
            const val STUCK_MS = 10_000
        }
    }
    private val queue = LinkedBlockingQueue<Item>(SAMPLE_RATE / FRAME * queueSeconds)
    private var pendingRead: ParcelFileDescriptor? = null
    /** The newest pipe, and the ones before it that may still be draining. */
    private val sinks = ArrayList<Sink>()

    /** Opens the next pipe. Unless [draining], whoever read the earlier ones is done with them. */
    private fun openPipe(draining: Boolean, speed: Float = CATCH_UP, ready: () -> Boolean = { true }): ParcelFileDescriptor {
        val (read, write) = ParcelFileDescriptor.createPipe()
        if (!draining) abandonAllBut(null)
        val sink = Sink(write, speed, ready)
        sinks += sink
        queue.offer(SwitchTo(sink))
        return read
    }

    private fun abandonAllBut(keep: Sink?) {
        sinks.forEach { if (it !== keep) it.abandoned = true }
        sinks.removeAll { it !== keep }
    }

    /** Latest frame level on the recognizer's familiar ~[-2, 10] dB scale. */
    @Volatile var levelDb = -2f
        private set
    var onLevel: ((Float) -> Unit)? = null
    /** Called (capture thread) when an utterance ends: sample range [start, end). */
    var onUtterance: ((LongRange) -> Unit)? = null
    /** Every frame in order, on the capture thread, for something other than the recognizer to read. */
    var onAudio: ((ShortArray) -> Unit)? = null
    /** Held for each frame, so [replay] misses none and repeats none. */
    private val frame = Any()
    private var piping = true

    val isRunning: Boolean get() = running

    fun start(): Boolean = start(pipe = true)

    /** Without [pipe], audio only goes to [onAudio] until [replay]. */
    @SuppressLint("MissingPermission")
    fun start(pipe: Boolean): Boolean {
        if (running) return true
        piping = pipe
        val r = (if (stereo) open(AudioFormat.CHANNEL_IN_STEREO) else null) ?: open(AudioFormat.CHANNEL_IN_MONO)
        if (r == null) {
            Log.w(TAG, "AudioRecord init failed")
            return false
        }
        channels = r.channelCount
        record = r
        running = true
        val current = ++recording
        synchronized(this) { abandonAllBut(null) }
        queue.clear()
        r.startRecording()
        captureThread = Thread({ captureLoop(r) }, "yap-audio").apply { priority = Thread.MAX_PRIORITY; start() }
        writerThread = Thread({ writerLoop(current) }, "yap-audio-pipe").apply { start() }
        Log.d(TAG, "capturing channels=$channels")
        return true
    }

    @SuppressLint("MissingPermission")
    private fun open(mask: Int): AudioRecord? {
        val minBuf = AudioRecord.getMinBufferSize(SAMPLE_RATE, mask, AudioFormat.ENCODING_PCM_16BIT)
        if (minBuf <= 0) return null
        val r = runCatching {
            AudioRecord(
                MediaRecorder.AudioSource.VOICE_RECOGNITION, SAMPLE_RATE, mask,
                AudioFormat.ENCODING_PCM_16BIT, maxOf(minBuf, FRAME * 4 * 16)
            )
        }.getOrNull() ?: return null
        if (r.state == AudioRecord.STATE_INITIALIZED) return r
        r.release()
        return null
    }

    // ---- capture + VAD ----

    private var noiseDb = 60f
    private var speechRun = 0
    private var silenceRun = 0
    private var inUtterance = false
    private var utteranceStart = 0L
    private var utteranceFrames = 0

    private fun captureLoop(r: AudioRecord) {
        val ch = channels
        val raw = ShortArray(FRAME * ch)
        while (running) {
            val n = r.read(raw, 0, raw.size) / ch
            if (n <= 0) continue
            var sum = 0.0
            val bytes = ByteArray(n * 2)
            val samples = ShortArray(n)
            for (i in 0 until n) {
                val s = raw[i * ch]
                val at = ((written + i) % ring.size).toInt()
                ring[at] = s
                samples[i] = s
                if (ch == 2) ring2?.set(at, raw[i * 2 + 1])
                sum += s.toDouble() * s
                bytes[i * 2] = (s.toInt() and 0xff).toByte()
                bytes[i * 2 + 1] = ((s.toInt() shr 8) and 0xff).toByte()
            }
            val frameStart = written
            written += n
            val db = (20 * log10(sqrt(sum / n).coerceAtLeast(1.0))).toFloat()
            levelDb = ((db - 30) / 4).coerceIn(-2f, 10f)
            onLevel?.invoke(levelDb)
            synchronized(frame) {
                onAudio?.invoke(samples)
                if (piping && !queue.offer(Chunk(bytes))) {
                    queue.poll() // recognizer fell far behind: drop the oldest audio rather than stall
                    queue.offer(Chunk(bytes))
                }
            }
            vad(db, frameStart)
        }
    }

    private fun vad(db: Float, frameStart: Long) {
        // Noise floor: falls fast, rises slowly.
        noiseDb += (db - noiseDb) * (if (db < noiseDb) 0.3f else 0.005f)
        val speech = db > noiseDb + 9f && db > 38f
        if (speech) {
            speechRun++
            silenceRun = 0
        } else {
            silenceRun++
            speechRun = 0
        }
        if (!inUtterance) {
            if (speechRun >= START_FRAMES) {
                inUtterance = true
                utteranceStart = (frameStart - FRAME * (START_FRAMES + 5)).coerceAtLeast(0) // a little lead-in
                utteranceFrames = START_FRAMES
            }
            return
        }
        utteranceFrames++
        val ended = (silenceRun >= END_SILENCE_FRAMES && utteranceFrames >= MIN_UTTERANCE_FRAMES) ||
            utteranceFrames >= MAX_UTTERANCE_FRAMES
        if (ended) {
            inUtterance = false
            val end = written - FRAME * (silenceRun / 2) // keep a bit of the trailing pause
            onUtterance?.invoke(utteranceStart until end)
        }
    }

    // ---- pipe to the recognizer ----

    private fun writerLoop(mine: Int) {
        var out: Sink? = null
        while (recording == mine && (running || queue.isNotEmpty())) {
            val item = queue.poll(200, TimeUnit.MILLISECONDS) ?: continue
            when (item) {
                is SwitchTo -> {
                    out?.close()
                    out = item.out
                }
                is Chunk -> if (out?.write(item.bytes) == false) {
                    out.close()
                    out = null
                }
            }
        }
        out?.close()
    }

    /**
     * The read end for the next recognizer session. If a boundary already opened the next pipe,
     * that one is returned (it may already hold queued audio), so nothing is lost between sessions.
     */
    @Synchronized
    fun newSession(): ParcelFileDescriptor {
        pendingRead?.let {
            pendingRead = null
            abandonAllBut(sinks.lastOrNull())
            return it
        }
        return openPipe(draining = false)
    }

    /** The read end of a pipe with [earlier] in it once the recognizer is [ready], and then everything from this moment on. */
    @Synchronized
    fun replay(speed: Float, ready: () -> Boolean, earlier: () -> ShortArray): ParcelFileDescriptor {
        synchronized(frame) {
            while (true) (queue.poll() ?: break).let { if (it is SwitchTo) it.out?.close() }
            val read = openPipe(draining = false, speed, ready)
            queue.offer(Chunk(bytesOf(earlier())))
            piping = true
            return read
        }
    }

    /**
     * End the current recognizer session at this point in the stream (it sees end-of-audio and
     * finalizes), and start filling the next session's pipe right away.
     */
    @Synchronized
    fun rotate() {
        runCatching { pendingRead?.close() }
        pendingRead = openPipe(draining = true)
    }

    /** Copy captured audio between two absolute sample positions (clamped to what's buffered). */
    fun slice(from: Long, to: Long): ShortArray = slice(ring, from, to)

    /** The same stretch from the second microphone, or null when only one is available. */
    fun sliceSecond(from: Long, to: Long): ShortArray? = if (channels == 2) ring2?.let { slice(it, from, to) } else null

    private fun slice(ring: ShortArray, from: Long, to: Long): ShortArray {
        val end = minOf(to, written)
        val start = maxOf(from, end - ring.size + FRAME, 0L)
        if (end <= start) return ShortArray(0)
        val out = ShortArray((end - start).toInt())
        for (i in out.indices) out[i] = ring[((start + i) % ring.size).toInt()]
        return out
    }

    fun stop() {
        if (!running) return
        running = false
        queue.offer(SwitchTo(null))
        captureThread?.join(300)
        // It drains what's left by itself; the recognizer may need a while to take it.
        writerThread?.join(50)
        captureThread = null
        writerThread = null
        synchronized(this) {
            runCatching { pendingRead?.close() }
            pendingRead = null
        }
        record?.let { runCatching { it.stop() }; it.release() }
        record = null
        inUtterance = false
        Log.d(TAG, "stopped")
    }

    /**
     * Stop, and forget what was recorded. Unlike after [stop], nothing that's still waiting goes
     * down a pipe any more, and there's nothing left to [replay].
     */
    fun discard() {
        onAudio = null
        synchronized(this) { abandonAllBut(null) }
        stop()
        while (true) (queue.poll() ?: break).let { if (it is SwitchTo) it.out?.close() }
        ring.fill(0)
        ring2?.fill(0)
    }

    /** Absolute sample position for "now". */
    fun now(): Long = written
}
