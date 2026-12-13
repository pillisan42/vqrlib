package org.vqrlib;

/**
 * Static one-shot utilities: version info, whole-payload GIF encode, and
 * GIF/still-image file decode.
 */
public final class VqrLib {

    static { NativeLoader.load(); }

    private VqrLib() {}

    /** Library version string, e.g. {@code vqrlib-jni 0.1.0}. */
    public static String version() {
        return nativeVersion();
    }

    /** Encodes the whole payload into an animated GIF (one shot). */
    public static byte[] encodeGif(byte[] data, EncodeConfig cfg) {
        if (data == null) throw new VqrException("data is null");
        EncodeConfig c = cfg == null ? EncodeConfig.defaults() : cfg;
        return nativeEncodeGif(data,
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
    }

    /**
     * Decodes every frame of a GIF (or still image) file and returns the
     * first complete payload found, or {@code null} if none.
     */
    public static byte[] decodeGifFile(String path, Scheme scheme) {
        return nativeDecodeGifFile(path, (scheme == null ? Scheme.FAST : scheme).code());
    }

    // --- natives -----------------------------------------------------------

    private static native String nativeVersion();

    private static native byte[] nativeEncodeGif(byte[] data, int scheme, int chunkLen, float redundancy,
                                                 boolean compressed, boolean brotli, String filename,
                                                 int ecLevel, int scale, int quietZone, int fps,
                                                 int qrBackend);

    private static native byte[] nativeDecodeGifFile(String path, int scheme);

    /** Newline-separated webcam identifiers; empty when capture is not compiled in. */
    public static String listCamerasRaw() {
        return nativeListCameras();
    }

    private static native String nativeListCameras();
}
