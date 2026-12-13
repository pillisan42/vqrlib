//! Does the QR decoder survive camera rotation?
//!
//! On Android the camera sensor is mounted at a fixed angle (usually 90deg for the
//! back camera), so the Y plane handed to `pushGray` is rotated relative to what
//! the user sees. This measures whether that alone breaks decoding.
//!
//!   cargo run -p vqrlib-core --example rot_test

use vqrlib_core::{EncodeConfig, PushOutcome, Receiver, Sender};

fn rotate(src: &[u8], w: u32, h: u32, deg: u32) -> (u32, u32, Vec<u8>) {
    match deg {
        0 => (w, h, src.to_vec()),
        90 => {
            // clockwise: dst[x][h-1-y]
            let (dw, dh) = (h, w);
            let mut d = vec![0u8; (dw * dh) as usize];
            for y in 0..h {
                for x in 0..w {
                    d[(x * dh as u32 + (h - 1 - y)) as usize] = src[(y * w + x) as usize];
                }
            }
            (dw, dh, d)
        }
        180 => {
            let mut d = vec![0u8; (w * h) as usize];
            for y in 0..h {
                for x in 0..w {
                    d[((h - 1 - y) * w + (w - 1 - x)) as usize] = src[(y * w + x) as usize];
                }
            }
            (w, h, d)
        }
        270 => {
            let (dw, dh) = (h, w);
            let mut d = vec![0u8; (dw * dh) as usize];
            for y in 0..h {
                for x in 0..w {
                    d[((w - 1 - x) * dh as u32 + y) as usize] = src[(y * w + x) as usize];
                }
            }
            (dw, dh, d)
        }
        _ => unreachable!(),
    }
}

/// Horizontal stretch: simulates a preview whose aspect ratio is wrong.
fn stretch_x(src: &[u8], w: u32, h: u32, factor: f32) -> (u32, u32, Vec<u8>) {
    let dw = ((w as f32) * factor).round() as u32;
    let mut d = vec![0u8; (dw * h) as usize];
    for y in 0..h {
        for x in 0..dw {
            let sx = ((x as f32) * w as f32 / dw as f32) as u32;
            d[(y * dw + x) as usize] = src[(y * w + sx.min(w - 1)) as usize];
        }
    }
    (dw, h, d)
}

fn main() {
    let payload = b"vqrlib rotation probe - 12345".to_vec();
    let tx = Sender::new(
        payload.clone(),
        EncodeConfig {
            chunk_len: 40,
            scale: 8,
            ..Default::default()
        },
    )
    .unwrap();

    let n = tx.frame_count().min(6);
    let mut frames: Vec<(u32, u32, Vec<u8>)> = Vec::new();
    for i in 0..n {
        let img = tx.render_gray(i).unwrap();
        frames.push((img.width, img.height, img.bytes));
    }
    println!("rendered {n} frames, {}x{}\n", frames[0].0, frames[0].1);

    // --- rotation sweep ---
    for deg in [0u32, 90, 180, 270] {
        let mut rx = Receiver::with_scheme(vqrlib_core::Scheme::Fast);
        let mut done = false;
        for (fw, fh, f) in &frames {
            let (rw, rh, r) = rotate(f, *fw, *fh, deg);
            match rx.push_gray(rw, rh, &r) {
                Ok(PushOutcome::Complete) => {
                    done = true;
                    break;
                }
                Ok(_) => {}
                Err(e) => {
                    println!("  {deg:>3}deg  ERROR: {e}");
                    break;
                }
            }
        }
        let ok = done && rx.take_data().map(|d| d == payload).unwrap_or(false);
        println!(
            "  rotate {deg:>3}deg  ->  {}   (decoded={})",
            if ok { "DECODES" } else { "FAILS" },
            rx.is_complete()
        );
    }

    // --- aspect distortion sweep (wrong preview aspect ratio) ---
    println!();
    for f in [0.7f32, 1.3, 1.6] {
        let mut rx = Receiver::with_scheme(vqrlib_core::Scheme::Fast);
        let mut done = false;
        for (fw, fh, fr) in &frames {
            let (sw, sh, s) = stretch_x(fr, *fw, *fh, f);
            match rx.push_gray(sw, sh, &s) {
                Ok(PushOutcome::Complete) => {
                    done = true;
                    break;
                }
                Ok(_) => {}
                Err(_) => break,
            }
        }
        let ok = done && rx.take_data().map(|d| d == payload).unwrap_or(false);
        println!(
            "  stretch x{f:<4}  ->  {}",
            if ok { "DECODES" } else { "FAILS" }
        );
    }
}
