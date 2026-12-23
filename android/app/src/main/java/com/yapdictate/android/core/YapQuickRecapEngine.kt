package com.yapdictate.android.core

import java.text.DateFormat
import java.util.Date
import java.util.Locale
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min

/**
 * 5 / 10 / 15 minute Quick Catch-Up extractive summarizer ported from YapCore's YapQuickRecapEngine.
 */
object YapQuickRecapEngine {

    private val highSignalKeywords = listOf(
        "decided", "agreed", "ship", "launch", "deadline", "tomorrow", "friday",
        "action", "next step", "todo", "will ", "need to", "let's", "follow up",
        "blocker", "budget", "confirm", "update", "review", "parakeet", "keyboard",
        "pixel", "android", "widget", "material"
    )

    fun summarize(
        turns: List<YapTranscriptTurn>,
        window: YapCatchUpWindow,
        nowMillis: Long = System.currentTimeMillis(),
        privacyLockEnabled: Boolean = false
    ): YapCatchUpSummary {
        if (privacyLockEnabled) {
            return YapCatchUpSummary(
                window = window,
                generatedAtMillis = nowMillis,
                headline = "Privacy Lock active",
                bullets = emptyList(),
                turnCount = 0,
                speakerCount = 0,
                speakers = emptyList(),
                timeSpanDescription = "Last ${window.shortLabel} · Locked",
                engineDescription = "Protected locally",
                isPrivacyLocked = true
            )
        }

        val filtered = filterAndDeduplicate(turns, window, nowMillis)
        if (filtered.isEmpty()) {
            return YapCatchUpSummary(
                window = window,
                generatedAtMillis = nowMillis,
                headline = "Quiet last ${window.displayTitle}",
                bullets = emptyList(),
                turnCount = 0,
                speakerCount = 0,
                speakers = emptyList(),
                timeSpanDescription = "Last ${window.shortLabel} · No activity",
                engineDescription = "On-device extractive",
                isPrivacyLocked = false
            )
        }

        val speakersOrdered = mutableListOf<String>()
        for (turn in filtered) {
            if (speakersOrdered.none { it.equals(turn.speaker, ignoreCase = true) }) {
                speakersOrdered.add(turn.speaker)
            }
        }

        val hasMeeting = filtered.any { it.source == YapTurnSource.MEETING }
        val contextLabel = if (hasMeeting) "Meeting" else "Ambient"
        val turnWord = if (filtered.size == 1) "1 turn" else "${filtered.size} turns"
        val speakerWord = if (speakersOrdered.size == 1) "1 speaker" else "${speakersOrdered.size} speakers"
        val headline = "$contextLabel · $turnWord across $speakerWord"

        val total = max(1, filtered.size)
        val scored = filtered.mapIndexed { idx, turn ->
            var score = 1.0
            val lower = turn.text.lowercase(Locale.ROOT)
            if (YapSoundTag.DECISION in turn.soundTags) score += 4.0
            if (YapSoundTag.ACTION_ITEM in turn.soundTags) score += 3.8
            if (YapSoundTag.QUESTION in turn.soundTags) score += 2.6
            if (YapSoundTag.FOCUS in turn.soundTags) score += 2.0

            for (kw in highSignalKeywords) {
                if (lower.contains(kw)) score += 1.4
            }
            if (turn.text.contains('?')) score += 1.5
            if (turn.text.any { it.isDigit() }) score += 0.9

            val wordCount = turn.text.split(Regex("\\s+")).count { it.isNotBlank() }
            if (wordCount < 4) score -= 2.5 else if (wordCount in 7..28) score += 1.2

            val recency = (idx + 1).toDouble() / total.toDouble()
            score += recency * 1.1
            Triple(idx, turn, score)
        }

        val targetCount = if (filtered.size == 1) 1 else min(4, max(2, (filtered.size + 1) / 2 + 1))
        val selected = scored
            .sortedWith(compareByDescending<Triple<Int, YapTranscriptTurn, Double>> { it.third }.thenByDescending { it.first })
            .take(targetCount)
            .sortedBy { it.first }

        val bullets = selected.map { formatBullet(it.second) }

        return YapCatchUpSummary(
            window = window,
            generatedAtMillis = nowMillis,
            headline = headline,
            bullets = bullets,
            turnCount = filtered.size,
            speakerCount = speakersOrdered.size,
            speakers = speakersOrdered,
            timeSpanDescription = formatTimeSpan(filtered, window),
            engineDescription = "On-device extractive",
            isPrivacyLocked = false
        )
    }

    fun filterAndDeduplicate(
        turns: List<YapTranscriptTurn>,
        window: YapCatchUpWindow,
        nowMillis: Long = System.currentTimeMillis()
    ): List<YapTranscriptTurn> {
        val cutoff = nowMillis - window.millis
        val inWindow = turns
            .filter { it.timestampMillis >= cutoff && it.timestampMillis <= nowMillis + 2_000L }
            .sortedBy { it.timestampMillis }

        val result = mutableListOf<YapTranscriptTurn>()
        val seen = mutableListOf<Triple<String, String, Long>>()

        for (turn in inWindow) {
            val trimmed = turn.text.trim()
            if (trimmed.isEmpty()) continue
            val normalized = normalizeForDedup(trimmed)
            if (normalized.isEmpty()) continue

            val isDup = seen.any { (speaker, norm, ts) ->
                if (norm == normalized) true
                else speaker.equals(turn.speaker, ignoreCase = true) &&
                    abs(ts - turn.timestampMillis) <= 45_000L &&
                    (norm.contains(normalized) || normalized.contains(norm))
            }

            if (isDup) {
                val replaceIdx = result.indexOfLast { prev ->
                    prev.speaker.equals(turn.speaker, ignoreCase = true) &&
                        abs(prev.timestampMillis - turn.timestampMillis) <= 45_000L &&
                        normalized.contains(normalizeForDedup(prev.text)) &&
                        normalized.length > normalizeForDedup(prev.text).length
                }
                if (replaceIdx >= 0) {
                    result[replaceIdx] = turn
                    seen.add(Triple(turn.speaker, normalized, turn.timestampMillis))
                }
                continue
            }

            result.add(turn)
            seen.add(Triple(turn.speaker, normalized, turn.timestampMillis))
        }
        return result
    }

    private fun formatBullet(turn: YapTranscriptTurn): String {
        val clean = turn.text.trim().replace("\n", " ")
        val shortened = if (clean.length > 135) {
            val cut = clean.take(132)
            val space = cut.lastIndexOf(' ')
            (if (space > 0) cut.take(space) else cut) + "…"
        } else {
            clean
        }
        return when {
            YapSoundTag.DECISION in turn.soundTags -> "Decision (${turn.speaker}): $shortened"
            YapSoundTag.ACTION_ITEM in turn.soundTags -> "Action (${turn.speaker}): $shortened"
            YapSoundTag.QUESTION in turn.soundTags || shortened.endsWith("?") -> "Open Q (${turn.speaker}): $shortened"
            else -> "${turn.speaker}: $shortened"
        }
    }

    private fun formatTimeSpan(turns: List<YapTranscriptTurn>, window: YapCatchUpWindow): String {
        val first = turns.firstOrNull()?.timestampMillis ?: return "Last ${window.shortLabel}"
        val last = turns.lastOrNull()?.timestampMillis ?: return "Last ${window.shortLabel}"
        val fmt = DateFormat.getTimeInstance(DateFormat.SHORT)
        val startStr = fmt.format(Date(first))
        val endStr = fmt.format(Date(last))
        return if (startStr == endStr) {
            "Last ${window.shortLabel} · $endStr"
        } else {
            "Last ${window.shortLabel} · $startStr – $endStr"
        }
    }

    private fun normalizeForDedup(text: String): String =
        text.lowercase(Locale.ROOT)
            .split(Regex("[^a-z0-9]+"))
            .filter { it.isNotEmpty() }
            .joinToString(" ")
}
