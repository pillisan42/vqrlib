package org.vqrlib;

/**
 * A prepared, loopable QR "video" of a payload. Owns a native handle — call
 * {@link #close()} when done. Not thread-safe.
 *
 * <p>Sentinel parameter values: {@code chunkLen <= 0}, {@code redundancy < 0},
 * {@code ecLevel < 0}, {@code scale <= 0} mean "library default";
 * {@code quietZone < 0} means "library default"; {@code fps <= 0} means
 * "library default". Scheme: 0 = fast (RaptorQ), 1 = compat. EC: 0 L, 1 M,
 * 2 Q, 3 H.
 */
public final class VqrSender implements AutoCloseable {

    private long handle;

    public VqrSender(byte[] payload) {
        this(payload, 0, -1, -1f, true, false, null, -1, -1, -1, -1, -1);
    }

    public VqrSender(byte[] payload, int scheme, int chunkLen, float redundancy,
                     boolean compressed, boolean brotli, String filename,
                     int ecLevel, int scale, int quietZone, int fps) {
        this(payload, scheme, chunkLen, redundancy, compressed, brotli, filename,
                ecLevel, scale, quietZone, fps, -1);
    }

    public VqrSender(byte[] payload, int scheme, int chunkLen, float redundancy,
                     boolean compressed, boolean brotli, String filename,
                     int ecLevel, int scale, int quietZone, int fps, int qrBackend) {
        org.vqrlib.VqrLib.nativeVersion(); // force native library load
        if (payload == null || payload.length == 0) throw new VqrException("payload is empty");
        this.handle = nativeNew(payload, scheme, chunkLen, redundancy, compressed,
                brotli, filename, ecLevel, scale, quietZone, fps, qrBackend);
        if (handle == 0) throw new VqrException("native sender creation failed");
    }

    /** Number of frames in one loop. */
    public int frameCount() { return nativeFrameCount(handle); }

    /** Length of the original payload in bytes. */
    public long payloadLen() { return nativePayloadLen(handle); }

    /** Length of the on-wire (chunked + FEC) payload in bytes. */
    public long wirePayloadLen() { return nativeWirePayloadLen(handle); }

    /** Duration of one full loop in seconds. */
    public float loopDurationSecs() { return nativeLoopDurationSecs(handle); }

    /** PNG rendering of frame {@code i}. */
    public byte[] renderPng(int i) {
        byte[] png = nativeRenderPng(handle, i);
        if (png == null) throw new VqrException("renderPng(" + i + ") returned null");
        return png;
    }

    /** RGBA rendering of frame {@code i}; dimensions come back in {@code dims} ({@code [w,h]}). */
    public byte[] renderRgba(int i, int[] dims) {
        byte[] rgba = nativeRenderRgba(handle, i, dims);
        if (rgba == null) throw new VqrException("renderRgba(" + i + ") returned null");
        return rgba;
    }

    /** Encodes the whole loop as an animated GIF. */
    public byte[] gifBytes() {
        byte[] gif = nativeGifBytes(handle);
        if (gif == null) throw new VqrException("gifBytes() returned null");
        return gif;
    }

    @Override
    public void close() {
        if (handle != 0) {
            nativeFree(handle);
            handle = 0;
        }
    }

    // --- natives -----------------------------------------------------------

    private native long   nativeNew(byte[] data, int scheme, int chunkLen, float redundancy,
                                    boolean compressed, boolean brotli, String filename,
                                    int ecLevel, int scale, int quietZone, int fps,
                                    int qrBackend);
    private native void   nativeFree(long h);
    private native int    nativeFrameCount(long h);
    private native long   nativePayloadLen(long h);
    private native long   nativeWirePayloadLen(long h);
    private native float  nativeLoopDurationSecs(long h);
    private native byte[] nativeRenderPng(long h, int index);
    private native byte[] nativeRenderRgba(long h, int index, int[] dims);
    private native byte[] nativeGifBytes(long h);
}
