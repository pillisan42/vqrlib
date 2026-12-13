//! Tunable knobs for a transfer.

use crate::error::{Error, Result};

/// How payload blocks are laid out on the wire.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum Scheme {
    /// RaptorQ (RFC 6330). Any `k` distinct frames reconstruct the payload, and
    /// decode throughput is high. Use this unless you must interoperate with the
    /// original Go reader.
    #[default]
    Fast,
    /// Luby Transform code, byte-for-byte identical to `github.com/divan/txqr`.
    /// Pick this to stay readable by unmodified Go txqr readers. Never compressed.
    Compat,
}

impl Scheme {
    pub(crate) fn to_txqr(self) -> txqr::Scheme {
        match self {
            Scheme::Fast => txqr::Scheme::Fast,
            Scheme::Compat => txqr::Scheme::Compat,
        }
    }

    /// Parses the wire names `"fast"` / `"compat"` (case-insensitive).
    pub fn parse(name: &str) -> Result<Self> {
        match name.trim().to_ascii_lowercase().as_str() {
            "fast" => Ok(Scheme::Fast),
            "compat" => Ok(Scheme::Compat),
            other => Err(Error::Config(format!("unknown scheme '{other}'; expected 'fast' or 'compat'"))),
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Scheme::Fast => "fast",
            Scheme::Compat => "compat",
        }
    }

    /// Numeric code used across the C ABI and JNI boundaries.
    pub fn to_code(self) -> i32 {
        match self {
            Scheme::Fast => 0,
            Scheme::Compat => 1,
        }
    }

    /// Inverse of [`Scheme::to_code`]; anything unknown falls back to [`Scheme::Fast`].
    pub fn from_code(code: i32) -> Self {
        match code {
            1 => Scheme::Compat,
            _ => Scheme::Fast,
        }
    }
}

/// QR error correction level. Higher levels survive more physical damage but carry
/// fewer payload bytes per frame.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum ErrorCorrectionLevel {
    /// ~7% recovery.
    L,
    /// ~15% recovery. The default, and what the txqr CLI uses.
    #[default]
    M,
    /// ~25% recovery.
    Q,
    /// ~30% recovery.
    H,
}

impl ErrorCorrectionLevel {
    pub(crate) fn to_txqr(self) -> txqr::qr::ErrorCorrection {
        match self {
            ErrorCorrectionLevel::L => txqr::qr::ErrorCorrection::L,
            ErrorCorrectionLevel::M => txqr::qr::ErrorCorrection::M,
            ErrorCorrectionLevel::Q => txqr::qr::ErrorCorrection::Q,
            ErrorCorrectionLevel::H => txqr::qr::ErrorCorrection::H,
        }
    }

    pub fn to_code(self) -> i32 {
        match self {
            ErrorCorrectionLevel::L => 0,
            ErrorCorrectionLevel::M => 1,
            ErrorCorrectionLevel::Q => 2,
            ErrorCorrectionLevel::H => 3,
        }
    }

    pub fn from_code(code: i32) -> Self {
        match code {
            0 => ErrorCorrectionLevel::L,
            2 => ErrorCorrectionLevel::Q,
            3 => ErrorCorrectionLevel::H,
            _ => ErrorCorrectionLevel::M,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            ErrorCorrectionLevel::L => "L",
            ErrorCorrectionLevel::M => "M",
            ErrorCorrectionLevel::Q => "Q",
            ErrorCorrectionLevel::H => "H",
        }
    }
}

/// Which QR encoder produces the module matrices.
///
/// Both backends emit the same thing — a module matrix for one byte-mode segment
/// at the requested error-correction level — and the output is interchangeable on
/// the wire: a receiver built with either backend decodes frames from either.
/// The choice only affects how fast `Sender::new` runs and how dense the codes
/// may become.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum QrBackend {
    /// The battle-tested `qrcode` crate (via `txqr::qr`). Slower (~1 ms/frame)
    /// but the most conservative encoder available. The default.
    #[default]
    Robust,
    /// [`fast_qr`](https://crates.io/crates/fast_qr): ~12-16x faster matrix
    /// generation, verified against `rqrr` round-trips. Same wire format, same
    /// version selection; only the mask choice may differ (both conforming).
    Fast,
}

impl QrBackend {
    /// Parses the wire names `"robust"` / `"fast"` (case-insensitive).
    pub fn parse(name: &str) -> Result<Self> {
        match name.trim().to_ascii_lowercase().as_str() {
            "robust" => Ok(QrBackend::Robust),
            "fast" => Ok(QrBackend::Fast),
            other => Err(Error::Config(format!(
                "unknown qr backend '{other}'; expected 'robust' or 'fast'"
            ))),
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            QrBackend::Robust => "robust",
            QrBackend::Fast => "fast",
        }
    }

    /// Numeric code used across the C ABI and JNI boundaries.
    pub fn to_code(self) -> i32 {
        match self {
            QrBackend::Robust => 0,
            QrBackend::Fast => 1,
        }
    }

    /// Inverse of [`QrBackend::to_code`]; anything unknown falls back to
    /// [`QrBackend::Robust`].
    pub fn from_code(code: i32) -> Self {
        match code {
            1 => QrBackend::Fast,
            _ => QrBackend::Robust,
        }
    }
}

/// Sender-side options.
///
/// Start from [`EncodeConfig::default()``] and override what you need — every field
/// is public and every default is a sane one.
#[derive(Debug, Clone, PartialEq)]
pub struct EncodeConfig {
    /// Payload bytes carried per QR frame. Bigger frames mean fewer QR codes but a
    /// denser, harder-to-scan image. 100 matches the txqr CLI default.
    pub chunk_len: usize,
    /// Wire scheme. See [`Scheme`].
    pub scheme: Scheme,
    /// Extra repair frames per source frame, `Scheme::Fast` only. `0.5` means 50%
    /// more frames than the minimum, which is what lets a lossy camera still finish.
    /// Ignored by `Compat`.
    pub redundancy: f32,
    /// Deflate the payload before framing (`Scheme::Fast` only, needs the
    /// `compress` feature). Skipped automatically when the data cannot shrink.
    /// The marker travels inside the payload, so the receiver needs no matching
    /// setting.
    pub compressed: bool,
    /// Brotli-compress the payload before framing (needs the `brotli` feature).
    /// Needs no matching receiver setting: the choice travels in a small
    /// vqrlib envelope the receiver auto-detects. Skipped automatically when
    /// brotli cannot shrink the data.
    pub brotli: bool,
    /// Suggest a filename to the receiver (e.g. the file being sent). Also travels
    /// in the envelope; the receiver exposes it via
    /// [`crate::Receiver::filename`] so save dialogs can propose the original
    /// name. Ignored when `scheme` is [`Scheme::Compat`] *and* the receiver is a
    /// legacy Go txqr reader — those see the envelope as opaque payload bytes.
    pub filename: Option<String>,
    /// QR error correction level.
    pub error_correction: ErrorCorrectionLevel,
    /// Pixels per QR module when rendering.
    pub scale: u32,
    /// White border in modules around the QR code. The spec minimum is 4.
    pub quiet_zone: u32,
    /// Animation frame rate for GIF output and for the sender's display timer.
    pub fps: u32,
    /// Which QR encoder produces the matrices. See [`QrBackend`].
    pub qr_backend: QrBackend,
}

impl Default for EncodeConfig {
    fn default() -> Self {
        Self {
            chunk_len: 100,
            scheme: Scheme::Fast,
            redundancy: 0.5,
            compressed: cfg!(feature = "compress"),
            brotli: false,
            filename: None,
            error_correction: ErrorCorrectionLevel::M,
            scale: 6,
            quiet_zone: 4,
            fps: 12,
            qr_backend: QrBackend::Robust,
        }
    }
}

impl EncodeConfig {
    /// A config tuned for a small, sharp on-screen QR code.
    pub fn fast_text() -> Self {
        Self {
            chunk_len: 60,
            scale: 8,
            fps: 15,
            ..Default::default()
        }
    }

    /// A config tuned for a large display or a distant camera: more redundancy,
    /// bigger modules.
    pub fn robust() -> Self {
        Self {
            chunk_len: 80,
            redundancy: 1.0,
            error_correction: ErrorCorrectionLevel::Q,
            scale: 8,
            fps: 8,
            ..Default::default()
        }
    }

    /// Maximum-throughput sender config: the [`QrBackend::Fast`] encoder, the
    /// biggest QR code that fits the spec (version 40, EC-L — 2953 bytes of
    /// byte-mode data, the most a single QR can hold), and a 60 fps animation.
    ///
    /// Dense v40 codes need a sharp camera and a reasonably large display; drop
    /// to [`EncodeConfig::default()`] knobs (smaller `chunk_len`, higher EC)
    /// when scanning proves unreliable.
    pub fn turbo() -> Self {
        Self {
            // v40/EC-L byte-mode capacity is 2953 bytes (verified: 2954 fails);
            // the wire header ("code/len/total|") eats ~16 of them, so 2930 is
            // the safe maximum payload per frame.
            chunk_len: 2930,
            error_correction: ErrorCorrectionLevel::L,
            fps: 60,
            qr_backend: QrBackend::Fast,
            ..Default::default()
        }
    }

    /// Byte-for-byte compatible with the original Go `divan/txqr` reader.
    pub fn go_compatible(chunk_len: usize) -> Self {
        Self {
            chunk_len,
            scheme: Scheme::Compat,
            redundancy: 0.0,
            compressed: false,
            ..Default::default()
        }
    }

    pub(crate) fn validate(&self) -> Result<()> {
        if self.chunk_len == 0 {
            return Err(Error::Config("chunk_len must be greater than zero".into()));
        }
        if !self.redundancy.is_finite() || self.redundancy < 0.0 {
            return Err(Error::Config(
                "redundancy must be a finite, non-negative number".into(),
            ));
        }
        if self.scale == 0 {
            return Err(Error::Config("scale must be greater than zero".into()));
        }
        if self.fps == 0 {
            return Err(Error::Config("fps must be greater than zero".into()));
        }
        Ok(())
    }
}

/// Receiver-side options.
///
/// Deliberately small: downscaling is *not* a receiver concern. Resampling a QR
/// code badly is the classic way to silently destroy your decode rate, so the
/// capture layer owns frame sizing and the receiver scans exactly what it is given.
/// Use [`crate::render::downscale_gray`] in the capture path if you need it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct DecodeConfig {
    /// Wire scheme to decode. Must match the sender.
    pub scheme: Scheme,
}

impl DecodeConfig {
    pub fn new(scheme: Scheme) -> Self {
        Self { scheme }
    }
}
