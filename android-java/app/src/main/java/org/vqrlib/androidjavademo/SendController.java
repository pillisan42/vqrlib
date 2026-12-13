package org.vqrlib.androidjavademo;

import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.os.Handler;

import org.vqrlib.EncodeConfig;
import org.vqrlib.VqrException;
import org.vqrlib.VqrSender;

/**
 * Drives the send side of the demo.
 *
 * <p>All JNI work happens on one dedicated thread ({@code vqr-send-loop}): the
 * {@link VqrSender} handle is created, used frame after frame, and closed on that
 * same thread. The main thread never touches the handle and never encodes — it
 * only receives already-decoded {@link Bitmap}s posted through the
 * {@link Handler}.</p>
 *
 * <p>Frame pacing is wall-clock based ({@code nextTick += interval}) so a slow
 * frame shifts the schedule instead of accumulating drift; if we fall more than
 * one interval behind we resync rather than burst-firing frames.</p>
 */
final class SendController {

    interface Callback {
        void onStarted(int frameCount, long payloadBytes, long wireBytes, float loopSeconds, int fps);
        /** One bitmap per QR channel, phase-shifted (channel k shows frame k·N/channels). */
        void onFrame(int index, int frameCount, Bitmap[] bitmaps, int pngBytes);
        void onFinished(String reason);
        void onSendError(String message);
    }

    private final Callback callback;
    private final Handler main;

    private volatile boolean running = false;
    private volatile Thread loopThread;

    SendController(Callback callback, Handler main) {
        this.callback = callback;
        this.main = main;
    }

    boolean isRunning() {
        return running;
    }

    /** Starts the frame loop. Returns immediately; work happens off the main thread. */
    void start(final byte[] payload, final EncodeConfig cfg, final int fps, final int channels) {
        stop();
        running = true;
        Thread t = new Thread(new Runnable() {
            @Override
            public void run() {
                loop(payload, cfg, fps, channels);
            }
        }, "vqr-send-loop");
        t.setDaemon(true);
        loopThread = t;
        t.start();
    }

    /**
     * Stops the loop and waits for the loop thread to finish closing its native
     * handle, so a subsequent {@code start()} never races a half-closed sender.
     */
    void stop() {
        running = false;
        Thread t = loopThread;
        if (t != null && t != Thread.currentThread()) {
            try {
                t.join(3000L);
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
            }
        }
        loopThread = null;
        running = false;
    }

    private void loop(byte[] payload, EncodeConfig cfg, int fps, int channels) {
        VqrSender sender = null;
        try {
            sender = new VqrSender(payload, cfg);
            final int frameCount = sender.frameCount();
            final long payloadBytes = sender.payloadLen();
            final long wireBytes = sender.wirePayloadLen();
            final float loopSeconds = sender.loopDurationSecs();
            if (frameCount <= 0) {
                throw new VqrException("sender reported 0 frames");
            }
            main.post(new Runnable() {
                @Override
                public void run() {
                    callback.onStarted(frameCount, payloadBytes, wireBytes, loopSeconds, fps);
                }
            });

            final long intervalNs = fps > 0 ? (1_000_000_000L / fps) : 100_000_000L;
            final int nCh = Math.max(1, channels);
            long nextTick = System.nanoTime();
            int index = 0;

            while (running) {
                // Encode + decode happen HERE, off the main thread. With N channels
                // each tick renders N phase-shifted frames (channel k starts at
                // frame k·frameCount/N) so one camera capture ingests N chunks.
                final Bitmap[] bmps = new Bitmap[nCh];
                int pngBytesSum = 0;
                for (int k = 0; k < nCh; k++) {
                    int idxK = (index + k * frameCount / nCh) % frameCount;
                    byte[] png = sender.renderPng(idxK);
                    Bitmap bmp = BitmapFactory.decodeByteArray(png, 0, png.length);
                    if (bmp == null) {
                        throw new VqrException("could not decode rendered PNG frame " + idxK);
                    }
                    bmps[k] = bmp;
                    pngBytesSum += png.length;
                }
                final int pngBytes = pngBytesSum;
                final int idx = index;
                main.post(new Runnable() {
                    @Override
                    public void run() {
                        if (running) {
                            callback.onFrame(idx, frameCount, bmps, pngBytes);
                        } else {
                            for (Bitmap b : bmps) {
                                if (b != null) b.recycle();
                            }
                        }
                    }
                });

                index = (index + 1) % frameCount;

                nextTick += intervalNs;
                long waitNs = nextTick - System.nanoTime();
                if (waitNs > 0) {
                    try {
                        Thread.sleep(waitNs / 1_000_000L, (int) (waitNs % 1_000_000L));
                    } catch (InterruptedException e) {
                        Thread.currentThread().interrupt();
                        break;
                    }
                } else {
                    // Fell behind by more than a frame: resync, don't burst.
                    nextTick = System.nanoTime();
                }
            }
        } catch (Throwable t) {
            final String msg = t.getMessage() != null ? t.getMessage() : t.getClass().getSimpleName();
            main.post(new Runnable() {
                @Override
                public void run() {
                    callback.onSendError("send failed: " + msg);
                }
            });
        } finally {
            // Free the JNI handle on the thread that created and used it.
            if (sender != null) {
                try {
                    sender.close();
                } catch (Throwable ignored) {
                    // already-closed / native error: nothing useful to do here
                }
            }
            running = false;
            loopThread = null;
            main.post(new Runnable() {
                @Override
                public void run() {
                    callback.onFinished("stopped");
                }
            });
        }
    }
}
