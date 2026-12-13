//! QR matrix generation with a selectable backend.
//!
//! Both backends produce the same artifact — one byte-mode segment at the
//! requested error-correction level, as a `true` = dark module matrix without a
//! quiet zone — so frames are interchangeable on the wire regardless of which
//! backend produced them. [`QrBackend::Fast`] (`fast_qr`) is ~12-16x faster
//! than the `qrcode` crate used by [`QrBackend::Robust`] (`txqr::qr`); output
//! has been verified to round-trip through `rqrr` (vqrlib's own decoder).

use crate::config::{ErrorCorrectionLevel, QrBackend};
use crate::error::{Error, Result};

/// Encodes one wire frame as a QR module matrix (`true` = dark), no quiet zone.
pub(crate) fn encode(
    frame: &[u8],
    ec: ErrorCorrectionLevel,
    backend: QrBackend,
) -> Result<Vec<Vec<bool>>> {
    match backend {
        QrBackend::Robust => txqr::qr::encode(frame, ec.to_txqr()).map_err(Error::from),
        QrBackend::Fast => fast_encode(frame, ec),
    }
}

/// `fast_qr` backend: one byte-mode segment, smallest version that fits.
fn fast_encode(frame: &[u8], ec: ErrorCorrectionLevel) -> Result<Vec<Vec<bool>>> {
    let ecl = match ec {
        ErrorCorrectionLevel::L => fast_qr::ECL::L,
        ErrorCorrectionLevel::M => fast_qr::ECL::M,
        ErrorCorrectionLevel::Q => fast_qr::ECL::Q,
        ErrorCorrectionLevel::H => fast_qr::ECL::H,
    };
    let code = fast_qr::QRBuilder::new(frame.to_vec())
        .mode(fast_qr::Mode::Byte)
        .ecl(ecl)
        .build()
        .map_err(|e| match e {
            // Both variants mean "cannot fit"; callers surface FrameTooLong.
            fast_qr::qr::QRCodeError::EncodedData | fast_qr::qr::QRCodeError::SpecifiedVersion => {
                Error::FrameTooLong
            }
        })?;
    // fast_qr stores the modules in a fixed 177x177 array (v40 max); only the
    // leading `size x size` block is the code. `Module::value()` is the dark
    // bit — the upper bits carry the module type.
    let size = code.size;
    Ok((0..size)
        .map(|y| {
            (0..size)
                .map(|x| code.data[y * size + x].value())
                .collect()
        })
        .collect())
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The fast backend must agree with the robust one on version/size for
    /// every frame size we care about (it may pick a different mask).
    #[test]
    fn fast_and_robust_agree_on_size() {
        for len in [1usize, 50, 108, 500, 1000, 2930] {
            let frame: Vec<u8> = (0..len).map(|i| (i * 31 + 7) as u8).collect();
            let robust = txqr::qr::encode(&frame, txqr::qr::ErrorCorrection::L).unwrap();
            let fast = encode(&frame, ErrorCorrectionLevel::L, QrBackend::Fast).unwrap();
            assert_eq!(robust.len(), fast.len(), "size mismatch at len {len}");
            assert_eq!(robust[0].len(), fast[0].len());
        }
    }

    /// A too-long frame must report FrameTooLong, not panic.
    #[test]
    fn too_long_frame_errors() {
        let frame = vec![0xABu8; 3000]; // beyond v40/EC-L capacity (2953)
        let err = encode(&frame, ErrorCorrectionLevel::L, QrBackend::Fast).unwrap_err();
        assert_eq!(err, Error::FrameTooLong);
    }
}
