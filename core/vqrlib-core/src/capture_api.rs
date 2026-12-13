//! Frame sources and the shared capture contract.
//!
//! Lives in `vqrlib-core` so the FFI layer can speak the trait without depending
//! on any camera/screen library. The concrete implementations are in
//! `vqrlib-capture` (desktop only: webcam, screen, clipboard, file).

use crate::error::Result;

/// What kind of frame source a [`FrameSource`] wraps.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FrameSourceKind {
    Webcam,
    Screen,
    Clipboard,
    File,
}

impl FrameSourceKind {
    pub fn to_code(self) -> i32 {
        match self {
            FrameSourceKind::Webcam => 0,
            FrameSourceKind::Screen => 1,
            FrameSourceKind::Clipboard => 2,
            FrameSourceKind::File => 3,
        }
    }

    pub fn from_code(code: i32) -> Option<Self> {
        match code {
            0 => Some(FrameSourceKind::Webcam),
            1 => Some(FrameSourceKind::Screen),
            2 => Some(FrameSourceKind::Clipboard),
            3 => Some(FrameSourceKind::File),
            _ => None,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            FrameSourceKind::Webcam => "webcam",
            FrameSourceKind::Screen => "screen",
            FrameSourceKind::Clipboard => "clipboard",
            FrameSourceKind::File => "file",
        }
    }
}

/// One captured image, already grayscale, ready for [`crate::Receiver::push_gray`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CapturedFrame {
    pub width: u32,
    pub height: u32,
    /// Row-major 8-bit luma, `width * height` bytes.
    pub bytes: Vec<u8>,
}

impl CapturedFrame {
    pub fn new(width: u32, height: u32, bytes: Vec<u8>) -> Result<Self> {
        let need = width as usize * height as usize;
        if bytes.len() < need {
            return Err(crate::Error::Capture(format!(
                "frame buffer too small: {}/{} bytes for {}x{}",
                bytes.len(),
                need,
                width,
                height
            )));
        }
        Ok(Self {
            width,
            height,
            bytes,
        })
    }
}

/// A blocking source of grayscale frames.
///
/// Implementations own whatever native handle they need (camera device, display
/// connection, clipboard, open file) and hand back luma buffers. `next_frame`
/// should block for at most a bounded time so the caller can poll it on a timer
/// and still shut down promptly.
///
/// Deliberately **not** `Send`: a Windows `HMONITOR` and a nokhwa camera backend
/// are raw handles that cannot cross a thread, so a source belongs to whichever
/// thread opened it. That matches the FFI contract — a handle is single-threaded.
/// If you need capture off the UI thread, open and consume the source on that
/// thread and send the resulting [`CapturedFrame`] (which *is* `Send`) onward.
pub trait FrameSource {
    /// Which kind of source this is.
    fn kind(&self) -> FrameSourceKind;

    /// Human-readable description ("Camera 0: Logitech C920", "Monitor 1", ...).
    fn description(&self) -> &str;

    /// Pulls the next frame. `Ok(None)` means "nothing new right now" — the caller
    /// should sleep briefly and try again.
    fn next_frame(&mut self) -> Result<Option<CapturedFrame>>;

    /// Releases the device. Idempotent.
    fn close(&mut self) -> Result<()>;
}
