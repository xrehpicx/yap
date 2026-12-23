package com.yapdictate.android.gestures

import kotlin.math.abs

/**
 * Works out how the phone is being held from gravity (m/s², phone axes: x right, y up, z out of
 * the screen) and the proximity sensor. Pure logic; [YapGestures] feeds it.
 *
 * Raised = you were looking at the screen, and within a moment it's upright, turned sideways and
 * covered. Needing that sequence is what keeps pockets, bags and tables from triggering it.
 */
class PoseDetector {
    enum class Event { Raised, Lowered, FaceDown, FaceUp }

    private var near = false
    private var nearSince = NEVER
    private var farSince = NEVER
    private var sawFar = false
    private var lastViewingAt = NEVER
    private var raised = false

    private var faceDown: Boolean? = null
    private var faceCandidate = false
    private var faceCandidateSince = NEVER

    fun proximity(isNear: Boolean, t: Long) {
        if (!isNear) sawFar = true
        if (isNear == near && (nearSince != NEVER || farSince != NEVER)) return
        near = isNear
        if (isNear) nearSince = t else farSince = t
    }

    fun gravity(x: Float, y: Float, z: Float, t: Long): Event? {
        face(z, t)?.let { return it }

        if (raised) {
            val away = !near && t - farSince >= LOWER_AFTER_MS
            if (away || faceDown == true) {
                raised = false
                return Event.Lowered
            }
            return null
        }
        if (!near && z > VIEWING_Z && y > -1f) lastViewingAt = t

        val atEar = y > EAR_MIN_Y && abs(z) < EAR_MAX_Z
        val coveredJustNow = near && sawFar && t - nearSince >= RAISE_AFTER_MS
        val cameFromViewing = lastViewingAt != NEVER && nearSince - lastViewingAt in 0..LIFT_WINDOW_MS
        if (atEar && coveredJustNow && cameFromViewing && t - nearSince <= LIFT_WINDOW_MS) {
            raised = true
            return Event.Raised
        }
        return null
    }

    private fun face(z: Float, t: Long): Event? {
        val down = when {
            z < FACE_DOWN_Z -> true
            z > FACE_UP_Z -> false
            else -> return null // in between: keep whatever we last settled on
        }
        if (faceCandidateSince == NEVER || down != faceCandidate) {
            faceCandidate = down
            faceCandidateSince = t
        }
        if (down == faceDown || t - faceCandidateSince < SETTLE_MS) return null
        val known = faceDown != null
        faceDown = down
        // The very first reading isn't a flip: a phone already lying face down stays as it is.
        return if (!known) null else if (down) Event.FaceDown else Event.FaceUp
    }

    private companion object {
        const val NEVER = Long.MIN_VALUE / 2
        const val VIEWING_Z = 3f
        const val EAR_MIN_Y = 2f
        const val EAR_MAX_Z = 5f
        const val RAISE_AFTER_MS = 200L
        const val LOWER_AFTER_MS = 250L
        const val LIFT_WINDOW_MS = 1_800L
        const val FACE_DOWN_Z = -8.3f
        const val FACE_UP_Z = -5f
        const val SETTLE_MS = 400L
    }
}
