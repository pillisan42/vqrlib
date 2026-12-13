//! Whole-monitor screen capture.
//!
//! Backed by `xcap`. Each poll grabs one monitor and hands back luma. This is the
//! "point the receiver at a window without a camera" mode — and, usefully, the way
//! to test a transfer between two windows on one machine.

use vqrlib_core::{downscale_gray, CapturedFrame, Error, FrameSource, FrameSourceKind, Result};

/// Grabs frames from a single monitor.
///
/// The monitor is held by **index**, not just by the `xcap::Monitor` value, so a
/// capture failure can re-resolve the monitor instead of leaving the source
/// permanently broken. On Windows an `HMONITOR` / display-DC can go stale when
/// the display topology changes (mode switch, RDP reconnect, a display sleeping,
/// or — as observed under a Flutter worker isolate — after an extended capture
/// session), and the error surfaces as `ERROR_INVALID_HANDLE (0x80070006)`.
/// Re-enumerating is cheap and recovers without the caller doing anything.
pub struct ScreenSource {
    monitor: xcap::Monitor,
    /// `None` means "primary monitor", which is re-resolved on refresh too.
    index: Option<usize>,
    description: String,
    refreshes: u32,
}

/// How many consecutive failures we tolerate before giving up.
const MAX_REFRESH_RETRIES: u32 = 3;

impl ScreenSource {
    /// Opens a monitor by index (`"0"`, `"1"`, ...), or the primary monitor when
    /// `arg` is `None` or unparseable.
    pub fn open(arg: Option<&str>) -> Result<Self> {
        let monitors =
            xcap::Monitor::all().map_err(|e| Error::Capture(format!("cannot list monitors: {e}")))?;
        if monitors.is_empty() {
            return Err(Error::Capture("no monitors found".into()));
        }

        let monitor = match arg.and_then(|s| s.trim().parse::<usize>().ok()) {
            Some(i) => monitors.into_iter().nth(i).ok_or_else(|| {
                Error::Capture(format!("monitor index {i} out of range"))
            })?,
            None => monitors
                .iter()
                .find(|m| m.is_primary())
                .cloned()
                .or_else(|| monitors.into_iter().next())
                .ok_or_else(|| Error::Capture("no monitor available".into()))?,
        };

        let description = format!(
            "screen: {} ({}x{} @ {:.1}x)",
            monitor.name(),
            monitor.width(),
            monitor.height(),
            monitor.scale_factor()
        );
        let index = arg.and_then(|s| s.trim().parse::<usize>().ok());
        Ok(Self {
            monitor,
            index,
            description,
            refreshes: 0,
        })
    }

    /// Re-enumerates monitors and rebinds to the same index (or the primary).
    ///
    /// Returns an error only if the monitor genuinely disappeared.
    fn refresh(&mut self) -> Result<()> {
        let monitors = xcap::Monitor::all()
            .map_err(|e| Error::Capture(format!("cannot re-list monitors: {e}")))?;
        if monitors.is_empty() {
            return Err(Error::Capture("no monitors available after refresh".into()));
        }
        self.monitor = match self.index {
            Some(i) => monitors.into_iter().nth(i).ok_or_else(|| {
                Error::Capture(format!("monitor index {} no longer present", i))
            })?,
            None => monitors
                .iter()
                .find(|m| m.is_primary())
                .cloned()
                .or_else(|| monitors.into_iter().next())
                .ok_or_else(|| Error::Capture("no monitor available after refresh".into()))?,
        };
        self.refreshes += 1;
        Ok(())
    }

    /// Number of times this source has had to re-resolve its monitor. A useful
    /// diagnostic: a high count means the display keeps invalidating the handle.
    pub fn refresh_count(&self) -> u32 {
        self.refreshes
    }

    /// Lists available monitors as `"index: name (WxH)"`.
    pub fn list() -> Result<Vec<String>> {
        let monitors =
            xcap::Monitor::all().map_err(|e| Error::Capture(format!("cannot list monitors: {e}")))?;
        Ok(monitors
            .iter()
            .enumerate()
            .map(|(i, m)| {
                format!(
                    "{}: {} ({}x{}){}",
                    i,
                    m.name(),
                    m.width(),
                    m.height(),
                    if m.is_primary() { " [primary]" } else { "" }
                )
            })
            .collect())
    }
}

impl FrameSource for ScreenSource {
    fn kind(&self) -> FrameSourceKind {
        FrameSourceKind::Screen
    }

    fn description(&self) -> &str {
        &self.description
    }

    fn next_frame(&mut self) -> Result<Option<CapturedFrame>> {
        // A stale handle is recoverable: retry after re-resolving the monitor
        // rather than propagating a permanent failure to the caller.
        let mut attempts = 0;
        let rgba = loop {
            match self.monitor.capture_image() {
                Ok(img) => break img,
                Err(e) => {
                    attempts += 1;
                    if attempts > MAX_REFRESH_RETRIES {
                        return Err(Error::Capture(format!(
                            "screen capture failed after {MAX_REFRESH_RETRIES} monitor refreshes: {e}"
                        )));
                    }
                    self.refresh()?;
                }
            }
        };
        let (w, h) = (rgba.width(), rgba.height());
        let gray = crate::rgba_to_gray(rgba.as_raw(), w as usize, h as usize);
        // A 4K grab is ~8 MB and scanning is O(pixels); cap it.
        const MAX_W: u32 = 1600;
        let (fw, fh, fbytes) = if w > MAX_W {
            downscale_gray(&gray, w, h, MAX_W)
        } else {
            (w, h, gray)
        };
        Ok(Some(CapturedFrame::new(fw, fh, fbytes)?))
    }

    fn close(&mut self) -> Result<()> {
        Ok(())
    }
}
