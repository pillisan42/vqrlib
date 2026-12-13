//! Regression tests for multi-code scanning (`scan_gray_multi`).
//!
//! Key finding (2026-12): rqrr's `detect_grids` FAILS on two-row layouts —
//! a 2x2 grid of codes decodes ~1 of 4 codes at every scale (2-16 px/module)
//! and regardless of gaps between codes — while a SINGLE row or SINGLE
//! column decodes all codes perfectly. Senders must therefore lay multi-
//! channel codes out in one row (landscape) or one column (portrait), never
//! a 2x2 grid. These tests lock that in.

use vqrlib_core::{scan_gray_grid, scan_gray_multi, EncodeConfig, Sender};

fn mk_sender(seed: u32) -> Sender {
    // Pseudo-random bytes: compresses poorly, so chunk_len actually splits.
    let mut payload = Vec::with_capacity(400);
    let mut x = seed;
    for _ in 0..400 {
        x = x.wrapping_mul(1103515245).wrapping_add(12345);
        payload.push((x >> 16) as u8);
    }
    let cfg = EncodeConfig {
        chunk_len: 48,
        scale: 8,
        ..EncodeConfig::default()
    };
    Sender::new(payload, cfg).unwrap()
}

/// Composites `frames` into a cols x rows grid (no gaps) and returns it.
fn composite(
    frames: &[&vqrlib_core::RenderedImage],
    cols: usize,
) -> (u32, u32, Vec<u8>) {
    let fw = frames[0].width as usize;
    let fh = frames[0].height as usize;
    let rows = frames.len().div_ceil(cols);
    let w = fw * cols;
    let h = fh * rows;
    let mut comp = vec![255u8; w * h];
    for (idx, f) in frames.iter().enumerate() {
        let cx = idx % cols;
        let cy = idx / cols;
        for y in 0..fh {
            let dst = (cy * fh + y) * w + cx * fw;
            comp[dst..dst + fw].copy_from_slice(&f.bytes[y * fw..(y + 1) * fw]);
        }
    }
    (w as u32, h as u32, comp)
}

#[test]
fn single_row_and_column_decode_all_four() {
    let s = mk_sender(0x5eed);
    let fr: Vec<_> = (0..4).map(|i| s.render_gray(i).unwrap()).collect();
    let refs: Vec<_> = fr.iter().collect();

    // One row of 4: every code must decode (this is the layout senders use).
    let (w, h, c) = composite(&refs, 4);
    let n = scan_gray_multi(w, h, &c, 8).unwrap().len();
    assert_eq!(n, 4, "1x4 row must decode all four codes");

    // One column of 4: same.
    let (w, h, c) = composite(&refs, 1);
    let n = scan_gray_multi(w, h, &c, 8).unwrap().len();
    assert_eq!(n, 4, "4x1 column must decode all four codes");

    // Control: two side by side.
    let (w, h, c) = composite(&refs[..2], 2);
    let n = scan_gray_multi(w, h, &c, 8).unwrap().len();
    assert_eq!(n, 2, "1x2 row must decode both codes");
}

#[test]
fn scan_finds_codes_without_touching_receiver_state() {
    let s = mk_sender(0x5eed);
    let f = s.render_gray(0).unwrap();
    let wires = scan_gray_multi(f.width, f.height, &f.bytes, 8).unwrap();
    assert_eq!(wires.len(), 1);
    // The scanned wire must be ingestible: feed it to a fresh receiver.
    let mut rx = vqrlib_core::Receiver::new(vqrlib_core::DecodeConfig::default());
    let outcome = rx.push_wire_frame(&wires[0]).unwrap();
    assert_ne!(outcome, vqrlib_core::PushOutcome::Skipped);
}

#[test]
fn blank_image_scans_clean() {
    let blank = vec![255u8; 200 * 200];
    let wires = scan_gray_multi(200, 200, &blank, 8).unwrap();
    assert!(wires.is_empty());
}

#[test]
fn scan_gray_grid_recovers_all_four_from_a_2x2() {
    let s = mk_sender(0x5eed);
    let fr: Vec<_> = (0..4).map(|i| s.render_gray(i).unwrap()).collect();
    let fw = fr[0].width as usize;
    let gap = 20;
    let w = fw * 2 + gap;
    let h = fr[0].height as usize * 2 + gap;
    let mut img = vec![255u8; w * h];
    for (idx, f) in fr.iter().enumerate() {
        let cx = idx % 2;
        let cy = idx / 2;
        for y in 0..fr[0].height as usize {
            let dst = (cy * (fr[0].height as usize + gap) + y) * w + cx * (fw + gap);
            img[dst..dst + fw].copy_from_slice(&f.bytes[y * fw..(y + 1) * fw]);
        }
    }
    // The known-broken path: whole-frame multi-scan.
    let whole = scan_gray_multi(w as u32, h as u32, &img, 8).unwrap().len();
    // The grid path: split 2x2, one code per cell.
    let grid = scan_gray_grid(w as u32, h as u32, &img, 2, 2, 1);
    assert!(whole < 4, "whole-frame 2x2 is expected to miss codes");
    assert_eq!(grid.len(), 4, "2x2 grid split must recover all four codes");
    // 2x1 grid on a side-by-side pair.
    let pw = fw * 2;
    let ph = fr[0].height as usize;
    let mut pimg = vec![255u8; pw * ph];
    for (idx, f) in fr[..2].iter().enumerate() {
        for y in 0..ph {
            let dst = y * pw + idx * fw;
            pimg[dst..dst + fw].copy_from_slice(&f.bytes[y * fw..(y + 1) * fw]);
        }
    }
    assert_eq!(
        scan_gray_grid(pw as u32, ph as u32, &pimg, 2, 1, 1).len(),
        2
    );
}
