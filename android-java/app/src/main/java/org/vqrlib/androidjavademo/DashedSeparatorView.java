package org.vqrlib.androidjavademo;

import android.content.Context;
import android.graphics.Canvas;
import android.graphics.DashPathEffect;
import android.graphics.Paint;
import android.util.AttributeSet;
import android.view.View;

/**
 * Dashed separator between QR channel cells.
 *
 * Marks the cell boundary for the receiver's grid split
 * ({@code VqrLib.scanGrayGrid} splits at the midlines — the dashes sit
 * exactly there) and gives the user a visual aiming guide. The dashes live
 * in the gap strip only — never on the codes — which is what keeps them
 * from interfering with QR detection (verified in Rust: dashed 2×2 +
 * per-cell single-code scans decode 4/4 at every code scale).
 */
public class DashedSeparatorView extends View {

    private final Paint paint = new Paint(Paint.ANTI_ALIAS_FLAG);

    public DashedSeparatorView(Context context) {
        this(context, null);
    }

    public DashedSeparatorView(Context context, AttributeSet attrs) {
        this(context, attrs, 0);
    }

    public DashedSeparatorView(Context context, AttributeSet attrs, int defStyleAttr) {
        super(context, attrs, defStyleAttr);
        setBackgroundColor(0xFFFFFFFF); // hard white: QR quiet zone
    }

    @Override
    protected void onDraw(Canvas canvas) {
        float d = getResources().getDisplayMetrics().density;
        paint.setColor(0xFF222222);
        paint.setStrokeWidth(2f * d);
        paint.setPathEffect(new DashPathEffect(new float[] { 10f * d, 6f * d }, 0f));
        float w = getWidth();
        float h = getHeight();
        if (w <= h) {
            canvas.drawLine(w / 2f, 0f, w / 2f, h, paint); // vertical strip
        } else {
            canvas.drawLine(0f, h / 2f, w, h / 2f, paint); // horizontal strip
        }
    }
}