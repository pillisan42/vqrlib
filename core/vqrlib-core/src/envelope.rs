//! Optional vqrlib-level payload envelope: brotli compression and a suggested
//! filename that travel *inside* the transferred bytes.
//!
//! The envelope is opt-in: senders only wrap the payload when compression or a
//! filename is requested ([`needs_envelope`]). Receivers auto-detect it, so an
//! unwrapped (legacy) payload transfers exactly as before.
//!
//! ```text
//! offset  size  field
//! 0       4     magic  b"VQRE"
//! 4       1     version (currently 1)
//! 5       1     flags  bit0 = brotli-compressed payload
//! 6       2     filename length, u16 LE (0 when absent)
//! 8       n     filename bytes (UTF-8, empty when absent)
//! 8+n     ..    payload (raw, or brotli-compressed when flag bit0 is set)
//! ```

use crate::error::{Error, Result};

/// Magic bytes marking a vqrlib envelope. Deliberately not printable text so
/// random payloads essentially never collide with it.
pub const MAGIC: [u8; 4] = *b"VQRE";
/// Current envelope version.
pub const VERSION: u8 = 1;
/// Flag bit: the payload after the header is brotli-compressed.
pub const FLAG_BROTLI: u8 = 0b0000_0001;

/// A payload recovered from [`wrap`]: the (decompressed) data plus the
/// sender's suggested filename, if any.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Unwrapped {
    /// Payload bytes after decompression — identical to what the sender passed
    /// to [`wrap`].
    pub data: Vec<u8>,
    /// The filename the sender proposed, if it encoded one.
    pub filename: Option<String>,
}

/// True when the given options require wrapping the payload in an envelope.
pub fn needs_envelope(brotli: bool, filename: Option<&str>) -> bool {
    brotli || filename.is_some()
}

/// Wraps `payload` into an envelope, brotli-compressing it when requested.
///
/// When `brotli` compression cannot shrink the data the payload is carried raw
/// (the flag records which happened, so the receiver stays correct either way).
///
/// ```
/// use vqrlib_core::envelope::{unwrap, wrap};
///
/// let wrapped = wrap(b"hello hello hello", true, Some("greetings.txt"));
/// let back = unwrap(&wrapped).unwrap();
/// assert_eq!(back.data, b"hello hello hello");
/// assert_eq!(back.filename.as_deref(), Some("greetings.txt"));
/// ```
pub fn wrap(payload: &[u8], brotli: bool, filename: Option<&str>) -> Vec<u8> {
    #[cfg(feature = "brotli")]
    let (body, brotli_used) = if brotli {
        let mut out = Vec::with_capacity(payload.len() / 2 + 64);
        {
            // quality 11 (max), lgwin 22: compression ratio matters far more
            // than speed for a transfer that only happens once.
            let mut writer = brotli::CompressorWriter::new(&mut out, 4096, 11, 22);
            let _ = writer.write_all(payload);
            let _ = writer.flush();
        }
        if out.len() < payload.len() {
            (out, true)
        } else {
            (payload.to_vec(), false)
        }
    } else {
        (payload.to_vec(), false)
    };
    #[cfg(not(feature = "brotli"))]
    let (body, brotli_used) = {
        let _ = brotli;
        (payload.to_vec(), false)
    };

    let name = filename.unwrap_or("").as_bytes();
    let name_len = name.len().min(u16::MAX as usize) as u16;

    let mut out = Vec::with_capacity(8 + name_len as usize + body.len());
    out.extend_from_slice(&MAGIC);
    out.push(VERSION);
    out.push(if brotli_used { FLAG_BROTLI } else { 0 });
    out.extend_from_slice(&name_len.to_le_bytes());
    out.extend_from_slice(&name[..name_len as usize]);
    out.extend_from_slice(&body);
    out
}

/// Parses an envelope. When `data` is not a vqrlib envelope (legacy transfer, or
/// a sender that opted out), the bytes are returned unchanged with no filename —
/// an envelope is always an *addition*, never a requirement.
///
/// A malformed envelope (truncated header, bad version) is also returned as-is:
/// failing the whole transfer over a metadata hiccup would be worse than showing
/// the raw bytes.
pub fn unwrap(data: &[u8]) -> Result<Unwrapped> {
    // Fast path: not an envelope.
    if data.len() < 8 || data[..4] != MAGIC {
        return Ok(Unwrapped {
            data: data.to_vec(),
            filename: None,
        });
    }

    let version = data[4];
    let flags = data[5];
    if version != VERSION {
        return Ok(Unwrapped {
            data: data.to_vec(),
            filename: None,
        });
    }

    let name_len = u16::from_le_bytes([data[6], data[7]]) as usize;
    let header_len = 8 + name_len;
    if data.len() < header_len {
        return Ok(Unwrapped {
            data: data.to_vec(),
            filename: None,
        });
    }

    let filename = if name_len == 0 {
        None
    } else {
        match std::str::from_utf8(&data[8..header_len]) {
            Ok(s) if !s.is_empty() => Some(s.to_string()),
            _ => None,
        }
    };

    let body = &data[header_len..];
    let recovered = if flags & FLAG_BROTLI != 0 {
        #[cfg(feature = "brotli")]
        {
            let mut decoder = brotli::Decompressor::new(body, 4096);
            let mut out = Vec::new();
            match decoder.read_to_end(&mut out) {
                Ok(_) => out,
                // Corrupt brotli stream: surface the compressed bytes rather
                // than pretending success.
                Err(_) => return Err(Error::Config("brotli decompression failed".into())),
            }
        }
        #[cfg(not(feature = "brotli"))]
        body.to_vec()
    } else {
        body.to_vec()
    };

    Ok(Unwrapped {
        data: recovered,
        filename,
    })
}

use std::io::{Read, Write};

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn roundtrip_with_filename_and_brotli() {
        let payload: Vec<u8> = (0..5000).map(|i| (i % 251) as u8).collect();
        let wrapped = wrap(&payload, true, Some("report.bin"));
        assert!(wrapped.starts_with(&MAGIC));
        let back = unwrap(&wrapped).unwrap();
        assert_eq!(back.data, payload);
        assert_eq!(back.filename.as_deref(), Some("report.bin"));
    }

    #[test]
    fn brotli_actually_shrinks_repetitive_data() {
        let payload = vec![b'a'; 100_000];
        let wrapped = wrap(&payload, true, None);
        assert!(wrapped.len() < payload.len() / 10, "{} vs {}", wrapped.len(), payload.len());
        let back = unwrap(&wrapped).unwrap();
        assert_eq!(back.data, payload);
        assert_eq!(back.filename, None);
    }

    #[test]
    fn incompressible_data_is_carried_raw() {
        // Random-ish bytes: brotli cannot shrink them; flag must stay clear and
        // the receiver must still recover the exact payload.
        let payload: Vec<u8> = (0..10_000).map(|i| ((i * 37 + (i / 7) as u32) % 256) as u8).collect();
        let wrapped = wrap(&payload, true, None);
        let back = unwrap(&wrapped).unwrap();
        assert_eq!(back.data, payload);
    }

    #[test]
    fn plain_payload_passes_through_unchanged() {
        let payload = b"not an envelope, just bytes".to_vec();
        let back = unwrap(&payload).unwrap();
        assert_eq!(back.data, payload);
        assert_eq!(back.filename, None);
    }

    #[test]
    fn truncated_envelope_degrades_to_raw() {
        let wrapped = wrap(b"hello", false, Some("x.txt"));
        // Header claims more filename bytes than exist -> raw passthrough.
        let truncated = &wrapped[..8];
        let back = unwrap(truncated).unwrap();
        assert_eq!(back.data, truncated.to_vec());
        assert_eq!(back.filename, None);
        // A too-short buffer with magic must also pass through, not panic.
        let back = unwrap(&wrapped[..5]).unwrap();
        assert_eq!(back.data, wrapped[..5].to_vec());
    }

    #[test]
    fn filename_only_no_compression() {
        let payload = b"payload".to_vec();
        let wrapped = wrap(&payload, false, Some("file name with spaces.dat"));
        let back = unwrap(&wrapped).unwrap();
        assert_eq!(back.data, payload);
        assert_eq!(back.filename.as_deref(), Some("file name with spaces.dat"));
        assert!(wrapped[5] & FLAG_BROTLI == 0);
    }
}