package com.yapdictate.android.gestures

import android.content.Context
import android.hardware.Sensor
import android.hardware.SensorEvent
import android.hardware.SensorEventListener
import android.hardware.SensorManager
import android.os.PowerManager
import android.os.SystemClock
import android.util.Log
import com.yapdictate.android.core.YapRepository
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlin.math.sqrt

/**
 * Raise to talk and flip to pause, shared by every part of Yap. Sensors run only while something
 * that can use them is on screen or listening.
 */
class YapGestures(
    context: Context,
    private val repository: YapRepository,
    private val scope: CoroutineScope,
) : SensorEventListener {

    interface Target {
        /** Phone went to the ear. Start dictating and return true, or false to pass. */
        fun onRaised(): Boolean = false
        /** Phone came back down. [heardNothing] = it was up for a while in silence: discard. */
        fun onLowered(heardNothing: Boolean) {}
        fun heardAnything(): Boolean = true
        fun onFaceDown() {}
        fun onFaceUp() {}
        /** The phone was moved, so remembered voice directions no longer hold. */
        fun onMoved() {}
    }

    private class Entry(val target: Target, val priority: Int)

    private val sensors = context.getSystemService(SensorManager::class.java)
    private val power = context.getSystemService(PowerManager::class.java)
    private val gravity = sensors.getDefaultSensor(Sensor.TYPE_GRAVITY)
    private val motion = sensors.getDefaultSensor(Sensor.TYPE_LINEAR_ACCELERATION)
    // The wake-up version still reports with the screen off, so flipping back always resumes.
    private val proximity = sensors.getDefaultSensor(Sensor.TYPE_PROXIMITY, true)
        ?: sensors.getDefaultSensor(Sensor.TYPE_PROXIMITY)

    private val entries = ArrayList<Entry>()
    private var pose = PoseDetector()
    private var running = false
    private var raisedBy: Target? = null
    private var silenceGuard: Job? = null
    private var lastMovedAt = 0L

    private val earLock: PowerManager.WakeLock? =
        if (power.isWakeLockLevelSupported(PowerManager.PROXIMITY_SCREEN_OFF_WAKE_LOCK)) {
            power.newWakeLock(PowerManager.PROXIMITY_SCREEN_OFF_WAKE_LOCK, "yap:raise").apply { setReferenceCounted(false) }
        } else null
    private val flipLock = power.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "yap:flip").apply { setReferenceCounted(false) }

    /** The highest [priority] target that accepts a raise gets it. */
    fun attach(target: Target, priority: Int) {
        if (entries.none { it.target === target }) entries += Entry(target, priority)
        entries.sortByDescending { it.priority }
        if (!running && gravity != null && proximity != null) {
            running = true
            pose = PoseDetector()
            sensors.registerListener(this, gravity, 60_000)
            sensors.registerListener(this, proximity, SensorManager.SENSOR_DELAY_NORMAL)
            motion?.let { sensors.registerListener(this, it, 100_000) }
        }
    }

    fun detach(target: Target) {
        if (raisedBy === target) endRaise(heardNothing = false)
        entries.removeAll { it.target === target }
        if (entries.isEmpty() && running) {
            running = false
            sensors.unregisterListener(this)
        }
    }

    override fun onAccuracyChanged(sensor: Sensor?, accuracy: Int) {}

    override fun onSensorChanged(e: SensorEvent) {
        val now = SystemClock.elapsedRealtime()
        when (e.sensor.type) {
            Sensor.TYPE_PROXIMITY -> {
                val near = e.values[0] < minOf(proximity!!.maximumRange, 5f)
                pose.proximity(near, now)
                // Uncovered: stay awake long enough to see which way up the phone now is.
                if (!near) flipLock.acquire(3_000)
            }
            Sensor.TYPE_LINEAR_ACCELERATION -> {
                val a = sqrt(e.values[0] * e.values[0] + e.values[1] * e.values[1] + e.values[2] * e.values[2])
                if (a > 1.5f && now - lastMovedAt > 500) {
                    lastMovedAt = now
                    entries.toList().forEach { it.target.onMoved() }
                }
            }
            Sensor.TYPE_GRAVITY -> pose.gravity(e.values[0], e.values[1], e.values[2], now)?.let(::handle)
        }
    }

    private fun handle(event: PoseDetector.Event) {
        val settings = repository.settings.value
        Log.d(TAG, "pose $event")
        when (event) {
            PoseDetector.Event.Raised -> {
                if (!settings.raiseToTalk || raisedBy != null) return
                val taker = entries.toList().firstOrNull { it.target.onRaised() }?.target ?: return
                raisedBy = taker
                runCatching { earLock?.acquire(10 * 60_000L) }
                silenceGuard = scope.launch {
                    delay(SILENCE_LIMIT_MS)
                    if (raisedBy === taker && !taker.heardAnything()) endRaise(heardNothing = true)
                }
            }
            PoseDetector.Event.Lowered -> endRaise(heardNothing = false)
            PoseDetector.Event.FaceDown -> if (settings.flipToPause) entries.toList().forEach { it.target.onFaceDown() }
            PoseDetector.Event.FaceUp -> entries.toList().forEach { it.target.onFaceUp() }
        }
    }

    private fun endRaise(heardNothing: Boolean) {
        silenceGuard?.cancel()
        silenceGuard = null
        runCatching { if (earLock?.isHeld == true) earLock.release() }
        val taker = raisedBy ?: return
        raisedBy = null
        taker.onLowered(heardNothing)
    }

    companion object {
        private const val TAG = "YapGestures"
        private const val SILENCE_LIMIT_MS = 12_000L
        const val PRIORITY_CAPTURE = 0
        const val PRIORITY_APP = 1
        const val PRIORITY_KEYBOARD = 2
    }
}
