package org.vqrlib;

/**
 * Unchecked exception for all vqrlib failures: native errors re-raised from
 * Rust, handle misuse (use-after-close), and native-library load failures.
 */
public class VqrException extends RuntimeException {

    public VqrException(String message) {
        super(message);
    }

    public VqrException(String message, Throwable cause) {
        super(message, cause);
    }
}
