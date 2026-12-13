package org.vqrlib;

/** Thrown by the native vqrlib layer when a codec operation fails. */
public class VqrException extends RuntimeException {
    public VqrException(String message) { super(message); }
}
