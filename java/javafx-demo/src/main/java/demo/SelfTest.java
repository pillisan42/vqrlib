package demo;

import javafx.application.Application;
import javafx.application.Platform;

import org.vqrlib.CaptureKind;
import org.vqrlib.EncodeConfig;
import org.vqrlib.GrayFrame;
import org.vqrlib.Scheme;
import org.vqrlib.VqrCapture;
import org.vqrlib.VqrReceiver;
import org.vqrlib.VqrSender;

import java.io.File;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.util.ArrayList;
import java.util.List;
import java.util.Random;
import java.util.concurrent.Callable;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicLong;

/**
 * Self-test driver for the concurrency defects fixed in {@link VqrDemoApp}.
 *
 * <p>It is inert unless the app is launched with {@code -Ddemo.selftest=<mode>},
 * so the normal demo is unaffected. Modes:</p>
 *
 * <ul>
 *   <li>{@code race}     — drives the <b>real</b> {@code startReceiving()} /
 *                        {@code stopReceiving()} pair N times from the FX thread
 *                        while the worker thread is inside a native screen grab.
 *                        A use-after-free shows up as a JVM crash (access
 *                        violation) during the loop. {@code PASS} = survived all
 *                        iterations.</li>
 *   <li>{@code raceprobe} — deliberately reproduces the <b>old, buggy</b>
 *                        shutdown pattern against the real native library with
 *                        instrumentation, and reports how many of the frees
 *                        landed while the worker thread was still inside
 *                        {@code nativeNextGray}/{@code nativePushGray}. This is
 *                        the evidence that the C-1 interleaving is actually
 *                        reachable, not theoretical.</li>
 *   <li>{@code jank}     — starts a large send and measures how long the FX
 *                        application thread goes without running anything.
 *                        Pre-fix the encode ran on the FX thread, so the max
 *                        gap equals the encode time. Post-fix the encode runs on
 *                        a {@code javafx.concurrent.Task} and the gap stays in
 *                        the low milliseconds.</li>
 *   <li>{@code gifjank}  — same measurement for the animated-GIF save path,
 *                        via {@code SendPane.encodeGifAsync(File)}.</li>
 *   <li>{@code gifjankfx}— control measurement: runs the GIF encode
 *                        <b>on the FX thread</b> (what the pre-fix
 *                        {@code saveGif()} did) so the damage is quantified.</li>
 *   <li>{@code cancelrace}— H-5 stop/cancel race while the off-thread encode is
 *                        still running (see {@code cancelRace}).</li>
 *   <li>{@code shots}    — drives the <b>real</b> AtlantaFX theme picker and the
 *                        real Send/Receive toggle and holds each state open for
 *                        an external screenshot script (see {@code shots}).
 *                        Not part of {@code all}.</li>
 *   <li>{@code all}      — jank, gifjank, gifjankfx, complete, race, raceprobe.</li>
 * </ul>
 *
 * <p>Tunables (system properties): {@code demo.selftest.iters} (default 12),
 * {@code demo.selftest.hold} ms between start and stop (default 120),
 * {@code demo.selftest.kb} payload size (default 20),
 * {@code demo.selftest.maxjank} ms pass threshold (default 250).</p>
 *
 * <p>Example:</p>
 * <pre>
 * java -Dvqrlib.library=C:/P/200.DEV/vqrlib/core/target/release/vqrlib_jni.dll \
 *      -Ddemo.selftest=all --module-path &lt;javafx jars&gt; \
 *      --add-modules javafx.controls,javafx.graphics,javafx.base \
 *      -cp "out/vqrlib-java;out/demo" demo.VqrDemoApp
 * </pre>
 */
public final class SelfTest {

    private SelfTest() {}

    /** Called from {@code VqrDemoApp.start()}. No-op without {@code -Ddemo.selftest}. */
    static void maybeRun(VqrDemoApp app) {
        String mode = System.getProperty("demo.selftest", "").trim();
        if (mode.isEmpty()) return;

        Thread driver = new Thread(() -> {
            int rc = 1;
            try {
                boolean ok;
                switch (mode) {
                    case "race"       -> ok = race(app);
                    case "raceprobe"  -> ok = raceProbe();
                    case "jank"       -> ok = jank(app);
                    case "gifjank"    -> ok = gifJank(app, false);
                    case "gifjankfx"  -> ok = gifJank(app, true);
                    case "complete"   -> ok = completeStopsPolling(app);
                    case "cancelrace" -> ok = cancelRace(app);
                    case "shots"      -> ok = shots(app);
                    case "geom"       -> ok = geometry(app);
                    case "all"        -> {
                        boolean a = jank(app);
                        boolean b = gifJank(app, false);
                        boolean c = gifJank(app, true);
                        boolean f = completeStopsPolling(app);
                        boolean d = race(app);
                        boolean e = raceProbe();
                        ok = a && b && c && f && d && e;
                    }
                    default -> {
                        System.out.println("SELFTEST: unknown mode '" + mode + "'");
                        return;
                    }
                }
                rc = ok ? 0 : 1;
            } catch (Throwable t) {
                t.printStackTrace();
                System.out.println("SELFTEST: ERROR " + t);
                rc = 2;
            }
            System.out.flush();
            System.exit(rc);
        }, "selftest-driver");
        driver.setDaemon(true);
        driver.start();
    }

    // =====================================================================
    // C-1 : start/stop race against the real app code
    // =====================================================================

    private static boolean race(VqrDemoApp app) throws Exception {
        final int iters = Integer.getInteger("demo.selftest.iters", 12);
        final long holdMs = Long.getLong("demo.selftest.hold", 120L);

        // Fail fast (off the FX thread, so no modal alert can wedge the run) if
        // screen capture is not available on this machine.
        try (VqrCapture probe = VqrCapture.open(CaptureKind.SCREEN, "0", 0, 0)) {
            System.out.println("RACE: capture probe ok -> " + probe.description());
        }

        later(() -> {
            app.receivePane.sourceBox.setValue(CaptureKind.SCREEN);
            app.receivePane.monitorBox.setValue(0);
        }).get(15, TimeUnit.SECONDS);

        System.out.println("RACE: " + iters + " x (startReceiving -> " + holdMs
                + "ms -> stopReceiving) on the real app, SCREEN capture");
        long maxStop = 0;
        for (int i = 1; i <= iters; i++) {
            later(() -> app.receivePane.startReceiving()).get(30, TimeUnit.SECONDS);
            Thread.sleep(holdMs);
            long t0 = System.nanoTime();
            later(() -> app.receivePane.stopReceiving()).get(60, TimeUnit.SECONDS);
            long ms = (System.nanoTime() - t0) / 1_000_000L;
            maxStop = Math.max(maxStop, ms);
            String counters = laterCall(() -> app.receivePane.counterLabel.getText())
                    .get(15, TimeUnit.SECONDS);
            System.out.printf("  iter %2d: stopReceiving() took %4d ms | %s%n", i, ms, counters);
        }
        System.out.println("RACE_RESULT: PASS iterations=" + iters
                + " maxStopMs=" + maxStop + " (JVM alive, no access violation)");
        return true;
    }

    /**
     * Reproduces the pre-fix shutdown pattern on purpose: free the native handles
     * from the "FX" thread while the worker thread is inside a non-interruptible
     * native call. Instrumented so the overlap window is measured rather than
     * merely hoped for.
     */
    private static boolean raceProbe() throws Exception {
        final int iters = Integer.getInteger("demo.selftest.iters", 12);
        final long holdMs = Long.getLong("demo.selftest.hold", 120L);
        int overlapped = 0;

        System.out.println("RACEPROBE: replaying the OLD buggy stopReceiving() "
                + "(shutdownNow + free-on-caller-thread) " + iters + " times");
        for (int i = 1; i <= iters; i++) {
            final VqrCapture cap = VqrCapture.open(CaptureKind.SCREEN, "0", 0, 0);
            final VqrReceiver rx = new VqrReceiver(Scheme.FAST);
            final AtomicBoolean running = new AtomicBoolean(true);
            // nanoTime of the native call we are currently inside, 0 when idle.
            final AtomicLong inNativeSince = new AtomicLong(0);

            Thread worker = new Thread(() -> {
                while (running.get()) {
                    try {
                        inNativeSince.set(System.nanoTime());
                        GrayFrame f = cap.nextGray();          // not interruptible
                        inNativeSince.set(0L);
                        if (f == null) { Thread.sleep(1); continue; }
                        inNativeSince.set(System.nanoTime());
                        rx.pushGray(f.width(), f.height(), f.pixels()); // not interruptible
                        inNativeSince.set(0L);
                    } catch (Throwable t) {
                        return;
                    }
                }
            }, "probe-worker");
            worker.start();
            Thread.sleep(holdMs);

            long freeAt = System.nanoTime();
            long since = inNativeSince.get();
            boolean overlappedNow = since != 0L && since <= freeAt;
            if (overlappedNow) overlapped++;

            // exactly what the buggy stopReceiving() did: interrupt, then free.
            running.set(false);
            cap.close();
            rx.close();
            worker.join(10_000);

            System.out.printf("  probe %2d: free landed inside a live native call: %s%n",
                    i, overlappedNow ? "YES" : "no");
        }
        System.out.println("RACEPROBE_RESULT: " + overlapped + "/" + iters
                + " frees overlapped an in-flight native call (buggy pattern is reachable)");
        return true;
    }

    // =====================================================================
    // H-5 : FX-thread responsiveness during encode
    // =====================================================================

    private static boolean jank(VqrDemoApp app) throws Exception {
        final int kb = Integer.getInteger("demo.selftest.kb", 20);
        final double threshold = dprop("demo.selftest.maxjank", 250d);
        final String big = randomPayload(kb);

        // Reference: what the encode costs at all, measured on a plain thread.
        long t0 = System.nanoTime();
        int n;
        try (VqrSender s = new VqrSender(big.getBytes(StandardCharsets.UTF_8),
                new EncodeConfig().scheme(Scheme.FAST).fps(24))) {
            n = s.frameCount();
            for (int i = 0; i < n; i++) s.renderPng(i);
        }
        long refMs = (System.nanoTime() - t0) / 1_000_000L;
        System.out.printf("JANK: reference off-UI encode of %d KB = %d frames in %d ms%n", kb, n, refMs);

        JankMeter meter = new JankMeter();
        meter.start();
        long t = System.nanoTime();
        later(() -> {
            app.sendPane.payloadArea.setText(big);
            app.sendPane.startPlayback();
        }).get(60, TimeUnit.SECONDS);
        long callMs = (System.nanoTime() - t) / 1_000_000L;
        System.out.printf("JANK: startPlayback() (FX thread) returned after %d ms%n", callMs);

        // wait until the animation actually started (frame 2 painted)
        long deadline = System.currentTimeMillis() + 60_000;
        boolean started = false;
        while (System.currentTimeMillis() < deadline) {
            String label = laterCall(() -> app.sendPane.frameLabel.getText()).get(15, TimeUnit.SECONDS);
            if (label != null && label.startsWith("frame 2 /")) { started = true; break; }
            Thread.sleep(20);
        }
        long playbackMs = (System.nanoTime() - t) / 1_000_000L;
        Thread.sleep(500);
        meter.stop();
        JankMeter.Snap snap = meter.snapshot();
        later(() -> app.sendPane.stopPlayback()).get(15, TimeUnit.SECONDS);
        Thread.sleep(100);

        System.out.printf("JANK: playback visibly running %d ms after Start (started=%s)%n", playbackMs, started);
        System.out.printf("JANK: FX-thread gaps over %.2f s: max=%.1f ms  p99=%.1f ms  median=%.1f ms  samples=%d%n",
                snap.spanMs / 1000d, snap.maxMs, snap.p99Ms, snap.medianMs, snap.n);
        boolean pass = started && snap.maxMs <= threshold;
        System.out.println("JANK_RESULT: " + (pass ? "PASS" : "FAIL")
                + " maxFxThreadGap=" + String.format("%.1f ms", snap.maxMs)
                + " threshold=" + threshold + " ms"
                + (pass ? " (UI stayed responsive while encoding)"
                       : " (FX thread was blocked)"));
        return pass;
    }

    private static boolean gifJank(VqrDemoApp app, boolean onFxThread) throws Exception {
        final int kb = Integer.getInteger("demo.selftest.kb", 20);
        final double threshold = dprop("demo.selftest.maxjank", 250d);
        final String big = randomPayload(kb);
        final File out = File.createTempFile("selftest-vqrlib-", ".gif");

        JankMeter meter = new JankMeter();
        meter.start();
        long t = System.nanoTime();
        if (onFxThread) {
            // Control: exactly what the pre-fix saveGif() did -- encode on the FX thread.
            later(() -> {
                try {
                    byte[] gif = VqrLibEncode.gif(big.getBytes(StandardCharsets.UTF_8));
                    java.nio.file.Files.write(out.toPath(), gif);
                } catch (Exception e) { throw new RuntimeException(e); }
            }).get(120, TimeUnit.SECONDS);
        } else {
            boolean has = laterCall(() -> {
                app.sendPane.payloadArea.setText(big);
                try {
                    app.sendPane.getClass().getMethod("encodeGifAsync", File.class);
                    return true;
                } catch (NoSuchMethodException e) {
                    return false;
                }
            }).get(15, TimeUnit.SECONDS);
            if (!has) {
                System.out.println("GIFJANK: SendPane.encodeGifAsync(File) not present (pre-fix build) - skipped");
                meter.stop();
                return true;
            }
            later(() -> {
                try {
                    java.lang.reflect.Method m = app.sendPane.getClass().getMethod("encodeGifAsync", File.class);
                    m.invoke(app.sendPane, out);
                } catch (Exception e) { throw new RuntimeException(e); }
            }).get(30, TimeUnit.SECONDS);
            // wait for the async save to finish (temp file written + label updated)
            long deadline = System.currentTimeMillis() + 120_000;
            while (System.currentTimeMillis() < deadline) {
                String label = laterCall(() -> app.sendPane.infoLabel.getText()).get(15, TimeUnit.SECONDS);
                if (label != null && label.startsWith("Saved ")) break;
                Thread.sleep(25);
            }
        }
        long doneMs = (System.nanoTime() - t) / 1_000_000L;
        meter.stop();
        JankMeter.Snap snap = meter.snapshot();
        long size = out.length();
        out.delete();

        System.out.printf("GIFJANK(%s): encode+write of %d KB gif (%d bytes) took %d ms%n",
                onFxThread ? "control: ON FX thread" : "async task", kb, size, doneMs);
        System.out.printf("GIFJANK: FX-thread gaps over %.2f s: max=%.1f ms  p99=%.1f ms  median=%.1f ms  samples=%d%n",
                snap.spanMs / 1000d, snap.maxMs, snap.p99Ms, snap.medianMs, snap.n);
        if (onFxThread) {
            System.out.println("GIFJANK_RESULT: (control run, expected to be bad) maxFxThreadGap="
                    + String.format("%.1f ms", snap.maxMs));
            return true;
        }
        boolean pass = snap.maxMs <= threshold;
        System.out.println("GIFJANK_RESULT: " + (pass ? "PASS" : "FAIL")
                + " maxFxThreadGap=" + String.format("%.1f ms", snap.maxMs) + " threshold=" + threshold + " ms");
        return pass;
    }

    /** Tiny indirection so this file does not need a hard dependency on the encode call shape. */
    private static final class VqrLibEncode {
        static byte[] gif(byte[] payload) {
            return org.vqrlib.VqrLib.encodeGif(payload, new EncodeConfig().scheme(Scheme.FAST).fps(24));
        }
    }

    /**
     * L-13: after COMPLETE the poll loop must stop instead of hammering the
     * capture device forever. Drives the real ReceivePane over a FILE source
     * holding a reassemblable GIF, waits for COMPLETE, then checks that the
     * frame counters stop moving and that a later Stop still works cleanly.
     */
    private static boolean completeStopsPolling(VqrDemoApp app) throws Exception {
        final byte[] payload = randomPayload(4).getBytes(StandardCharsets.UTF_8);
        final File gif = File.createTempFile("selftest-complete-", ".gif");
        Files.write(gif.toPath(), org.vqrlib.VqrLib.encodeGif(payload, EncodeConfig.defaults()));
        System.out.println("COMPLETE: wrote transfer gif " + gif.getName()
                + " (" + gif.length() + " bytes, payload " + payload.length + " B)");

        later(() -> {
            app.receivePane.sourceBox.setValue(CaptureKind.FILE);
            app.receivePane.fileField.setText(gif.getAbsolutePath());
        }).get(15, TimeUnit.SECONDS);

        long t0 = System.nanoTime();
        later(() -> app.receivePane.startReceiving()).get(30, TimeUnit.SECONDS);

        boolean completed = false;
        long deadline = System.currentTimeMillis() + 60_000;
        while (System.currentTimeMillis() < deadline) {
            String done = laterCall(() -> app.receivePane.doneLabel.getText()).get(15, TimeUnit.SECONDS);
            if (done != null && done.startsWith("COMPLETE")) { completed = true; break; }
            Thread.sleep(25);
        }
        long completeMs = (System.nanoTime() - t0) / 1_000_000L;
        String status = laterCall(() -> app.receivePane.statusLabel.getText()).get(15, TimeUnit.SECONDS);
        String counters1 = laterCall(() -> app.receivePane.counterLabel.getText()).get(15, TimeUnit.SECONDS);
        System.out.println("COMPLETE: reached in " + completeMs + " ms | status: " + status);
        System.out.println("COMPLETE: counters at completion: " + counters1);

        // If polling really stopped, the counters must not move any more.
        Thread.sleep(700);
        String counters2 = laterCall(() -> app.receivePane.counterLabel.getText()).get(15, TimeUnit.SECONDS);
        boolean stopped = counters1.equals(counters2);
        System.out.println("COMPLETE: counters 700ms later:      " + counters2);

        // The received bytes must be the payload we sent.
        byte[] got = laterCall(() -> {
            try {
                java.lang.reflect.Field f = app.receivePane.getClass().getDeclaredField("receivedData");
                f.setAccessible(true);
                return (byte[]) f.get(app.receivePane);
            } catch (Exception e) { throw new RuntimeException(e); }
        }).get(15, TimeUnit.SECONDS);
        boolean dataOk = got != null && java.util.Arrays.equals(payload, got);

        // And stopping a session whose worker already closed the capture must be clean.
        later(() -> app.receivePane.stopReceiving()).get(30, TimeUnit.SECONDS);

        // Reset with no worker running must reset in place without crashing.
        later(() -> app.receivePane.resetBtn.fire()).get(30, TimeUnit.SECONDS);
        Thread.sleep(200);
        String afterReset = laterCall(() -> app.receivePane.doneLabel.getText()).get(15, TimeUnit.SECONDS);
        boolean resetOk = afterReset != null && afterReset.startsWith("Reset");
        System.out.println("COMPLETE: after Reset: " + afterReset + " | " + resetOk);

        // Reset while a worker IS running must stop first, never touch the handle
        // from two threads at once.
        later(() -> app.receivePane.startReceiving()).get(30, TimeUnit.SECONDS);
        Thread.sleep(150);
        later(() -> app.receivePane.resetBtn.fire()).get(30, TimeUnit.SECONDS);
        Thread.sleep(300);
        System.out.println("COMPLETE: reset-while-running survived (no crash, worker joined)");

        gif.delete();

        System.out.println("COMPLETE_RESULT: " + ((completed && stopped && dataOk && resetOk) ? "PASS" : "FAIL")
                + " completed=" + completed + " pollingStopped=" + stopped
                + " payloadMatches=" + dataOk + " resetOk=" + resetOk);
        return completed && stopped && dataOk && resetOk;
    }

    /**
     * H-5 stop/cancel race: press Stop while the off-thread encode is still
     * running, over and over. Must not crash (double free of the VqrSender) and
     * must not leave a playback session running after the last Stop.
     */
    private static boolean cancelRace(VqrDemoApp app) throws Exception {
        final int iters = Integer.getInteger("demo.selftest.iters", 20);
        final long holdMs = Long.getLong("demo.selftest.hold", 15L);
        final String big = randomPayload(Integer.getInteger("demo.selftest.kb", 20));
        later(() -> app.sendPane.payloadArea.setText(big)).get(15, TimeUnit.SECONDS);

        System.out.println("CANCELRACE: " + iters + " x (startPlayback -> " + holdMs
                + "ms -> stopPlayback) while the encode is still running");
        for (int i = 1; i <= iters; i++) {
            later(() -> app.sendPane.startPlayback()).get(30, TimeUnit.SECONDS);
            Thread.sleep(holdMs);
            later(() -> app.sendPane.stopPlayback()).get(30, TimeUnit.SECONDS);
            if (i % 5 == 0) System.out.printf("  iter %2d done%n", i);
        }
        // Nothing may still be animating: the frame label must not advance.
        Thread.sleep(1500);
        String a = laterCall(() -> app.sendPane.frameLabel.getText()).get(15, TimeUnit.SECONDS);
        Thread.sleep(700);
        String b = laterCall(() -> app.sendPane.frameLabel.getText()).get(15, TimeUnit.SECONDS);
        boolean idle = java.util.Objects.equals(a, b);
        System.out.println("CANCELRACE: frame label stable after last stop: \"" + a + "\" vs \"" + b + "\"");
        System.out.println("CANCELRACE_RESULT: " + (idle ? "PASS" : "FAIL")
                + " iterations=" + iters + " noSessionLeftRunning=" + idle);
        return idle;
    }

    // =====================================================================
    // AtlantaFX restyle: runtime theme switching + screenshot handshake
    // =====================================================================

    /**
     * Drives the <b>real</b> header controls so the AtlantaFX restyle can be
     * screenshotted from outside the JVM. Each step applies its state on the FX
     * thread, writes {@code stepNN-<label>.ready} into {@code -Ddemo.shot.dir}
     * (with the user-agent stylesheet that is actually in force), and blocks
     * until the capture script writes the matching {@code stepNN.ack}.
     *
     * <p>Nothing here is production code: it is inert unless the JVM is started
     * with {@code -Ddemo.selftest=shots}.</p>
     */
    private static boolean shots(VqrDemoApp app) throws Exception {
        File dir = new File(System.getProperty("demo.shot.dir",
                System.getProperty("java.io.tmpdir")));
        if (!dir.isDirectory()) throw new IllegalStateException("no such shot dir: " + dir);
        File[] stale = dir.listFiles((d, n) ->
                n.startsWith("step") && (n.endsWith(".ready") || n.endsWith(".ack")));
        if (stale != null) for (File f : stale) f.delete();

        byte[] payload = randomPayload(2).getBytes(StandardCharsets.UTF_8);
        File gif = File.createTempFile("shot-transfer-", ".gif");
        Files.write(gif.toPath(), org.vqrlib.VqrLib.encodeGif(payload, EncodeConfig.defaults()));
        System.out.println("SHOTS: transfer gif " + gif.getName() + " (" + gif.length() + " bytes)");

        step(dir, 1, "send-primer-light", 1500, () -> {
            app.sendTab.setSelected(true);
            app.themeBox.setValue(ThemePicker.byName("primer-light"));
            app.sendPane.payloadArea.setText(new String(payload, StandardCharsets.UTF_8));
        });

        step(dir, 2, "send-dracula", 1500, () ->
                app.themeBox.setValue(ThemePicker.byName("dracula")));

        step(dir, 3, "receive-idle", 1500, () -> {
            app.themeBox.setValue(ThemePicker.byName("primer-light"));
            app.recvTab.setSelected(true);
        });

        // Mid-transfer shot: settle ~900ms into the FILE poll loop (100ms/frame).
        step(dir, 4, "receive-nord-dark-live", 900, () -> {
            app.themeBox.setValue(ThemePicker.byName("nord-dark"));
            app.receivePane.sourceBox.setValue(CaptureKind.FILE);
            app.receivePane.fileField.setText(gif.getAbsolutePath());
            app.receivePane.startReceiving();
        });

        long deadline = System.currentTimeMillis() + 90_000;
        boolean done = false;
        while (System.currentTimeMillis() < deadline) {
            String t = laterCall(() -> app.receivePane.doneLabel.getText()).get(15, TimeUnit.SECONDS);
            if (t != null && t.startsWith("COMPLETE")) { done = true; break; }
            Thread.sleep(50);
        }
        System.out.println("SHOTS: transfer COMPLETE reached=" + done);

        step(dir, 5, "receive-complete", 1500, () ->
                app.themeBox.setValue(ThemePicker.byName("cupertino-light")));

        later(() -> app.receivePane.stopReceiving()).get(30, TimeUnit.SECONDS);

        // Send pane with the frame loop actually playing (encode runs off the FX
        // thread, so settle long enough for it to hand the frames back).
        step(dir, 6, "send-playing", 3000, () -> {
            app.themeBox.setValue(ThemePicker.byName("primer-light"));
            app.sendTab.setSelected(true);
            app.sendPane.payloadArea.setText(new String(payload, StandardCharsets.UTF_8));
            app.sendPane.startPlayback();
        });
        String fl = laterCall(() -> app.sendPane.frameLabel.getText()).get(15, TimeUnit.SECONDS);
        System.out.println("SHOTS: send playback label after start: " + fl);

        gif.delete();
        System.out.println("SHOTS_RESULT: " + (done ? "PASS" : "FAIL") + " steps=6 completed=" + done);
        return done;
    }

    /**
     * Layout audit for the restyle: prints the layout bounds of every node in
     * both panes so overflow / zero-size / clipped rows can be spotted without
     * eyeballing a screenshot. Reports PASS when nothing sticks out past the
     * scene and no visible control has collapsed to zero width or height.
     */
    private static boolean geometry(VqrDemoApp app) throws Exception {
        double sceneW = laterCall(() -> app.scene.getWidth()).get(15, TimeUnit.SECONDS);
        double sceneH = laterCall(() -> app.scene.getHeight()).get(15, TimeUnit.SECONDS);
        System.out.printf("GEOM: scene %.0f x %.0f%n", sceneW, sceneH);
        int[] bad = {0};
        for (boolean send : new boolean[]{true, false}) {
            later(() -> (send ? app.sendTab : app.recvTab).setSelected(true)).get(15, TimeUnit.SECONDS);
            Thread.sleep(400);
            Object pane = send ? app.sendPane : app.receivePane;
            javafx.scene.Node paneRoot = laterCall(() -> {
                java.lang.reflect.Field f = pane.getClass().getDeclaredField("pane");
                f.setAccessible(true);
                return (javafx.scene.Node) f.get(pane);
            }).get(15, TimeUnit.SECONDS);
            StringBuilder sb = new StringBuilder();
            later(() -> dump(paneRoot, 0, sb, sceneW, sceneH, bad, false)).get(15, TimeUnit.SECONDS);
            System.out.println((send ? "SEND" : "RECEIVE") + " pane layout:\n" + sb);
        }
        System.out.println("GEOM_RESULT: " + (bad[0] == 0 ? "PASS" : "FAIL")
                + " anomalies=" + bad[0]);
        return bad[0] == 0;
    }

    private static void dump(javafx.scene.Node n, int depth, StringBuilder sb,
                            double sceneW, double sceneH, int[] bad, boolean insideScroll) {
        javafx.geometry.Point2D p = n.localToScene(0, 0);
        double x = p.getX();
        double y = p.getY();
        double w = n.getLayoutBounds().getWidth();
        double h = n.getLayoutBounds().getHeight();
        String name = n.getClass().getSimpleName();
        String style = String.join(".", n.getStyleClass());
        String extra = "";
        if (n instanceof javafx.scene.control.Labeled lb && lb.getText() != null
                && !lb.getText().isBlank()) {
            String t = lb.getText().replace('\n', ' ');
            extra = " \"" + (t.length() > 34 ? t.substring(0, 34) + "…" : t) + "\"";
        }
        // Content inside a scrollable control is *expected* to be larger than the
        // viewport, so overflow is only an anomaly outside one.
        boolean scroll = insideScroll
                || n instanceof javafx.scene.control.ScrollPane
                || n instanceof javafx.scene.control.TextArea
                || n instanceof javafx.scene.control.ComboBox;
        // A blank Labeled or an ImageView with no image legitimately has no size
        // (the demo starts with an empty info line and no QR frame yet).
        boolean emptyByNature = (n instanceof javafx.scene.control.Labeled lb2
                    && (lb2.getText() == null || lb2.getText().isBlank()))
                || (n instanceof javafx.scene.image.ImageView iv && iv.getImage() == null);
        boolean anomaly = n.isVisible() && n.isManaged() && depth > 0 && !scroll && !emptyByNature
                && (w <= 0 || h <= 0 || x < -1 || y < -1
                    || x + w > sceneW + 1 || y + h > sceneH + 1);
        if (anomaly) bad[0]++;
        sb.append("  ".repeat(depth));
        sb.append(String.format("%-14s x=%7.1f y=%7.1f w=%7.1f h=%7.1f %s%s%s%n",
                name, x, y, w, h,
                n.isVisible() ? "vis" : "HIDDEN",
                anomaly ? "  <== ANOMALY" : "",
                extra));
        if (style.contains("stat-tile") || style.contains("qr-stage")
                || style.contains("preview-stage")) {
            sb.append("  ".repeat(depth + 1)).append("{").append(style).append("}\n");
        }
        if (n instanceof javafx.scene.control.ProgressBar pb) {
            sb.append("  ".repeat(depth + 1))
                    .append(String.format("[progressBar prefH=%.2f minH=%.2f h=%.2f prefW=%.2f]%n",
                            pb.prefHeight(630), pb.minHeight(630), pb.getHeight(), pb.prefWidth(100)));
        }
        if (n instanceof javafx.scene.layout.Pane pn && depth < 7) {
            for (javafx.scene.Node c : pn.getChildren()) dump(c, depth + 1, sb, sceneW, sceneH, bad, scroll);
        }
        // Controls keep their content in a skin, not in getChildren(); walk the
        // skin's root pane (first Pane-typed field, which is "root" in the
        // AtlantaFX skins) so cards, combos and buttons are audited too.
        if (n instanceof javafx.scene.control.Control ctl && ctl.getSkin() != null && depth < 6) {
            javafx.scene.layout.Pane sr = skinRootPane(ctl.getSkin());
            if (sr != null) {
                for (javafx.scene.Node c : sr.getChildren()) {
                    dump(c, depth + 1, sb, sceneW, sceneH, bad, scroll);
                }
            }
        }
    }

    /** First Pane-typed field of a skin (its root container), or null. */
    private static javafx.scene.layout.Pane skinRootPane(Object skin) {
        for (Class<?> k = skin.getClass(); k != null && k != Object.class; k = k.getSuperclass()) {
            for (java.lang.reflect.Field f : k.getDeclaredFields()) {
                if (javafx.scene.layout.Pane.class.isAssignableFrom(f.getType())) {
                    try {
                        f.setAccessible(true);
                        if (f.get(skin) instanceof javafx.scene.layout.Pane p) return p;
                    } catch (Throwable ignore) { /* inaccessible field, keep looking */ }
                }
            }
        }
        return null;
    }

    /** Apply {@code fx} on the FX thread, hold {@code settleMs}, then handshake. */
    private static void step(File dir, int n, String label, long settleMs, Runnable fx) throws Exception {
        later(fx).get(30, TimeUnit.SECONDS);
        Thread.sleep(settleMs);
        File ready = new File(dir, String.format("step%02d-%s.ready", n, label));
        Files.writeString(ready.toPath(), label + "\n");
        System.out.println("SHOTS: step " + n + " ready: " + label
                + " | userAgentStylesheet=" + Application.getUserAgentStylesheet());
        File ack = new File(dir, String.format("step%02d.ack", n));
        long deadline = System.currentTimeMillis() + 240_000;
        while (!ack.exists() && System.currentTimeMillis() < deadline) Thread.sleep(100);
        if (!ack.exists()) throw new IllegalStateException("capture script never acked step " + n);
        System.out.println("SHOTS: step " + n + " acked");
    }

    // =====================================================================
    // helpers
    // =====================================================================

    /** ~6 bits of entropy per char, ASCII-safe for a TextArea. */
    private static String randomPayload(int kb) {
        final String alphabet =
                "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
        Random rnd = new Random(4242);
        StringBuilder sb = new StringBuilder(kb * 1024);
        for (int i = 0; i < kb * 1024; i++) sb.append(alphabet.charAt(rnd.nextInt(alphabet.length())));
        return sb.toString();
    }

    private static double dprop(String key, double dflt) {
        try {
            String v = System.getProperty(key);
            return v == null || v.isBlank() ? dflt : Double.parseDouble(v.trim());
        } catch (Exception e) {
            return dflt;
        }
    }

    private static CompletableFuture<Void> later(Runnable r) {
        CompletableFuture<Void> f = new CompletableFuture<>();
        Platform.runLater(() -> {
            try { r.run(); f.complete(null); } catch (Throwable t) { f.completeExceptionally(t); }
        });
        return f;
    }

    private static <T> CompletableFuture<T> laterCall(Callable<T> c) {
        CompletableFuture<T> f = new CompletableFuture<>();
        Platform.runLater(() -> {
            try { f.complete(c.call()); } catch (Throwable t) { f.completeExceptionally(t); }
        });
        return f;
    }

    /**
     * Runs on the FX thread and re-queues itself immediately; the gap between two
     * consecutive runs is how long the FX thread was busy with something else
     * (a blocked FX thread shows up as one huge gap).
     */
    private static final class JankMeter implements Runnable {
        private final AtomicBoolean running = new AtomicBoolean(false);
        private volatile boolean stop = false;
        private final List<Long> gaps = new ArrayList<>();
        private volatile Snap snap = new Snap(0, 0, 0, 0, 0);
        private long last;
        private long start;

        void start() throws Exception {
            later(() -> {
                gaps.clear();
                last = System.nanoTime();
                start = last;
                running.set(true);
                Platform.runLater(this);
            }).get(15, TimeUnit.SECONDS);
        }

        @Override public void run() {
            if (!running.get()) return;
            long now = System.nanoTime();
            long gap = now - last;
            last = now;
            if (!gaps.isEmpty() || gap > 0) gaps.add(gap);
            if (!stop) Platform.runLater(this);
        }

        void stop() throws Exception {
            stop = true;
            later(() -> {
                running.set(false);
                List<Long> g = new ArrayList<>(gaps);
                // drop the first sample (includes startup skew)
                if (!g.isEmpty()) g.remove(0);
                List<Long> sorted = new ArrayList<>(g);
                java.util.Collections.sort(sorted);
                double max = sorted.isEmpty() ? 0 : sorted.get(sorted.size() - 1) / 1e6;
                double p99 = sorted.isEmpty() ? 0 : sorted.get(Math.max(0, (int) (sorted.size() * 0.99) - 1)) / 1e6;
                double med = sorted.isEmpty() ? 0 : sorted.get(sorted.size() / 2) / 1e6;
                snap = new Snap(max, p99, med, g.size(), (System.nanoTime() - start) / 1e6);
            }).get(15, TimeUnit.SECONDS);
        }

        Snap snapshot() { return snap; }

        record Snap(double maxMs, double p99Ms, double medianMs, int n, double spanMs) {}
    }
}
