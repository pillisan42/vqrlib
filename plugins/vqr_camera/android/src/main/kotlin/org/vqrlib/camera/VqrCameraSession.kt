package org.vqrlib.camera

import android.content.Context
import android.hardware.camera2.CaptureRequest
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Range
import android.util.Size
import android.view.Surface
import androidx.camera.camera2.interop.Camera2Interop
import androidx.camera.camera2.interop.ExperimentalCamera2Interop
import androidx.camera.core.Camera
import androidx.camera.core.CameraSelector
import androidx.camera.core.DisplayOrientedMeteringPointFactory
import androidx.camera.core.FocusMeteringAction
import androidx.camera.core.ImageAnalysis
import androidx.camera.core.ImageProxy
import androidx.camera.core.Preview
import androidx.camera.core.UseCase
import androidx.camera.core.resolutionselector.ResolutionSelector
import androidx.camera.core.resolutionselector.ResolutionStrategy
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.lifecycle.LifecycleOwner
import io.flutter.view.TextureRegistry
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicLong

/**
 * One camera receive session: CameraX ImageAnalysis frames are copied (Y
 * plane) and closed immediately so the camera pipeline is never blocked by
 * decoding; a small pool of scan workers calls the stateless Rust scan
 * ([VqrCameraNative.nativeScanFrame]); results are ingested serially into the
 * Rust receive session. Only KB-sized events cross back to Dart.
 *
 * Thread model:
 *  - analyzerExecutor  : CameraX delivers frames here (single thread).
 *  - scanPool          : N worker threads run the Rust scan (parallel).
 *  - ingestExecutor    : single thread; serial Receiver ingest + completion.
 *  - statsScheduler    : 4 Hz diagnostics tick.
 */
class VqrCameraSession(
    private val context: Context,
    private val lifecycleOwner: LifecycleOwner,
    private val textureRegistry: TextureRegistry,
    private val onEvent: (Map<String, Any?>) -> Unit,
) {
    // --- configuration (set via configure()) -------------------------------
    private var reqWidth = 1920
    private var reqHeight = 1080
    private var reqFps = 30
    private var channels = 4
    private var scheme = 2
    private var scanThreads = 3

    // Grid geometry: 4 channels -> 2x2, 2 -> one row (2x1 split), 1 -> none.
    private var cols = 2
    private var rows = 2

    // --- state ---------------------------------------------------------------
    @Volatile private var sessionHandle = 0L
    @Volatile private var scanning = false

    // Preview rendering: CameraX draws into a Flutter SurfaceProducer texture
    // (same technique as the camera plugin's CameraPreview). A texture-backed
    // preview is an ordinary Flutter render object, so Center/AspectRatio/
    // clipping all position it correctly — hybrid-composition PlatformViews
    // have a long history of being misplaced (top-left bug).
    private var surfaceProducer: TextureRegistry.SurfaceProducer? = null
    private var cameraProvider: ProcessCameraProvider? = null
    private var boundCamera: Camera? = null

    private val mainHandler = Handler(Looper.getMainLooper())
    private val analyzerExecutor = Executors.newSingleThreadExecutor { r ->
        Thread(r, "vqr-analyzer")
    }
    private var scanPool: java.util.concurrent.ExecutorService? = null
    private val ingestExecutor = Executors.newSingleThreadExecutor { r ->
        Thread(r, "vqr-ingest")
    }
    private val statsScheduler = Executors.newSingleThreadScheduledExecutor { r ->
        Thread(r, "vqr-stats")
    }
    private var statsTimer: ScheduledFuture<*>? = null

    // Y-plane buffer pool: one reusable ByteArray per in-flight frame + slack.
    private class Slot(val buf: ByteArray)
    @Volatile private var bufferPool: ArrayBlockingQueue<Slot>? = null

    // --- diagnostics (cumulative; deltas snapshotted on the stats thread) ----
    /** Actual analysis resolution of the latest frame (diagnostics). */
    @Volatile private var lastFrameW = 0
    @Volatile private var lastFrameH = 0
    private val framesTotal = AtomicLong()
    private val framesDropped = AtomicLong()
    private val scansTotal = AtomicLong()
    private val scanMsTotal = AtomicLong()
    private val gridCodesTotal = AtomicLong()
    private val unionCodesTotal = AtomicLong()
    // Back-camera sensor orientation in degrees (typically 90). Cached at open().
    private var sensorOrientation = 90

    // Stats-thread-only snapshots (single writer).
    private var lastFrames = 0L
    private var lastScans = 0L
    private var lastScanMs = 0L
    private var lastReceived = 0
    private var lastStatsNanos = 0L

    // ------------------------------------------------------------------ API --

    fun configure(
        width: Int,
        height: Int,
        fps: Int,
        channels: Int,
        scheme: Int,
        scanThreads: Int,
    ) {
        reqWidth = width.coerceIn(320, 4096)
        reqHeight = height.coerceIn(240, 4096)
        reqFps = fps.coerceIn(0, 240)
        this.channels = channels.coerceIn(1, 16)
        this.scheme = scheme
        this.scanThreads = scanThreads.coerceIn(1, 8)
        cols = if (this.channels >= 4) 2 else if (this.channels == 2) 2 else 1
        rows = if (this.channels >= 4) 2 else 1
    }

    /**
     * Opens the camera and starts scanning. Call after configure().
     *
     * Returns the Flutter texture id the preview renders into (0 on failure
     * paths handled by the error event).
     */
    @OptIn(ExperimentalCamera2Interop::class)
    fun open(): Long {
        val producer = textureRegistry.createSurfaceProducer()
        surfaceProducer = producer
        sensorOrientation = readSensorOrientation()
        val future = ProcessCameraProvider.getInstance(context)
        val executor = java.util.concurrent.Executor { r -> mainHandler.post(r) }
        future.addListener({
            try {
                cameraProvider = future.get()
                bindCamera()
            } catch (t: Throwable) {
                emit(mapOf("event" to "error", "message" to (t.message ?: t.toString())))
            }
        }, executor)
        return producer.id()
    }

    /**
     * (Re)binds preview + analysis to the camera. Called by [open] and by
     * [attachPreviewView] when the preview PlatformView mounts late.
     */
    @OptIn(ExperimentalCamera2Interop::class)
    private fun bindCamera() {
        val provider = cameraProvider ?: return
        provider.unbindAll()

        val selector = CameraSelector.DEFAULT_BACK_CAMERA

        // --- ImageAnalysis with resolution + fps requests -------------------
        val analysisBuilder = ImageAnalysis.Builder()
            .setBackpressureStrategy(ImageAnalysis.STRATEGY_KEEP_ONLY_LATEST)
            .setResolutionSelector(
                ResolutionSelector.Builder()
                    .setResolutionStrategy(
                        ResolutionStrategy(
                            Size(reqWidth, reqHeight),
                            ResolutionStrategy.FALLBACK_RULE_CLOSEST_HIGHER_THEN_LOWER,
                        )
                    )
                    .build()
            )
        if (reqFps > 0) {
            // Best-effort AE fps request (same technique as the
            // camera_android_camerax plugin). Request a RANGE, not a fixed
            // rate: many HALs cannot deliver high-res YUV analysis at 60fps
            // and silently drop the RESOLUTION to hit the fixed rate — which
            // kills dense-code decoding. A (30, 60) range lets the HAL keep
            // full resolution and pick a rate it can actually sustain.
            val lo = if (reqFps >= 50) 30 else reqFps
            val extender = Camera2Interop.Extender(analysisBuilder)
            extender.setCaptureRequestOption(
                CaptureRequest.CONTROL_AE_TARGET_FPS_RANGE,
                Range(lo, reqFps),
            )
        }
        val analysis = analysisBuilder.build()

        val useCases = mutableListOf<UseCase>(analysis)
        val producer = surfaceProducer
        if (producer != null) {
            val preview = Preview.Builder()
                // NOTE: SurfaceProducer buffers ignore the camera transform
                // (same finding as camera_android_camerax), so targetRotation
                // does NOT make the texture upright — Dart compensates with a
                // RotatedBox built from previewQuarterTurns (see stats).
                .setTargetRotation(displayRotation())
                // Force a deterministic 4:3 preview surface so the Dart side
                // can lay it out without distortion (inner AspectRatio 4/3).
                .setResolutionSelector(
                    ResolutionSelector.Builder()
                        .setResolutionStrategy(
                            ResolutionStrategy(
                                Size(1280, 960),
                                ResolutionStrategy.FALLBACK_RULE_CLOSEST_HIGHER_THEN_LOWER,
                            )
                        )
                        .build()
                )
                .build()
            preview.setSurfaceProvider { request ->
                producer.setCallback(object : TextureRegistry.SurfaceProducer.Callback {
                    override fun onSurfaceAvailable() {}
                    override fun onSurfaceCleanup() {
                        // Surface destroyed under us: let CameraX re-request.
                        request.invalidate()
                    }
                })
                producer.setSize(request.resolution.width, request.resolution.height)
                val flutterSurface = producer.getForcedNewSurface()
                request.provideSurface(
                    flutterSurface,
                    Executors.newSingleThreadExecutor(),
                ) { /* SurfaceRequest.Result — preview only, nothing to do */ }
            }
            useCases.add(0, preview)
        }
        boundCamera = provider.bindToLifecycle(lifecycleOwner, selector, *useCases.toTypedArray())

        if (!scanning) {
            // First bind: start the pipelines. Rebinds keep them running.
            scanPool = Executors.newFixedThreadPool(scanThreads) { r ->
                Thread(r, "vqr-scan")
            }
            sessionHandle = VqrCameraNative.nativeSessionNew(scheme)
            resetDiagnostics()
            startStatsTimer()
        }
        analysis.setAnalyzer(analyzerExecutor) { proxy -> onFrame(proxy) }
        scanning = true
    }

    /** Creates a fresh receive session (after a completed transfer). */
    fun newSession() {
        ingestExecutor.execute {
            if (sessionHandle != 0L) {
                VqrCameraNative.nativeSessionFree(sessionHandle)
            }
            sessionHandle = VqrCameraNative.nativeSessionNew(scheme)
            resetDiagnostics()
        }
    }

    /** Tears everything down. The session object is not reusable afterwards. */
    fun close() {
        scanning = false
        statsTimer?.cancel(false)
        statsTimer = null
        try {
            cameraProvider?.unbindAll()
        } catch (_: Throwable) {
        }
        cameraProvider = null
        boundCamera = null
        surfaceProducer?.release()
        surfaceProducer = null
        scanPool?.shutdown()
        scanPool = null
        bufferPool = null
        ingestExecutor.execute {
            if (sessionHandle != 0L) {
                VqrCameraNative.nativeSessionFree(sessionHandle)
                sessionHandle = 0L
            }
            ingestExecutor.shutdown()
        }
        analyzerExecutor.shutdown()
        statsScheduler.shutdown()
    }

    // ------------------------------------------------------------- pipeline --

    private fun onFrame(imageProxy: ImageProxy) {
        if (!scanning) {
            imageProxy.close()
            return
        }
        framesTotal.incrementAndGet()
        lastFrameW = imageProxy.width
        lastFrameH = imageProxy.height
        val planes = imageProxy.planes
        val plane = planes?.firstOrNull()
        if (plane == null || plane.buffer == null) {
            imageProxy.close()
            framesDropped.incrementAndGet()
            return
        }
        val w = imageProxy.width
        val h = imageProxy.height
        val stride = plane.rowStride
        if (w <= 0 || h <= 0 || stride <= 0) {
            imageProxy.close()
            framesDropped.incrementAndGet()
            return
        }
        // Lazily size the buffer pool from the first frame's geometry.
        synchronized(this) {
            if (bufferPool == null) {
                val size = stride * h
                val queue = ArrayBlockingQueue<Slot>(scanThreads + 1)
                repeat(scanThreads + 1) { queue.offer(Slot(ByteArray(size))) }
                bufferPool = queue
            }
        }
        val pool = bufferPool!!
        val slot = pool.poll()
        if (slot == null) {
            // All buffers busy: scans are backed up, drop the frame.
            imageProxy.close()
            framesDropped.incrementAndGet()
            return
        }
        try {
            if (stride * h > slot.buf.size) {
                // Resolution grew since the pool was sized: skip this frame.
                pool.offer(slot)
                imageProxy.close()
                framesDropped.incrementAndGet()
                return
            }
            val src = plane.buffer
            if (src.limit() < stride * h) {
                pool.offer(slot)
                imageProxy.close()
                framesDropped.incrementAndGet()
                return
            }
            // Copy the Y plane (padding included; Rust de-pads). Unpadded
            // frames (stride == width, the common case) go in ONE bulk copy —
            // a per-row loop of position()/get() calls is several times
            // slower and matters at 4K.
            if (stride == w) {
                src.position(0)
                src.get(slot.buf, 0, stride * h)
            } else {
                for (row in 0 until h) {
                    val off = row * stride
                    src.position(off)
                    src.get(slot.buf, off, stride)
                }
            }
            // ... then release the camera immediately: the pipeline is free
            // while the (slower) Rust scan runs on the pool.
            imageProxy.close()

            val expected = channels
            val maxCodes = (channels * 2).coerceAtLeast(2)
            val c = cols
            val r = rows
            scanPool?.execute {
                try {
                    val result =
                        VqrCameraNative.nativeScanFrame(slot.buf, w, h, stride, c, r, maxCodes, expected)
                    if (result != null) {
                        scansTotal.incrementAndGet()
                        ingestExecutor.execute { ingest(result) }
                    }
                } catch (_: Throwable) {
                    // VqrCameraException already surfaced via Rust's throw;
                    // keep the pipeline alive.
                } finally {
                    bufferPool?.offer(slot)
                }
            }
        } catch (_: Throwable) {
            bufferPool?.offer(slot)
            try {
                imageProxy.close()
            } catch (_: Throwable) {
            }
        }
    }

    /** Parses a scan result, updates diagnostics, ingests into the session. */
    private fun ingest(result: ByteArray) {
        val handle = sessionHandle
        if (handle == 0L || result.size < 16) return
        try {
            // Rust packs little-endian; ByteBuffer defaults to big-endian.
            val bb = ByteBuffer.wrap(result).order(ByteOrder.LITTLE_ENDIAN)
            val wireCount = bb.int
            val grid = bb.int
            val union = bb.int
            val ms = bb.int
            if (wireCount < 0) return
            scanMsTotal.addAndGet(ms.toLong())
            gridCodesTotal.addAndGet(grid.toLong())
            unionCodesTotal.addAndGet(union.toLong())

            val outcome = VqrCameraNative.nativeSessionIngest(handle, result)
            if (outcome == 2) {
                val payload = VqrCameraNative.nativeSessionTakeData(handle)
                val filename = VqrCameraNative.nativeSessionFilename(handle)
                emit(
                    mapOf(
                        "event" to "complete",
                        "payload" to (payload ?: ByteArray(0)),
                        "filename" to (filename ?: ""),
                    )
                )
            }
        } catch (_: Throwable) {
            // Diagnostics only; never take the pipeline down.
        }
    }

    // ------------------------------------------------------------ diagnostics

    private fun resetDiagnostics() {
        framesTotal.set(0)
        framesDropped.set(0)
        scansTotal.set(0)
        scanMsTotal.set(0)
        gridCodesTotal.set(0)
        unionCodesTotal.set(0)
    }

    private fun startStatsTimer() {
        lastStatsNanos = System.nanoTime()
        statsTimer = statsScheduler.scheduleAtFixedRate({
            try {
                statsTick()
            } catch (_: Throwable) {
            }
        }, 250, 250, TimeUnit.MILLISECONDS)
    }

    /** Runs on the stats thread: computes rates and emits one stats event. */
    private fun statsTick() {
        val now = System.nanoTime()
        val dtNanos = (now - lastStatsNanos).coerceAtLeast(1_000_000L)
        lastStatsNanos = now

        var received = 0
        var total = 0
        var progress = 0.0
        var missed = 0L
        var foreign = 0L
        var chunkLen = 0
        val handle = sessionHandle
        if (handle != 0L) {
            val stats = VqrCameraNative.nativeSessionStats(handle)
            if (stats != null && stats.size >= 44) {
                // Rust packs little-endian; ByteBuffer defaults to big-endian.
                val bb = ByteBuffer.wrap(stats).order(ByteOrder.LITTLE_ENDIAN)
                received = bb.long.toInt()
                total = bb.long.toInt()
                progress = bb.float.toDouble()
                missed = bb.long
                foreign = bb.long
                chunkLen = bb.int
            }
        }

        val frames = framesTotal.get()
        val scans = scansTotal.get()
        val scanMs = scanMsTotal.get()
        val dFrames = frames - lastFrames
        val dScans = scans - lastScans
        val dScanMs = scanMs - lastScanMs
        val dReceived = received - lastReceived
        lastFrames = frames
        lastScans = scans
        lastScanMs = scanMs
        lastReceived = received

        val secs = dtNanos / 1_000_000_000.0
        val event: MutableMap<String, Any?> = HashMap()
        event["event"] = "stats"
        event["received"] = received
        event["total"] = total
        event["progress"] = progress
        event["newChunks"] = dReceived
        event["camFps"] = dFrames / secs
        event["scanFps"] = dScans / secs
        event["avgScanMs"] = if (dScans > 0) dScanMs.toDouble() / dScans else 0.0
        event["gridPerScan"] = if (dScans > 0)
            (gridCodesTotal.get() - lastGridCodes).toDouble() / dScans else 0.0
        event["unionPerScan"] = if (dScans > 0)
            (unionCodesTotal.get() - lastUnionCodes).toDouble() / dScans else 0.0
        lastGridCodes = gridCodesTotal.get()
        lastUnionCodes = unionCodesTotal.get()
        event["frames"] = frames
        event["drops"] = framesDropped.get()
        event["missed"] = missed
        event["foreign"] = foreign
        event["chunkLen"] = chunkLen
        event["res"] = "${lastFrameW}x${lastFrameH}"
        // Quarter turns (clockwise) Dart must rotate the preview texture to
        // display it upright — SurfaceProducer buffers arrive in SENSOR
        // orientation (the camera transform is not applied to them).
        // Same formula as camera_android_camerax for back cameras without a
        // camera transform: (sensorOrientation - displayRotation) mod 360.
        // Note: Display.getRotation() is 0 in portrait on phones (portrait is
        // their natural orientation).
        val qt = (((sensorOrientation - displayRotation() * 90) % 360) + 360) % 360 / 90
        event["previewQuarterTurns"] = qt
        emit(event)
    }

    private var lastGridCodes = 0L
    private var lastUnionCodes = 0L

    /** Marshals an event to the main thread for the EventSink. */
    private fun emit(event: Map<String, Any?>) {
        mainHandler.post { onEvent(event) }
    }

    /** Reads the back camera's sensor orientation (degrees, typically 90). */
    private fun readSensorOrientation(): Int {
        return try {
            val cm = context.getSystemService(Context.CAMERA_SERVICE)
                as android.hardware.camera2.CameraManager
            val backId = cm.cameraIdList.firstOrNull { camId ->
                cm.getCameraCharacteristics(camId)
                    .get(android.hardware.camera2.CameraCharacteristics.LENS_FACING) ==
                    android.hardware.camera2.CameraCharacteristics.LENS_FACING_BACK
            } ?: return 90
            cm.getCameraCharacteristics(backId)
                .get(android.hardware.camera2.CameraCharacteristics.SENSOR_ORIENTATION) ?: 90
        } catch (_: Throwable) {
            90
        }
    }

    /**
     * Tap-to-focus: (x, y) are display-oriented coordinates within a
     * (viewW × viewH) preview box — i.e. exactly the tap position inside the
     * Dart preview widget. DisplayOrientedMeteringPointFactory converts to
     * sensor space using the current display rotation + sensor orientation,
     * so this stays correct if the device rotates.
     */
    fun focusAt(x: Float, y: Float, viewW: Float, viewH: Float) {
        val camera = boundCamera ?: return
        val display = currentDisplay() ?: return
        if (viewW <= 0f || viewH <= 0f) return
        try {
            val factory = DisplayOrientedMeteringPointFactory(
                display, camera.cameraInfo, viewW, viewH,
            )
            val action = FocusMeteringAction.Builder(factory.createPoint(x, y))
                .build()
            camera.cameraControl.startFocusAndMetering(action)
        } catch (_: Throwable) {
            // Focus is best-effort; never take the pipeline down.
        }
    }

    /** The display the activity is on (null below API 30 or on failure). */
    private fun currentDisplay(): android.view.Display? {
        return try {
            if (Build.VERSION.SDK_INT >= 30) {
                context.display
            } else {
                @Suppress("DEPRECATION")
                (context as? android.app.Activity)?.windowManager?.defaultDisplay
            }
        } catch (_: Throwable) {
            null
        }
    }

    /** Current display rotation (Surface.ROTATION_*), for Preview.setTargetRotation. */
    private fun displayRotation(): Int {
        return try {
            if (Build.VERSION.SDK_INT >= 30) {
                context.display.rotation
            } else {
                @Suppress("DEPRECATION")
                (context as? android.app.Activity)?.windowManager?.defaultDisplay?.rotation
                    ?: Surface.ROTATION_0
            }
        } catch (_: Throwable) {
            Surface.ROTATION_0
        }
    }
}