//! Reproduces the reported screen-capture failure:
//! "after ~15 s the capture dies with `screen capture failed: Descripteur non valide (0x80070006)`"
//!
//! Run: cargo run -p vqrlib-capture --example screen_loop

use std::time::{Duration, Instant};
use vqrlib_capture::screen::ScreenSource;
use vqrlib_core::FrameSource;

fn main() {
    let mut src = match ScreenSource::open(None) {
        Ok(s) => s,
        Err(e) => {
            eprintln!("cannot open screen source: {e}");
            std::process::exit(2);
        }
    };
    println!("opened: {}", src.description());

    let start = Instant::now();
    let mut ok = 0u32;
    let mut fail = 0u32;
    let mut first_fail_at: Option<Duration> = None;

    while start.elapsed() < Duration::from_secs(30) {
        match src.next_frame() {
            Ok(f) => {
                if let Some(fr) = f {
                    ok += 1;
                    if ok % 25 == 0 {
                        println!(
                            "  t={:5.1}s  ok={ok} fail={fail}  last frame {}x{}",
                            start.elapsed().as_secs_f32(),
                            fr.width,
                            fr.height
                        );
                    }
                }
            }
            Err(e) => {
                fail += 1;
                if first_fail_at.is_none() {
                    first_fail_at = Some(start.elapsed());
                    println!("  FIRST FAILURE at t={:.1}s: {e}", start.elapsed().as_secs_f32());
                }
                if fail >= 5 {
                    println!("  giving up after {fail} failures at t={:.1}s", start.elapsed().as_secs_f32());
                    break;
                }
            }
        }
        std::thread::sleep(Duration::from_millis(33));
    }

    println!("\nRESULT: ok={ok} fail={fail} first_failure={first_fail_at:?}");
    if fail > 0 {
        println!("REPRODUCED: screen capture degrades over time");
        std::process::exit(1);
    } else {
        println!("NOT REPRODUCED in 30s");
    }
}
