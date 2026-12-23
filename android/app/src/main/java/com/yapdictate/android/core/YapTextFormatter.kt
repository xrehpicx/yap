package com.yapdictate.android.core

import java.util.Locale

/**
 * Local-first dictation formatter and disfluency cleaner ported from YapCore's YapTextFormatter.swift.
 * Performs exact/inline snippet expansion, spoken self-repair cleanup, filler removal, stutter
 * collapse, personal vocabulary normalization, smart capitalization, and punctuation offline.
 */
object YapTextFormatter {

    private val restartMarkers = listOf(
        "scratch that",
        "never mind",
        "nevermind",
        "forget that",
        "start over"
    )

    private val localMarkers = listOf(
        "wait no",
        "no wait",
        "actually no",
        "i meant",
        "or rather"
    )

    private val multiWordFillers = listOf(
        "you know",
        "i mean",
        "kind of like",
        "sort of like"
    )

    private val questionStarters = listOf(
        "who ", "what ", "where ", "when ", "why ", "how ",
        "is ", "are ", "was ", "were ", "can ", "could ",
        "would ", "should ", "do ", "does ", "did ", "will ", "have ", "has "
    )

    fun format(
        rawText: String,
        config: YapFormattingConfig = YapFormattingConfig(),
        vocabulary: List<YapVocabularyEntry> = emptyList(),
        snippets: List<YapSnippet> = emptyList()
    ): String {
        var text = rawText.replace("\r\n", "\n").trim()
        if (text.isEmpty()) return ""

        val activeVocab = vocabulary.filter { !it.isDeleted }
        val activeSnippets = snippets.filter { !it.isDeleted }

        // 1. Exact whole-utterance snippet trigger takes priority.
        matchWholeSnippet(text, activeSnippets)?.let { return it }

        // 2. Spoken self-repair cleanup ("meet at 3 wait no 4" -> "meet at 4").
        if (config.cleanSelfRepairs) {
            text = applySelfRepairs(text)
        }

        // 3. Disfluency & filler word removal + stutter collapse.
        if (config.removeFillerWords) {
            text = removeFillers(text)
            text = collapseStutters(text)
        }

        // 4. Inline snippet expansion.
        text = applyInlineSnippets(text, activeSnippets)

        // 5. Personal vocabulary normalization.
        text = applyVocabulary(text, activeVocab)

        // 6. Clean whitespace & punctuation spacing.
        text = normalizeWhitespaceAndPunctuation(text)
        if (text.isEmpty()) return ""

        // 7. Auto-capitalization.
        if (config.autoCapitalize) {
            text = applyAutoCapitalization(text)
        }

        // 8. Smart terminal punctuation.
        if (config.smartPunctuation) {
            text = applySmartPunctuation(text)
        }

        return text.trim()
    }

    private fun matchWholeSnippet(text: String, snippets: List<YapSnippet>): String? {
        val normalized = text
            .trim { it.isWhitespace() || it in ".,!?;:\"'()[]{}-" }
            .lowercase(Locale.ROOT)
        if (normalized.isEmpty()) return null
        for (snippet in snippets) {
            val trigger = snippet.trigger.trim().lowercase(Locale.ROOT)
            if (trigger.isNotEmpty() && normalized == trigger) {
                return snippet.expansion
            }
        }
        return null
    }

    private fun applyInlineSnippets(text: String, snippets: List<YapSnippet>): String {
        var output = text
        val sorted = snippets
            .filter { it.trigger.trim().isNotEmpty() }
            .sortedByDescending { it.trigger.length }
        for (snippet in sorted) {
            val escaped = Regex.escape(snippet.trigger.trim())
            val regex = Regex("(?i)\\b$escaped\\b")
            output = regex.replace(output) { Regex.escapeReplacement(snippet.expansion) }
        }
        return output
    }

    private fun applySelfRepairs(text: String): String {
        var output = text

        for (marker in restartMarkers) {
            val escaped = Regex.escape(marker)
            val regex = Regex("(?i)(^|[.!?]\\s+)[^.!?]*?\\b$escaped\\b[,:\\s-]*")
            output = regex.replace(output) { match ->
                val prefix = match.groupValues[1]
                if (prefix.isNotEmpty() && prefix.first() in ".!?") "${prefix.first()} " else ""
            }
        }

        for (marker in localMarkers) {
            val escaped = Regex.escape(marker)
            val localRegex = Regex(
                "(?i)\\b(?:\\d+(?::\\d+)?\\s*(?:am|pm)|[a-z0-9'-]+(?:\\s+(?:am|pm))?)[,\\s]+\\b$escaped\\b[,:\\s-]*"
            )
            output = localRegex.replace(output, "")
            val leftover = Regex("(?i)\\b$escaped\\b[,:\\s-]*")
            output = leftover.replace(output, "")
        }

        return output
    }

    private fun removeFillers(text: String): String {
        var output = text

        for (phrase in multiWordFillers) {
            val escaped = Regex.escape(phrase)
            val regex = Regex("(?i)(?:^|(?<=[\\s,]))$escaped(?:,\\s*|\\s+|$)")
            output = regex.replace(output, " ")
        }

        val vocal = Regex("(?i)(?:^|(?<=[\\s,(\\-]))(?:u+m+|u+h+|e+r+m*|a+h+|h+m+)(?:[,\\s]+|$)")
        output = vocal.replace(output, " ")

        output = Regex("(?i)(?:^|(?<=[.!?]\\s))like,\\s+").replace(output, "")
        output = Regex("(?i),\\s*like,\\s*").replace(output, ", ")
        output = Regex("(?i)\\s+like,\\s+").replace(output, " ")

        return output
    }

    private fun collapseStutters(text: String): String {
        var output = text
        val regex = Regex("(?i)\\b([a-z']+)\\s+\\1\\b")
        repeat(3) {
            val next = regex.replace(output, "$1")
            if (next == output) return output
            output = next
        }
        return output
    }

    private fun applyVocabulary(text: String, vocabulary: List<YapVocabularyEntry>): String {
        var output = text
        val sorted = vocabulary
            .filter { it.spokenForm.trim().isNotEmpty() && it.replacement.trim().isNotEmpty() }
            .sortedByDescending { it.spokenForm.length }
        for (entry in sorted) {
            val escaped = Regex.escape(entry.spokenForm.trim())
            val regex = Regex("(?i)\\b$escaped\\b")
            output = regex.replace(output) { Regex.escapeReplacement(entry.replacement) }
        }
        return output
    }

    private fun normalizeWhitespaceAndPunctuation(text: String): String {
        var output = text
        output = Regex("[ \\t]{2,}").replace(output, " ")
        output = Regex("\\s+([,.;:!?])").replace(output, "$1")
        output = Regex("([,;!?])([^\\s\\d.,!?;:'\"\\)\\]/])").replace(output, "$1 $2")
        output = Regex("^[,;:\\s]+").replace(output, "")
        output = Regex(",\\s*([.!?])").replace(output, "$1")
        return output.trim()
    }

    private fun applyAutoCapitalization(text: String): String {
        val chars = text.toCharArray()
        var shouldCap = true
        for (i in chars.indices) {
            val ch = chars[i]
            when {
                shouldCap && ch.isLetter() -> {
                    chars[i] = ch.uppercaseChar()
                    shouldCap = false
                }
                ch == '!' || ch == '?' || ch == '\n' -> shouldCap = true
                ch == '.' -> {
                    if (i + 1 < chars.size && chars[i + 1].isWhitespace()) {
                        shouldCap = true
                    }
                }
                !ch.isWhitespace() && ch != '"' && ch != '\'' && ch != '(' -> shouldCap = false
            }
        }
        var output = String(chars)
        output = Regex("\\bi\\b").replace(output, "I")
        output = Regex("\\bi'(m|ll|ve|d)\\b").replace(output, "I'$1")
        return output
    }

    private fun applySmartPunctuation(text: String): String {
        val trimmed = text.trim()
        if (trimmed.isEmpty()) return ""
        val last = trimmed.last()
        if (last in ".!?\"')]:") return trimmed

        val lastSentence = trimmed
            .split('.', '!', '?', '\n')
            .lastOrNull()
            ?.trim()
            ?.lowercase(Locale.ROOT)
            ?: trimmed.lowercase(Locale.ROOT)

        if (questionStarters.any { lastSentence.startsWith(it) }) {
            return "$trimmed?"
        }

        val wordCount = trimmed.split(Regex("\\s+")).count { it.isNotBlank() }
        return if (wordCount >= 3) "$trimmed." else trimmed
    }
}
