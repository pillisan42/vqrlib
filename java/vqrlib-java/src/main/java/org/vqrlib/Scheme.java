package org.vqrlib;

/** Encoding scheme: {@link #FAST} uses RaptorQ, {@link #COMPAT} is Go-compatible. */
public enum Scheme {
    FAST(0), COMPAT(1);

    private final int code;

    Scheme(int code) { this.code = code; }

    public int code() { return code; }

    /** @param code 0 or 1; anything else falls back to {@link #FAST}. */
    public static Scheme fromCode(int code) {
        for (Scheme s : values()) if (s.code == code) return s;
        return FAST;
    }
}
