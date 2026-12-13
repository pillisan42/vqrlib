package org.vqrlib.androiddemo

import android.Manifest
import android.content.pm.PackageManager
import android.graphics.BitmapFactory
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.util.Size
import android.view.View
import android.widget.Button
import android.widget.CheckBox
import android.widget.EditText
import android.widget.ImageView
import android.widget.Spinner
import android.widget.ProgressBar
import android.widget.TextView
import androidx.camera.core.CameraSelector
import androidx.camera.core.ImageAnalysis
import androidx.camera.core.ImageProxy
import androidx.camera.core.Preview
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.appcompat.app.AppCompatActivity
import androidx.camera.view.PreviewView
import androidx.core.content.ContextCompat
import org.vqrlib.VqrException
import org.vqrlib.VqrLib
import org.vqrlib.VqrReceiver
import org.vqrlib.VqrSender
import java.util.ArrayList
import java.util.concurrent.Executors
import kotlin.math.min

/**
 * Single-activity demo: Send mode (animated QR on screen) and Receive mode
 * (camera frames pushed into the native receiver as grayscale).
 */
class MainActivity : AppCompatActivity() {

    private val tag = "vqrlib-demo"

    // --- shared -------------------------------------------------------------
    private lateinit var btnModeSend: Button
    private lateinit var btnModeReceive: Button
    private lateinit var sendPanel: View
    private lateinit var receivePanel: View

    // --- send mode ----------------------------------------------------------
    private lateinit var etPayload: EditText
    private lateinit var etFps: EditText
    private lateinit var cbBrotli: CheckBox
    private lateinit var btnSendStart: Button
    private lateinit var btnSendStop: Button
    private lateinit var ivQr: ImageView
    private lateinit var sepV1: View
    private lateinit var sepV2: View
    private lateinit var sepH: View
    private lateinit var llQrRow2: View
    private lateinit var spMode: Spinner
    private lateinit var spDensity: Spinner
    private lateinit var spFastFps: Spinner
    private lateinit var spChannels: Spinner
    private lateinit var spCodes: Spinner
    private lateinit var channelViews: List<ImageView>
    private lateinit var tvSendStatus: TextView
    /** Number of phase-shifted QR channels displayed (1, 2 or 4). */
    private var channels = 1

    private val handler = Handler(Looper.getMainLooper())
    @Volatile private var sender: VqrSender? = null
    private var frameIndex = 0
    private var frameCount = 0
    private var fpsMillis = 100L
    private var sending = false

    // --- receive mode -------------------------------------------------------
    private lateinit var pvPreview: PreviewView
    private lateinit var pbProgress: ProgressBar
    private lateinit var tvRecvStatus: TextView
    private lateinit var tvResult: TextView
    private lateinit var btnReset: Button

    /** Single thread that owns the receiver — no concurrent access. */
    private val frameExecutor = Executors.newSingleThreadExecutor()
    @Volatile private var receiver: VqrReceiver? = null
    @Volatile private var receiveCompleted = false
    @Volatile private var cameraBound = false
    /** Codes ingested per camera frame, snapshotted on the UI thread. */
    @Volatile private var receiveCodes = 1

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setContentView(R.layout.activity_main)

        btnModeSend = findViewById(R.id.btnModeSend)
        btnModeReceive = findViewById(R.id.btnModeReceive)
        sendPanel = findViewById(R.id.sendPanel)
        receivePanel = findViewById(R.id.receivePanel)

        etPayload = findViewById(R.id.etPayload)
        etFps = findViewById(R.id.etFps)
        cbBrotli = findViewById(R.id.cbBrotli)
        btnSendStart = findViewById(R.id.btnSendStart)
        btnSendStop = findViewById(R.id.btnSendStop)
        ivQr = findViewById(R.id.ivQr)
        spMode = findViewById(R.id.spMode)
        spDensity = findViewById(R.id.spDensity)
        spFastFps = findViewById(R.id.spFastFps)
        spChannels = findViewById(R.id.spChannels)
        spCodes = findViewById(R.id.spCodes)
        channelViews = listOf(ivQr, findViewById(R.id.ivQr2),
                findViewById(R.id.ivQr3), findViewById(R.id.ivQr4))
        sepV1 = findViewById(R.id.sepV1)
        sepV2 = findViewById(R.id.sepV2)
        sepH = findViewById(R.id.sepH)
        llQrRow2 = findViewById(R.id.llQrRow2)
        spChannels.onItemSelectedListener = object : android.widget.AdapterView.OnItemSelectedListener {
            override fun onItemSelected(parent: android.widget.AdapterView<*>?, view: View?, position: Int, id: Long) {
                applyChannels()
            }
            override fun onNothingSelected(parent: android.widget.AdapterView<*>?) {}
        }
        spMode.onItemSelectedListener = object : android.widget.AdapterView.OnItemSelectedListener {
            override fun onItemSelected(parent: android.widget.AdapterView<*>?, view: View?, position: Int, id: Long) {
                updateFastControls()
            }
            override fun onNothingSelected(parent: android.widget.AdapterView<*>?) {}
        }
        updateFastControls()
        tvSendStatus = findViewById(R.id.tvSendStatus)

        pvPreview = findViewById(R.id.pvPreview)
        pbProgress = findViewById(R.id.pbProgress)
        tvRecvStatus = findViewById(R.id.tvRecvStatus)
        tvResult = findViewById(R.id.tvResult)
        btnReset = findViewById(R.id.btnReset)

        // Startup log: proves the native library loaded and the JNI ABI matches.
        // Throws UnsatisfiedLinkError (or a missing-symbol error) if it does not.
        try {
            Log.i(tag, "vqrlib native version: ${VqrLib.nativeVersion()}")
        } catch (e: Throwable) {
            Log.e(tag, "native library failed to load / call", e)
            tvSendStatus.text = "ERROR loading libvqrlib_jni: ${e.message}"
        }

        btnModeSend.setOnClickListener { setMode(send = true) }
        btnModeReceive.setOnClickListener { setMode(send = false) }
        btnSendStart.setOnClickListener { startSending() }
        btnSendStop.setOnClickListener { stopSending() }
        btnReset.setOnClickListener { resetReceiver() }

        setMode(send = true)
    }

    // =========================================================================
    // Mode switching
    // =========================================================================

    private fun setMode(send: Boolean) {
        if (send) {
            sendPanel.visibility = View.VISIBLE
            receivePanel.visibility = View.GONE
            stopCamera()
        } else {
            sendPanel.visibility = View.GONE
            receivePanel.visibility = View.VISIBLE
            stopSending()
            ensureCameraPermissionAndStart()
        }
    }

    // =========================================================================
    // Send mode
    // =========================================================================

    private fun isFastMode() = spMode.selectedItemPosition == 1

    /** Fast-mode payload per code: Tiny ~150 B (v8), Medium ~400 B (v13), High ~800 B (v20), Very high ~2930 B (v40/EC-L max). */
    private fun fastChunkLen() = intArrayOf(150, 400, 800, 2930)[spDensity.selectedItemPosition.coerceIn(0, 3)]

    private fun updateFastControls() {
        val fast = isFastMode()
        spDensity.isEnabled = fast
        spFastFps.isEnabled = fast
    }

    private fun applyChannels() {
        channels = (spChannels.selectedItem as? String)?.toIntOrNull() ?: 1
        for (k in 1 until 4) {
            channelViews[k].visibility = if (k < channels) View.VISIBLE else View.GONE
        }
        // 2ch → one row with a vertical separator; 4ch → a 2×2 grid with
        // both separator kinds. The dashes mark the cell boundaries for the
        // receiver's grid split (VqrLib.scanGrayGrid) — a whole-image
        // multi-code scan only decodes ~1 of the 4 two-row codes.
        sepV1.visibility = if (channels >= 2) View.VISIBLE else View.GONE
        llQrRow2.visibility = if (channels == 4) View.VISIBLE else View.GONE
        sepH.visibility = if (channels == 4) View.VISIBLE else View.GONE
        sepV2.visibility = if (channels == 4) View.VISIBLE else View.GONE
    }

    private fun startSending() {
        if (sending) return
        val payload = etPayload.text.toString().toByteArray(Charsets.UTF_8)
        if (payload.isEmpty()) {
            tvSendStatus.text = "payload is empty"
            return
        }
        val fast = isFastMode()
        val fps = if (fast)
            (spFastFps.selectedItem as? String)?.toIntOrNull() ?: 60
        else
            etFps.text.toString().toIntOrNull() ?: -1
        fpsMillis = if (fps > 0) 1000L / fps else 100L
        applyChannels()

        try {
            // ONE sender handle for the whole loop, reused frame after frame.
            // No file is involved in this demo, so no filename is suggested;
            // the brotli checkbox opts into the compression envelope.
            // Fast mode: fast_qr backend (1), density-sized chunks, EC-L (0).
            val s = VqrSender(payload, /*scheme*/ 0,
                    /*chunkLen*/ if (fast) fastChunkLen() else -1, /*redundancy*/ -1f,
                    /*compressed*/ true, /*brotli*/ cbBrotli.isChecked, /*filename*/ null,
                    /*ecLevel*/ if (fast) 0 else -1, /*scale*/ -1, /*quietZone*/ -1, /*fps*/ fps,
                    /*qrBackend*/ if (fast) 1 else -1)
            sender = s
            frameCount = s.frameCount()
            frameIndex = 0
            sending = true
            btnSendStart.isEnabled = false
            btnSendStop.isEnabled = true
            tvSendStatus.text = "sending: ${s.payloadLen()} payload bytes, " +
                    "${s.wirePayloadLen()} wire bytes, $frameCount frames, loop " +
                    String.format("%.1fs", s.loopDurationSecs())
            Log.i(tag, "sender started: frames=$frameCount fps=$fps")
            showFrame()
            handler.postDelayed(sendLoop, fpsMillis)
        } catch (e: VqrException) {
            tvSendStatus.text = "encode failed: ${e.message}"
            Log.e(tag, "encode failed", e)
        }
    }

    /** Renders the current frame via nativeRenderPng -> BitmapFactory. */
    private val sendLoop = object : Runnable {
        override fun run() {
            if (!sending) return
            showFrame()
            handler.postDelayed(this, fpsMillis)
        }
    }

    /**
     * Renders the current frame on every visible channel. Channels are
     * phase-shifted copies of the same loop (channel k starts at frame
     * k·frameCount/channels) so one camera capture ingests N chunks —
     * same semantics as the Flutter apps.
     */
    private fun showFrame() {
        val s = sender ?: return
        try {
            val n = channels.coerceIn(1, 4)
            for (k in 0 until n) {
                val idx = (frameIndex + k * frameCount / n) % frameCount
                val png = s.renderPng(idx)
                val bmp = BitmapFactory.decodeByteArray(png, 0, png.size)
                    ?: throw VqrException("could not decode rendered PNG frame $idx")
                channelViews[k].setImageBitmap(bmp)
            }
            tvSendStatus.text = "frame ${frameIndex + 1}/$frameCount · $n ch"
            frameIndex = (frameIndex + 1) % frameCount
        } catch (e: Throwable) {
            Log.e(tag, "frame render failed", e)
            stopSending()
            tvSendStatus.text = "render failed: ${e.message}"
        }
    }

    private fun stopSending() {
        sending = false
        handler.removeCallbacks(sendLoop)
        sender?.close()
        sender = null
        btnSendStart.isEnabled = true
        btnSendStop.isEnabled = false
        tvSendStatus.text = "stopped"
    }

    // =========================================================================
    // Receive mode
    // =========================================================================

    private fun ensureCameraPermissionAndStart() {
        if (ContextCompat.checkSelfPermission(this, Manifest.permission.CAMERA)
                == PackageManager.PERMISSION_GRANTED) {
            startCamera()
        } else {
            requestPermissions(arrayOf(Manifest.permission.CAMERA), REQ_CAMERA)
        }
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>,
                                            grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == REQ_CAMERA) {
            if (grantResults.isNotEmpty() && grantResults[0] == PackageManager.PERMISSION_GRANTED) {
                startCamera()
            } else {
                tvRecvStatus.text = "camera permission denied — cannot receive"
            }
        }
    }

    private fun startCamera() {
        receiveCodes = (spCodes.selectedItem as? String)?.toIntOrNull() ?: 1
        if (cameraBound || receiver == null) {
            // Lazy-create the receiver on first camera start.
            if (receiver == null) {
                receiver = VqrReceiver(/*scheme*/ 0)
                receiveCompleted = false
            }
        }
        if (cameraBound) return

        val future = ProcessCameraProvider.getInstance(this)
        future.addListener({
            try {
                val provider = future.get()
                val preview = Preview.Builder().build().also {
                    it.setSurfaceProvider(pvPreview.surfaceProvider)
                }
                val analysis = ImageAnalysis.Builder()
                        .setBackpressureStrategy(ImageAnalysis.STRATEGY_KEEP_ONLY_LATEST)
                        .setTargetResolution(Size(640, 480))
                        .build()
                analysis.setAnalyzer(frameExecutor, this::onFrame)
                provider.unbindAll()
                provider.bindToLifecycle(this@MainActivity, CameraSelector.DEFAULT_BACK_CAMERA, preview, analysis)
                cameraBound = true
                tvRecvStatus.text = "scanning… (waiting for QR frames)"
            } catch (e: Exception) {
                Log.e(tag, "camera start failed", e)
                tvRecvStatus.text = "camera start failed: ${e.message}"
            }
        }, ContextCompat.getMainExecutor(this))
    }

    private fun stopCamera() {
        if (!cameraBound) return
        val future = ProcessCameraProvider.getInstance(this)
        future.addListener({
            try {
                future.get().unbindAll()
            } catch (e: Exception) {
                Log.w(tag, "unbind failed", e)
            } finally {
                cameraBound = false
            }
        }, ContextCompat.getMainExecutor(this))
    }

    /** Runs on the single frame executor thread. */
    private fun onFrame(imageProxy: ImageProxy) {
        try {
            val img = imageProxy.image ?: return
            val width = imageProxy.width
            val height = imageProxy.height
            val plane = img.planes[0]
            val buffer = plane.buffer
            val rowStride = plane.rowStride
            val pixelStride = plane.pixelStride // always 1 for the Y plane

            if (pixelStride != 1 || rowStride < width) {
                Log.w(tag, "unexpected Y-plane strides: row=$rowStride px=$pixelStride w=$width")
                return
            }

            // CRITICAL: copy row-by-row. The Y plane's rowStride is usually LARGER
            // than the image width (alignment padding); a bulk copy of `buffer`
            // would shift every row and nothing would ever decode.
            val out = ByteArray(width * height)
            val rowBuf = ByteArray(rowStride)
            for (row in 0 until height) {
                buffer.get(rowBuf, 0, min(rowStride, buffer.remaining()))
                for (col in 0 until width) {
                    out[row * width + col] = rowBuf[col * pixelStride]
                }
            }

            if (receiveCompleted) return
            val rx = receiver ?: return
            val maxCodes = receiveCodes
            val rc = if (maxCodes > 1) {
                // Grid-aware ingest: the 2×2 sender layout DEFEATS the
                // whole-image multi-code detector, so scan single-code
                // cells instead; the whole-frame union pass runs ONLY when the
                // grid came up completely empty (layout mismatch or total
                // miss — a partial hit means the split is aligned).
                val cols = 2
                val rows = if (maxCodes == 4) 2 else 1
                val wires = ArrayList(VqrLib.scanGrayGrid(out, width, height, cols, rows, 1))
                if (wires.isEmpty()) {
                    wires.addAll(VqrLib.scanGrayMulti(out, width, height, maxCodes))
                }
                var r = VqrReceiver.RESULT_NOTHING
                for (w in wires) {
                    r = rx.pushWire(w)
                    if (r == VqrReceiver.RESULT_COMPLETE) break
                }
                r
            } else {
                rx.pushGray(width, height, out)
            }
            when (rc) {
                VqrReceiver.RESULT_COMPLETE -> {
                    receiveCompleted = true
                    // Sender-suggested filename, read before the payload is taken.
                    val suggested = rx.filename()
                    val data = rx.takeData()
                    val text = data?.toString(Charsets.UTF_8)
                    runOnUiThread {
                        pbProgress.progress = 100
                        tvRecvStatus.text = "COMPLETE — received ${data?.size ?: 0} bytes" +
                                (suggested?.let { "  ($it)" } ?: "")
                        tvResult.text = text ?: "<binary payload>"
                        Log.i(tag, "transfer complete: ${data?.size ?: 0} bytes, file=${suggested ?: "none"}")
                    }
                }
                VqrReceiver.RESULT_ACCEPTED -> {
                    val progress = rx.progress()
                    val total = rx.totalChunks()
                    val got = rx.receivedChunks()
                    runOnUiThread {
                        pbProgress.progress = (progress * 100f).toInt().coerceIn(0, 100)
                        tvRecvStatus.text = "receiving… ${got}/${total} chunks " +
                                "(${String.format("%.1f", progress * 100)}%)"
                    }
                }
                VqrReceiver.RESULT_ERROR -> {
                    Log.e(tag, "pushGray returned error")
                }
                else -> { /* RESULT_NOTHING: no QR in this frame */ }
            }
        } catch (e: Throwable) {
            Log.e(tag, "frame processing failed", e)
        } finally {
            imageProxy.close()
        }
    }

    private fun resetReceiver() {
        frameExecutor.execute {
            receiver?.reset()
            receiveCompleted = false
            runOnUiThread {
                pbProgress.progress = 0
                tvRecvStatus.text = "receiver reset — scanning…"
                tvResult.text = ""
            }
        }
    }

    // =========================================================================
    // Lifecycle
    // =========================================================================

    override fun onDestroy() {
        super.onDestroy()
        stopSending()
        frameExecutor.execute {
            receiver?.close()
            receiver = null
        }
        frameExecutor.shutdown()
    }

    companion object {
        private const val REQ_CAMERA = 42
    }
}
