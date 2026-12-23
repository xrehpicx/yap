package com.yapdictate.android.ime

import android.text.InputType.TYPE_CLASS_NUMBER
import android.text.InputType.TYPE_CLASS_TEXT
import android.text.InputType.TYPE_NUMBER_VARIATION_PASSWORD
import android.text.InputType.TYPE_TEXT_FLAG_MULTI_LINE
import android.text.InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS
import android.text.InputType.TYPE_TEXT_VARIATION_EMAIL_ADDRESS
import android.text.InputType.TYPE_TEXT_VARIATION_PASSWORD
import android.text.InputType.TYPE_TEXT_VARIATION_URI
import android.text.InputType.TYPE_TEXT_VARIATION_VISIBLE_PASSWORD
import android.text.InputType.TYPE_TEXT_VARIATION_WEB_PASSWORD
import android.view.inputmethod.EditorInfo.IME_ACTION_SEND
import android.view.inputmethod.EditorInfo.IME_FLAG_NO_ENTER_ACTION
import android.view.inputmethod.EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class FieldPolicyTest {
    /** No suggestions, no corrections, nothing learned, nothing kept. */
    private fun assertPrivate(name: String, field: FieldInfo) {
        assertFalse("$name suggests", field.allowSuggestions)
        assertFalse("$name autocorrects", field.allowAutocorrect)
        assertFalse("$name learns", field.allowLearning)
        assertTrue("$name keeps", field.keepsNothing)
    }

    @Test fun passwordsOfEveryKind() {
        for ((name, type) in mapOf(
            "password" to (TYPE_CLASS_TEXT or TYPE_TEXT_VARIATION_PASSWORD),
            "visible password" to (TYPE_CLASS_TEXT or TYPE_TEXT_VARIATION_VISIBLE_PASSWORD),
            "web password" to (TYPE_CLASS_TEXT or TYPE_TEXT_VARIATION_WEB_PASSWORD),
            "PIN" to (TYPE_CLASS_NUMBER or TYPE_NUMBER_VARIATION_PASSWORD),
        )) {
            val field = describeField(type, 0)
            assertPrivate(name, field)
            assertTrue(name, field.isPassword)
            assertTrue(name, field.forbidsCloudSpeech)
            assertFalse(name, field.allowGlide)
        }
    }

    @Test fun fieldsThatAskForNoSuggestions() {
        val field = describeField(TYPE_CLASS_TEXT or TYPE_TEXT_FLAG_NO_SUGGESTIONS, 0)
        assertPrivate("no suggestions", field)
        assertFalse(field.isPassword)
        // Swiping still works, from the built-in words alone.
        assertTrue(field.allowGlide)
    }

    @Test fun incognitoFields() {
        val field = describeField(TYPE_CLASS_TEXT, IME_FLAG_NO_PERSONALIZED_LEARNING or IME_ACTION_SEND)
        assertPrivate("incognito", field)
        assertTrue(field.isIncognito)
        assertTrue(field.forbidsCloudSpeech)
        assertFalse(field.isPassword)
        assertEquals(EnterAction.Send, field.actionLabel)
        assertPrivate("incognito number", describeField(TYPE_CLASS_NUMBER, IME_FLAG_NO_PERSONALIZED_LEARNING))
    }

    @Test fun anOrdinaryFieldGetsEverything() {
        val field = describeField(TYPE_CLASS_TEXT, 0)
        assertTrue(field.allowSuggestions && field.allowAutocorrect && field.allowLearning && field.allowGlide)
        assertFalse(field.keepsNothing || field.forbidsCloudSpeech)
    }

    @Test fun addressesAreNotWordsButNotPrivateEither() {
        for (type in listOf(TYPE_TEXT_VARIATION_EMAIL_ADDRESS, TYPE_TEXT_VARIATION_URI)) {
            val field = describeField(TYPE_CLASS_TEXT or type, 0)
            assertFalse(field.allowSuggestions || field.allowAutocorrect || field.allowLearning || field.allowGlide)
            assertFalse(field.keepsNothing)
        }
    }

    @Test fun enterMakesANewLineWhereTheAppSaysSo() {
        assertEquals(EnterAction.Newline, describeField(TYPE_CLASS_TEXT or TYPE_TEXT_FLAG_MULTI_LINE, IME_ACTION_SEND).actionLabel)
        assertEquals(EnterAction.Newline, describeField(TYPE_CLASS_TEXT, IME_ACTION_SEND or IME_FLAG_NO_ENTER_ACTION).actionLabel)
    }
}
