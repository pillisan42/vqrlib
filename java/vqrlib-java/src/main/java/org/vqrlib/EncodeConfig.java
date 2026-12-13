package org.vqrlib;

/**
 * Encoder configuration, builder style:
 * <pre>{@code
 * EncodeConfig cfg = new EncodeConfig()
 *         .chunkLen(80)
 *         .scheme(Scheme.COMPAT)
 *         .redundancy(1.0f);
 * }</pre>
 *
 * <p>Sentinel semantics (values the Rust side treats as "use library default"):
 * {@code chunkLen <= 0}, {@code redundancy < 0}, {@code ecLevel == null} (sent as -1),
 * {@code scale <= 0}, {@code quietZone < 0}, {@code fps <= 0}.
 * Only {@code compressed} has no default-fallback — it is always passed through.</p>
 */
public final class EncodeConfig {

    /** Sentinel: use library default. */
    public static final int UNSPECIFIED = -1;

    private int chunkLen = UNSPECIFIED;
    private Scheme scheme = Scheme.FAST;
    private float redundancy = UNSPECIFIED;   // -1f means "default"
    private boolean compressed = true;
    private boolean brotli = false;           // brotli envelope compression
    private String filename = null;           // suggested filename for the receiver
    private EcLevel ecLevel = null;           // null means "default"
    private int scale = UNSPECIFIED;
    private int quietZone = UNSPECIFIED;
    private int fps = UNSPECIFIED;
    private int qrBackend = UNSPECIFIED;      // -1 means "default" (robust)

    public EncodeConfig() {}

    public static EncodeConfig defaults() {
        return new EncodeConfig();
    }

    /** Go-compatible settings: COMPAT scheme with the given chunk length. */
    public static EncodeConfig goCompatible(int chunkLen) {
        return new EncodeConfig().scheme(Scheme.COMPAT).chunkLen(chunkLen);
    }

    /** Robust settings for noisy capture (camera/screen): high redundancy + EC level H. */
    public static EncodeConfig robust() {
        return new EncodeConfig()
                .redundancy(2.0f)
                .ecLevel(EcLevel.H);
    }

    public EncodeConfig chunkLen(int v) { this.chunkLen = v; return this; }
    public EncodeConfig scheme(Scheme v) { this.scheme = v == null ? Scheme.FAST : v; return this; }
    /** @param v fraction in [0, ~5); negative = library default */
    public EncodeConfig redundancy(float v) { this.redundancy = v; return this; }
    public EncodeConfig compressed(boolean v) { this.compressed = v; return this; }
    /** Brotli-compress the payload (receiver auto-detects; needs no matching setting). */
    public EncodeConfig brotli(boolean v) { this.brotli = v; return this; }
    /** Filename the receiver should propose when saving. {@code null} = none. */
    public EncodeConfig filename(String v) { this.filename = v; return this; }
    /** @param v null = library default */
    public EncodeConfig ecLevel(EcLevel v) { this.ecLevel = v; return this; }
    public EncodeConfig scale(int v) { this.scale = v; return this; }
    public EncodeConfig quietZone(int v) { this.quietZone = v; return this; }
    public EncodeConfig fps(int v) { this.fps = v; return this; }
    /** QR encoder backend: 0 = robust (qrcode crate, default), 1 = fast (fast_qr,
     *  ~12-16x faster matrix generation). Negative = library default. */
    public EncodeConfig qrBackend(int v) { this.qrBackend = v; return this; }

    public int chunkLen() { return chunkLen; }
    public Scheme scheme() { return scheme; }
    public float redundancy() { return redundancy; }
    public boolean compressed() { return compressed; }
    public boolean brotli() { return brotli; }
    public String filename() { return filename; }
    public EcLevel ecLevel() { return ecLevel; }
    public int scale() { return scale; }
    public int quietZone() { return quietZone; }
    public int fps() { return fps; }
    public int qrBackend() { return qrBackend; }

    @Override
    public String toString() {
        return "EncodeConfig{chunkLen=" + chunkLen + ", scheme=" + scheme
                + ", redundancy=" + redundancy + ", compressed=" + compressed
                + ", brotli=" + brotli + ", filename=" + filename
                + ", ecLevel=" + ecLevel + ", scale=" + scale
                + ", quietZone=" + quietZone + ", fps=" + fps
                + ", qrBackend=" + qrBackend + "}";
    }
}
