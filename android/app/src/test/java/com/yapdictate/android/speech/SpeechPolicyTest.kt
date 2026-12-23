package com.yapdictate.android.speech

import com.yapdictate.android.core.YapSettings
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

class SpeechPolicyTest {
    private val both = listOf(true, false)

    @Test fun speechStaysOnThePhoneUnlessYouSaidOtherwise() {
        assertFalse(YapSettings().allowCloudRecognition)
        assertFalse(SpeechPolicy().allowCloud)
        assertFalse(SpeechPolicy.of(YapSettings()).allowCloud)
    }

    /** Every road there is: unavailable, busy, given up on, and whatever the older setting says. */
    @Test fun withoutConsentNothingLeadsToTheCloud() {
        for (prefer in both) for (usable in both) for (gaveUp in both) {
            val policy = SpeechPolicy.of(YapSettings(preferOnDeviceRecognition = prefer))
            assertEquals(if (usable) SpeechRoute.OnDevice else SpeechRoute.Refused, policy.route(usable, gaveUp))
            for (route in SpeechRoute.entries) for (problem in LocalSpeechProblem.entries + null) for (again in both) {
                assertNotEquals(SpeechRecovery.SwitchToCloud, policy.afterFailure(route, problem, again))
            }
        }
    }

    @Test fun aPrivateFieldNeverUsesTheCloudEvenWithConsent() {
        for (prefer in both) for (usable in both) for (gaveUp in both) {
            val policy = SpeechPolicy.of(YapSettings(allowCloudRecognition = true, preferOnDeviceRecognition = prefer), privateField = true)
            assertFalse(policy.allowCloud)
            assertNotEquals(SpeechRoute.Cloud, policy.route(usable, gaveUp))
            for (route in SpeechRoute.entries) for (problem in LocalSpeechProblem.entries + null) for (again in both) {
                assertNotEquals(SpeechRecovery.SwitchToCloud, policy.afterFailure(route, problem, again))
            }
        }
    }

    @Test fun withConsentTheCloudStepsInWhenThePhoneCant() {
        val policy = SpeechPolicy.of(YapSettings(allowCloudRecognition = true))
        assertEquals(SpeechRoute.OnDevice, policy.route(onDeviceUsable = true))
        assertEquals(SpeechRoute.Cloud, policy.route(onDeviceUsable = false))
        assertEquals(SpeechRoute.Cloud, policy.route(onDeviceUsable = true, onDeviceGaveUp = true))
        assertEquals(SpeechRecovery.SwitchToCloud, policy.afterFailure(SpeechRoute.OnDevice, LocalSpeechProblem.Busy, false))
        assertEquals(SpeechRoute.Cloud, policy.copy(preferOnDevice = false).route(onDeviceUsable = true))
    }

    @Test fun aFailureOnThePhoneEndsRatherThanGoingRound() {
        val local = SpeechPolicy()
        assertEquals(SpeechRecovery.TryAgain, local.afterFailure(SpeechRoute.OnDevice, LocalSpeechProblem.Failed, triedAgain = false))
        assertEquals(SpeechRecovery.GiveUp, local.afterFailure(SpeechRoute.OnDevice, LocalSpeechProblem.Failed, triedAgain = true))
        for (problem in listOf(LocalSpeechProblem.Unavailable, LocalSpeechProblem.LanguageMissing, LocalSpeechProblem.Busy)) {
            assertEquals(SpeechRecovery.GiveUp, local.afterFailure(SpeechRoute.OnDevice, problem, triedAgain = false))
        }
    }

    @Test fun theErrorSaysWhatHappenedAndWhatWouldHelp() {
        val open = SpeechPolicy().explain(LocalSpeechProblem.Unavailable, macCanHelp = true)
        listOf("Offline speech isn't available", "didn't send your voice to the cloud", "Get offline speech", "pair your Mac", "allow cloud recognition")
            .forEach { assertTrue("$it: $open", it in open) }
        assertFalse("pair" in SpeechPolicy().explain(LocalSpeechProblem.Unavailable, macCanHelp = false))
        // Allowing it wouldn't change anything here, so it isn't offered.
        val private = SpeechPolicy(privateField = true).explain(LocalSpeechProblem.Busy, macCanHelp = false)
        assertEquals("Offline speech is busy. Yap never uses the cloud in a private field. Try again in a moment.", private)
    }

    /** The engine can't run without a phone, so this holds it to the policy by its source. */
    @Test fun everySurfaceListensUnderThePolicy() {
        val sources = File("src/main/java").walk().filter { it.extension == "kt" }.associate { it.name to it.readText() }
        fun found(what: Regex) = sources.flatMap { (name, text) -> what.findAll(text).map { name to it.value } }

        assertEquals(listOf("YapSpeechEngine.kt"), found(Regex("""SpeechRecognizer\.createSpeechRecognizer\(""")).map { it.first })
        assertTrue(
            Regex("""if \(route == SpeechRoute\.Cloud\) \{\s*recognizers\.open\(SpeechRoute\.Cloud\) \{[^}]*?runCatching \{ SpeechRecognizer\.createSpeechRecognizer""")
                .containsMatchIn(sources.getValue("YapSpeechEngine.kt"))
        )
        val engines = found(Regex("""(?<!class )YapSpeechEngine\([^)]*?policy = \{ SpeechPolicy\.of\(""")).map { it.first }.sorted()
        assertEquals(listOf("HapticsLab.kt", "MainActivity.kt", "QuickDictateActivity.kt", "YapInputMethodService.kt", "YapServices.kt"), engines)
        assertEquals(engines, found(Regex("""(?<!class )\bYapSpeechEngine\(""")).map { it.first }.sorted())
    }
}
