//! The receiving half: scan frames whenever you can catch them.

use crate::config::{DecodeConfig, Scheme};
use crate::error::{Error, Result};

/// What happened when a frame was offered to the [`Receiver`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PushOutcome {
    /// Nothing usable came out of this input: no QR code in the image, or a QR code
    /// belonging to something other than a vqrlib transfer. Normal for most camera
    /// frames — keep pushing.
    Skipped,
    /// A frame was read and ingested, but the transfer is not finished yet.
    Accepted,
    /// The transfer just completed. The payload is available via [`Receiver::data`].
    Complete,
}

impl PushOutcome {
    /// `true` for [`PushOutcome::Complete`].
    pub fn is_complete(&self) -> bool {
        matches!(self, PushOutcome::Complete)
    }

    /// Numeric code for the FFI boundary: `0` nothing usable, `1` accepted, `2` complete.
    pub fn to_code(self) -> i32 {
        match self {
            PushOutcome::Skipped => 0,
            PushOutcome::Accepted => 1,
            PushOutcome::Complete => 2,
        }
    }
}

/// Scans an 8-bit grayscale image and returns the raw wire frames of every
/// QR code detected AND decoded in it (up to `max_codes`).
///
/// This is the detection half of [`Receiver::push_gray_multi`], extracted as
/// a PURE function of the input image: it touches no decoder state, so it can
/// be executed in parallel across frames (one call per camera frame in a
/// pool of workers / isolates) and the resulting wire frames fed sequentially
/// into a single receiver via [`Receiver::push_wire_frame`]. Fountain
/// ingestion is order-agnostic, so frames scanned out of order still count.
///
/// `bytes` is row-major, `width * height` bytes. The caller must validate the
/// buffer length; a short buffer is contained as a panic (see `Err`).
///
/// `Err` carries the panic message when the underlying scanner panicked on
/// this image — rqrr is not panic-free on adversarial real-world frames, and
/// a panic here is a per-image event, not a session failure.
pub fn scan_gray_multi(
    width: u32,
    height: u32,
    bytes: &[u8],
    max_codes: usize,
) -> std::result::Result<Vec<Vec<u8>>, String> {
    let max_codes = max_codes.max(1);
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let mut image = rqrr::PreparedImage::prepare_from_greyscale(
            width as usize,
            height as usize,
            |x, y| bytes[y * width as usize + x],
        );
        let mut payloads = Vec::new();
        for grid in image.detect_grids().into_iter().take(max_codes) {
            // decode_to writes the raw data bytes; `decode` would go
            // through String::from_utf8 and reject binary payloads (Fast
            // frames carry arbitrary bytes).
            let mut content = Vec::new();
            if grid.decode_to(&mut content).is_ok() && !content.is_empty() {
                payloads.push(content);
            }
        }
        payloads
    }))
    .map_err(|e| {
        e.downcast_ref::<String>()
            .cloned()
            .or_else(|| e.downcast_ref::<&str>().map(|s| s.to_string()))
            .unwrap_or_else(|| "<non-string panic payload>".to_string())
    })
}

/// Splits an 8-bit grayscale image into a `cols` x `rows` grid at the
/// midlines and scans every cell with [`scan_gray_multi`] (`max_per_cell`
/// codes each), returning the union of all wire frames found.
///
/// This is the layout-aware sibling of [`scan_gray_multi`]: multi-channel
/// senders that lay codes out in a grid (2x2 for four channels) defeat
/// rqrr's whole-image multi-code detector (it decodes ~1 of 4 two-row
/// codes), while scanning each cell as a single-code image decodes them
/// all — verified for dashed-separated grids with split misalignment up
/// to ~±40 px (about 4% of the frame). Cells are scanned independently, so
/// one cell's scanner panic never loses the others.
///
/// `bytes` is row-major, `width * height` bytes (caller validates the
/// length; a short buffer is contained as a panic per cell).
pub fn scan_gray_grid(
    width: u32,
    height: u32,
    bytes: &[u8],
    cols: usize,
    rows: usize,
    max_per_cell: usize,
) -> Vec<Vec<u8>> {
    let cols = cols.max(1);
    let rows = rows.max(1);
    let w = width as usize;
    let h = height as usize;
    if w == 0 || h == 0 || bytes.len() < w * h {
        return Vec::new();
    }
    // Cell boundaries at the midlines (integer split; the outer cells
    // absorb the remainder pixel).
    let xs: Vec<usize> = (0..=cols).map(|i| w * i / cols).collect();
    let ys: Vec<usize> = (0..=rows).map(|i| h * i / rows).collect();
    let mut out = Vec::new();
    for cy in 0..rows {
        for cx in 0..cols {
            let x0 = xs[cx];
            let x1 = xs[cx + 1];
            let y0 = ys[cy];
            let y1 = ys[cy + 1];
            let cw = x1 - x0;
            let ch = y1 - y0;
            if cw == 0 || ch == 0 {
                continue;
            }
            // Copy the cell out (the scan closure indexes row-major).
            let mut cell = vec![255u8; cw * ch];
            for y in 0..ch {
                let src = (y0 + y) * w + x0;
                cell[y * cw..(y + 1) * cw].copy_from_slice(&bytes[src..src + cw]);
            }
            // Per-cell containment: a scanner panic on one cell skips that
            // cell only.
            if let Ok(payloads) = scan_gray_multi(cw as u32, ch as u32, &cell, max_per_cell) {
                out.extend(payloads);
            }
        }
    }
    out
}

/// Rebuilds a payload from QR frames caught in any order, with losses.
///
/// Feed it whatever your camera, screen grab, clipboard or file happens to produce.
/// Duplicate frames are ignored, out-of-order frames are fine, and frames from a
/// different transfer are rejected with [`Error::ParamsChanged`] rather than
/// silently corrupting the result.
///
/// ```
/// use vqrlib_core::{DecodeConfig, PushOutcome, Receiver, Sender, EncodeConfig};
///
/// let data = b"receive me".to_vec();
/// let sender = Sender::new(data.clone(), EncodeConfig::default())?;
///
/// let mut rx = Receiver::new(DecodeConfig::default());
/// let mut outcome = PushOutcome::Skipped;
/// for i in 0..sender.frame_count() {
///     outcome = rx.push_wire_frame(sender.wire_frame(i)?)?;
///     if outcome.is_complete() { break; }
/// }
/// assert_eq!(outcome, PushOutcome::Complete);
/// assert_eq!(rx.data().unwrap(), &data[..]);
/// # Ok::<(), vqrlib_core::Error>(())
/// ```
pub struct Receiver {
    decoder: txqr::Decoder,
    config: DecodeConfig,
    complete: bool,
    data: Option<Vec<u8>>,
    /// Filename suggested by the sender, when the transfer carried a vqrlib
    /// envelope with one. See [`Receiver::filename`].
    filename: Option<String>,
    /// Frames offered that yielded no QR code — a useful liveness signal for the UI.
    missed_frames: u64,
    /// Frames successfully read as QR codes.
    scanned_frames: u64,
    /// Frames rejected because they were not vqrlib frames at all.
    foreign_frames: u64,
    /// Frames where the QR scanner **panicked**. `rqrr` is not panic-free: some
    /// real-world camera frames (partial codes, extreme perspective, degenerate
    /// module detection) unwind inside its version / matrix handling. Caught here
    /// so one bad frame cannot kill a transfer or unwind through FFI into the
    /// Dart / JVM host. Counted separately from `missed_frames` because it is a
    /// different class of event worth surfacing.
    panic_frames: u64,
    /// Message from the most recent contained scanner panic, for diagnostics.
    last_panic: Option<String>,
    /// Payload bytes per wire frame, learned from the header of the first
    /// genuine vqrlib frame (`blockCode/chunkLen/total|payload`). `0` until
    /// then — UIs use it to turn frame rates into byte rates.
    chunk_len: usize,
}

impl Receiver {
    /// A receiver for the scheme in `config`.
    pub fn new(config: DecodeConfig) -> Self {
        Self {
            decoder: txqr::Decoder::new(config.scheme.to_txqr()),
            config,
            complete: false,
            data: None,
            filename: None,
            missed_frames: 0,
            scanned_frames: 0,
            foreign_frames: 0,
            panic_frames: 0,
            last_panic: None,
            chunk_len: 0,
        }
    }

    /// Shorthand for a receiver on a bare scheme.
    pub fn with_scheme(scheme: Scheme) -> Self {
        Self::new(DecodeConfig::new(scheme))
    }

    pub fn config(&self) -> &DecodeConfig {
        &self.config
    }

    /// Feeds raw protocol bytes (already extracted from a QR code).
    ///
    /// Bytes that are not a vqrlib frame are counted as foreign and reported as
    /// [`PushOutcome::Skipped`] rather than raised as an error -- a live camera
    /// points at all sorts of things.
    pub fn push_wire_frame(&mut self, frame: &[u8]) -> Result<PushOutcome> {
        // `txqr`'s decoder derives slice bounds from parameters read out of the
        // frame header itself. Hand it a frame written by the OTHER scheme -- a
        // COMPAT (Luby Transform) frame into a RaptorQ decoder, or vice versa --
        // and those parameters describe a layout the bytes do not have, so it
        // slices past the end and PANICS:
        //
        //     range end index 40 out of range for slice of length 28
        //
        // This is a caller misconfiguration, not a fatal condition, and it must
        // not unwind through FFI into Dart/JVM. Contain it as a foreign frame.
        let added = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            self.decoder.add_frame(frame)
        }));

        let added = match added {
            Ok(r) => r,
            Err(e) => {
                let msg = e
                    .downcast_ref::<String>()
                    .cloned()
                    .or_else(|| e.downcast_ref::<&str>().map(|s| s.to_string()))
                    .unwrap_or_else(|| "<non-string panic payload>".to_string());
                self.panic_frames += 1;
                self.foreign_frames += 1;
                self.last_panic = Some(msg.clone());
                // The panic happened part-way through a decoder update, so the
                // decoder's internal block map may be half-written. Rebuild it
                // from the configured scheme: any blocks ingested from the
                // wrong-schemed frames were useless anyway, and this stops the
                // receiver carrying corrupted state into later frames.
                self.decoder = txqr::Decoder::new(self.config.scheme.to_txqr());
                eprintln!(
                    "[vqrlib] contained decoder panic (scheme mismatch?) \u{2014} {msg}"
                );
                return Ok(PushOutcome::Skipped);
            }
        };

        match added {
            Ok(true) => {
                self.note_chunk_len(frame);
                self.complete = true;
                // Unwrap the optional vqrlib envelope (brotli + filename).
                // Legacy senders transmit a bare payload; that passes through
                // `envelope::unwrap` unchanged with no filename.
                match self.decoder.data() {
                    Some(raw) => match crate::envelope::unwrap(raw) {
                        Ok(unwrapped) => {
                            self.filename = unwrapped.filename;
                            self.data = Some(unwrapped.data);
                        }
                        // A corrupt envelope must not fail a completed transfer:
                        // surface the raw bytes instead.
                        Err(_) => {
                            self.filename = None;
                            self.data = Some(raw.to_vec());
                        }
                    },
                    None => {
                        self.filename = None;
                        self.data = None;
                    }
                }
                Ok(PushOutcome::Complete)
            }
            Ok(false) => {
                self.note_chunk_len(frame);
                Ok(PushOutcome::Accepted)
            }
            // A frame that is not a vqrlib frame at all: foreign, skip it.
            Err(txqr::Error::BadFrame) => {
                self.foreign_frames += 1;
                Ok(PushOutcome::Skipped)
            }
            // A frame whose header parsed but whose contents are not decodable --
            // "payload is not base64", a CRC mismatch on a misread QR, a payment
            // code that happens to start with digits and slashes. A live camera
            // points at all sorts of things, and one stray code must NOT kill a
            // transfer in progress. Count it as foreign and keep going.
            //
            // This is the difference between "this frame is junk" (tolerable) and
            // "the transfer you are in is the wrong one" (ParamsChanged, below).
            Err(txqr::Error::Integrity(_)) => {
                self.foreign_frames += 1;
                Ok(PushOutcome::Skipped)
            }
            // Genuinely two different vqrlib transfers mixed into one receiver.
            // That is a real misconfiguration and the caller should know.
            Err(other) => Err(Error::from(other)),
        }
    }

    /// Scans an 8-bit grayscale image for a QR code and, if found, feeds it.
    ///
    /// `bytes` is row-major, `width * height` bytes, one byte per pixel.
    pub fn push_gray(&mut self, width: u32, height: u32, bytes: &[u8]) -> Result<PushOutcome> {
        self.push_gray_multi(width, height, bytes, 1)
    }

    /// Scans an 8-bit grayscale image for up to `max_codes` QR codes and feeds
    /// every readable one into the transfer.
    ///
    /// Multi-channel senders flash the same (phase-shifted) animation on
    /// several QR codes at once, so one camera frame can contain any of
    /// them. Fountain decoding is order-agnostic, therefore ingesting every
    /// readable code in the frame strictly speeds the transfer up. Codes
    /// that are unreadable or foreign are skipped individually — one bad
    /// code never kills the rest of the frame.
    ///
    /// Returns the best outcome across all codes: [`PushOutcome::Complete`]
    /// as soon as any code completes the transfer (the remaining codes in
    /// that frame are then pointless), else [`PushOutcome::Accepted`] when
    /// at least one code was a vqrlib frame, else [`PushOutcome::Skipped`].
    ///
    /// `bytes` is row-major, `width * height` bytes, one byte per pixel.
    pub fn push_gray_multi(
        &mut self,
        width: u32,
        height: u32,
        bytes: &[u8],
        max_codes: usize,
    ) -> Result<PushOutcome> {
        let expected = width as usize * height as usize;
        if bytes.len() < expected {
            return Err(Error::BufferTooSmall {
                needed: expected,
                given: bytes.len(),
            });
        }
        let max_codes = max_codes.max(1);

        let payloads = match scan_gray_multi(width, height, bytes, max_codes) {
            Ok(p) => p,
            // Contained scanner panic: treat like "nothing usable in this frame".
            Err(msg) => {
                self.panic_frames += 1;
                self.missed_frames += 1;
                self.last_panic = Some(msg.clone());
                eprintln!("[vqrlib] contained QR scanner panic: {msg}");
                return Ok(PushOutcome::Skipped);
            }
        };

        if payloads.is_empty() {
            self.missed_frames += 1;
            return Ok(PushOutcome::Skipped);
        }

        self.scanned_frames += payloads.len() as u64;
        let mut best = PushOutcome::Skipped;
        for payload in payloads {
            match self.push_wire_frame(&payload) {
                Ok(PushOutcome::Complete) => return Ok(PushOutcome::Complete),
                Ok(PushOutcome::Accepted) => best = PushOutcome::Accepted,
                // Foreign / unreadable code: skip it, keep the rest of the frame.
                Ok(PushOutcome::Skipped) | Err(_) => {}
            }
        }
        Ok(best)
    }

    /// Scans an RGBA8888 image, converting to grayscale first.
    pub fn push_rgba(&mut self, width: u32, height: u32, rgba: &[u8]) -> Result<PushOutcome> {
        let expected = width as usize * height as usize * 4;
        if rgba.len() < expected {
            return Err(Error::BufferTooSmall {
                needed: expected,
                given: rgba.len(),
            });
        }
        let gray = rgba_to_gray(rgba, width as usize, height as usize);
        self.push_gray(width, height, &gray)
    }

    /// Scans a PNG/JPEG image held in memory.
    pub fn push_encoded_image(&mut self, bytes: &[u8]) -> Result<PushOutcome> {
        let img = image::load_from_memory(bytes).map_err(|e| Error::Image(e.to_string()))?;
        let (w, h) = (img.width(), img.height());
        let luma = img.to_luma8();
        self.push_gray(w, h, luma.as_raw())
    }

    /// Total source blocks the transfer was split into, once known.
    pub fn total_chunks(&self) -> usize {
        self.decoder.chunk_count()
    }

    /// Source blocks recovered so far.
    pub fn received_chunks(&self) -> usize {
        self.decoder.received_chunks()
    }

    /// `0.0 ..= 1.0`. Based on recovered source blocks, not frames seen.
    pub fn progress(&self) -> f32 {
        if self.complete {
            return 1.0;
        }
        let total = self.total_chunks();
        if total == 0 {
            return 0.0;
        }
        (self.received_chunks().min(total) as f32 / total as f32).clamp(0.0, 1.0)
    }

    pub fn is_complete(&self) -> bool {
        self.complete
    }

    /// The reconstructed payload, once complete.
    ///
    /// When the sender used brotli compression the payload here is already
    /// decompressed — callers never see the compressed form.
    pub fn data(&self) -> Option<&[u8]> {
        self.data.as_deref()
    }

    /// The filename the sender proposed, once complete — if the transfer carried
    /// one. Use it to pre-fill save dialogs with the original name.
    pub fn filename(&self) -> Option<&str> {
        self.filename.as_deref()
    }

    /// Takes the payload out, leaving the receiver empty.
    pub fn take_data(&mut self) -> Option<Vec<u8>> {
        self.data.take()
    }

    /// Frames offered that contained no readable QR code.
    pub fn missed_frames(&self) -> u64 {
        self.missed_frames
    }

    /// Frames that were read as QR codes.
    pub fn scanned_frames(&self) -> u64 {
        self.scanned_frames
    }

    /// QR frames read successfully but belonging to something other than a vqrlib
    /// transfer (a URL QR code, a payment code, ...).
    pub fn foreign_frames(&self) -> u64 {
        self.foreign_frames
    }

    /// Frames where the QR scanner panicked and the panic was contained.
    ///
    /// Non-zero is not fatal — the transfer keeps working — but a high count means
    /// the camera is producing frames that reliably break `rqrr`, and is worth
    /// checking against [`Receiver::last_panic`].
    pub fn panic_frames(&self) -> u64 {
        self.panic_frames
    }

    /// The message from the most recent contained scanner panic, if any.
    ///
    /// This exists because on Android the panic's own stderr is effectively
    /// unreachable from the app; without it the guard reports "see host stderr"
    /// and there is nothing to see.
    pub fn last_panic(&self) -> Option<&str> {
        self.last_panic.as_deref()
    }

    /// Drops all state and starts a fresh transfer on the same scheme.
    pub fn reset(&mut self) {
        self.decoder = txqr::Decoder::new(self.config.scheme.to_txqr());
        self.complete = false;
        self.data = None;
        self.filename = None;
        self.missed_frames = 0;
        self.scanned_frames = 0;
        self.foreign_frames = 0;
        self.chunk_len = 0;
    }

    /// Payload bytes carried by each wire frame of this transfer, as parsed
    /// from the first genuine frame's header. `0` until a frame has been
    /// ingested. Useful for turning frame/chunk rates into byte rates.
    pub fn chunk_len(&self) -> usize {
        self.chunk_len
    }

    /// Learns the chunk size from a frame header once (foreign junk never
    /// reaches this — callers only pass frames the decoder accepted).
    fn note_chunk_len(&mut self, frame: &[u8]) {
        if self.chunk_len != 0 {
            return;
        }
        let Some(bar) = frame.iter().position(|&b| b == b'|') else {
            return;
        };
        let mut parts = frame[..bar].split(|&b| b == b'/');
        let _block_code = parts.next();
        if let Some(raw) = parts.next() {
            if let Ok(s) = std::str::from_utf8(raw) {
                if let Ok(cl) = s.parse::<usize>() {
                    if cl > 0 {
                        self.chunk_len = cl;
                    }
                }
            }
        }
    }
}

/// BT.601 luma, integer approximation.
fn rgba_to_gray(rgba: &[u8], width: usize, height: usize) -> Vec<u8> {
    let n = width * height;
    let mut gray = vec![0u8; n];
    for (i, out) in gray.iter_mut().enumerate().take(n) {
        let b = i * 4;
        let r = rgba[b] as u32;
        let g = rgba[b + 1] as u32;
        let bl = rgba[b + 2] as u32;
        // (77*R + 150*G + 29*B) >> 8, rounded
        *out = ((r * 77 + g * 150 + bl * 29 + 128) >> 8) as u8;
    }
    gray
}
