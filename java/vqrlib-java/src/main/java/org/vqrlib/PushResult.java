package org.vqrlib;

/**
 * Outcome of a receiver push. Native codes: 0 = nothing usable in the frame,
 * 1 = accepted (transfer incomplete), 2 = transfer COMPLETE. -1 = error and
 * is translated to {@link VqrException} by {@link #fromCode}.
 */
public enum PushResult {
    SKIPPED(0), ACCEPTED(1), COMPLETE(2);

    private final int code;

    PushResult(int code) { this.code = code; }

    public int code() { return code; }

    /** Maps a native return code to a {@link PushResult}; throws on error codes. */
    public static PushResult fromCode(int code) {
        for (PushResult r : values()) if (r.code == code) return r;
        throw new VqrException("push failed with native error code " + code);
    }
}
