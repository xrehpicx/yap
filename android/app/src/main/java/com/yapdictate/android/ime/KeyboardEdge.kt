package com.yapdictate.android.ime

import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.drawscope.DrawScope
import androidx.compose.ui.unit.dp

/** No more than the clear room over the keyboard: an outward curve is drawn in it. */
internal val EdgeRadius = 24.dp

/**
 * The outward curve: the keyboard's sides sweep up from its top edge at [y] to meet the app, as if
 * the app were a rounded card resting in it.
 */
internal fun DrawScope.outwardCurve(colour: Color, radius: Float, y: Float = 0f) {
    if (radius <= 0f) return
    val right = size.width
    val seam = y + 1f
    drawPath(Path().apply {
        moveTo(0f, y - radius)
        arcTo(Rect(0f, y - 2 * radius, 2 * radius, y), 180f, -90f, false)
        lineTo(radius, seam)
        lineTo(0f, seam)
        close()
        moveTo(right, y - radius)
        arcTo(Rect(right - 2 * radius, y - 2 * radius, right, y), 0f, 90f, false)
        lineTo(right - radius, seam)
        lineTo(right, seam)
        close()
    }, colour)
}
