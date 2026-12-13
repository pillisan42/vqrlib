//! # vqrlib-core
//!
//! Device-to-device data transfer over **animated QR codes**, built on the
//! [`txqr`](https://github.com/divan/txqr) fountain-code protocol.
//!
//! The sender chunks a payload into QR frames and plays them in a loop. The receiver
//! scans whatever frames it happens to catch — **order does not matter and frame loss
//! is tolerated** — and reconstructs the payload as soon as it has enough of them.
//!
//! ```
//! use vqrlib_core::{EncodeConfig, Receiver, Scheme, Sender};
//!
//! let data = b"air-gapped secret".to_vec();
//! let sender = Sender::new(data.clone(), EncodeConfig::default())?;
//!
//! let mut receiver = Receiver::with_scheme(Scheme::Fast);
//! let mut done = false;
//! for i in 0..sender.frame_count() {
//!     if receiver.push_wire_frame(sender.wire_frame(i)?)?.is_complete() {
//!         done = true;
//!         break;
//!     }
//! }
//! assert_eq!(receiver.take_data().unwrap(), data);
//! # Ok::<(), vqrlib_core::Error>(())
//! ```
//!
//! ## Layers
//!
//! | Layer | Lives in | Notes |
//! |---|---|---|
//! | Fountain codec + wire framing | [`txqr`] | RaptorQ `Fast`, Go-compatible `Compat` |
//! | QR render / scan / GIF | [`txqr::qr`] | `qrcode`, `rqrr`, `gif` |
//! | Safe session API | this crate | [`Sender`], [`Receiver`], [`EncodeConfig`] |
//! | Frame sources (camera, screen, clipboard) | `vqrlib-capture` | desktop only |
//! | C ABI for Dart/Flutter | `vqrlib-ffi` | `vqr_*` symbols |
//! | JNI for Java/Android | `vqrlib-jni` | `Java_org_vqrlib_*` symbols |

#![forbid(unsafe_code)]

mod capture_api;
mod config;
mod error;
pub mod envelope;
mod qr;
mod receiver;
mod render;
mod sender;

pub use capture_api::{CapturedFrame, FrameSource, FrameSourceKind};
pub use config::{DecodeConfig, EncodeConfig, ErrorCorrectionLevel, QrBackend, Scheme};
pub use envelope::{unwrap as unwrap_envelope, wrap as wrap_envelope, Unwrapped};
pub use error::{Error, Result};
pub use receiver::{scan_gray_grid, scan_gray_multi, PushOutcome, Receiver};
pub use render::{
    downscale_gray, render_matrix_gray, render_matrix_rgba, rendered_edge, to_png, RenderedImage,
};
pub use sender::Sender;

/// Library version, mirrored from `Cargo.toml`.
pub const VERSION: &str = env!("CARGO_PKG_VERSION");

/// Re-export of the underlying protocol types, for callers that want to drop down
/// a layer (custom framing, direct `txqr::Encoder`/`Decoder` access).
pub mod protocol {
    pub use txqr::{Decoder, Encoder, Scheme as TxqrScheme};
}
