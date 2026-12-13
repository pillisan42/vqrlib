package org.vqrlib.androidjavademo;

import static org.junit.Assert.assertArrayEquals;
import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertFalse;
import static org.junit.Assert.assertTrue;
import static org.junit.Assert.fail;

import org.junit.Test;

/**
 * Host-side (JVM) unit tests for the Y-plane stride math. These are the tests
 * that prove the "copy row-by-row" rule: a bulk copy of a padded plane shears
 * every row and nothing downstream decodes.
 */
public class YuvYPlaneTest {

    /** Deterministic pseudo-image so we can verify exact byte placement. */
    private static byte[] image(int width, int height) {
        byte[] b = new byte[width * height];
        for (int i = 0; i < b.length; i++) {
            b[i] = (byte) ((i * 37 + 11) & 0xFF);
        }
        return b;
    }

    /** Builds a padded plane: each row is rowStride bytes wide, padding = 0x7F. */
    private static byte[] paddedPlane(byte[] packed, int width, int height, int rowStride) {
        byte[] plane = new byte[rowStride * height];
        java.util.Arrays.fill(plane, (byte) 0x7F);
        for (int row = 0; row < height; row++) {
            System.arraycopy(packed, row * width, plane, row * rowStride, width);
        }
        return plane;
    }

    @Test
    public void packedPlaneIsIdentity() {
        int w = 64, h = 48;
        byte[] packed = image(w, h);
        byte[] out = YuvYPlane.extract(w, h, packed, w, 1);
        assertArrayEquals(packed, out);
        assertFalse(YuvYPlane.isPadded(w, w, 1));
    }

    @Test
    public void paddedPlaneIsDeinterleavedRowByRow() {
        int w = 640, h = 480;
        int rowStride = 1088;               // realistic CameraX padding
        byte[] packed = image(w, h);
        byte[] plane = paddedPlane(packed, w, h, rowStride);
        assertEquals(rowStride * h, plane.length);
        assertTrue(YuvYPlane.isPadded(w, rowStride, 1));

        byte[] out = YuvYPlane.extract(w, h, plane, rowStride, 1);
        assertArrayEquals("row-by-row copy must recover the packed image", packed, out);
    }

    @Test
    public void bulkCopyOfPaddedPlaneWouldBeWrong() {
        // Guards the premise: if you DID bulk-copy a padded plane you would get
        // sheared rows, i.e. NOT the packed image. If this ever "passes" the
        // fixture is broken.
        int w = 640, h = 480, rowStride = 1088;
        byte[] packed = image(w, h);
        byte[] plane = paddedPlane(packed, w, h, rowStride);
        byte[] bulk = new byte[w * h];
        System.arraycopy(plane, 0, bulk, 0, w * h);
        assertFalse("bulk copy unexpectedly matched", java.util.Arrays.equals(packed, bulk));
    }

    @Test
    public void overReportedStrideOnPackedBufferFallsBackToPackedStride() {
        int w = 320, h = 240;
        byte[] packed = image(w, h);
        // Buffer is tightly packed but the plane claims a much larger rowStride.
        byte[] out = YuvYPlane.extract(w, h, packed, 1088, 1);
        assertArrayEquals(packed, out);
    }

    @Test
    public void trailingPaddingRowsAreIgnored() {
        int w = 100, h = 50, rowStride = 128;
        byte[] packed = image(w, h);
        byte[] plane = paddedPlane(packed, w, h, rowStride);
        // HALs often hand over extra padding rows at the end of the buffer.
        byte[] withExtra = new byte[plane.length + rowStride * 3];
        System.arraycopy(plane, 0, withExtra, 0, plane.length);
        byte[] out = YuvYPlane.extract(w, h, withExtra, rowStride, 1);
        assertArrayEquals(packed, out);
    }

    @Test
    public void reusableOutBufferIsFilled() {
        int w = 80, h = 60, rowStride = 96;
        byte[] packed = image(w, h);
        byte[] plane = paddedPlane(packed, w, h, rowStride);
        byte[] scratch = new byte[w * h];
        byte[] out = YuvYPlane.extract(w, h, plane, rowStride, 1, scratch);
        assertEquals(scratch, out);
        assertArrayEquals(packed, out);
    }

    @Test
    public void truncatedPlaneThrows() {
        int w = 640, h = 480, rowStride = 1088;
        byte[] plane = paddedPlane(image(w, h), w, h, rowStride);
        // Cut the buffer so the LAST row is incomplete: we need
        // (h-1)*rowStride + (w-1)*pixelStride + 1 bytes, so drop one byte of luma.
        byte[] truncated = new byte[(h - 1) * rowStride + w - 1];
        System.arraycopy(plane, 0, truncated, 0, truncated.length);
        try {
            YuvYPlane.extract(w, h, truncated, rowStride, 1);
            fail("expected IllegalArgumentException for a truncated plane");
        } catch (IllegalArgumentException expected) {
            assertTrue(expected.getMessage().contains("too small"));
        }
    }

    @Test
    public void badGeometryThrows() {
        try {
            YuvYPlane.extract(0, 10, new byte[10], 10, 1);
            fail("expected IllegalArgumentException for width <= 0");
        } catch (IllegalArgumentException expected) {
            assertTrue(expected.getMessage().contains("bad frame size"));
        }
        try {
            YuvYPlane.extract(10, 10, null, 10, 1);
            fail("expected IllegalArgumentException for null buffer");
        } catch (IllegalArgumentException expected) {
            assertTrue(expected.getMessage().contains("null"));
        }
    }

    @Test
    public void pixelStrideTwoIsHonoured() {
        // Synthetic 2-bytes-per-luma plane (not typical for YUV_420_888 but the
        // math must still be right).
        int w = 8, h = 4, rowStride = 32, pixelStride = 2;
        byte[] plane = new byte[rowStride * h];
        byte[] expected = new byte[w * h];
        for (int row = 0; row < h; row++) {
            for (int col = 0; col < w; col++) {
                byte v = (byte) (row * 16 + col);
                plane[row * rowStride + col * pixelStride] = v;
                expected[row * w + col] = v;
            }
        }
        byte[] out = YuvYPlane.extract(w, h, plane, rowStride, pixelStride);
        assertArrayEquals(expected, out);
    }
}
