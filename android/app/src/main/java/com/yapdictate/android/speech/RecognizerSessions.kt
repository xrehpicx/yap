package com.yapdictate.android.speech

import android.os.Bundle
import android.speech.RecognitionListener
import androidx.annotation.RequiresApi

/**
 * The recognizers an engine has, and which one it's listening to right now.
 *
 * A recognizer can go on reporting after it's been told to stop, or has said it's done. So every
 * time one is started, a retry included, it gets a new listener with a [generationId] of its own:
 * a [SessionListener] is only heard from that start until the recognizer says it's done, and
 * whatever reaches it later is dropped. Android hands a report to the listener a recognizer has by
 * then, though, so one that may still have words to report is destroyed rather than used for the
 * next dictation, which may be in another field.
 *
 * One that has said its session is over is kept. Destroying a recognizer whose start was refused
 * leaks a session slot in the system's speech service on this platform, and enough of those make it
 * report "busy" to everyone.
 *
 * Main thread only.
 */
internal class RecognizerSessions<R : Any>(
    /** Makes [R] report to a listener for this generation. */
    private val attach: (R, Long) -> Unit,
    private val rest: (R) -> Unit,
    private val destroy: (R) -> Unit,
) {
    private val made = mutableMapOf<SpeechRoute, R>()
    private var generationId = 0L
    /** The current one was started, and hasn't said that it's done. Nothing is heard otherwise. */
    var isRunning = false
        private set

    var current: R? = null
        private set

    fun isCurrent(generation: Long) = isRunning && generation == generationId

    /** Uses the recognizer for [route] from here on, and no other. Null if there isn't one. Not heard until [begin]. */
    fun open(route: SpeechRoute, make: () -> R?): R? {
        close()
        val r = made[route] ?: make()?.also { made[route] = it } ?: return null
        current = r
        return r
    }

    /** The current recognizer is about to be started, for the first time or again: a new generation each time. */
    fun begin() {
        val r = current ?: return
        attach(r, ++generationId)
        isRunning = true
    }

    /** The recognizer said its session is over, one way or another. That's the last it's heard until [begin]. */
    fun over() {
        isRunning = false
    }

    /** Stops listening. Whatever is still on its way won't arrive. */
    fun close() {
        val r = current ?: return
        if (isRunning) return retire()
        current = null
        rest(r)
    }

    /** Stops listening, and never uses this recognizer again. */
    fun retire() {
        val r = current ?: return
        current = null
        isRunning = false
        made.values.remove(r)
        destroy(r)
    }

    /** The dictation was thrown away: nothing that heard any of it is used again, whatever it has said so far. */
    fun retireAll() {
        current = null
        isRunning = false
        val all = made.values.toList()
        made.clear()
        all.forEach(destroy)
    }
}

/** Passes on what a recognizer reports for as long as its generation is the one being listened to. Its end is the last of it. */
internal class SessionListener(
    private val generationId: Long,
    private val sessions: RecognizerSessions<*>,
    private val to: RecognitionListener,
) : RecognitionListener {
    private inline fun pass(last: Boolean = false, report: RecognitionListener.() -> Unit) {
        if (!sessions.isCurrent(generationId)) return
        if (last) sessions.over()
        to.report()
    }

    override fun onReadyForSpeech(params: Bundle?) = pass { onReadyForSpeech(params) }
    override fun onBeginningOfSpeech() = pass { onBeginningOfSpeech() }
    override fun onRmsChanged(rmsdB: Float) = pass { onRmsChanged(rmsdB) }
    override fun onBufferReceived(buffer: ByteArray?) = pass { onBufferReceived(buffer) }
    override fun onEndOfSpeech() = pass { onEndOfSpeech() }
    override fun onPartialResults(partialResults: Bundle?) = pass { onPartialResults(partialResults) }
    override fun onEvent(eventType: Int, params: Bundle?) = pass { onEvent(eventType, params) }
    @RequiresApi(33)
    override fun onSegmentResults(segmentResults: Bundle) = pass { onSegmentResults(segmentResults) }
    @RequiresApi(33)
    override fun onEndOfSegmentedSession() = pass(last = true) { onEndOfSegmentedSession() }
    override fun onResults(results: Bundle?) = pass(last = true) { onResults(results) }
    override fun onError(error: Int) = pass(last = true) { onError(error) }
}
