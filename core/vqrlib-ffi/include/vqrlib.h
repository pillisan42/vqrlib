/*
 * vqrlib — device-to-device data transfer over animated QR codes.
 *
 * C ABI exported by libvqrlib_ffi (cdylib). This is the contract Dart/Flutter
 * binds against with `ffigen`.
 *
 * CONVENTIONS
 * ===========
 * 1. OPAQUE HANDLES.  VqrSender / VqrReceiver / VqrCapture are opaque pointers to
 *    Rust-owned state. Create with *_new / *_open, destroy with *_free / *_close.
 *    Never dereference them yourself, never free them with the host allocator.
 *
 * 2. RETURNED BUFFERS ARE malloc'd HERE.  Any `uint8_t*` returned by a vqr_* call
 *    MUST be released with vqr_free(). Passing it to Dart's own allocator, or to a
 *    different CRT, is undefined behaviour.
 *
 * 3. NOTHING PANICS ACROSS THE BOUNDARY.  Every entry point is panic-guarded. A
 *    panic surfaces as NULL / -1 plus a message from vqr_last_error().
 *
 * 4. HANDLES ARE SINGLE-THREADED.  A handle belongs to the thread that created it.
 *    In Dart, keep all use of a handle on the isolate that opened it.
 *
 * 5. ERRORS ARE THREAD-LOCAL.  Read vqr_last_error() immediately after the call
 *    that failed; the pointer stays valid until the next error on that thread.
 *
 * 6. OUT PARAMETERS.  out_len / out_w / out_h may be NULL if you do not need the
 *    value. On a NULL/failed return, out_len is set to 0.
 */

#ifndef VQRLIB_H
#define VQRLIB_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Opaque handles. */
typedef struct VqrSender   VqrSender;
typedef struct VqrReceiver VqrReceiver;
typedef struct VqrCapture  VqrCapture;

/* ------------------------------------------------------------------ enums */

/* Wire scheme. */
#define VQR_SCHEME_FAST   0  /* RaptorQ (RFC 6330) — any k frames reconstruct  */
#define VQR_SCHEME_COMPAT 1  /* byte-for-byte github.com/divan/txqr (Go)       */

/* QR error correction level. */
#define VQR_QRBACKEND_ROBUST 0  /* qrcode crate via txqr::qr (default)      */
#define VQR_QRBACKEND_FAST   1  /* fast_qr: ~12-16x faster matrix generation */

#define VQR_EC_L 0  /* ~7%  recovery */
#define VQR_EC_M 1  /* ~15% recovery (default) */
#define VQR_EC_Q 2  /* ~25% recovery */
#define VQR_EC_H 3  /* ~30% recovery */

/* Push outcome, returned by every vqr_receiver_push_*. */
#define VQR_PUSH_SKIPPED  0  /* nothing usable (no QR / foreign QR)  */
#define VQR_PUSH_ACCEPTED 1  /* frame ingested, transfer incomplete    */
#define VQR_PUSH_COMPLETE 2  /* transfer just completed                */
#define VQR_PUSH_ERROR   -1  /* see vqr_last_error()                   */

/* Capture source kinds, for vqr_capture_open. */
#define VQR_CAPTURE_WEBCAM    0
#define VQR_CAPTURE_SCREEN    1
#define VQR_CAPTURE_CLIPBOARD 2
#define VQR_CAPTURE_FILE      3

/* ------------------------------------------------------------------ memory */

/* Releases ANY buffer returned by a vqr_* function. Safe with NULL. */
void vqr_free(void *ptr);

/* ------------------------------------------------------------------- error */

/* Last error on this thread, UTF-8, or NULL if none. Do not free. */
const char *vqr_last_error(void);

/* Clears the thread-local error slot. */
void vqr_clear_error(void);

/* Library version, e.g. "0.1.0". Do not free. */
const char *vqr_version(void);

/* "fast" or "compat" for a scheme code. Do not free. */
const char *vqr_scheme_name(int32_t scheme);

/* ------------------------------------------------------------------ sender */

/*
 * Sender options. Zero the struct and override what you care about; the
 * sentinel values below pick the library default.
 */
typedef struct {
    int32_t scheme;       /* VQR_SCHEME_* (0 = fast)                    */
    int32_t chunk_len;    /* payload bytes/frame;   <= 0 -> 100         */
    float   redundancy;   /* repair frames/source, Fast only; <0 -> 0.5 */
    int32_t compressed;   /* -1 -> library default, 0 off, 1 on        */
    int32_t brotli;       /* -1 -> default (off), 0 off, 1 on (envelope) */
    /* Suggested filename (UTF-8) the receiver should propose when saving.
     * NULL / filename_len == 0 -> none. Must stay alive until the call
     * returns; the bytes are copied into the transfer. */
    const uint8_t *filename;
    size_t         filename_len;
    int32_t ec_level;     /* VQR_EC_*; < 0 -> M                         */
    int32_t scale;        /* pixels per QR module; <= 0 -> 6            */
    int32_t quiet_zone;   /* white border in modules; < 0 -> 4          */
    int32_t fps;          /* animation fps; <= 0 -> 12                  */
    int32_t qr_backend;   /* VQR_QRBACKEND_*; < 0 -> robust (default)   */
} VqrEncodeConfig;

/* Fills `cfg` with the library defaults. */
void vqr_encode_config_default(VqrEncodeConfig *cfg);

/* Payload -> prepared transfer. NULL on error. */
VqrSender *vqr_sender_new(const uint8_t *data, size_t len,
                          const VqrEncodeConfig *config);

/* Frees a sender. Safe with NULL. */
void vqr_sender_free(VqrSender *sender);

/* Number of QR frames in the animation, or -1. */
int32_t vqr_sender_frame_count(const VqrSender *sender);

/* Original payload size in bytes, or -1. */
int64_t vqr_sender_payload_len(const VqrSender *sender);

/* Bytes the frames carry after compression, or -1. */
int64_t vqr_sender_wire_payload_len(const VqrSender *sender);

/* Seconds for one full loop of the animation, or -1. */
float vqr_sender_loop_duration_secs(const VqrSender *sender);

/* Protocol bytes "blockCode/chunkLen/total|payload". vqr_free() the result. */
uint8_t *vqr_sender_wire_frame(const VqrSender *sender, int32_t index,
                              size_t *out_len);

/* RGBA8888 render. vqr_free() the result. */
uint8_t *vqr_sender_render_rgba(const VqrSender *sender, int32_t index,
                               int32_t *out_w, int32_t *out_h, size_t *out_len);

/* Grayscale render. vqr_free() the result. */
uint8_t *vqr_sender_render_gray(const VqrSender *sender, int32_t index,
                               int32_t *out_w, int32_t *out_h, size_t *out_len);

/* PNG bytes for one frame. vqr_free() the result. */
uint8_t *vqr_sender_render_png(const VqrSender *sender, int32_t index,
                              size_t *out_len);

/* Whole transfer as a looping animated GIF. vqr_free() the result. */
uint8_t *vqr_sender_gif(const VqrSender *sender, size_t *out_len);

/* ---------------------------------------------------------------- receiver */

/* Creates a receiver for `scheme` (VQR_SCHEME_*). */
VqrReceiver *vqr_receiver_new(int32_t scheme);

/* Frees a receiver. Safe with NULL. */
void vqr_receiver_free(VqrReceiver *receiver);

/* Payload bytes per wire frame, learned from the first ingested frame's
 * header; 0 until then. Use to turn frame rates into byte rates. */
int32_t vqr_receiver_chunk_len(VqrReceiver *receiver);

/* Feed already-extracted protocol bytes. -> VQR_PUSH_* */
int32_t vqr_receiver_push_wire(VqrReceiver *receiver,
                               const uint8_t *frame, size_t len);

/* Scan 8-bit grayscale. -> VQR_PUSH_* */
int32_t vqr_receiver_push_gray(VqrReceiver *receiver,
                               int32_t width, int32_t height,
                               const uint8_t *pixels, size_t len);

/* Scan 8-bit grayscale and ingest up to max_codes QR codes in one image
 * (multi-channel senders flash the same animation on several codes).
 * -> VQR_PUSH_*; returns 2 (complete) as soon as any code completes. */
int32_t vqr_receiver_push_gray_multi(VqrReceiver *receiver,
                                     int32_t width, int32_t height,
                                     const uint8_t *pixels, size_t len,
                                     int32_t max_codes);

/* Detection-only scan: returns the wire frames of every QR code detected
 * and decoded in an 8-bit grayscale image (up to max_codes), WITHOUT
 * touching any receiver state. Lets the expensive scan run in parallel
 * across frames while ingestion stays sequential on one receiver.
 * The frames are packed as [u32 len][frame bytes]... into a fresh block;
 * *out_len receives the total size; free the block with vqr_free.
 * -> number of codes found (0 = none), or NULL on error (vqr_last_error). */
uint8_t *vqr_scan_gray_multi(int32_t width, int32_t height,
                             const uint8_t *pixels, size_t len,
                             int32_t max_codes, size_t *out_len);

/* Layout-aware scan: splits the image into a cols x rows grid at the
 * midlines, scans every cell as a single-code image, returns the union of
 * wire frames (same [u32 len][frame]... packing as vqr_scan_gray_multi;
 * free with vqr_free). Recovers grid-laid multi-channel codes that defeat
 * the whole-image multi-code detector. -> packed buffer (NULL = empty);
 * NULL with vqr_last_error set on invalid arguments. */
uint8_t *vqr_scan_gray_grid(int32_t width, int32_t height,
                            const uint8_t *pixels, size_t len,
                            int32_t cols, int32_t rows,
                            int32_t max_per_cell, size_t *out_len);

/* Scan RGBA8888. -> VQR_PUSH_* */
int32_t vqr_receiver_push_rgba(VqrReceiver *receiver,
                               int32_t width, int32_t height,
                               const uint8_t *pixels, size_t len);

/* Scan an in-memory PNG/JPEG. -> VQR_PUSH_* */
int32_t vqr_receiver_push_png(VqrReceiver *receiver,
                              const uint8_t *bytes, size_t len);

/* 1 when complete. */
int32_t vqr_receiver_is_complete(const VqrReceiver *receiver);

/* 0.0 ..= 1.0, or -1. */
float vqr_receiver_progress(const VqrReceiver *receiver);

/* Total source blocks once known, or -1. */
int64_t vqr_receiver_total_chunks(const VqrReceiver *receiver);

/* Source blocks recovered so far, or -1. */
int64_t vqr_receiver_received_chunks(const VqrReceiver *receiver);

/* Frames offered with no readable QR code, or -1. */
int64_t vqr_receiver_missed_frames(const VqrReceiver *receiver);

/* QR frames belonging to something other than a vqrlib transfer, or -1. */
int64_t vqr_receiver_foreign_frames(const VqrReceiver *receiver);

/* Takes the completed payload out. NULL + *out_len==0 if not complete. */
uint8_t *vqr_receiver_take_data(VqrReceiver *receiver, size_t *out_len);

/* Clears all state for a brand-new transfer. */
void vqr_receiver_reset(VqrReceiver *receiver);

/* Sender-suggested filename (UTF-8, not NUL-terminated). len() returns 0 when
 * the transfer carried none, -1 on error. bytes() returns NULL when there is
 * none. Valid until the receiver is reset / completes another transfer. */
int64_t    vqr_receiver_filename_len(const VqrReceiver *receiver);
const uint8_t *vqr_receiver_filename_bytes(const VqrReceiver *receiver);

/* --------------------------------------------------------------- one-shot */

/* Data -> animated GIF in one call. vqr_free() the result. */
uint8_t *vqr_encode_gif(const uint8_t *data, size_t len,
                        const VqrEncodeConfig *config, size_t *out_len);

/* Decodes every frame of a GIF/still file. vqr_free() the result. */
uint8_t *vqr_decode_gif_file(const char *path, int32_t scheme, size_t *out_len);

/* --------------------------------------------------------------- capture */
/* Only available when the library was built with the `capture` feature.
 * On Android the camera lives in Kotlin/Dart: push frames with
 * vqr_receiver_push_gray instead.                                              */

/*
 * Opens a frame source.
 *   kind — VQR_CAPTURE_*
 *   arg  — webcam: device index as decimal string, or NULL for default
 *          screen: monitor index, or NULL for primary
 *          file:  path to a GIF / image / directory of images
 *          clipboard: ignored
 *   width/height — requested size; 0 means "source default"
 */
VqrCapture *vqr_capture_open(int32_t kind, const char *arg,
                             int32_t width, int32_t height);

/*
 * Pulls the next grayscale frame.
 * NULL means "nothing new right now" (NOT an error — poll again) or a failure;
 * distinguish them with vqr_last_error(). vqr_free() a non-NULL result.
 */
uint8_t *vqr_capture_next_gray(VqrCapture *capture,
                              int32_t *out_w, int32_t *out_h, size_t *out_len);

/* Human-readable source description. vqr_free() the result. */
uint8_t *vqr_capture_description(const VqrCapture *capture, size_t *out_len);

/* Closes the source and releases the device. Safe with NULL. */
void vqr_capture_close(VqrCapture *capture);

/* Available webcams, one per '\n'-separated line. vqr_free() the result. */
uint8_t *vqr_capture_list_cameras(size_t *out_len);

#ifdef __cplusplus
}
#endif

#endif /* VQRLIB_H */
