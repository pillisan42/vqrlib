package org.vqrlib;

/** Capture source kinds. */
public enum CaptureKind {
    WEBCAM(0), SCREEN(1), CLIPBOARD(2), FILE(3);

    private final int code;

    CaptureKind(int code) { this.code = code; }

    public int code() { return code; }

    /** @param code 0..3; anything else falls back to {@link #WEBCAM}. */
    public static CaptureKind fromCode(int code) {
        for (CaptureKind k : values()) if (k.code == code) return k;
        return WEBCAM;
    }
}
