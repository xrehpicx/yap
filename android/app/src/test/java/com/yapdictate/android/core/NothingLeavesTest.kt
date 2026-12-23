package com.yapdictate.android.core

import org.junit.Assert.assertEquals
import org.junit.Test
import org.w3c.dom.Element
import java.io.File
import javax.xml.parsers.DocumentBuilderFactory

/** Android must not carry Yap's files off this phone, to a Google account or to another phone. */
class NothingLeavesTest {
    private fun xml(path: String) = DocumentBuilderFactory.newInstance().newDocumentBuilder().parse(File("src/main/$path")).documentElement
    private fun Element.all(tag: String) = getElementsByTagName(tag).let { found -> (0 until found.length).map { found.item(it) as Element } }
    private fun Element.leftOutWhole() = all("exclude").filter { it.getAttribute("path") == "." }.map { it.getAttribute("domain") }.toSet()

    private val stores = setOf("root", "file", "database", "sharedpref", "external")

    @Test fun backupIsOff() {
        val app = xml("AndroidManifest.xml").all("application").single()
        assertEquals("false", app.getAttribute("android:allowBackup"))
        assertEquals("@xml/data_extraction_rules", app.getAttribute("android:dataExtractionRules"))
        assertEquals("@xml/backup_rules", app.getAttribute("android:fullBackupContent"))
    }

    /** Quick Dictate listens as soon as it opens, so opening it is for Yap alone. */
    @Test fun otherAppsCanOnlyOpenWhatAndroidNeedsThemTo() {
        val app = xml("AndroidManifest.xml").all("application").single()
        val parts = listOf("activity", "service", "receiver", "provider").flatMap { app.all(it) }
        assertEquals("false", parts.single { it.getAttribute("android:name") == ".QuickDictateActivity" }.getAttribute("android:exported"))
        for (part in parts.filter { it.getAttribute("android:exported") != "false" }) {
            assertEquals(part.getAttribute("android:name"), true, part.all("intent-filter").isNotEmpty())
        }
    }

    @Test fun andWouldTakeNothingIfItWereOn() {
        assertEquals(stores, xml("res/xml/backup_rules.xml").leftOutWhole())
        val rules = xml("res/xml/data_extraction_rules.xml")
        for (way in listOf("cloud-backup", "device-transfer")) {
            val left = rules.all(way).single()
            assertEquals(way, stores + stores.minus("external").map { "device_$it" }, left.leftOutWhole())
            assertEquals(way, 0, left.all("include").size)
        }
    }
}
