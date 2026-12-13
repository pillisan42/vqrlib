//! JNI bridge for the `vqr_camera` Flutter plugin (`org.vqrlib.camera`).
//!
//! Design: the camera pipeline (Kotlin/CameraX) copies the Y plane of each
//! analysis frame into a pooled byte array and closes the image proxy
//! immediately, so the camera is never blocked by decoding. The copy is handed
//! to a small pool of scan workers that call [`nativeScanFrame`] — a *stateless*
//! scan (grid split first, whole-frame union only on a total grid miss), fully
//! parallel-safe. Scan results are then ingested, serialized, into a receive
//! session ([`nativeSessionIngest`]); only KB-sized wire frames ever cross back
//! to the platform side, never raw pixels.
//!
//! Like the other JNI crates:
//!
//! * takes primitives and `byte[]` only — no Rust types leak,
//! * catches Rust panics and re-raises them as `VqrCameraException`, so a bug in
//!   the codec can never unwind through the JVM,
//! * returns session handles as `long`. The Kotlin side owns them and must call
//!   `nativeSessionFree`.
//!
//! Symbol naming follows the JNI mangling for `org.vqrlib.camera.*`.

use jni::objects::{JByteArray, JClass};
use jni::sys::{jbyteArray, jint, jlong, jstring};
use jni::JNIEnv;

use vqrlib_core::{
    scan_gray_grid, scan_gray_multi, DecodeConfig, PushOutcome, Receiver, Scheme,
};

const EXC: &str = "org/vqrlib/camera/VqrCameraException";

/// Wraps a fallible block: `Ok(v)` is returned, `Err(msg)` becomes a Java
/// `VqrCameraException` and the function returns `default`.
macro_rules! jni_guard {
    ($env:expr, $default:expr, $body:expr) => {
        match std::panic::catch_unwind(std::panic::AssertUnwindSafe($body)) {
            Ok(Ok(v)) => v,
            Ok(Err(msg)) => {
                let _ = ($env).throw_new(EXC, msg);
                return $default;
            }
            Err(_) => {
                let _ = ($env).throw_new(
                    EXC,
                    "panic inside vqrlib (see stderr for the panic message)",
                );
                return $default;
            }
        }
    };
}

/// Copies a Java byte array into Rust.
#[inline]
fn to_vec<'e>(env: &JNIEnv<'e>, arr: JByteArray<'e>) -> Result<Vec<u8>, String> {
    if arr.is_null() {
        return Err("null byte array".into());
    }
    env.convert_byte_array(&arr)
        .map_err(|e| format!("cannot read byte array: {e}"))
}

/// Copies Rust bytes into a new Java byte array.
#[inline]
fn to_java_bytes(env: &mut JNIEnv<'_>, data: &[u8]) -> Result<jbyteArray, String> {
    let arr = env
        .byte_array_from_slice(data)
        .map_err(|e| format!("cannot allocate byte[]: {e}"))?;
    Ok(arr.into_raw())
}

fn with_session<T, F>(env: &mut JNIEnv, handle: jlong, f: F) -> T
where
    T: Default,
    F: FnOnce(&mut Receiver) -> Result<T, String>,
{
    if handle == 0 {
        let _ = env.throw_new(EXC, "session handle is 0 (already closed?)");
        return T::default();
    }
    let rx = unsafe { &mut *(handle as *mut Receiver) };
    match std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| f(rx))) {
        Ok(Ok(v)) => v,
        Ok(Err(m)) => {
            let _ = env.throw_new(EXC, m);
            T::default()
        }
        Err(_) => {
            let _ = env.throw_new(
                EXC,
                "panic inside vqrlib (see stderr for the panic message)",
            );
            T::default()
        }
    }
}

// ---------------------------------------------------------------------------
// Pure scan / pack / ingest logic (unit-testable without a JVM).
// ---------------------------------------------------------------------------

/// Scans one packed grayscale frame the way the receiver pipeline wants:
///
/// * `cols > 1 || rows > 1` — split along the grid midlines (dashed separators
///   mark the splits) and scan each cell for a single code.
/// * otherwise — whole-frame multi-code scan.
/// * When the grid comes up **short of `expected`** (or finds nothing at all
///   when `expected == 0`), a whole-frame union pass runs as well — so a
///   sender still using the old row layout is still (partially) received.
///   Duplicates are harmless: the receiver dedupes by chunk index.
///
/// Returns `(wire frames, grid-code count, union-code count)`.
pub fn scan_frame(
    width: u32,
    height: u32,
    bytes: &[u8],
    cols: usize,
    rows: usize,
    max_codes: usize,
    expected: usize,
) -> (Vec<Vec<u8>>, usize, usize) {
    let mut wires = Vec::new();
    let mut grid_codes = 0usize;
    if cols > 1 || rows > 1 {
        wires = scan_gray_grid(width, height, bytes, cols, rows, 1);
        grid_codes = wires.len();
    }
    let short = if expected > 0 { wires.len() < expected } else { wires.is_empty() };
    let mut union_codes = 0usize;
    if short {
        if let Ok(u) = scan_gray_multi(width, height, bytes, max_codes) {
            union_codes = u.len();
            wires.extend(u);
        }
    }
    (wires, grid_codes, union_codes)
}

/// Packs a scan result for the platform side:
///
/// ```text
/// [u32 wireCount][u32 gridCodes][u32 unionCodes][u32 scanMs]
/// wireCount x ([u32 len][len bytes])
/// ```
pub fn pack_scan_result(wires: &[Vec<u8>], grid_codes: usize, union_codes: usize, scan_ms: u32) -> Vec<u8> {
    let mut out = Vec::with_capacity(16 + wires.iter().map(|w| 4 + w.len()).sum::<usize>());
    out.extend_from_slice(&(wires.len() as u32).to_le_bytes());
    out.extend_from_slice(&(grid_codes as u32).to_le_bytes());
    out.extend_from_slice(&(union_codes as u32).to_le_bytes());
    out.extend_from_slice(&scan_ms.to_le_bytes());
    for w in wires {
        out.extend_from_slice(&(w.len() as u32).to_le_bytes());
        out.extend_from_slice(w);
    }
    out
}

/// Unpacks [`pack_scan_result`]. Returns `(wires, [grid, union, ms])`.
pub fn unpack_scan_result(packed: &[u8]) -> Result<(Vec<Vec<u8>>, [u32; 3]), String> {
    if packed.len() < 16 {
        return Err("scan result truncated".into());
    }
    let rd = |o: usize| u32::from_le_bytes([packed[o], packed[o + 1], packed[o + 2], packed[o + 3]]) as usize;
    let n = rd(0);
    let hdr = [rd(4) as u32, rd(8) as u32, rd(12) as u32];
    let mut wires = Vec::with_capacity(n);
    let mut o = 16usize;
    for _ in 0..n {
        if o + 4 > packed.len() {
            return Err("scan result truncated".into());
        }
        let len = rd(o);
        o += 4;
        if o + len > packed.len() {
            return Err("scan result truncated".into());
        }
        wires.push(packed[o..o + len].to_vec());
        o += len;
    }
    Ok((wires, hdr))
}

/// Ingests one packed scan result into a session. Returns
/// `(outcome, newChunks)` where outcome is 0 = skipped, 1 = accepted,
/// 2 = complete (matching `PushOutcome`).
pub fn ingest_scan_result(rx: &mut Receiver, packed: &[u8]) -> Result<(i32, usize), String> {
    let (wires, _) = unpack_scan_result(packed)?;
    let before = rx.received_chunks();
    let mut outcome = 0i32;
    for w in &wires {
        match rx.push_wire_frame(w).map_err(|e| e.to_string())? {
            PushOutcome::Skipped => {}
            PushOutcome::Accepted => outcome = 1,
            PushOutcome::Complete => {
                outcome = 2;
                break;
            }
        }
    }
    let new_chunks = rx.received_chunks().saturating_sub(before);
    Ok((outcome, new_chunks))
}

/// Packs session diagnostics (little-endian):
/// `[u64 receivedChunks][u64 totalChunks][f32 progress][u64 missed][u64 foreign][u64 chunkLen]`
pub fn pack_stats(rx: &Receiver) -> Vec<u8> {
    let mut out = Vec::with_capacity(44);
    out.extend_from_slice(&(rx.received_chunks() as u64).to_le_bytes());
    out.extend_from_slice(&(rx.total_chunks() as u64).to_le_bytes());
    out.extend_from_slice(&rx.progress().to_bits().to_le_bytes());
    out.extend_from_slice(&rx.missed_frames().to_le_bytes());
    out.extend_from_slice(&rx.foreign_frames().to_le_bytes());
    out.extend_from_slice(&(rx.chunk_len() as u64).to_le_bytes());
    out
}

/// Strips row padding from a strided gray buffer into a packed `w*h` buffer.
/// Returns an empty vec when the input is too small (scans then no-op safely).
fn depad(buf: &[u8], w: usize, h: usize, stride: usize) -> Vec<u8> {
    if stride == w || buf.len() < stride * h {
        return Vec::new();
    }
    let mut out = Vec::with_capacity(w * h);
    for row in 0..h {
        let start = row * stride;
        out.extend_from_slice(&buf[start..start + w]);
    }
    out
}

// ---------------------------------------------------------------------------
// JNI surface — org.vqrlib.camera.VqrCameraNative
// ---------------------------------------------------------------------------

/// Stateless scan of one packed (or strided) gray frame. Safe to call from any
/// number of threads. Returns the [`pack_scan_result`] byte array.
///
/// `rowStride` may be 0 or equal to `width` (packed input); otherwise the rows
/// are de-padded before scanning.
#[no_mangle]
pub extern "system" fn Java_org_vqrlib_camera_VqrCameraNative_nativeScanFrame(
    mut env: JNIEnv,
    _class: JClass,
    pixels: JByteArray,
    width: jint,
    height: jint,
    row_stride: jint,
    cols: jint,
    rows: jint,
    max_codes: jint,
    expected: jint,
) -> jbyteArray {
    jni_guard!(env, std::ptr::null_mut(), || {
        if width <= 0 || height <= 0 {
            return Err("invalid frame dimensions".to_string());
        }
        let buf = to_vec(&env, pixels)?;
        let (w, h) = (width as usize, height as usize);
        let stride = if row_stride <= 0 { w } else { row_stride as usize };
        // Borrow the input packed or de-pad it first.
        let owned;
        let src: &[u8] = if stride == w {
            &buf
        } else {
            owned = depad(&buf, w, h, stride);
            &owned
        };
        let t0 = std::time::Instant::now();
        let (wires, grid, union) = scan_frame(
            width as u32,
            height as u32,
            src,
            (cols as usize).max(1),
            (rows as usize).max(1),
            (max_codes as usize).max(1),
            (expected as usize).max(0),
        );
        let ms = t0.elapsed().as_millis() as u32;
        to_java_bytes(&mut env, &pack_scan_result(&wires, grid, union, ms))
    })
}

/// Creates a receive session for `scheme` (1 = compat, 2 = fast). Returns the
/// handle; free it with [`Java_org_vqrlib_camera_VqrCameraNative_nativeSessionFree`].
#[no_mangle]
pub extern "system" fn Java_org_vqrlib_camera_VqrCameraNative_nativeSessionNew(
    mut env: JNIEnv,
    _class: JClass,
    scheme: jint,
) -> jlong {
    jni_guard!(env, 0i64, || {
        let rx = Receiver::new(DecodeConfig::new(Scheme::from_code(scheme)));
        Ok::<i64, String>(Box::into_raw(Box::new(rx)) as jlong)
    })
}

/// Destroys a session. No-op on a null/zero handle.
#[no_mangle]
pub extern "system" fn Java_org_vqrlib_camera_VqrCameraNative_nativeSessionFree(
    mut _env: JNIEnv,
    _class: JClass,
    handle: jlong,
) {
    if handle != 0 {
        drop(unsafe { Box::from_raw(handle as *mut Receiver) });
    }
}

/// Ingests one packed scan result ([`pack_scan_result`]) into the session.
/// Returns 0 = skipped, 1 = accepted, 2 = complete.
#[no_mangle]
pub extern "system" fn Java_org_vqrlib_camera_VqrCameraNative_nativeSessionIngest(
    mut env: JNIEnv,
    _class: JClass,
    handle: jlong,
    packed: JByteArray,
) -> jint {
    // Copy the bytes out first: the session closure must not borrow `env`.
    let bytes: Vec<u8> = match std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        to_vec(&env, packed)
    })) {
        Ok(Ok(b)) => b,
        Ok(Err(m)) => {
            let _ = env.throw_new(EXC, m);
            return 0;
        }
        Err(_) => {
            let _ = env.throw_new(EXC, "panic inside vqrlib (see stderr for the panic message)");
            return 0;
        }
    };
    if bytes.is_empty() {
        // Error already raised (scan results always carry a 16-byte header).
        return 0;
    }
    with_session(&mut env, handle, |rx| {
        let (outcome, _) = ingest_scan_result(rx, &bytes)?;
        Ok(outcome)
    })
}

/// Session diagnostics as [`pack_stats`].
#[no_mangle]
pub extern "system" fn Java_org_vqrlib_camera_VqrCameraNative_nativeSessionStats(
    mut env: JNIEnv,
    _class: JClass,
    handle: jlong,
) -> jbyteArray {
    let stats: Vec<u8> = with_session(&mut env, handle, |rx| Ok(pack_stats(rx)));
    if stats.is_empty() {
        // with_session already threw (bad handle or panic); null signals failure.
        return std::ptr::null_mut();
    }
    to_java_bytes(&mut env, &stats).unwrap_or(std::ptr::null_mut())
}

/// The completed payload, or a null array when the transfer is not complete.
#[no_mangle]
pub extern "system" fn Java_org_vqrlib_camera_VqrCameraNative_nativeSessionTakeData(
    mut env: JNIEnv,
    _class: JClass,
    handle: jlong,
) -> jbyteArray {
    let data: Option<Vec<u8>> = with_session(&mut env, handle, |rx| Ok(rx.take_data()));
    match data {
        Some(d) => to_java_bytes(&mut env, &d).unwrap_or(std::ptr::null_mut()),
        None => std::ptr::null_mut(),
    }
}

/// The transfer filename, or null when unknown.
#[no_mangle]
pub extern "system" fn Java_org_vqrlib_camera_VqrCameraNative_nativeSessionFilename(
    mut env: JNIEnv,
    _class: JClass,
    handle: jlong,
) -> jstring {
    let name: Option<String> =
        with_session(&mut env, handle, |rx| Ok(rx.filename().map(|s| s.to_string())));
    match name {
        Some(n) => env.new_string(n).map(|s| s.into_raw()).unwrap_or(std::ptr::null_mut()),
        None => std::ptr::null_mut(),
    }
}

// ---------------------------------------------------------------------------
// Unit tests (pure logic; no JVM needed).
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;
    use vqrlib_core::EncodeConfig;

    fn mk_sender(seed: u32, payload_len: usize) -> vqrlib_core::Sender {
        let mut payload = Vec::with_capacity(payload_len);
        let mut x = seed;
        for _ in 0..payload_len {
            x = x.wrapping_mul(1103515245).wrapping_add(12345);
            payload.push((x >> 16) as u8);
        }
        let cfg = EncodeConfig {
            chunk_len: 48,
            scale: 8,
            ..EncodeConfig::default()
        };
        vqrlib_core::Sender::new(payload, cfg).unwrap()
    }

    /// Composites `frames` into a cols x rows grid (no gaps).
    fn composite(frames: &[&vqrlib_core::RenderedImage], cols: usize) -> (u32, u32, Vec<u8>) {
        let fw = frames[0].width as usize;
        let fh = frames[0].height as usize;
        let rows = frames.len().div_ceil(cols);
        let w = fw * cols;
        let h = fh * rows;
        let mut comp = vec![255u8; w * h];
        for (idx, f) in frames.iter().enumerate() {
            let cx = idx % cols;
            let cy = idx / cols;
            for y in 0..fh {
                let dst = (cy * fh + y) * w + cx * fw;
                comp[dst..dst + fw].copy_from_slice(&f.bytes[y * fw..(y + 1) * fw]);
            }
        }
        (w as u32, h as u32, comp)
    }

    #[test]
    fn pack_unpack_roundtrip() {
        let wires = vec![b"hello".to_vec(), b"wire-2-longer".to_vec()];
        let packed = pack_scan_result(&wires, 1, 2, 37);
        let (back, hdr) = unpack_scan_result(&packed).unwrap();
        assert_eq!(back, wires);
        assert_eq!(hdr, [1, 2, 37]);
        // Truncated input must error, not panic.
        assert!(unpack_scan_result(&packed[..10]).is_err());
        assert!(unpack_scan_result(&[]).is_err());
    }

    #[test]
    fn scan_frame_single_code_union_path() {
        let s = mk_sender(0x5eed, 200);
        let f = s.render_gray(0).unwrap();
        // cols=1, rows=1 -> no grid split, whole-frame scan.
        let (wires, grid, union) = scan_frame(f.width, f.height, &f.bytes, 1, 1, 4, 1);
        assert_eq!(wires.len(), 1);
        assert_eq!(grid, 0);
        assert_eq!(union, 1);
    }

    #[test]
    fn scan_frame_2x2_grid_finds_all_four() {
        let s = mk_sender(0x5eed, 400);
        let fr: Vec<_> = (0..4).map(|i| s.render_gray(i).unwrap()).collect();
        let refs: Vec<_> = fr.iter().collect();
        let (w, h, comp) = composite(&refs, 2);
        let (wires, grid, union) = scan_frame(w, h, &comp, 2, 2, 4, 4);
        assert_eq!(wires.len(), 4, "2x2 grid must yield 4 codes");
        assert_eq!(grid, 4);
        assert_eq!(union, 0, "grid hit must skip the union pass");
    }

    #[test]
    fn scan_frame_short_grid_falls_back_to_union() {
        // Geometry mismatch: a 2x2-composited frame scanned as a 2x1 split —
        // each cell holds two codes side by side, but cells scan for ONE code
        // (max_per_cell=1), so the grid comes up short of the expected count
        // and the union pass must kick in. (This mirrors an old row-layout
        // sender being received by a 2x2-configured receiver.)
        let s = mk_sender(0x5eed, 400);
        let fr: Vec<_> = (0..4).map(|i| s.render_gray(i).unwrap()).collect();
        let refs: Vec<_> = fr.iter().collect();
        let (w, h, comp) = composite(&refs, 2);
        let (wires, _grid, union) = scan_frame(w, h, &comp, 2, 1, 4, 4);
        assert!(union > 0, "short grid must trigger the union pass");
        assert!(!wires.is_empty(), "codes must come out one way or another");
    }

    #[test]
    fn ingest_completes_transfer() {
        let s = mk_sender(0xabcd, 600);
        let mut rx = Receiver::new(DecodeConfig::default());
        let frames = s.frame_count();
        let mut got_complete = false;
        for i in 0..frames {
            let f = s.render_gray(i).unwrap();
            let packed = pack_scan_result(
                &scan_frame(f.width, f.height, &f.bytes, 1, 1, 4, 1).0,
                0,
                1,
                0,
            );
            let (outcome, _) = ingest_scan_result(&mut rx, &packed).unwrap();
            if outcome == 2 {
                got_complete = true;
                break;
            }
        }
        assert!(got_complete, "transfer must complete");
        let data = rx.take_data().expect("payload after complete");
        assert!(!data.is_empty());
    }

    #[test]
    fn depad_strips_row_padding() {
        let w = 4usize;
        let h = 2usize;
        let stride = 6usize;
        let buf = vec![
            1, 2, 3, 4, 0, 0, // row 0 + padding
            5, 6, 7, 8, 0, 0, // row 1 + padding
        ];
        assert_eq!(depad(&buf, w, h, stride), vec![1, 2, 3, 4, 5, 6, 7, 8]);
        // Packed input: depad returns empty (caller uses the buffer as-is).
        assert!(depad(&buf, 6, 2, 6).is_empty());
        // Too-small input: empty (scans no-op safely).
        assert!(depad(&buf[..5], 3, 2, 6).is_empty());
    }
}