package demo;

import atlantafx.base.theme.CupertinoDark;
import atlantafx.base.theme.CupertinoLight;
import atlantafx.base.theme.Dracula;
import atlantafx.base.theme.NordDark;
import atlantafx.base.theme.NordLight;
import atlantafx.base.theme.PrimerDark;
import atlantafx.base.theme.PrimerLight;
import atlantafx.base.theme.Theme;

import javafx.application.Application;
import javafx.collections.FXCollections;
import javafx.scene.control.ComboBox;
import javafx.scene.control.ListCell;
import javafx.scene.layout.Region;
import javafx.util.StringConverter;

import java.util.Collections;
import java.util.List;

/**
 * AtlantaFX theme handling for the demo: apply a theme, and switch between the
 * seven bundled themes at runtime without restarting the app.
 *
 * <p>Everything here is presentation only. {@link #apply(Theme)} is a single
 * call to {@link Application#setUserAgentStylesheet(String)}; JavaFX re-resolves
 * every node's styles when that property changes, so no scene or control has to
 * be rebuilt (and no worker thread, native handle, or {@code Platform.runLater}
 * path in {@link VqrDemoApp} is involved).</p>
 *
 * <p>Default theme: {@code Primer Light}. Override with
 * {@code -Ddemo.theme=nord-dark} (case-insensitive, matches the AtlantaFX theme
 * name or its lowercase css slug) for scripted screenshots.</p>
 */
public final class ThemePicker {

    private ThemePicker() {}

    /** Name of the theme applied when {@code -Ddemo.theme} is absent or unknown. */
    public static final String DEFAULT_THEME = "Cupertino Light";

    /** The seven themes bundled in atlantafx-base-2.1.0.jar. */
    public static final List<Theme> THEMES = Collections.unmodifiableList(List.of(
            new PrimerLight(),
            new PrimerDark(),
            new NordLight(),
            new NordDark(),
            new CupertinoLight(),
            new CupertinoDark(),
            new Dracula()));

    /** Find a theme by display name ("Primer Light") or css slug ("primer-light"). */
    public static Theme byName(String name) {
        if (name == null) return null;
        String needle = name.trim().toLowerCase().replace(' ', '-');
        for (Theme t : THEMES) {
            if (t.getName().toLowerCase().replace(' ', '-').equals(needle)) return t;
        }
        return null;
    }

    /**
     * Applies the theme selected by {@code -Ddemo.theme}, or {@link #DEFAULT_THEME}.
     *
     * @return the theme that was actually applied
     */
    public static Theme applyDefault() {
        String pref = System.getProperty("demo.theme", DEFAULT_THEME);
        Theme t = byName(pref);
        if (t == null) {
            System.err.println("[vqr-demo] unknown -Ddemo.theme='" + pref + "', using " + DEFAULT_THEME);
            t = byName(DEFAULT_THEME);
        }
        return apply(t);
    }

    /** Switch the whole application to {@code theme} (safe at any time, FX thread). */
    public static Theme apply(Theme theme) {
        Application.setUserAgentStylesheet(theme.getUserAgentStylesheet());
        return theme;
    }

    /**
     * Builds the header combo box. Selecting an entry calls {@link #apply(Theme)}
     * immediately — no restart, no scene rebuild.
     */
    public static ComboBox<Theme> create(Theme initial) {
        ComboBox<Theme> box = new ComboBox<>(FXCollections.observableArrayList(THEMES));
        box.setConverter(new StringConverter<>() {
            @Override public String toString(Theme t) { return t == null ? "" : t.getName(); }
            @Override public Theme fromString(String s) { return byName(s); }
        });
        box.setCellFactory(v -> new SwatchCell());
        box.setPrefWidth(190);
        box.setMaxWidth(220);
        box.getStyleClass().add("theme-picker");
        box.setValue(initial);
        box.valueProperty().addListener((obs, was, is) -> {
            if (is != null && is != was) apply(is);
        });
        return box;
    }

    /** List row: a small accent chip that previews the theme's own palette. */
    private static final class SwatchCell extends ListCell<Theme> {
        private final Region swatch = new Region();

        SwatchCell() {
            swatch.getStyleClass().add("theme-swatch");
            swatch.setMinSize(16, 12);
            swatch.setPrefSize(16, 12);
            swatch.setMaxSize(16, 12);
        }

        @Override protected void updateItem(Theme item, boolean empty) {
            super.updateItem(item, empty);
            if (empty || item == null) {
                setGraphic(null);
                setText(null);
                return;
            }
            // Looked-up colors resolve against the *currently applied* theme, so
            // the chip of the theme being previewed shows its own accent.
            swatch.setStyle("-fx-background-color: -color-border-default,"
                    + " linear-gradient(to right, -color-bg-inset 0%, -color-bg-inset 45%,"
                    + " -color-accent-emphasis 45%, -color-accent-emphasis 100%);"
                    + "-fx-background-radius: 4px, 3px;"
                    + "-fx-background-insets: 0, 1px;");
            setText(item.getName());
            setGraphic(swatch);
        }
    }
}
