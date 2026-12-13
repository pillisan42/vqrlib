package org.vqrlib.camera

/** Thrown when a vqrlib native call fails (mirrors the Rust `VqrCameraException`). */
class VqrCameraException(message: String) : RuntimeException(message)