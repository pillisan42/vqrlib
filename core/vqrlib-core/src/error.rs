//! Error type shared by every layer, with stable codes for the FFI boundary.

use std::fmt;

/// Every failure the library can produce.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Error {
    /// A config value was rejected before any work started.
    Config(String),
    /// The bytes are not a vqrlib/txqr frame.
    BadFrame,
    /// A frame arrived whose `chunkLen`/`total` disagreed with the transfer already
    /// in progress — two different transfers were mixed into one receiver.
    ParamsChanged,
    /// Reassembly finished but the payload failed its integrity check.
    Integrity(String),
    /// Asked for a result the transfer has not produced yet.
    Incomplete,
    /// Deflate decompression of a compressed stream failed.
    Decompress(String),
    /// The frame does not fit inside a single QR code at the chosen error correction level.
    FrameTooLong,
    /// No QR code found in the image.
    NotFound,
    /// A QR code was found but could not be decoded.
    Unreadable,
    /// An image could not be read or written.
    Image(String),
    /// A buffer handed to the FFI boundary was too small.
    BufferTooSmall { needed: usize, given: usize },
    /// A frame index was out of range.
    IndexOutOfRange { index: i64, len: i64 },
    /// A capture source failed (camera unplugged, clipboard empty, ...).
    Capture(String),
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Error::Config(m) => write!(f, "invalid configuration: {m}"),
            Error::BadFrame => write!(f, "not a vqrlib frame"),
            Error::ParamsChanged => {
                write!(f, "frame parameters changed mid-transfer (two transfers mixed?)")
            }
            Error::Integrity(m) => write!(f, "integrity check failed: {m}"),
            Error::Incomplete => write!(f, "transfer is not complete"),
            Error::Decompress(m) => write!(f, "payload decompression failed: {m}"),
            Error::FrameTooLong => write!(f, "frame does not fit a QR code"),
            Error::NotFound => write!(f, "no QR code found in the image"),
            Error::Unreadable => write!(f, "QR code found but not readable"),
            Error::Image(m) => write!(f, "image error: {m}"),
            Error::BufferTooSmall { needed, given } => {
                write!(f, "output buffer too small: need {needed} bytes, got {given}")
            }
            Error::IndexOutOfRange { index, len } => {
                write!(f, "frame index {index} out of range (0..{len})")
            }
            Error::Capture(m) => write!(f, "capture error: {m}"),
        }
    }
}

impl std::error::Error for Error {}

impl From<txqr::Error> for Error {
    fn from(e: txqr::Error) -> Self {
        match e {
            txqr::Error::InvalidChunkLen => Error::Config("chunk_len must be greater than zero".into()),
            txqr::Error::BadFrame => Error::BadFrame,
            txqr::Error::ParamsChanged => Error::ParamsChanged,
            txqr::Error::Integrity(m) => Error::Integrity(m.to_string()),
            txqr::Error::Incomplete => Error::Incomplete,
            txqr::Error::Decompress(m) => Error::Decompress(m),
        }
    }
}

impl From<txqr::qr::QrError> for Error {
    fn from(e: txqr::qr::QrError) -> Self {
        match e {
            txqr::qr::QrError::TooLong => Error::FrameTooLong,
            txqr::qr::QrError::NotFound => Error::NotFound,
            txqr::qr::QrError::Unreadable => Error::Unreadable,
            txqr::qr::QrError::Image => Error::Image("codec failure".into()),
            txqr::qr::QrError::NoFrames => Error::Config("no frames to render".into()),
            txqr::qr::QrError::InvalidOption(m) => Error::Config(m.to_string()),
            txqr::qr::QrError::Protocol(p) => Error::from(p),
        }
    }
}

impl From<image::ImageError> for Error {
    fn from(e: image::ImageError) -> Self {
        Error::Image(e.to_string())
    }
}

pub type Result<T> = std::result::Result<T, Error>;
