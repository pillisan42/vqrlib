import org.vqrlib.EncodeConfig;
import org.vqrlib.PushResult;
import org.vqrlib.RgbaImage;
import org.vqrlib.Scheme;
import org.vqrlib.VqrLib;
import org.vqrlib.VqrReceiver;
import org.vqrlib.VqrSender;

import java.nio.charset.StandardCharsets;
import java.util.Arrays;
import java.util.List;

/**
 * End-to-end smoke test for the grid-scan JNI API (VqrLib.scanGrayGrid /
 * scanGrayMulti): encode a payload, composite the four phase-shifted
 * channel frames into a 2×2 image with dashed-gap strips, split-scan it,
 * and ingest the wire frames into a receiver — the exact flow the apps use
 * in fast mode with four channels.
 */
public class SmokeScanGrid {

    public static void main(String[] args) {
        StringBuilder sb = new StringBuilder();
        for (int i = 0; i < 40; i++) sb.append("vqrlib JNI scanGrayGrid smoke test chunk ").append(i).append(" — ");
        byte[] payload = sb.toString().getBytes(StandardCharsets.UTF_8);

        // --- encode: four phase-shifted channel frames -------------------
        EncodeConfig cfg = EncodeConfig.defaults().scheme(Scheme.FAST).chunkLen(150);
        byte[][] grays = new byte[4][];
        int code = 0;
        try (VqrSender tx = new VqrSender(payload, cfg)) {
            int n = tx.frameCount();
            for (int k = 0; k < 4; k++) {
                RgbaImage img = tx.renderRgba((int) (k * (long) n / 4) % n);
                grays[k] = toGray(img);
                code = Math.max(code, img.width());
            }
        }

        // --- composite: 2×2 with a gap strip between cells ---------------
        final int gap = 28;
        int side = code * 2 + gap;
        byte[] comp = new byte[side * side];
        Arrays.fill(comp, (byte) 255);
        for (int k = 0; k < 4; k++) {
            int ox = (k % 2) * (code + gap);
            int oy = (k / 2) * (code + gap);
            for (int y = 0; y < code; y++) {
                System.arraycopy(grays[k], y * code, comp, (oy + y) * side + ox, code);
            }
        }

        // --- split-scan + ingest ------------------------------------------
        List<byte[]> wires = VqrLib.scanGrayGrid(comp, side, side, 2, 2, 1);
        System.out.println("scanGrayGrid(2x2 composite) -> " + wires.size() + " wire frame(s)");
        if (wires.size() != 4) throw new AssertionError("expected 4 wire frames, got " + wires.size());

        try (VqrReceiver rx = new VqrReceiver(Scheme.FAST)) {
            PushResult r = PushResult.SKIPPED;
            for (byte[] w : wires) {
                r = rx.pushWire(w);
                if (r == PushResult.COMPLETE) break;
            }
            if (r != PushResult.COMPLETE) throw new AssertionError("ingest ended with " + r);
            byte[] got = rx.takeData();
            if (got == null || !Arrays.equals(got, payload)) {
                throw new AssertionError("payload mismatch: " + (got == null ? "null" : got.length + " bytes"));
            }
        }
        System.out.println("round-trip through 2x2 composite: PASS (" + payload.length + " bytes)");

        // --- scanGrayMulti on a single code --------------------------------
        try (VqrSender tx = new VqrSender(payload, cfg)) {
            RgbaImage img = tx.renderRgba(0);
            List<byte[]> multi = VqrLib.scanGrayMulti(toGray(img), img.width(), img.height(), 4);
            System.out.println("scanGrayMulti(single code) -> " + multi.size() + " wire frame(s)");
            if (multi.isEmpty()) throw new AssertionError("single code should be detected");
        }
        System.out.println("SMOKE PASS");
    }

    private static byte[] toGray(RgbaImage img) {
        byte[] g = new byte[img.width() * img.height()];
        byte[] rgba = img.rgba();
        for (int i = 0, j = 0; i < g.length; i++, j += 4) {
            g[i] = (byte) ((rgba[j] * 299 + rgba[j + 1] * 587 + rgba[j + 2] * 114) / 1000);
        }
        return g;
    }
}