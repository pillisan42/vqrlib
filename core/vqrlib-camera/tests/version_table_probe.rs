//! Probe: chunk_len -> QR version mapping (byte mode, EC-L, fast_qr), via
//! render geometry: side_modules = width/scale - 2*quiet_zone, version =
//! (side - 17) / 4.

use vqrlib_core::{EncodeConfig, ErrorCorrectionLevel, QrBackend, Scheme, Sender};

fn version_for(chunk_len: usize) -> (usize, usize) {
    let mut payload = Vec::with_capacity(20_000);
    let mut x = 0x5eedu32;
    for _ in 0..20_000 {
        x = x.wrapping_mul(1103515245).wrapping_add(12345);
        payload.push((x >> 16) as u8);
    }
    let cfg = EncodeConfig {
        chunk_len,
        scheme: Scheme::Fast,
        error_correction: ErrorCorrectionLevel::L,
        scale: 6,
        quiet_zone: 4,
        fps: 60,
        qr_backend: QrBackend::Fast,
        ..EncodeConfig::default()
    };
    let s = Sender::new(payload, cfg).unwrap();
    let f = s.render_gray(0).unwrap();
    let side = (f.width as f64 / 6.0 - 8.0).round() as usize;
    let version = (side.saturating_sub(17)) / 4;
    (version, side)
}

#[test]
fn chunk_to_version_table() {
    for chunk in [
        400, 600, 800, 1000, 1200, 1400, 1600, 1700, 1800, 2000, 2200, 2500, 2930,
    ] {
        let (v, side) = version_for(chunk);
        println!("chunk {chunk:>4} B -> v{v} (side {side}x{side} modules)");
    }
}
