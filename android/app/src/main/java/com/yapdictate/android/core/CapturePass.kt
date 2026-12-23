package com.yapdictate.android.core

/**
 * One run of ambient or meeting capture, and its right to write down what it hears. It ends when
 * capture does or when Privacy Lock comes on, and never starts again: words still on their way by
 * then are dropped, even if the lock is off again when they arrive.
 */
class CapturePass internal constructor(private val lock: Any, private val valid: () -> Boolean) {
    /** Guarded by [lock], like everything [valid] looks at. */
    private var ended = false

    val isOpen: Boolean get() = synchronized(lock) { !ended && valid() }

    /** Waits for a [keep] that's going on. Once this returns, nothing more is kept. */
    fun end() = synchronized(lock) { ended = true }

    /** Saves or shares something heard. Neither Privacy Lock nor [end] can come halfway through. Null if it's too late. */
    fun <T : Any> keep(save: () -> T?): T? = synchronized(lock) { if (isOpen) save() else null }
}
