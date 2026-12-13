package org.vqrlib.androidjavademo;

/**
 * Extracts a tightly packed grayscale buffer from the Y (luma) plane of a
 * {@code YUV_420_888} camera frame.
 *
 * <p><b>Why this class exists.</b> The Y plane of a camera frame is grayscale,
 * which is exactly what {@code VqrReceiver.pushGray()} wants — but the plane is
 * almost never tightly packed. Its {@code rowStride} is usually LARGER than the
 * image width (alignment padding, often 16/64-byte aligned) and the buffer may
 * carry extra padding rows at the end. A bulk copy of the whole buffer shears
 * every row by the padding amount and nothing ever decodes.</p>
 *
 * <p>So we copy row by row:</p>
 * <pre>{@code
 * for (int row = 0; row < height; row++) {
 *     for (int col = 0; col < width; col++) {
 *         out[row * width + col] = buf[row * rowStride + col * pixelStride];
 *     }
 * }
 * }</pre>
 *
 * <p><b>Over-reported stride.</b> Some devices hand over a buffer that is already
 * packed ({@code length == width * height}) while still reporting a larger
 * {@code rowStride}. Copying with the reported stride would run off the end of
 * the buffer, so when the length says "packed" we fall back to a packed stride
 * ({@code rowStride = width}, {@code pixelStride = 1}).</p>
 */
public final class YuvYPlane {

    private YuvYPlane() {}

    /**
     * @param width       frame width in pixels
     * @param height      frame height in pixels
     * @param src         the Y plane bytes (as read from the ImageProxy buffer)
     * @param rowStride   the plane's reported row stride in bytes
     * @param pixelStride the plane's reported pixel stride (1 for the Y plane)
     * @return a packed {@code width * height} grayscale buffer
     * @throws IllegalArgumentException if the geometry cannot be satisfied
     */
    public static byte[] extract(int width, int height, byte[] src, int rowStride, int pixelStride) {
        return extract(width, height, src, rowStride, pixelStride, null);
    }

    /**
     * Same as {@link #extract(int, int, byte[], int, int)} but writes into a
     * caller-supplied reusable buffer (avoids a per-frame allocation).
     *
     * @param out reusable destination of at least {@code width * height} bytes,
     *            or {@code null} to allocate
     */
    public static byte[] extract(int width, int height, byte[] src, int rowStride, int pixelStride, byte[] out) {
        if (width <= 0 || height <= 0) {
            throw new IllegalArgumentException("bad frame size " + width + "x" + height);
        }
        if (src == null) {
            throw new IllegalArgumentException("Y plane buffer is null");
        }
        if (pixelStride < 1) {
            throw new IllegalArgumentException("bad pixelStride " + pixelStride);
        }

        final int packedLen = width * height;

        int effRowStride = rowStride;
        int effPixelStride = pixelStride;

        // The buffer is already tightly packed but the plane over-reports its
        // stride: honour the actual buffer length instead.
        if (src.length == packedLen && (effRowStride != width || effPixelStride != 1)) {
            effRowStride = width;
            effPixelStride = 1;
        }
        if (effRowStride < width) {
            // A row stride smaller than the row itself is nonsense; treat as packed.
            effRowStride = width;
            effPixelStride = 1;
        }

        final int required = (height - 1) * effRowStride + (width - 1) * effPixelStride + 1;
        if (required > src.length) {
            throw new IllegalArgumentException(
                    "Y plane too small: " + width + "x" + height
                            + " needs " + required + " bytes at rowStride=" + effRowStride
                            + " pixelStride=" + effPixelStride + " but only " + src.length + " available");
        }

        final byte[] dst = (out != null && out.length >= packedLen) ? out : new byte[packedLen];

        if (effRowStride == width && effPixelStride == 1) {
            // Fast path: rows are already contiguous.
            for (int row = 0; row < height; row++) {
                System.arraycopy(src, row * width, dst, row * width, width);
            }
        } else {
            // Correct path: de-interleave row by row.
            for (int row = 0; row < height; row++) {
                final int base = row * effRowStride;
                final int dstBase = row * width;
                for (int col = 0; col < width; col++) {
                    dst[dstBase + col] = src[base + col * effPixelStride];
                }
            }
        }
        return dst;
    }

    /**
     * True when the reported strides need real work (i.e. the plane is not
     * already packed). Handy for logging.
     */
    public static boolean isPadded(int width, int rowStride, int pixelStride) {
        return rowStride != width || pixelStride != 1;
    }
}
