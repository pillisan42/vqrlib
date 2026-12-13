package org.vqrlib.androidjavademo;

import android.Manifest;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.graphics.Bitmap;
import android.net.Uri;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.text.format.Formatter;
import android.util.Log;
import android.view.View;
import android.widget.ImageView;
import android.widget.Spinner;
import android.widget.TextView;
import android.widget.Toast;

import androidx.activity.result.ActivityResultLauncher;
import androidx.activity.result.contract.ActivityResultContracts;
import androidx.appcompat.app.AppCompatActivity;
import androidx.camera.view.PreviewView;
import androidx.core.app.ActivityCompat;
import androidx.core.content.ContextCompat;

import com.google.android.material.button.MaterialButton;
import com.google.android.material.button.MaterialButtonToggleGroup;
import com.google.android.material.checkbox.MaterialCheckBox;
import com.google.android.material.progressindicator.LinearProgressIndicator;
import com.google.android.material.textfield.TextInputEditText;

import org.vqrlib.EcLevel;
import org.vqrlib.EncodeConfig;
import org.vqrlib.Scheme;
import org.vqrlib.VqrLib;

import java.io.File;
import java.io.IOException;
import java.nio.ByteBuffer;
import java.nio.charset.CharacterCodingException;
import java.nio.charset.CharsetDecoder;
import java.nio.charset.CodingErrorAction;
import java.nio.charset.StandardCharsets;
import java.text.SimpleDateFormat;
import java.util.Date;
import java.util.Locale;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/**
 * Pure-Java demo for vqrlib: animated-QR <b>Send</b> mode and CameraX
 * <b>Receive</b> mode, both wired to the Rust JNI library.
 *
 * <ul>
 *   <li>Send: text or file payload, scheme / chunk length / redundancy / EC
 *       level / fps / scale / compression controls, a frame loop rendered into
 *       an {@link ImageView} at the chosen fps, progress readout, and
 *       "Save GIF" via {@link VqrLib#encodeGif}.</li>
 *   <li>Receive: CameraX {@code ImageAnalysis} in {@code YUV_420_888}, the Y
 *       plane copied row-by-row honouring {@code rowStride}, pushed into
 *       {@link org.vqrlib.VqrReceiver#pushGray}, live chunk/frame counters,
 *       payload preview and save. Plus a no-camera "Import GIF" path via
 *       {@link VqrLib#decodeGifFile}.</li>
 * </ul>
 *
 * <p>No Kotlin. No Compose. XML layouts + Material Components.</p>
 */
public class MainActivity extends AppCompatActivity
        implements SendController.Callback, ReceiveController.Callback {

    private static final String TAG = "vqrlib-java-demo";
    private static final int REQ_CAMERA = 42;
    private static final long MAX_PAYLOAD_BYTES = 16L * 1024 * 1024;
    private static final int PREVIEW_CHARS = 4000;

    // --- shared -------------------------------------------------------------
    private final Handler main = new Handler(Looper.getMainLooper());
    private final ExecutorService io = Executors.newSingleThreadExecutor(r -> {
        Thread t = new Thread(r, "vqr-io");
        t.setDaemon(true);
        return t;
    });

    private View sendPanel;
    private View receivePanel;
    private boolean receiveActive = false;

    // --- send ---------------------------------------------------------------
    private TextInputEditText etPayload;
    private TextInputEditText etChunkLen;
    private TextInputEditText etRedundancy;
    private TextInputEditText etFps;
    private TextInputEditText etScale;
    private MaterialButtonToggleGroup tgScheme;
    private MaterialButtonToggleGroup tgFastMode;
    private Spinner spDensity;
    private MaterialButtonToggleGroup tgFastFps;
    private MaterialButtonToggleGroup tgChannels;
    private ImageView[] channelViews;
    private View sepV1;
    private View sepV2;
    private View sepH;
    private View llQrRow2;
    private MaterialCheckBox cbCompressed;
    private MaterialCheckBox cbBrotli;
    private Spinner spEc;
    private MaterialButton btnStart;
    private MaterialButton btnStop;
    private MaterialButton btnSaveGif;
    private ImageView ivQr;
    private LinearProgressIndicator pbSend;
    private TextView tvSendStatus;
    private TextView tvFileInfo;

    private SendController sendController;
    private byte[] filePayload;   // null → use the text field
    /** Name of the picked file, encoded into the transfer for the receiver. */
    private String filePayloadName;

    // --- receive ------------------------------------------------------------
    private PreviewView previewView;
    private LinearProgressIndicator pbRecv;
    private TextView tvRecvStatus;
    private TextView tvRecvStats;
    private TextView tvRecvResult;
    private Spinner spCodes;
    private MaterialButton btnSavePayload;
    private MaterialButton btnSelfTest;
    private ReceiveController receiveController;
    private byte[] lastPayload;
    /** Sender-suggested filename for the save dialog (null = none). */
    private String lastPayloadName;

    // --- pickers ------------------------------------------------------------
    private ActivityResultLauncher<String[]> pickPayloadLauncher;
    private ActivityResultLauncher<String[]> pickGifLauncher;

    // =========================================================================
    // lifecycle
    // =========================================================================

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        setContentView(R.layout.activity_main);

        sendPanel = findViewById(R.id.sendPanel);
        receivePanel = findViewById(R.id.receivePanel);

        etPayload = findViewById(R.id.etPayload);
        etChunkLen = findViewById(R.id.etChunkLen);
        etRedundancy = findViewById(R.id.etRedundancy);
        etFps = findViewById(R.id.etFps);
        etScale = findViewById(R.id.etScale);
        tgScheme = findViewById(R.id.tgScheme);
        tgFastMode = findViewById(R.id.tgFastMode);
        spDensity = findViewById(R.id.spDensity);
        tgFastFps = findViewById(R.id.tgFastFps);
        tgChannels = findViewById(R.id.tgChannels);
        channelViews = new ImageView[] {
                ivQr, findViewById(R.id.ivQr2), findViewById(R.id.ivQr3), findViewById(R.id.ivQr4)};
        sepV1 = findViewById(R.id.sepV1);
        sepV2 = findViewById(R.id.sepV2);
        sepH = findViewById(R.id.sepH);
        llQrRow2 = findViewById(R.id.llQrRow2);
        tgFastMode.check(R.id.btnFastRobust);
        tgFastFps.check(R.id.btnFps60);
        tgChannels.check(R.id.btnCh1);
        tgFastMode.addOnButtonCheckedListener((group, checkedId, isChecked) -> {
            if (isChecked) updateFastControls();
        });
        tgChannels.addOnButtonCheckedListener((group, checkedId, isChecked) -> {
            if (isChecked) applyChannels();
        });
        updateFastControls();
        cbCompressed = findViewById(R.id.cbCompressed);
        cbBrotli = findViewById(R.id.cbBrotli);
        spEc = findViewById(R.id.spEc);
        btnStart = findViewById(R.id.btnStart);
        btnStop = findViewById(R.id.btnStop);
        btnSaveGif = findViewById(R.id.btnSaveGif);
        ivQr = findViewById(R.id.ivQr);
        pbSend = findViewById(R.id.pbSend);
        tvSendStatus = findViewById(R.id.tvSendStatus);
        tvFileInfo = findViewById(R.id.tvFileInfo);

        previewView = findViewById(R.id.previewView);
        pbRecv = findViewById(R.id.pbRecv);
        tvRecvStatus = findViewById(R.id.tvRecvStatus);
        tvRecvStats = findViewById(R.id.tvRecvStats);
        tvRecvResult = findViewById(R.id.tvRecvResult);
        spCodes = findViewById(R.id.spCodes);
        btnSavePayload = findViewById(R.id.btnSavePayload);
        btnSelfTest = findViewById(R.id.btnSelfTest);

        sendController = new SendController(this, main);
        receiveController = new ReceiveController(this, main);

        pickPayloadLauncher = registerForActivityResult(
                new ActivityResultContracts.OpenDocument(), this::onPayloadPicked);
        pickGifLauncher = registerForActivityResult(
                new ActivityResultContracts.OpenDocument(), this::onGifPicked);

        // Prove the native library actually loaded and the JNI ABI matches, at startup.
        TextView tvVersion = findViewById(R.id.tvVersion);
        try {
            String v = VqrLib.version();
            tvVersion.setText("native library loaded: " + v);
            Log.i(TAG, "vqrlib native version: " + v);
        } catch (Throwable t) {
            tvVersion.setText("FAILED to load libvqrlib_jni: " + t.getMessage());
            Log.e(TAG, "native library failed to load", t);
        }

        // --- mode switch
        MaterialButtonToggleGroup toggleMode = findViewById(R.id.toggleMode);
        toggleMode.addOnButtonCheckedListener((group, checkedId, isChecked) -> {
            if (!isChecked) {
                return;
            }
            if (checkedId == R.id.btnModeSend) {
                enterSendMode();
            } else if (checkedId == R.id.btnModeReceive) {
                enterReceiveMode();
            }
        });

        // --- scheme: COMPAT never compresses (byte-exactness with the Go wire format)
        tgScheme.check(R.id.btnSchemeFast);
        tgScheme.addOnButtonCheckedListener((group, checkedId, isChecked) -> {
            if (!isChecked) {
                return;
            }
            if (checkedId == R.id.btnSchemeCompat) {
                cbCompressed.setChecked(false);
                cbCompressed.setEnabled(false);
            } else {
                cbCompressed.setEnabled(true);
            }
        });

        // --- send controls
        findViewById(R.id.btnPickFile).setOnClickListener(v ->
                pickPayloadLauncher.launch(new String[]{"*/*"}));
        btnStart.setOnClickListener(v -> startSend());
        btnStop.setOnClickListener(v -> {
            sendController.stop();
            setSendRunning(false, "stopped");
        });
        btnSaveGif.setOnClickListener(v -> saveGif());

        // --- receive controls
        findViewById(R.id.btnReset).setOnClickListener(v -> {
            lastPayload = null;
            lastPayloadName = null;
            btnSavePayload.setEnabled(false);
            tvRecvResult.setText("");
            receiveController.reset();
        });
        btnSavePayload.setOnClickListener(v -> savePayload());
        findViewById(R.id.btnImportGif).setOnClickListener(v ->
                pickGifLauncher.launch(new String[]{"image/*", "*/*"}));
        btnSelfTest.setOnClickListener(v -> runSelfTest());

        toggleMode.check(R.id.btnModeSend);
        enterSendMode();

        // CI / adb hook: `adb shell am start -n org.vqrlib.androidjavademo/.MainActivity
        //   --ez selftest true --es scheme FAST`
        // runs the receive-path self-test without touching the camera and logs
        // "SELFTEST PASS|FAIL ..." to logcat.
        Intent intent = getIntent();
        if (intent != null && intent.getBooleanExtra("selftest", false)) {
            String s = intent.getStringExtra("scheme");
            final Scheme scheme = "COMPAT".equalsIgnoreCase(s) ? Scheme.COMPAT : Scheme.FAST;
            btnSelfTest.post(() -> runSelfTestFor(scheme));
        }
        // CI / adb hook: `--es mode receive` opens Receive mode directly.
        if (intent != null && "receive".equalsIgnoreCase(intent.getStringExtra("mode"))) {
            toggleMode.check(R.id.btnModeReceive);
        }
    }

    @Override
    protected void onDestroy() {
        super.onDestroy();
        try {
            sendController.stop();
        } catch (Throwable t) {
            Log.w(TAG, "send stop failed in onDestroy", t);
        }
        try {
            receiveController.stop();
        } catch (Throwable t) {
            Log.w(TAG, "receive stop failed in onDestroy", t);
        }
        io.shutdownNow();
    }

    // =========================================================================
    // mode switching
    // =========================================================================

    private void enterSendMode() {
        receiveActive = false;
        receiveController.stop();          // main thread: unbind camera, then close handle
        sendPanel.setVisibility(View.VISIBLE);
        receivePanel.setVisibility(View.GONE);
    }

    private void enterReceiveMode() {
        sendController.stop();
        sendPanel.setVisibility(View.GONE);
        receivePanel.setVisibility(View.VISIBLE);
        ensureCameraAndStart();
    }

    private void ensureCameraAndStart() {
        if (ContextCompat.checkSelfPermission(this, Manifest.permission.CAMERA)
                == PackageManager.PERMISSION_GRANTED) {
            startReceive();
        } else {
            ActivityCompat.requestPermissions(this,
                    new String[]{Manifest.permission.CAMERA}, REQ_CAMERA);
        }
    }

    @Override
    public void onRequestPermissionsResult(int requestCode, String[] permissions, int[] grantResults) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults);
        if (requestCode != REQ_CAMERA) {
            return;
        }
        if (grantResults.length > 0 && grantResults[0] == PackageManager.PERMISSION_GRANTED) {
            startReceive();
        } else {
            tvRecvStatus.setText(R.string.camera_denied);
            tvRecvStats.setText("CAMERA permission not granted");
        }
    }

    private void startReceive() {
        receiveActive = true;
        int maxCodes = spCodes.getSelectedItemPosition() + 1;   // 1, 2 or 4
        receiveController.start(this, this, previewView, currentScheme(), 640, maxCodes);
    }

    // =========================================================================
    // SEND
    // =========================================================================

    private Scheme currentScheme() {
        return tgScheme.getCheckedButtonId() == R.id.btnSchemeCompat ? Scheme.COMPAT : Scheme.FAST;
    }

    private boolean isFastMode() {
        return tgFastMode.getCheckedButtonId() == R.id.btnFastFast;
    }

    private int fastFps() {
        int id = tgFastFps.getCheckedButtonId();
        if (id == R.id.btnFps15) return 15;
        if (id == R.id.btnFps30) return 30;
        return 60;
    }

    /**
     * Fast-mode payload per code: Tiny ~150 B (v8), Medium ~400 B (v13),
     * High ~800 B (v20), Very high ~2930 B (v40, the most EC-L allows).
     * Mirrors the Flutter apps.
     */
    private int fastChunkLen() {
        switch (spDensity.getSelectedItemPosition()) {
            case 0: return 150;
            case 1: return 400;
            case 2: return 800;
            default: return 2930;   // Very high
        }
    }

    private int currentChannels() {
        int id = tgChannels.getCheckedButtonId();
        if (id == R.id.btnCh2) return 2;
        if (id == R.id.btnCh4) return 4;
        return 1;
    }

    private void updateFastControls() {
        boolean fast = isFastMode();
        spDensity.setEnabled(fast);
        findViewById(R.id.btnFps15).setEnabled(fast);
        findViewById(R.id.btnFps30).setEnabled(fast);
        findViewById(R.id.btnFps60).setEnabled(fast);
    }

    /** Shows/hides the phase-shifted channel previews (1, 2 or 4 QR codes). */
    private void applyChannels() {
        int n = currentChannels();
        for (int k = 1; k < 4; k++) {
            channelViews[k].setVisibility(k < n ? View.VISIBLE : View.GONE);
        }
        // 2ch → one row with a vertical separator; 4ch → a 2×2 grid with
        // both separator kinds. The dashes mark the cell boundaries for the
        // receiver's grid split (VqrLib.scanGrayGrid) — a whole-image
        // multi-code scan only decodes ~1 of the 4 two-row codes.
        sepV1.setVisibility(n >= 2 ? View.VISIBLE : View.GONE);
        llQrRow2.setVisibility(n == 4 ? View.VISIBLE : View.GONE);
        sepH.setVisibility(n == 4 ? View.VISIBLE : View.GONE);
        sepV2.setVisibility(n == 4 ? View.VISIBLE : View.GONE);
    }

    private EncodeConfig buildConfig() {
        EcLevel ec = ecFromSpinner();
        boolean compressed = cbCompressed.isChecked() && currentScheme() == Scheme.FAST;
        EncodeConfig c = new EncodeConfig()
                .scheme(currentScheme())
                .chunkLen(intOr(etChunkLen, EncodeConfig.UNSPECIFIED))
                .redundancy(floatOr(etRedundancy, -1f))
                .compressed(compressed)
                // Brotli works on both schemes: the choice travels inside the
                // vqrlib envelope and matching receivers auto-detect it.
                .brotli(cbBrotli.isChecked())
                // When a file is picked, its name travels in the transfer so the
                // receiver can propose the original name when saving.
                .filename(filePayloadName)
                .ecLevel(ec)
                .scale(intOr(etScale, EncodeConfig.UNSPECIFIED))
                .quietZone(EncodeConfig.UNSPECIFIED)
                .fps(intOr(etFps, EncodeConfig.UNSPECIFIED));
        if (isFastMode()) {
            // Fast mode: fast_qr backend, density-sized chunks, EC-L, 15/30/60 fps.
            c.qrBackend(1)
                    .chunkLen(fastChunkLen())
                    .ecLevel(EcLevel.L)
                    .fps(fastFps());
        }
        return c;
    }

    private EcLevel ecFromSpinner() {
        int i = spEc.getSelectedItemPosition();
        switch (i) {
            case 1: return EcLevel.L;
            case 2: return EcLevel.M;
            case 3: return EcLevel.Q;
            case 4: return EcLevel.H;
            default: return null;   // library default
        }
    }

    private byte[] currentPayload() {
        if (filePayload != null) {
            return filePayload;
        }
        CharSequence text = etPayload.getText();
        return (text == null ? "" : text.toString()).getBytes(StandardCharsets.UTF_8);
    }

    private void startSend() {
        byte[] payload = currentPayload();
        if (payload.length == 0) {
            tvSendStatus.setText("payload is empty — type text or load a file");
            return;
        }
        EncodeConfig cfg = buildConfig();
        int fps = isFastMode() ? fastFps() : intOr(etFps, -1);
        int channels = currentChannels();
        setSendRunning(true, "encoding…");
        Log.i(TAG, "send start: " + cfg + " fps=" + fps + " channels=" + channels
                + " payload=" + payload.length + "B");
        sendController.start(payload, cfg, fps, channels);
    }

    private void setSendRunning(boolean running, String status) {
        btnStart.setEnabled(!running);
        btnStop.setEnabled(running);
        if (status != null) {
            tvSendStatus.setText(status);
        }
    }

    private void saveGif() {
        final byte[] payload = currentPayload();
        if (payload.length == 0) {
            toast("payload is empty");
            return;
        }
        final EncodeConfig cfg = buildConfig();
        btnSaveGif.setEnabled(false);
        tvSendStatus.setText("encoding GIF…");
        io.execute(() -> {
            try {
                byte[] gif = VqrLib.encodeGif(payload, cfg);
                String name = "vqrlib-" + stamp() + ".gif";
                final String where = FileSaver.saveToDownloads(this, name, "image/gif", gif);
                final int size = gif.length;
                main.post(() -> {
                    btnSaveGif.setEnabled(true);
                    tvSendStatus.setText("GIF saved: " + size + " bytes");
                    toast("GIF (" + size + " B) → " + where);
                });
            } catch (Throwable t) {
                Log.e(TAG, "gif encode failed", t);
                main.post(() -> {
                    btnSaveGif.setEnabled(true);
                    tvSendStatus.setText("GIF failed: " + t.getMessage());
                });
            }
        });
    }

    private void onPayloadPicked(Uri uri) {
        if (uri == null) {
            return;
        }
        io.execute(() -> {
            try {
                byte[] data = readAll(uri, MAX_PAYLOAD_BYTES);
                filePayload = data;
                final String name = FileSaver.displayName(this, uri);
                filePayloadName = name;
                main.post(() -> tvFileInfo.setText(name + " · " + data.length + " bytes"));
            } catch (Throwable t) {
                Log.e(TAG, "payload read failed", t);
                main.post(() -> toast("could not read file: " + t.getMessage()));
            }
        });
    }

    // --- SendController.Callback ---------------------------------------------

    @Override
    public void onStarted(int frameCount, long payloadBytes, long wireBytes,
                         float loopSeconds, int fps) {
        pbSend.setMax(frameCount);
        pbSend.setProgress(0);
        tvSendStatus.setText(String.format(Locale.US,
                "sending: %d payload B → %d wire B, %d frames/loop, %.2fs loop, %s fps",
                payloadBytes, wireBytes, frameCount, loopSeconds, fps > 0 ? Integer.toString(fps) : "default"));
    }

    @Override
    public void onFrame(int index, int frameCount, Bitmap[] bitmaps, int pngBytes) {
        for (int k = 0; k < bitmaps.length; k++) {
            channelViews[k].setImageBitmap(bitmaps[k]);
        }
        pbSend.setProgress(index + 1);
        tvSendStatus.setText(String.format(Locale.US, "frame %d/%d · %d ch · PNG %d B",
                index + 1, frameCount, bitmaps.length, pngBytes));
    }

    @Override
    public void onFinished(String reason) {
        setSendRunning(false, "stopped (" + reason + ")");
    }

    @Override
    public void onSendError(String message) {
        setSendRunning(false, message);
    }

    // =========================================================================
    // RECEIVE
    // =========================================================================

    private void onGifPicked(Uri uri) {
        if (uri == null) {
            return;
        }
        tvRecvStatus.setText("importing GIF…");
        io.execute(() -> {
            try {
                File f = FileSaver.copyToCache(this, uri, FileSaver.displayName(this, uri));
                byte[] data = VqrLib.decodeGifFile(f.getAbsolutePath(), currentScheme());
                if (data == null) {
                    main.post(() -> {
                        tvRecvStatus.setText("GIF imported — no complete payload found");
                        tvRecvResult.setText("(decodeGifFile returned null: the GIF holds no complete "
                                + currentScheme() + "-scheme transfer)");
                    });
                } else {
                    main.post(() -> onCompleted(data, 0, null));
                }
            } catch (Throwable t) {
                Log.e(TAG, "gif import failed", t);
                main.post(() -> tvRecvStatus.setText("GIF import failed: " + t.getMessage()));
            }
        });
    }

    @Override
    public void onStatus(String message) {
        if (receiveActive) {
            tvRecvStatus.setText(message);
        }
    }

    @Override
    public void onStats(ReceiveController.Stats s) {
        if (!receiveActive) {
            return;
        }
        pbRecv.setProgress(Math.max(0, Math.min(100, Math.round(s.progress * 100f))));
        tvRecvStats.setText(String.format(Locale.US,
                "frames %d · %.1f fps · %dx%d rowStride=%d pxStride=%d %s%n"
                        + "accepted %d · no-QR %d · foreign %d · errors %d%n"
                        + "chunks %d/%d · %.1f%% · rotation %d°",
                s.framesScanned, s.framesPerSecond, s.frameWidth, s.frameHeight,
                s.rowStride, s.pixelStride, s.paddedStride ? "(PADDED — de-interleaved)" : "(packed)",
                s.framesAccepted, s.framesNoQr, s.framesForeign, s.framesFailed,
                s.receivedChunks, s.totalChunks, s.progress * 100f, s.rotationDegrees));
    }

    @Override
    public void onCompleted(byte[] data, int rotationDegrees, String suggestedFilename) {
        lastPayload = data;
        lastPayloadName = sanitizeFileName(suggestedFilename);
        int n = data == null ? 0 : data.length;
        pbRecv.setProgress(100);
        tvRecvStatus.setText("COMPLETE — received " + n + " bytes"
                + (lastPayloadName != null ? "  (" + lastPayloadName + ")" : ""));
        String text = utf8OrNull(data);
        if (text == null) {
            tvRecvResult.setText("<binary payload · " + n + " bytes>\n" + hexDump(data, 256));
        } else {
            tvRecvResult.setText(text.length() > PREVIEW_CHARS
                    ? text.substring(0, PREVIEW_CHARS) + "\n… truncated …"
                    : text);
        }
        btnSavePayload.setEnabled(n > 0);
        toast("transfer complete: " + n + " bytes");
    }

    @Override
    public void onReceiveError(String message) {
        tvRecvStatus.setText(message);
    }

    /**
     * Runs {@link SelfTest} off the main thread: renders QR frames, wraps them in
     * padded luma planes, de-interleaves with {@link YuvYPlane}, and pushes them
     * through {@code VqrReceiver.pushGray} — the exact camera receive path, with
     * the payload asserted at the far end.
     */
    private void runSelfTest() {
        runSelfTestFor(currentScheme());
    }

    private void runSelfTestFor(final Scheme scheme) {
        btnSelfTest.setEnabled(false);
        tvRecvStatus.setText("self-test running (" + scheme + ")…");
        io.execute(() -> {
            final SelfTest.Result r = SelfTest.run(scheme);
            main.post(() -> {
                btnSelfTest.setEnabled(true);
                tvRecvStatus.setText("self-test " + (r.passed ? "PASS" : "FAIL")
                        + " in " + r.elapsedMs + " ms");
                tvRecvResult.setText(String.format(Locale.US,
                        "SELF-TEST %s%n" + "scheme            %s%n" + "payload           %d bytes%n"
                                + "frames pushed     %d%n" + "frame size        %dx%d%n"
                                + "padded rowStride  %d%n" + "elapsed           %d ms%n%n%s",
                        r.passed ? "PASS" : "FAIL", scheme, r.payloadBytes, r.framesPushed,
                        r.frameWidth, r.frameHeight, r.paddedRowStride, r.elapsedMs, r.detail));
            });
        });
    }

    private void savePayload() {
        final byte[] data = lastPayload;
        if (data == null || data.length == 0) {
            toast("nothing to save");
            return;
        }
        boolean isText = utf8OrNull(data) != null;
        // Propose the original file name the sender encoded, when there is one.
        String name = lastPayloadName != null
                ? lastPayloadName
                : "vqrlib-" + stamp() + (isText ? ".txt" : ".bin");
        io.execute(() -> {
            try {
                final String where = FileSaver.saveToDownloads(this, name,
                        isText ? "text/plain" : "application/octet-stream", data);
                main.post(() -> toast("saved " + data.length + " B → " + where));
            } catch (Throwable t) {
                Log.e(TAG, "payload save failed", t);
                main.post(() -> toast("save failed: " + t.getMessage()));
            }
        });
    }

    // =========================================================================
    // small helpers
    // =========================================================================

    /** Reduce a sender-proposed path to a safe bare file name, or null. */
    private static String sanitizeFileName(String name) {
        if (name == null || name.isEmpty()) {
            return null;
        }
        String bare = name.trim();
        int slash = Math.max(bare.lastIndexOf('/'), Math.max(bare.lastIndexOf('\\'), bare.lastIndexOf(File.separatorChar)));
        if (slash >= 0 && slash + 1 < bare.length()) {
            bare = bare.substring(slash + 1);
        }
        bare = bare.replaceAll("[\\u0000-\\u001f<>:\"|?*]", "").trim();
        if (bare.isEmpty() || ".".equals(bare) || "..".equals(bare)) {
            return null;
        }
        return bare.length() > 120 ? bare.substring(bare.length() - 120) : bare;
    }

    private static int intOr(TextInputEditText field, int fallback) {
        String s = field.getText() == null ? "" : field.getText().toString().trim();
        if (s.isEmpty()) {
            return fallback;
        }
        try {
            return Integer.parseInt(s);
        } catch (NumberFormatException e) {
            return fallback;
        }
    }

    private static float floatOr(TextInputEditText field, float fallback) {
        String s = field.getText() == null ? "" : field.getText().toString().trim();
        if (s.isEmpty()) {
            return fallback;
        }
        try {
            return Float.parseFloat(s);
        } catch (NumberFormatException e) {
            return fallback;
        }
    }

    /** Strict UTF-8 decode; returns null if the bytes are not valid UTF-8 text. */
    private static String utf8OrNull(byte[] data) {
        if (data == null || data.length == 0) {
            return null;
        }
        try {
            CharsetDecoder d = StandardCharsets.UTF_8.newDecoder()
                    .onMalformedInput(CodingErrorAction.REPORT)
                    .onUnmappableCharacter(CodingErrorAction.REPORT);
            return d.decode(ByteBuffer.wrap(data)).toString();
        } catch (CharacterCodingException e) {
            return null;
        }
    }

    private static String hexDump(byte[] data, int maxBytes) {
        if (data == null) {
            return "";
        }
        StringBuilder sb = new StringBuilder();
        int n = Math.min(data.length, maxBytes);
        for (int i = 0; i < n; i++) {
            sb.append(String.format(Locale.US, "%02X ", data[i] & 0xFF));
            if ((i + 1) % 16 == 0) {
                sb.append('\n');
            }
        }
        if (data.length > maxBytes) {
            sb.append("… (").append(data.length - maxBytes).append(" more bytes)");
        }
        return sb.toString();
    }

    private byte[] readAll(Uri uri, long maxBytes) throws IOException {
        try (java.io.InputStream in = getContentResolver().openInputStream(uri)) {
            if (in == null) {
                throw new IOException("could not open " + uri);
            }
            java.io.ByteArrayOutputStream bos = new java.io.ByteArrayOutputStream();
            byte[] buf = new byte[64 * 1024];
            int n;
            long total = 0L;
            while ((n = in.read(buf)) > 0) {
                total += n;
                if (total > maxBytes) {
                    throw new IOException("file too large (limit "
                            + Formatter.formatShortFileSize(null, maxBytes) + ")");
                }
                bos.write(buf, 0, n);
            }
            return bos.toByteArray();
        }
    }

    private static String stamp() {
        return new SimpleDateFormat("yyyyMMdd-HHmmss", Locale.US).format(new Date());
    }

    private void toast(String message) {
        Toast.makeText(this, message, Toast.LENGTH_SHORT).show();
    }
}
