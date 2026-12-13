//! Round-trip tests for the `fast_qr` backend (QrBackend::Fast / turbo config):
//! the wire format is backend-independent, so a turbo-encoded transfer must
//! decode through a default (robust) receiver and vice versa.

use vqrlib_core::{DecodeConfig, EncodeConfig, QrBackend, Receiver, Scheme, Sender};

fn random_payload(len: usize) -> Vec<u8> {
    // Deterministic xorshift fill — no rand dependency, reproducible failures.
    let mut s = 0x2545F4914F6CDD1Du64;
    (0..len)
        .map(|_| {
            s ^= s << 13;
            s ^= s >> 7;
            s ^= s << 17;
            (s >> 24) as u8
        })
        .collect()
}

fn roundtrip(data: Vec<u8>, send: EncodeConfig, scheme: Scheme) {
    let sender = Sender::new(data.clone(), send).expect("encode failed");
    assert!(sender.frame_count() > 0);
    let mut rx = Receiver::new(DecodeConfig::new(scheme));
    for i in 0..sender.frame_count() {
        let gray = sender.render_gray(i).expect("render");
        rx.push_gray(gray.width, gray.height, gray.bytes.as_slice())
            .expect("push");
    }
    assert!(rx.is_complete(), "transfer did not complete");
    assert_eq!(rx.take_data().expect("data"), data);
}

/// The headline case: turbo (fast_qr, v40/EC-L, ~2.9 KB/frame) encodes fast
/// and a plain receiver decodes it. Incompressible payload so every frame is
/// a real dense v40 code.
#[test]
fn turbo_roundtrip() {
    let data = random_payload(64 * 1024);
    roundtrip(data, EncodeConfig::turbo(), Scheme::Fast);
}

/// Cross-backend interop both ways: robust sender -> fast receiver.
#[test]
fn robust_sender_fast_receiver() {
    let data = random_payload(8 * 1024);
    roundtrip(data, EncodeConfig::default(), Scheme::Fast);
}

/// Turbo frames are genuinely dense: with chunk_len 1800 the codes must reach
/// high QR versions (v40 = 177 modules), i.e. the "biggest QR that holds the
/// most data" path is actually exercised.
#[test]
fn turbo_frames_are_max_density() {
    let data = random_payload(200 * 1024);
    let sender = Sender::new(data, EncodeConfig::turbo()).unwrap();
    let widest = sender
        .matrix(0)
        .unwrap()
        .iter()
        .map(|row| row.len())
        .max()
        .unwrap();
    assert!(
        widest >= 177,
        "expected v40-sized codes (177 modules), got {widest}"
    );
    // 200 KiB / 2930 B per frame ≈ 70 source frames; redundancy 0.5 → ~105.
    assert!(sender.frame_count() >= 50);
}

/// The fast backend flag is what distinguishes the two configs.
#[test]
fn backend_flag_plumbs_through() {
    assert_eq!(EncodeConfig::turbo().qr_backend, QrBackend::Fast);
    assert_eq!(EncodeConfig::default().qr_backend, QrBackend::Robust);
    assert_eq!(QrBackend::Fast.to_code(), 1);
    assert_eq!(QrBackend::from_code(1), QrBackend::Fast);
    assert_eq!(QrBackend::from_code(99), QrBackend::Robust);
    assert_eq!(QrBackend::parse("FAST").unwrap(), QrBackend::Fast);
    // Scheme is untouched by the backend choice.
    assert_eq!(EncodeConfig::turbo().scheme, Scheme::Fast);
}
