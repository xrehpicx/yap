package com.yapdictate.android.ime

import android.content.Context
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import java.io.File
import kotlin.math.abs

@Serializable
data class KeyReachStats(
    val hits: Int = 0,
    val misses: Int = 0,
    val stolen: Int = 0,
    /** Normalized horizontal thumb landing offset from key center (-0.4..+0.4). */
    val biasX: Float = 0f,
    /** Normalized vertical thumb landing offset from key center (-0.4..+0.4). */
    val biasY: Float = 0f,
) {
    val total: Int get() = hits + misses
    val missRate: Float get() = if (total == 0) 0f else misses.toFloat() / total.toFloat()
}

@Serializable
private data class ReachProfileFile(
    val stats: Map<String, KeyReachStats> = emptyMap(),
    val displayWeights: Map<String, Float> = emptyMap(),
)

/**
 * Learns your thumb reachability and typo friction on-device to:
 *  1. Adapt invisible touch-target centroids and boundary pull (`effectiveDistanceSq`), and
 *  2. Organically grow hard-to-reach / frequently-missed keys while gently yielding space from
 *     neighboring keys that steal taps — row-normalized so the keyboard stays flush and stable.
 *
 * Anti-seasickness guarantee: visual widths only settle between typing sessions via
 * [commitSessionLayout], never shifting under your thumbs mid-word.
 */
object YapKeyReachability {

    val rows = listOf("qwertyuiop", "asdfghjkl", "zxcvbnm")

    private const val MIN_KEY_WEIGHT = 0.84f
    private const val MAX_KEY_WEIGHT = 1.26f
    private const val MAX_SESSION_DELTA = 0.055f

    private val json = Json {
        ignoreUnknownKeys = true
        encodeDefaults = true
    }

    private val lock = Any()
    private val stats = HashMap<Char, KeyReachStats>()
    private val currentWeights = HashMap<Char, Float>()

    @Volatile private var dirty = false
    @Volatile private var storeFile: File? = null

    private val _displayWeights = MutableStateFlow(uniformWeights())
    val displayWeights: StateFlow<Map<Char, Float>> = _displayWeights.asStateFlow()

    private val _statsSnapshot = MutableStateFlow<Map<Char, KeyReachStats>>(emptyMap())
    val statsSnapshot: StateFlow<Map<Char, KeyReachStats>> = _statsSnapshot.asStateFlow()

    // Track last typed letter + timestamp to detect instant Backspace -> Neighbor repairs.
    private var lastTypedChar: Char? = null
    private var lastTypedAtMs: Long = 0L
    private var deletedNeighborChar: Char? = null
    private var deletedAtMs: Long = 0L

    private val keyCoords: Map<Char, Pair<Float, Float>> = buildMap {
        rows.forEachIndexed { rowIdx, row ->
            val indent = when (rowIdx) {
                1 -> 0.5f
                2 -> 1.5f
                else -> 0f
            }
            row.forEachIndexed { colIdx, c ->
                put(c, (colIdx + indent) to rowIdx.toFloat())
            }
        }
    }

    fun init(context: Context) {
        val file = File(context.applicationContext.filesDir, "yap_store/key_reachability.json")
        storeFile = file
        synchronized(lock) {
            if (file.exists()) {
                runCatching {
                    val loaded = json.decodeFromString<ReachProfileFile>(file.readText())
                    stats.clear()
                    loaded.stats.forEach { (k, v) -> k.singleOrNull()?.let { c -> stats[c] = v } }
                    currentWeights.clear()
                    uniformWeights().forEach { (c, u) -> currentWeights[c] = u }
                    loaded.displayWeights.forEach { (k, w) ->
                        k.singleOrNull()?.let { c -> currentWeights[c] = w.coerceIn(MIN_KEY_WEIGHT, MAX_KEY_WEIGHT) }
                    }
                    normalizeInto(currentWeights)
                }
            } else {
                resetLocked()
            }
            publishLocked()
        }
    }

    fun isNeighbor(a: Char, b: Char): Boolean {
        val ca = keyCoords[a.lowercaseChar()] ?: return false
        val cb = keyCoords[b.lowercaseChar()] ?: return false
        val dx = ca.first - cb.first
        val dy = ca.second - cb.second
        val d2 = dx * dx + dy * dy
        return d2 > 0.01f && d2 <= 2.35f
    }

    /** Record a clean letter tap and update its EWMA touch offset from key center. */
    fun recordTap(ch: Char, touchRoot: Offset, keyBounds: Rect, nowMs: Long = System.currentTimeMillis()) {
        val c = ch.lowercaseChar()
        if (c !in 'a'..'z' || keyBounds.width <= 1f || keyBounds.height <= 1f) return
        val nx = ((touchRoot.x - keyBounds.center.x) / keyBounds.width).coerceIn(-0.45f, 0.45f)
        val ny = ((touchRoot.y - keyBounds.center.y) / keyBounds.height).coerceIn(-0.45f, 0.45f)

        synchronized(lock) {
            val prev = stats[c] ?: KeyReachStats()
            val alpha = if (prev.hits < 12) 0.24f else 0.08f
            val bx = (prev.biasX * (1f - alpha) + nx * alpha).coerceIn(-0.36f, 0.36f)
            val by = (prev.biasY * (1f - alpha) + ny * alpha).coerceIn(-0.36f, 0.36f)
            stats[c] = prev.copy(hits = prev.hits + 1, biasX = bx, biasY = by)

            // Instant repair detection: user typed A -> pressed Backspace -> typed neighbor B within 1.1s.
            val prevDeleted = deletedNeighborChar
            if (prevDeleted != null && nowMs - deletedAtMs <= 1_100L && prevDeleted != c && isNeighbor(prevDeleted, c)) {
                recordSubstitutionLocked(wrong = prevDeleted, right = c, weight = 1)
                deletedNeighborChar = null
            }
            lastTypedChar = c
            lastTypedAtMs = nowMs
            dirty = true
        }
    }

    /** Call when Backspace deletes a character so we can catch immediate neighbor re-types. */
    fun recordBackspace(nowMs: Long = System.currentTimeMillis()) {
        synchronized(lock) {
            val recent = lastTypedChar
            if (recent != null && nowMs - lastTypedAtMs <= 1_300L) {
                deletedNeighborChar = recent
                deletedAtMs = nowMs
            } else {
                deletedNeighborChar = null
            }
            lastTypedChar = null
        }
    }

    /**
     * Call when autocorrect fixes [typed] -> [corrected]. Any single-character neighbor
     * substitutions teach reachability which key was hard to hit and which neighbor stole it.
     */
    fun recordAutocorrect(typed: String, corrected: String) {
        val a = typed.lowercase()
        val b = corrected.lowercase()
        if (a == b || a.length != b.length || a.length < 2) return
        var diffs = 0
        var wrong = ' '
        var right = ' '
        for (i in a.indices) {
            if (a[i] != b[i]) {
                diffs++
                wrong = a[i]
                right = b[i]
            }
        }
        if (diffs == 1 && wrong in 'a'..'z' && right in 'a'..'z' && isNeighbor(wrong, right)) {
            synchronized(lock) {
                recordSubstitutionLocked(wrong = wrong, right = right, weight = 2)
                dirty = true
            }
        }
    }

    private fun recordSubstitutionLocked(wrong: Char, right: Char, weight: Int) {
        val missPrev = stats[right] ?: KeyReachStats()
        stats[right] = missPrev.copy(misses = missPrev.misses + weight)
        val stolePrev = stats[wrong] ?: KeyReachStats()
        stats[wrong] = stolePrev.copy(stolen = stolePrev.stolen + weight)
    }

    /**
     * Adaptive hitbox distance squared for [KeyRegistry.hit].
     * Tapping solidly inside a key's inner core stays deterministic; near key edges and gaps,
     * learned thumb bias and miss pressure gently bend boundaries toward the intended key.
     */
    fun effectiveDistanceSq(ch: Char, touch: Offset, rect: Rect): Float {
        val s = synchronized(lock) { stats[ch.lowercaseChar()] }
        if (s == null || s.hits + s.misses < 4) {
            return rectEdgeDistanceSq(touch, rect)
        }
        // Shift effective rect slightly toward where the user actually lands for this key.
        val shiftX = s.biasX * rect.width * 0.45f
        val shiftY = s.biasY * rect.height * 0.35f
        val missPressure = (s.misses.toFloat() / (s.hits + s.misses + 10f)).coerceIn(0f, 0.35f)
        val stealPenalty = (s.stolen.toFloat() / (s.hits + s.stolen + 14f)).coerceIn(0f, 0.22f)
        val inflateX = rect.width * (missPressure * 0.26f - stealPenalty * 0.14f)
        val adjusted = Rect(
            left = rect.left + shiftX - inflateX,
            top = rect.top + shiftY,
            right = rect.right + shiftX + inflateX,
            bottom = rect.bottom + shiftY
        )
        val edgeD2 = rectEdgeDistanceSq(touch, adjusted)
        if (edgeD2 == 0f) {
            // Inside the adjusted box: tie-break by weighted distance to shifted center.
            val cx = rect.center.x + shiftX
            val cy = rect.center.y + shiftY
            val dx = touch.x - cx
            val dy = touch.y - cy
            val factor = (1f - missPressure * 0.45f + stealPenalty * 0.3f).coerceIn(0.72f, 1.18f)
            return (dx * dx + dy * dy) * 0.0001f * factor
        }
        val pull = (1f - missPressure * 0.5f + stealPenalty * 0.35f).coerceIn(0.70f, 1.22f)
        return edgeD2 * pull
    }

    /**
     * Compute target organic weights from current stats and blend them smoothly into
     * [displayWeights]. Called between keyboard sessions (and on manual calibration preview).
     */
    fun commitSessionLayout(immediate: Boolean = false) {
        synchronized(lock) {
            val target = computeTargetWeightsLocked()
            val updated = HashMap<Char, Float>(26)
            for ((c, t) in target) {
                val cur = currentWeights[c] ?: 1f
                updated[c] = if (immediate) {
                    t
                } else {
                    val step = (t - cur).coerceIn(-MAX_SESSION_DELTA, MAX_SESSION_DELTA)
                    (cur + step).coerceIn(MIN_KEY_WEIGHT, MAX_KEY_WEIGHT)
                }
            }
            normalizeInto(updated)
            currentWeights.clear()
            currentWeights.putAll(updated)
            publishLocked()
            persistLocked()
        }
    }

    /** Compute target normalized row weights purely from stats (also used in unit tests). */
    internal fun computeTargetWeights(map: Map<Char, KeyReachStats>): Map<Char, Float> {
        val raw = HashMap<Char, Float>(26)
        for (row in rows) {
            for (c in row) {
                val s = map[c]
                if (s == null || s.hits + s.misses + s.stolen < 2) {
                    raw[c] = 1f
                } else {
                    val missBoost = (s.misses.toFloat() / (s.hits + s.misses + 9f)) * 0.58f
                    val stealTrim = (s.stolen.toFloat() / (s.hits + s.stolen + 14f)) * 0.24f
                    val reachBoost = if (s.hits >= 6) ((abs(s.biasX) - 0.14f).coerceAtLeast(0f) * 0.35f) else 0f
                    raw[c] = (1f + missBoost + reachBoost - stealTrim).coerceIn(MIN_KEY_WEIGHT, MAX_KEY_WEIGHT)
                }
            }
        }
        normalizeInto(raw)
        return raw
    }

    private fun computeTargetWeightsLocked(): Map<Char, Float> = computeTargetWeights(stats)

    private fun normalizeInto(weights: MutableMap<Char, Float>) {
        for (row in rows) {
            val targetSum = row.length.toFloat()
            val sum = row.sumOf { (weights[it] ?: 1f).toDouble() }.toFloat().coerceAtLeast(0.01f)
            val scale = targetSum / sum
            for (c in row) {
                weights[c] = ((weights[c] ?: 1f) * scale).coerceIn(MIN_KEY_WEIGHT, MAX_KEY_WEIGHT)
            }
            // One extra pass after clamping so the row sum stays exact.
            val sum2 = row.sumOf { (weights[it] ?: 1f).toDouble() }.toFloat().coerceAtLeast(0.01f)
            val scale2 = targetSum / sum2
            for (c in row) {
                weights[c] = (weights[c] ?: 1f) * scale2
            }
        }
    }

    /** Reset all learned thumb reachability back to a uniform grid. */
    fun reset() {
        synchronized(lock) {
            resetLocked()
            dirty = true
            publishLocked()
            persistLocked()
        }
    }

    /** Seed a realistic sample thumb-reach profile so the user can feel organic sizing immediately. */
    fun loadSampleReachProfile() {
        synchronized(lock) {
            resetLocked()
            // Typical right-thumb stretch & center-bottom miss pattern (like 't', 'b', 'n', 'v', 'p', 'e').
            stats['t'] = KeyReachStats(hits = 28, misses = 11, stolen = 1, biasX = -0.18f, biasY = 0.12f)
            stats['b'] = KeyReachStats(hits = 18, misses = 9, stolen = 1, biasX = 0.22f, biasY = 0.16f)
            stats['v'] = KeyReachStats(hits = 16, misses = 7, stolen = 2, biasX = 0.16f, biasY = 0.10f)
            stats['p'] = KeyReachStats(hits = 22, misses = 8, stolen = 0, biasX = -0.20f, biasY = 0.08f)
            stats['i'] = KeyReachStats(hits = 34, misses = 9, stolen = 2, biasX = -0.14f, biasY = 0.05f)
            stats['g'] = KeyReachStats(hits = 25, misses = 6, stolen = 1, biasX = 0.12f, biasY = 0.04f)
            stats['r'] = KeyReachStats(hits = 40, misses = 1, stolen = 8, biasX = 0.04f, biasY = 0.0f)
            stats['o'] = KeyReachStats(hits = 38, misses = 1, stolen = 7, biasX = 0.05f, biasY = 0.0f)
            stats['n'] = KeyReachStats(hits = 36, misses = 2, stolen = 6, biasX = -0.04f, biasY = 0.0f)
            stats['c'] = KeyReachStats(hits = 30, misses = 1, stolen = 5, biasX = 0.02f, biasY = 0.0f)
            stats['f'] = KeyReachStats(hits = 32, misses = 1, stolen = 5, biasX = 0.02f, biasY = 0.0f)
            dirty = true
        }
        commitSessionLayout(immediate = true)
    }

    fun totalObservations(): Int = synchronized(lock) { stats.values.sumOf { it.hits + it.misses } }

    fun saveIfDirty() {
        synchronized(lock) {
            if (dirty) persistLocked()
        }
    }

    private fun resetLocked() {
        stats.clear()
        currentWeights.clear()
        uniformWeights().forEach { (c, w) -> currentWeights[c] = w }
    }

    private fun publishLocked() {
        _displayWeights.value = currentWeights.toMap()
        _statsSnapshot.value = stats.toMap()
    }

    private fun persistLocked() {
        val f = storeFile ?: return
        dirty = false
        runCatching {
            f.parentFile?.mkdirs()
            val payload = ReachProfileFile(
                stats = stats.mapKeys { it.key.toString() },
                displayWeights = currentWeights.mapKeys { it.key.toString() }
            )
            val tmp = File(f.parentFile, f.name + ".tmp")
            tmp.writeText(json.encodeToString(payload))
            tmp.renameTo(f)
        }
    }

    private fun uniformWeights(): Map<Char, Float> = buildMap(26) {
        for (c in 'a'..'z') put(c, 1f)
    }

    private fun rectEdgeDistanceSq(p: Offset, r: Rect): Float {
        val dx = maxOf(r.left - p.x, 0f, p.x - r.right)
        val dy = maxOf(r.top - p.y, 0f, p.y - r.bottom)
        return dx * dx + dy * dy
    }
}
