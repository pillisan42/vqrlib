package org.vqrlib;

/**
 * Reassembles a payload from QR frames. Owns a native handle — call
 * {@link #close()} (or use try-with-resources) when done. Not thread-safe.
 */
public final class VqrReceiver implements AutoCloseable {

    private long handle;

    /** FAST scheme receiver. */
    public VqrReceiver() { this(Scheme.FAST); }

    public VqrReceiver(Scheme scheme) {
        NativeLoader.load();
        this.handle = nativeNew((scheme == null ? Scheme.FAST : scheme).code());
        if (handle == 0) throw new VqrException("native receiver creation failed");
    }

    /** Feeds a raw on-wire frame. */
    public PushResult pushWire(byte[] frame) { return PushResult.fromCode(nativePushWire(handle, frame)); }

    /** Feeds a grayscale frame (one byte per pixel). */
    public PushResult pushGray(int w, int h, byte[] pixels) {
        return PushResult.fromCode(nativePushGray(handle, w, h, pixels));
    }

    /**
     * Feeds a grayscale frame, ingesting up to {@code maxCodes} QR codes found
     * in it (multi-channel reception: several codes side by side).
     */
    public PushResult pushGrayMulti(int w, int h, byte[] pixels, int maxCodes) {
        return PushResult.fromCode(nativePushGrayMulti(handle, w, h, pixels, maxCodes));
    }

    /** Feeds an RGBA frame. */
    public PushResult pushRgba(int w, int h, byte[] pixels) {
        return PushResult.fromCode(nativePushRgba(handle, w, h, pixels));
    }

    /** Feeds a PNG-encoded image (decoded internally). */
    public PushResult pushPng(byte[] png) { return PushResult.fromCode(nativePushPng(handle, png)); }

    /** True once the payload is fully reassembled. */
    public boolean isComplete() { return nativeIsComplete(handle); }

    /** Reassembly progress in [0, 1]. */
    public float progress() { return nativeProgress(handle); }

    public long totalChunks() { return nativeTotalChunks(handle); }

    public long receivedChunks() { return nativeReceivedChunks(handle); }

    /**
     * Frames offered that contained no QR code at all.
     *
     * <p>A useful liveness signal: {@code missedFrames} rising while
     * {@code receivedChunks} stays at zero means the capture source is running
     * but no QR code is in frame (too small, blurry, out of frame).
     */
    public long missedFrames() { return nativeMissedFrames(handle); }

    /**
     * QR codes found that were not vqrlib frames — a foreign code, or a frame
     * from the <em>other</em> scheme (which is contained as a skipped frame
     * rather than panicking).
     *
     * <p>Rising {@code foreignFrames} with zero progress almost always means the
     * sender and receiver disagree on {@link Scheme}.
     */
    public long foreignFrames() { return nativeForeignFrames(handle); }

    /**
     * Returns the reassembled payload if complete, else {@code null}.
     * The data is "taken" — subsequent calls may return null again until reset.
     */
    public byte[] takeData() { return nativeTakeData(handle); }

    /**
     * The filename the sender suggested, once complete — or {@code null} when
     * the transfer carried none. Use it to pre-fill save dialogs with the
     * original name. Valid until {@link #reset()} or the next completed transfer.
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
    private native int      nativePushWire(long h, byte[] frame);
    private native int      nativePushGray(long h, int w, int h2, byte[] pixels);
    private native int      nativePushGrayMulti(long h, int w, int h2, byte[] pixels, int maxCodes);
    private native int      nativePushRgba(long h, int w, int h2, byte[] pixels);
    private native int      nativePushPng(long h, byte[] png);
    private native boolean  nativeIsComplete(long h);
    private native float    nativeProgress(long h);
    private native long     nativeTotalChunks(long h);
    private native long     nativeReceivedChunks(long h);
    private native long     nativeMissedFrames(long h);
    private native long     nativeForeignFrames(long h);
    private native byte[]   nativeTakeData(long h);
    private native void     nativeReset(long h);
    private native String   nativeFilename(long h);
}
