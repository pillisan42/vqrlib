package org.vqrlib;

/**
 * Reassembles a payload from QR frames. Owns a native handle — call
 * {@link #close()} when done. Not thread-safe.
 *
 * <p>{@code push*} return codes: 0 = nothing usable, 1 = accepted,
 * 2 = COMPLETE, -1 = error.
 */
public final class VqrReceiver implements AutoCloseable {

    public static final int RESULT_NOTHING = 0;
    public static final int RESULT_ACCEPTED = 1;
    public static final int RESULT_COMPLETE = 2;
    public static final int RESULT_ERROR = -1;

    private long handle;

    /** FAST scheme (RaptorQ) receiver. */
    public VqrReceiver() { this(0); }

    public VqrReceiver(int scheme) {
        org.vqrlib.VqrLib.nativeVersion(); // force native library load
        this.handle = nativeNew(scheme);
        if (handle == 0) throw new VqrException("native receiver creation failed");
    }

    /** Feeds a grayscale frame (one byte per pixel). */
    public int pushGray(int w, int h, byte[] pixels) { return nativePushGray(handle, w, h, pixels); }

    /** Feeds a grayscale frame, ingesting up to {@code maxCodes} QR codes in it. */
    public int pushGrayMulti(int w, int h, byte[] pixels, int maxCodes) { return nativePushGrayMulti(handle, w, h, pixels, maxCodes); }

    /** Ingests a pre-decoded wire frame (see VqrLib.scanGrayGrid). */
    public int pushWire(byte[] frame) { return nativePushWire(handle, frame); }

    /** Feeds an RGBA frame. */
    public int pushRgba(int w, int h, byte[] pixels) { return nativePushRgba(handle, w, h, pixels); }

    /** Feeds a PNG-encoded image (decoded internally). */
    public int pushPng(byte[] png) { return nativePushPng(handle, png); }

    /** True once the payload is fully reassembled. */
    public boolean isComplete() { return nativeIsComplete(handle); }

    /** Reassembly progress in [0, 1]. */
    public float progress() { return nativeProgress(handle); }

    public long totalChunks() { return nativeTotalChunks(handle); }

    public long receivedChunks() { return nativeReceivedChunks(handle); }

    /** Returns the reassembled payload if complete, else {@code null}. "Takes" the data. */
    public byte[] takeData() { return nativeTakeData(handle); }

    /**
     * The filename the sender suggested, once complete — or {@code null} when
     * the transfer carried none. Valid until {@link #reset()} or the next
     * completed transfer.
     */
    public String filename() { return nativeFilename(handle); }

    /** Clears all progress to start a new transfer with this receiver. */
    public void reset() { nativeReset(handle); }

    @Override
    public void close() {
        if (handle != 0) {
            nativeFree(handle);
            handle = 0;
        }
    }

    // --- natives -----------------------------------------------------------

    private native long     nativeNew(int scheme);
    private native void     nativeFree(long h);
    private native int      nativePushGray(long h, int w, int h2, byte[] pixels);
    private native int      nativePushGrayMulti(long h, int w, int h2, byte[] pixels, int maxCodes);
    private native int      nativePushRgba(long h, int w, int h2, byte[] pixels);
    private native int      nativePushPng(long h, byte[] png);
    private native int      nativePushWire(long h, byte[] frame);

    private native boolean  nativeIsComplete(long h);
    private native float    nativeProgress(long h);
    private native long     nativeTotalChunks(long h);
    private native long     nativeReceivedChunks(long h);
    private native byte[]   nativeTakeData(long h);
    private native void     nativeReset(long h);
    private native String   nativeFilename(long h);
}
