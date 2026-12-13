//! WebAssembly bindings for the vqrlib **receiver**.
//!
//! Receive-only by design: the browser page flashes nothing, it only scans.
//! The ABI is deliberately tiny and allocation-explicit so a hand-written
//! JavaScript glue layer can drive it without wasm-bindgen:
//!
//! ```text
//! vqr_wasm_init(scheme_code)            -> 0 ok, <0 error
//! vqr_wasm_alloc(len)                   -> ptr (zeroed)
//! vqr_wasm_free(ptr, len)
//! vqr_wasm_push_gray(w, h, ptr)         -> 0 skipped, 1 accepted, 2 complete, <0 error
//! vqr_wasm_progress()                   -> f32 in 0.0..=1.0
//! vqr_wasm_is_complete()                -> 0/1
//! vqr_wasm_data_ptr() / vqr_wasm_data_len()  (valid once complete, until reset)
//! vqr_wasm_filename_ptr() / vqr_wasm_filename_len()  (sender-suggested name, 0/null when none)
//! vqr_wasm_reset()
//! vqr_wasm_last_error()                 -> *const u8 (NUL-terminated) or null
//! ```
//!
//! One receiver per instance (the page is single-session); `vqr_wasm_init`
//! (re)creates it. Scheme codes match `vqrlib_core::Scheme`: 0 = fast
//! (RaptorQ), 1 = compat (Go-txqr-compatible LT).

use std::cell::RefCell;
use std::ffi::CString;
use std::ptr;

use vqrlib_core::{Receiver, Scheme};

thread_local! {
    static RX: RefCell<Option<Receiver>> = const { RefCell::new(None) };
    static LAST_ERROR: RefCell<Option<CString>> = const { RefCell::new(None) };
}

fn set_err(msg: String) -> i32 {
    LAST_ERROR.with(|e| *e.borrow_mut() = CString::new(msg).ok());
    -1
}

/// (Re)create the receiver. `scheme_code`: 0 = fast, 1 = compat.
///
/// # Safety
/// `scheme_code` must be a valid [`Scheme`] code.
#[no_mangle]
pub unsafe extern "C" fn vqr_wasm_init(scheme_code: i32) -> i32 {
    let scheme = match scheme_code {
        0 => Scheme::Fast,
        1 => Scheme::Compat,
        other => return set_err(format!("unknown scheme code {other}")),
    };
    RX.with(|rx| {
        *rx.borrow_mut() = Some(Receiver::with_scheme(scheme));
    });
    LAST_ERROR.with(|e| *e.borrow_mut() = None);
    0
}

/// Allocate `len` zeroed bytes; returns a pointer JS can write into.
#[no_mangle]
pub extern "C" fn vqr_wasm_alloc(len: usize) -> *mut u8 {
    let mut v: Vec<u8> = vec![0; len];
    let p = v.as_mut_ptr();
    std::mem::forget(v);
    p
}

/// Free a buffer returned by [`vqr_wasm_alloc`].
///
/// # Safety
/// `ptr`/`len` must come from [`vqr_wasm_alloc`] with the same `len`.
#[no_mangle]
pub unsafe extern "C" fn vqr_wasm_free(ptr: *mut u8, len: usize) {
    if ptr.is_null() {
        return;
    }
    drop(Vec::from_raw_parts(ptr, 0, len));
}

/// Decode one grayscale frame. Returns 0 (nothing usable), 1 (accepted),
/// 2 (transfer complete) or a negative error code.
///
/// # Safety
/// `ptr` must point to `width * height` readable bytes.
#[no_mangle]
pub unsafe extern "C" fn vqr_wasm_push_gray(width: u32, height: u32, ptr: *const u8) -> i32 {
    if ptr.is_null() {
        return set_err("push_gray: null pointer".into());
    }
    let expected = width as usize * height as usize;
    let bytes = std::slice::from_raw_parts(ptr, expected);
    let result = RX.with(|rx| {
        let mut b = rx.borrow_mut();
        let rx = b.as_mut().ok_or("receiver not initialised (call vqr_wasm_init first)")?;
        rx.push_gray(width, height, bytes)
            .map_err(|e| format!("push_gray failed: {e}"))
    });
    match result {
        Ok(outcome) => outcome.to_code(),
        Err(msg) => set_err(msg),
    }
}

/// Reassembly progress, 0.0 ..= 1.0.
#[no_mangle]
pub extern "C" fn vqr_wasm_progress() -> f32 {
    RX.with(|rx| rx.borrow().as_ref().map_or(0.0, |r| r.progress()))
}

/// 1 once the transfer is complete.
#[no_mangle]
pub extern "C" fn vqr_wasm_is_complete() -> i32 {
    RX.with(|rx| rx.borrow().as_ref().is_some_and(|r| r.is_complete())) as i32
}

/// Pointer to the received payload (valid until the next init/reset).
#[no_mangle]
pub extern "C" fn vqr_wasm_data_ptr() -> *const u8 {
    RX.with(|rx| {
        rx.borrow()
            .as_ref()
            .and_then(|r| r.data())
            .map_or(ptr::null(), |d| d.as_ptr())
    })
}

/// Length of the received payload in bytes.
#[no_mangle]
pub extern "C" fn vqr_wasm_data_len() -> usize {
    RX.with(|rx| rx.borrow().as_ref().and_then(|r| r.data()).map_or(0, |d| d.len()))
}

/// Pointer to the sender-suggested filename (UTF-8, not NUL-terminated), or
/// null when the transfer carried none. Valid until the next init/reset.
#[no_mangle]
pub extern "C" fn vqr_wasm_filename_ptr() -> *const u8 {
    RX.with(|rx| {
        rx.borrow()
            .as_ref()
            .and_then(|r| r.filename())
            .map_or(ptr::null(), |s| s.as_ptr())
    })
}

/// Length of the sender-suggested filename in bytes (0 when none).
#[no_mangle]
pub extern "C" fn vqr_wasm_filename_len() -> usize {
    RX.with(|rx| rx.borrow().as_ref().and_then(|r| r.filename()).map_or(0, |s| s.len()))
}

/// Drop the current receiver state (start a new scan).
#[no_mangle]
pub extern "C" fn vqr_wasm_reset() {
    RX.with(|rx| *rx.borrow_mut() = None);
    LAST_ERROR.with(|e| *e.borrow_mut() = None);
}

/// Last error message (NUL-terminated), or null. Safe to read from JS.
#[no_mangle]
pub extern "C" fn vqr_wasm_last_error() -> *const u8 {
    LAST_ERROR.with(|e| {
        e.borrow()
            .as_ref()
            .map_or(ptr::null(), |c| c.as_ptr() as *const u8)
    })
}