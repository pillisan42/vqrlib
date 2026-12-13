package org.vqrlib;

/** An RGBA frame: {@code width}, {@code height}, and a packed RGBA byte buffer ({@code width*height*4}). */
public record RgbaImage(int width, int height, byte[] rgba) {

    public RgbaImage {
        if (width <= 0 || height <= 0) throw new IllegalArgumentException("bad dimensions");
        if (rgba == null || rgba.length != width * height * 4)
            throw new IllegalArgumentException("rgba length " + (rgba == null ? "null" : rgba.length)
                    + " does not match " + width + "x" + height);
    }
}
