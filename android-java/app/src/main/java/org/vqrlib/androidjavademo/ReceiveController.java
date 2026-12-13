package org.vqrlib.androidjavademo;

import android.content.Context;
import android.util.Log;
import android.util.Size;

import androidx.camera.core.CameraSelector;
import androidx.camera.core.ImageAnalysis;
import androidx.camera.core.ImageProxy;
import androidx.camera.core.Preview;
import androidx.camera.core.resolutionselector.ResolutionSelector;
import androidx.camera.core.resolutionselector.ResolutionStrategy;
import androidx.camera.lifecycle.ProcessCameraProvider;
import androidx.camera.view.PreviewView;
import androidx.core.content.ContextCompat;
import androidx.lifecycle.LifecycleOwner;

import org.vqrlib.PushResult;
import org.vqrlib.Scheme;
import org.vqrlib.VqrLib;
import org.vqrlib.VqrReceiver;

import java.nio.ByteBuffer;
import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.ThreadFactory;
import java.util.concurrent.TimeUnit;

/**
 * Drives the receive side of the demo: CameraX {@code ImageAnalysis} in
 * {@code YUV_420_888} → Y-plane extraction (stride-correct) →
 * {@link VqrReceiver#pushGray(int, int, byte[])}.
 *
 * <h2>Threading / JNI handle confinement</h2>
 * <p>The {@link VqrReceiver} handle is single-threaded, so it is <b>confined to
 * one executor</b>: it is created, pushed into, reset, and closed inside
 * {@code frameExecutor} tasks. The analyzer is bound to that same executor, so
 * FIFO ordering guarantees a {@code close()} can never overlap a
 * {@code pushGray()} that is still in flight. {@link #stop()} unbinds the camera
 * first (main thread), then queues the close, then shuts the executor down and
 * waits for it.</p>
 */
final class ReceiveController {

    private static final String TAG = "vqrlib-java-demo";

    interface Callback {
        void onStatus(String message);
        void onStats(Stats stats);
        /** @param suggestedFilename sender-proposed file name, or null */
        void onCompleted(byte[] data, int rotationDegrees, String suggestedFilename);
        void onReceiveError(String message);
    }

    /** Mutable snapshot of the receive counters (copied before being posted). */
    static final class Stats {
        long framesScanned;
        long framesSkipped;      // no QR in frame, or a foreign QR the receiver could not use
        long framesForeign;      // subset of skipped: a QR WAS found, but not a vqrlib one
        long framesNoQr;         // subset of skipped: no QR code in the frame at all
        long framesAccepted;
        long framesFailed;       // extraction / native errors
        long receivedChunks;
        long totalChunks;
        float progress;
        double framesPerSecond;
        int frameWidth;
        int frameHeight;
        int rowStride;
        int pixelStride;
        boolean paddedStride;
        int rotationDegrees;

        Stats copy() {
            Stats s = new Stats();
            s.framesScanned = framesScanned;
            s.framesSkipped = framesSkipped;
            s.framesForeign = framesForeign;
            s.framesNoQr = framesNoQr;
            s.framesAccepted = framesAccepted;
            s.framesFailed = framesFailed;
            s.receivedChunks = receivedChunks;
            s.totalChunks = totalChunks;
            s.progress = progress;
            s.framesPerSecond = framesPerSecond;
            s.frameWidth = frameWidth;
            s.frameHeight = frameHeight;
            s.rowStride = rowStride;
            s.pixelStride = pixelStride;
            s.paddedStride = paddedStride;
            s.rotationDegrees = rotationDegrees;
            return s;
        }
    }

    private final Callback callback;
    private final android.os.Handler main;

    private ExecutorService frameExecutor;
    /** Confined to {@link #frameExecutor}. Never touched from the main thread. */
    private VqrReceiver receiver;
    /** QR codes ingested per camera frame (multi-channel reception); set by start(). */
    private volatile int maxCodes = 1;
    private volatile boolean completed = false;
    private final Stats stats = new Stats();

    // fps measurement window
    private long windowStartNs;
    private int windowFrames;

    private ProcessCameraProvider provider;

    ReceiveController(Callback callback, android.os.Handler main) {
        this.callback = callback;
        this.main = main;
    }

    boolean isRunning() {
        return frameExecutor != null && !frameExecutor.isShutdown();
    }

    /**
     * Starts the receiver + camera.
     *
     * @param analysisWidth target analysis width in px (height derived 4:3)
     */
    void start(final Context context, final LifecycleOwner lifecycleOwner,
              final PreviewView previewView, final Scheme scheme, final int analysisWidth,
              final int maxCodes) {
        stop();
        this.maxCodes = Math.max(1, maxCodes);

        final ExecutorService ex = Executors.newSingleThreadExecutor(new ThreadFactory() {
            @Override
            public Thread newThread(Runnable r) {
                Thread t = new Thread(r, "vqr-frames");
                t.setDaemon(true);
                return t;
            }
        });
        frameExecutor = ex;

        // Create the receiver on the executor that will own it forever.
        ex.execute(new Runnable() {
            @Override
            public void run() {
                try {
                    receiver = new VqrReceiver(scheme);
                    completed = false;
                    resetCountersLocked();
                    postStatus("receiver ready (" + scheme + ") — waiting for frames…");
                } catch (Throwable t) {
                    postError("receiver creation failed: " + msg(t));
                }
            }
        });

        // Bind CameraX on the main thread.
        try {
            ProcessCameraProvider.getInstance(context).addListener(new Runnable() {
                @Override
                public void run() {
                    try {
                        ProcessCameraProvider p = ProcessCameraProvider.getInstance(context).get();
                        provider = p;

                        Preview preview = new Preview.Builder().build();
                        preview.setSurfaceProvider(previewView.getSurfaceProvider());

                        ResolutionSelector selector = new ResolutionSelector.Builder()
                                .setResolutionStrategy(new ResolutionStrategy(
                                        new Size(analysisWidth, analysisWidth * 3 / 4),
                                        ResolutionStrategy.FALLBACK_RULE_CLOSEST_HIGHER_THEN_LOWER))
                                .build();

                        ImageAnalysis analysis = new ImageAnalysis.Builder()
                                .setBackpressureStrategy(ImageAnalysis.STRATEGY_KEEP_ONLY_LATEST)
                                .setResolutionSelector(selector)
                                .build();

                        // The analyzer runs on the receiver's executor — that is
                        // what makes the handle confinement work.
                        analysis.setAnalyzer(ex, new ImageAnalysis.Analyzer() {
                            @Override
                            public void analyze(ImageProxy imageProxy) {
                                onFrame(imageProxy);
                            }
                        });

                        p.unbindAll();
                        p.bindToLifecycle(lifecycleOwner, CameraSelector.DEFAULT_BACK_CAMERA, preview, analysis);
                        postStatus("scanning… point the camera at an animated QR");
                    } catch (Throwable t) {
                        Log.e(TAG, "camera bind failed", t);
                        postError("camera start failed: " + msg(t));
                    }
                }
            }, ContextCompat.getMainExecutor(context));
        } catch (Throwable t) {
            Log.e(TAG, "camera provider unavailable", t);
            postError("camera provider unavailable: " + msg(t));
        }
    }

    /**
     * Unbinds the camera, then closes the receiver on its own thread, then shuts
     * the executor down. Must be called from the main thread (CameraX requirement).
     */
    void stop() {
        try {
            if (provider != null) {
                provider.unbindAll();
            }
        } catch (Throwable t) {
            Log.w(TAG, "unbindAll failed", t);
        }
        provider = null;

        final ExecutorService ex = frameExecutor;
        frameExecutor = null;
        if (ex != null) {
            ex.execute(new Runnable() {
                @Override
                public void run() {
                    if (receiver != null) {
                        try {
                            receiver.close();
                        } catch (Throwable ignored) {
                            // native already gone; nothing to do
                        }
                        receiver = null;
                    }
                }
            });
            ex.shutdown();
            try {
                if (!ex.awaitTermination(3, TimeUnit.SECONDS)) {
                    Log.w(TAG, "frame executor did not terminate in 3s");
                }
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
            }
        }
    }

    /** Resets the transfer so a new payload can be received with the same handle. */
    void reset() {
        final ExecutorService ex = frameExecutor;
        if (ex == null || ex.isShutdown()) {
            postStatus("receiver not running");
            return;
        }
        ex.execute(new Runnable() {
            @Override
            public void run() {
                try {
                    if (receiver != null) {
                        receiver.reset();
                    }
                    completed = false;
                    resetCountersLocked();
                    postStatus("reset — scanning…");
                } catch (Throwable t) {
                    postError("reset failed: " + msg(t));
                }
            }
        });
    }

    /** Runs on {@code frameExecutor}. */
    private void onFrame(ImageProxy proxy) {
        if (proxy == null) {
            return;
        }
        try {
            final int width = proxy.getWidth();
            final int height = proxy.getHeight();
            final int rotation = proxy.getImageInfo().getRotationDegrees();
            ImageProxy.PlaneProxy yPlane = proxy.getPlanes()[0];
            ByteBuffer buffer = yPlane.getBuffer();
            final int rowStride = yPlane.getRowStride();
            final int pixelStride = yPlane.getPixelStride();

            stats.frameWidth = width;
            stats.frameHeight = height;
            stats.rowStride = rowStride;
            stats.pixelStride = pixelStride;
            stats.paddedStride = YuvYPlane.isPadded(width, rowStride, pixelStride);
            stats.rotationDegrees = rotation;
            stats.framesScanned++;
            tickFps();

            // Periodic trace: the rowStride values from a real HAL are the first
            // thing to look at when nothing decodes.
            if (stats.framesScanned == 1 || stats.framesScanned % 30 == 0) {
                Log.i(TAG, "frame " + stats.framesScanned + ": " + width + "x" + height
                        + " rowStride=" + rowStride + " pixelStride=" + pixelStride
                        + (stats.paddedStride ? " (PADDED — de-interleaving row by row)" : " (packed)")
                        + " rotation=" + rotation);
            }

            tickFps();

            byte[] gray;
            try {
                byte[] src = new byte[buffer.remaining()];
                buffer.get(src);
                gray = YuvYPlane.extract(width, height, src, rowStride, pixelStride);
            } catch (Throwable t) {
                stats.framesFailed++;
                postStats();
                Log.w(TAG, "Y-plane extraction failed: " + msg(t));
                return;
            }

            if (completed || receiver == null) {
                return;
            }

            PushResult result;
            if (maxCodes > 1) {
                // Grid-aware ingest: the 2×2 sender layout DEFEATS the
                // whole-image multi-code detector, so scan single-code
                // cells instead; the whole-frame union pass runs ONLY when the
                // grid came up completely empty (layout mismatch or total
                // miss — a partial hit means the split is aligned).
                int cols = 2;
                int rows = maxCodes == 4 ? 2 : 1;
                List<byte[]> wires = new ArrayList<>(
                        VqrLib.scanGrayGrid(gray, width, height, cols, rows, 1));
                if (wires.isEmpty()) {
                    wires.addAll(VqrLib.scanGrayMulti(gray, width, height, maxCodes));
                }
                result = PushResult.SKIPPED;
                for (byte[] w : wires) {
                    result = receiver.pushWire(w);
                    if (result == PushResult.COMPLETE) break;
                }
            } else {
                result = receiver.pushGray(width, height, gray);
            }
            switch (result) {
                case COMPLETE: {
                    completed = true;
                    // Sender-suggested filename, read before the payload is taken.
                    final String suggested = receiver.filename();
                    byte[] data = receiver.takeData();
                    stats.progress = 1f;
                    stats.receivedChunks = receiver.receivedChunks();
                    stats.totalChunks = receiver.totalChunks();
                    postStats();
                    main.post(new Runnable() {
                        @Override
                        public void run() {
                            callback.onCompleted(data, rotation, suggested);
                        }
                    });
                    Log.i(TAG, "transfer complete: " + (data == null ? 0 : data.length) + " bytes");
                    break;
                }
                case ACCEPTED: {
                    stats.framesAccepted++;
                    stats.receivedChunks = receiver.receivedChunks();
                    stats.totalChunks = receiver.totalChunks();
                    stats.progress = receiver.progress();
                    postStats();
                    break;
                }
                case SKIPPED:
                default: {
                    stats.framesSkipped++;
                    // PushResult cannot tell "no QR in frame" from "foreign QR" --
                    // but the receiver's own counters can, so ask it instead of
                    // lumping the two together. A rising foreign count with zero
                    // progress is the scheme-mismatch signature.
                    long foreign = receiver.foreignFrames();
                    long missed = receiver.missedFrames();
                    stats.framesForeign = foreign;
                    stats.framesNoQr = missed;
                    postStats();
                    break;
                }
            }
        } catch (Throwable t) {
            stats.framesFailed++;
            Log.e(TAG, "frame processing failed", t);
            postError("frame failed: " + msg(t));
        } finally {
            // MUST close or CameraX stalls the stream after ~a few frames.
            try {
                proxy.close();
            } catch (Throwable ignored) {
            }
        }
    }

    private void tickFps() {
        long now = System.nanoTime();
        if (windowStartNs == 0L) {
            windowStartNs = now;
            windowFrames = 0;
            return;
        }
        windowFrames++;
        double elapsedSec = (now - windowStartNs) / 1_000_000_000.0;
        if (elapsedSec >= 1.0) {
            stats.framesPerSecond = windowFrames / elapsedSec;
            windowStartNs = now;
            windowFrames = 0;
        }
    }

    private void resetCountersLocked() {
        stats.framesScanned = 0;
        stats.framesSkipped = 0;
        stats.framesForeign = 0;
        stats.framesNoQr = 0;
        stats.framesAccepted = 0;
        stats.framesFailed = 0;
        stats.receivedChunks = 0;
        stats.totalChunks = 0;
        stats.progress = 0f;
        stats.framesPerSecond = 0;
        windowStartNs = 0L;
        windowFrames = 0;
    }

    private void postStats() {
        final Stats snapshot = stats.copy();
        main.post(new Runnable() {
            @Override
            public void run() {
                callback.onStats(snapshot);
            }
        });
    }

    private void postStatus(String s) {
        final String f = s;
        main.post(new Runnable() {
            @Override
            public void run() {
                callback.onStatus(f);
            }
        });
    }

    private void postError(String s) {
        final String f = s;
        main.post(new Runnable() {
            @Override
            public void run() {
                callback.onReceiveError(f);
            }
        });
    }

    private static String msg(Throwable t) {
        return t.getMessage() != null ? t.getMessage() : t.getClass().getSimpleName();
    }
}
