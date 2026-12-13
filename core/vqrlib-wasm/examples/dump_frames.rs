//! Dumps sender frames for the web receiver end-to-end test (see
//! web/test-e2e.js). Output format:
//!   u32 payload_len | payload bytes
//!   u32 filename_len | filename bytes (UTF-8; 0 when no filename suggested)
//!   then per frame: u32 width | u32 height | u32 len | gray bytes
//!
//! argv[2] (optional): suggested filename to encode in the envelope.

use std::io::Write;

use vqrlib_core::{EncodeConfig, Sender};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let payload = b"end-to-end check through the embedded wasm receiver".to_vec();
    let filename = std::env::args().nth(2);
    let cfg = EncodeConfig {
        brotli: true,
        filename: filename.clone(),
        ..Default::default()
    };
    let sender = Sender::new(payload.clone(), cfg)?;

    let mut out: Vec<u8> = Vec::new();
    out.extend_from_slice(&(payload.len() as u32).to_le_bytes());
    out.extend_from_slice(&payload);
    let name = filename.unwrap_or_default();
    out.extend_from_slice(&(name.len() as u32).to_le_bytes());
    out.extend_from_slice(name.as_bytes());
    for i in 0..sender.frame_count() {
        let img = sender.render_gray(i)?;
        out.extend_from_slice(&(img.width).to_le_bytes());
        out.extend_from_slice(&(img.height).to_le_bytes());
        out.extend_from_slice(&(img.bytes.len() as u32).to_le_bytes());
        out.extend_from_slice(&img.bytes);
    }

    let path = std::env::args().nth(1).unwrap_or_else(|| "frames.bin".to_string());
    std::fs::File::create(&path)?.write_all(&out)?;
    eprintln!("wrote {} frames + {} payload bytes (+ filename {:?}) to {path}",
        sender.frame_count(), payload.len(), name);
    Ok(())
}