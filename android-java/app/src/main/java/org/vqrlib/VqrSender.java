package org.vqrlib;

/**
 * A prepared, loopable QR "video" of a payload. Owns a native handle — call
 * {@link #close()} (or use try-with-resources) when done. Not thread-safe.
 */
public final class VqrSender implements AutoCloseable {

    private long handle;

    /** Encodes with library defaults (FAST scheme). */
    public VqrSender(byte[] payload) {
        this(payload, EncodeConfig.defaults());
    }

    public VqrSender(byte[] payload, EncodeConfig cfg) {
        NativeLoader.load();
        if (payload == null || payload.length == 0) throw new VqrException("payload is empty");
        EncodeConfig c = cfg == null ? EncodeConfig.defaults() : cfg;
        this.handle = nativeNew(payload,
                c.scheme().code(),
                c.chunkLen(),
                c.redundancy(),
                c.compressed(),
                c.brotli(),
                c.filename(),
                c.ecLevel() == null ? -1 : c.ecLevel().code(),
                c.scale(),
                c.quietZone(),
                c.fps(),
                c.qrBackend());
        if (handle == 0) throw new VqrException("native sender creation failed");
    }

    /** Number of frames in one loop. */
    public int frameCount() { return check().nativeFrameCount(handle); }

    /** Length of the original payload in bytes. */
    public long payloadLen() { return nativePayloadLen(handle); }

    /** Length of the on-wire (chunked + FEC) payload in bytes. */
    public long wirePayloadLen() { return nativeWirePayloadLen(handle); }

    /** Duration of one full loop in seconds. */
    public float loopDurationSecs() { return nativeLoopDurationSecs(handle); }

    /** Raw on-wire frame (opaque chunk data) at {@code i}. */
    public byte[] wireFrame(int i) { check(); return requireNonNull(nativeWireFrame(handle, i), "wireFrame(" + i + ")"); }

    /** PNG rendering of frame {@code i} — pushable straight into a receiver. */
    public byte[] renderPng(int i) { check(); return requireNonNull(nativeRenderPng(handle, i), "renderPng(" + i + ")"); }

    /** RGBA rendering of frame {@code i}. */
    public RgbaImage renderRgba(int i) {
        int[] dims = new int[2];
        byte[] rgba = requireNonNull(nativeRenderRgba(handle, i, dims), "renderRgba(" + i + ")");
        return new RgbaImage(dims[0], dims[1], rgba);
    }

    /** Encodes the whole loop as an animated GIF. */
    public byte[] gifBytes() { return requireNonNull(nativeGifBytes(handle), "gifBytes()"); }

    @Override
    public void close() {
        if (handle != 0) {
            nativeFree(handle);
            handle = 0;
        }
    }

    private VqrSender check() {
        if (handle == 0) throw new VqrException("sender is closed");
        return this;
    }

    private static byte[] requireNonNull(byte[] v, String what) {
        if (v == null) throw new VqrException(what + " returned null (native error pending?)");
        return v;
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
    private native byte[] nativeWireFrame(long h, int index);
    private native byte[] nativeRenderPng(long h, int index);
    private native byte[] nativeRenderRgba(long h, int index, int[] dims);
    private native byte[] nativeGifBytes(long h);
}
