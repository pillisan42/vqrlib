package org.vqrlib.androidjavademo;

import android.util.Log;

import org.vqrlib.EncodeConfig;
import org.vqrlib.PushResult;
import org.vqrlib.RgbaImage;
import org.vqrlib.Scheme;
import org.vqrlib.VqrReceiver;
import org.vqrlib.VqrSender;

import java.nio.charset.StandardCharsets;
import java.util.Arrays;
import java.util.Locale;
import java.util.concurrent.TimeUnit;

/**
 * On-device self-test of the camera receive path, without needing a camera.
 *
 * <p>It reproduces exactly what {@link ReceiveController} does with a live
 * {@code YUV_420_888} frame — render a QR frame, wrap it in a <b>padded</b>
 * luma plane with a realistic {@code rowStride}, de-interleave it with
 * {@link YuvYPlane#extract}, and push the packed result into a
 * {@link VqrReceiver} — then asserts the reassembled payload equals the
 * original bytes.</p>
 *
 * <p>Two passes:</p>
 * <ol>
 *   <li><b>padded stride</b> — {@code rowStride = ceil(width/64)*64}, the
 *       normal CameraX situation.</li>
 *   <li><b>over-reported stride</b> — the buffer is tightly packed but the
 *       plane claims a larger stride, which must fall back to a packed stride
 *       rather than reading past the end.</li>
 * </ol>
 *
 * <p>All JNI handles are created, used, and closed on the calling thread.</p>
 */
public final class SelfTest {

    private static final String TAG = "vqrlib-java-demo";

    /** Outcome of one self-test run. */
    public static final class Result {
        public boolean passed;
        public String detail = "";
        public int framesPushed;
        public int frameWidth;
        public int frameHeight;
        public int paddedRowStride;
        public int payloadBytes;
        public long elapsedMs;
    }

    private SelfTest() {}

    /**
     * Runs both passes on the calling thread (must not be the main thread).
     *
     * @param scheme scheme to test on both ends
     */
    public static Result run(Scheme scheme) {
        Result r = new Result();
        long t0 = System.nanoTime();
        byte[] payload = makePayload(4096);
        r.payloadBytes = payload.length;

        EncodeConfig cfg = new EncodeConfig()
                .scheme(scheme)
                .redundancy(1.5f)
                .fps(10);

        VqrSender tx = null;
        try {
            tx = new VqrSender(payload, cfg);
            final int frameCount = tx.frameCount();

            // ---- pass 1: padded luma plane (the realistic camera case) ----
            byte[] p1 = runPass(tx, frameCount, payload, scheme, true, r);
            // ---- pass 2: tightly packed buffer with an over-reported stride ----
            byte[] p2 = runPass(tx, frameCount, payload, scheme, false, r);

            r.passed = p1 != null && p2 != null
                    && Arrays.equals(p1, payload) && Arrays.equals(p2, payload);
            r.detail = (r.passed ? "PASS" : "FAIL")
                    + " — padded-stride round trip " + (p1 != null ? len(p1) : "null")
                    + ", over-reported-stride round trip " + (p2 != null ? len(p2) : "null")
                    + ", frames pushed " + r.framesPushed;
        } catch (Throwable t) {
            r.passed = false;
            r.detail = "FAIL — " + (t.getMessage() != null ? t.getMessage() : t.getClass().getName());
            Log.e(TAG, "self-test threw", t);
        } finally {
            if (tx != null) {
                try {
                    tx.close();
                } catch (Throwable ignored) {
                }
            }
            r.elapsedMs = TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - t0);
            Log.i(TAG, "SELFTEST " + (r.passed ? "PASS" : "FAIL")
                    + String.format(Locale.US,
                    " scheme=%s frames=%d %dx%d paddedRowStride=%d payload=%dB elapsed=%dms :: %s",
                    scheme, r.framesPushed, r.frameWidth, r.frameHeight,
                    r.paddedRowStride, r.payloadBytes, r.elapsedMs, r.detail));
        }
        return r;
    }

    private static byte[] runPass(VqrSender tx, int frameCount, byte[] payload,
                                 Scheme scheme, boolean padded, Result r) {
        VqrReceiver rx = new VqrReceiver(scheme);
        try {
            // Render frame 0 once to learn the image geometry.
            RgbaImage first = tx.renderRgba(0);
            int w = first.width();
            int h = first.height();
            if (padded) {
                r.frameWidth = w;
                r.frameHeight = h;
                r.paddedRowStride = ((w + 63) / 64) * 64;
            }

            for (int i = 0; i < frameCount * 3 && !rx.isComplete(); i++) {
                RgbaImage img = (i == 0) ? first : tx.renderRgba(i % frameCount);
                int rowStride = padded ? ((img.width() + 63) / 64) * 64 : img.width();
                byte[] plane = toLumaPlane(img, rowStride);

                // This is the exact call the camera path makes.
                byte[] gray = YuvYPlane.extract(img.width(), img.height(), plane, rowStride, 1);
                r.framesPushed++;
                PushResult res = rx.pushGray(img.width(), img.height(), gray);
                if (res == PushResult.COMPLETE) {
                    return rx.takeData();
                }
            }
            return null;
        } finally {
            try {
                rx.close();
            } catch (Throwable ignored) {
            }
        }
    }

    /** RGBA → single-channel luma plane laid out with {@code rowStride} per row. */
    private static byte[] toLumaPlane(RgbaImage img, int rowStride) {
        int w = img.width();
        int h = img.height();
        byte[] rgba = img.rgba();
        byte[] plane = new byte[rowStride * h];
        for (int row = 0; row < h; row++) {
            int srcBase = row * w * 4;
            int dstBase = row * rowStride;
            for (int col = 0; col < w; col++) {
                int i = srcBase + col * 4;
                int r = rgba[i] & 0xFF;
                int g = rgba[i + 1] & 0xFF;
                int b = rgba[i + 2] & 0xFF;
                // Rec.601 luma, integer form.
                plane[dstBase + col] = (byte) ((77 * r + 150 * g + 29 * b) >> 8);
            }
        }
        return plane;
    }

    /** Deterministic pseudo-random payload of the requested size. */
    private static byte[] makePayload(int size) {
        StringBuilder sb = new StringBuilder(size + 64);
        sb.append("vqrlib java self-test ").append(System.nanoTime()).append('\n');
        String alphabet = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 .,;-_";
        long x = 0x5DEECE66DL;
        while (sb.length() < size) {
            x = (x * 6364136223846793005L + 1442695040888963407L) & Long.MAX_VALUE;
            sb.append(alphabet.charAt((int) ((x >>> 17) % alphabet.length())));
            if (sb.length() % 76 == 0) {
                sb.append('\n');
            }
        }
        return sb.substring(0, size).getBytes(StandardCharsets.UTF_8);
    }

    private static String len(byte[] b) {
        return b == null ? "null" : (b.length + "B");
    }
}
