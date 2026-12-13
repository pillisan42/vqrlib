//! Plays frames out of a GIF, a still image, or a directory of images.
//!
//! The offline path: no camera, no screen. Handy for demos, CI, and for moving a
//! transfer across a machine that has no capture hardware at all.

use std::collections::VecDeque;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use vqrlib_core::{downscale_gray, CapturedFrame, Error, FrameSource, FrameSourceKind, Result};

const IMAGE_EXTS: &[&str] = &["png", "jpg", "jpeg", "gif", "bmp", "webp"];

/// A frame source backed by files on disk.
///
/// * A `.gif` is expanded into all of its frames.
/// * A still image yields that one frame.
/// * A directory yields every image inside it, sorted by file name.
///
/// Playback loops by default so a receiver that missed frames can catch up, and a
/// minimum inter-frame interval keeps the stream watchable rather than instant.
pub struct FileSource {
    frames: VecDeque<CapturedFrame>,
    description: String,
    cursor: usize,
    loop_playback: bool,
    min_interval: Duration,
    last_emit: Option<Instant>,
    exhausted_once: bool,
}

impl FileSource {
    /// Opens `path` with looping playback at 12 fps.
    pub fn open(path: &str) -> Result<Self> {
        Self::open_with(path, true, 12)
    }

    /// Full control over playback.
    pub fn open_with(path: &str, loop_playback: bool, fps: u32) -> Result<Self> {
        let p = Path::new(path);
        let frames = if p.is_dir() {
            load_directory(p)?
        } else {
            load_image_file(p)?
        };
        if frames.is_empty() {
            return Err(Error::Capture(format!("no readable frames in {path}")));
        }
        let description = format!("file: {path} ({} frames)", frames.len());
        Ok(Self {
            frames: VecDeque::from(frames),
            description,
            cursor: 0,
            loop_playback,
            min_interval: Duration::from_millis((1000 / fps.max(1)) as u64),
            last_emit: None,
            exhausted_once: false,
        })
    }

    /// Number of frames loaded.
    pub fn len(&self) -> usize {
        self.frames.len()
    }

    /// True when no frames were loaded (should not happen; `open` rejects it).
    pub fn is_empty(&self) -> bool {
        self.frames.is_empty()
    }

    /// Restarts playback from the first frame.
    pub fn restart(&mut self) {
        self.cursor = 0;
        self.last_emit = None;
        self.exhausted_once = false;
    }
}

impl FrameSource for FileSource {
    fn kind(&self) -> FrameSourceKind {
        FrameSourceKind::File
    }

    fn description(&self) -> &str {
        &self.description
    }

    fn next_frame(&mut self) -> Result<Option<CapturedFrame>> {
        if self.frames.is_empty() {
            return Ok(None);
        }
        if let Some(t) = self.last_emit {
            if t.elapsed() < self.min_interval {
                return Ok(None); // caller polls again shortly
            }
        }
        if self.cursor >= self.frames.len() {
            if !self.loop_playback {
                self.exhausted_once = true;
                return Ok(None);
            }
            self.cursor = 0;
        }
        let frame = self.frames[self.cursor].clone();
        self.cursor += 1;
        self.last_emit = Some(Instant::now());
        Ok(Some(frame))
    }

    fn close(&mut self) -> Result<()> {
        self.frames.clear();
        Ok(())
    }
}

fn load_image_file(path: &Path) -> Result<Vec<CapturedFrame>> {
    let bytes = std::fs::read(path).map_err(|e| Error::Capture(format!("cannot read {path:?}: {e}")))?;

    if image::guess_format(&bytes)
        .map(|f| f == image::ImageFormat::Gif)
        .unwrap_or(false)
    {
        let frames = txqr::qr::read_frames(path)
            .map_err(|e| Error::Capture(format!("cannot decode GIF {path:?}: {e}")))?;
        return Ok(frames
            .into_iter()
            .map(|f| {
                let (g, w, h) = txqr::qr::to_grayscale(&f);
                cap_frame(w, h, g)
            })
            .collect::<Result<Vec<_>>>()?);
    }

    let img = image::load_from_memory(&bytes)
        .map_err(|e| Error::Capture(format!("cannot decode {path:?}: {e}")))?;
    let luma = img.to_luma8();
    Ok(vec![cap_frame(luma.width(), luma.height(), luma.into_raw())?])
}

fn load_directory(dir: &Path) -> Result<Vec<CapturedFrame>> {
    let mut files: Vec<PathBuf> = std::fs::read_dir(dir)
        .map_err(|e| Error::Capture(format!("cannot read directory {dir:?}: {e}")))?
        .filter_map(|e| e.ok().map(|e| e.path()))
        .filter(|p| {
            p.is_file()
                && p.extension()
                    .and_then(|e| e.to_str())
                    .map(|e| IMAGE_EXTS.contains(&e.to_ascii_lowercase().as_str()))
                    .unwrap_or(false)
        })
        .collect();
    files.sort();
    if files.is_empty() {
        return Err(Error::Capture(format!(
            "no image files ({}) found in {dir:?}",
            IMAGE_EXTS.join(", ")
        )));
    }
    let mut out = Vec::with_capacity(files.len());
    for f in files {
        out.extend(load_image_file(&f)?);
    }
    Ok(out)
}

/// Caps a captured frame so a 4K screen grab does not make every scan expensive.
fn cap_frame(width: u32, height: u32, gray: Vec<u8>) -> Result<CapturedFrame> {
    const MAX_W: u32 = 1600;
    if width > MAX_W {
        let (w, h, small) = downscale_gray(&gray, width, height, MAX_W);
        CapturedFrame::new(w, h, small)
    } else {
        CapturedFrame::new(width, height, gray)
    }
}
