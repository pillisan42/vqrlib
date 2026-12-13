//! Probe (2026-12): scan_frame timing reference — High (v25) vs Very-high
//! (v40) single-channel frames, desktop CPU. Measured: v25 ≈ 66 ms, v40 ≈
//! 195 ms per scan at full-frame render (scale 6, EC-L, fast_qr). Use: the
//! native plugin's scan rate ≈ 4 threads / scan_ms, so phone frames (2 MP,
//! code only part of the frame) cost several times these numbers.

use std::time::{Duration, Instant};
use vqrlib_camera::scan_frame;
use vqrlib_core::{
    EncodeConfig, ErrorCorrectionLevel, QrBackend, Scheme, Sender,
};

fn desktop_sender(chunk_len: usize) -> Sender {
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

fn bench(chunk_len: usize, label: &str) {
    let s = desktop_sender(chunk_len);
    let f = s.render_gray(0).unwrap();
    println!("  {label} frame geometry: {}x{}", f.width, f.height);
    let t0 = Instant::now();
    let _ = scan_frame(f.width, f.height, &f.bytes, 1, 1, 2, 1);
    let warm = t0.elapsed();
    let mut total = Duration::ZERO;
    let mut n = 0u32;
    for i in 1..6 {
        let f = s.render_gray(i).unwrap();
        let t0 = Instant::now();
        let (wires, _, _) = scan_frame(f.width, f.height, &f.bytes, 1, 1, 2, 1);
        total += t0.elapsed();
        n += 1;
        let el = t0.elapsed();
        println!(
            "  {label} frame {i}: {} ms, {} wires",
            el.as_millis(),
            wires.len()
        );
    }
    let avg = total.as_millis() / n as u128;
    println!(
        "{label} (chunk {chunk_len}B): warm {} ms, avg {} ms — {} scans/s at 4 threads",
        warm.as_millis(),
        avg,
        4000 / avg.max(1)
    );
}

#[test]
fn scan_time_high_vs_veryhigh() {
    bench(800, "High(v25)");
    bench(2930, "VeryHigh(v40)");
}
