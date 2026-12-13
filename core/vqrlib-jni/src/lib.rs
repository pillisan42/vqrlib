//! JNI bridge for `vqrlib`.
//!
//! Mirrors the Java API in `org.vqrlib`. Every native method:
//!
//! * takes primitives and `byte[]` only — no Rust types leak, no field lookup in
//!   Java objects, so the Java side can be refactored freely.
//! * catches Rust panics and re-raises them as `VqrException`, so a bug in the
//!   codec can never unwind through the JVM.
//! * returns handles as `long`. The Java wrapper owns them and must call `close()`.
//!
//! Symbol naming follows the JNI mangling for `org.vqrlib.*`.

use jni::objects::{JByteArray, JClass, JObject, JString};
use jni::sys::{jboolean, jbyteArray, jfloat, jint, jlong, jstring, JNI_FALSE, JNI_TRUE};
use jni::JNIEnv;

use vqrlib_core::{
    scan_gray_grid, scan_gray_multi, DecodeConfig, EncodeConfig, ErrorCorrectionLevel, QrBackend,
    Receiver, Scheme, Sender,
};

#[cfg(feature = "capture")]
use vqrlib_core::FrameSource;

const EXC: &str = "org/vqrlib/VqrException";

/// Wraps a fallible block: `Ok(v)` is returned, `Err(msg)` becomes a Java
/// `VqrException` and the function returns `default`.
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

/// Panic-only guard for entry points whose body cannot fail (void returns, raw
/// handle drops). `jni_guard!` requires a `Result` body; these do not have one,
/// but they still must not unwind into the JVM.
macro_rules! jni_guard_val {
    ($env:expr, $default:expr, $body:expr) => {
        match std::panic::catch_unwind(std::panic::AssertUnwindSafe($body)) {
            Ok(v) => v,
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

unsafe fn to_vec<'e>(env: &JNIEnv<'e>, arr: JByteArray<'e>) -> Result<Vec<u8>, String> {
    if arr.is_null() {
        return Err("null byte array".into());
    }
    env.convert_byte_array(&arr)
        .map_err(|e| format!("cannot read byte array: {e}"))
}

fn to_java_bytes(env: &mut JNIEnv<'_>, data: &[u8]) -> Result<jbyteArray, String> {
    let arr = env
        .byte_array_from_slice(data)
        .map_err(|e| format!("cannot allocate byte[]: {e}"))?;
    Ok(arr.into_raw())
}

// ===========================================================================
// org.vqrlib.VqrLib
// ===========================================================================

#[no_mangle]
pub extern "system" fn Java_org_vqrlib_VqrLib_nativeVersion(
    mut env: JNIEnv,
    _class: JClass,
) -> jstring {
    jni_guard_val!(env, std::ptr::null_mut(), || {
        let v = format!("vqrlib-jni {}", vqrlib_core::VERSION);
        env.new_string(v)
            .map(|s| s.into_raw())
            .unwrap_or(std::ptr::null_mut())
    })
}

/// Data -> animated GIF, one shot.
#[no_mangle]
pub extern "system" fn Java_org_vqrlib_VqrLib_nativeEncodeGif(
    mut env: JNIEnv,
    _class: JClass,
    data: JByteArray,
    scheme: jint,
    chunk_len: jint,
    redundancy: jfloat,
    compressed: jboolean,
    brotli: jboolean,
    filename: JString,
    ec_level: jint,
    scale: jint,
    quiet_zone: jint,
    fps: jint,
    qr_backend: jint,
) -> jbyteArray {
    let payload = jni_guard!(env, std::ptr::null_mut(), || unsafe { to_vec(&env, data) });
    let cfg = build_config(
        &mut env,
        scheme,
        chunk_len,
        redundancy,
        compressed,
        brotli,
        filename,
        ec_level,
        scale,
        quiet_zone,
        fps,
        qr_backend,
    );
    let gif = jni_guard!(env, std::ptr::null_mut(), || -> Result<Vec<u8>, String> {
        Sender::new(payload, cfg)
            .map_err(|e| e.to_string())?
            .gif_bytes()
            .map_err(|e| e.to_string())
    });
    jni_guard!(env, std::ptr::null_mut(), || to_java_bytes(&mut env, &gif))
}

/// Decodes every frame of a GIF/still image file.
#[no_mangle]
pub extern "system" fn Java_org_vqrlib_VqrLib_nativeDecodeGifFile(
    mut env: JNIEnv,
    _class: JClass,
    path: JString,
    scheme: jint,
) -> jbyteArray {
    let path_str: String = jni_guard!(env, std::ptr::null_mut(), || -> Result<String, String> {
        env.get_string(&path)
            .map(|s| s.into())
            .map_err(|e| format!("bad path: {e}"))
    });

    let payload = jni_guard!(env, std::ptr::null_mut(), || -> Result<Vec<u8>, String> {
        let mut rx = Receiver::new(DecodeConfig::new(Scheme::from_code(scheme)));
        let frames = txqr::qr::read_frames(std::path::Path::new(&path_str))
            .map_err(|e| format!("cannot read {path_str}: {e}"))?;
        for img in frames {
            let (gray, w, h) = txqr::qr::to_grayscale(&img);
            if rx.push_gray(w, h, &gray).map_err(|e| e.to_string())?.is_complete() {
                break;
            }
        }
        rx.take_data()
            .ok_or_else(|| format!("no complete transfer found in {path_str}"))
    });

    jni_guard!(env, std::ptr::null_mut(), || to_java_bytes(&mut env, &payload))
}

/// Layout-aware scan: splits the image into a `cols` x `rows` grid at the
/// midlines, scans every cell as a single-code image, and returns the union
/// of wire frames found — packed as `[u32 len][frame bytes]...` (little
/// endian), the same format as the Dart FFI `vqr_scan_gray_grid`.
///
/// Multi-channel senders that lay codes out in a grid (2x2 for four) defeat
/// the whole-image multi-code detector, while per-cell single-code scans
/// recover all of them.
#[no_mangle]
pub extern "system" fn Java_org_vqrlib_VqrLib_nativeScanGrayGrid(
    mut env: JNIEnv,
    _class: JClass,
    pixels: JByteArray,
    width: jint,
    height: jint,
    cols: jint,
    rows: jint,
    max_per_cell: jint,
) -> jbyteArray {
    jni_guard!(env, std::ptr::null_mut(), || {
        let buf = unsafe { to_vec(&env, pixels) }?;
        let frames = scan_gray_grid(
            width as u32,
            height as u32,
            &buf,
            cols.max(1) as usize,
            rows.max(1) as usize,
            max_per_cell.max(1) as usize,
        );
        let total = frames.iter().map(|f| 4 + f.len()).sum::<usize>();
        let mut out = Vec::with_capacity(total);
        for f in &frames {
            out.extend_from_slice(&(f.len() as u32).to_le_bytes());
            out.extend_from_slice(f);
        }
        to_java_bytes(&mut env, &out)
    })
}

/// Detection-only whole-frame scan: returns the wire frames of every QR code
/// detected AND decoded in the image (up to `max_codes`), packed as
/// `[u32 len][frame bytes]...` — same format as nativeScanGrayGrid.
#[no_mangle]
pub extern "system" fn Java_org_vqrlib_VqrLib_nativeScanGrayMulti(
    mut env: JNIEnv,
    _class: JClass,
    pixels: JByteArray,
    width: jint,
    height: jint,
    max_codes: jint,
) -> jbyteArray {
    jni_guard!(env, std::ptr::null_mut(), || {
        let buf = unsafe { to_vec(&env, pixels) }?;
        let frames =
            scan_gray_multi(width as u32, height as u32, &buf, max_codes.max(1) as usize)?;
        let total = frames.iter().map(|f| 4 + f.len()).sum::<usize>();
        let mut out = Vec::with_capacity(total);
        for f in &frames {
            out.extend_from_slice(&(f.len() as u32).to_le_bytes());
            out.extend_from_slice(f);
        }
        to_java_bytes(&mut env, &out)
    })
}

/// Lists available webcam identifiers, newline separated. Empty string when the
/// capture feature is not compiled in.
#[no_mangle]
pub extern "system" fn Java_org_vqrlib_VqrLib_nativeListCameras(
    env: JNIEnv,
    _class: JClass,
) -> jstring {
    #[cfg(feature = "capture")]
    let list = vqrlib_capture::list_cameras().unwrap_or_default().join("\n");
    #[cfg(not(feature = "capture"))]
    let list = String::new();
    env.new_string(list)
        .map(|s| s.into_raw())
        .unwrap_or(std::ptr::null_mut())
}

// ===========================================================================
// org.vqrlib.VqrSender
// ===========================================================================

#[no_mangle]
pub extern "system" fn Java_org_vqrlib_VqrSender_nativeNew(
    mut env: JNIEnv,
    _this: JObject,
    data: JByteArray,
    scheme: jint,
    chunk_len: jint,
    redundancy: jfloat,
    compressed: jboolean,
    brotli: jboolean,
    filename: JString,
    ec_level: jint,
    scale: jint,
    quiet_zone: jint,
    fps: jint,
    qr_backend: jint,
) -> jlong {
    let payload = jni_guard!(env, 0, || unsafe { to_vec(&env, data) });
    if payload.is_empty() {
        let _ = env.throw_new(EXC, "payload is empty");
        return 0;
    }
    let cfg = build_config(
        &mut env,
        scheme,
        chunk_len,
        redundancy,
        compressed,
        brotli,
        filename,
        ec_level,
        scale,
        quiet_zone,
        fps,
        qr_backend,
    );
    let sender = jni_guard!(env, 0, || -> Result<Sender, String> {
        Sender::new(payload, cfg).map_err(|e| e.to_string())
    });
    Box::into_raw(Box::new(sender)) as jlong
}

#[no_mangle]
pub extern "system" fn Java_org_vqrlib_VqrSender_nativeFree(mut env: JNIEnv, _this: JObject, handle: jlong) {
    jni_guard_val!(env, (), || {
        if handle != 0 {
            drop(unsafe { Box::from_raw(handle as *mut Sender) });
        }
    })
}

#[no_mangle]
pub extern "system" fn Java_org_vqrlib_VqrSender_nativeFrameCount(
    mut env: JNIEnv,
    _this: JObject,
    handle: jlong,
) -> jint {
    with_sender(&mut env, handle, |s| Ok(s.frame_count() as jint))
}

#[no_mangle]
pub extern "system" fn Java_org_vqrlib_VqrSender_nativePayloadLen(
    mut env: JNIEnv,
    _this: JObject,
    handle: jlong,
) -> jlong {
    with_sender(&mut env, handle, |s| Ok(s.payload_len() as jlong))
}

#[no_mangle]
pub extern "system" fn Java_org_vqrlib_VqrSender_nativeWirePayloadLen(
    mut env: JNIEnv,
    _this: JObject,
    handle: jlong,
) -> jlong {
    with_sender(&mut env, handle, |s| Ok(s.wire_payload_len() as jlong))
}

#[no_mangle]
pub extern "system" fn Java_org_vqrlib_VqrSender_nativeLoopDurationSecs(
    mut env: JNIEnv,
    _this: JObject,
    handle: jlong,
) -> jfloat {
    with_sender(&mut env, handle, |s| Ok(s.loop_duration_secs()))
}

#[no_mangle]
pub extern "system" fn Java_org_vqrlib_VqrSender_nativeWireFrame(
    mut env: JNIEnv,
    _this: JObject,
    handle: jlong,
    index: jint,
) -> jbyteArray {
    let frame = with_sender(&mut env, handle, |s| {
        s.wire_frame(index as usize)
            .map(|f| f.to_vec())
            .map_err(|e| e.to_string())
    });
    jni_guard!(env, std::ptr::null_mut(), || to_java_bytes(&mut env, &frame))
}

#[no_mangle]
pub extern "system" fn Java_org_vqrlib_VqrSender_nativeRenderPng(
    mut env: JNIEnv,
    _this: JObject,
    handle: jlong,
    index: jint,
) -> jbyteArray {
    let png = with_sender(&mut env, handle, |s| {
        s.render_png(index as usize).map_err(|e| e.to_string())
    });
    jni_guard!(env, std::ptr::null_mut(), || to_java_bytes(&mut env, &png))
}

/// RGBA render. Width/height come back through the `dims` int[2] the caller passes in.
#[no_mangle]
pub extern "system" fn Java_org_vqrlib_VqrSender_nativeRenderRgba(
    mut env: JNIEnv,
    _this: JObject,
    handle: jlong,
    index: jint,
    dims: JObject,
) -> jbyteArray {
    let img = with_sender(&mut env, handle, |s| {
        s.render_rgba(index as usize).map_err(|e| e.to_string())
    });

    let _ = write_dims(&mut env, dims, img.width as i32, img.height as i32);

    jni_guard!(env, std::ptr::null_mut(), || to_java_bytes(&mut env, &img.bytes))
}

#[no_mangle]
pub extern "system" fn Java_org_vqrlib_VqrSender_nativeGifBytes(
    mut env: JNIEnv,
    _this: JObject,
    handle: jlong,
) -> jbyteArray {
    let gif = with_sender(&mut env, handle, |s| s.gif_bytes().map_err(|e| e.to_string()));
    jni_guard!(env, std::ptr::null_mut(), || to_java_bytes(&mut env, &gif))
}

// ===========================================================================
// org.vqrlib.VqrReceiver
// ===========================================================================

#[no_mangle]
pub extern "system" fn Java_org_vqrlib_VqrReceiver_nativeNew(
    mut env: JNIEnv,
    _this: JObject,
    scheme: jint,
) -> jlong {
    jni_guard!(env, 0i64, || {
        let rx = Receiver::new(DecodeConfig::new(Scheme::from_code(scheme)));
        Ok::<i64, String>(Box::into_raw(Box::new(rx)) as jlong)
    })
}

#[no_mangle]
pub extern "system" fn Java_org_vqrlib_VqrReceiver_nativeFree(
    mut env: JNIEnv,
    _this: JObject,
    handle: jlong,
) {
    jni_guard_val!(env, (), || {
        if handle != 0 {
            drop(unsafe { Box::from_raw(handle as *mut Receiver) });
        }
    })
}

#[no_mangle]
pub extern "system" fn Java_org_vqrlib_VqrReceiver_nativePushWire(
    mut env: JNIEnv,
    _this: JObject,
    handle: jlong,
    frame: JByteArray,
) -> jint {
    let bytes = jni_guard!(env, -1, || unsafe { to_vec(&env, frame) });
    with_receiver(&mut env, handle, |rx| {
        rx.push_wire_frame(&bytes)
            .map(|o| o.to_code())
            .map_err(|e| e.to_string())
    })
}

#[no_mangle]
pub extern "system" fn Java_org_vqrlib_VqrReceiver_nativePushGray(
    mut env: JNIEnv,
    _this: JObject,
    handle: jlong,
    width: jint,
    height: jint,
    pixels: JByteArray,
) -> jint {
    let buf = jni_guard!(env, -1, || unsafe { to_vec(&env, pixels) });
    with_receiver(&mut env, handle, |rx| {
        rx.push_gray(width as u32, height as u32, &buf)
            .map(|o| o.to_code())
            .map_err(|e| e.to_string())
    })
}

#[no_mangle]
pub extern "system" fn Java_org_vqrlib_VqrReceiver_nativePushGrayMulti(
    mut env: JNIEnv,
    _this: JObject,
    handle: jlong,
    width: jint,
    height: jint,
    pixels: JByteArray,
    max_codes: jint,
) -> jint {
    let buf = jni_guard!(env, -1, || unsafe { to_vec(&env, pixels) });
    with_receiver(&mut env, handle, |rx| {
        rx.push_gray_multi(width as u32, height as u32, &buf, max_codes as usize)
            .map(|o| o.to_code())
            .map_err(|e| e.to_string())
    })
}

#[no_mangle]
pub extern "system" fn Java_org_vqrlib_VqrReceiver_nativePushRgba(
    mut env: JNIEnv,
    _this: JObject,
    handle: jlong,
    width: jint,
    height: jint,
    pixels: JByteArray,
) -> jint {
    let buf = jni_guard!(env, -1, || unsafe { to_vec(&env, pixels) });
    with_receiver(&mut env, handle, |rx| {
        rx.push_rgba(width as u32, height as u32, &buf)
            .map(|o| o.to_code())
            .map_err(|e| e.to_string())
    })
}

#[no_mangle]
pub extern "system" fn Java_org_vqrlib_VqrReceiver_nativePushPng(
    mut env: JNIEnv,
    _this: JObject,
    handle: jlong,
    png: JByteArray,
) -> jint {
    let buf = jni_guard!(env, -1, || unsafe { to_vec(&env, png) });
    with_receiver(&mut env, handle, |rx| {
        rx.push_encoded_image(&buf)
            .map(|o| o.to_code())
            .map_err(|e| e.to_string())
    })
}

#[no_mangle]
pub extern "system" fn Java_org_vqrlib_VqrReceiver_nativeIsComplete(
    mut env: JNIEnv,
    _this: JObject,
    handle: jlong,
) -> jboolean {
    with_receiver(&mut env, handle, |rx| {
        Ok(if rx.is_complete() { JNI_TRUE } else { JNI_FALSE })
    })
}

#[no_mangle]
pub extern "system" fn Java_org_vqrlib_VqrReceiver_nativeProgress(
    mut env: JNIEnv,
    _this: JObject,
    handle: jlong,
) -> jfloat {
    with_receiver(&mut env, handle, |rx| Ok(rx.progress()))
}

#[no_mangle]
pub extern "system" fn Java_org_vqrlib_VqrReceiver_nativeTotalChunks(
    mut env: JNIEnv,
    _this: JObject,
    handle: jlong,
) -> jlong {
    with_receiver(&mut env, handle, |rx| Ok(rx.total_chunks() as jlong))
}

#[no_mangle]
pub extern "system" fn Java_org_vqrlib_VqrReceiver_nativeReceivedChunks(
    mut env: JNIEnv,
    _this: JObject,
    handle: jlong,
) -> jlong {
    with_receiver(&mut env, handle, |rx| Ok(rx.received_chunks() as jlong))
}

/// Frames offered that contained no QR code at all. Parity with the Dart/FFI
/// surface (`vqr_receiver_missed_frames`); without it a Java UI cannot tell
/// "camera sees no QR" apart from "camera is not running".
#[no_mangle]
pub extern "system" fn Java_org_vqrlib_VqrReceiver_nativeMissedFrames(
    mut env: JNIEnv,
    _this: JObject,
    handle: jlong,
) -> jlong {
    with_receiver(&mut env, handle, |rx| Ok(rx.missed_frames() as jlong))
}

/// QR codes found that were not vqrlib frames (including a contained
/// scheme-mismatch panic). Rising `foreign` with zero progress means the two
/// ends disagree on scheme, or the camera is reading someone else's code.
#[no_mangle]
pub extern "system" fn Java_org_vqrlib_VqrReceiver_nativeForeignFrames(
    mut env: JNIEnv,
    _this: JObject,
    handle: jlong,
) -> jlong {
    with_receiver(&mut env, handle, |rx| Ok(rx.foreign_frames() as jlong))
}

#[no_mangle]
pub extern "system" fn Java_org_vqrlib_VqrReceiver_nativeTakeData(
    mut env: JNIEnv,
    _this: JObject,
    handle: jlong,
) -> jbyteArray {
    let data = with_receiver(&mut env, handle, |rx| Ok(rx.take_data().unwrap_or_default()));
    if data.is_empty() {
        return std::ptr::null_mut();
    }
    jni_guard!(env, std::ptr::null_mut(), || to_java_bytes(&mut env, &data))
}

#[no_mangle]
pub extern "system" fn Java_org_vqrlib_VqrReceiver_nativeReset(
    mut env: JNIEnv,
    _this: JObject,
    handle: jlong,
) {
    let _ = with_receiver(&mut env, handle, |rx| {
        rx.reset();
        Ok(())
    });
}

/// The sender-suggested filename, or `null` when the transfer carried none.
#[no_mangle]
pub extern "system" fn Java_org_vqrlib_VqrReceiver_nativeFilename(
    mut env: JNIEnv,
    _this: JObject,
    handle: jlong,
) -> jstring {
    let name: Option<String> = with_receiver(&mut env, handle, |rx| Ok(rx.filename().map(str::to_string)));
    match name {
        Some(s) => env
            .new_string(s)
            .map(|s| s.into_raw())
            .unwrap_or(std::ptr::null_mut()),
        None => std::ptr::null_mut(),
    }
}

// ===========================================================================
// org.vqrlib.VqrCapture
// ===========================================================================

#[cfg(feature = "capture")]
#[no_mangle]
pub extern "system" fn Java_org_vqrlib_VqrCapture_nativeOpen(
    mut env: JNIEnv,
    _this: JObject,
    kind: jint,
    arg: JString,
    width: jint,
    height: jint,
) -> jlong {
    let arg_str: Option<String> = if arg.is_null() {
        None
    } else {
        Some(jni_guard!(env, 0, || -> Result<String, String> {
            env.get_string(&arg).map(|s| s.into()).map_err(|e| e.to_string())
        }))
    };

    let src = jni_guard!(env, 0, || -> Result<vqrlib_capture::CaptureHandle, String> {
        vqrlib_capture::open(
            kind,
            arg_str.as_deref(),
            if width > 0 { width as u32 } else { 0 },
            if height > 0 { height as u32 } else { 0 },
        )
        .map_err(|e| e.to_string())
    });
    Box::into_raw(Box::new(src)) as jlong
}

#[cfg(feature = "capture")]
#[no_mangle]
pub extern "system" fn Java_org_vqrlib_VqrCapture_nativeNextGray(
    mut env: JNIEnv,
    _this: JObject,
    handle: jlong,
    dims: JObject,
) -> jbyteArray {
    let frame = with_capture(&mut env, handle, |src| {
        src.next_frame()
            .map(|o| o.map(|f| (f.width, f.height, f.bytes)))
            .map_err(|e| e.to_string())
    });
    match frame {
        Some((w, h, bytes)) => {
            let _ = write_dims(&mut env, dims, w as i32, h as i32);
            jni_guard!(env, std::ptr::null_mut(), || to_java_bytes(&mut env, &bytes))
        }
        None => std::ptr::null_mut(),
    }
}

#[cfg(feature = "capture")]
#[no_mangle]
pub extern "system" fn Java_org_vqrlib_VqrCapture_nativeDescription(
    mut env: JNIEnv,
    _this: JObject,
    handle: jlong,
) -> jstring {
    let d = with_capture(&mut env, handle, |src| Ok(src.description().to_string()));
    env.new_string(d)
        .map(|s| s.into_raw())
        .unwrap_or(std::ptr::null_mut())
}

#[cfg(feature = "capture")]
#[no_mangle]
pub extern "system" fn Java_org_vqrlib_VqrCapture_nativeClose(
    mut env: JNIEnv,
    _this: JObject,
    handle: jlong,
) {
    jni_guard_val!(env, (), || {
        if handle != 0 {
            let mut src = unsafe { Box::from_raw(handle as *mut vqrlib_capture::CaptureHandle) };
            let _ = src.close();
        }
    })
}

#[cfg(not(feature = "capture"))]
#[no_mangle]
pub extern "system" fn Java_org_vqrlib_VqrCapture_nativeOpen(
    mut env: JNIEnv,
    _this: JObject,
    _kind: jint,
    _arg: JString,
    _width: jint,
    _height: jint,
) -> jlong {
    let _ = env.throw_new(
        EXC,
        "capture sources are not compiled into this build (use VqrReceiver.pushGray)",
    );
    0
}

#[cfg(not(feature = "capture"))]
#[no_mangle]
pub extern "system" fn Java_org_vqrlib_VqrCapture_nativeNextGray(
    _env: JNIEnv,
    _this: JObject,
    _handle: jlong,
    _dims: JObject,
) -> jbyteArray {
    std::ptr::null_mut()
}

#[cfg(not(feature = "capture"))]
#[no_mangle]
pub extern "system" fn Java_org_vqrlib_VqrCapture_nativeDescription(
    env: JNIEnv,
    _this: JObject,
    _handle: jlong,
) -> jstring {
    env.new_string("capture disabled")
        .map(|s| s.into_raw())
        .unwrap_or(std::ptr::null_mut())
}

#[cfg(not(feature = "capture"))]
#[no_mangle]
pub extern "system" fn Java_org_vqrlib_VqrCapture_nativeClose(
    _env: JNIEnv,
    _this: JObject,
    _handle: jlong,
) {
}

// ===========================================================================
// helpers
// ===========================================================================

fn build_config(
    env: &mut JNIEnv,
    scheme: jint,
    chunk_len: jint,
    redundancy: jfloat,
    compressed: jboolean,
    brotli: jboolean,
    filename: JString,
    ec_level: jint,
    scale: jint,
    quiet_zone: jint,
    fps: jint,
    qr_backend: jint,
) -> EncodeConfig {
    let d = EncodeConfig::default();
    let filename_str: Option<String> = if filename.is_null() {
        None
    } else {
        env.get_string(&filename).ok().map(|s| s.into())
    };
    EncodeConfig {
        chunk_len: if chunk_len > 0 { chunk_len as usize } else { d.chunk_len },
        scheme: Scheme::from_code(scheme),
        redundancy: if redundancy >= 0.0 { redundancy } else { d.redundancy },
        compressed: compressed != JNI_FALSE,
        brotli: brotli != JNI_FALSE,
        filename: filename_str.filter(|s| !s.is_empty()),
        error_correction: if ec_level < 0 {
            d.error_correction
        } else {
            ErrorCorrectionLevel::from_code(ec_level)
        },
        scale: if scale > 0 { scale as u32 } else { d.scale },
        quiet_zone: if quiet_zone >= 0 { quiet_zone as u32 } else { d.quiet_zone },
        fps: if fps > 0 { fps as u32 } else { d.fps },
        qr_backend: if qr_backend < 0 {
            d.qr_backend
        } else {
            QrBackend::from_code(qr_backend)
        },
    }
}

fn with_sender<T, F>(env: &mut JNIEnv, handle: jlong, f: F) -> T
where
    T: Default,
    F: FnOnce(&Sender) -> Result<T, String>,
{
    if handle == 0 {
        let _ = env.throw_new(EXC, "sender handle is 0 (already closed?)");
        return T::default();
    }
    let s = unsafe { &*(handle as *const Sender) };
    match std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| f(s))) {
        Ok(Ok(v)) => v,
        Ok(Err(m)) => {
            let _ = env.throw_new(EXC, m);
            T::default()
        }
        Err(_) => {
            let _ = env.throw_new(EXC, "panic inside vqrlib sender");
            T::default()
        }
    }
}

fn with_receiver<T, F>(env: &mut JNIEnv, handle: jlong, f: F) -> T
where
    T: Default,
    F: FnOnce(&mut Receiver) -> Result<T, String>,
{
    if handle == 0 {
        let _ = env.throw_new(EXC, "receiver handle is 0 (already closed?)");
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
            let _ = env.throw_new(EXC, "panic inside vqrlib receiver");
            T::default()
        }
    }
}

#[cfg(feature = "capture")]
fn with_capture<T, F>(env: &mut JNIEnv, handle: jlong, f: F) -> T
where
    T: Default,
    F: FnOnce(&mut vqrlib_capture::CaptureHandle) -> Result<T, String>,
{
    if handle == 0 {
        let _ = env.throw_new(EXC, "capture handle is 0 (already closed?)");
        return T::default();
    }
    let src = unsafe { &mut *(handle as *mut vqrlib_capture::CaptureHandle) };
    match std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| f(src))) {
        Ok(Ok(v)) => v,
        Ok(Err(m)) => {
            let _ = env.throw_new(EXC, m);
            T::default()
        }
        Err(_) => {
            let _ = env.throw_new(EXC, "panic inside vqrlib capture");
            T::default()
        }
    }
}

/// Writes `[w, h]` into a Java `int[]`, if one was passed.
fn write_dims(env: &mut JNIEnv, dims: JObject, w: i32, h: i32) -> Result<(), String> {
    if dims.is_null() {
        return Ok(());
    }
    let arr = jni::objects::JIntArray::from(dims);
    env.set_int_array_region(&arr, 0, &[w, h])
        .map_err(|e| format!("cannot write dims: {e}"))
}

