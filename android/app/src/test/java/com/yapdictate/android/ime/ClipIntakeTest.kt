package com.yapdictate.android.ime

import android.text.InputType.TYPE_CLASS_TEXT
import android.text.InputType.TYPE_NULL
import android.text.InputType.TYPE_TEXT_VARIATION_PASSWORD
import android.view.inputmethod.EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class ClipIntakeTest {
    private val now = 1_800_000_000_000L
    private val history = mutableListOf<String>()
    private val intake = ClipIntake { text, _ -> history += text }
    private var shown: FreshClip? = null

    private fun ordinary() = intake.entered(TYPE_CLASS_TEXT, 0)
    private fun incognito() = intake.entered(TYPE_CLASS_TEXT, IME_FLAG_NO_PERSONALIZED_LEARNING)
    private fun look(raw: String?, sensitive: Boolean = false, copiedAt: Long = now, copiedNow: Boolean = false, at: Long = now): FreshClip? {
        shown = intake.take(raw, sensitive, copiedAt, at, copiedNow, shown)
        return shown
    }

    @Test fun nothingIsReadIntoACopyUntilAFieldIsKnown() {
        assertEquals(ClipContext.Unknown, intake.context)
        assertNull(look("from before Yap started"))
        assertNull(look("copied meanwhile", copiedNow = true))
        // The page behind a field isn't one.
        intake.entered(TYPE_NULL, 0)
        assertNull(look("copied meanwhile"))
        assertEquals(emptyList<String>(), history)
    }

    @Test fun theFirstFieldDecides() {
        look("copied early")
        incognito()
        look("copied early")
        assertEquals(emptyList<String>(), history)
        // Seen in private once, it's not kept by the next field either.
        ordinary()
        look("copied early")
        assertEquals(emptyList<String>(), history)
        look("copied later")
        assertEquals(listOf("copied later"), history)
    }

    @Test fun anOrdinaryFirstFieldKeepsWhatWasWaiting() {
        look("copied early")
        ordinary()
        assertEquals("copied early", look("copied early")?.displayPreview)
        assertEquals(listOf("copied early"), history)
    }

    @Test fun aPrivateFieldStaysPrivateAfterTheKeyboardHasGone() {
        for (enter in listOf({ incognito() }, { intake.entered(TYPE_CLASS_TEXT or TYPE_TEXT_VARIATION_PASSWORD, 0) })) {
            ordinary()
            enter()
            intake.entered(TYPE_NULL, 0)
            look("off the private page", copiedNow = true)
            assertEquals(emptyList<String>(), history)
        }
    }

    @Test fun secretsNobodyMarkedArentShown() {
        ordinary()
        for (secret in listOf(
            "Tr0ub4dor&3", "4111 1111 1111 1111", "password: letmein", "ghp_abcdefghijklmnopqrstuvwxyz123456", "Account number: 000123456789",
            "https://example.com/reset?token=abcdef123456", "GB82WEST12345698765432",
        )) assertNull(secret, look(secret, copiedNow = true))
        // Nor does one bring back, or leave up, what was there before.
        look("lunch at one", copiedNow = true)
        assertNull(look("Tr0ub4dor&3", copiedNow = true))
        assertNull(look("lunch at two", sensitive = true, copiedNow = true))
    }

    @Test fun aCodeIsShownOnItsOwn() {
        ordinary()
        for ((clip, code) in mapOf("482913" to "482913", "482 913" to "482 913", "Your Yap code is 482913. Don't share it." to "482913", "Your passcode is 482913" to "482913")) {
            val fresh = look(clip, copiedNow = true)
            assertEquals(clip, code, fresh?.displayPreview)
            assertEquals(clip, FreshClip(code, code, now), fresh)
        }
    }

    @Test fun aNumberNextToACodeIsntTakenForIt() {
        ordinary()
        assertNull(look("Account 12345678: your login code is 4829", copiedNow = true))
        assertNull(look("Your code is 4829, card 4111 1111 1111 1111", copiedNow = true))
        assertNull(look("password: letmein, code 4829", copiedNow = true))
    }

    @Test fun thePillGoesAfterThreeMinutes() {
        ordinary()
        look("lunch at one", copiedNow = true)
        assertEquals("lunch at one", look("lunch at one", at = now + ClipIntake.FRESH_MS)?.text)
        assertNull(look("lunch at one", at = now + ClipIntake.FRESH_MS + 1))
        assertNull(look("an hour old", copiedAt = now - 3_600_000))
    }
}
