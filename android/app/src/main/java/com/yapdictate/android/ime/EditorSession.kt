package com.yapdictate.android.ime

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.job
import kotlinx.coroutines.launch
import kotlinx.coroutines.plus

/**
 * One stay in one field: from the moment the app hands the keyboard an editor until it starts over,
 * finishes, or gives way to another. What was begun here (a dictation, a swipe, suggestions) holds
 * on to it, and asks it, not whichever field is in front by then, what may be done with the result.
 *
 * Once it's over it allows nothing at all, so whatever comes in late has nowhere to go.
 */
class EditorSession internal constructor(
    /** Never used twice. */
    val id: Long,
    private val info: FieldInfo,
    private val connection: Any?,
    internal val scope: CoroutineScope,
    private val isInFront: (EditorSession, connection: Any?) -> Boolean,
) {
    val isCurrent: Boolean get() = isInFront(this, connection)

    val mayDictate: Boolean get() = isCurrent && !info.isPassword
    val maySuggest: Boolean get() = isCurrent && info.allowSuggestions
    val mayLearn: Boolean get() = isCurrent && info.allowLearning
    /** History, and with it the clipboard, widgets, the Mac's copy and anything else that lasts. */
    val mayKeep: Boolean get() = isCurrent && !info.keepsNothing
    val mayUseCloud: Boolean get() = isCurrent && !info.forbidsCloudSpeech

    /** Does [work], and goes no further if the field has changed in the meantime. */
    suspend fun <T> still(work: suspend () -> T): T {
        val done = work()
        if (!isCurrent) throw CancellationException("another field")
        return done
    }

    /** Runs [work] for as long as this lasts. */
    fun launch(work: suspend (EditorSession) -> Unit): Job = scope.launch {
        if (isCurrent) work(this@EditorSession)
    }
}

/**
 * Which editor the keyboard is in. Main thread only.
 *
 * @param connection the connection to the app as it is right now. A session is only current while
 *   that is the very one it began with.
 */
class EditorSessions(private val parent: CoroutineScope, private val connection: () -> Any?) {
    private var last = 0L

    /** Never null: between two fields it's one that allows nothing. */
    var current: EditorSession = open(NoField, null)
        private set
    private var inField = false

    /** Another field, or the same one again: everything begun before is over. */
    fun enter(field: FieldInfo): EditorSession {
        leave()
        inField = true
        return open(field, connection()).also { current = it }
    }

    /** Out of the field, with none to go to yet. */
    fun leave() {
        inField = false
        current.scope.cancel()
    }

    private fun open(field: FieldInfo, connection: Any?) = EditorSession(
        ++last, field, connection,
        scope = parent + SupervisorJob(parent.coroutineContext.job),
        isInFront = { session, its -> inField && session === current && this.connection() === its },
    )

    private companion object {
        val NoField = FieldInfo(
            isPassword = true, isIncognito = true, isUnsuggested = true,
            allowSuggestions = false, allowAutocorrect = false, allowGlide = false, allowLearning = false,
        )
    }
}

/** The dictation going on in the keyboard, and the one field it was started for. */
class DictationTicket(val editor: EditorSession) {
    /** The words have been dealt with; nothing that comes after counts. */
    private var spent = false

    val isGood: Boolean get() = !spent && editor.isCurrent

    /** What to do with the finished words: once, and only in the field they were spoken for. */
    fun redeem(deliver: (EditorSession) -> Unit): Boolean {
        if (!isGood) return false
        spent = true
        deliver(editor)
        return true
    }
}
