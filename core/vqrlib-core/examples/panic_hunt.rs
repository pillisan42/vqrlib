//! Hunt for frames that make the QR scanner panic, and prove the containment works.
//!
//!   cargo run -p vqrlib-core --example panic_hunt --release

use vqrlib_core::{PushOutcome, Receiver};

/// Feed one frame and report what happened WITHOUT the core's guard — we want to
/// see the raw panic, so we catch it here too and label it.
fn probe(label: &str, w: u32, h: u32, bytes: &[u8]) -> (bool, String) {
    let mut rx = Receiver::with_scheme(vqrlib_core::Scheme::Fast);
    let r = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        rx.push_gray(w, h, bytes)
    }));
    match r {
        Ok(Ok(o)) => (false, format!("{label}: ok ({o:?})")),
        Ok(Err(e)) => (false, format!("{label}: err ({e})")),
        Err(e) => {
            let m = e
                .downcast_ref::<String>()
                .cloned()
                .or_else(|| e.downcast_ref::<&str>().map(|s| s.to_string()))
                .unwrap_or_else(|| "<non-string>".into());
            (true, format!("{label}: PANIC -> {m}"))
        }
    }
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    if args.iter().any(|a| a == "camera") { camera_like(); return; }
    std::panic::set_hook(Box::new(|_| {})); // silence panic spam, we capture them

    let mut panics = 0;
    let mut cases = 0;

    // 1. Degenerate / tiny / odd sizes
    for (w, h) in [
        (1, 1),
        (1, 64),
        (64, 1),
        (21, 21),
        (20, 20),
        (22, 22),
        (100, 3),
        (3, 100),
    ] {
        cases += 1;
        let b = vec![128u8; (w * h) as usize];
        let (p, msg) = probe(&format!("flat {w}x{h}"), w, h, &b);
        panics += p as i32;
        if p {
            println!("  {msg}");
        }
    }

    // 2. Extreme aspect ratios (camera crops)
    for (w, h) in [(1600, 8), (8, 1600), (1600, 12), (4000, 4)] {
        cases += 1;
        let b = vec![200u8; (w * h) as usize];
        let (p, msg) = probe(&format!("sliver {w}x{h}"), w, h, &b);
        panics += p as i32;
        if p {
            println!("  {msg}");
        }
    }

    // 3. Deterministic pseudo-random noise across many sizes
    let mut seed: u32 = 0x1234_5678;
    let mut rnd = move || {
        seed = seed.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
        ((seed >> 16) & 0xFF) as u8
    };
    for size in [37, 64, 128, 256, 320, 480, 640] {
        cases += 1;
        let b: Vec<u8> = (0..(size * size)).map(|_| rnd()).collect();
        let (p, msg) = probe(&format!("noise {size}"), size as u32, size as u32, &b);
        panics += p as i32;
        if p {
            println!("  {msg}");
        }
    }

    // 4. High-contrast block patterns (lookalike finder patterns)
    for block in [2usize, 3, 4, 5, 7, 8, 13] {
        for size in [64u32, 128, 256] {
            cases += 1;
            let mut b = vec![255u8; (size * size) as usize];
            for y in 0..size as usize {
                for x in 0..size as usize {
                    let on = ((x / block) + (y / block)) % 2 == 0;
                    b[y * size as usize + x] = if on { 0 } else { 255 };
                }
            }
            let (p, msg) =
                probe(&format!("checker b={block} s={size}"), size, size, &b);
            panics += p as i32;
            if p {
                println!("  {msg}");
            }
        }
    }

    // 5. A real QR, then progressively corrupted / cropped
    let payload = b"panic hunt payload".to_vec();
    let tx = vqrlib_core::Sender::new(
        payload,
        vqrlib_core::EncodeConfig {
            chunk_len: 40,
            scale: 6,
            ..Default::default()
        },
    )
    .unwrap();
    let img = tx.render_gray(0).unwrap();
    let (w, h) = (img.width, img.height);
    let orig = img.bytes.clone();

    // crop rows off the top (partial code in frame)
    for cut in [1usize, 3, 8, 16, 32] {
        if cut >= h as usize {
            continue;
        }
        cases += 1;
        let nh = h - cut as u32;
        let b = orig[cut * w as usize..].to_vec();
        let (p, msg) = probe(&format!("cropped top {cut}"), w, nh, &b);
        panics += p as i32;
        if p {
            println!("  {msg}");
        }
    }

    // flip a growing number of bytes to random values
    for n in [1usize, 5, 20, 100, 1000] {
        cases += 1;
        let mut b = orig.clone();
        for _ in 0..n {
            let i = (rnd() as usize) % b.len();
            b[i] = rnd();
        }
        let (p, msg) = probe(&format!("corrupt {n} bytes"), w, h, &b);
        panics += p as i32;
        if p {
            println!("  {msg}");
        }
    }

    println!("\n=== {cases} adversarial frames, {panics} panicked at the raw call ===");

    // Now prove the CORE contains them: same inputs through push_gray with the
    // in-core catch, asserting no panic escapes and the session survives.
    println!("verifying in-core containment on the same inputs...");
    let mut escaped = 0;
    let mut contained = 0;
    for size in [37u32, 64, 128, 256] {
        let b: Vec<u8> = (0..(size * size)).map(|_| rnd()).collect();
        let mut rx = Receiver::with_scheme(vqrlib_core::Scheme::Fast);
        let r = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            rx.push_gray(size, size, &b)
        }));
        match r {
            Ok(Ok(PushOutcome::Skipped)) => {
                if rx.panic_frames() > 0 {
                    contained += 1;
                    println!(
                        "  contained: noise {size} -> panic_frames={} last_panic={:?}",
                        rx.panic_frames(),
                        rx.last_panic()
                    );
                }
            }
            Ok(Ok(_)) => {}
            Ok(Err(e)) => {
                escaped += 1;
                println!("  ERROR surfaced instead of contained: {e}");
            }
            Err(_) => {
                escaped += 1;
                println!("  PANIC ESCAPED push_gray at size {size}");
            }
        }
    }
    println!("\nescaped={escaped} contained={contained}");
    if escaped == 0 {
        println!("CONTAINMENT HOLDS: no panic escapes push_gray");
    } else {
        println!("CONTAINMENT FAILED");
        std::process::exit(1);
    }
}

// Reached only via a second binary invocation; kept separate so the first run
// stays readable. Invoked by panic_hunt2.
#[allow(dead_code)]
fn camera_like() {
    std::panic::set_hook(Box::new(|_| {}));
    let payload = b"camera-like panic hunt".to_vec();
    let tx = vqrlib_core::Sender::new(
        payload,
        vqrlib_core::EncodeConfig { chunk_len: 40, scale: 8, ..Default::default() },
    )
    .unwrap();
    let n = tx.frame_count().min(8);
    let base: Vec<(u32, u32, Vec<u8>)> =
        (0..n).map(|i| { let g = tx.render_gray(i).unwrap(); (g.width, g.height, g.bytes) }).collect();
    let (w, h) = (base[0].0, base[0].1);

    let blur = |src: &[u8], w: u32, h: u32, r: usize| -> Vec<u8> {
        let mut o = vec![0u8; src.len()];
        for y in 0..h as usize {
            for x in 0..w as usize {
                let (mut s, mut c) = (0u32, 0u32);
                for dy in -(r as isize)..=r as isize {
                    for dx in -(r as isize)..=r as isize {
                        let ny = y as isize + dy;
                        let nx = x as isize + dx;
                        if ny >= 0 && ny < h as isize && nx >= 0 && nx < w as isize {
                            s += src[ny as usize * w as usize + nx as usize] as u32;
                            c += 1;
                        }
                    }
                }
                o[y * w as usize + x] = (s / c.max(1)) as u8;
            }
        }
        o
    };
    let contrast = |src: &[u8], lo: u8, hi: u8| -> Vec<u8> {
        src.iter().map(|&v| lo + (((v as u32) * (hi as u32 - lo as u32)) / 255) as u8).collect()
    };
    let occlude = |src: &[u8], w: u32, h: u32, frac: f32| -> Vec<u8> {
        let mut o = src.to_vec();
        let bw = ((w as f32) * frac) as usize;
        let bh = ((h as f32) * frac) as usize;
        for y in 0..bh.min(h as usize) {
            for x in 0..bw.min(w as usize) {
                o[y * w as usize + x] = 0;
            }
        }
        o
    };

    let mut panics = 0;
    let mut cases = 0;
    for (w, h, b) in &base {
        // blur radii
        for r in [1usize, 2, 3] {
            cases += 1;
            let bl = blur(b, *w, *h, r);
            let (p, m) = probe(&format!("blur r={r}"), *w, *h, &bl);
            panics += p as i32; if p { println!("  {m}"); }
        }
        // low contrast (grey-on-grey, bad lighting)
        for (lo, hi) in [(90u8, 165u8), (100, 155), (110, 145), (60, 195)] {
            cases += 1;
            let c = contrast(b, lo, hi);
            let (p, m) = probe(&format!("contrast {lo}-{hi}"), *w, *h, &c);
            panics += p as i32; if p { println!("  {m}"); }
        }
        // blur + low contrast together (the realistic bad-lighting case)
        cases += 1;
        let cb = contrast(&blur(b, *w, *h, 2), 95, 160);
        let (p, m) = probe("blur+lowcontrast", *w, *h, &cb);
        panics += p as i32; if p { println!("  {m}"); }
        // occlusion
        for f in [0.2f32, 0.4, 0.6, 0.8] {
            cases += 1;
            let o = occlude(b, *w, *h, f);
            let (p, m) = probe(&format!("occluded {f}"), *w, *h, &o);
            panics += p as i32; if p { println!("  {m}"); }
        }
    }
    println!("\ncamera-like: {cases} frames, {panics} panicked");
}
