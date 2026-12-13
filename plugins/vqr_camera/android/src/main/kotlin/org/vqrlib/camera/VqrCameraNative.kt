package org.vqrlib.camera

/**
 * JNI bindings for `libvqrlib_camera.so` (crate `core/vqrlib-camera`).
 *
 * All methods are static; scan calls are stateless and thread-safe, session
 * calls operate on handles returned by [nativeSessionNew] and must be freed
 * with [nativeSessionFree].
 */
object VqrCameraNative {
    init {
        System.loadLibrary("vqrlib_camera")
    }

    /**
     * Scans one packed (or strided) grayscale frame.
     *
     * Returns the packed scan result:
     * `[i32 wireCount][i32 gridCodes][i32 unionCodes][i32 scanMs]` followed by
     * `wireCount x ([i32 len][len bytes])`, or null on failure (exception).
     */
    external fun nativeScanFrame(
        pixels: ByteArray,
        width: Int,
        height: Int,
        rowStride: Int,
        cols: Int,
        rows: Int,
        maxCodes: Int,
        expected: Int,
    ): ByteArray?

    /** Creates a receive session (1 = compat, 2 = fast). Returns a handle. */
    external fun nativeSessionNew(scheme: Int): Long

    /** Frees a session handle. No-op on 0. */
    external fun nativeSessionFree(handle: Long)

    /** Ingests one packed scan result. Returns 0 = skipped, 1 = accepted, 2 = complete. */
    external fun nativeSessionIngest(handle: Long, packed: ByteArray): Int

    /** Session diagnostics (44 bytes): received, total, progress(f32), missed, foreign, chunkLen. */
    external fun nativeSessionStats(handle: Long): ByteArray?

    /** Completed payload, or null when the transfer is not complete. */
    external fun nativeSessionTakeData(handle: Long): ByteArray?

    /** Transfer filename, or null when unknown. */
    external fun nativeSessionFilename(handle: Long): String?
}