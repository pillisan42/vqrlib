package org.vqrlib;

/** A grayscale frame from a capture source: {@code width}, {@code height}, one byte per pixel. */
public record GrayFrame(int width, int height, byte[] pixels) {

    public GrayFrame {
        if (width <= 0 || height <= 0) throw new IllegalArgumentException("bad dimensions");
        if (pixels == null || pixels.length != width * height)
            throw new IllegalArgumentException("pixels length " + (pixels == null ? "null" : pixels.length)
                    + " does not match " + width + "x" + height);
    }
}
