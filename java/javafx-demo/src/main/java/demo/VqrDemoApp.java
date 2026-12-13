package demo;

import javafx.animation.KeyFrame;
import javafx.animation.Timeline;
import javafx.application.Application;
import javafx.application.Platform;
import javafx.concurrent.Task;
import javafx.beans.binding.Bindings;
import javafx.geometry.Insets;
import javafx.geometry.Orientation;
import javafx.geometry.Pos;
import javafx.scene.Scene;
import javafx.scene.control.*;
import javafx.scene.image.Image;
import javafx.scene.image.ImageView;
import javafx.scene.image.PixelWriter;
import javafx.scene.image.WritableImage;
import javafx.scene.layout.BorderPane;
import javafx.scene.paint.Color;
import javafx.scene.layout.ColumnConstraints;
import javafx.scene.layout.GridPane;
import javafx.scene.layout.HBox;
import javafx.scene.layout.Pane;
import javafx.scene.layout.Priority;
import javafx.scene.layout.Region;
import javafx.scene.layout.StackPane;
import javafx.scene.layout.VBox;
import javafx.scene.shape.Line;

import atlantafx.base.controls.Card;
import atlantafx.base.theme.Styles;
import atlantafx.base.theme.Theme;
import javafx.stage.FileChooser;
import javafx.stage.Screen;
import javafx.stage.Stage;
import javafx.util.Duration;

import org.vqrlib.*;

import java.io.ByteArrayInputStream;
import java.io.File;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;

/**
 * vqrlib JavaFX demo: single window with a Send / Receive mode toggle.
 *
 * <p>Styling is AtlantaFX (atlantafx-base-2.1.0, plain jar on the classpath):
 * {@code PrimerLight} is the user-agent theme and the header combo box
 * ({@link ThemePicker}) switches between all seven bundled themes at runtime.
 * Cards, the stat row and the stage panels are styled by
 * {@code demo/demo.css}, which only references the active theme's looked-up
 * colors — see {@link UiKit}. None of that touches the threading model below.</p>
 *
 * <p>Send: type or load a payload, pick encoding options, play the QR frame
 * loop at the configured fps, save an animated GIF.</p>
 *
 * <p>Receive: poll one of four capture sources (webcam / screen / clipboard /
 * file) on a background thread, feed grayscale frames into a {@link VqrReceiver},
 * and show live progress until the payload is reassembled.</p>
 */
public final class VqrDemoApp extends Application {

    // =======================================================================
    // App shell
    // =======================================================================

    private final BorderPane root = new BorderPane();
    // package-private (not private) so demo.SelfTest can drive the real code paths
    final SendPane sendPane = new SendPane();
    final ReceivePane receivePane = new ReceivePane();
    /**
     * Package-private: the live scene and the header controls, kept for the
     * snapshot / self-test harness (demo.SelfTest drives the real picker and the
     * real mode toggle rather than a parallel copy of the logic).
     */
    volatile Scene scene;
    volatile ComboBox<Theme> themeBox;
    volatile ToggleButton sendTab;
    volatile ToggleButton recvTab;

    /**
     * One segment of the Send/Receive switch. Flat + a dedicated style class so
     * demo.css can join adjacent segments into a single segmented control and
     * keep it correct under every AtlantaFX theme (it uses only looked-up colors).
     */
    private static ToggleButton segmentedToggle(String text) {
        ToggleButton b = new ToggleButton(text);
        b.getStyleClass().add("seg-btn");
        b.setFocusTraversable(false);
        return b;
    }

    /**
     * Shows exactly one pane. Called both from the toggle listener AND directly at
     * startup, because the listener only fires on a CHANGE and the initial
     * selection is made before the listener is registered.
     */
    private void applyMode(ToggleButton selected) {
        boolean send = selected == sendTab;
        sendPane.setVisible(send);
        sendPane.setManaged(send);
        receivePane.setVisible(!send);
        receivePane.setManaged(!send);
    }

    @Override
    public void start(Stage stage) {
        // AtlantaFX: one user-agent stylesheet for the whole application.
        // ThemePicker can swap it at runtime; JavaFX re-resolves every live node,
        // so a theme change never rebuilds a scene or touches a worker thread.
        Theme theme = ThemePicker.applyDefault();

        ToggleGroup mode = new ToggleGroup();
        // AtlantaFX 2.0.1 (the Java-17-compatible build) has no SegmentedControl /
        // ToggleLabel -- those arrived in 2.1.0, which is class-file major 65 and
        // cannot run on JDK 17. A ToggleGroup of ToggleButtons gives the same
        // mutually-exclusive selection the rest of this class depends on, and
        // demo.css joins them into a segmented look.
        HBox modeSwitch = new HBox(0);
        modeSwitch.getStyleClass().add("seg-group");
        sendTab = segmentedToggle("Send");
        recvTab = segmentedToggle("Receive");
        sendTab.setToggleGroup(mode);
        recvTab.setToggleGroup(mode);
        sendTab.setSelected(true);
        modeSwitch.getChildren().addAll(sendTab, recvTab);

        sendPane.build();
        receivePane.build();
        StackPane content = new StackPane(sendPane.getRoot(), receivePane.getRoot());
        root.setCenter(content);

        // Apply the initial pane visibility EXPLICITLY. The selectedToggleProperty
        // listener below only fires on CHANGE -- and sendTab.setSelected(true)
        // already happened above, before the listener existed. Without this call
        // both panes start visible and stacked in the StackPane, so the UI comes
        // up garbled until the user toggles to Receive and back (which is what
        // was happening).
        applyMode(sendTab);

        Label brand = new Label("vqrlib");
        brand.getStyleClass().add(Styles.TITLE_3);
        Label tagline = UiKit.label("QR video transport · core " + VqrLib.version(), "card-subtitle");
        VBox brandBox = new VBox(1, brand, tagline);

        Label themeCaption = UiKit.label("Theme", "field-caption");
        themeBox = ThemePicker.create(theme);

        HBox bar = new HBox(16, brandBox, modeSwitch, UiKit.grow(), themeCaption, themeBox);
        bar.setAlignment(Pos.CENTER_LEFT);
        bar.setPadding(new Insets(10, 16, 10, 16));
        bar.getStyleClass().add("app-header");
        root.setTop(new VBox(bar, new Separator(Orientation.HORIZONTAL)));
        root.getStyleClass().add("app-root");

        mode.selectedToggleProperty().addListener((obs, oldT, newT) -> {
            if (newT == null) return;
            applyMode((ToggleButton) newT);
        });

        Scene scene = new Scene(root, 1180, 880);
        UiKit.addStylesheet(scene);
        this.scene = scene;
        stage.setTitle("vqrlib JavaFX demo");
        // Min size = the panes' own minimum content height + the header, so the
        // cards can never be squeezed into the clipped/zero-height layout that
        // the `geom` self-test mode looks for.
        stage.setMinWidth(1000);
        stage.setMinHeight(830);
        stage.setScene(scene);
        stage.setOnCloseRequest(e -> {
            sendPane.shutdown();
            receivePane.shutdown();
            Platform.exit();
        });
        stage.show();

        // Populate picker lists that need the FX toolkit (monitors, cameras).
        receivePane.populatePickers();

        // Inert unless -Ddemo.selftest=<mode> is set (see demo/SelfTest.java).
        SelfTest.maybeRun(this);
    }

    public static void main(String[] args) {
        launch(args);
    }

    // =======================================================================
    // Send mode
    // =======================================================================

    final class SendPane {
        private final BorderPane pane = new BorderPane();

        final TextArea payloadArea = new TextArea(
                "Hello from vqrlib!\n\nType a payload here (or load a file),\n"
              + "press Start, and scan the QR with another device.");
        private final ComboBox<Scheme> schemeBox = new ComboBox<>();
        private final TextField chunkLenField = new TextField("0");   // 0 = default
        private final TextField redundancyField = new TextField("-1"); // -1 = default
        private final ComboBox<EcLevel> ecBox = new ComboBox<>();
        private final TextField fpsField = new TextField("24");
        private final TextField scaleField = new TextField("0");      // 0 = default
        private final CheckBox brotliCheck = new CheckBox("Compress (brotli)");

        // ---- fast-mode controls (Robust/Fast, density, fast fps, channels) ----
        private final ComboBox<String> modeBox = new ComboBox<>();
        private final ComboBox<String> densityBox = new ComboBox<>();
        private final ComboBox<Integer> fastFpsBox = new ComboBox<>();
        private final ComboBox<Integer> channelsBox = new ComboBox<>();

        private final ImageView qrView = new ImageView();      // channel 0 view
        private final ImageView[] channelViews = new ImageView[4];
        private GridPane channelGrid;
        final Label frameLabel = new Label("frame - / -");
        final Label infoLabel = new Label("");
        private final Button startBtn = new Button("Start");
        private final Button stopBtn = new Button("Stop");
        private final Button saveGifBtn = new Button("Save GIF…");

        private VqrSender sender;          // adopted from the encode thread; FX-thread owned
        private Image[] frames;            // decoded PNG frames (built off the FX thread)
        private int frameIndex;
        private Timeline timeline;
        private Task<?> encodeTask;        // in-flight off-thread encode, null when idle
        /**
         * FX-thread-only generation counter. Bumped by every start/stop so an
         * encode that finishes after the user pressed Stop can recognise that its
         * session is dead and release the sender instead of starting playback.
         */
        private int playbackSession;

        /**
         * Raw bytes loaded from a file, or {@code null} when the payload comes
         * from the text area.
         *
         * <p>This exists because the payload used to be derived exclusively from
         * {@code payloadArea.getText().getBytes(UTF_8)} and files were read with
         * {@link Files#readString}, which DECODES as UTF-8. Any file that is not
         * valid UTF-8 -- every image, archive, executable, or non-Latin text file
         * -- threw {@link java.nio.charset.MalformedInputException} and the load
         * failed outright. A QR transport should carry arbitrary bytes, so the
         * loaded file is kept as a byte array and never round-tripped through text.
         */
        private byte[] filePayload;
        private String fileName;

        /**
         * The bytes to transmit: the loaded file if one is loaded, otherwise the
         * text area encoded as UTF-8. Every send/encode path must use this rather
         * than reading the text area directly, so a loaded binary file is not
         * silently replaced by the summary text shown in the area.
         */
        byte[] payloadBytes() {
            byte[] fp = filePayload;
            if (fp != null) {
                return fp;
            }
            return payloadArea.getText().getBytes(StandardCharsets.UTF_8);
        }

        private static String hexPrefix(byte[] b, int n) {
            StringBuilder sb = new StringBuilder();
            for (int i = 0; i < Math.min(n, b.length); i++) {
                sb.append(String.format("%02x ", b[i]));
            }
            return sb.toString().trim();
        }

        void build() {
            schemeBox.getItems().setAll(Scheme.values());
            schemeBox.getSelectionModel().select(Scheme.FAST);
            modeBox.getItems().setAll("Robust", "Fast (fast_qr)");
            modeBox.getSelectionModel().select("Robust");
            densityBox.getItems().setAll("Tiny", "Med", "High", "V.high", "Max");
            densityBox.getSelectionModel().select("Max");
            fastFpsBox.getItems().setAll(15, 30, 60);
            fastFpsBox.getSelectionModel().select(60);
            channelsBox.getItems().setAll(1, 2, 4);
            channelsBox.getSelectionModel().select(1);
            // Density / fast-fps / channels only apply in Fast mode.
            modeBox.valueProperty().addListener((o, a, b) -> updateFastControls());
            channelsBox.valueProperty().addListener((o, a, b) -> applyChannels());
            updateFastControls();
            ecBox.getItems().addAll(EcLevel.L, EcLevel.M, EcLevel.Q, EcLevel.H);
            ecBox.setEditable(true); // allow "default" via empty text
            // Empty editor text == null EC level == library default (see currentConfig);
            // the prompt just makes that visible instead of an empty box.
            ecBox.setPromptText("library default");

            payloadArea.setWrapText(true);
            payloadArea.setPromptText("Type or paste a payload…");
            payloadArea.getStyleClass().add("mono");
            payloadArea.setMinHeight(180);

            Label payloadSize = new Label();
            payloadSize.getStyleClass().add("hint");
            payloadSize.textProperty().bind(Bindings.createStringBinding(
                    () -> {
                        if (filePayload != null) {
                            return filePayload.length + " B  \u00b7  "
                                    + (fileName == null ? "file" : fileName)
                                    + "  (raw bytes)";
                        }
                        return payloadArea.getText()
                                .getBytes(StandardCharsets.UTF_8).length
                                + " B (UTF-8 text)";
                    },
                    payloadArea.textProperty()));

            Button loadFileBtn = new Button("Load file…");
            loadFileBtn.getStyleClass().add(Styles.BUTTON_OUTLINED);
            loadFileBtn.setOnAction(b -> {
                FileChooser fc = new FileChooser();
                File f = fc.showOpenDialog(payloadArea.getScene().getWindow());
                if (f == null) {
                    return;
                }
                try {
                    // readAllBytes, NOT readString: no charset decoding, so any
                    // binary payload survives byte-for-byte.
                    byte[] raw = Files.readAllBytes(f.toPath());
                    filePayload = raw;
                    fileName = f.getName();
                    // Show a summary rather than dumping binary into the TextArea,
                    // which would mangle it and cost a huge string render.
                    payloadArea.setEditable(false);
                    payloadArea.setText("<< " + f.getName() + " >>\n"
                            + raw.length + " bytes loaded (raw, not decoded).\n"
                            + "First 32 bytes (hex):\n  " + hexPrefix(raw, 32)
                            + "\n\nClear this file (below) to type a text payload.");
                } catch (IOException ex) {
                    alert("Load failed", ex.getMessage());
                }
            });

            Button clearFileBtn = new Button("Clear file");
            clearFileBtn.getStyleClass().add(Styles.BUTTON_OUTLINED);
            clearFileBtn.setOnAction(b -> {
                filePayload = null;
                fileName = null;
                payloadArea.setEditable(true);
                payloadArea.clear();
            });

            HBox payloadFooter = new HBox(10, loadFileBtn, clearFileBtn,
                    UiKit.grow(), payloadSize);
            payloadFooter.setAlignment(Pos.CENTER_LEFT);

            Card payloadCard = UiKit.card("Payload",
                    "the bytes that get encoded into the frame loop", payloadArea);
            payloadCard.setFooter(payloadFooter);

            GridPane grid = new GridPane();
            grid.setHgap(12);
            grid.setVgap(10);
            for (int i = 0; i < 3; i++) {
                ColumnConstraints col = new ColumnConstraints();
                col.setPercentWidth(100.0 / 3.0);
                grid.getColumnConstraints().add(col);
            }
            grid.add(UiKit.field("Scheme", schemeBox), 0, 0);
            grid.add(UiKit.field("EC level", ecBox), 1, 0);
            grid.add(UiKit.field("FPS", fpsField), 2, 0);
            grid.add(UiKit.field("Chunk len (0 = default)", chunkLenField), 0, 1);
            grid.add(UiKit.field("Redundancy (-1 = default)", redundancyField), 1, 1);
            grid.add(UiKit.field("Scale (0 = default)", scaleField), 2, 1);
            grid.add(UiKit.field("Mode", modeBox), 0, 2);
            grid.add(UiKit.field("Density (fast)", densityBox), 1, 2);
            grid.add(UiKit.field("FPS (fast)", fastFpsBox), 2, 2);
            grid.add(UiKit.field("QR channels", channelsBox), 0, 3);
            brotliCheck.getStyleClass().add("hint");
            grid.add(brotliCheck, 1, 3, 2, 1);

            Card optionsCard = UiKit.card("Encoding options",
                    "snapshotted on the FX thread when Start is pressed", grid);

            VBox left = new VBox(12, payloadCard, optionsCard);
            left.setMinWidth(430);
            left.setMaxWidth(560);
            VBox.setVgrow(payloadCard, Priority.ALWAYS);

            // ---- preview -------------------------------------------------
            qrView.setPreserveRatio(true);
            qrView.setFitWidth(520);
            channelViews[0] = qrView;
            for (int k = 1; k < 4; k++) {
                channelViews[k] = new ImageView();
                channelViews[k].setPreserveRatio(true);
            }
            channelGrid = new GridPane();
            // Gaps are 0: the dashed separator Panes occupy the gap strips.
            channelGrid.setHgap(0);
            channelGrid.setVgap(0);
            channelGrid.setAlignment(Pos.CENTER);
            applyChannels();
            StackPane imgBox = new StackPane(channelGrid);
            imgBox.getStyleClass().add("qr-stage");   // hard white: QR quiet zone
            imgBox.setMinHeight(400);

            infoLabel.setWrapText(true);
            infoLabel.getStyleClass().add("hint");
            frameLabel.getStyleClass().add("frame-label");

            VBox previewBody = new VBox(10, infoLabel, imgBox);
            VBox.setVgrow(imgBox, Priority.ALWAYS);

            Label previewTitle = UiKit.label("Preview", "card-title");
            HBox previewHeader = new HBox(10, previewTitle, UiKit.grow(), frameLabel);
            previewHeader.setAlignment(Pos.CENTER_LEFT);
            Card previewCard = UiKit.cardWithHeader(previewHeader, previewBody);
            previewCard.setMinWidth(560);
            HBox.setHgrow(previewCard, Priority.ALWAYS);

            startBtn.setText("Start sending");
            startBtn.getStyleClass().add(Styles.ACCENT);
            startBtn.setDefaultButton(true);
            stopBtn.getStyleClass().add(Styles.BUTTON_OUTLINED);
            saveGifBtn.getStyleClass().add(Styles.BUTTON_OUTLINED);
            HBox buttons = new HBox(8, startBtn, stopBtn, saveGifBtn);
            buttons.setAlignment(Pos.CENTER_LEFT);
            previewCard.setFooter(buttons);

            HBox center = new HBox(12, left, previewCard);
            center.setPadding(new Insets(12));
            center.setAlignment(Pos.TOP_CENTER);

            startBtn.setOnAction(e -> startPlayback());
            stopBtn.setOnAction(e -> stopPlayback());
            saveGifBtn.setOnAction(e -> saveGif());

            pane.setCenter(center);
        }

        /**
         * H-5 fix: the whole encode runs on a background {@link Task} thread.
         *
         * <p>What happens on the FX thread: read every control (only the FX thread
         * may touch nodes), hand the immutable {@code payload} + {@code cfg} to a
         * {@code javafx.concurrent.Task}, disable Start, return. Everything slow —
         * {@code new VqrSender(...)} plus one {@code renderPng(i)} per frame —
         * happens on the Task thread. {@code new Image(InputStream)} also decodes
         * on that thread; the FX thread only reads finished, immutable pixels.
         * The {@link Timeline} is started from {@code onSucceeded}, never before.
         * (Measured before this change: a 20 KB payload = 245 native PNG encodes =
         * 504 ms of hard UI freeze inside the button handler.)</p>
         *
         * <p>Native-handle ownership: the Task thread creates the {@code VqrSender}
         * and closes it in its own {@code finally} unless it <em>returned</em> it.
         * A {@code Task} that has produced a value can no longer be cancelled, so
         * the hand-off is atomic with respect to {@link #stopPlayback()}; if Stop
         * lands in the window between the encode returning and {@code onSucceeded}
         * running, {@code playbackSession} makes us close the sender instead of
         * adopting it. The sender is therefore never double-freed and never used
         * after close.</p>
         */
        void startPlayback() {
            stopPlayback();
            final byte[] payload = payloadBytes();
            if (payload.length == 0) { alert("Empty payload", "Type or load a payload first."); return; }

            // Snapshot every control here, on the FX thread; the Task must not touch nodes.
            final EncodeConfig cfg = currentConfig();
            final int fps = isFastMode()
                    ? fastFpsBox.getValue()
                    : Math.max(1, parseInt(fpsField.getText(), 24));
            final int mySession = ++playbackSession;

            startBtn.setDisable(true);
            infoLabel.setText("encoding " + payload.length + " B off the FX thread… (Stop cancels)");

            Task<EncodedLoop> task = new Task<>() {
                @Override protected EncodedLoop call() throws Exception {
                    VqrSender s = new VqrSender(payload, cfg);
                    boolean handedOff = false;
                    try {
                        int n = s.frameCount();
                        Image[] imgs = new Image[n];
                        for (int i = 0; i < n; i++) {
                            if (isCancelled()) return null;
                            imgs[i] = new Image(new ByteArrayInputStream(s.renderPng(i)));
                            updateProgress(i + 1, n);
                        }
                        EncodedLoop loop = new EncodedLoop(s, imgs, fps);
                        handedOff = true;                 // onSucceeded adopts s
                        return loop;
                    } finally {
                        if (!handedOff) closeQuietly(s);  // closed by its own thread
                    }
                }
            };

            task.setOnSucceeded(e -> {
                startBtn.setDisable(false);
                if (encodeTask == task) encodeTask = null;
                EncodedLoop loop = task.getValue();
                if (loop == null || loop.frames().length == 0) {
                    closeQuietly(loop == null ? null : loop.sender());
                    infoLabel.setText("encode cancelled");
                    return;
                }
                if (mySession != playbackSession) {
                    // Stop was pressed after the encode finished but before this
                    // callback ran: do not adopt or start a dead session.
                    closeQuietly(loop.sender());
                    infoLabel.setText("encode finished, but playback was stopped");
                    return;
                }
                sender = loop.sender();
                frames = loop.frames();
                frameIndex = 0;
                applyChannels();
                frameLabel.setText(String.format("frame 1 / %d", frames.length));
                infoLabel.setText(String.format(
                        "payload %d B → wire %d B · %d frames · loop %.2f s @ %d fps%n" +
                        "(encoded on a background thread; loops forever — there is no ack channel from the receiver)",
                        sender.payloadLen(), sender.wirePayloadLen(), frames.length,
                        sender.loopDurationSecs(), fps));
                startTimeline(fps);
            });

            task.setOnFailed(e -> {
                startBtn.setDisable(false);
                if (encodeTask == task) encodeTask = null;
                Throwable ex = task.getException();
                infoLabel.setText("");
                alert("Encode failed", ex == null ? "unknown error" : String.valueOf(ex.getMessage()));
            });

            task.setOnCancelled(e -> {
                startBtn.setDisable(false);
                if (encodeTask == task) encodeTask = null;
                infoLabel.setText("encode cancelled");
            });

            encodeTask = task;
            Thread t = new Thread(task, "vqr-send-encode");
            t.setDaemon(true);
            t.start();
        }

        /** Immutable hand-off from the encode thread to the FX thread. */
        private record EncodedLoop(VqrSender sender, Image[] frames, int fps) {}

        private void startTimeline(int fps) {
            // Timeline driven so we can honour an exact fps.
            timeline = new Timeline(new KeyFrame(Duration.millis(1000.0 / fps), e -> {
                if (frames == null || frames.length == 0) return;
                frameIndex = (frameIndex + 1) % frames.length;
                showFrame(frameIndex);
                frameLabel.setText(String.format("frame %d / %d", frameIndex + 1, frames.length));
            }));
            timeline.setCycleCount(Timeline.INDEFINITE);
            timeline.play();
        }

        void stopPlayback() {
            if (timeline != null) { timeline.stop(); timeline = null; }
            playbackSession++;   // orphans any encode that finishes after this point
            if (encodeTask != null) {
                // The Task owns the VqrSender it created: cancelling makes call()
                // return early and its finally closes the sender on that same
                // thread. Closing it here instead would be a double free.
                encodeTask.cancel(true);
                encodeTask = null;
            }
            if (sender != null) { sender.close(); sender = null; }
            frames = null;
        }

        private void saveGif() {
            byte[] payload = payloadBytes();
            if (payload.length == 0) { alert("Empty payload", "Type or load a payload first."); return; }
            FileChooser fc = new FileChooser();
            fc.getExtensionFilters().add(new FileChooser.ExtensionFilter("GIF", "*.gif"));
            fc.setInitialFileName("vqrlib.gif");
            File out = fc.showSaveDialog(payloadArea.getScene().getWindow());
            if (out == null) return;
            encodeGifAsync(out);
        }

        /**
         * H-5 fix: encode + write the animated GIF off the FX thread.
         * {@code VqrLib.encodeGif} is one long native call (measured: 409–446 ms
         * of hard UI freeze for a 20 KB payload when it ran inline in the button
         * handler), so it runs on a {@link Task} thread and the label is updated
         * {@code onSucceeded}. Public so {@code demo.SelfTest} can drive it
         * without a modal file dialog.
         */
        public void encodeGifAsync(File out) {
            final byte[] payload = payloadBytes();
            final EncodeConfig cfg = currentConfig();   // read controls on the FX thread
            Task<byte[]> task = new Task<>() {
                @Override protected byte[] call() throws Exception {
                    byte[] gif = VqrLib.encodeGif(payload, cfg);
                    Files.write(out.toPath(), gif);
                    return gif;
                }
            };
            saveGifBtn.setDisable(true);
            infoLabel.setText("encoding GIF off the FX thread…");
            task.setOnSucceeded(e -> {
                saveGifBtn.setDisable(false);
                infoLabel.setText("Saved " + out.getName() + " (" + task.getValue().length + " bytes)");
            });
            task.setOnFailed(e -> {
                saveGifBtn.setDisable(false);
                Throwable ex = task.getException();
                infoLabel.setText("GIF save failed");
                alert("Save GIF failed", ex == null ? "unknown error" : String.valueOf(ex.getMessage()));
            });
            Thread t = new Thread(task, "vqr-gif-encode");
            t.setDaemon(true);
            t.start();
        }

        private EncodeConfig currentConfig() {
            EncodeConfig c = new EncodeConfig()
                    .scheme(schemeBox.getValue())
                    .chunkLen(parseInt(chunkLenField.getText(), 0))
                    .redundancy(parseFloat(redundancyField.getText(), -1f))
                    .ecLevel(ecBox.getEditor().getText().isBlank() ? null : ecBox.getValue())
                    .fps(parseInt(fpsField.getText(), 24))
                    .scale(parseInt(scaleField.getText(), 0))
                    .brotli(brotliCheck.isSelected())
                    // When a file is loaded, its name travels in the transfer so
                    // the receiver can propose the original name when saving.
                    .filename(fileName);
            if (isFastMode()) {
                // Fast mode: fast_qr backend, density-sized chunks, EC-L,
                // user-selected 15/30/60 fps. Mirrors the Flutter apps.
                c.qrBackend(1)
                        .chunkLen(fastChunkLen())
                        .ecLevel(EcLevel.L)
                        .fps(fastFpsBox.getValue());
            }
            return c;
        }

        private boolean isFastMode() {
            return "Fast (fast_qr)".equals(modeBox.getValue());
        }

        /** Fast-mode payload per code: Tiny ~150 B (v8), Med ~400 B (v13),
         *  High ~800 B (v20), V.high ~1700 B (v30 — the phone-camera sweet
         *  spot), Max ~2930 B (v40, the EC-L maximum). Labels match the
         *  Flutter senders (Tiny/Med/High/V.high/Max). */
        private int fastChunkLen() {
            switch (densityBox.getValue()) {
                case "Tiny": return 150;
                case "Med": return 400;
                case "High": return 800;
                case "V.high": return 1700;
                default: return 2930;   // Max
            }
        }

        private void updateFastControls() {
            boolean fast = isFastMode();
            densityBox.setDisable(!fast);
            fastFpsBox.setDisable(!fast);
        }

        /**
         * (Re)lays out the QR preview for the selected channel count and shows
         * the current frame. Channels are phase-shifted copies of the same loop
         * (channel k starts at frame k·N/channels), like the Flutter apps.
         */
        private void applyChannels() {
            int n = channelsBox.getValue() == null ? 1 : channelsBox.getValue();
            channelGrid.getColumnConstraints().clear();
            channelGrid.getRowConstraints().clear();
            channelGrid.getChildren().clear();
            double fit = n >= 4 ? 230 : (n == 2 ? 250 : 460);
            if (n <= 1) {
                channelViews[0].setFitWidth(460);
                channelGrid.add(channelViews[0], 0, 0);
                showFrame(frameIndex);
                return;
            }
            // 4 codes → a 2×2 grid, 2 codes → one row, separated by DASHED
            // lines: the receiver scans the grid cell-by-cell
            // (VqrLib.scanGrayGrid) — a whole-image multi-code scan only
            // decodes ~1 of the 4 two-row codes. The dashes mark the cell
            // boundaries (the receiver splits at the midlines) and live in
            // the gap strip only, never on the codes.
            if (n == 2) {
                channelViews[0].setFitWidth(fit);
                channelViews[1].setFitWidth(fit);
                channelGrid.add(channelViews[0], 0, 0);
                channelGrid.add(dashedSeparator(true, fit), 1, 0);
                channelGrid.add(channelViews[1], 2, 0);
            } else {
                for (int k = 0; k < 4; k++) channelViews[k].setFitWidth(fit);
                channelGrid.add(channelViews[0], 0, 0);
                channelGrid.add(dashedSeparator(true, fit), 1, 0);
                channelGrid.add(channelViews[1], 2, 0);
                channelGrid.add(dashedSeparator(false, fit * 2 + 28), 0, 1, 3, 1);
                channelGrid.add(channelViews[2], 0, 2);
                channelGrid.add(dashedSeparator(true, fit), 1, 2);
                channelGrid.add(channelViews[3], 2, 2);
            }
            showFrame(frameIndex);
        }

        /**
         * A dashed separator for the channel grid: 2px-wide dark line,
         * 10-on/6-off dashes, inside a 28px gap strip (wide enough for the
         * receiver's midline split tolerance). The Pane wrapper pins the
         * node size so the GridPane reserves the full strip.
         */
        private static Pane dashedSeparator(boolean vertical, double length) {
            final double gap = 28;
            Line l = vertical
                    ? new Line(gap / 2, 0, gap / 2, length)
                    : new Line(0, gap / 2, length, gap / 2);
            l.setStroke(Color.web("#222222"));
            l.setStrokeWidth(2);
            l.getStrokeDashArray().setAll(10.0, 6.0);
            Pane p = new Pane(l);
            if (vertical) {
                p.setMinWidth(gap);
                p.setPrefWidth(gap);
                p.setMaxWidth(gap);
                p.setMinHeight(length);
                p.setPrefHeight(length);
            } else {
                p.setMinWidth(length);
                p.setPrefWidth(length);
                p.setMinHeight(gap);
                p.setPrefHeight(gap);
                p.setMaxHeight(gap);
            }
            return p;
        }

        /** Shows frame {@code idx} on every visible channel, phase-shifted. */
        private void showFrame(int idx) {
            if (frames == null || frames.length == 0) return;
            int n = channelsBox.getValue() == null ? 1 : channelsBox.getValue();
            int len = frames.length;
            for (int k = 0; k < n; k++) {
                // Round (not truncate) the phase offset: with a short loop,
                // integer division could give two channels the SAME offset
                // and they would flash duplicate chunks side by side.
                int shift = (int) Math.round(k * (len / (double) n));
                channelViews[k].setImage(frames[(idx + shift) % len]);
            }
        }

        void shutdown() { stopPlayback(); }

        void setVisible(boolean v) { pane.setVisible(v); }
        void setManaged(boolean m) { pane.setManaged(m); }

        BorderPane getRoot() { return pane; }
    }

    // =======================================================================
    // Receive mode
    // =======================================================================

    final class ReceivePane {
        private final BorderPane pane = new BorderPane();

        final ComboBox<CaptureKind> sourceBox = new ComboBox<>();
        private final ComboBox<String> cameraBox = new ComboBox<>();
        final ComboBox<Integer> monitorBox = new ComboBox<>();
        /** Codes ingested per camera frame (multi-channel reception). */
        private final ComboBox<Integer> codesBox = new ComboBox<>();
        final TextField fileField = new TextField();
        private final Button chooseFileBtn = new Button("Choose .gif…");

        private final ImageView previewView = new ImageView();
        private final ProgressBar progressBar = new ProgressBar(0);
        private final Label progressLabel = new Label("0.0%");
        final Label counterLabel = new Label("");
        final Label statusLabel = new Label("");
        private final Button startBtn = new Button("Start");
        private final Button stopBtn = new Button("Stop");
        final Button resetBtn = new Button("Reset");

        // Stat-tile value labels. FX-thread only: they are painted from values
        // snapshotted on the worker thread (see renderStatTiles / pollLoop).
        private final Label stCaptured = UiKit.statValue("0");
        private final Label stScanned = UiKit.statValue("0");
        private final Label stAccepted = UiKit.statValue("0");
        private final Label stMissed = UiKit.statValue("0");
        private final Label stFailed = UiKit.statValue("0");
        private final Label stChunks = UiKit.statValue("0 / 0");
        private final Region stateDot = new Region();

        // Completion panel
        final Label doneLabel = new Label();
        private final TextArea dataArea = new TextArea();
        private byte[] receivedData;
        /** Sender-suggested file name for the save dialog (null = none). */
        private String receivedName;

        private ExecutorService worker;   // single background thread for capture+decode
        // C-1: capture + receiver are handed to the worker thread and are owned by
        // it from then on — created on the FX thread (published by the happens-before
        // edge of ExecutorService.submit), used only by the worker, and freed only
        // by the worker. The FX thread never frees them once a worker exists.
        private VqrReceiver receiver;
        private VqrCapture capture;
        /** Per-session cancel token (one per startReceiving) — see stopReceiving(). */
        private AtomicBoolean stopFlag;
        // Counters: only the worker thread increments them; volatile so the FX
        // thread's label updates read a consistent value.
        private volatile long framesCaptured;   // frames pulled off the capture device
        private volatile long framesScanned;    // frames actually evaluated by the decoder
        private volatile long framesAccepted;
        private volatile long framesMissed;
        private volatile long framesFailed;     // frames that threw before reaching the decoder

        void build() {
            sourceBox.getItems().setAll(CaptureKind.values());
            sourceBox.getSelectionModel().select(CaptureKind.FILE);
            sourceBox.valueProperty().addListener((o, a, b) -> updateSourceControls());

            cameraBox.setEditable(true);
            cameraBox.setPromptText("no camera selected");
            monitorBox.getItems().addAll(0); // filled in populatePickers()
            monitorBox.getSelectionModel().select(0);
            codesBox.getItems().setAll(1, 2, 4);
            codesBox.getSelectionModel().select(1);
            fileField.setPromptText("C:\\path\\to\\transfer.gif");
            fileField.getStyleClass().add("mono");

            chooseFileBtn.getStyleClass().add(Styles.BUTTON_OUTLINED);
            chooseFileBtn.setOnAction(e -> {
                FileChooser fc = new FileChooser();
                fc.getExtensionFilters().add(new FileChooser.ExtensionFilter("GIF / image", "*.gif", "*.png"));
                File f = fc.showOpenDialog(pane.getScene().getWindow());
                if (f != null) fileField.setText(f.getAbsolutePath());
            });

            GridPane srcGrid = new GridPane();
            srcGrid.setHgap(12);
            srcGrid.setVgap(10);
            for (int i = 0; i < 3; i++) {
                ColumnConstraints col = new ColumnConstraints();
                col.setPercentWidth(100.0 / 3.0);
                srcGrid.getColumnConstraints().add(col);
            }
            srcGrid.add(UiKit.field("Source", sourceBox), 0, 0);
            srcGrid.add(UiKit.field("Camera", cameraBox), 1, 0);
            srcGrid.add(UiKit.field("Monitor", monitorBox), 2, 0);

            HBox fileRow = new HBox(8, chooseFileBtn, fileField);
            fileRow.setAlignment(Pos.CENTER_LEFT);
            HBox.setHgrow(fileField, Priority.ALWAYS);
            srcGrid.add(UiKit.field("Capture file", fileRow), 0, 1, 3, 1);
            srcGrid.add(UiKit.field("Codes per frame", codesBox), 0, 2, 3, 1);

            Card sourceCard = UiKit.card("Capture source",
                    "frames are pulled from here on the capture thread", srcGrid);

            // ---- transfer status ----------------------------------------
            progressBar.setMaxWidth(Double.MAX_VALUE);
            progressBar.getStyleClass().add(Styles.MEDIUM);
            // AtlantaFX gives the bar its height from CSS padding, but the
            // control's minHeight is 0 — so a tight parent squeezes it flat.
            // Pin min == pref so the stat row can never collapse the bar.
            progressBar.setMinHeight(Region.USE_PREF_SIZE);

            progressLabel.getStyleClass().addAll("stat-value");
            UiKit.tone(progressLabel, "stat-muted");
            stateDot.getStyleClass().add("state-dot");
            stateDot.setStyle("-fx-background-color: -color-fg-muted;");

            HBox progressRow = new HBox(8, stateDot, progressLabel, UiKit.grow());
            progressRow.setAlignment(Pos.CENTER_LEFT);

            HBox statRow = new HBox(10,
                    UiKit.statTile("Frames captured", stCaptured),
                    UiKit.statTile("Scanned", stScanned),
                    UiKit.statTile("Accepted", stAccepted),
                    UiKit.statTile("Missed", stMissed),
                    UiKit.statTile("Decode errors", stFailed),
                    UiKit.statTile("Chunks", stChunks));

            statusLabel.setWrapText(true);
            statusLabel.getStyleClass().add("hint");
            statusLabel.setText("idle — pick a source and press Start receiving");

            // Aggregate line kept as the card's detail footer (also what the
            // self-test harness reads via counterLabel).
            counterLabel.setWrapText(true);
            counterLabel.getStyleClass().add("hint");

            VBox statsBody = new VBox(10, progressRow, progressBar, statRow,
                    statusLabel, counterLabel);
            Card transferCard = UiKit.card("Transfer", statsBody);

            startBtn.setText("Start receiving");
            startBtn.getStyleClass().add(Styles.ACCENT);
            startBtn.setDefaultButton(true);
            stopBtn.getStyleClass().add(Styles.BUTTON_OUTLINED);
            resetBtn.getStyleClass().addAll(Styles.BUTTON_OUTLINED, Styles.DANGER);
            HBox buttons = new HBox(8, startBtn, stopBtn, resetBtn);
            buttons.setAlignment(Pos.CENTER_LEFT);
            transferCard.setFooter(buttons);

            // ---- live preview --------------------------------------------
            previewView.setPreserveRatio(true);
            previewView.setFitHeight(320);
            StackPane previewBox = new StackPane(previewView);
            previewBox.getStyleClass().add("preview-stage");
            previewBox.setMinHeight(280);
            VBox.setVgrow(previewBox, Priority.ALWAYS);
            Card previewCard = UiKit.card("Live preview",
                    "grayscale frames as they are fed to the decoder", previewBox);

            // ---- received payload ----------------------------------------
            doneLabel.getStyleClass().add("done-label");
            UiKit.tone(doneLabel, "stat-muted");
            doneLabel.setText("Completed transfer will appear here.");
            dataArea.setEditable(false);
            dataArea.setWrapText(true);
            dataArea.getStyleClass().add("mono");
            dataArea.setPromptText("nothing received yet");
            dataArea.setMinHeight(120);
            HBox.setHgrow(dataArea, Priority.ALWAYS);

            Button saveBtn = new Button("Save to file…");
            saveBtn.getStyleClass().add(Styles.BUTTON_OUTLINED);
            saveBtn.setOnAction(e -> {
                if (receivedData == null) return;
                FileChooser fc = new FileChooser();
                fc.getExtensionFilters().add(new FileChooser.ExtensionFilter("Any", "*.*"));
                // Propose the original file name the sender encoded, when there is one.
                fc.setInitialFileName(receivedName != null ? receivedName : "vqrlib-received.bin");
                File out = fc.showSaveDialog(pane.getScene().getWindow());
                if (out == null) return;
                try { Files.write(out.toPath(), receivedData); }
                catch (IOException ex) { alert("Save failed", ex.getMessage()); }
            });
            Label saveHint = UiKit.label("Save writes the raw reassembled payload", "hint");
            HBox receivedFooter = new HBox(10, saveBtn, UiKit.grow(), saveHint);
            receivedFooter.setAlignment(Pos.CENTER_LEFT);

            Card receivedCard = UiKit.card("Received payload", dataArea);
            receivedCard.setFooter(receivedFooter);
            receivedCard.setMinHeight(170);
            VBox.setVgrow(receivedCard, Priority.ALWAYS);

            // ---- composition ---------------------------------------------
            VBox leftCol = new VBox(12, transferCard, receivedCard);
            leftCol.setMinWidth(520);
            HBox.setHgrow(leftCol, Priority.ALWAYS);

            VBox rightCol = new VBox(12, previewCard);
            rightCol.setMinWidth(360);
            HBox.setHgrow(rightCol, Priority.ALWAYS);

            HBox center = new HBox(12, leftCol, rightCol);
            center.setAlignment(Pos.TOP_CENTER);
            VBox.setVgrow(center, Priority.ALWAYS);

            VBox content = new VBox(12, sourceCard, center);
            content.setPadding(new Insets(12));
            pane.setCenter(content);

            startBtn.setOnAction(e -> startReceiving());
            stopBtn.setOnAction(e -> stopReceiving());
            resetBtn.setOnAction(e -> {
                // Same defect class as C-1: the receiver handle is single-threaded.
                // If a worker is running it may be inside nativePushGray, so the
                // FX thread must not call nativeReset on it concurrently — stop
                // (and join) the worker first. With no worker running, the FX
                // thread owns the handle and resetting in place is safe.
                if (worker != null) {
                    stopReceiving();   // leaves receiver == null; next Start makes a fresh one
                } else if (receiver != null) {
                    receiver.reset();
                }
                receivedData = null;
                receivedName = null;
                dataArea.clear();
                doneLabel.setText("Reset — waiting for a new transfer.");
                UiKit.tone(doneLabel, "stat-muted");
                progressBar.setProgress(0);
                framesCaptured = framesScanned = framesAccepted = framesMissed = framesFailed = 0;
                updateCounters();
            });

            updateSourceControls();
        }

        /** Must run on the FX thread (needs Screen for monitors). */
        void populatePickers() {
            List<Integer> monitors = new ArrayList<>();
            for (int i = 0; i < Screen.getScreens().size(); i++) monitors.add(i);
            monitorBox.getItems().setAll(monitors);
            if (!monitors.isEmpty()) monitorBox.getSelectionModel().select(0);

            List<String> cams = VqrCapture.listCameras();
            cameraBox.getItems().setAll(cams);
            if (!cams.isEmpty()) cameraBox.getSelectionModel().select(0);
        }

        private void updateSourceControls() {
            CaptureKind k = sourceBox.getValue();
            cameraBox.setDisable(k != CaptureKind.WEBCAM);
            monitorBox.setDisable(k != CaptureKind.SCREEN);
            chooseFileBtn.setDisable(k != CaptureKind.FILE);
            fileField.setDisable(k != CaptureKind.FILE);
        }

        void startReceiving() {
            stopReceiving();
            receivedData = null;
            receivedName = null;
            dataArea.clear();
            framesCaptured = framesScanned = framesAccepted = framesMissed = framesFailed = 0;
            updateCounters();

            CaptureKind kind = sourceBox.getValue();
            String arg;
            switch (kind) {
                case WEBCAM -> arg = cameraBox.getValue();
                case SCREEN -> arg = String.valueOf(monitorBox.getValue());
                case FILE -> {
                    arg = fileField.getText().trim();
                    if (arg.isEmpty()) { alert("No file", "Choose a .gif file first."); return; }
                }
                default -> arg = null;
            }

            final VqrReceiver rx;
            final VqrCapture cap;
            try {
                rx = new VqrReceiver(Scheme.FAST);
                receiver = rx;
                cap = VqrCapture.open(kind, arg, 0, 0);
                capture = cap;
            } catch (VqrException ex) {
                // No worker thread exists yet, so the FX thread is the only thread
                // that ever touched these handles — freeing here is safe.
                releaseUnshared();
                alert("Open failed", kind + " source could not be opened:\n" + ex.getMessage());
                return;
            }

            // One cancel token per session: a worker that is still stuck inside a
            // native call can never be re-armed by a later startReceiving().
            final AtomicBoolean stop = new AtomicBoolean(false);
            stopFlag = stop;
            statusLabel.setText("polling: " + cap.description());
            worker = Executors.newSingleThreadExecutor(r -> new Thread(r, "vqr-receive"));
            final long pollMs = kind == CaptureKind.CLIPBOARD ? 250 : (kind == CaptureKind.FILE ? 100 : 33);
            final int maxCodes = codesBox.getValue() == null ? 1 : codesBox.getValue();
            worker.submit(() -> pollLoop(cap, rx, pollMs, stop, maxCodes));
        }

        /**
         * Background thread: capture + decode only; UI updates via Platform.runLater.
         *
         * <p>C-1 thread ownership: after {@code submit()} returns, this thread is
         * the only thread that calls into {@code cap}/{@code rx}, and
         * {@link #stopReceiving()} queues its close on this same single-thread
         * executor — so the thread that frees the native handles is always the
         * thread that used them, and it can only free them after this loop has
         * returned (FIFO ordering on a single-thread executor).</p>
         */
        private void pollLoop(VqrCapture cap, VqrReceiver rx, long pollMs, AtomicBoolean stop, int maxCodes) {
            while (!stop.get()) {
                GrayFrame frame;
                try {
                    frame = cap.nextGray();   // not interruptible: a screen grab takes tens of ms
                } catch (VqrException ex) {
                    // capture error (device lost etc.) — report but keep polling.
                    Platform.runLater(() -> statusLabel.setText("capture error: " + ex.getMessage()));
                    sleep(pollMs);
                    continue;
                }
                if (frame == null) {          // normal: nothing new right now
                    sleep(pollMs);
                    continue;
                }
                framesCaptured++;

                PushResult r;
                try {
                    if (maxCodes > 1) {
                        // Multi-channel senders lay codes out in a grid
                        // (2×2 for four) that DEFEATS the whole-image
                        // multi-code detector — scan a grid of single-code
                        // cells instead. The whole-frame union pass runs ONLY when the
                        // grid came up completely empty: a partial hit means
                        // the split is aligned, and on a 2x2 layout the
                        // whole-image detector adds ~nothing for 2-4x cost.
                        int cols = 2;
                        int rows = maxCodes == 4 ? 2 : 1;
                        List<byte[]> wires = new ArrayList<>(VqrLib.scanGrayGrid(
                                frame.pixels(), frame.width(), frame.height(),
                                cols, rows, 1));
                        if (wires.isEmpty()) {
                            wires.addAll(VqrLib.scanGrayMulti(
                                    frame.pixels(), frame.width(), frame.height(),
                                    maxCodes));
                        }
                        r = PushResult.SKIPPED;
                        for (byte[] w : wires) {
                            r = rx.pushWire(w);
                            if (r == PushResult.COMPLETE) break;
                        }
                    } else {
                        r = rx.pushGray(frame.width(), frame.height(), frame.pixels());
                    }
                } catch (VqrException ex) {    // e.g. transient decode hiccup
                    // L-14: this frame never got evaluated, so it is NOT counted
                    // as scanned — it is counted as a decode error instead.
                    framesFailed++;
                    Platform.runLater(() -> statusLabel.setText("decode error: " + ex.getMessage()));
                    sleep(pollMs);
                    continue;
                }

                // L-14: count "scanned" only now that the decoder has actually
                // looked at the frame, so scanned == accepted + missed + complete.
                framesScanned++;
                boolean complete = false;
                switch (r) {
                    case SKIPPED  -> framesMissed++;
                    case ACCEPTED -> framesAccepted++;
                    case COMPLETE -> { framesAccepted++; complete = true; }
                }

                // Throttled UI update (one marshal per frame is fine at these rates).
                if (framesCaptured % 5 == 0) {
                    final GrayFrame g = frame;
                    Platform.runLater(() -> previewView.setImage(grayToImage(g)));
                }
                final float p = Math.min(1f, rx.progress());
                final long rc = rx.receivedChunks();
                final long tc = rx.totalChunks();
                // Snapshot the counters on this thread; the closure must not read
                // them later (the worker keeps incrementing them).
                final long ca = framesCaptured, sc = framesScanned,
                        ac = framesAccepted, mi = framesMissed, fa = framesFailed;
                Platform.runLater(() -> {
                    progressBar.setProgress(p);
                    progressLabel.setText(String.format("%.1f%%", p * 100));
                    counterLabel.setText(String.format(
                            "frames: %d captured · %d scanned · %d accepted · %d missed · %d decode errors    chunks: %d / %d",
                            ca, sc, ac, mi, fa, rc, tc));
                    renderStatTiles(ca, sc, ac, mi, fa, rc, tc);
                    paintProgress(p);
                });

                if (complete) {
                    // Read the sender-suggested filename BEFORE taking the payload.
                    final String suggested = rx.filename();
                    final byte[] data = rx.takeData();
                    final float prog = 1f;
                    Platform.runLater(() -> onComplete(data, prog, suggested));
                    // L-13: the transfer is done — stop polling instead of
                    // hammering the capture device forever, and release the device
                    // now. Closing here is safe because this thread owns the
                    // handle, and VqrCapture.close() is idempotent, so the close
                    // that stopReceiving() queues later becomes a no-op.
                    // (Queued after the counter update above, so the final frame's
                    // numbers are the ones left on screen.)
                    stop.set(true);
                    try { cap.close(); } catch (Exception ignored) {}
                    break;
                }
            }
        }

        private void onComplete(byte[] data, float prog, String suggestedName) {
            progressBar.setProgress(prog);
            progressLabel.setText(String.format("%.1f%%", prog * 100));
            paintProgress(prog);
            if (data == null) return;
            receivedData = data;
            receivedName = sanitizeFileName(suggestedName);
            doneLabel.setText("COMPLETE — " + data.length + " bytes received"
                    + (receivedName != null ? "  (" + receivedName + ")" : ""));
            UiKit.tone(doneLabel, "stat-ok");
            String preview = new String(data, StandardCharsets.UTF_8);
            dataArea.setText(preview.length() > 4000
                    ? preview.substring(0, 4000) + "\n… (truncated, full data in Save)"
                    : preview);
            statusLabel.setText("transfer complete — capture stopped, press Reset to start a new one");
        }

        /** Reduce a sender-proposed path to a safe bare file name, or null. */
        private static String sanitizeFileName(String name) {
            if (name == null || name.isEmpty()) return null;
            String bare = name.trim();
            int slash = Math.max(bare.lastIndexOf('/'), bare.lastIndexOf('\\'));
            if (slash >= 0) bare = bare.substring(slash + 1);
            bare = bare.replaceAll("[\\u0000-\\u001f<>:\"|?*]", "").trim();
            if (bare.isEmpty() || bare.equals(".") || bare.equals("..")) return null;
            return bare.length() > 120 ? bare.substring(bare.length() - 120) : bare;
        }

        /**
         * C-1 fix. The old code was:
         * <pre>{@code running.set(false); worker.shutdownNow(); closeQuietly(); }</pre>
         * {@code shutdownNow()} only <em>interrupts</em>. The worker is usually
         * inside {@code nativeNextGray} (a screen grab, tens of ms) or
         * {@code nativePushGray}, and neither is interruptible — so the FX thread
         * could {@code Box::from_raw} a native handle while the worker thread was
         * still dereferencing it (heap corruption / SIGSEGV in the JVM). The
         * raceprobe self-test measured that 20/20 stops landed inside a live
         * native call, i.e. the window is open essentially every time.
         *
         * <p>What happens now: the close is queued on the worker's own
         * single-thread executor, so FIFO ordering guarantees it runs <em>after</em>
         * the running {@code pollLoop} task returns — the thread that frees the
         * handles is the thread that used them, which is the strong guarantee and
         * does not depend on any timeout. We then await termination so that when
         * this method returns (a) no other thread can still be inside a native
         * call on those handles, and (b) the capture device is really released
         * before a new session opens it.</p>
         *
         * <p>If the worker somehow does not finish within the timeout we
         * deliberately do <b>not</b> free the handles from the FX thread — that
         * is exactly the use-after-free. The queued close still runs when the
         * stuck native call finally returns, so a free can never overlap a use.</p>
         */
        void stopReceiving() {
            final AtomicBoolean stop = stopFlag;
            stopFlag = null;
            if (stop != null) stop.set(true);   // ask the loop to exit at the next check

            final ExecutorService w = worker;
            worker = null;
            final VqrCapture cap = capture; capture = null;
            final VqrReceiver rx  = receiver; receiver = null;

            if (w == null) {
                // No worker thread was ever started for these handles (e.g. the
                // open failed, or Stop before Start): the FX thread is the only
                // thread that ever touched them, so free them right here.
                closeNative(cap, rx);
                statusLabel.setText("stopped");
                return;
            }

            w.submit(() -> closeNative(cap, rx));  // freed on the worker thread
            w.shutdown();                        // no new tasks; the close still runs
            boolean finished;
            try {
                finished = w.awaitTermination(3, TimeUnit.SECONDS);
            } catch (InterruptedException ie) {
                Thread.currentThread().interrupt();
                finished = false;
            }
            if (!finished) {
                System.err.println("[vqr-demo] receive worker did not stop within 3s; "
                        + "NOT freeing native handles from the FX thread (use-after-free). "
                        + "They stay leaked until the stuck native call returns and the "
                        + "queued close runs.");
            }
            statusLabel.setText("stopped");
        }

        /** Frees both native handles; call only from the thread that owns them. */
        private static void closeNative(VqrCapture cap, VqrReceiver rx) {
            if (cap != null) { try { cap.close(); } catch (Exception ignored) {} }
            if (rx  != null) { try { rx.close();  } catch (Exception ignored) {} }
        }

        /**
         * FX-thread-only release for handles that were never handed to a worker
         * thread (the open-failed path). Never use this once a worker exists —
         * see {@link #stopReceiving()}.
         */
        private void releaseUnshared() {
            closeNative(capture, receiver);
            capture = null;
            receiver = null;
        }

        private void updateCounters() {
            counterLabel.setText(String.format(
                    "frames: %d captured · %d scanned · %d accepted · %d missed · %d decode errors    chunks: 0 / 0",
                    framesCaptured, framesScanned, framesAccepted, framesMissed, framesFailed));
            renderStatTiles(framesCaptured, framesScanned, framesAccepted,
                    framesMissed, framesFailed, 0, 0);
            paintProgress((float) progressBar.getProgress());
        }

        /**
         * FX-thread presentation only: paint the stat tiles from a snapshot taken
         * on the worker thread. The counters themselves are never read here, so
         * the worker can keep incrementing them while this runs.
         */
        private void renderStatTiles(long captured, long scanned, long accepted,
                                   long missed, long failed, long chunksDone, long chunksTotal) {
            stCaptured.setText(Long.toString(captured));
            stScanned.setText(Long.toString(scanned));
            stAccepted.setText(Long.toString(accepted));
            stMissed.setText(Long.toString(missed));
            stFailed.setText(Long.toString(failed));
            stChunks.setText(chunksTotal <= 0 ? "— / —" : chunksDone + " / " + chunksTotal);
            UiKit.toneIfNonZero(stAccepted, accepted, "stat-ok");
            UiKit.toneIfNonZero(stMissed, missed, "stat-warn");
            UiKit.toneIfNonZero(stFailed, failed, "stat-danger");
        }

        /** FX-thread presentation only: progress readout + state dot color. */
        private void paintProgress(float p) {
            if (p >= 1f) {
                UiKit.tone(progressLabel, "stat-ok");
                stateDot.setStyle("-fx-background-color: -color-success-emphasis;");
            } else if (p > 0f) {
                UiKit.tone(progressLabel, "stat-neutral");
                stateDot.setStyle("-fx-background-color: -color-accent-emphasis;");
            } else {
                UiKit.tone(progressLabel, "stat-muted");
                stateDot.setStyle("-fx-background-color: -color-fg-muted;");
            }
        }

        void shutdown() { stopReceiving(); }

        void setVisible(boolean v) { pane.setVisible(v); }
        void setManaged(boolean m) { pane.setManaged(m); }

        BorderPane getRoot() { return pane; }
    }

    // =======================================================================
    // shared helpers
    // =======================================================================

    /**
     * Closes a resource, swallowing any error. Used for native handles that the
     * calling thread owns (see the ownership notes in SendPane / ReceivePane).
     */
    private static void closeQuietly(AutoCloseable c) {
        if (c == null) return;
        try { c.close(); } catch (Exception ignored) {}
    }

    /** Converts a grayscale frame to a JavaFX image (call on the FX thread). */
    private static WritableImage grayToImage(GrayFrame f) {
        WritableImage img = new WritableImage(f.width(), f.height());
        PixelWriter pw = img.getPixelWriter();
        for (int y = 0; y < f.height(); y++) {
            int row = y * f.width();
            for (int x = 0; x < f.width(); x++) {
                int v = f.pixels()[row + x] & 0xFF;
                pw.setColor(x, y, Color.rgb(v, v, v));
            }
        }
        return img;
    }

    private static void sleep(long ms) {
        try { Thread.sleep(ms); } catch (InterruptedException e) { Thread.currentThread().interrupt(); }
    }

    private static void alert(String title, String msg) {
        Alert a = new Alert(Alert.AlertType.ERROR, msg, ButtonType.OK);
        a.setTitle(title);
        a.setHeaderText(null);
        a.showAndWait();
    }

    private static int parseInt(String s, int dflt) {
        try { return Integer.parseInt(s.trim()); } catch (Exception e) { return dflt; }
    }

    private static float parseFloat(String s, float dflt) {
        try { return Float.parseFloat(s.trim()); } catch (Exception e) { return dflt; }
    }
}
