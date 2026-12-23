package com.yapdictate.android.speech

import kotlin.math.PI
import kotlin.math.cos
import kotlin.math.hypot
import kotlin.math.sin

/**
 * Which way a voice came from, using the phone's top and bottom microphones. Sound reaches the
 * nearer mic first; [lag] is that head start in samples (about 2 cm of path each at 16 kHz).
 */
data class Bearing(val lag: Float, val confidence: Float)

/** GCC-PHAT: finds the delay that best lines the two mics up, ignoring how loud each frequency is. */
object MicDirection {
    private const val N = 512
    private const val HOP = 256
    private const val MAX_LAG = 8f       // the mics are ~14 cm apart: at most ~6.6 samples
    private const val LAG_STEP = 0.125f
    private const val MIN_FRAMES = 6
    /**
     * Below this the room's echo is louder than any one direction. On a Pixel 9 Pro, repeats of the
     * same source agree to 0.1 samples at 0.37 but scatter by 5 at 0.23.
     */
    const val MIN_CONFIDENCE = 0.3f

    private val window = FloatArray(N) { (0.5 - 0.5 * cos(2 * PI * it / N)).toFloat() }
    // 300 Hz – 4 kHz: where speech is, in 31 Hz bins.
    private const val LOW = 10
    private const val HIGH = 128

    fun estimate(a: ShortArray, b: ShortArray): Bearing? {
        val n = minOf(a.size, b.size)
        if (n < N || (0 until n).all { a[it] == b[it] }) return null // one mic copied to both channels
        val frames = (n - N) / HOP + 1
        val energy = DoubleArray(frames) { f ->
            var s = 0.0
            for (i in f * HOP until f * HOP + N) s += a[i].toDouble() * a[i]
            s
        }
        val cutoff = energy.max() * 0.05 // skip pauses inside the utterance
        val re = DoubleArray(HIGH + 1)
        val im = DoubleArray(HIGH + 1)
        var used = 0
        val ar = FloatArray(N); val ai = FloatArray(N)
        for (f in 0 until frames) {
            if (energy[f] < cutoff || energy[f] == 0.0) continue
            // Two real signals in one complex FFT.
            for (i in 0 until N) {
                ar[i] = a[f * HOP + i] * window[i]
                ai[i] = b[f * HOP + i] * window[i]
            }
            fft(ar, ai)
            for (k in LOW..HIGH) {
                val m = N - k
                val xr = (ar[k] + ar[m]) / 2; val xi = (ai[k] - ai[m]) / 2
                val yr = (ai[k] + ai[m]) / 2; val yi = (ar[m] - ar[k]) / 2
                val cr = xr * yr + xi * yi
                val ci = xi * yr - xr * yi
                val mag = hypot(cr, ci)
                if (mag > 0f) { re[k] += (cr / mag).toDouble(); im[k] += (ci / mag).toDouble() }
            }
            used++
        }
        if (used < MIN_FRAMES) return null
        var bestLag = 0f
        var best = -1.0
        var lag = -MAX_LAG
        while (lag <= MAX_LAG) {
            var r = 0.0
            for (k in LOW..HIGH) {
                val w = 2 * PI * k * lag / N
                r += re[k] * cos(w) + im[k] * sin(w)
            }
            if (r > best) { best = r; bestLag = lag }
            lag += LAG_STEP
        }
        return Bearing(bestLag, (best / (used * (HIGH - LOW + 1))).toFloat())
    }

    /** In-place radix-2 FFT. */
    private fun fft(re: FloatArray, im: FloatArray) {
        var j = 0
        for (i in 1 until N) {
            var bit = N shr 1
            while (j and bit != 0) { j = j xor bit; bit = bit shr 1 }
            j = j or bit
            if (i < j) { val r = re[i]; re[i] = re[j]; re[j] = r; val q = im[i]; im[i] = im[j]; im[j] = q }
        }
        var len = 2
        while (len <= N) {
            val ang = -2 * PI / len
            for (k in 0 until len / 2) {
                val wr = cos(ang * k).toFloat(); val wi = sin(ang * k).toFloat()
                var i = k
                while (i < N) {
                    val o = i + len / 2
                    val tr = re[o] * wr - im[o] * wi
                    val ti = re[o] * wi + im[o] * wr
                    re[o] = re[i] - tr; im[o] = im[i] - ti
                    re[i] += tr; im[i] += ti
                    i += len
                }
            }
            len = len shl 1
        }
    }
}
