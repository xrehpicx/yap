package com.yapdictate.android.ime

import android.content.Context
import android.graphics.Paint
import android.util.Log
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.withContext
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import java.io.File
import java.text.Normalizer

/** One emoji, in any skin tone. */
class Emoji(
    val text: String,
    /** The same in the lightest skin tone; null for one that has no tones. */
    private val light: String?,
    /** "Thumbs up": read out by TalkBack. */
    val name: String,
    /** What finds it: its name, then what people type for it, then everything else it's known by. */
    internal val phrases: List<String>,
    /** How many of [phrases] are as good as its name. */
    internal val names: Int,
) {
    val hasTones: Boolean get() = light != null

    /** In tone 0 (plain) to 5 (darkest). */
    fun inTone(tone: Int): String =
        if (tone == 0 || light == null) text else light.replace(LIGHT, String(Character.toChars(0x1F3FA + tone)))

    companion object {
        const val TONES = 6
        private val LIGHT = String(Character.toChars(0x1F3FB))
    }
}

enum class EmojiGroup(val title: String) {
    Recent("Recent"),
    Smileys("Smileys"),
    People("People"),
    Animals("Animals & nature"),
    Food("Food & drink"),
    Activities("Activities"),
    Travel("Travel & places"),
    Objects("Objects"),
    Symbols("Symbols"),
    Flags("Flags"),
}

/** Every emoji this phone can draw, and the search over them. Data: assets/emoji/emoji.txt. */
class EmojiCatalog(lines: List<String>, canDraw: (String) -> Boolean) {
    val groups: Map<EmojiGroup, List<Emoji>>
    private val all: List<Emoji>
    private val byText = HashMap<String, Emoji>()

    init {
        val found = LinkedHashMap<EmojiGroup, ArrayList<Emoji>>()
        var group = ArrayList<Emoji>()
        for (line in lines) {
            if (line.isEmpty()) continue
            val cells = line.split('|')
            if (cells.size < 5) {
                val title = line.drop(1)
                group = found.getOrPut(EmojiGroup.entries.first { it.name.equals(title, ignoreCase = true) }) { ArrayList() }
                continue
            }
            val (text, light, name, words, aliases) = cells
            if (!canDraw(text)) continue
            val names = (listOf(name) + words.split(',')).map(::fold).filter { it.isNotEmpty() }
            val others = aliases.split(',').map(::fold).filter { it.isNotEmpty() }
            group += Emoji(text, light.takeIf { it.isNotEmpty() && canDraw(it) }, name, names + others, names.size)
        }
        groups = found
        all = found.values.flatten()
        for (emoji in all) for (tone in 0 until if (emoji.hasTones) Emoji.TONES else 1) byText[emoji.inTone(tone)] = emoji
    }

    val size: Int get() = all.size

    /** The entry for an emoji as it was typed, in any skin tone. */
    fun find(text: String): Emoji? = byText[text]

    /**
     * What [query] finds, best first: called exactly that, then a whole word of it, then the start
     * of one, then anywhere. Equally good ones go by how lately they were used, then in order.
     */
    fun search(query: String, recent: List<String> = emptyList(), limit: Int = 60): List<Emoji> {
        val whole = fold(query)
        if (whole.isEmpty()) return emptyList()
        val words = whole.split(' ')
        val used = HashMap<Emoji, Int>()
        recent.forEachIndexed { i, text -> find(text)?.let { used.putIfAbsent(it, i) } }

        class Hit(val emoji: Emoji, val rank: Int)
        val hits = ArrayList<Hit>()
        for (emoji in all) {
            var rank = rank(emoji, whole)
            if (words.size > 1 && rank == NONE) {
                // Its words apart, after those that have them together.
                rank = words.maxOf { rank(emoji, it) }
                if (rank != NONE) rank += ANYWHERE + 1
            }
            if (rank != NONE) hits += Hit(emoji, rank)
        }
        return hits.sortedWith(compareBy({ it.rank }, { used[it.emoji] ?: Int.MAX_VALUE })).take(limit).map { it.emoji }
    }

    private fun rank(emoji: Emoji, wanted: String): Int {
        var best = NONE
        for ((i, phrase) in emoji.phrases.withIndex()) {
            var at = phrase.indexOf(wanted)
            while (at >= 0) {
                val end = at + wanted.length
                val starts = at == 0 || phrase[at - 1] == ' '
                val ends = end == phrase.length || phrase[end] == ' '
                val rank = when {
                    at == 0 && end == phrase.length -> if (i < emoji.names) 0 else 1
                    starts && ends -> 2
                    at == 0 -> 3
                    starts -> 4
                    wanted.length > 1 -> ANYWHERE
                    else -> NONE
                }
                if (rank < best) best = rank
                at = phrase.indexOf(wanted, at + 1)
            }
            if (best == 0) break
        }
        return best
    }

    companion object {
        private const val TAG = "YapEmoji"
        private const val ANYWHERE = 5
        private const val NONE = Int.MAX_VALUE
        private val accents = Regex("\\p{Mn}+")
        private val gaps = Regex("[^a-z0-9#*+]+")

        private val loaded = MutableStateFlow<EmojiCatalog?>(null)
        /** Null until [load] has run. */
        val shared: StateFlow<EmojiCatalog?> = loaded

        suspend fun load(context: Context) {
            if (loaded.value != null) return
            withContext(Dispatchers.IO) {
                val started = System.currentTimeMillis()
                val paint = Paint()
                loaded.value = EmojiCatalog(
                    context.assets.open("emoji/emoji.txt").bufferedReader().readLines(), paint::hasGlyph
                )
                EmojiHistory.load(context)
                Log.d(TAG, "${loaded.value?.size} emoji in ${System.currentTimeMillis() - started}ms")
            }
        }

        /** Lowercase, without accents or punctuation, one space between words: "o'clock" is "oclock". */
        fun fold(text: String): String =
            accents.replace(Normalizer.normalize(text.lowercase(), Normalizer.Form.NFD), "")
                .replace("'", "").replace("’", "").replace(gaps, " ").trim()
    }
}

/** The emoji you've used, newest first, the ones you've pinned, and the skin tone you use them in. Kept on the phone. */
object EmojiHistory {
    @Serializable
    private data class Saved(
        val recent: List<String> = emptyList(),
        val tone: Int = 0,
        val pinned: List<String> = emptyList(),
        /** How much you use each, with older uses counting for less and less. */
        val uses: Map<String, Float> = emptyMap(),
    )

    private const val LIMIT = 48
    private const val FADE = 0.985f
    /** What most people reach for, until you have your own. */
    private val starters = listOf("😂", "❤️", "👍", "😭", "🙏", "🔥", "🥰", "😅", "🎉", "👀", "😊", "💀", "🤔", "👏", "✨", "🙌")
    private val json = Json { ignoreUnknownKeys = true }

    @Volatile private var saved = Saved()
    @Volatile private var dirty = false

    val recent: List<String> get() = saved.recent
    val tone: Int get() = saved.tone
    val pinned: List<String> get() = saved.pinned

    /** What the drawer opens on: your pins, then yours, topped up to [atLeast] with everyone's favourites. */
    fun shelf(atLeast: Int): List<String> = (pinned + recent + starters).distinct().take(maxOf(atLeast, recent.size))

    /** The [count] to have at hand: your pins in the order you pinned them, then what you use most. */
    fun favourites(count: Int): List<String> =
        (pinned + saved.uses.entries.sortedByDescending { it.value }.map { it.key } + recent + starters).distinct().take(count)

    fun used(text: String) {
        val uses = saved.uses.mapValues { it.value * FADE }.filterValues { it > 0.05f }.toMutableMap()
        uses[text] = (uses[text] ?: 0f) + 1f
        saved = saved.copy(recent = (listOf(text) + saved.recent).distinct().take(LIMIT), uses = uses)
        dirty = true
    }

    /** Pins [text], or takes its pin out. Whether it's pinned now. */
    fun togglePin(text: String): Boolean {
        val on = text !in saved.pinned
        saved = saved.copy(pinned = if (on) saved.pinned + text else saved.pinned - text)
        dirty = true
        return on
    }

    fun preferTone(tone: Int) {
        if (tone == saved.tone) return
        saved = saved.copy(tone = tone.coerceIn(0, Emoji.TONES - 1))
        dirty = true
    }

    private fun file(context: Context) = File(context.filesDir, "yap_store/emoji.json")

    internal fun load(context: Context) {
        runCatching { saved = json.decodeFromString<Saved>(file(context).readText()) }
    }

    fun save(context: Context) {
        if (!dirty) return
        dirty = false
        runCatching {
            val target = file(context)
            target.parentFile?.mkdirs()
            val tmp = File(target.parentFile, target.name + ".tmp")
            tmp.writeText(json.encodeToString(Saved.serializer(), saved))
            tmp.renameTo(target)
        }
    }

    internal fun resetForTest() { saved = Saved() }
}
