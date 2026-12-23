package com.yapdictate.android.core

/**
 * Tells copied text that must never be written to clipboard history from the rest: one-time codes,
 * card and bank account numbers, passwords and keys. It works from the text alone, for the many
 * apps that don't mark such a copy as sensitive, so it's a guess, and leans towards not keeping.
 */
object ClipSecrets {

    fun isSecret(text: String): Boolean {
        val clip = text.trim()
        return clip.isNotEmpty() && (
            looksLikeOneTimeCode(clip) || hasPaymentNumber(clip) || hasAccountNumber(clip) || hasLabelledSecret(clip) || hasKey(clip) || looksLikePassword(clip)
        )
    }

    // ---------- one-time codes ----------

    private const val CODE_WORDS =
        """(?:code|otp|verify|verification|pin|passcode|log[ -]?in|sign[ -]?in|2fa|one[ -]time|cvv|cvc)"""
    private val codeWord = Regex("""\b$CODE_WORDS\b""", RegexOption.IGNORE_CASE)
    private val digitCode = Regex("""(?<!\d)(\d{4,8})(?!\d)""")
    /** "482 913", "482-913", "G-482913", "X7K9Q2", "WDJB-MJHT". */
    private val writtenCode = Regex(
        """(?:[A-Za-z]{1,3}-)?(?:\d{4,8}|\d{3}[ -]\d{3}|\d{4}[ -]\d{4})|(?=[A-Z]*\d)(?=\d*[A-Z])[A-Z0-9]{6}|[A-Z0-9]{4}-[A-Z0-9]{4}"""
    )
    private const val ANY_CODE = """(?<![\w])(?:[A-Za-z]{1,3}-)?(?:\d{3}[ -]\d{3,4}|\d{3,8}|(?=[A-Z]*\d)[A-Z0-9]{5,8})(?![\w])"""
    private val codeNearWord = Regex("""(?i:\b$CODE_WORDS\b)[\s\S]{0,40}?$ANY_CODE|$ANY_CODE[\s\S]{0,40}?(?i:\b$CODE_WORDS\b)""")

    /** The code to offer for pasting, when [text] is one or is a short message with one in it. */
    fun oneTimeCode(text: String): String? {
        val clip = text.trim()
        if (clip.length in 4..8 && clip.all { it in '0'..'9' }) return clip
        if (clip.length > 180 || !codeWord.containsMatchIn(clip)) return null
        return digitCode.find(clip)?.groupValues?.get(1)
    }

    /**
     * The code the paste pill may show for [text]. Null as well when there's more in it that nobody
     * should see: the first number in a message about your bank account needn't be the code.
     */
    fun codeToOffer(text: String): String? {
        val clip = text.trim()
        val code = oneTimeCode(clip) ?: clip.takeIf { writtenCode.matches(it) } ?: return null
        val around = clip.replaceFirst(code, "")
        return code.takeUnless { hasPaymentNumber(clip) || hasAccountNumber(clip) || hasLabelledSecret(around) || hasKey(clip) }
    }

    private fun looksLikeOneTimeCode(clip: String) =
        oneTimeCode(clip) != null || writtenCode.matches(clip) || codeNearWord.containsMatchIn(clip)

    // ---------- cards and accounts ----------

    // Possessive: it could never give a digit back anyway, and trying costs a stack frame for each one.
    private val digitRun = Regex("""\d(?:[ -]?\d){12,}+""")
    private val iban = Regex("""\b[A-Z]{2}\d{2}(?: ?[A-Z0-9]{4}){2,7}(?: ?[A-Z0-9]{1,3})?\b""")

    private fun hasPaymentNumber(clip: String): Boolean =
        digitRun.findAll(clip).any { run ->
            // An expiry date or a list number may be attached, so every stretch of whole groups counts.
            val groups = run.value.split(' ', '-')
            groups.indices.any { from ->
                var number = ""
                (from until groups.size).asSequence().map { groups[it] }
                    .takeWhile { number.length + it.length <= 19 }
                    .any { number += it; isCardNumber(number) }
            }
        } || iban.findAll(clip.uppercase()).any { isIban(it.value.replace(" ", "")) }

    private const val ACCOUNT_WORDS =
        """(?:a/c|acct|acc|accounts?|routing|aba|rtn|sort[ -]?code|bsb|transit)"""
    /** What may stand between "account" and its number. */
    private const val ACCOUNT_FILLER =
        """(?:[\s:=.,()\#*\-]|number|num|nbr|no|nr|is|code|aba|acct|account|routing|transit|bank|checking|chequing|savings|current)"""
    private const val ACCOUNT_DIGITS = """\d(?:[ -]?\d){5,18}(?!\d)"""
    /** Nothing in a domestic number says what it is, as an IBAN's check digits do, so the words around it have to. */
    private val accountNumber = Regex(
        """(?i)(?<![a-z0-9])$ACCOUNT_WORDS(?![a-z0-9]*[a-z])$ACCOUNT_FILLER{0,16}+$ACCOUNT_DIGITS|""" +
            """(?<!\d)$ACCOUNT_DIGITS[\s,()\-]{0,3}+(?:(?:is|my|the|our|your|bank|checking|chequing|savings|current)\s{1,3}+){0,5}+$ACCOUNT_WORDS(?![a-z0-9])"""
    )

    private fun hasAccountNumber(clip: String) = accountNumber.containsMatchIn(clip)

    /** Issued cards start with 2 to 6 and end in a check digit. */
    internal fun isCardNumber(digits: String): Boolean {
        if (digits.length !in 13..19 || digits[0] !in '2'..'6') return false
        var sum = 0
        digits.reversed().forEachIndexed { i, c ->
            val d = c - '0'
            sum += if (i % 2 == 0) d else (d * 2).let { if (it > 9) it - 9 else it }
        }
        return sum % 10 == 0
    }

    private fun isIban(s: String): Boolean {
        if (s.length !in 15..34) return false
        var rest = 0
        for (c in s.drop(4) + s.take(4)) {
            val v = if (c.isDigit()) c - '0' else c - 'A' + 10
            rest = (if (v > 9) rest * 100 + v else rest * 10 + v) % 97
        }
        return rest == 1
    }

    // ---------- passwords and keys ----------

    private val labelled = Regex(
        """\b(?:password|passwd|pwd|passphrase|passcode|secret|api[ _-]?key|access[ _-]?token|recovery (?:key|code))\b\s*(?:is\b|[:=])\s*\S{4,}""",
        RegexOption.IGNORE_CASE
    )
    private val key = Regex(
        """-----BEGIN [A-Z ]*PRIVATE KEY|\beyJ[\w-]{10,}\.[\w-]{10,}|\b(?:sk|pk|rk)[-_][\w-]{16,}|\bgh[a-z]_\w{20,}|\bgithub_pat_\w{20,}|\bxox[a-z]-[\w-]{10,}|\bAKIA[A-Z0-9]{16}\b|\bAIza[\w-]{30,}"""
    )
    private val address = Regex("""(?i)(?:[a-z][a-z0-9+.-]*://|www\.)\S+|(?:mailto:)?[\w.+-]+@[\w-]+(?:\.[\w-]+)+""")
    /** A link that lets whoever has it in. */
    private val keyInLink = Regex("""(?i)[?&#;](?:[\w-]*(?:token|secret|password|passwd|signature)|key|api_?key|code|otp|auth|sig)=[^&\s]{4,}|://[^/\s:@]+:[^/\s@]+@""")

    private fun hasLabelledSecret(clip: String) = labelled.containsMatchIn(clip)
    private fun hasKey(clip: String) = key.containsMatchIn(clip) || keyInLink.containsMatchIn(clip)

    /** Alone, or next to the name or address it goes with. */
    private fun looksLikePassword(clip: String): Boolean {
        val words = clip.split(Regex("""\s+"""), limit = 4)
        return words.size <= 2 && words.any { !address.matches(it) && isPasswordLike(it) }
    }

    internal fun isPasswordLike(word: String): Boolean {
        if (word.length !in 8..512) return false
        // The end of a sentence isn't part of what makes a password.
        val core = word.trimEnd('.', ',', '!', '?', ';', ':', ')', '"', '\'')
        val lower = core.any { it.isLowerCase() }
        val upper = core.any { it.isUpperCase() }
        val digit = core.any { it.isDigit() }
        val symbol = core.any { it in "!@#$%^&*+=~?<>|\\`{}[]" }
        if (!digit) return symbol && lower && upper
        if (!lower && !upper) return false
        if (symbol || lower && upper) return true
        // One case and digits: "covid19" and "mp3player" are words, "k3j9x2m4q7" isn't.
        val switches = core.zipWithNext().count { (a, b) -> a.isLetter() && b.isDigit() || a.isDigit() && b.isLetter() }
        return core.length >= 10 && switches >= 3
    }
}
