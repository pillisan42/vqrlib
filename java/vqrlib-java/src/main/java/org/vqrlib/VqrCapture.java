package org.vqrlib;

import java.util.ArrayList;
import java.util.List;

/**
 * A capture source (webcam / screen / clipboard / file) yielding grayscale
 * frames. Owns a native handle — call {@link #close()} when done.
 *
 * <p>{@link #nextGray()} returning {@code null} is <b>normal</b>: it means
 * "nothing new right now", not an error.</p>
 */
public final class VqrCapture implements AutoCloseable {

    private long handle;

    /**
     * Opens a capture source.
     *
     * @param kind  one of {@link CaptureKind}
     * @param arg   kind-specific argument (webcam device id, monitor index as
     *              string, file path for FILE); may be null where not needed
     * @param w     requested frame width (0 = source default)
     * @param h     requested frame height (0 = source default)
     */
    public static VqrCapture open(CaptureKind kind, String arg, int w, int h) {
        NativeLoader.load();
        CaptureKind k = kind == null ? CaptureKind.WEBCAM : kind;
        long handle = nativeOpen(k.code(), arg, w, h);
        if (handle == 0) throw new VqrException("failed to open capture source " + k);
        return new VqrCapture(handle);
    }

    private VqrCapture(long handle) { this.handle = handle; }

    /** Next grayscale frame, or {@code null} if nothing new is available. */
    public GrayFrame nextGray() {
        check();
        int[] dims = new int[2];
        byte[] px = nativeNextGray(handle, dims);
        return px == null ? null : new GrayFrame(dims[0], dims[1], px);
    }

    /** Human-readable description of the active source (device name, monitor, ...). */
    public String description() {
        check();
        return nativeDescription(handle);
    }

    /** Lists available webcam identifiers. Empty when no cameras / capture disabled. */
    public static List<String> listCameras() {
        NativeLoader.load();
        List<String> out = new ArrayList<>();
        for (String line : VqrLib.listCamerasRaw().split("\n", -1)) {
            if (!line.isBlank()) out.add(line);
        }
        return out;
    }

    @Override
    public void close() {
        if (handle != 0) {
            nativeClose(handle);
            handle = 0;
        }
    }

    private VqrCapture check() {
        if (handle == 0) throw new VqrException("capture is closed");
        return this;
    }

    // --- natives -----------------------------------------------------------

    private static native long   nativeOpen(int kind, String arg, int width, int height);
    private static native byte[] nativeNextGray(long h, int[] dims);
    private static native String nativeDescription(long h);
    private static native void   nativeClose(long h);
}
