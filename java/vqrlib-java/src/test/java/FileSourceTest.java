import org.vqrlib.*;

import java.nio.file.Files;
import java.nio.file.Path;
import java.util.Arrays;

/**
 * End-to-end test of the FILE capture source: encode a GIF, open it through
 * {@link VqrCapture#open(CaptureKind, String, int, int)}, drain grayscale
 * frames into a {@link VqrReceiver}, and assert the payload comes back.
 */
public final class FileSourceTest {

    public static void main(String[] args) throws Exception {
        byte[] payload = new byte[8_000];
        new java.util.Random(7).nextBytes(payload);

        // 1. produce a transfer GIF
        byte[] gif = VqrLib.encodeGif(payload, EncodeConfig.defaults());
        Path tmp = Files.createTempFile("vqrlib-filesrc", ".gif");
        tmp.toFile().deleteOnExit();
        Files.write(tmp, gif);
        System.out.println("PASS  wrote " + tmp.getFileName() + " (" + gif.length + " bytes)");

        // 2. open it as a FILE capture source and poll to completion
        try (VqrCapture cap = VqrCapture.open(CaptureKind.FILE, tmp.toString(), 0, 0);
             VqrReceiver rx = new VqrReceiver(Scheme.FAST)) {

            System.out.println("PASS  opened FILE source: " + cap.description());

            long frames = 0;
            PushResult last = PushResult.SKIPPED;
            // Bounded loop: a file source yields its frames then returns null forever.
            for (int i = 0; i < 10_000 && !rx.isComplete(); i++) {
                GrayFrame f = cap.nextGray();
                if (f == null) {
                    // Normal: nothing new. For a file source that means we are done
                    // reading frames — give it a moment in case the reader is async.
                    Thread.sleep(10);
                    continue;
                }
                frames++;
                last = rx.pushGray(f.width(), f.height(), f.pixels());
            }

            if (!rx.isComplete()) {
                System.out.println("FAIL  receiver never completed (frames=" + frames
                        + ", progress=" + rx.progress() + ", last=" + last + ")");
                System.exit(1);
            }
            System.out.println("PASS  complete after " + frames + " frames"
                    + String.format (" (progress %.2f, chunks %d/%d)",
                    rx.progress(), rx.receivedChunks(), rx.totalChunks()));

            byte[] out = rx.takeData();
            if (out == null || !Arrays.equals(payload, out)) {
                System.out.println("FAIL  payload mismatch (got "
                        + (out == null ? "null" : out.length) + ", want " + payload.length + ")");
                System.exit(1);
            }
            System.out.println("PASS  payload matches (" + out.length + " bytes)");
        }

        System.out.println("RESULT: PASS");
    }
}
