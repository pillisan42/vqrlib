//! Experiment: 2x2 grid with DASHED separators, split into quadrants and
//! scanned per-quadrant as single codes. Tests the user's proposal before
//! integrating it: does the dash rendering break code detection, and does
//! the quadrant split recover all four codes?

use vqrlib_core::{scan_gray_multi, EncodeConfig, Sender};

/// Builds a 2x2 composite of four rendered codes with dashed separator
/// lines in the gaps between cells.
///
/// Layout: [code fw][gap][code fw] per axis. The gap strip holds a
/// `dash_w`-wide dashed line (dash `on`/`off` px) down its middle; the
/// dashes never touch the code cells (the quiet zones live inside the
/// rendered frames).
fn composite_dashed(
    frames: &[&vqrlib_core::RenderedImage],
    gap: usize,
    dash_w: usize,
    on: usize,
    off: usize,
) -> (u32, u32, Vec<u8>) {
    let fw = frames[0].width as usize;
    let fh = frames[0].height as usize;
    let w = fw * 2 + gap;
    let h = fh * 2 + gap;
    let mut img = vec![255u8; w * h]; // white bg
    for (idx, f) in frames.iter().enumerate() {
        let cx = idx % 2;
        let cy = idx / 2;
        for y in 0..fh {
            let dst = (cy * (fh + gap) + y) * w + cx * (fw + gap);
            img[dst..dst + fw].copy_from_slice(&f.bytes[y * fw..(y + 1) * fw]);
        }
    }
    // Dashed lines down the middle of each gap strip.
    let vx = fw + gap / 2; // vertical line x
    let hy = fh + gap / 2; // horizontal line y
    let mut seg_on = true;
    let mut pos = 0;
    let seg_len = on + off;
    while pos < h {
        let len = if seg_on { on } else { off };
        let end = (pos + len).min(h);
        if seg_on {
            for y in pos..end {
                for dx in 0..dash_w {
                    let x = (vx + dx).min(w - 1);
                    img[y * w + x] = 0;
                }
            }
        }
        pos = end;
        seg_on = !seg_on;
        let _ = seg_len;
    }
    seg_on = true;
    pos = 0;
    while pos < w {
        let len = if seg_on { on } else { off };
        let end = (pos + len).min(w);
        if seg_on {
            for x in pos..end {
                for dy in 0..dash_w {
                    let y = (hy + dy).min(h - 1);
                    img[y * w + x] = 0;
                }
            }
        }
        pos = end;
        seg_on = !seg_on;
    }
    (w as u32, h as u32, img)
}

/// Splits the composite at the given midlines and scans each quadrant as a
/// single-code image. Returns the number of quadrants that yielded a code.
fn split_and_scan(img: &[u8], w: usize, h: usize, sx: usize, sy: usize) -> usize {
    let mut found = 0;
    for (qx, qy) in [(0, 0), (1, 0), (0, 1), (1, 1)] {
        let x0 = if qx == 0 { 0 } else { sx };
        let x1 = if qx == 0 { sx } else { w };
        let y0 = if qy == 0 { 0 } else { sy };
        let y1 = if qy == 0 { sy } else { h };
        let qw = x1 - x0;
        let qh = y1 - y0;
        let mut q = vec![255u8; qw * qh];
        for y in 0..qh {
            let src = (y0 + y) * w + x0;
            q[y * qw..(y + 1) * qw].copy_from_slice(&img[src..src + qw]);
        }
        let n = scan_gray_multi(qw as u32, qh as u32, &q, 1).unwrap().len();
        if n > 0 {
            found += 1;
        }
    }
    found
}

fn mk_sender(seed: u32) -> Sender {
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

#[test]
fn dashed_2x2_split_scan() {
    let s = mk_sender(0x5eed);
    let fr: Vec<_> = (0..4).map(|i| s.render_gray(i).unwrap()).collect();
    let refs: Vec<_> = fr.iter().collect();
    let fw = fr[0].width as usize;

    for &(gap, dash_w, on, off) in &[
        (12usize, 2, 10, 6),
        (20, 2, 10, 6),
        (20, 4, 14, 8),
        (32, 2, 12, 8),
    ] {
        let (w, h, img) = composite_dashed(&refs, gap, dash_w, on, off);
        // Baseline: whole-frame multi-scan (the known-broken 2x2 path).
        let whole = scan_gray_multi(w, h, &img, 8).unwrap().len();
        // The proposal: split at the gap midlines, scan quadrants.
        let sx = fw + gap / 2;
        let sy = fr[0].height as usize + gap / 2;
        let found = split_and_scan(&img, w as usize, h as usize, sx, sy);
        println!(
            "gap {gap:>2} dash {dash_w}x{on}/{off}: whole-frame {whole}/4 | split {found}/4"
        );
        assert_eq!(found, 4, "dashed 2x2 split must decode all four");
    }
}

#[test]
fn dashed_2x2_split_scan_with_margin_misalignment() {
    // Real cameras don't frame the screen perfectly: simulate an off-centre
    // view by splitting with a shifted midline (the quadrant then contains
    // part of a neighbour code). The scan must still find its own code.
    let s = mk_sender(0x5eed);
    let fr: Vec<_> = (0..4).map(|i| s.render_gray(i).unwrap()).collect();
    let refs: Vec<_> = fr.iter().collect();
    let fw = fr[0].width as usize;
    let fh = fr[0].height as usize;
    let gap = 20;
    let (w, h, img) = composite_dashed(&refs, gap, 2, 10, 6);
    let w = w as usize;
    let h = h as usize;
    for shift in [-80i64, -60, -40, -30, -20, -10, -5, 5, 10, 20, 30, 40, 60, 80] {
        let sx = (fw as i64 + gap as i64 / 2 + shift).clamp(0, w as i64) as usize;
        let sy = (fh as i64 + gap as i64 / 2 + shift).clamp(0, h as i64) as usize;
        let found = split_and_scan(&img, w, h, sx, sy);
        println!("midline shift {shift:>3}px: split {found}/4");
    }
}

#[test]
fn dashed_two_code_column_split() {
    // "Do the same for 2": two codes stacked (2x1 column) with a dashed
    // separator, split top/bottom, each half scanned as a single code.
    let s = mk_sender(0x5eed);
    let fr: Vec<_> = (0..2).map(|i| s.render_gray(i).unwrap()).collect();
    let refs: Vec<_> = fr.iter().collect();
    let fw = fr[0].width as usize;
    let fh = fr[0].height as usize;
    let gap = 20;
    // Vertical stack: [code][gap with dash][code].
    let w = fw;
    let h = fh * 2 + gap;
    let mut img = vec![255u8; w * h];
    for (idx, f) in refs.iter().enumerate() {
        for y in 0..fh {
            let dst = (idx * (fh + gap) + y) * w;
            img[dst..dst + w].copy_from_slice(&f.bytes[y * fw..(y + 1) * fw]);
        }
    }
    // Dashed horizontal line down the gap middle.
    let hy = fh + gap / 2;
    let mut seg_on = true;
    let mut pos = 0;
    while pos < w {
        let len = if seg_on { 10 } else { 6 };
        let end = (pos + len).min(w);
        if seg_on {
            for x in pos..end {
                img[hy * w + x] = 0;
            }
        }
        pos = end;
        seg_on = !seg_on;
    }
    // Split at the gap middle, scan each half.
    let mut found = 0;
    for half in [0, 1] {
        let y0 = if half == 0 { 0 } else { fh + gap / 2 };
        let y1 = if half == 0 { fh + gap / 2 } else { h };
        let qh = y1 - y0;
        let mut q = vec![255u8; w * qh];
        for y in 0..qh {
            q[y * w..(y + 1) * w]
                .copy_from_slice(&img[(y0 + y) * w..(y0 + y + 1) * w]);
        }
        found += scan_gray_multi(w as u32, qh as u32, &q, 1).unwrap().len();
    }
    println!("dashed 2-code column split: {found}/2");
    assert_eq!(found, 2);
}
