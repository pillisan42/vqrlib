//! System clipboard image source.
//!
//! The "someone handed me a screenshot" mode: press PrintScreen or paste an image
//! and the receiver picks it up on the next poll. Reports a frame only when the
//! clipboard image actually changes, so polling it in a tight loop is cheap and
//! never re-feeds the same pixels.

use vqrlib_core::{CapturedFrame, Error, FrameSource, FrameSourceKind, Result};

/// Polls the system clipboard for a new image.
pub struct ClipboardSource {
    clipboard: arboard::Clipboard,
    last_hash: u64,
    description: String,
}

impl ClipboardSource {
    /// Connects to the system clipboard.
    pub fn open() -> Result<Self> {
        let clipboard = arboard::Clipboard::new()
            .map_err(|e| Error::Capture(format!("cannot open clipboard: {e}")))?;
        Ok(Self {
            clipboard,
            last_hash: 0,
            description: "clipboard: system clipboard images".to_string(),
        })
    }

    /// Forces the next poll to re-report the current image even if unchanged.
    pub fn forget(&mut self) {
        self.last_hash = 0;
    }
}

impl FrameSource for ClipboardSource {
    fn kind(&self) -> FrameSourceKind {
        FrameSourceKind::Clipboard
    }

    fn description(&self) -> &str {
        &self.description
    }

    fn next_frame(&mut self) -> Result<Option<CapturedFrame>> {
        // Any clipboard failure means "no image right now" -- empty, text-only, or
        // a transient lock held by another process. None of them are worth
        // surfacing as an error to a polling receiver.
        let img = match self.clipboard.get_image() {
            Ok(i) => i,
            Err(_) => return Ok(None),
        };
        if img.width == 0 || img.height == 0 {
            return Ok(None);
        }
        let bytes = img.bytes.into_owned();
        let hash = fnv1a(&bytes);
        if hash == self.last_hash {
            return Ok(None);
        }
        self.last_hash = hash;
        let gray = crate::rgba_to_gray(&bytes, img.width, img.height);
        Ok(Some(CapturedFrame::new(
            img.width as u32,
            img.height as u32,
            gray,
        )?))
    }

    fn close(&mut self) -> Result<()> {
        Ok(())
    }
}

/// FNV-1a over the image bytes — cheap enough to run on every poll and good enough
/// to tell two screenshots apart.
fn fnv1a(bytes: &[u8]) -> u64 {
    let mut h: u64 = 0xcbf2_9ce4_8422_2325;
    for &b in bytes {
        h ^= b as u64;
        h = h.wrapping_mul(0x0000_0100_0000_01b3);
    }
    h
}
