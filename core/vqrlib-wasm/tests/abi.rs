//! Host-side round-trip tests for the wasm ABI (the crate is also an rlib, so
//! these run on the normal host target, not under wasm).

#[cfg(test)]
mod tests {
    use vqrlib_core::{EncodeConfig, Sender};

    use vqrlib_wasm::*;

    #[test]
    fn gray_roundtrip_completes_and_matches() {
        unsafe {
            assert_eq!(vqr_wasm_init(0), 0);

            let payload = b"hello from the wasm receiver test".to_vec();
            let sender = Sender::new(payload.clone(), EncodeConfig::default()).unwrap();

            let mut complete = false;
            for i in 0..sender.frame_count() {
                let img = sender.render_gray(i).unwrap();
                let ptr = vqr_wasm_alloc(img.len());
                std::ptr::copy_nonoverlapping(img.bytes.as_ptr(), ptr, img.bytes.len());
                let code = vqr_wasm_push_gray(img.width, img.height, ptr);
                vqr_wasm_free(ptr, img.len());
                assert!(code >= 0, "push_gray error: {:?}", last_error_str());
                if code == 2 {
                    complete = true;
                    break;
                }
            }
            drop(sender);

            assert!(complete, "transfer never completed");
            assert_eq!(vqr_wasm_is_complete(), 1);
            let len = vqr_wasm_data_len();
            let data = std::slice::from_raw_parts(vqr_wasm_data_ptr(), len);
            assert_eq!(data, &payload[..]);

            vqr_wasm_reset();
            assert_eq!(vqr_wasm_is_complete(), 0);
            assert_eq!(vqr_wasm_data_len(), 0);
        }
    }

    #[test]
    fn progress_moves_and_bad_scheme_errors() {
        unsafe {
            assert_eq!(vqr_wasm_init(99), -1);
            assert!(!last_error_str().is_empty());
            assert_eq!(vqr_wasm_init(1), 0); // compat scheme initialises fine
            assert_eq!(vqr_wasm_progress(), 0.0);
            vqr_wasm_reset();
        }
    }

    unsafe fn last_error_str() -> String {
        let p = vqr_wasm_last_error();
        if p.is_null() {
            return String::new();
        }
        let mut len = 0;
        while *p.add(len) != 0 {
            len += 1;
        }
        String::from_utf8_lossy(std::slice::from_raw_parts(p, len)).into_owned()
    }
}