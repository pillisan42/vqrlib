package org.vqrlib.androiddemo

import android.content.Context
import android.graphics.Canvas
import android.graphics.DashPathEffect
import android.graphics.Paint
import android.util.AttributeSet
import android.view.View

/**
 * Dashed separator between QR channel cells.
 *
 * Marks the cell boundary for the receiver's grid split
 * (`VqrLib.scanGrayGrid` splits at the midlines — the dashes sit exactly
 * there) and gives the user a visual aiming guide. The dashes live in the
 * gap strip only — never on the codes — which is what keeps them from
 * interfering with QR detection (verified in Rust: dashed 2×2 + per-cell
 * single-code scans decode 4/4 at every code scale).
 */
class DashedSeparatorView @JvmOverloads constructor(
    context: Context,
    attrs: AttributeSet? = null,
    defStyleAttr: Int = 0,
) : View(context, attrs, defStyleAttr) {

    private val paint = Paint(Paint.ANTI_ALIAS_FLAG)

    init {
        setBackgroundColor(0xFFFFFFFF.toInt()) // hard white: QR quiet zone
    }

    override fun onDraw(canvas: Canvas) {
        val d = resources.displayMetrics.density
        paint.color = 0xFF222222.toInt()
        paint.strokeWidth = 2f * d
        paint.pathEffect = DashPathEffect(floatArrayOf(10f * d, 6f * d), 0f)
        val w = width.toFloat()
        val h = height.toFloat()
        if (w <= h) {
            canvas.drawLine(w / 2f, 0f, w / 2f, h, paint) // vertical strip
        } else {
            canvas.drawLine(0f, h / 2f, w, h / 2f, paint) // horizontal strip
        }
    }
}