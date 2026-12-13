//! End-to-end tests for the safe core API.

use vqrlib_core::*;

fn roundtrip(data: Vec<u8>, cfg: EncodeConfig, scheme: Scheme) -> Vec<u8> {
    let sender = Sender::new(data.clone(), cfg).expect("sender");
    let mut rx = Receiver::with_scheme(scheme);
    let mut outcome = PushOutcome::Skipped;
    for i in 0..sender.frame_count() {
        outcome = rx.push_wire_frame(sender.wire_frame(i).unwrap()).unwrap();
        if outcome.is_complete() {
            break;
        }
    }
    assert!(outcome.is_complete(), "transfer never completed");
    rx.take_data().expect("payload")
}

#[test]
fn fast_scheme_roundtrips_small_payload() {
    let data = b"hello vqrlib".to_vec();
    assert_eq!(roundtrip(data.clone(), EncodeConfig::default(), Scheme::Fast), data);
}

#[test]
fn compat_scheme_roundtrips_against_go_wire_format() {
    let data = b"payload that must stay go-compatible".to_vec();
    let cfg = EncodeConfig::go_compatible(48);
    assert_eq!(roundtrip(data.clone(), cfg, Scheme::Compat), data);
}

#[test]
fn survives_reordering() {
    let data: Vec<u8> = (0..2000u32).map(|i| (i % 251) as u8).collect();
    let sender = Sender::new(data.clone(), EncodeConfig::default()).unwrap();
    let mut rx = Receiver::with_scheme(Scheme::Fast);
    let mut idx: Vec<usize> = (0..sender.frame_count()).collect();
    idx.reverse(); // worst-case ordering
    let mut done = false;
    for &i in &idx {
        if rx.push_wire_frame(sender.wire_frame(i).unwrap()).unwrap().is_complete() {
            done = true;
            break;
        }
    }
    assert!(done);
    assert_eq!(rx.data().unwrap(), &data[..]);
}

#[test]
fn survives_frame_loss_when_redundancy_is_high() {
    let data: Vec<u8> = (0..1500u32).map(|i| (i % 97) as u8).collect();
    let cfg = EncodeConfig {
        redundancy: 1.5,
        ..Default::default()
    };
    let sender = Sender::new(data.clone(), cfg).unwrap();
    let mut rx = Receiver::with_scheme(Scheme::Fast);
    // Drop every 3rd frame.
    for i in (0..sender.frame_count()).step_by(3) {
        let _ = rx.push_wire_frame(sender.wire_frame(i).unwrap());
    }
    assert!(rx.is_complete(), "high-redundancy transfer should survive 2/3 frame loss");
    assert_eq!(rx.data().unwrap(), &data[..]);
}

#[test]
fn ignores_duplicate_frames() {
    let data = b"duplicate me".to_vec();
    let sender = Sender::new(data.clone(), EncodeConfig::default()).unwrap();
    let mut rx = Receiver::with_scheme(Scheme::Fast);
    for _ in 0..5 {
        for i in 0..sender.frame_count() {
            let _ = rx.push_wire_frame(sender.wire_frame(i).unwrap());
        }
    }
    assert!(rx.is_complete());
    assert_eq!(rx.data().unwrap(), &data[..]);
}

#[test]
fn foreign_bytes_are_skipped_not_fatal() {
    let data = b"ignore the noise".to_vec();
    let sender = Sender::new(data.clone(), EncodeConfig::default()).unwrap();
    let mut rx = Receiver::with_scheme(Scheme::Fast);
    for _ in 0..10 {
        assert_eq!(
            rx.push_wire_frame(b"https://example.com/not-a-txqr-frame").unwrap(),
            PushOutcome::Skipped
        );
    }
    for i in 0..sender.frame_count() {
        let _ = rx.push_wire_frame(sender.wire_frame(i).unwrap());
    }
    assert!(rx.is_complete());
    assert_eq!(rx.foreign_frames(), 10);
    assert_eq!(rx.data().unwrap(), &data[..]);
}

#[test]
fn mixing_two_transfers_is_rejected() {
    // A needs many frames so we can stop it mid-flight; B has a different total so
    // its header cannot be mistaken for A's. Compression is off so the 5 KB payload
    // is not squeezed down into a single frame.
    let a = Sender::new(
        vec![0xA5u8; 5000],
        EncodeConfig {
            compressed: false,
            ..Default::default()
        },
    )
    .unwrap();
    let b = Sender::new(b"a completely different and shorter transfer".to_vec(), EncodeConfig::default()).unwrap();
    assert!(a.frame_count() > 2, "test needs a multi-frame transfer A");

    let mut rx = Receiver::with_scheme(Scheme::Fast);
    for i in 0..a.frame_count() / 2 {
        let _ = rx.push_wire_frame(a.wire_frame(i).unwrap());
    }
    assert!(!rx.is_complete());

    let err = rx.push_wire_frame(b.wire_frame(0).unwrap()).unwrap_err();
    assert!(matches!(err, Error::ParamsChanged), "got {err:?}");

    // The receiver must still be usable for A afterwards -- the foreign frame was
    // rejected, not absorbed.
    for i in 0..a.frame_count() {
        let _ = rx.push_wire_frame(a.wire_frame(i).unwrap());
    }
    assert!(rx.is_complete());
    assert_eq!(rx.data().unwrap(), &[0xA5u8; 5000][..]);
}

#[test]
fn rendered_image_scans_back_through_the_receiver() {
    // The render -> grayscale -> scan path must be self-consistent, which is what
    // a real screen-to-camera loop depends on.
    let data = b"render and scan me".to_vec();
    let sender = Sender::new(data.clone(), EncodeConfig::default()).unwrap();
    let mut rx = Receiver::with_scheme(Scheme::Fast);
    let mut done = false;
    for i in 0..sender.frame_count() {
        let img = sender.render_gray(i).unwrap();
        assert_eq!(img.bytes.len(), (img.width * img.height) as usize);
        if rx.push_gray(img.width, img.height, &img.bytes).unwrap().is_complete() {
            done = true;
            break;
        }
    }
    assert!(done, "rendered grayscale frames never completed the transfer");
    assert_eq!(rx.data().unwrap(), &data[..]);
}

#[test]
fn rgba_render_scans_back_too() {
    let data = b"rgba path".to_vec();
    let sender = Sender::new(data.clone(), EncodeConfig::default()).unwrap();
    let mut rx = Receiver::with_scheme(Scheme::Fast);
    let mut done = false;
    for i in 0..sender.frame_count() {
        let img = sender.render_rgba(i).unwrap();
        assert_eq!(img.channels, 4);
        if rx.push_rgba(img.width, img.height, &img.bytes).unwrap().is_complete() {
            done = true;
            break;
        }
    }
    assert!(done);
    assert_eq!(rx.data().unwrap(), &data[..]);
}

#[test]
fn png_render_scans_back_too() {
    let data = b"png path".to_vec();
    let sender = Sender::new(data.clone(), EncodeConfig::default()).unwrap();
    let mut rx = Receiver::with_scheme(Scheme::Fast);
    let mut done = false;
    for i in 0..sender.frame_count() {
        let png = sender.render_png(i).unwrap();
        assert_eq!(&png[..8], b"\x89PNG\r\n\x1a\n");
        if rx.push_encoded_image(&png).unwrap().is_complete() {
            done = true;
            break;
        }
    }
    assert!(done);
    assert_eq!(rx.data().unwrap(), &data[..]);
}

#[test]
fn gif_roundtrips_offline() {
    let data: Vec<u8> = b"gif transfer ".repeat(64);
    let sender = Sender::new(data.clone(), EncodeConfig::default()).unwrap();
    let gif = sender.gif_bytes().unwrap();
    assert_eq!(&gif[..6], b"GIF89a");

    let path = std::env::temp_dir().join("vqrlib_core_test.gif");
    sender.save_gif(&path).unwrap();

    let back = txqr::qr::decode_file(&path).unwrap();
    assert_eq!(back.unwrap(), data);
    let _ = std::fs::remove_file(&path);
}

#[test]
fn progress_is_monotonic_and_bounded() {
    let data: Vec<u8> = (0..3000u32).map(|i| i as u8).collect();
    let sender = Sender::new(data, EncodeConfig::default()).unwrap();
    let mut rx = Receiver::with_scheme(Scheme::Fast);
    let mut last = -1.0f32;
    for i in 0..sender.frame_count() {
        let _ = rx.push_wire_frame(sender.wire_frame(i).unwrap());
        let p = rx.progress();
        assert!(p >= last, "progress went backwards: {p} < {last}");
        assert!((0.0..=1.0).contains(&p));
        last = p;
    }
    assert_eq!(rx.progress(), 1.0);
}

#[test]
fn reset_clears_state_for_a_new_transfer() {
    let d1 = b"first payload".to_vec();
    let s1 = Sender::new(d1.clone(), EncodeConfig::default()).unwrap();
    let mut rx = Receiver::with_scheme(Scheme::Fast);
    for i in 0..s1.frame_count() {
        let _ = rx.push_wire_frame(s1.wire_frame(i).unwrap());
    }
    assert!(rx.is_complete());
    rx.reset();
    assert!(!rx.is_complete());
    assert_eq!(rx.progress(), 0.0);
    assert!(rx.data().is_none());

    // Now a second transfer on the same receiver must work cleanly.
    let d2 = b"second payload".to_vec();
    let s2 = Sender::new(d2.clone(), EncodeConfig::default()).unwrap();
    for i in 0..s2.frame_count() {
        let _ = rx.push_wire_frame(s2.wire_frame(i).unwrap());
    }
    assert_eq!(rx.data().unwrap(), &d2[..]);
}

#[test]
fn rejects_bad_config() {
    assert!(Sender::new(b"x".to_vec(), EncodeConfig { chunk_len: 0, ..Default::default() }).is_err());
    assert!(Sender::new(
        b"x".to_vec(),
        EncodeConfig { redundancy: f32::NAN, ..Default::default() }
    )
    .is_err());
    assert!(Sender::new(
        b"x".to_vec(),
        EncodeConfig { scale: 0, ..Default::default() }
    )
    .is_err());
}

#[test]
fn index_out_of_range_is_reported() {
    let s = Sender::new(b"tiny".to_vec(), EncodeConfig::default()).unwrap();
    let n = s.frame_count() as i64;
    let err = s.wire_frame(s.frame_count()).unwrap_err();
    assert_eq!(err, Error::IndexOutOfRange { index: n, len: n });
}

#[test]
fn scheme_code_roundtrip() {
    for s in [Scheme::Fast, Scheme::Compat] {
        assert_eq!(Scheme::from_code(s.to_code()), s);
        assert_eq!(Scheme::parse(s.as_str()).unwrap(), s);
    }
    assert!(Scheme::parse("bogus").is_err());
}

#[test]
fn ec_level_codes_roundtrip() {
    for l in [
        ErrorCorrectionLevel::L,
        ErrorCorrectionLevel::M,
        ErrorCorrectionLevel::Q,
        ErrorCorrectionLevel::H,
    ] {
        assert_eq!(ErrorCorrectionLevel::from_code(l.to_code()), l);
    }
}

#[test]
fn compression_shrinks_compressible_payloads() {
    let plain = b"a".repeat(4000);
    let on = Sender::new(
        plain.clone(),
        EncodeConfig {
            compressed: true,
            ..Default::default()
        },
    )
    .unwrap();
    let off = Sender::new(
        plain.clone(),
        EncodeConfig {
            compressed: false,
            ..Default::default()
        },
    )
    .unwrap();
    assert!(
        on.wire_payload_len() < off.wire_payload_len(),
        "compression should shrink a repetitive payload: {} vs {}",
        on.wire_payload_len(),
        off.wire_payload_len()
    );
    assert_eq!(roundtrip(plain.clone(), EncodeConfig { compressed: true, ..Default::default() }, Scheme::Fast), plain);
}

#[test]
fn downscale_gray_shrinks_and_preserves_shape() {
    let buf = vec![128u8; 100 * 50];
    let (tw, th, tbuf) = downscale_gray(&buf, 100, 50, 50);
    assert_eq!((tw, th), (50, 25));
    assert_eq!(tbuf.len(), 50 * 25);
    assert!(tbuf.iter().all(|&v| v == 128));

    // No-op when already small enough, or when the target is unset.
    let (nw, nh, nbuf) = downscale_gray(&buf, 100, 50, 200);
    assert_eq!((nw, nh), (100, 50));
    assert_eq!(nbuf.len(), buf.len());

    let (zw, zh, zbuf) = downscale_gray(&buf, 100, 50, 0);
    assert_eq!((zw, zh), (100, 50));
    assert_eq!(zbuf.len(), buf.len());

    // A hard black/white edge must average, not alias to a single sample.
    let mut edge = vec![0u8; 40 * 40];
    for y in 0..40 {
        for x in 20..40 {
            edge[y * 40 + x] = 255;
        }
    }
    let (_, _, ebuf) = downscale_gray(&edge, 40, 40, 20);
    // The column straddling the edge should land between 0 and 255, proving averaging.
    let straddling = ebuf[0]; // first pixel of the row, x=0 -> source x 0..2 = black
    assert_eq!(straddling, 0);
    let mid = ebuf[9]; // x=9 -> source x 18..20, still black
    assert_eq!(mid, 0);
    let across = ebuf[10]; // x=10 -> source x 20..22, white
    assert_eq!(across, 255);
}

// ---------------------------------------------------------------------------
// Scheme mismatch must be survivable, never a panic.
//
// Reported from a real device: a COMPAT-encoded QR scanned by a receiver set to
// FAST (RaptorQ). txqr derives slice bounds from the frame header, so a frame
// from the other scheme makes it slice past the end:
//   "range end index 40 out of range for slice of length 28"
// That used to unwind through FFI and surface as
//   "VqrReceiver.pushGray: panic inside vqrlib".
// ---------------------------------------------------------------------------

fn mismatch_sender(scheme: Scheme) -> Sender {
    Sender::new(
        b"cross-scheme payload".to_vec(),
        EncodeConfig {
            scheme,
            chunk_len: 40,
            scale: 6,
            ..Default::default()
        },
    )
    .unwrap()
}

#[test]
fn compat_frames_into_fast_receiver_are_skipped_not_a_panic() {
    let tx = mismatch_sender(Scheme::Compat);
    let mut rx = Receiver::with_scheme(Scheme::Fast);
    for i in 0..tx.frame_count() {
        let o = rx
            .push_wire_frame(tx.wire_frame(i).unwrap())
            .expect("must not error");
        assert_eq!(o, PushOutcome::Skipped, "cross-scheme frame must be skipped");
    }
    assert!(!rx.is_complete());
    assert!(rx.panic_frames() > 0, "the contained panic must be counted");
    assert!(
        rx.last_panic().unwrap().contains("range end"),
        "the panic message must be preserved for diagnostics, got {:?}",
        rx.last_panic()
    );
}

#[test]
fn compat_qr_images_into_fast_receiver_are_survivable() {
    // The camera path: render the wrong-scheme QR, scan it as grayscale.
    let tx = mismatch_sender(Scheme::Compat);
    let mut rx = Receiver::with_scheme(Scheme::Fast);
    for i in 0..tx.frame_count().min(6) {
        let g = tx.render_gray(i).unwrap();
        let o = rx.push_gray(g.width, g.height, &g.bytes).unwrap();
        assert_ne!(o, PushOutcome::Complete);
    }
    assert!(!rx.is_complete());
}

#[test]
fn fast_frames_into_compat_receiver_are_skipped() {
    let tx = mismatch_sender(Scheme::Fast);
    let mut rx = Receiver::with_scheme(Scheme::Compat);
    for i in 0..tx.frame_count() {
        assert_eq!(
            rx.push_wire_frame(tx.wire_frame(i).unwrap()).unwrap(),
            PushOutcome::Skipped
        );
    }
}

#[test]
fn receiver_recovers_after_a_cross_scheme_panic() {
    // Poison it with the wrong scheme, then feed it correctly-schemed frames:
    // the decoder rebuild must let the real transfer complete cleanly.
    let bad = mismatch_sender(Scheme::Compat);
    let good = mismatch_sender(Scheme::Fast);

    let mut rx = Receiver::with_scheme(Scheme::Fast);
    rx.push_wire_frame(bad.wire_frame(0).unwrap()).unwrap();
    assert!(rx.panic_frames() > 0);

    for i in 0..good.frame_count() {
        let o = rx.push_wire_frame(good.wire_frame(i).unwrap()).unwrap();
        if o.is_complete() {
            assert_eq!(rx.take_data().unwrap(), b"cross-scheme payload");
            return;
        }
    }
    panic!("receiver did not recover and complete after the contained panic");
}

// --- vqrlib envelope: brotli compression + sender-suggested filename -------

#[test]
fn brotli_and_filename_roundtrip_through_qr() {
    let data: Vec<u8> = (0..8000u32).map(|i| (i % 7) as u8).collect(); // highly compressible
    let cfg = EncodeConfig {
        brotli: true,
        filename: Some("quarterly report.txt".into()),
        ..Default::default()
    };
    let sender = Sender::new(data.clone(), cfg).unwrap();
    // Compression must actually reduce what crosses the air gap.
    assert!(sender.wire_payload_len() < sender.payload_len());

    let mut rx = Receiver::with_scheme(Scheme::Fast);
    let mut done = false;
    for i in 0..sender.frame_count() {
        if rx.push_wire_frame(sender.wire_frame(i).unwrap()).unwrap().is_complete() {
            done = true;
            break;
        }
    }
    assert!(done);
    assert_eq!(rx.data().unwrap(), &data[..]);
    assert_eq!(rx.filename(), Some("quarterly report.txt"));
}

#[test]
fn filename_without_compression_roundtrips() {
    let data = b"plain bytes, named file".to_vec();
    let cfg = EncodeConfig {
        filename: Some("notes.md".into()),
        ..Default::default()
    };
    let sender = Sender::new(data.clone(), cfg).unwrap();
    let mut rx = Receiver::with_scheme(Scheme::Fast);
    let mut done = false;
    for i in 0..sender.frame_count() {
        if rx.push_wire_frame(sender.wire_frame(i).unwrap()).unwrap().is_complete() {
            done = true;
            break;
        }
    }
    assert!(done);
    assert_eq!(rx.data().unwrap(), &data[..]);
    assert_eq!(rx.filename(), Some("notes.md"));
}

#[test]
fn legacy_sender_has_no_filename() {
    let data = b"legacy transfer".to_vec();
    let sender = Sender::new(data.clone(), EncodeConfig::default()).unwrap();
    let mut rx = Receiver::with_scheme(Scheme::Fast);
    let mut done = false;
    for i in 0..sender.frame_count() {
        if rx.push_wire_frame(sender.wire_frame(i).unwrap()).unwrap().is_complete() {
            done = true;
            break;
        }
    }
    assert!(done);
    assert_eq!(rx.data().unwrap(), &data[..]);
    assert_eq!(rx.filename(), None);
}

#[test]
fn reset_clears_filename() {
    let data = b"named".to_vec();
    let sender = Sender::new(data, EncodeConfig { filename: Some("a.txt".into()), ..Default::default() }).unwrap();
    let mut rx = Receiver::with_scheme(Scheme::Fast);
    for i in 0..sender.frame_count() {
        if rx.push_wire_frame(sender.wire_frame(i).unwrap()).unwrap().is_complete() {
            break;
        }
    }
    assert_eq!(rx.filename(), Some("a.txt"));
    rx.reset();
    assert_eq!(rx.filename(), None);
}

// ---- Multi-QR (push_gray_multi) -------------------------------------------

/// Stack two rendered grayscale codes side by side into one image, with a
/// white separator, mimicking a multi-channel sender screen.
fn hstack_gray(a: &RenderedImage, b: &RenderedImage) -> (u32, u32, Vec<u8>) {
    let gap = 24u32;
    let w = a.width + gap + b.width;
    let h = a.height.max(b.height);
    let mut out = vec![255u8; (w * h) as usize];
    for (img, x0) in [(a, 0u32), (b, a.width + gap)] {
        for y in 0..img.height {
            let row = (y * w + x0) as usize;
            let src = (y * img.width) as usize;
            out[row..row + img.width as usize]
                .copy_from_slice(&img.bytes[src..src + img.width as usize]);
        }
    }
    (w, h, out)
}

#[test]
fn multi_push_ingests_two_qr_codes_in_one_frame() {
    // A payload big enough to span many frames.
    let data: Vec<u8> = (0..20_000).map(|i| (i * 7 % 251) as u8).collect();
    let sender = Sender::new(data, EncodeConfig::default()).unwrap();
    let fc = sender.frame_count();
    assert!(fc >= 4, "need several frames for a meaningful test, got {fc}");

    let a = sender.render_gray(0).unwrap();
    let b = sender.render_gray(fc / 2).unwrap();
    let (w, h, combined) = hstack_gray(&a, &b);

    let mut rx = Receiver::with_scheme(Scheme::Fast);
    let outcome = rx.push_gray_multi(w, h, &combined, 2).unwrap();
    assert!(
        !matches!(outcome, PushOutcome::Skipped),
        "both codes are vqrlib frames; outcome should be Accepted"
    );
    assert_eq!(
        rx.received_chunks(),
        2,
        "a single push must ingest BOTH codes in the frame"
    );
}

#[test]
fn multi_push_respects_max_codes() {
    let data: Vec<u8> = (0..20_000).map(|i| (i * 3 % 251) as u8).collect();
    let sender = Sender::new(data, EncodeConfig::default()).unwrap();
    let fc = sender.frame_count();
    let a = sender.render_gray(0).unwrap();
    let b = sender.render_gray(fc / 2).unwrap();
    let (w, h, combined) = hstack_gray(&a, &b);

    let mut rx = Receiver::with_scheme(Scheme::Fast);
    rx.push_gray_multi(w, h, &combined, 1).unwrap();
    assert_eq!(rx.received_chunks(), 1, "max_codes=1 must ingest only one");
}

#[test]
fn two_phase_shifted_channels_complete_together() {
    // Simulates the multi-channel sender: channel 0 shows frame `tick`,
    // channel 1 the same loop phase-shifted by half. Both are stacked into
    // one camera frame and pushed with max_codes=2.
    let data: Vec<u8> = (0..5_000).map(|i| (i * 11 % 253) as u8).collect();
    let sender = Sender::new(data.clone(), EncodeConfig::default()).unwrap();
    let fc = sender.frame_count();
    let off = fc / 2;

    let mut rx = Receiver::with_scheme(Scheme::Fast);
    let mut done = false;
    for tick in 0..fc * 2 {
        let a = sender.render_gray(tick % fc).unwrap();
        let b = sender.render_gray((tick + off) % fc).unwrap();
        let (w, h, combined) = hstack_gray(&a, &b);
        if rx.push_gray_multi(w, h, &combined, 2).unwrap().is_complete() {
            done = true;
            break;
        }
    }
    assert!(done, "two phase-shifted channels never completed");
    assert_eq!(rx.data().unwrap(), &data[..]);
}

#[test]
fn receiver_learns_chunk_len_from_first_genuine_frame() {
    let cfg = EncodeConfig { chunk_len: 64, ..Default::default() };
    let sender = Sender::new(b"learn the chunk size".to_vec(), cfg).unwrap();

    let mut rx = Receiver::with_scheme(Scheme::Fast);
    assert_eq!(rx.chunk_len(), 0, "unknown before any frame is ingested");
    rx.push_wire_frame(sender.wire_frame(0).unwrap()).unwrap();
    assert_eq!(rx.chunk_len(), 64, "header of the first frame teaches chunk_len");

    // Foreign junk must never teach a wrong chunk size.
    let mut rx2 = Receiver::with_scheme(Scheme::Fast);
    let _ = rx2.push_wire_frame(b"https://example.com/pay|1");
    assert_eq!(rx2.chunk_len(), 0);

    // reset() forgets it (a new transfer may use a different chunk size).
    rx.reset();
    assert_eq!(rx.chunk_len(), 0);
}
