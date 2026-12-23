package com.yapdictate.android.meeting

/** One utterance as one phone heard it. Times are in this phone's clock. */
data class Heard(
    val id: String,
    val text: String,
    val startMs: Long,
    val endMs: Long,
    /** Speech level above the room, in dB: whoever's phone is nearest hears it loudest. */
    val loudness: Float,
    /** A name that phone is sure of, or null for "Speaker 2"-style guesses. */
    val speaker: String?,
    /** That phone recognised its own owner's voice. */
    val owner: Boolean,
)

/**
 * Merges what two phones hear in the same room into one transcript. Both usually hear every
 * sentence; the louder copy wins, and each phone vouches for its own owner's voice.
 */
class MeetingTimeline(
    private val peerName: () -> String,
    private val myName: () -> String,
    private val myVoiceKnown: () -> Boolean,
    private val peerVoiceKnown: () -> Boolean,
) {
    sealed interface Action {
        data class Add(val text: String, val speaker: String) : Action
        data class Revise(val turnId: String, val text: String, val speaker: String) : Action
        data object Ignore : Action
    }

    private class Entry(var mine: Heard?, var theirs: Heard?, var turnId: String?, val label: String?)

    private val recent = ArrayDeque<Entry>()
    private var lastAdded: Entry? = null

    /** This phone finished an utterance; [label] is the local speaker label ("You", "Speaker 2"…). */
    fun local(h: Heard, label: String): Action {
        val twin = recent.lastOrNull { it.mine == null && it.theirs?.let { t -> same(h, t) } == true }
        if (twin != null) {
            twin.mine = h
            return revise(twin, label)
        }
        return add(Entry(h, null, null, label), h.text, label)
    }

    /** The other phone sent an utterance. */
    fun remote(h: Heard): Action {
        if (recent.any { it.theirs?.id == h.id }) return Action.Ignore
        val twin = recent.lastOrNull { it.theirs == null && it.mine?.let { m -> same(m, h) } == true }
        if (twin != null) {
            twin.theirs = h
            return revise(twin, twin.label ?: "Someone")
        }
        return add(Entry(null, h, null, null), h.text, remoteLabel(h) ?: "Someone near ${peerName()}")
    }

    /** Tells the timeline which saved turn the last [Action.Add] became. */
    fun added(turnId: String) { lastAdded?.turnId = turnId }

    private fun add(e: Entry, text: String, speaker: String): Action {
        recent.addLast(e)
        while (recent.size > 60) recent.removeFirst()
        lastAdded = e
        return Action.Add(text, speaker)
    }

    private fun revise(e: Entry, localLabel: String): Action {
        val turnId = e.turnId ?: return Action.Ignore
        val mine = e.mine!!
        val theirs = e.theirs!!
        val text = if (theirsWins(mine, theirs)) theirs.text else mine.text
        return Action.Revise(turnId, text, speakerOf(mine, theirs, localLabel))
    }

    private fun speakerOf(mine: Heard, theirs: Heard, localLabel: String): String {
        val gap = mine.loudness - theirs.loudness
        return when {
            mine.owner && theirs.owner -> if (gap >= 0) "You" else peerName()
            mine.owner -> "You"
            theirs.owner -> peerName()
            mine.speaker != null -> localLabel
            remoteLabel(theirs) != null -> remoteLabel(theirs)!!
            // Nobody's voice is known yet: a big level gap means that phone's owner is talking.
            gap >= OWNER_GAP_DB && !myVoiceKnown() -> "You"
            gap <= -OWNER_GAP_DB && !peerVoiceKnown() -> peerName()
            else -> localLabel
        }
    }

    private fun remoteLabel(h: Heard): String? = when {
        h.owner -> peerName()
        h.speaker == null -> null
        myName().isNotBlank() && h.speaker.equals(myName(), ignoreCase = true) -> "You"
        else -> h.speaker
    }

    companion object {
        const val OWNER_GAP_DB = 8f

        /** Same on both phones, so they agree without asking: louder wins, then the lower id. */
        fun theirsWins(mine: Heard, theirs: Heard): Boolean {
            val gap = theirs.loudness - mine.loudness
            return if (kotlin.math.abs(gap) >= 0.5f) gap > 0 else theirs.id < mine.id
        }

        fun same(a: Heard, b: Heard): Boolean {
            val overlap = (minOf(a.endMs, b.endMs) - maxOf(a.startMs, b.startMs)).toFloat()
            val shorter = minOf(a.endMs - a.startMs, b.endMs - b.startMs).coerceAtLeast(1)
            val share = overlap / shorter
            val alike = similarity(a.text, b.text)
            return (share >= 0.5f && alike >= 0.5f) || (share >= 0.8f && alike >= 0.3f) ||
                // Clock drift or late cut: near-identical words a moment apart.
                (overlap > -1_500 && alike >= 0.8f && words(a.text).size >= 3)
        }

        /** Shared words, 0–1 (Dice), ignoring case and punctuation. */
        fun similarity(a: String, b: String): Float {
            val x = words(a); val y = words(b).toMutableList()
            if (x.isEmpty() || y.isEmpty()) return 0f
            val total = x.size + y.size
            val shared = x.count { y.remove(it) }
            return 2f * shared / total
        }

        private fun words(s: String) = s.lowercase().split(Regex("[^\\p{L}\\p{N}']+")).filter { it.isNotEmpty() }
    }
}
