//! Probe (2026-12): can the native scan path decode the desktop app's High /
//! Very-high density single-channel codes? Reproduces the desktop sender's
//! exact EncodeConfig (chunkLen 800 / 2930, EC-L, fast_qr backend, scale 6,
//! quiet zone 4) and runs the rendered frames through scan_frame + ingest with
//! the same parameters the Kotlin plugin passes: channels=1 (matched) and
//! channels=4 mismatch (the app UI forces channels=4 when Fast/Native is
//! selected, so a 1-channel sender hits the grid-mismatch path).

use vqrlib_camera::{ingest_scan_result, pack_scan_result, scan_frame};
use vqrlib_core::{
    DecodeConfig, EncodeConfig, ErrorCorrectionLevel, QrBackend, Receiver, Scheme, Sender,
};

/// The desktop app's Fast-mode sender at High density (chunk 800 ≈ v25) and
/// Very-high (chunk 2930 ≈ v40-L): scale 6, EC-L, fast_qr backend.
fn desktop_sender(chunk_len: usize) -> Sender {
    // Pseudo-random bytes: compresses poorly, so chunk_len actually splits.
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
    Sender::new(payload, cfg).unwrap()
}

#[test]
fn high_density_single_code_decodes_with_native_params() {
    for (name, chunk_len) in [("high (v25)", 800usize), ("very high (v40)", 2930)] {
        let s = desktop_sender(chunk_len);
        let f = s.render_gray(0).unwrap();

        // channels=1 (matched receiver): union path, maxCodes=2, expected=1.
        let (wires, _, _) = scan_frame(f.width, f.height, &f.bytes, 1, 1, 2, 1);
        assert_eq!(
            wires.len(),
            1,
            "{name}: channels=1 must decode the code (frame {}x{})",
            f.width,
            f.height
        );

        // channels=4 mismatch: the 2x2 grid split cannot find a whole code
        // per cell, so the union fallback must still deliver the code.
        let (wires4, grid, union) = scan_frame(f.width, f.height, &f.bytes, 2, 2, 8, 4);
        assert!(
            !wires4.is_empty(),
            "{name}: channels=4 mismatch must still decode via union \
             (grid={grid}, union={union}, frame {}x{})",
            f.width,
            f.height
        );
    }
}

#[test]
fn high_density_transfer_completes_through_channel4_mismatch() {
    let s = desktop_sender(800);
    let mut rx = Receiver::new(DecodeConfig::new(Scheme::Fast));
    let mut completed = false;
    for i in 0..s.frame_count() {
        let f = s.render_gray(i).unwrap();
        let (wires, _, _) = scan_frame(f.width, f.height, &f.bytes, 2, 2, 8, 4);
        let packed = pack_scan_result(&wires, 0, wires.len(), 0);
        let (outcome, _) = ingest_scan_result(&mut rx, &packed).unwrap();
        if outcome == 2 {
            completed = true;
            break;
        }
    }
    assert!(
        completed,
        "transfer must complete even with the grid mismatch"
    );
    assert!(rx.take_data().is_some());
}