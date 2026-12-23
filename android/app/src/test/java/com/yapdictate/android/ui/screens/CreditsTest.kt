package com.yapdictate.android.ui.screens

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

class CreditsTest {
    /** From the app's assets, or the repository's root for the two that are copied in when it's built. */
    private fun read(credit: Credit): String {
        val asset = File("src/main/assets/${credit.asset}")
        return (if (asset.exists()) asset else File("../..", asset.name)).readText()
    }

    @Test fun everyTextOnTheScreenIsThere() {
        for (credit in Credit.entries) assertTrue(credit.name, read(credit).length > 300)
        assertTrue("CC BY 2.0 FR" in read(Credit.Words) && "https://tatoeba.org" in read(Credit.Words))
        assertTrue("UNICODE LICENSE V3" in read(Credit.Emoji))
        assertTrue("3D-Speaker" in read(Credit.Voices))
        assertTrue("Permission is hereby granted, free of charge" in read(Credit.Libraries))
        assertTrue("Yap for Android" in read(Credit.Notice))
        assertTrue("Version 2.0, January 2004" in read(Credit.License))
    }

    @Test fun wrappedLinesBecomeParagraphsAgain() {
        val full = "x".repeat(70)
        assertEquals("$full goes on\n\nNext", reflow("$full\ngoes on\n\nNext\n"))
        assertEquals("Yap\nCopyright 2026", reflow("Yap\nCopyright 2026"))
        assertEquals("$full\n- one $full two\n- three", reflow("$full\n  - one $full\n    two\n  - three"))
    }

    @Test fun nothingIsLostOnTheWay() {
        for (credit in Credit.entries) {
            assertEquals(credit.name, read(credit).split(Regex("""\s+""")).filter { it.isNotEmpty() }, reflow(read(credit)).split(Regex("""\s+""")).filter { it.isNotEmpty() })
        }
    }
}
