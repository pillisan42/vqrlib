package org.vqrlib;

/**
 * Static entry point for vqrlib. Loading this class loads the native library
 * {@code libvqrlib_jni} (must be packaged in jniLibs/&lt;abi&gt;/).
 */
public final class VqrLib {

    static {
        System.loadLibrary("vqrlib_jni");
    }

    private VqrLib() {}

    /** Library version string, e.g. "vqrlib-jni 0.1.0". */
    public static native String nativeVersion();
}
