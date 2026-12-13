//! What actually happens when the SENDER and RECEIVER disagree on scheme?
//! (User-reported: a COMPAT QR fed into a RaptorQ/Fast decoder panicked.)
//!   cargo run -p vqrlib-core --example scheme_mismatch --release

use vqrlib_core::{EncodeConfig, Receiver, Scheme, Sender};

fn probe(label: &str, f: impl FnOnce() -> vqrlib_core::Result<vqrlib_core::PushOutcome>) {
    let r = std::panic::catch_unwind(std::panic::AssertUnwindSafe(f));
    match r {
        Ok(Ok(o)) => println!("  {label:38} -> ok ({o:?})"),
        Ok(Err(e)) => println!("  {label:38} -> err ({e})"),
        Err(e) => {
            let m = e
                .downcast_ref::<String>()
                .cloned()
                .or_else(|| e.downcast_ref::<&str>().map(|s| s.to_string()))
                .unwrap_or_else(|| "<non-string>".into());
            println!("  {label:38} -> *** PANIC *** {m}");
        }
    }
}

fn main() {
    std::panic::set_hook(Box::new(|_| {}));
    let payload = b"scheme mismatch probe".to_vec();

    for (tx_scheme, rx_scheme, name) in [
        (Scheme::Compat, Scheme::Fast, "COMPAT sender -> FAST(raptor) receiver"),
        (Scheme::Fast, Scheme::Compat, "FAST sender   -> COMPAT receiver"),
        (Scheme::Compat, Scheme::Compat, "COMPAT -> COMPAT (control)"),
        (Scheme::Fast, Scheme::Fast, "FAST -> FAST (control)"),
    ] {
        println!("\n=== {name} ===");
        let tx = Sender::new(
            payload.clone(),
            EncodeConfig { scheme: tx_scheme, chunk_len: 40, scale: 6, ..Default::default() },
        )
        .unwrap();

        // (a) wire-level: feed the protocol bytes straight in
        let mut rx = Receiver::with_scheme(rx_scheme);
        probe("push_wire_frame (all frames)", || {
            for i in 0..tx.frame_count() {
                let o = rx.push_wire_frame(tx.wire_frame(i)?)?;
                if o.is_complete() { return Ok(o); }
            }
            Ok(vqrlib_core::PushOutcome::Skipped)
        });

        // (b) image-level: render the QR and scan it (this is the camera path)
        let mut rx2 = Receiver::with_scheme(rx_scheme);
        let mut panicked = false;
        for i in 0..tx.frame_count().min(6) {
            let g = tx.render_gray(i).unwrap();
            let r = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                rx2.push_gray(g.width, g.height, &g.bytes)
            }));
            match r {
                Ok(Ok(o)) => {
                    if o.is_complete() { break; }
                }
                Ok(Err(e)) => { println!("  push_gray frame {i:3}                  -> err ({e})"); break; }
                Err(e) => {
                    let m = e.downcast_ref::<String>().cloned()
                        .or_else(|| e.downcast_ref::<&str>().map(|s| s.to_string()))
                        .unwrap_or_else(|| "<non-string>".into());
                    println!("  push_gray frame {i:3}                  -> *** PANIC *** {m}");
                    panicked = true;
                    break;
                }
            }
        }
        if !panicked {
            println!("  push_gray (camera path)                    -> contained, missed={} panic={}",
                rx2.missed_frames(), rx2.panic_frames());
        }
    }
}
