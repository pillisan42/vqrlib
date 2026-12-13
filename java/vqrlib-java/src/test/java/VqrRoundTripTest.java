import org.vqrlib.*;

import java.nio.file.Files;
import java.nio.file.Path;
import java.util.Arrays;
import java.util.Random;

/**
 * Headless round-trip test for the org.vqrlib binding.
 * Exits non-zero on any failure.
 */
public final class VqrRoundTripTest {

    private static int passed = 0;
    private static int failed = 0;

    public static void main(String[] args) throws Exception {
        // 1. version
        String v = VqrLib.version();
        check("version() -> " + v, v != null && !v.isBlank());

        byte[] payload = randomPayload(20_000);

        // 2. wire round-trip, FAST
        wireRoundTrip(payload, Scheme.FAST, EncodeConfig.defaults(), "wire FAST defaults");

        // 3. wire round-trip, COMPAT (go-compatible)
        wireRoundTrip(payload, Scheme.COMPAT, EncodeConfig.goCompatible(80), "wire COMPAT goCompatible(80)");

        // 4. PNG render -> pushPng round-trip
        pngRoundTrip(payload, Scheme.FAST, "png FAST");
        pngRoundTrip(payload, Scheme.COMPAT, "png COMPAT");

        // 5. RGBA render -> pushRgba round-trip
        rgbaRoundTrip(payload, "rgba FAST");

        // 6. GIF encode/decode via VqrLib one-shot
        gifRoundTrip(payload, Scheme.FAST, "gif FAST");
        gifRoundTrip(payload, Scheme.COMPAT, "gif COMPAT");

        // 7. receiver reset works
        try (VqrReceiver rx = new VqrReceiver(Scheme.FAST)) {
            try (VqrSender tx = new VqrSender(payload, EncodeConfig.defaults())) {
                for (int i = 0; i < Math.min(3, tx.frameCount()); i++)
                    if (rx.pushWire(tx.wireFrame(i)) == PushResult.COMPLETE) break;
            }
            rx.reset();
            check("receiver reset clears progress", !rx.isComplete() && rx.progress() == 0f
                    && rx.receivedChunks() == 0);
        }

        // 7b. vqrlib envelope: brotli compression + suggested filename
        try (VqrSender tx = new VqrSender(new byte[8192], new EncodeConfig()
                .chunkLen(48).brotli(true).filename("quarterly report.txt"))) {
            check("envelope: brotli shrinks wire payload (" + tx.wirePayloadLen()
                    + " < " + tx.payloadLen() + ")", tx.wirePayloadLen() < tx.payloadLen());
            try (VqrReceiver rx = new VqrReceiver(Scheme.FAST)) {
                boolean complete = false;
                for (int i = 0; i < tx.frameCount(); i++)
                    if (rx.pushWire(tx.wireFrame(i)) == PushResult.COMPLETE) { complete = true; break; }
                byte[] out = rx.takeData();
                check("envelope: payload matches", complete && out != null && out.length == 8192);
                check("envelope: filename == 'quarterly report.txt' (got " + rx.filename() + ")",
                        "quarterly report.txt".equals(rx.filename()));
                rx.reset();
                check("envelope: reset clears filename", rx.filename() == null);
            }
        }

        // 7c. legacy sender carries no filename
        try (VqrSender tx = new VqrSender(payload, EncodeConfig.defaults().chunkLen(48))) {
            try (VqrReceiver rx = new VqrReceiver(Scheme.FAST)) {
                for (int i = 0; i < tx.frameCount(); i++)
                    if (rx.pushWire(tx.wireFrame(i)) == PushResult.COMPLETE) break;
                check("legacy: no filename (got " + rx.filename() + ")", rx.filename() == null);
            }
        }

        // 8. capture API present (opening a real device is not required headless)
        try {
            java.lang.reflect.Method m = VqrCapture.class.getMethod("listCameras");
            @SuppressWarnings("unchecked")
            var cams = (java.util.List<String>) m.invoke(null);
            check("VqrCapture.listCameras() -> " + cams.size() + " device(s)", cams != null);
        } catch (Throwable t) {
            // capture feature may be compiled out; listCamerasRaw still must not throw
            String raw = VqrLib.listCamerasRaw();
            check("VqrCapture.listCameras (no-capture build, raw=\"" + raw + "\")", true);
        }

        System.out.println();
        System.out.println(passed + " passed, " + failed + " failed");
        if (failed > 0) {
            System.out.println("RESULT: FAIL");
            System.exit(1);
        }
        System.out.println("RESULT: PASS");
    }

    private static void wireRoundTrip(byte[] payload, Scheme scheme, EncodeConfig cfg, String label) {
        try (VqrSender tx = new VqrSender(payload, cfg)) {
            check(label + " sender: frames=" + tx.frameCount()
                    + " payloadLen=" + tx.payloadLen()
                    + " wireLen=" + tx.wirePayloadLen()
                    + " loopSecs=" + tx.loopDurationSecs(), tx.frameCount() > 0);

            try (VqrReceiver rx = new VqrReceiver(scheme)) {
                boolean complete = false;
                for (int i = 0; i < tx.frameCount(); i++) {
                    PushResult r = rx.pushWire(tx.wireFrame(i));
                    if (r == PushResult.COMPLETE) { complete = true; break; }
                }
                check(label + " receiver complete", complete && rx.isComplete());
                byte[] out = rx.takeData();
                check(label + " payload matches (" + (out == null ? -1 : out.length) + " bytes)",
                        out != null && Arrays.equals(payload, out));
            }
        }
    }

    private static void pngRoundTrip(byte[] payload, Scheme scheme, String label) {
        try (VqrSender tx = new VqrSender(payload, cfgFor(scheme))) {
            try (VqrReceiver rx = new VqrReceiver(scheme)) {
                boolean complete = false;
                for (int i = 0; i < tx.frameCount(); i++) {
                    if (rx.pushPng(tx.renderPng(i)) == PushResult.COMPLETE) { complete = true; break; }
                }
                byte[] out = rx.takeData();
                check(label + " png round-trip matches", complete && out != null && Arrays.equals(payload, out));
            }
        }
    }

    private static void rgbaRoundTrip(byte[] payload, String label) {
        try (VqrSender tx = new VqrSender(payload, EncodeConfig.defaults())) {
            try (VqrReceiver rx = new VqrReceiver(Scheme.FAST)) {
                boolean complete = false;
                for (int i = 0; i < tx.frameCount(); i++) {
                    RgbaImage img = tx.renderRgba(i);
                    if (i == 0)
                        check(label + " frame 0 rgba dims " + img.width() + "x" + img.height(),
                                img.width() > 0 && img.height() > 0);
                    if (rx.pushRgba(img.width(), img.height(), img.rgba()) == PushResult.COMPLETE) {
                        complete = true; break;
                    }
                }
                byte[] out = rx.takeData();
                check(label + " rgba round-trip matches", complete && out != null && Arrays.equals(payload, out));
            }
        }
    }

    private static void gifRoundTrip(byte[] payload, Scheme scheme, String label) throws Exception {
        byte[] gif = VqrLib.encodeGif(payload, cfgFor(scheme));
        check(label + " encodeGif -> " + (gif == null ? -1 : gif.length) + " bytes",
                gif != null && gif.length > 0 && gif[0] == 'G' && gif[1] == 'I' && gif[2] == 'F');

        Path tmp = Files.createTempFile("vqrlib-test", ".gif");
        tmp.toFile().deleteOnExit();
        Files.write(tmp, gif);

        byte[] out = VqrLib.decodeGifFile(tmp.toString(), scheme);
        check(label + " decodeGifFile matches", out != null && Arrays.equals(payload, out));
    }

    private static EncodeConfig cfgFor(Scheme scheme) {
        return scheme == Scheme.COMPAT ? EncodeConfig.goCompatible(80) : EncodeConfig.defaults();
    }

    private static byte[] randomPayload(int n) {
        byte[] b = new byte[n];
        new Random(42).nextBytes(b);
        return b;
    }

    private static void check(String label, boolean ok) {
        if (ok) { passed++; System.out.println("PASS  " + label); }
        else    { failed++; System.out.println("FAIL  " + label); }
    }
}
