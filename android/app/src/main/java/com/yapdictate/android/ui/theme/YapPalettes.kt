package com.yapdictate.android.ui.theme

import android.content.Context
import android.os.Build
import androidx.compose.material3.ColorScheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.dynamicDarkColorScheme
import androidx.compose.material3.dynamicLightColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.lerp
import com.yapdictate.android.core.YapLook
import com.yapdictate.android.core.YapThemeMode
import kotlin.math.PI
import kotlin.math.cos
import kotlin.math.pow
import kotlin.math.sin

/**
 * The one place Yap's colours come from: the app, the keyboard and the widgets all call this, so
 * they can't drift apart.
 */
fun yapColorScheme(context: Context, look: YapLook, dark: Boolean): ColorScheme {
    val scheme = when {
        look.mode == YapThemeMode.DYNAMIC && Build.VERSION.SDK_INT >= 31 ->
            if (dark) dynamicDarkColorScheme(context) else dynamicLightColorScheme(context)
        else -> fixedScheme(look.mode, dark)
    }
    return if (dark && look.trueBlack) scheme.onTrueBlack() else scheme
}

/** Every theme that doesn't depend on the wallpaper. */
internal fun fixedScheme(mode: YapThemeMode, dark: Boolean): ColorScheme {
    val hues = palettes[mode] ?: return if (dark) SignatureDark else SignatureLight
    return schemes.getOrPut(mode to dark) { if (dark) hues.dark() else hues.light() }
}

private val schemes = HashMap<Pair<YapThemeMode, Boolean>, ColorScheme>()

/**
 * Pure black behind everything, so those AMOLED pixels switch off. Cards and keys keep a trace of
 * the theme's tint, just darker, so they still read as separate from the black.
 */
internal fun ColorScheme.onTrueBlack(): ColorScheme {
    fun dim(c: Color, keep: Float) = lerp(Color.Black, c, keep)
    return copy(
        background = Color.Black,
        surface = Color.Black,
        surfaceDim = Color.Black,
        surfaceContainerLowest = Color.Black,
        // The keyboard's backdrop.
        surfaceContainer = Color.Black,
        surfaceContainerLow = dim(surfaceContainerLow, 0.9f),
        surfaceContainerHigh = dim(surfaceContainerHigh, 0.88f),
        surfaceContainerHighest = dim(surfaceContainerHighest, 0.9f),
        surfaceBright = dim(surfaceBright, 0.85f),
    )
}

/** One theme, in the dark and in daylight. */
private interface Palette {
    fun dark(): ColorScheme
    fun light(): ColorScheme
}

/** A colour by its hue (degrees in OKLCH) and strength. The lightness is up to where it's used. */
private class Tint(val hue: Double, val chroma: Double) {
    /**
     * How light it is at its most vivid on a dark screen. Every hue has its own: yellow has to be
     * bright, while a red that bright is only salmon.
     */
    val vivid: Double by lazy {
        (68..88 step 2).map { it / 100.0 }.maxBy { l ->
            var c = chroma
            while (c > 0 && !inGamut(l, c, hue)) c -= 0.004
            // Between equals, the lighter one is easier to read.
            c + l * 0.02
        }
    }

    /**
     * The colour in its deep form, for large areas with light text. Orange and yellow only get muddy when they're
     * darkened, so they go by way of burnt gold, and lime by way of green.
     */
    val deep: Color by lazy {
        when (hue) {
            in 40.0..112.0 -> oklch(0.52, chroma, 50 + (hue - 50) * 0.35)
            in 112.0..138.0 -> oklch(0.47, chroma, 142.0)
            else -> oklch(0.44, chroma * 0.9, hue)
        }
    }
}

/**
 * A theme of three colours that hold their own, on a [ground] with a colour too. [main] is for what
 * you press, [second] for the keyboard's other keys and quiet buttons, [third] for what stands out.
 *
 * [soak] is how far the ground comes up from near-black towards the colour itself: 0 is a tinted
 * dark, 1 floods the screen. By day a colour like yellow can't be read on white, so [day] can stand
 * in for [main] there, which then shows up in the larger areas. [dayGround] does the same for a
 * ground that's brown in the dark and should be sunny by day, and [dayArea] for areas that would
 * then be lost on it.
 */
private class Paints(
    val ground: Tint,
    val main: Tint,
    val glow: Double,
    val second: Tint,
    val third: Tint,
    val soak: Double = 0.0,
    val day: Tint = main,
    val dayGround: Tint = ground,
    val dayArea: Tint = main,
) : Palette {
    override fun dark(): ColorScheme {
        val floor = 0.165 + 0.105 * soak
        fun ground(up: Double, strength: Double = 1.0) = oklch(floor + up, ground.chroma * strength, ground.hue)
        fun of(t: Tint, l: Double, strength: Double) = oklch(l, t.chroma * strength, t.hue)
        val words = oklch(0.955, minOf(ground.chroma * 0.3, 0.02), ground.hue)
        return darkColorScheme(
            primary = of(main, glow, 1.0),
            onPrimary = of(main, 0.20, 0.4),
            primaryContainer = main.deep,
            onPrimaryContainer = of(main, 0.97, 0.2),
            secondary = of(second, second.vivid, 1.0),
            onSecondary = of(second, 0.18, 0.4),
            secondaryContainer = second.deep,
            onSecondaryContainer = of(second, 0.97, 0.2),
            tertiary = of(third, third.vivid, 1.0),
            onTertiary = of(third, 0.18, 0.4),
            tertiaryContainer = third.deep,
            onTertiaryContainer = of(third, 0.97, 0.2),
            background = ground(0.0),
            onBackground = words,
            surface = ground(0.0),
            onSurface = words,
            surfaceVariant = ground(0.20),
            onSurfaceVariant = oklch(0.86, minOf(ground.chroma * 0.6, 0.05), ground.hue),
            surfaceDim = ground(0.0),
            surfaceBright = ground(0.175),
            surfaceContainerLowest = ground(-0.035),
            surfaceContainerLow = ground(0.035),
            surfaceContainer = ground(0.055),
            surfaceContainerHigh = ground(0.095, 1.05),
            surfaceContainerHighest = ground(0.14, 1.1),
            outline = oklch(0.72, minOf(ground.chroma, 0.08), ground.hue),
            outlineVariant = ground(0.24),
            error = Color(0xFFFFB4AB),
            onError = Color(0xFF690005),
        )
    }

    override fun light(): ColorScheme {
        val paper = 0.97 - 0.075 * soak
        val tint = dayGround.chroma * (0.55 + 0.45 * soak)
        fun ground(down: Double, strength: Double = 1.0) = oklch(paper - down, tint * strength, dayGround.hue)
        fun of(t: Tint, l: Double, strength: Double) = oklch(l, t.chroma * strength, t.hue)
        val words = oklch(0.21, minOf(dayGround.chroma * 0.4, 0.05), dayGround.hue)
        return lightColorScheme(
            primary = of(day, 0.50, 1.0),
            onPrimary = Color.White,
            primaryContainer = of(dayArea, 0.86, 0.9),
            onPrimaryContainer = of(dayArea, 0.25, 0.5),
            secondary = of(second, 0.47, 0.8),
            onSecondary = Color.White,
            secondaryContainer = of(second, 0.80, 0.85),
            onSecondaryContainer = of(second, 0.24, 0.4),
            tertiary = of(third, 0.48, 1.0),
            onTertiary = Color.White,
            tertiaryContainer = of(third, 0.85, 0.9),
            onTertiaryContainer = of(third, 0.25, 0.5),
            background = ground(0.0),
            onBackground = words,
            surface = ground(0.0),
            onSurface = words,
            surfaceVariant = ground(0.09, 1.3),
            onSurfaceVariant = oklch(0.36, minOf(dayGround.chroma * 0.7, 0.08), dayGround.hue),
            surfaceDim = ground(0.10, 1.2),
            surfaceBright = ground(0.0),
            surfaceContainerLowest = Color.White,
            surfaceContainerLow = ground(0.02, 1.1),
            surfaceContainer = ground(0.04, 1.25),
            surfaceContainerHigh = ground(0.06, 1.35),
            surfaceContainerHighest = ground(0.095, 1.7),
            outline = oklch(0.55, minOf(dayGround.chroma, 0.1), dayGround.hue),
            outlineVariant = ground(0.15, 1.4),
        )
    }
}

/** A theme of one colour, and a trace of another. */
private class Hues(
    val main: Double,
    val chroma: Double,
    val accent: Double,
    val accentChroma: Double = 0.10,
    val neutral: Double = 0.012,
    val mainDark: Double = 0.77,
    val mainLight: Double = 0.50,
) : Palette {
    override fun dark() = darkColorScheme(
        primary = oklch(mainDark, chroma, main),
        onPrimary = oklch(0.20, chroma * 0.4, main),
        primaryContainer = oklch(0.34, chroma * 0.55, main),
        onPrimaryContainer = oklch(0.93, chroma * 0.3, main),
        secondary = oklch(0.83, chroma * 0.3, main),
        onSecondary = oklch(0.28, chroma * 0.25, main),
        secondaryContainer = oklch(0.33, chroma * 0.22, main),
        onSecondaryContainer = oklch(0.92, chroma * 0.15, main),
        tertiary = oklch(0.83, accentChroma, accent),
        onTertiary = oklch(0.28, accentChroma * 0.6, accent),
        tertiaryContainer = oklch(0.36, accentChroma * 0.7, accent),
        onTertiaryContainer = oklch(0.93, accentChroma * 0.5, accent),
        background = oklch(0.165, neutral, main),
        onBackground = oklch(0.93, neutral, main),
        surface = oklch(0.165, neutral, main),
        onSurface = oklch(0.93, neutral, main),
        surfaceVariant = oklch(0.37, neutral * 1.6, main),
        onSurfaceVariant = oklch(0.81, neutral * 1.8, main),
        surfaceDim = oklch(0.165, neutral, main),
        surfaceBright = oklch(0.34, neutral * 1.4, main),
        surfaceContainerLowest = oklch(0.13, neutral, main),
        surfaceContainerLow = oklch(0.20, neutral * 1.1, main),
        surfaceContainer = oklch(0.225, neutral * 1.2, main),
        surfaceContainerHigh = oklch(0.265, neutral * 1.3, main),
        surfaceContainerHighest = oklch(0.305, neutral * 1.4, main),
        outline = oklch(0.66, neutral * 1.8, main),
        outlineVariant = oklch(0.38, neutral * 1.8, main),
        error = Color(0xFFFFB4AB),
        onError = Color(0xFF690005),
    )

    override fun light() = lightColorScheme(
        primary = oklch(mainLight, chroma, main),
        onPrimary = Color.White,
        primaryContainer = oklch(0.91, chroma * 0.35, main),
        onPrimaryContainer = oklch(0.27, chroma * 0.5, main),
        secondary = oklch(0.48, chroma * 0.3, main),
        onSecondary = Color.White,
        secondaryContainer = oklch(0.92, chroma * 0.18, main),
        onSecondaryContainer = oklch(0.27, chroma * 0.2, main),
        tertiary = oklch(0.48, accentChroma, accent),
        onTertiary = Color.White,
        tertiaryContainer = oklch(0.92, accentChroma * 0.5, accent),
        onTertiaryContainer = oklch(0.27, accentChroma * 0.6, accent),
        background = oklch(0.985, neutral * 0.4, main),
        onBackground = oklch(0.22, neutral, main),
        surface = oklch(0.985, neutral * 0.4, main),
        onSurface = oklch(0.22, neutral, main),
        surfaceVariant = oklch(0.90, neutral * 1.2, main),
        onSurfaceVariant = oklch(0.40, neutral * 1.6, main),
        surfaceDim = oklch(0.89, neutral * 0.8, main),
        surfaceBright = oklch(0.985, neutral * 0.4, main),
        surfaceContainerLowest = Color.White,
        surfaceContainerLow = oklch(0.968, neutral * 0.6, main),
        surfaceContainer = oklch(0.952, neutral * 0.8, main),
        surfaceContainerHigh = oklch(0.932, neutral, main),
        surfaceContainerHighest = oklch(0.912, neutral * 1.1, main),
        outline = oklch(0.58, neutral * 1.8, main),
        outlineVariant = oklch(0.84, neutral * 1.4, main),
    )
}

private val palettes = mapOf<YapThemeMode, Palette>(
    // Pink, cyan and lime on midnight purple.
    YapThemeMode.NEON to Paints(Tint(300.0, 0.055), Tint(350.0, 0.25), 0.74, Tint(205.0, 0.15), Tint(128.0, 0.23)),
    YapThemeMode.ACID to Paints(Tint(145.0, 0.045), Tint(124.0, 0.24), 0.90, Tint(298.0, 0.22), Tint(352.0, 0.22), day = Tint(298.0, 0.25)),
    YapThemeMode.ARCADE to Paints(Tint(272.0, 0.06), Tint(97.0, 0.19), 0.89, Tint(262.0, 0.24), Tint(25.0, 0.22), day = Tint(262.0, 0.24)),
    YapThemeMode.VOLCANO to Paints(Tint(25.0, 0.045), Tint(38.0, 0.23), 0.70, Tint(8.0, 0.21), Tint(85.0, 0.18), day = Tint(33.0, 0.22), dayArea = Tint(68.0, 0.19)),
    YapThemeMode.AURORA to Paints(Tint(240.0, 0.055), Tint(160.0, 0.21), 0.86, Tint(296.0, 0.21), Tint(218.0, 0.14)),
    YapThemeMode.MIAMI to Paints(Tint(325.0, 0.06), Tint(188.0, 0.15), 0.87, Tint(355.0, 0.22), Tint(62.0, 0.18), day = Tint(355.0, 0.23)),

    // Blue all over, with yellow to press.
    YapThemeMode.COBALT to Paints(Tint(264.0, 0.17), Tint(98.0, 0.19), 0.90, Tint(222.0, 0.16), Tint(35.0, 0.19), soak = 1.0, day = Tint(264.0, 0.25)),
    YapThemeMode.CHERRY to Paints(Tint(18.0, 0.13), Tint(350.0, 0.16), 0.83, Tint(60.0, 0.18), Tint(165.0, 0.14), soak = 1.0, day = Tint(18.0, 0.22), dayArea = Tint(95.0, 0.17)),
    YapThemeMode.JUNGLE to Paints(Tint(155.0, 0.09), Tint(126.0, 0.23), 0.89, Tint(62.0, 0.16), Tint(350.0, 0.19), soak = 1.0, day = Tint(150.0, 0.18)),
    YapThemeMode.ULTRAVIOLET to Paints(Tint(297.0, 0.18), Tint(332.0, 0.19), 0.82, Tint(265.0, 0.20), Tint(115.0, 0.21), soak = 1.0, day = Tint(300.0, 0.26)),
    YapThemeMode.TANGERINE to Paints(Tint(45.0, 0.10), Tint(66.0, 0.18), 0.83, Tint(15.0, 0.20), Tint(195.0, 0.14), soak = 1.0, day = Tint(32.0, 0.21), dayGround = Tint(62.0, 0.13), dayArea = Tint(102.0, 0.19)),
    YapThemeMode.LAGOON to Paints(Tint(205.0, 0.08), Tint(30.0, 0.18), 0.77, Tint(255.0, 0.18), Tint(96.0, 0.18), soak = 1.0, day = Tint(28.0, 0.21)),

    YapThemeMode.BUBBLEGUM to Paints(Tint(350.0, 0.07), Tint(350.0, 0.16), 0.82, Tint(238.0, 0.13), Tint(98.0, 0.15), soak = 0.4, day = Tint(350.0, 0.22), dayArea = Tint(165.0, 0.14)),
    YapThemeMode.SUNSET to Paints(Tint(330.0, 0.07), Tint(55.0, 0.17), 0.81, Tint(335.0, 0.18), Tint(285.0, 0.17), soak = 0.4, day = Tint(340.0, 0.21), dayGround = Tint(58.0, 0.10), dayArea = Tint(98.0, 0.18)),
    YapThemeMode.SUNFLOWER to Paints(Tint(80.0, 0.05), Tint(92.0, 0.18), 0.88, Tint(145.0, 0.13), Tint(42.0, 0.17), soak = 0.4, day = Tint(145.0, 0.17), dayGround = Tint(98.0, 0.17), dayArea = Tint(65.0, 0.19)),
    YapThemeMode.SHERBET to Paints(Tint(35.0, 0.04), Tint(48.0, 0.12), 0.85, Tint(168.0, 0.11), Tint(318.0, 0.13), soak = 0.3, day = Tint(35.0, 0.17), dayArea = Tint(94.0, 0.16)),
    YapThemeMode.PEACOCK to Paints(Tint(242.0, 0.07), Tint(180.0, 0.14), 0.83, Tint(290.0, 0.19), Tint(85.0, 0.16), soak = 0.2),
    YapThemeMode.MATCHA to Paints(Tint(125.0, 0.045), Tint(124.0, 0.14), 0.85, Tint(75.0, 0.09), Tint(22.0, 0.14), soak = 0.4),

    YapThemeMode.OCEAN to Hues(main = 245.0, chroma = 0.14, accent = 190.0),
    YapThemeMode.MINT to Hues(main = 165.0, chroma = 0.14, accent = 230.0, mainDark = 0.80),
    YapThemeMode.GRAPE to Hues(main = 300.0, chroma = 0.16, accent = 350.0),
    YapThemeMode.ROSE to Hues(main = 5.0, chroma = 0.17, accent = 60.0),
    YapThemeMode.CITRUS to Hues(main = 105.0, chroma = 0.16, accent = 145.0, mainDark = 0.87),
    YapThemeMode.MONO to Hues(main = 0.0, chroma = 0.0, accent = 0.0, accentChroma = 0.0, neutral = 0.0, mainDark = 0.95, mainLight = 0.25),
)

/** A note paper that's the same in every theme: [sheet] with [text] on it, [accent] for what's lit up, [swatch] to pick it by. */
internal class PaperColours(val sheet: Color, val text: Color, val accent: Color, val swatch: Color)

/** Red, round by way of green and blue, to pink. */
private val paperTints = listOf(
    Tint(20.0, 0.19), Tint(48.0, 0.17), Tint(88.0, 0.17), Tint(142.0, 0.19), Tint(172.0, 0.14), Tint(208.0, 0.13),
    Tint(245.0, 0.16), Tint(266.0, 0.21), Tint(298.0, 0.21), Tint(328.0, 0.22), Tint(357.0, 0.21),
)
private val darkPapers by lazy {
    paperTints.map { t -> oklch(t.vivid, t.chroma, t.hue).let { PaperColours(t.deep, oklch(0.97, t.chroma * 0.2, t.hue), it, it) } }
}
private val lightPapers by lazy {
    paperTints.map { t ->
        PaperColours(oklch(0.86, t.chroma * 0.8, t.hue), oklch(0.24, t.chroma * 0.4, t.hue), oklch(0.47, t.chroma, t.hue), oklch(0.77, t.chroma, t.hue))
    }
}

/** How many there are, and each of them. */
internal val ownPapers: Int get() = paperTints.size
internal fun ownPaper(index: Int, dark: Boolean) = (if (dark) darkPapers else lightPapers)[index]

/** OKLCH to sRGB, easing off the chroma until the colour fits the screen's gamut. */
internal fun oklch(l: Double, chroma: Double, hueDegrees: Double): Color {
    var c = chroma
    while (c > 0.0 && !inGamut(l, c, hueDegrees)) c = (c - 0.004).coerceAtLeast(0.0)
    val (r, g, b) = linear(l, c, hueDegrees)
    return Color(gamma(r), gamma(g), gamma(b))
}

private fun inGamut(l: Double, c: Double, hueDegrees: Double) = linear(l, c, hueDegrees).all { it in -0.0005..1.0005 }

/** Red, green and blue as light, before the screen's gamma. */
private fun linear(l: Double, c: Double, hueDegrees: Double): DoubleArray {
    val h = hueDegrees * PI / 180
    val a = c * cos(h)
    val b = c * sin(h)
    val lc = (l + 0.3963377774 * a + 0.2158037573 * b).pow(3)
    val mc = (l - 0.1055613458 * a - 0.0638541728 * b).pow(3)
    val sc = (l - 0.0894841775 * a - 1.2914855480 * b).pow(3)
    return doubleArrayOf(
        4.0767416621 * lc - 3.3077115913 * mc + 0.2309699292 * sc,
        -1.2684380046 * lc + 2.6097574011 * mc - 0.3413193965 * sc,
        -0.0041960863 * lc - 0.7034186147 * mc + 1.7076147010 * sc
    )
}

private fun gamma(x: Double): Float {
    val v = x.coerceIn(0.0, 1.0)
    return (if (v <= 0.0031308) 12.92 * v else 1.055 * v.pow(1 / 2.4) - 0.055).toFloat().coerceIn(0f, 1f)
}
