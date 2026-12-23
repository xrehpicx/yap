package com.yapdictate.android.core

import androidx.compose.material3.ColorScheme
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.luminance
import com.yapdictate.android.ui.theme.fixedScheme
import com.yapdictate.android.ui.theme.onTrueBlack
import com.yapdictate.android.ui.theme.ownPaper
import com.yapdictate.android.ui.theme.ownPapers
import kotlinx.serialization.json.Json
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class ThemeTest {
    private fun contrast(a: Color, b: Color): Float {
        val x = a.luminance() + 0.05f; val y = b.luminance() + 0.05f
        return maxOf(x, y) / minOf(x, y)
    }

    private val all: List<Pair<String, ColorScheme>> = YapThemeMode.entries.filter { it != YapThemeMode.DYNAMIC }.flatMap { m ->
        listOf("$m light" to fixedScheme(m, false), "$m dark" to fixedScheme(m, true), "$m black" to fixedScheme(m, true).onTrueBlack())
    }

    /** Text people read on the app, keys and widgets, in every theme. */
    @Test fun everyThemeIsReadable() {
        val bad = all.flatMap { (name, c) ->
            listOf(
                Triple("onSurface/surface", c.onSurface, c.surface),
                Triple("key label", c.onSurface, c.surfaceContainerHighest),
                Triple("onSurfaceVariant/card", c.onSurfaceVariant, c.surfaceContainerHigh),
                Triple("onSurfaceVariant/surface", c.onSurfaceVariant, c.surface),
                Triple("primary button", c.onPrimary, c.primary),
                Triple("pill widget", c.onPrimaryContainer, c.primaryContainer),
                Triple("widget card", c.onSecondaryContainer, c.secondaryContainer),
                Triple("widget catch-up", c.onTertiaryContainer, c.tertiaryContainer),
                Triple("on second", c.onSecondary, c.secondary),
                Triple("on third", c.onTertiary, c.tertiary),
            ).filter { contrast(it.second, it.third) < 4.5f }.map { "$name ${it.first} ${"%.1f".format(contrast(it.second, it.third))}" } +
                listOf("accent" to c.primary).filter { contrast(it.second, c.surface) < 3f }.map { "$name accent ${contrast(it.second, c.surface)}" }
        }
        assertTrue("hard to read: $bad", bad.isEmpty())
    }

    /** Notes have papers of their own as well as the theme's, and you can read on all of them. */
    @Test fun papersAreReadableAndAllDifferent() {
        assertEquals(YapNote.PAPERS, YapNote.THEME_PAPERS + ownPapers)
        for (dark in listOf(true, false)) {
            val papers = List(ownPapers) { ownPaper(it, dark) }
            papers.forEachIndexed { i, p ->
                assertTrue("$i dark=$dark text", contrast(p.text, p.sheet) >= 4.5f)
                assertTrue("$i dark=$dark accent ${contrast(p.accent, p.sheet)}", contrast(p.accent, p.sheet) >= 2.2f)
            }
            for (i in papers.indices) for (j in 0 until i) {
                val (a, b) = papers[i].swatch to papers[j].swatch
                val apart = maxOf(kotlin.math.abs(a.red - b.red), kotlin.math.abs(a.green - b.green), kotlin.math.abs(a.blue - b.blue))
                assertTrue("$i and $j look alike, dark=$dark", apart > 0.1f)
            }
        }
    }

    /** The microphone, Shift and the keyboard's other coloured keys don't melt into what they're on. */
    @Test fun colouredKeysStandOut() {
        fun apart(a: Color, b: Color) = kotlin.math.sqrt(
            (a.red - b.red).let { it * it } + (a.green - b.green).let { it * it } + (a.blue - b.blue).let { it * it }
        )
        val lost = YapThemeMode.entries.filter { it.group != YapThemeGroup.ORIGINAL }.flatMap { m ->
            listOf("light" to fixedScheme(m, false), "dark" to fixedScheme(m, true), "black" to fixedScheme(m, true).onTrueBlack()).flatMap { (name, c) ->
                listOf("primary" to c.primaryContainer, "second" to c.secondaryContainer).flatMap { (which, key) ->
                    listOf(c.surfaceContainer, c.surfaceContainerHighest).map { "$m $name $which" to apart(key, it) }
                }
            }
        }.filter { it.second < 0.14f }
        assertTrue("$lost", lost.isEmpty())
    }

    /** Three colours a glance can tell apart, on a ground that isn't grey. */
    @Test fun newThemesAreColourful() {
        fun hue(c: Color): Float {
            val max = maxOf(c.red, c.green, c.blue); val range = max - minOf(c.red, c.green, c.blue)
            val h = when (max) {
                c.red -> (c.green - c.blue) / range
                c.green -> 2 + (c.blue - c.red) / range
                else -> 4 + (c.red - c.green) / range
            }
            return (h * 60 + 360) % 360
        }
        fun apart(a: Color, b: Color) = kotlin.math.abs(hue(a) - hue(b)).let { minOf(it, 360 - it) }
        fun colourful(c: Color) = maxOf(c.red, c.green, c.blue).let { (it - minOf(c.red, c.green, c.blue)) / it }
        val dull = YapThemeMode.entries.filter { it.group != YapThemeGroup.ORIGINAL }.flatMap { m ->
            val c = fixedScheme(m, true)
            listOfNotNull(
                "$m second is like its first".takeIf { apart(c.primary, c.secondary) < 18 },
                "$m third is like its first".takeIf { apart(c.primary, c.tertiary) < 18 },
                "$m third is like its second".takeIf { apart(c.secondary, c.tertiary) < 18 },
                "$m has grey keys".takeIf { colourful(c.surfaceContainerHighest) < 0.2f },
                "$m has grey keys on black".takeIf { colourful(c.onTrueBlack().surfaceContainerHighest) < 0.2f },
            )
        }
        assertTrue("$dull", dull.isEmpty())
    }

    @Test fun trueBlackIsExactlyBlackWithKeysStillVisible() {
        all.filter { it.first.endsWith("black") }.forEach { (name, c) ->
            listOf(c.background, c.surface, c.surfaceContainer, c.surfaceContainerLowest).forEach { assertEquals(name, Color.Black, it) }
            assertTrue("$name keys vanish", contrast(c.surfaceContainerHighest, Color.Black) >= 1.25f)
            assertTrue("$name cards vanish", contrast(c.surfaceContainerLow, Color.Black) >= 1.08f)
        }
    }

    @Test fun trueBlackKeepsYourColours() {
        val normal = fixedScheme(YapThemeMode.YAP_ORANGE, true)
        val black = normal.onTrueBlack()
        assertEquals(normal.primary, black.primary)
        assertEquals(normal.primaryContainer, black.primaryContainer)
        assertEquals(Color(0xFFFF7A42), black.primary)
    }

    @Test fun existingSettingsKeepTheirThemeAndUnknownOnesDontWipeEverything() {
        val json = Json { ignoreUnknownKeys = true; coerceInputValues = true }
        val old = json.decodeFromString<YapSettings>("""{"themeMode":"YAP_ORANGE","ownerName":"Sam"}""")
        assertEquals(YapLook(YapThemeMode.YAP_ORANGE), old.look)
        val future = json.decodeFromString<YapSettings>("""{"themeMode":"PLAID","ownerName":"Sam"}""")
        assertEquals("Sam", future.ownerName)
    }
}
