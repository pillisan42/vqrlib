//! Fuzz push_wire_frame with malformed protocol bytes.
//! A random real-world QR can accidentally look like "digits/digits/..." and get
//! parsed as a vqrlib frame header, driving absurd chunk counts into txqr.
//!   cargo run -p vqrlib-core --example wire_fuzz --release

use vqrlib_core::Receiver;

fn main() {
    std::panic::set_hook(Box::new(|_| {}));
    let mut seed: u32 = 0xdead_beef;
    let mut rnd = move || {
        seed = seed.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
        (seed >> 16) as u8
    };

    let mut panics = 0;
    let mut errs = 0;
    let mut oks = 0;
    let mut sample = String::new();

    // 1. Structured-but-absurd headers: "<block>/<total>|<payload>"
    let digits: &[u8] = b"0123456789";
    for trial in 0..4000 {
        let a = (rnd() as usize) % 100000;
        let b = (rnd() as usize) % 100000;
        let plen = (rnd() as usize) % 64;
        let mut s = format!("{}/{}", a, b);
        if rnd() % 2 == 0 {
            s.push('|');
            for _ in 0..plen {
                s.push(digits[(rnd() as usize) % 10] as char);
            }
        }
        let mut rx = Receiver::with_scheme(vqrlib_core::Scheme::Fast);
        let r = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            rx.push_wire_frame(s.as_bytes())
        }));
        match r {
            Ok(Ok(_)) => oks += 1,
            Ok(Err(_)) => errs += 1,
            Err(e) => {
                panics += 1;
                if sample.is_empty() {
                    let m = e
                        .downcast_ref::<String>()
                        .cloned()
                        .or_else(|| e.downcast_ref::<&str>().map(|s| s.to_string()))
                        .unwrap_or_else(|| "<non-string>".into());
                    sample = format!("trial {trial} input={s:?} -> {m}");
                }
            }
        }
    }

    // 2. Pure random bytes
    for _ in 0..4000 {
        let n = (rnd() as usize) % 128;
        let b: Vec<u8> = (0..n).map(|_| rnd()).collect();
        let mut rx = Receiver::with_scheme(vqrlib_core::Scheme::Fast);
        let r = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            rx.push_wire_frame(&b)
        }));
        match r {
            Ok(Ok(_)) => oks += 1,
            Ok(Err(_)) => errs += 1,
            Err(e) => {
                panics += 1;
                if sample.is_empty() {
                    let m = e
                        .downcast_ref::<String>()
                        .cloned()
                        .or_else(|| e.downcast_ref::<&str>().map(|s| s.to_string()))
                        .unwrap_or_else(|| "<non-string>".into());
                    sample = format!("random -> {m} (len {})", b.len());
                }
            }
        }
    }

    // 3. COMPAT scheme (base64 path) with malformed base64
    for _ in 0..4000 {
        let n = (rnd() as usize) % 96;
        let chars: Vec<u8> = (0..n)
            .map(|_| b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/="[(rnd() as usize) % 65])
            .collect();
        let s = format!("{}/{}", (rnd() as usize) % 999, (rnd() as usize) % 999);
        let mut b = s.into_bytes();
        b.push(b'|');
        b.extend_from_slice(&chars);
        let mut rx = Receiver::with_scheme(vqrlib_core::Scheme::Compat);
        let r = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            rx.push_wire_frame(&b)
        }));
        match r {
            Ok(Ok(_)) => oks += 1,
            Ok(Err(_)) => errs += 1,
            Err(e) => {
                panics += 1;
                if sample.is_empty() {
                    let m = e
                        .downcast_ref::<String>()
                        .cloned()
                        .or_else(|| e.downcast_ref::<&str>().map(|s| s.to_string()))
                        .unwrap_or_else(|| "<non-string>".into());
                    sample = format!("compat -> {m}");
                }
            }
        }
    }

    println!("wire_fuzz: ok={oks} err={errs} PANIC={panics}");
    if !sample.is_empty() {
        println!("first panic: {sample}");
    }
}
