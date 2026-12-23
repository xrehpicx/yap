package com.yapdictate.android.core

/**
 * One run of ambient or meeting capture, and its right to write down what it hears. It ends when
 * capture does or when Privacy Lock comes on, and never starts again: words still on their way by
 * then are dropped, even if the lock is off again when they arrive.
 */
class CapturePass internal constructor(private val lock: Any, private val valid: () -> Boolean) {
    @Volatile private var ended = false

    val isOpen: Boolean get() = !ended && synchronized(lock) { valid() }

    fun end() {
        ended = true
    }

    /** Saves or shares something heard. Privacy Lock can't come on halfway through. Null if it's too late. */
    fun <T : Any> keep(save: () -> T?): T? = synchronized(lock) { if (isOpen) save() else null }
}
