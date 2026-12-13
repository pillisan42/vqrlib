//! C ABI for `vqrlib`, consumed by Dart/Flutter through `dart:ffi`.
//!
//! Rules of the boundary:
//!
//! * **Handles.** Opaque `VqrSender` / `VqrReceiver` / `VqrCapture` pointers.
//!   They are `Box`ed Rust values; free them with the matching `*_free`/`*_close`.
//! * **Returned buffers are `malloc`'d here and freed with [`vqr_free`].** Never
//!   hand a `vqr_*` buffer to the host language's own allocator.
//! * **Nothing panics across the boundary.** Every entry point is `catch_unwind`ed;
//!   a panic becomes a `NULL`/`-1` plus a message from [`vqr_last_error`].
//! * **Not thread-safe.** A handle belongs to one thread at a time. In Dart, keep
//!   all handle use on the isolate that created it.
//! * **Errors are thread-local.** Read them immediately after a failed call.

use std::ffi::{c_char, c_int, c_void, CString};
use std::panic::AssertUnwindSafe;

use vqrlib_core::{
    scan_gray_grid, scan_gray_multi, DecodeConfig, EncodeConfig, ErrorCorrectionLevel, QrBackend,
    Receiver, Scheme, Sender,
};

thread_local! {
    static LAST_ERROR: std::cell::RefCell<Option<CString>> = const { std::cell::RefCell::new(None) };
}

fn set_error(msg: impl std::fmt::Display) {
    let c = CString::new(msg.to_string().replace('\0', " "))
        .unwrap_or_else(|_| CString::new("vqrlib error").unwrap());
    LAST_ERROR.with(|e| *e.borrow_mut() = Some(c));
}

fn clear_error() {
    LAST_ERROR.with(|e| *e.borrow_mut() = None);
}

/// Panic log file: `$VQR_PANIC_LOG` when set, else `<temp>/vqrlib-panic.log`.
fn panic_log_path() -> std::path::PathBuf {
    std::env::var_os("VQR_PANIC_LOG")
        .map(std::path::PathBuf::from)
        .unwrap_or_else(|| std::env::temp_dir().join("vqrlib-panic.log"))
}

/// Installs a process-wide panic hook that APPENDS every panic (message +
/// location + epoch seconds) to a log file, in addition to the usual stderr
/// output.
///
/// Why: a Flutter GUI app has no console, so the default hook's stderr output
/// is invisible — contained panics the app recovers from leave no trace, and
/// hard crashes (double panic, abort) leave no evidence. With this hook, every
/// Rust panic leaves persistent evidence in `panic_log_path()`.
///
/// Called (cheaply, via `Once`) from every guarded FFI entry point, so it is
/// in place before any vqrlib code can run.
fn ensure_panic_hook() {
    static ONCE: std::sync::Once = std::sync::Once::new();
    ONCE.call_once(|| {
        std::panic::set_hook(Box::new(|info| {
            let location = info
                .location()
                .map(|l| format!("{}:{}", l.file(), l.line()))
                .unwrap_or_else(|| "<unknown location>".to_string());
            let payload = info.payload();
            let msg = payload
                .downcast_ref::<&str>()
                .map(|s| (*s).to_string())
                .or_else(|| payload.downcast_ref::<String>().cloned())
                .unwrap_or_else(|| "<non-string panic payload>".to_string());
            let secs = std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_secs())
                .unwrap_or(0);
            let line = format!("[{secs}] PANIC at {location}: {msg}\n");
            // Keep the standard stderr behavior for console hosts.
            eprint!("{line}");
            // Persistent evidence for GUI hosts (no console).
            if let Ok(mut f) = std::fs::OpenOptions::new()
                .create(true)
                .append(true)
                .open(panic_log_path())
            {
                use std::io::Write;
                let _ = f.write_all(line.as_bytes());
            }
        }));
    });
}

/// Runs `body`, converting a panic into `$err` and an `Err` into `-1`/`NULL`.
macro_rules! guard {
    ($err:expr, $body:expr) => {
        // Block form: the macro expands to an expression, and the hook call
        // is a statement.
        {
            ensure_panic_hook();
            match std::panic::catch_unwind(AssertUnwindSafe(|| $body)) {
                Ok(v) => v,
                Err(_) => {
                    set_error(
                        "panic inside vqrlib (details in vqrlib-panic.log, temp dir)",
                    );
                    return $err;
                }
            }
        }
    };
}

/// Result-returning guard: maps `Err(e)` to the error string and returns `$err`.
macro_rules! guard_res {
    ($err:expr, $body:expr) => {
        // Block form: the macro expands to an expression, and the hook call
        // is a statement.
        {
            ensure_panic_hook();
            match std::panic::catch_unwind(AssertUnwindSafe($body)) {
                Ok(Ok(v)) => v,
                Ok(Err(e)) => {
                    set_error(e);
                    return $err;
                }
                Err(_) => {
                    set_error(
                        "panic inside vqrlib (details in vqrlib-panic.log, temp dir)",
                    );
                    return $err;
                }
            }
        }
    };
}

/// Copies `data` into a fresh `malloc`'d block, writes its length to `*out_len`,
/// and returns the pointer.
///
/// An **empty** `data` still yields a valid non-null pointer with `*out_len == 0`.
/// `NULL` is reserved for allocation failure, so a caller can tell "the result is
/// empty" apart from "the call broke" without inspecting the thread-local error.
///
/// The caller must release the result with [`vqr_free`].
unsafe fn dup_out(data: &[u8], out_len: *mut usize) -> *mut u8 {
    // Over-allocate by one so an empty payload is still a real, freeable pointer.
    let p = unsafe { libc::malloc(data.len() + 1) } as *mut u8;
    if p.is_null() {
        set_error("out of memory allocating result buffer");
        return std::ptr::null_mut();
    }
    unsafe {
        std::ptr::copy_nonoverlapping(data.as_ptr(), p, data.len());
        if !out_len.is_null() {
            *out_len = data.len();
        }
    }
    p
}

// ===========================================================================
// Meta / error
// ===========================================================================

/// Releases a buffer returned by any `vqr_*` function. Safe to call with `NULL`.
#[no_mangle]
pub unsafe extern "C" fn vqr_free(ptr: *mut c_void) {
    guard!((), {
        if !ptr.is_null() {
            unsafe { libc::free(ptr) };
        }
    });
}

/// Last error message for this thread, UTF-8, or `NULL` if none has been set.
/// The pointer stays valid until the next error is set on this thread.
#[no_mangle]
pub extern "C" fn vqr_last_error() -> *const c_char {
    guard!(std::ptr::null(), {
        LAST_ERROR.with(|e| match &*e.borrow() {
            Some(c) => c.as_ptr(),
            None => std::ptr::null(),
        })
    })
}

/// Clears the thread-local error slot.
#[no_mangle]
pub extern "C" fn vqr_clear_error() {
    guard!((), clear_error());
}

/// Library version, e.g. `"0.1.0"`.
#[no_mangle]
pub extern "C" fn vqr_version() -> *const c_char {
    static V: &str = vqrlib_core::VERSION;
    // Leaked on purpose: it must outlive every caller.
    guard!(
        std::ptr::null(),
        CString::new(V)
            .unwrap_or_else(|_| CString::new("0.0.0").unwrap())
            .into_raw()
    )
}

/// `"fast"` or `"compat"` — the two wire schemes.
#[no_mangle]
pub extern "C" fn vqr_scheme_name(scheme: c_int) -> *const c_char {
    static FAST: &str = "fast\0";
    static COMPAT: &str = "compat\0";
    guard!(
        std::ptr::null(),
        match Scheme::from_code(scheme) {
            Scheme::Fast => FAST.as_ptr() as *const c_char,
            Scheme::Compat => COMPAT.as_ptr() as *const c_char,
        }
    )
}

// ===========================================================================
// Sender
// ===========================================================================

/// Sender options. Zero-initialise and override; `*_DEFAULT` sentinels pick the
/// library default where one exists.
#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct VqrEncodeConfig {
    /// 0 = [`Scheme::Fast`], 1 = [`Scheme::Compat`].
    pub scheme: c_int,
    /// Payload bytes per QR frame. `<= 0` selects the default (100).
    pub chunk_len: c_int,
    /// Extra repair frames per source frame (Fast only). Negative selects the default (0.5).
    pub redundancy: f32,
    /// `-1` = library default, `0` = off, `1` = deflate-compress the payload.
    pub compressed: c_int,
    /// `-1` = library default (off), `0` = off, `1` = brotli-compress the payload
    /// (vqrlib envelope; the receiver auto-detects and decompresses).
    pub brotli: c_int,
    /// Suggested filename (UTF-8 bytes, no NUL required) the receiver should
    /// propose when saving. `NULL` / `filename_len == 0` = none. Travels in the
    /// vqrlib envelope.
    pub filename: *const u8,
    /// Length of `filename` in bytes.
    pub filename_len: usize,
    /// QR error correction: 0=L, 1=M, 2=Q, 3=H. Negative selects M.
    pub ec_level: c_int,
    /// Pixels per QR module. `<= 0` selects the default (6).
    pub scale: c_int,
    /// Quiet zone in modules. Negative selects the default (4).
    pub quiet_zone: c_int,
    /// Animation fps. `<= 0` selects the default (12).
    pub fps: c_int,
    /// QR encoder backend: 0 = robust (`qrcode` crate, default), 1 = fast
    /// (`fast_qr`, ~12-16x faster matrix generation). Negative selects robust.
    /// Only affects `Sender::new`; the wire format is backend-independent.
    pub qr_backend: c_int,
}

impl Default for VqrEncodeConfig {
    fn default() -> Self {
        let d = EncodeConfig::default();
        Self {
            scheme: d.scheme.to_code(),
            chunk_len: d.chunk_len as c_int,
            redundancy: d.redundancy,
            compressed: if d.compressed { 1 } else { 0 },
            brotli: 0,
            filename: std::ptr::null(),
            filename_len: 0,
            ec_level: d.error_correction.to_code(),
            scale: d.scale as c_int,
            quiet_zone: d.quiet_zone as c_int,
            fps: d.fps as c_int,
            qr_backend: d.qr_backend.to_code(),
        }
    }
}

impl VqrEncodeConfig {
    fn to_core(self) -> EncodeConfig {
        let d = EncodeConfig::default();
        let filename = if self.filename.is_null() || self.filename_len == 0 {
            None
        } else {
            let bytes = unsafe { std::slice::from_raw_parts(self.filename, self.filename_len) };
            std::str::from_utf8(bytes).ok().map(|s| s.to_string())
        };
        EncodeConfig {
            chunk_len: if self.chunk_len > 0 { self.chunk_len as usize } else { d.chunk_len },
            scheme: Scheme::from_code(self.scheme),
            redundancy: if self.redundancy >= 0.0 { self.redundancy } else { d.redundancy },
            compressed: if self.compressed < 0 {
                d.compressed
            } else {
                self.compressed != 0
            },
            brotli: self.brotli != 0,
            filename,
            error_correction: if self.ec_level < 0 {
                d.error_correction
            } else {
                ErrorCorrectionLevel::from_code(self.ec_level)
            },
            scale: if self.scale > 0 { self.scale as u32 } else { d.scale },
            quiet_zone: if self.quiet_zone >= 0 { self.quiet_zone as u32 } else { d.quiet_zone },
            fps: if self.fps > 0 { self.fps as u32 } else { d.fps },
            qr_backend: QrBackend::from_code(self.qr_backend),
        }
    }
}

/// Fills `cfg` with the library defaults. Safe to call with NULL.
#[no_mangle]
pub unsafe extern "C" fn vqr_encode_config_default(cfg: *mut VqrEncodeConfig) {
    guard!((), {
        if !cfg.is_null() {
            unsafe { *cfg = VqrEncodeConfig::default() };
        }
    });
}

/// Builds a transfer: chunks `data`, fountain-encodes it, and QR-encodes every frame.
///
/// Returns `NULL` on bad config or an empty payload; read [`vqr_last_error`].
#[no_mangle]
pub unsafe extern "C" fn vqr_sender_new(
    data: *const u8,
    len: usize,
    config: *const VqrEncodeConfig,
) -> *mut c_void {
    guard_res!(std::ptr::null_mut(), || -> Result<_, String> {
        if data.is_null() || len == 0 {
            return Err(String::from("vqr_sender_new: data pointer is null or length is zero"));
        }
        let payload = unsafe { std::slice::from_raw_parts(data, len) }.to_vec();
        let cfg = if config.is_null() {
            VqrEncodeConfig::default()
        } else {
            unsafe { *config }
        };
        let sender = Sender::new(payload, cfg.to_core()).map_err(|e| e.to_string())?;
        Ok(Box::into_raw(Box::new(sender)) as *mut c_void)
    })
}

/// Frees a sender. Safe with `NULL`.
#[no_mangle]
pub unsafe extern "C" fn vqr_sender_free(s: *mut c_void) {
    guard!((), {
        if !s.is_null() {
            drop(unsafe { Box::from_raw(s as *mut Sender) });
        }
    });
}

/// Number of QR frames in the animation, or `-1`.
#[no_mangle]
pub unsafe extern "C" fn vqr_sender_frame_count(s: *const c_void) -> c_int {
    guard!(-1, {
        let s = unsafe { &*(s as *const Sender) };
        s.frame_count() as c_int
    })
}

/// Original payload size in bytes, or `-1`.
#[no_mangle]
pub unsafe extern "C" fn vqr_sender_payload_len(s: *const c_void) -> i64 {
    guard!(-1, {
        let s = unsafe { &*(s as *const Sender) };
        s.payload_len() as i64
    })
}

/// Bytes the frames actually carry after compression, or `-1`.
#[no_mangle]
pub unsafe extern "C" fn vqr_sender_wire_payload_len(s: *const c_void) -> i64 {
    guard!(-1, {
        let s = unsafe { &*(s as *const Sender) };
        s.wire_payload_len() as i64
    })
}

/// Seconds for one full loop of the animation, or `-1`.
#[no_mangle]
pub unsafe extern "C" fn vqr_sender_loop_duration_secs(s: *const c_void) -> f32 {
    guard!(-1.0, {
        let s = unsafe { &*(s as *const Sender) };
        s.loop_duration_secs()
    })
}

/// Protocol bytes for frame `index` (`"blockCode/chunkLen/total|payload"`).
/// Free the result with [`vqr_free`].
#[no_mangle]
pub unsafe extern "C" fn vqr_sender_wire_frame(
    s: *const c_void,
    index: c_int,
    out_len: *mut usize,
) -> *mut u8 {
    if !out_len.is_null() {
        unsafe { *out_len = 0 };
    }
    let frame: Vec<u8> = guard_res!(std::ptr::null_mut(), || -> Result<_, String> {
        let s = unsafe { &*(s as *const Sender) };
        Ok(s.wire_frame(index as usize).map_err(|e| e.to_string())?.to_vec())
    });
    unsafe { dup_out(&frame, out_len) }
}

/// RGBA8888 render of frame `index`. Free with [`vqr_free`].
#[no_mangle]
pub unsafe extern "C" fn vqr_sender_render_rgba(
    s: *const c_void,
    index: c_int,
    out_w: *mut c_int,
    out_h: *mut c_int,
    out_len: *mut usize,
) -> *mut u8 {
    let img = guard_res!(std::ptr::null_mut(), || -> Result<_, String> {
        let s = unsafe { &*(s as *const Sender) };
        Ok(s.render_rgba(index as usize).map_err(|e| e.to_string())?)
    });
    if !out_w.is_null() {
        unsafe { *out_w = img.width as c_int };
    }
    if !out_h.is_null() {
        unsafe { *out_h = img.height as c_int };
    }
    unsafe { dup_out(&img.bytes, out_len) }
}

/// Grayscale render of frame `index`. Free with [`vqr_free`].
#[no_mangle]
pub unsafe extern "C" fn vqr_sender_render_gray(
    s: *const c_void,
    index: c_int,
    out_w: *mut c_int,
    out_h: *mut c_int,
    out_len: *mut usize,
) -> *mut u8 {
    let img = guard_res!(std::ptr::null_mut(), || -> Result<_, String> {
        let s = unsafe { &*(s as *const Sender) };
        Ok(s.render_gray(index as usize).map_err(|e| e.to_string())?)
    });
    if !out_w.is_null() {
        unsafe { *out_w = img.width as c_int };
    }
    if !out_h.is_null() {
        unsafe { *out_h = img.height as c_int };
    }
    unsafe { dup_out(&img.bytes, out_len) }
}

/// PNG bytes for frame `index`. Free with [`vqr_free`].
#[no_mangle]
pub unsafe extern "C" fn vqr_sender_render_png(
    s: *const c_void,
    index: c_int,
    out_len: *mut usize,
) -> *mut u8 {
    let png: Vec<u8> = guard_res!(std::ptr::null_mut(), || -> Result<_, String> {
        let s = unsafe { &*(s as *const Sender) };
        Ok(s.render_png(index as usize).map_err(|e| e.to_string())?)
    });
    unsafe { dup_out(&png, out_len) }
}

/// The whole transfer as one looping animated GIF. Free with [`vqr_free`].
#[no_mangle]
pub unsafe extern "C" fn vqr_sender_gif(s: *const c_void, out_len: *mut usize) -> *mut u8 {
    let gif: Vec<u8> = guard_res!(std::ptr::null_mut(), || -> Result<_, String> {
        let s = unsafe { &*(s as *const Sender) };
        Ok(s.gif_bytes().map_err(|e| e.to_string())?)
    });
    unsafe { dup_out(&gif, out_len) }
}

// ===========================================================================
// Receiver
// ===========================================================================

/// Creates a receiver. `scheme`: 0 = fast, 1 = compat.
#[no_mangle]
pub extern "C" fn vqr_receiver_new(scheme: c_int) -> *mut c_void {
    guard!(std::ptr::null_mut(), {
        let r = Receiver::new(DecodeConfig::new(Scheme::from_code(scheme)));
        Box::into_raw(Box::new(r)) as *mut c_void
    })
}

/// Frees a receiver. Safe with `NULL`.
#[no_mangle]
pub unsafe extern "C" fn vqr_receiver_free(r: *mut c_void) {
    guard!((), {
        if !r.is_null() {
            drop(unsafe { Box::from_raw(r as *mut Receiver) });
        }
    });
}

/// Feeds already-extracted protocol bytes.
/// Returns `0` skipped, `1` accepted, `2` complete, `-1` error.
#[no_mangle]
pub unsafe extern "C" fn vqr_receiver_push_wire(
    r: *mut c_void,
    frame: *const u8,
    len: usize,
) -> c_int {
    guard!(-1, {
        if frame.is_null() {
            set_error("vqr_receiver_push_wire: null frame");
            return -1;
        }
        let bytes = unsafe { std::slice::from_raw_parts(frame, len) };
        let rx = unsafe { &mut *(r as *mut Receiver) };
        match rx.push_wire_frame(bytes) {
            Ok(o) => o.to_code(),
            Err(e) => {
                set_error(e);
                -1
            }
        }
    })
}

/// Scans an 8-bit grayscale image for a QR code and feeds it.
/// Returns `0` nothing usable, `1` accepted, `2` complete, `-1` error.
#[no_mangle]
pub unsafe extern "C" fn vqr_receiver_push_gray(
    r: *mut c_void,
    width: c_int,
    height: c_int,
    pixels: *const u8,
    len: usize,
) -> c_int {
    guard!(-1, {
        if pixels.is_null() || width <= 0 || height <= 0 {
            set_error("vqr_receiver_push_gray: null pixels or non-positive dimensions");
            return -1;
        }
        let buf = unsafe { std::slice::from_raw_parts(pixels, len) };
        let rx = unsafe { &mut *(r as *mut Receiver) };
        match rx.push_gray(width as u32, height as u32, buf) {
            Ok(o) => o.to_code(),
            Err(e) => {
                set_error(e);
                -1
            }
        }
    })
}

/// Scans an 8-bit grayscale image for up to `max_codes` QR codes and feeds
/// every readable one (multi-channel senders). Same return codes as
/// [`vqr_receiver_push_gray`]: `2` (complete) is returned as soon as any
/// code completes the transfer.
#[no_mangle]
pub unsafe extern "C" fn vqr_receiver_push_gray_multi(
    r: *mut c_void,
    width: c_int,
    height: c_int,
    pixels: *const u8,
    len: usize,
    max_codes: c_int,
) -> c_int {
    guard!(-1, {
        if pixels.is_null() || width <= 0 || height <= 0 {
            set_error(
                "vqr_receiver_push_gray_multi: null pixels or non-positive dimensions",
            );
            return -1;
        }
        let buf = unsafe { std::slice::from_raw_parts(pixels, len) };
        let rx = unsafe { &mut *(r as *mut Receiver) };
        match rx.push_gray_multi(
            width as u32,
            height as u32,
            buf,
            max_codes.max(1) as usize,
        ) {
            Ok(o) => o.to_code(),
            Err(e) => {
                set_error(e);
                -1
            }
        }
    })
}

/// Scans an 8-bit grayscale image and returns the wire frames of every QR
/// code detected AND decoded in it (up to `max_codes`) — detection only, no
/// receiver state involved. This lets the expensive scan step run in
/// parallel across frames (e.g. one call per camera frame in a pool of
/// workers) while ingestion stays sequential on a single receiver via
/// [`vqr_receiver_push_wire_frame`].
///
/// The wire frames are packed into a fresh malloc'd block as a sequence of
/// little-endian `u32` length prefixes followed by the frame bytes; the
/// total size is written to `*out_len`. Free the block with [`vqr_free`].
///
/// Returns the number of codes found (`0` when the image holds none), or
/// `-1` as a null pointer on error — message via [`vqr_last_error`].
#[no_mangle]
pub unsafe extern "C" fn vqr_scan_gray_multi(
    width: c_int,
    height: c_int,
    pixels: *const u8,
    len: usize,
    max_codes: c_int,
    out_len: *mut usize,
) -> *mut c_void {
    if out_len.is_null() {
        return std::ptr::null_mut();
    }
    unsafe {
        *out_len = 0;
    }
    guard!(std::ptr::null_mut(), {
        if pixels.is_null() || width <= 0 || height <= 0 {
            set_error("vqr_scan_gray_multi: null pixels or non-positive dimensions");
            return std::ptr::null_mut();
        }
        let buf = unsafe { std::slice::from_raw_parts(pixels, len) };
        match scan_gray_multi(
            width as u32,
            height as u32,
            buf,
            max_codes.max(1) as usize,
        ) {
            Ok(frames) => {
                // Pack: [u32 len][frame bytes] [u32 len][frame bytes] ...
                let total = frames.iter().map(|f| 4 + f.len()).sum::<usize>();
                let mut out = Vec::with_capacity(total);
                for f in &frames {
                    out.extend_from_slice(&(f.len() as u32).to_le_bytes());
                    out.extend_from_slice(f);
                }
                unsafe { dup_out(&out, out_len) as *mut c_void }
            }
            Err(msg) => {
                // Contained scanner panic: report it, hand back an empty list.
                set_error(msg);
                unsafe { dup_out(&[], out_len) as *mut c_void }
            }
        }
    })
}

/// Layout-aware sibling of [`vqr_scan_gray_multi`]: splits the image into a
/// `cols` x `rows` grid at the midlines, scans every cell as a single-code
/// image and returns the union of wire frames (same `[u32 len][frame]...`
/// packing; free with [`vqr_free`]).
///
/// Multi-channel senders that lay codes out in a grid (2x2 for four)
/// defeat the whole-image multi-code detector, while per-cell single-code
/// scans recover all of them. Returns the number of codes found (`0` =
/// none), or NULL on error — message via [`vqr_last_error`].
#[no_mangle]
pub unsafe extern "C" fn vqr_scan_gray_grid(
    width: c_int,
    height: c_int,
    pixels: *const u8,
    len: usize,
    cols: c_int,
    rows: c_int,
    max_per_cell: c_int,
    out_len: *mut usize,
) -> *mut c_void {
    if out_len.is_null() {
        return std::ptr::null_mut();
    }
    unsafe {
        *out_len = 0;
    }
    guard!(std::ptr::null_mut(), {
        if pixels.is_null() || width <= 0 || height <= 0 {
            set_error("vqr_scan_gray_grid: null pixels or non-positive dimensions");
            return std::ptr::null_mut();
        }
        let buf = unsafe { std::slice::from_raw_parts(pixels, len) };
        let frames = scan_gray_grid(
            width as u32,
            height as u32,
            buf,
            cols.max(1) as usize,
            rows.max(1) as usize,
            max_per_cell.max(1) as usize,
        );
        // Pack: [u32 len][frame bytes] ...
        let total = frames.iter().map(|f| 4 + f.len()).sum::<usize>();
        let mut out = Vec::with_capacity(total);
        for f in &frames {
            out.extend_from_slice(&(f.len() as u32).to_le_bytes());
            out.extend_from_slice(f);
        }
        unsafe { dup_out(&out, out_len) as *mut c_void }
    })
}

/// Scans an RGBA8888 image. Same return codes as [`vqr_receiver_push_gray`].
#[no_mangle]
pub unsafe extern "C" fn vqr_receiver_push_rgba(
    r: *mut c_void,
    width: c_int,
    height: c_int,
    pixels: *const u8,
    len: usize,
) -> c_int {
    guard!(-1, {
        if pixels.is_null() || width <= 0 || height <= 0 {
            set_error("vqr_receiver_push_rgba: null pixels or non-positive dimensions");
            return -1;
        }
        let buf = unsafe { std::slice::from_raw_parts(pixels, len) };
        let rx = unsafe { &mut *(r as *mut Receiver) };
        match rx.push_rgba(width as u32, height as u32, buf) {
            Ok(o) => o.to_code(),
            Err(e) => {
                set_error(e);
                -1
            }
        }
    })
}

/// Scans an in-memory PNG/JPEG. Same return codes as [`vqr_receiver_push_gray`].
#[no_mangle]
pub unsafe extern "C" fn vqr_receiver_push_png(
    r: *mut c_void,
    bytes: *const u8,
    len: usize,
) -> c_int {
    guard!(-1, {
        if bytes.is_null() {
            set_error("vqr_receiver_push_png: null bytes");
            return -1;
        }
        let buf = unsafe { std::slice::from_raw_parts(bytes, len) };
        let rx = unsafe { &mut *(r as *mut Receiver) };
        match rx.push_encoded_image(buf) {
            Ok(o) => o.to_code(),
            Err(e) => {
                set_error(e);
                -1
            }
        }
    })
}

/// `1` when the payload is complete.
#[no_mangle]
pub unsafe extern "C" fn vqr_receiver_is_complete(r: *const c_void) -> c_int {
    guard!(0, {
        let rx = unsafe { &*(r as *const Receiver) };
        if rx.is_complete() {
            1
        } else {
            0
        }
    })
}

/// `0.0 ..= 1.0`, or `-1` on error.
#[no_mangle]
pub unsafe extern "C" fn vqr_receiver_progress(r: *const c_void) -> f32 {
    guard!(-1.0, {
        let rx = unsafe { &*(r as *const Receiver) };
        rx.progress()
    })
}

/// Total source blocks, once known. `-1` on error.
#[no_mangle]
pub unsafe extern "C" fn vqr_receiver_total_chunks(r: *const c_void) -> i64 {
    guard!(-1, {
        let rx = unsafe { &*(r as *const Receiver) };
        rx.total_chunks() as i64
    })
}

/// Source blocks recovered so far. `-1` on error.
#[no_mangle]
pub unsafe extern "C" fn vqr_receiver_received_chunks(r: *const c_void) -> i64 {
    guard!(-1, {
        let rx = unsafe { &*(r as *const Receiver) };
        rx.received_chunks() as i64
    })
}

/// Payload bytes per wire frame, learned from the first ingested frame's
/// header; `0` until then. `-1` on error.
#[no_mangle]
pub unsafe extern "C" fn vqr_receiver_chunk_len(r: *const c_void) -> i64 {
    guard!(-1, {
        let rx = unsafe { &*(r as *const Receiver) };
        rx.chunk_len() as i64
    })
}

/// Frames offered with no readable QR code. `-1` on error.
#[no_mangle]
pub unsafe extern "C" fn vqr_receiver_missed_frames(r: *const c_void) -> i64 {
    guard!(-1, {
        let rx = unsafe { &*(r as *const Receiver) };
        rx.missed_frames() as i64
    })
}

/// QR frames that belonged to something other than a vqrlib transfer. `-1` on error.
#[no_mangle]
pub unsafe extern "C" fn vqr_receiver_foreign_frames(r: *const c_void) -> i64 {
    guard!(-1, {
        let rx = unsafe { &*(r as *const Receiver) };
        rx.foreign_frames() as i64
    })
}

/// Takes the completed payload out of the receiver. Free with [`vqr_free`].
/// Returns `NULL` (and `*out_len == 0`) when the transfer is not complete.
#[no_mangle]
pub unsafe extern "C" fn vqr_receiver_take_data(r: *mut c_void, out_len: *mut usize) -> *mut u8 {
    if !out_len.is_null() {
        unsafe { *out_len = 0 };
    }
    let data: *mut u8 = guard!(std::ptr::null_mut(), {
        let rx = unsafe { &mut *(r as *mut Receiver) };
        // Not-yet-complete is the ordinary state of a live receiver, not an
        // error. Returning NULL with *out_len == 0 and leaving the error slot
        // untouched keeps vqr_last_error() meaningful for real failures.
        match rx.take_data() {
            Some(d) => unsafe { dup_out(&d, out_len) },
            None => {
                if !out_len.is_null() {
                    unsafe { *out_len = 0 };
                }
                std::ptr::null_mut()
            }
        }
    });
    data
}

/// Clears all state so the receiver can take a brand-new transfer.
#[no_mangle]
pub unsafe extern "C" fn vqr_receiver_reset(r: *mut c_void) {
    guard!((), {
        let rx = unsafe { &mut *(r as *mut Receiver) };
        rx.reset();
    })
}

/// Length in bytes of the sender-suggested filename, or `-1` on error.
/// `0` when the transfer carried no filename (the ordinary case for senders
/// that did not opt in). Valid once the transfer is complete; read it with
/// [`vqr_receiver_filename_bytes`] before resetting or freeing the receiver.
#[no_mangle]
pub unsafe extern "C" fn vqr_receiver_filename_len(r: *const c_void) -> i64 {
    guard!(-1, {
        let rx = unsafe { &*(r as *const Receiver) };
        match rx.filename() {
            Some(name) => name.len() as i64,
            None => 0,
        }
    })
}

/// Pointer to the sender-suggested filename bytes (UTF-8, not NUL-terminated),
/// or `NULL` when there is none. The pointer stays valid until the receiver is
/// reset, completes another transfer, or is freed. Pair with
/// [`vqr_receiver_filename_len`].
#[no_mangle]
pub unsafe extern "C" fn vqr_receiver_filename_bytes(r: *const c_void) -> *const u8 {
    if r.is_null() {
        return std::ptr::null();
    }
    let rx = unsafe { &*(r as *const Receiver) };
    match rx.filename() {
        Some(name) => name.as_ptr(),
        None => std::ptr::null(),
    }
}

// ===========================================================================
// One-shot helpers
// ===========================================================================

/// Data -> animated GIF in one call. Free with [`vqr_free`].
#[no_mangle]
pub unsafe extern "C" fn vqr_encode_gif(
    data: *const u8,
    len: usize,
    config: *const VqrEncodeConfig,
    out_len: *mut usize,
) -> *mut u8 {
    let gif: Vec<u8> = guard_res!(std::ptr::null_mut(), || -> Result<_, String> {
        if data.is_null() || len == 0 {
            return Err(String::from("vqr_encode_gif: null or empty data"));
        }
        let payload = unsafe { std::slice::from_raw_parts(data, len) }.to_vec();
        let cfg = if config.is_null() {
            VqrEncodeConfig::default()
        } else {
            unsafe { *config }
        };
        Ok(Sender::new(payload, cfg.to_core())
            .map_err(|e| e.to_string())?
            .gif_bytes()
            .map_err(|e| e.to_string())?)
    });
    unsafe { dup_out(&gif, out_len) }
}

/// Decodes every frame of a GIF/still image at `path`. Free with [`vqr_free`].
#[no_mangle]
pub unsafe extern "C" fn vqr_decode_gif_file(
    path: *const c_char,
    scheme: c_int,
    out_len: *mut usize,
) -> *mut u8 {
    if !out_len.is_null() {
        unsafe { *out_len = 0 };
    }
    let payload: Vec<u8> = guard_res!(std::ptr::null_mut(), || -> Result<_, String> {
        if path.is_null() {
            return Err(String::from("vqr_decode_gif_file: null path"));
        }
        let cstr = unsafe { std::ffi::CStr::from_ptr(path) };
        let p = cstr
            .to_str()
            .map_err(|_| String::from("path is not valid UTF-8"))?;
        let mut rx = Receiver::new(DecodeConfig::new(Scheme::from_code(scheme)));
        for img in txqr_frames(p)? {
            let (w, h, gray) = img;
            match rx.push_gray(w, h, &gray) {
                Ok(o) if o.is_complete() => break,
                Ok(_) => {}
                Err(e) => return Err(e.to_string()),
            }
        }
        match rx.take_data() {
            Some(d) => Ok(d),
            None => Err(String::from("no complete transfer found in the file")),
        }
    });
    unsafe { dup_out(&payload, out_len) }
}

/// Reads a GIF/still file into grayscale frames without leaking `image` types.
fn txqr_frames(path: &str) -> Result<Vec<(u32, u32, Vec<u8>)>, String> {
    let frames = txqr::qr::read_frames(std::path::Path::new(path))
        .map_err(|e| format!("cannot read {path}: {e}"))?;
    Ok(frames
        .into_iter()
        .map(|f| {
            let (g, w, h) = txqr::qr::to_grayscale(&f);
            (w, h, g)
        })
        .collect())
}

// ===========================================================================
// Capture (desktop only)
// ===========================================================================

#[cfg(feature = "capture")]
mod capture_ffi {
    use super::*;
    use vqrlib_core::FrameSource;

    /// Opens a frame source.
    ///
    /// * `kind` — `0` webcam, `1` screen, `2` clipboard, `3` file
    /// * `arg` — kind-specific: webcam device index as a decimal string (or `NULL`
    ///   for the default), monitor index for screen, file path for file, ignored
    ///   for clipboard.
    /// * `width`/`height` — requested capture size; `0` means "source default".
    ///
    /// Free with [`vqr_capture_close`].
    #[no_mangle]
    pub unsafe extern "C" fn vqr_capture_open(
        kind: c_int,
        arg: *const c_char,
        width: c_int,
        height: c_int,
    ) -> *mut c_void {
        guard_res!(std::ptr::null_mut(), || -> Result<_, String> {
            let arg_str: Option<String> = if arg.is_null() {
                None
            } else {
                Some(
                    unsafe { std::ffi::CStr::from_ptr(arg) }
                        .to_str()
                        .map_err(|_| String::from("capture arg is not valid UTF-8"))?
                        .to_string(),
                )
            };
            let src = vqrlib_capture::open(
                kind,
                arg_str.as_deref(),
                if width > 0 { width as u32 } else { 0 },
                if height > 0 { height as u32 } else { 0 },
            )
            .map_err(|e| e.to_string())?;
            Ok(Box::into_raw(Box::new(src)) as *mut c_void)
        })
    }

    /// Pulls the next grayscale frame.
    ///
    /// Returns `NULL` when there is nothing new (not an error — poll again) or on
    /// failure (check [`vqr_last_error`] for a non-empty message). Free a non-null
    /// result with [`vqr_free`].
    #[no_mangle]
    pub unsafe extern "C" fn vqr_capture_next_gray(
        c: *mut c_void,
        out_w: *mut c_int,
        out_h: *mut c_int,
        out_len: *mut usize,
    ) -> *mut u8 {
        if !out_w.is_null() {
            unsafe { *out_w = 0 };
        }
        if !out_h.is_null() {
            unsafe { *out_h = 0 };
        }
        if !out_len.is_null() {
            unsafe { *out_len = 0 };
        }
        let p: *mut u8 = guard!(std::ptr::null_mut(), {
            let src = unsafe { &mut *(c as *mut vqrlib_capture::CaptureHandle) };
            match src.next_frame() {
                Ok(Some(f)) => {
                    if !out_w.is_null() {
                        unsafe { *out_w = f.width as c_int };
                    }
                    if !out_h.is_null() {
                        unsafe { *out_h = f.height as c_int };
                    }
                    unsafe { dup_out(&f.bytes, out_len) }
                }
                // Nothing new is the normal case for a poll; it is not an error.
                Ok(None) => std::ptr::null_mut(),
                Err(e) => {
                    set_error(e);
                    std::ptr::null_mut()
                }
            }
        });
        p
    }

    /// Human-readable source description. Free with [`vqr_free`].
    #[no_mangle]
    pub unsafe extern "C" fn vqr_capture_description(
        c: *const c_void,
        out_len: *mut usize,
    ) -> *mut u8 {
        let p: *mut u8 = guard!(std::ptr::null_mut(), {
            let src = unsafe { &*(c as *const vqrlib_capture::CaptureHandle) };
            unsafe { dup_out(src.description().as_bytes(), out_len) }
        });
        p
    }

    /// Closes the source and releases the device. Safe with `NULL`.
    #[no_mangle]
    pub unsafe extern "C" fn vqr_capture_close(c: *mut c_void) {
        guard!((), {
            if !c.is_null() {
                let mut src = unsafe { Box::from_raw(c as *mut vqrlib_capture::CaptureHandle) };
                let _ = src.close();
            }
        });
    }

    /// Lists available webcam identifiers, one per `\n`-separated line.
    /// Free with [`vqr_free`].
    #[no_mangle]
    pub unsafe extern "C" fn vqr_capture_list_cameras(out_len: *mut usize) -> *mut u8 {
        let p: *mut u8 = guard!(std::ptr::null_mut(), {
            let joined = vqrlib_capture::list_cameras().unwrap_or_default().join("\n");
            unsafe { dup_out(joined.as_bytes(), out_len) }
        });
        p
    }
}

#[cfg(not(feature = "capture"))]
mod capture_ffi {
    use super::*;

    // Compiled out on Android: the camera lives in Kotlin/Dart there. These stubs
    // keep the symbol table stable so a Dart binding never fails to resolve.
    #[no_mangle]
    pub unsafe extern "C" fn vqr_capture_open(
        _kind: c_int,
        _arg: *const c_char,
        _width: c_int,
        _height: c_int,
    ) -> *mut c_void {
        set_error("capture sources are not compiled into this build (use vqr_receiver_push_gray)");
        std::ptr::null_mut()
    }

    #[no_mangle]
    pub unsafe extern "C" fn vqr_capture_next_gray(
        _c: *mut c_void,
        _w: *mut c_int,
        _h: *mut c_int,
        _len: *mut usize,
    ) -> *mut u8 {
        set_error("capture sources are not compiled into this build");
        std::ptr::null_mut()
    }

    #[no_mangle]
    pub unsafe extern "C" fn vqr_capture_description(
        _c: *const c_void,
        _len: *mut usize,
    ) -> *mut u8 {
        set_error("capture sources are not compiled into this build");
        std::ptr::null_mut()
    }

    #[no_mangle]
    pub unsafe extern "C" fn vqr_capture_close(_c: *mut c_void) {}

    #[no_mangle]
    pub unsafe extern "C" fn vqr_capture_list_cameras(_len: *mut usize) -> *mut u8 {
        set_error("capture sources are not compiled into this build");
        std::ptr::null_mut()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The panic hook must leave persistent evidence: a GUI host has no
    /// console, so a panic that is not written somewhere durable is lost.
    #[test]
    fn panic_hook_appends_to_log_file() {
        ensure_panic_hook();
        let log = std::env::temp_dir()
            .join(format!("vqr-panic-hook-test-{}.log", std::process::id()));
        let _ = std::fs::remove_file(&log);
        std::env::set_var("VQR_PANIC_LOG", &log);

        let _ = std::panic::catch_unwind(|| panic!("hook test panic"));

        let contents = std::fs::read_to_string(&log).unwrap_or_default();
        let _ = std::fs::remove_file(&log);
        assert!(
            contents.contains("hook test panic"),
            "log file missing the panic message: {contents:?}"
        );
        assert!(
            contents.contains("PANIC at"),
            "log file missing the panic location: {contents:?}"
        );
    }
}
