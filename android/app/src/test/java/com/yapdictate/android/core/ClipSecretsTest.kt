package com.yapdictate.android.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class ClipSecretsTest {
    private fun secret(vararg clips: String) = clips.forEach { assertTrue(it, ClipSecrets.isSecret(it)) }
    private fun fine(vararg clips: String) = clips.forEach { assertFalse(it, ClipSecrets.isSecret(it)) }

    @Test fun oneTimeCodes() = secret(
        "482913", "4821", "482 913", "482-913", "G-482913", "X7K9Q2", "WDJB-MJHT",
        "Your verification code is 482913. Don't share it.",
        "Use 482 913 to sign in",
        "Your code: AB12CD",
        "Hello! " + "We look forward to seeing you. ".repeat(10) + "Your login code is 482913.",
        "CVV 123",
    )

    @Test fun paymentNumbers() = secret(
        "4111111111111111", "4111 1111 1111 1111", "4111-1111-1111-1111", "Card: 4111 1111 1111 1111 12/27", "3782 822463 10005",
        "Please pay to DE89 3704 0044 0532 0130 00", "GB82WEST12345698765432",
    )

    @Test fun domesticAccountNumbers() = secret(
        "Account number: 000123456789", "account # 12345678", "Acct 4455667788", "acct#4455667788", "ACCT NO. 1234 5678 90", "a/c 12345678",
        "Routing 021000021", "routing number is 021000021", "ABA: 021-000-021", "Checking account: 9876543210", "account no 123456",
        "Sort code 12-34-56", "BSB 062-000", "Bank account (savings) 1234567890",
        "Name: Raj\nRouting: 021000021\nAccount: 000123456789", "021000021 is my routing number", "12345678 (account)",
    )

    @Test fun theWordAccountAloneIsNoSecret() = fine(
        "My account manager is Sam", "Please open an account by Friday", "On account of the rain we moved 12 chairs", "account settings, page 2025",
        "The accountant billed 1234567 units", "Accounts: 12, 15 and 30", "aba therapy starts in 2027",
    )

    @Test fun passwordsAndKeys() = secret(
        "hunter2!Horse", "Tr0ub4dor&3", "xK9mPq2vLw", "k3j9x2m4q7", "raj@example.com Tr0ub4dor&3", "password: letmein", "The password is swordfish",
        "sk-proj-abcdefghijklmnop1234", "ghp_abcdefghijklmnopqrstuvwxyz123456", "AKIAIOSFODNN7EXAMPLE",
        "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.abc", "-----BEGIN OPENSSH PRIVATE KEY-----\nabc",
        "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08",
        "https://example.com/reset?token=abcdef123456", "https://raj:swordfish@example.com/",
    )

    @Test fun whatPeopleUsuallyCopyIsKept() = fine(
        "", "Hello", "See you at 7:30 tomorrow!", "On my way, be there in 10 minutes", "https://example.com/articles/2026/why-yap", "raj@example.com",
        "1600 Amphitheatre Parkway, Mountain View", "+1 (415) 555-0132", "covid19", "The meeting moved from 2025 to 2026", "correct horse battery staple",
        "Order 1234567890123456 has shipped", "internationalization", "Shopping: 12 eggs, 3 pints of milk", "\$1,299.00", "मुझे कल फ़ोन करना",
        "I was spinning wool in 1984 and it was wonderful",
    )

    @Test fun theToolbarStillOffersTheCode() {
        assertEquals("482913", ClipSecrets.oneTimeCode("Your verification code is 482913."))
        assertEquals("4821", ClipSecrets.oneTimeCode(" 4821 "))
        assertNull(ClipSecrets.oneTimeCode("We met in 2019"))
        assertNull(ClipSecrets.oneTimeCode("Spinning since 1984"))
    }

    @Test fun cardNumbersNeedTheirCheckDigit() {
        assertTrue(ClipSecrets.isCardNumber("4111111111111111"))
        assertFalse(ClipSecrets.isCardNumber("4111111111111112"))
        // A time in milliseconds.
        assertFalse(ClipSecrets.isCardNumber("1798028457000"))
    }

    /** Java's patterns can use up the stack on a long run of digits. */
    @Test fun longNumbersFitOnASmallStack() {
        for (text in listOf("1".repeat(4_000), "1 ".repeat(2_000), "12-34 ".repeat(660))) {
            var broke: Throwable? = null
            Thread(null, { try { ClipSecrets.isSecret(text) } catch (e: Throwable) { broke = e } }, "small", 256 * 1024L).apply { start(); join() }
            assertNull("$broke", broke)
        }
    }

    /** It runs on the main thread, on whatever was copied. */
    @Test(timeout = 2_000) fun awkwardTextTakesNoTime() {
        listOf("1 ".repeat(2_000), "1".repeat(4_000), "code ".repeat(800), "A1 ".repeat(1_300), "a@".repeat(2_000), "AB12 CD34 ".repeat(400), "account ".repeat(500), "account no no no no ".repeat(200), "12 34 56 78 is my ".repeat(200), "routing" + " ".repeat(3_900), "eyJ".repeat(1_300))
            .forEach { ClipSecrets.isSecret(it) }
    }
}
