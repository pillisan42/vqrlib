//! Live webcam capture via `nokhwa`.
//!
//! MSMF on Windows, AVFoundation on macOS, V4L2 on Linux. Frames are decoded to
//! RGB and reduced to luma, because that is exactly what the QR scanner wants.
//!
//! NOTE: `nokhwa` does not target Android. On Android the camera lives in
//! Kotlin/Dart and grayscale frames are pushed in with
//! [`vqrlib_core::Receiver::push_gray`].

use vqrlib_core::{downscale_gray, CapturedFrame, Error, FrameSource, FrameSourceKind, Result};

use nokhwa::pixel_format::RgbFormat;
use nokhwa::utils::{
    ApiBackend, CameraIndex, RequestedFormat, RequestedFormatType, Resolution,
};
use nokhwa::Camera;

/// A live camera frame source.
pub struct WebcamSource {
    camera: Camera,
    description: String,
    width: u32,
    height: u32,
    closed: bool,
}

impl WebcamSource {
    /// Opens a camera.
    ///
    /// `arg` is a decimal device index (`"0"`, `"1"`) or `None` for the first
    /// camera found. `width`/`height` of `0` ask the camera for its best match.
    pub fn open(arg: Option<&str>, width: u32, height: u32) -> Result<Self> {
        let index = match arg.map(|s| s.trim()).filter(|s| !s.is_empty()) {
            Some(s) => match s.parse::<u32>() {
                Ok(i) => CameraIndex::Index(i),
                Err(_) => CameraIndex::String(s.to_string()),
            },
            None => CameraIndex::Index(0),
        };

        let (req_w, req_h) = if width > 0 && height > 0 {
            (width, height)
        } else {
            (640, 480)
        };

        let format = RequestedFormat::new::<RgbFormat>(RequestedFormatType::HighestResolution(
            Resolution::new(req_w, req_h),
        ));

        let mut camera = Camera::new(index.clone(), format)
            .map_err(|e| Error::Capture(format!("cannot open camera {index:?}: {e}")))?;

        camera
            .open_stream()
            .map_err(|e| Error::Capture(format!("cannot start camera stream: {e}")))?;

        let res = camera.resolution();
        let description = format!(
            "webcam: {} ({}x{} @ {}fps)",
            camera.info().human_name(),
            res.width(),
            res.height(),
            camera.frame_rate()
        );

        Ok(Self {
            camera,
            description,
            width: res.width(),
            height: res.height(),
            closed: false,
        })
    }
}

impl WebcamSource {
    /// Resolution the camera stream was negotiated at.
    pub fn resolution(&self) -> (u32, u32) {
        (self.width, self.height)
    }
}

impl FrameSource for WebcamSource {
    fn kind(&self) -> FrameSourceKind {
        FrameSourceKind::Webcam
    }

    fn description(&self) -> &str {
        &self.description
    }

    fn next_frame(&mut self) -> Result<Option<CapturedFrame>> {
        if self.closed {
            return Ok(None);
        }
        let buffer = match self.camera.frame() {
            Ok(b) => b,
            Err(e) => {
                return Err(Error::Capture(format!("camera frame failed: {e}")));
            }
        };
        let res = buffer.resolution();
        let w = res.width();
        let h = res.height();

        // The stream was negotiated for RGB, so the buffer is already RGB24.
        let rgb = buffer.buffer();
        let expected = (w as usize) * (h as usize) * 3;
        if rgb.len() < expected {
            return Err(Error::Capture(format!(
                "camera returned {} bytes for a {w}x{h} RGB frame",
                rgb.len()
            )));
        }

        let gray = rgb_to_gray(rgb, w as usize, h as usize);
        const MAX_W: u32 = 1280;
        let (fw, fh, fbytes) = if w > MAX_W {
            downscale_gray(&gray, w, h, MAX_W)
        } else {
            (w, h, gray)
        };
        Ok(Some(CapturedFrame::new(fw, fh, fbytes)?))
    }

    fn close(&mut self) -> Result<()> {
        self.closed = true;
        Ok(())
    }
}

/// BT.601 luma from RGB24.
fn rgb_to_gray(rgb: &[u8], width: usize, height: usize) -> Vec<u8> {
    let n = width * height;
    let mut gray = vec![0u8; n];
    for (i, out) in gray.iter_mut().enumerate().take(n) {
        let b = i * 3;
        let r = rgb[b] as u32;
        let g = rgb[b + 1] as u32;
        let bl = rgb[b + 2] as u32;
        *out = ((r * 77 + g * 150 + bl * 29 + 128) >> 8) as u8;
    }
    gray
}

/// Lists available cameras as `"index: name [backend]"`.
pub fn list_cameras() -> Result<Vec<String>> {
    let backend = ApiBackend::Auto;
    let cams = nokhwa::query(backend)
        .map_err(|e| Error::Capture(format!("cannot enumerate cameras: {e}")))?;
    Ok(cams
        .iter()
        .enumerate()
        .map(|(i, c)| format!("{}: {}", i, c.human_name()))
        .collect())
}
