//! Desktop frame sources for vqrlib's receive mode.
//!
//! Every source produces 8-bit grayscale frames that can be pushed straight into
//! [`vqrlib_core::Receiver::push_gray`]. Which sources exist depends on the
//! feature flags — all four are on by default:
//!
//! | Feature | Source | Backed by |
//! |---|---|---|
//! | `webcam` | live camera | `nokhwa` |
//! | `screen` | whole-monitor grab | `xcap` |
//! | `clipboard` | image pasted into the clipboard | `arboard` |
//! | `file` | GIF / PNG / JPEG / image sequence | `image` |
//!
//! ```no_run
//! use vqrlib_capture::{open, FrameSource};
//!
//! let mut src = open(1, None, 0, 0)?; // 1 = screen, primary monitor
//! while let Some(frame) = src.next_frame()? {
//!     // receiver.push_gray(frame.width, frame.height, &frame.bytes)?;
//! }
//! # Ok::<(), vqrlib_core::Error>(())
//! ```

use vqrlib_core::{Error, Result};

// Re-exported so callers (and the crate docs) can name the trait and frame
// type without depending on vqrlib-core directly.
pub use vqrlib_core::{CapturedFrame, FrameSource, FrameSourceKind};

#[cfg(feature = "webcam")]
pub mod webcam;
#[cfg(feature = "screen")]
pub mod screen;
#[cfg(feature = "clipboard")]
pub mod clipboard;
#[cfg(feature = "file")]
pub mod file;

/// The open, type-erased frame source returned by [`open`].
///
/// A thin wrapper so the FFI layer has one concrete type to box and unbox while
/// still calling through the [`FrameSource`] trait.
pub struct CaptureHandle {
    inner: Box<dyn FrameSource>,
}

impl CaptureHandle {
    /// Wraps any [`FrameSource`].
    pub fn new(src: impl FrameSource + 'static) -> Self {
        Self {
            inner: Box::new(src),
        }
    }
}

impl FrameSource for CaptureHandle {
    fn kind(&self) -> FrameSourceKind {
        self.inner.kind()
    }
    fn description(&self) -> &str {
        self.inner.description()
    }
    fn next_frame(&mut self) -> Result<Option<CapturedFrame>> {
        self.inner.next_frame()
    }
    fn close(&mut self) -> Result<()> {
        self.inner.close()
    }
}

/// Opens a frame source by the same numeric `kind` the FFI and JNI use.
///
/// * `0` — webcam. `arg` is a device index as a decimal string, or `None` for the default.
/// * `1` — screen. `arg` is a monitor index, or `None` for the primary monitor.
/// * `2` — clipboard. `arg` is ignored.
/// * `3` — file. `arg` is a path to a GIF or an image (or a directory of images).
///
/// `width`/`height` of `0` mean "whatever the source prefers".
pub fn open(kind: i32, arg: Option<&str>, width: u32, height: u32) -> Result<CaptureHandle> {
    let src = match FrameSourceKind::from_code(kind) {
        Some(FrameSourceKind::Webcam) => {
            #[cfg(feature = "webcam")]
            {
                CaptureHandle::new(webcam::WebcamSource::open(arg, width, height)?)
            }
            #[cfg(not(feature = "webcam"))]
            {
                return Err(Error::Capture(
                    "webcam support is not compiled in (feature \"webcam\")".into(),
                ));
            }
        }
        Some(FrameSourceKind::Screen) => {
            #[cfg(feature = "screen")]
            {
                CaptureHandle::new(screen::ScreenSource::open(arg)?)
            }
            #[cfg(not(feature = "screen"))]
            {
                return Err(Error::Capture(
                    "screen support is not compiled in (feature \"screen\")".into(),
                ));
            }
        }
        Some(FrameSourceKind::Clipboard) => {
            #[cfg(feature = "clipboard")]
            {
                CaptureHandle::new(clipboard::ClipboardSource::open()?)
            }
            #[cfg(not(feature = "clipboard"))]
            {
                return Err(Error::Capture(
                    "clipboard support is not compiled in (feature \"clipboard\")".into(),
                ));
            }
        }
        Some(FrameSourceKind::File) => {
            #[cfg(feature = "file")]
            {
                CaptureHandle::new(file::FileSource::open(arg.ok_or_else(|| {
                    Error::Capture("file source requires a path argument".into())
                })?)?)
            }
            #[cfg(not(feature = "file"))]
            {
                return Err(Error::Capture(
                    "file source support is not compiled in (feature \"file\")".into(),
                ));
            }
        }
        None => {
            return Err(Error::Capture(format!(
                "unknown capture kind {kind} (0=webcam 1=screen 2=clipboard 3=file)"
            )))
        }
    };
    Ok(CaptureHandle::new(src))
}

/// Lists available webcam identifiers, one per line.
///
/// Returns an empty list when the `webcam` feature is off or nothing is attached.
pub fn list_cameras() -> Result<Vec<String>> {
    #[cfg(feature = "webcam")]
    {
        webcam::list_cameras()
    }
    #[cfg(not(feature = "webcam"))]
    {
        Ok(Vec::new())
    }
}

/// Converts RGBA bytes to 8-bit luma using BT.601 integer weights.
pub(crate) fn rgba_to_gray(rgba: &[u8], width: usize, height: usize) -> Vec<u8> {
    let n = width * height;
    let mut gray = vec![0u8; n];
    for (i, out) in gray.iter_mut().enumerate().take(n) {
        let b = i * 4;
        let r = rgba[b] as u32;
        let g = rgba[b + 1] as u32;
        let bl = rgba[b + 2] as u32;
        *out = ((r * 77 + g * 150 + bl * 29 + 128) >> 8) as u8;
    }
    gray
}
