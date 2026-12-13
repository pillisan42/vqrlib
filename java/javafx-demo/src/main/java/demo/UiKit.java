package demo;

import atlantafx.base.controls.Card;

import javafx.scene.Node;
import javafx.scene.Scene;
import javafx.scene.control.Label;
import javafx.scene.layout.Region;
import javafx.scene.layout.HBox;
import javafx.scene.layout.Priority;
import javafx.scene.layout.Region;
import javafx.scene.layout.VBox;

import java.net.URL;
import java.util.List;

/**
 * Small presentation helpers for the AtlantaFX restyle of the demo.
 *
 * <p>Nothing in here touches the encode/decode, worker-thread, or native-handle
 * code paths — it only builds and styles nodes.</p>
 */
final class UiKit {

    private UiKit() {}

    /** Project-specific polish, loaded on top of the AtlantaFX user-agent theme. */
    private static final String STYLESHEET = "demo.css";
    private static boolean stylesheetMissingReported;

    private static final List<String> TONES = List.of(
            "stat-neutral", "stat-muted", "stat-ok", "stat-warn", "stat-danger");

    /**
     * Adds {@code demo/demo.css} to the scene. The file only references
     * looked-up colors defined by whichever AtlantaFX theme is active, so it is
     * theme-agnostic. If the resource is missing the app still runs on the plain
     * AtlantaFX theme (a warning is printed once) — styling never becomes a
     * startup dependency.
     */
    static void addStylesheet(Scene scene) {
        URL url = UiKit.class.getResource(STYLESHEET);
        if (url == null) {
            if (!stylesheetMissingReported) {
                stylesheetMissingReported = true;
                System.err.println("[vqr-demo] warning: " + STYLESHEET
                        + " not found on the classpath; AtlantaFX theme still applies, "
                        + "extra polish styles are skipped.");
            }
            return;
        }
        scene.getStylesheets().add(url.toExternalForm());
    }

    /** Card with a title and a body. */
    static Card card(String title, Node body) {
        return card(title, null, body);
    }

    /** Card with a title, a muted subtitle, and a body. */
    static Card card(String title, String subtitle, Node body) {
        Card card = new Card();
        if (title != null) card.setHeader(label(title, "card-title"));
        if (subtitle != null) card.setSubHeader(label(subtitle, "card-subtitle"));
        card.setBody(body);
        return card;
    }

    /** Card whose header is arbitrary content (e.g. "Preview" + a live counter). */
    static Card cardWithHeader(Node header, Node body) {
        Card card = new Card();
        card.setHeader(header);
        card.setBody(body);
        return card;
    }

    static Label label(String text, String styleClass) {
        Label l = new Label(text);
        l.getStyleClass().add(styleClass);
        return l;
    }

    /** Expanding spacer for HBox rows (pushes the rest of the row to the right). */
    static Region grow() {
        Region r = new Region();
        HBox.setHgrow(r, Priority.ALWAYS);
        return r;
    }

    /** Caption above a control, both stretched to the column width. */
    static VBox field(String caption, Node control) {
        if (control instanceof Region r) r.setMaxWidth(Double.MAX_VALUE);
        VBox box = new VBox(4, label(caption, "field-caption"), control);
        box.setFillWidth(true);
        return box;
    }

    /** Big value label for a stat tile. */
    static Label statValue(String initial) {
        Label l = new Label(initial);
        l.getStyleClass().addAll("stat-value", "stat-neutral");
        return l;
    }

    /** Caption-over-value tile that shares the row width equally. */
    static VBox statTile(String caption, Label value) {
        VBox tile = new VBox(2, label(caption, "stat-caption"), value);
        tile.getStyleClass().add("stat-tile");
        HBox.setHgrow(tile, Priority.ALWAYS);
        tile.setFillWidth(true);
        return tile;
    }

    /** Recolor a stat value: one of stat-neutral / stat-muted / stat-ok / stat-warn / stat-danger. */
    static void tone(Label value, String toneClass) {
        value.getStyleClass().removeAll(TONES);
        value.getStyleClass().add(toneClass);
    }

    /** Neutral when zero, {@code positiveTone} once the counter is non-zero. */
    static void toneIfNonZero(Label value, long v, String positiveTone) {
        tone(value, v > 0 ? positiveTone : "stat-muted");
    }
}
