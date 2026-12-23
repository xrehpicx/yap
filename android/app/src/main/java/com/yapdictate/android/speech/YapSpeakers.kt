package com.yapdictate.android.speech

import android.content.Context
import android.util.Log
import com.k2fsa.sherpa.onnx.SpeakerEmbeddingExtractor
import com.k2fsa.sherpa.onnx.SpeakerEmbeddingExtractorConfig
import com.yapdictate.android.core.CapturePass
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import java.io.File
import java.util.UUID
import kotlin.math.log10
import kotlin.math.sqrt

/** A voice Yap has been taught (persisted), e.g. "You" or "Alex". */
@Serializable
data class VoiceProfile(val id: String, val name: String, val embedding: List<Float>, val samples: Int)

@Serializable
private data class VoiceStore(val voices: List<VoiceProfile> = emptyList())

/** A voice heard in the current listening session. */
data class SpeakerCluster(val key: String, val label: String, val utterances: Int, val profileId: String?)

data class SpeakerMatch(val key: String, val label: String)

/** Result of identifying one utterance; [merged] maps cluster keys that turned out to be [match]. */
data class SpeakerResult(val match: SpeakerMatch, val merged: List<String> = emptyList())

/**
 * On-device "who said that": CAM++ speaker embeddings (3D-Speaker, via sherpa-onnx) for each
 * recognized utterance, clustered online by cosine similarity, and matched against voices you've
 * named before so "Alex" is recognised again next time.
 */
object YapSpeakers : Speakers(log = { Log.d("YapSpeakers", it) }) {
    const val OWNER = "You"
}

/** What [YapSpeakers] does, apart from there being one of it. */
open class Speakers internal constructor(private val log: (String) -> Unit) {
    private val json = Json { ignoreUnknownKeys = true }
    private var extractor: SpeakerEmbeddingExtractor? = null
    private lateinit var storeFile: File

    private class Cluster(
        val key: String,
        var label: String,
        var centroid: FloatArray,
        var count: Int,
        var profileId: String?,
        /** Seconds of speech behind the centroid (longer clips count more). */
        var weight: Float = 0f,
        /** Where this voice was last heard from, while the phone hasn't moved. */
        var lag: Float? = null,
    )

    private val clusters = ArrayList<Cluster>()
    private var lastKey: String? = null
    private var nextNumber = 1

    private val _profiles = MutableStateFlow<List<VoiceProfile>>(emptyList())
    val profiles: StateFlow<List<VoiceProfile>> = _profiles.asStateFlow()

    private val _session = MutableStateFlow<List<SpeakerCluster>>(emptyList())
    val session: StateFlow<List<SpeakerCluster>> = _session.asStateFlow()

    /** The other person in a shared meeting. In memory only, for that meeting only. */
    private var guest: VoiceProfile? = null

    /** Your own voiceprint, once you've tapped "That's me". */
    fun ownerVoice(): List<Float>? = _profiles.value.firstOrNull { it.name == YapSpeakers.OWNER }?.embedding

    /** Recognise [name] by [voice]. Returns (key, old label) if they were already heard unnamed. */
    @Synchronized
    fun setGuest(name: String, voice: List<Float>): Pair<String, String>? {
        val v = normalize(voice.toFloatArray())
        guest = VoiceProfile(GUEST_ID, name, v.toList(), 0)
        val c = clusters.filter { it.profileId == null }.maxByOrNull { cosine(it.centroid, v) }
            ?.takeIf { cosine(it.centroid, v) >= PROFILE_MATCH } ?: return null
        val old = c.label
        c.label = name
        c.profileId = GUEST_ID
        publishSession()
        return c.key to old
    }

    @Synchronized
    fun clearGuest() {
        guest = null
        clusters.filter { it.profileId == GUEST_ID }.forEach { it.profileId = null }
    }

    /** The phone moved: a direction no longer points at the same person. */
    @Synchronized
    fun forgetDirections() = clusters.forEach { it.lag = null }

    /** Index of the one voice heard from about [lag], or null if none or more than one fits. */
    internal fun nearestDirection(known: List<Float?>, lag: Float): Int? {
        val byDistance = known.withIndex().filter { it.value != null }
            .map { it.index to kotlin.math.abs(it.value!! - lag) }.sortedBy { it.second }
        val (index, distance) = byDistance.firstOrNull() ?: return null
        val runnerUp = byDistance.getOrNull(1)?.second ?: Float.MAX_VALUE
        return index.takeIf { distance <= 0.75f && runnerUp - distance >= 0.75f }
    }

    /** Same spot raises confidence it's the same voice; clearly elsewhere lowers it. */
    internal fun directionBonus(a: Float?, b: Float?): Float {
        if (a == null || b == null) return 0f
        val d = kotlin.math.abs(a - b)
        return when {
            d <= 0.75f -> 0.06f
            d >= 2.5f -> -0.08f
            else -> 0.06f - (d - 0.75f) * 0.08f
        }
    }

    private var appContext: Context? = null
    private var modelFailed = false
    private val modelLock = Any()

    /** Cheap: loads saved voices. The 30 MB model loads lazily on first use, off the main thread. */
    @Synchronized
    fun init(context: Context) {
        if (::storeFile.isInitialized) return
        appContext = context.applicationContext
        open(File(context.filesDir, "yap_store/voices.json"))
    }

    internal fun open(store: File) {
        storeFile = store
        _profiles.value = runCatching { json.decodeFromString<VoiceStore>(storeFile.readText()).voices }.getOrDefault(emptyList())
    }

    private fun model(): SpeakerEmbeddingExtractor? {
        extractor?.let { return it }
        if (modelFailed) return null
        val ctx = appContext ?: return null
        return runCatching {
            val started = System.currentTimeMillis()
            SpeakerEmbeddingExtractor(
                ctx.assets,
                SpeakerEmbeddingExtractorConfig(model = MODEL, numThreads = 2, debug = false, provider = "cpu")
            ).also { log("speaker model loaded in ${System.currentTimeMillis() - started}ms, dim=${it.dim()}") }
        }.onFailure {
            modelFailed = true
            Log.w("YapSpeakers", "speaker model failed to load", it)
        }.getOrNull().also { extractor = it }
    }

    /** Forget the voices of the current session (saved names are kept). */
    @Synchronized
    fun newSession() {
        clusters.clear()
        lastKey = null
        nextNumber = 1
        publishSession()
    }

    /** The model is there to tell voices apart with. */
    internal open fun isReady(): Boolean = model() != null

    /** What a voice sounds like, as numbers. The slow part, and all it does is look. */
    internal open fun voiceprint(voiced: ShortArray): FloatArray? = runCatching {
        val ex = model() ?: return null
        val stream = ex.createStream()
        try {
            stream.acceptWaveform(FloatArray(voiced.size) { voiced[it] / 32768f }, YapAudioFeed.SAMPLE_RATE)
            stream.inputFinished()
            if (!ex.isReady(stream)) null else normalize(ex.compute(stream))
        } finally {
            stream.release()
        }
    }.getOrNull()

    /**
     * Who said this? Call off the main thread with the audio captured since the previous
     * utterance. Returns null only when the model isn't available, or once [pass] is over.
     *
     * Listening to the voice changes nothing. Everything that's learned from it, in this session and
     * in the saved voices, is learned in one step that [pass] allows: Privacy Lock comes on either
     * before it, and then nothing is, or after it.
     *
     * Locks are always taken in this order: the pass's, then this object's. The model has its own.
     */
    fun identify(pcm: ShortArray, bearing: Bearing? = null, pass: CapturePass): SpeakerResult? {
        if (!pass.isOpen) return null
        val lag = bearing?.takeIf { it.confidence >= MicDirection.MIN_CONFIDENCE }?.lag
        val voiced = voicedOnly(pcm)
        val embedding = synchronized(modelLock) {
            if (!isReady()) return null
            if (voiced.size < MIN_VOICED_SAMPLES) null else voiceprint(voiced)
        }
        return pass.keep { attribute(voiced.size, embedding, lag) }
    }

    /** Settles whose voice it was, and learns from it. Only ever called with the pass's permission. */
    @Synchronized
    private fun attribute(voicedSamples: Int, embedding: FloatArray?, lag: Float?): SpeakerResult? {
        if (voicedSamples < MIN_VOICED_SAMPLES) {
            // Too short to know the voice (a "yeah", "ok"). Direction can still say who it was;
            // otherwise treat it as the same person still talking.
            val byDirection = lag?.let { l -> clusters[nearestDirection(clusters.map { it.lag }, l) ?: return@let null] }
            val who = byDirection ?: clusters.firstOrNull { it.key == lastKey } ?: return SpeakerResult(newCluster(null))
            if (byDirection != null) lastKey = who.key
            return SpeakerResult(SpeakerMatch(who.key, who.label))
        }
        val seconds = voicedSamples / YapAudioFeed.SAMPLE_RATE.toFloat()
        if (embedding == null) return clusters.firstOrNull { it.key == lastKey }?.let { SpeakerResult(SpeakerMatch(it.key, it.label)) }

        // 1) Someone already heard this session?
        fun score(c: Cluster) = cosine(c.centroid, embedding) + directionBonus(c.lag, lag)
        val bestSession = clusters.maxByOrNull(::score)
        val sessionScore = bestSession?.let(::score) ?: -1f
        // 2) A voice you've named before, or the other phone's owner?
        val bestProfile = (_profiles.value + listOfNotNull(guest)).maxByOrNull { cosine(it.embedding.toFloatArray(), embedding) }
        val profileScore = bestProfile?.let { cosine(it.embedding.toFloatArray(), embedding) } ?: -1f
        log("voiced=${voicedSamples / 16}ms session=${bestSession?.label}:${"%.2f".format(sessionScore)} profile=${bestProfile?.name}:${"%.2f".format(profileScore)}")

        // Short clips carry less voice evidence, so they match more leniently and can't found a voice.
        val sessionBar = when {
            seconds >= 2f -> SESSION_MATCH
            seconds >= 1.2f -> SESSION_MATCH - 0.1f
            else -> SESSION_MATCH - 0.15f
        }
        val canStartNew = voicedSamples >= MIN_NEW_SPEAKER_SAMPLES
        val unnamedCount = clusters.count { it.profileId == null && it.label.startsWith("Speaker ") }
        val cluster = when {
            bestSession != null && sessionScore >= sessionBar -> bestSession.also { absorb(it, embedding, seconds) }
            bestProfile != null && profileScore >= PROFILE_MATCH -> {
                // Known voice, first time this session.
                Cluster(UUID.randomUUID().toString(), bestProfile.name, embedding, 1, bestProfile.id, seconds).also { clusters += it }
            }
            (!canStartNew || unnamedCount >= MAX_UNNAMED_CLUSTERS) && bestSession != null ->
                bestSession.also { absorb(it, embedding, seconds * 0.25f) }
            else -> Cluster(UUID.randomUUID().toString(), "Speaker ${nextNumber++}", embedding, 1, null, seconds).also { clusters += it }
        }
        if (lag != null) cluster.lag = cluster.lag?.let { it * 0.6f + lag * 0.4f } ?: lag
        val merged = mergeInto(cluster)
        lastKey = cluster.key
        logPairs()
        publishSession()
        return SpeakerResult(SpeakerMatch(cluster.key, cluster.label), merged)
    }

    /** Fold any other voice that now looks like [target] into it. Returns the merged keys. */
    private fun mergeInto(target: Cluster): List<String> {
        val gone = ArrayList<String>()
        for (other in clusters.toList()) {
            if (other === target || other.centroid.isEmpty() || target.centroid.isEmpty()) continue
            if (other.profileId != null && target.profileId != null && other.profileId != target.profileId) continue
            if (cosine(other.centroid, target.centroid) >= MERGE) {
                absorb(target, other.centroid, other.weight)
                target.count += other.count - 1
                if (target.profileId == null && other.profileId != null) {
                    target.profileId = other.profileId
                    target.label = other.label
                }
                clusters.remove(other)
                gone += other.key
                log("merged ${other.label} into ${target.label}")
            }
        }
        return gone
    }

    private fun logPairs() {
        if (clusters.size < 2) return
        val parts = ArrayList<String>()
        for (i in clusters.indices) for (j in i + 1 until clusters.size) {
            parts += "${clusters[i].label}~${clusters[j].label}=${"%.2f".format(cosine(clusters[i].centroid, clusters[j].centroid))}"
        }
        log("pairs ${parts.joinToString(" ")}")
    }

    private fun newCluster(embedding: FloatArray?): SpeakerMatch {
        val c = Cluster(UUID.randomUUID().toString(), "Speaker ${nextNumber++}", embedding ?: FloatArray(0), 0, null)
        clusters += c
        lastKey = c.key
        publishSession()
        return SpeakerMatch(c.key, c.label)
    }

    private fun absorb(c: Cluster, e: FloatArray, seconds: Float = 1f) {
        if (c.centroid.size != e.size) {
            c.centroid = e
            c.weight = seconds
        } else {
            val w = c.weight.coerceAtLeast(0.1f)
            val add = seconds.coerceIn(0.1f, 4f)
            c.centroid = normalize(FloatArray(e.size) { (c.centroid[it] * w + e[it] * add) / (w + add) })
            c.weight = (w + add).coerceAtMost(30f)
        }
        c.count++
        // A named voice keeps learning from every utterance (capped so early samples still count).
        c.profileId?.let { pid ->
            _profiles.value = _profiles.value.map { p ->
                if (p.id == pid && p.samples < 200) p.copy(embedding = c.centroid.toList(), samples = p.samples + 1) else p
            }
            save()
        }
    }

    /**
     * Name a voice from this session (e.g. "Speaker 2" → "Alex", or "You"). The voice is saved so
     * Yap recognises it in future sessions. Returns the old label.
     */
    @Synchronized
    fun rename(key: String, name: String): String? {
        val c = clusters.firstOrNull { it.key == key } ?: return null
        val old = c.label
        c.label = name
        if (c.centroid.isNotEmpty()) {
            val existing = _profiles.value.firstOrNull { it.name.equals(name, ignoreCase = true) }
            _profiles.value = if (existing != null) {
                c.profileId = existing.id
                _profiles.value.map { if (it.id == existing.id) it.copy(embedding = c.centroid.toList()) else it }
            } else {
                val p = VoiceProfile(UUID.randomUUID().toString(), name, c.centroid.toList(), c.count)
                c.profileId = p.id
                _profiles.value + p
            }
            save()
        }
        publishSession()
        return old
    }

    @Synchronized
    fun forget(profileId: String) {
        _profiles.value = _profiles.value.filterNot { it.id == profileId }
        clusters.filter { it.profileId == profileId }.forEach { it.profileId = null }
        save()
    }

    private fun publishSession() {
        _session.value = clusters.map { SpeakerCluster(it.key, it.label, it.count, it.profileId) }
    }

    private fun save() {
        runCatching {
            storeFile.parentFile?.mkdirs()
            val tmp = File(storeFile.parentFile, storeFile.name + ".tmp")
            tmp.writeText(json.encodeToString(VoiceStore.serializer(), VoiceStore(_profiles.value)))
            tmp.renameTo(storeFile)
        }
    }

    /** How far speech stands above the room in this clip, in dB. */
    fun loudness(pcm: ShortArray): Float {
        val frame = 320
        val n = pcm.size / frame
        if (n < 5) return 0f
        val db = FloatArray(n) { f ->
            var sum = 0.0
            for (i in f * frame until (f + 1) * frame) sum += pcm[i].toDouble() * pcm[i]
            (20 * log10(sqrt(sum / frame).coerceAtLeast(1.0))).toFloat()
        }.sorted()
        return db[(n * 0.8).toInt()] - db[(n * 0.1).toInt()]
    }

    /** Energy VAD: keep 20 ms frames clearly above the clip's own noise floor. */
    private fun voicedOnly(pcm: ShortArray): ShortArray {
        val frame = 320
        val n = pcm.size / frame
        if (n == 0) return ShortArray(0)
        val db = FloatArray(n) { f ->
            var sum = 0.0
            for (i in f * frame until (f + 1) * frame) sum += pcm[i].toDouble() * pcm[i]
            (20 * log10(sqrt(sum / frame).coerceAtLeast(1.0))).toFloat()
        }
        val floor = db.sorted()[(n * 0.2).toInt().coerceAtMost(n - 1)]
        val threshold = maxOf(floor + 8f, 35f)
        val keep = BooleanArray(n)
        for (f in 0 until n) if (db[f] > threshold) {
            for (k in maxOf(0, f - 2)..minOf(n - 1, f + 4)) keep[k] = true // small hangover around speech
        }
        val out = ShortArray(keep.count { it } * frame)
        var o = 0
        for (f in 0 until n) if (keep[f]) {
            System.arraycopy(pcm, f * frame, out, o, frame)
            o += frame
        }
        return out
    }

    private fun normalize(v: FloatArray): FloatArray {
        var s = 0.0
        for (x in v) s += x * x
        val n = sqrt(s).toFloat().coerceAtLeast(1e-6f)
        return FloatArray(v.size) { v[it] / n }
    }

    private fun cosine(a: FloatArray, b: FloatArray): Float {
        if (a.size != b.size || a.isEmpty()) return -1f
        var s = 0f
        for (i in a.indices) s += a[i] * b[i]
        return s
    }

    private companion object {
        const val MODEL = "models/campplus_en_voxceleb_16k.onnx"
        /** Same voice within a session, for a clip with ≥ 2 s of speech (shorter clips get a lower bar). */
        const val SESSION_MATCH = 0.45f
        /** Clusters this close are the same person heard through different clips — merge them. */
        const val MERGE = 0.42f
        /** Below this much speech a clip may join a voice but never starts a new one. */
        const val MIN_NEW_SPEAKER_SAMPLES = (YapAudioFeed.SAMPLE_RATE * 1.6).toInt()
        /** Cap unnamed clusters per session so TV/crowd noise doesn't spawn Speaker 9..22. */
        const val MAX_UNNAMED_CLUSTERS = 8
        /** Stricter bar for claiming a saved name. */
        const val PROFILE_MATCH = 0.55f
        /** Less voiced audio than this can't be attributed reliably — it continues the last speaker. */
        const val MIN_VOICED_SAMPLES = (YapAudioFeed.SAMPLE_RATE * 0.8).toInt()
        const val GUEST_ID = "guest"
    }
}
