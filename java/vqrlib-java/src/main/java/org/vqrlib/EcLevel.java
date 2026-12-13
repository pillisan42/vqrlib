package org.vqrlib;

/** QR error-correction level. */
public enum EcLevel {
    L(0), M(1), Q(2), H(3);

    private final int code;

    EcLevel(int code) { this.code = code; }

    public int code() { return code; }

    /** @param code 0..3; anything else falls back to {@link #M}. */
    public static EcLevel fromCode(int code) {
        for (EcLevel e : values()) if (e.code == code) return e;
        return M;
    }
}
