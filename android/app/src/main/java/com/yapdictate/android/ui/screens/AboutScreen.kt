package com.yapdictate.android.ui.screens

import android.content.Context
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.ExpandLess
import androidx.compose.material.icons.rounded.ExpandMore
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.LinkAnnotation
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.TextLinkStyles
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.text.withLink
import androidx.compose.ui.unit.dp
import com.yapdictate.android.BuildConfig
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/** Something Yap is made with, and the file in the app's assets that says whose it is and on what terms. */
internal enum class Credit(val title: String, val about: String, val asset: String) {
    Words("Words & swipes", "AOSP LatinIME, SCOWL, Google Books Ngrams (CC BY 3.0), Tatoeba (CC BY 2.0 FR)", "dict/ATTRIBUTION.txt"),
    Emoji("Emoji", "Unicode and CLDR (Unicode License v3)", "emoji/ATTRIBUTION.txt"),
    Voices("Telling voices apart", "3D-Speaker and sherpa-onnx (Apache 2.0), ONNX Runtime (MIT)", "models/ATTRIBUTION.txt"),
    Libraries("Libraries", "AndroidX, Kotlin, Google Play services, ML Kit and the MIT License", "licenses/LIBRARIES.txt"),
    // These two are the repository's own, copied in by app/build.gradle.kts.
    Notice("Notices for all of Yap", "Everything Yap is built on, on every device", "licenses/NOTICE"),
    License("Apache License 2.0", "Yap's own license, and that of much of the above", "licenses/LICENSE"),
}

/** Settings → About & Licenses. */
@Composable
internal fun AboutAndLicenses() {
    val colors = MaterialTheme.colorScheme
    Surface(shape = RoundedCornerShape(30.dp), color = colors.surfaceContainerLow) {
        Column(Modifier.fillMaxWidth().padding(20.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
            Text("Yap for Android", style = MaterialTheme.typography.titleLarge)
            Text("Version ${BuildConfig.VERSION_NAME}", style = MaterialTheme.typography.bodyMedium, color = colors.onSurfaceVariant)
            Text(
                "Copyright 2026 Raj Sharma. Open source, under the Apache License 2.0. Yap stands on the work of the people below.",
                style = MaterialTheme.typography.bodyMedium,
                color = colors.onSurfaceVariant
            )
        }
    }
    Credit.entries.forEach { CreditCard(it) }
}

@Composable
private fun CreditCard(credit: Credit) {
    val colors = MaterialTheme.colorScheme
    val context = LocalContext.current
    var open by rememberSaveable(credit) { mutableStateOf(credit == Credit.Words) }
    Surface(shape = RoundedCornerShape(30.dp), color = colors.surfaceContainerLow) {
        Column(Modifier.fillMaxWidth()) {
            Row(
                Modifier
                    .fillMaxWidth()
                    .clickable(onClickLabel = if (open) "Hide" else "Read") { open = !open }
                    .padding(horizontal = 20.dp, vertical = 16.dp),
                verticalAlignment = Alignment.CenterVertically
            ) {
                Column(Modifier.weight(1f)) {
                    Text(credit.title, style = MaterialTheme.typography.titleMedium, color = colors.primary)
                    Text(credit.about, style = MaterialTheme.typography.bodySmall, color = colors.onSurfaceVariant)
                }
                Icon(if (open) Icons.Rounded.ExpandLess else Icons.Rounded.ExpandMore, null, tint = colors.onSurfaceVariant)
            }
            AnimatedVisibility(open) {
                val text by produceState("", credit) { value = withContext(Dispatchers.IO) { read(context, credit) } }
                SelectionContainer {
                    Text(
                        linked(text, colors.primary),
                        style = MaterialTheme.typography.bodySmall,
                        modifier = Modifier.padding(start = 20.dp, end = 20.dp, bottom = 20.dp)
                    )
                }
            }
        }
    }
}

private fun read(context: Context, credit: Credit): String =
    runCatching { context.assets.open(credit.asset).bufferedReader().use { it.readText() } }
        .fold(::reflow) { "This text is missing from the app. It's at https://github.com/xrehpicx/yap" }

/** The files are wrapped for a terminal. Joins lines back into paragraphs, so a phone can wrap them itself. */
internal fun reflow(text: String): String = buildString {
    var last = ""
    for (line in text.trimEnd().lines()) {
        val words = line.trim()
        // Only a line that was nearly full goes on in the next one. A title, or an entry in a list, stands alone.
        val goesOn = last.length >= 60 && words.isNotEmpty() && !words.startsWith("- ")
        if (isNotEmpty()) append(if (goesOn) ' ' else '\n')
        append(words)
        last = line
    }
}

private val url = Regex("""https?://[^\s,()]*[^\s,().;]""")

private fun linked(text: String, color: Color): AnnotatedString = buildAnnotatedString {
    val style = TextLinkStyles(SpanStyle(color = color, textDecoration = TextDecoration.Underline))
    var at = 0
    for (found in url.findAll(text)) {
        append(text.substring(at, found.range.first))
        withLink(LinkAnnotation.Url(found.value, style)) { append(found.value) }
        at = found.range.last + 1
    }
    append(text.substring(at))
}
