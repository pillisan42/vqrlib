//! The sending half: payload in, animated QR frames out.

use crate::config::EncodeConfig;
use crate::error::{Error, Result};
use crate::render::{render_matrix_gray, render_matrix_rgba, rendered_edge, to_png, RenderedImage};

/// A fully prepared transfer.
///
/// `Sender` does all of its work up front — chunking, fountain encoding and QR
/// matrix generation — so that displaying frame *i* is a cheap lookup rather than
/// a stall in the animation timer. Call [`Sender::frame_count`] to learn how many
/// QR codes there are, then loop over them at [`EncodeConfig::fps`] until the
/// receiver confirms completion (or until you decide to stop).
///
/// ```
/// use vqrlib_core::{EncodeConfig, Sender};
///
/// let sender = Sender::new(b"hello world".to_vec(), EncodeConfig::default())?;
/// for i in 0..sender.frame_count() {
///     let wire = sender.wire_frame(i)?;   // protocol bytes: "blockCode/chunkLen/total|payload"
///     let img  = sender.render_rgba(i)?; // what you actually paint on screen
///     let _ = (wire, img);
/// }
/// # Ok::<(), vqrlib_core::Error>(())
/// ```
#[derive(Debug, Clone)]
pub struct Sender {
    config: EncodeConfig,
    /// Protocol frames, one per QR code.
    wire: Vec<Vec<u8>>,
    /// QR module matrices, index-aligned with `wire`.
    matrices: Vec<Vec<Vec<bool>>>,
    /// Original payload size, before any compression.
    payload_len: usize,
    /// Bytes actually carried by the frames, after compression.
    wire_payload_len: usize,
}

impl Sender {
    /// Encodes `data` into a looping sequence of QR frames.
    ///
    /// When [`EncodeConfig::brotli`] or [`EncodeConfig::filename`] is set the
    /// payload is wrapped in a vqrlib envelope first (see [`crate::envelope`]);
    /// matching receivers unwrap it automatically and expose the filename via
    /// [`crate::Receiver::filename`].
    pub fn new(data: Vec<u8>, config: EncodeConfig) -> Result<Self> {
        config.validate()?;

        // Original payload size, before any envelope or compression — this is
        // what callers think of as "the file size".
        let payload_len = data.len();

        // Opt-in envelope: brotli compression and/or a suggested filename.
        let framed = if crate::envelope::needs_envelope(config.brotli, config.filename.as_deref()) {
            crate::envelope::wrap(&data, config.brotli, config.filename.as_deref())
        } else {
            data
        };

        let encoder = txqr::Encoder::new(config.chunk_len, config.scheme.to_txqr(), f64::from(config.redundancy))
            .compressed(config.compressed);

        let (wire, wire_payload_len) = encoder.encode_with_len(&framed)?;
        if wire.is_empty() {
            return Err(Error::Config("payload produced no frames".into()));
        }

        let ec = config.error_correction.to_txqr();
        let matrices = wire
            .iter()
            .map(|frame| txqr::qr::encode(frame, ec).map_err(Error::from))
            .collect::<Result<Vec<_>>>()?;

        Ok(Self {
            config,
            wire,
            matrices,
            payload_len,
            wire_payload_len,
        })
    }

    /// The config this transfer was built with.
    pub fn config(&self) -> &EncodeConfig {
        &self.config
    }

    /// Number of QR frames in the animation.
    pub fn frame_count(&self) -> usize {
        self.wire.len()
    }

    /// Original payload size in bytes.
    pub fn payload_len(&self) -> usize {
        self.payload_len
    }

    /// Bytes the frames carry after compression — the number that actually crosses
    /// the air gap.
    pub fn wire_payload_len(&self) -> usize {
        self.wire_payload_len
    }

    /// Wall-clock seconds for one full loop of the animation.
    pub fn loop_duration_secs(&self) -> f32 {
        self.frame_count() as f32 / self.config.fps.max(1) as f32
    }

    /// The protocol bytes for frame `i`.
    pub fn wire_frame(&self, index: usize) -> Result<&[u8]> {
        self.wire
            .get(index)
            .map(Vec::as_slice)
            .ok_or(Error::IndexOutOfRange {
                index: index as i64,
                len: self.wire.len() as i64,
            })
    }

    /// The QR module matrix for frame `i` (`true` = dark module).
    pub fn matrix(&self, index: usize) -> Result<&[Vec<bool>]> {
        self.matrices
            .get(index)
            .map(Vec::as_slice)
            .ok_or(Error::IndexOutOfRange {
                index: index as i64,
                len: self.matrices.len() as i64,
            })
    }

    /// RGBA8888 render of frame `i`, using the config's `scale` and `quiet_zone`.
    pub fn render_rgba(&self, index: usize) -> Result<RenderedImage> {
        render_matrix_rgba(self.matrix(index)?, self.config.scale, self.config.quiet_zone)
    }

    /// Grayscale render of frame `i` — the same layout the receiver scans.
    pub fn render_gray(&self, index: usize) -> Result<RenderedImage> {
        render_matrix_gray(self.matrix(index)?, self.config.scale, self.config.quiet_zone)
    }

    /// PNG bytes for frame `i`.
    pub fn render_png(&self, index: usize) -> Result<Vec<u8>> {
        to_png(&self.render_rgba(index)?)
    }

    /// Widest QR matrix in the transfer — QR versions differ when frame payloads differ.
    fn max_modules(&self) -> u32 {
        self.matrices.iter().map(|m| m.len() as u32).max().unwrap_or(0)
    }

    /// The whole transfer as one looping animated GIF, in memory.
    ///
    /// Useful for tests, CI, and "send by file" flows where no camera is involved.
    /// Goes through `QrGifBuilder::from_matrices` so the QR matrices computed here
    /// are reused rather than re-encoded.
    pub fn gif_bytes(&self) -> Result<Vec<u8>> {
        let delay_centiseconds = (100u32 / self.config.fps.max(1)).clamp(2, u16::MAX as u32) as u16;
        let gif = txqr::QrGifBuilder::from_matrices(self.matrices.clone())
            .quiet_zone(self.config.quiet_zone)
            .size(rendered_edge(
                self.max_modules(),
                self.config.quiet_zone,
                self.config.scale,
            ))
            .delay_centiseconds(delay_centiseconds)
            .build()?;
        Ok(gif.bytes)
    }

    /// Writes the animated GIF to `path`.
    pub fn save_gif(&self, path: &std::path::Path) -> Result<()> {
        std::fs::write(path, self.gif_bytes()?).map_err(|e| Error::Image(e.to_string()))
    }
}
