package org.vqrlib;

import java.util.ArrayList;
import java.util.List;

/**
 * Static entry point for vqrlib. Loading this class loads the native library
 * {@code libvqrlib_jni} (must be packaged in jniLibs&lt;abi&gt;/).
 */
public final class VqrLib {

    static {
        System.loadLibrary("vqrlib_jni");
    }

    private VqrLib() {}

    /** Library version string, e.g. "vqrlib-jni 0.1.0". */
    public static native String nativeVersion();

    /**
     * Layout-aware scan: splits the image into a {@code cols} x {@code rows}
     * grid at the midlines, scans every cell as a single-code image and
     * returns the union of wire frames found.
     *
     * <p>Multi-channel senders that lay codes out in a grid (2x2 for four)
     * defeat the whole-image multi-code detector, while per-cell single-code
     * scans recover all of them. Dashed separators between the codes mark
     * the cell boundaries for the receiver.
     *
     * @param pixels row-major 8-bit grayscale, {@code w * h} bytes
     */
    public static List<byte[]> scanGrayGrid(byte[] pixels, int w, int h,
            int cols, int rows, int maxPerCell) {
        return unpackPacked(nativeScanGrayGrid(pixels, w, h, cols, rows, maxPerCell));
    }

    /**
     * Detection-only whole-frame scan: returns the wire frames of every QR
     * code detected AND decoded in the image (up to {@code maxCodes}),
     * without touching any receiver state.
     *
     * @param pixels row-major 8-bit grayscale, {@code w * h} bytes
     */
    public static List<byte[]> scanGrayMulti(byte[] pixels, int w, int h, int maxCodes) {
        return unpackPacked(nativeScanGrayMulti(pixels, w, h, maxCodes));
    }

    /** Unpacks the native {@code [u32 len][frame bytes]...} wire-frame format. */
    private static List<byte[]> unpackPacked(byte[] packed) {
        List<byte[]> out = new ArrayList<>();
        if (packed == null) {
            return out;
        }
        int off = 0;
        while (off + 4 <= packed.length) {
            int len = (packed[off] & 0xFF) | ((packed[off + 1] & 0xFF) << 8)
                    | ((packed[off + 2] & 0xFF) << 16) | ((packed[off + 3] & 0xFF) << 24);
            off += 4;
            if (len <= 0 || off + len > packed.length) {
                break;
            }
            byte[] frame = new byte[len];
            System.arraycopy(packed, off, frame, 0, len);
            out.add(frame);
            off += len;
        }
        return out;
    }

    private static native byte[] nativeScanGrayGrid(byte[] pixels, int w, int h,
            int cols, int rows, int maxPerCell);

    private static native byte[] nativeScanGrayMulti(byte[] pixels, int w, int h, int maxCodes);
}
