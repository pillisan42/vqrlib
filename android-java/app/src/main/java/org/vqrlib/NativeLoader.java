package org.vqrlib;

import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.List;

/**
 * Loads the native {@code vqrlib_jni} library exactly once, trying several
 * strategies in order. On total failure it throws a {@link VqrException}
 * whose message lists <b>every</b> path that was tried, so a bare
 * {@link UnsatisfiedLinkError} never reaches the user.
 *
 * <p>Search order:</p>
 * <ol>
 *   <li>{@code -Dvqrlib.library=/abs/path/to/vqrlib_jni.dll} — explicit file</li>
 *   <li>{@code -Dvqrlib.library.path=/dir} — library name inside a directory</li>
 *   <li>{@code System.loadLibrary("vqrlib_jni")} — {@code java.library.path}</li>
 *   <li>Well-known relative paths next to the working dir / jar location</li>
 * </ol>
 */
public final class NativeLoader {

    private static final String LIB_BASENAME = "vqrlib_jni";
    private static final boolean IS_WINDOWS =
            System.getProperty("os.name", "").toLowerCase().contains("win");

    private static volatile boolean loaded = false;
    private static final Object LOCK = new Object();

    private NativeLoader() {}

    /** Loads the native library if not already loaded. Idempotent and thread-safe. */
    public static void load() {
        if (loaded) return;
        synchronized (LOCK) {
            if (loaded) return;
            doLoad();
            loaded = true;
        }
    }

    private static void doLoad() {
        List<String> attempts = new ArrayList<>();

        // 1. Explicit file via -Dvqrlib.library
        String explicitFile = System.getProperty("vqrlib.library");
        if (explicitFile != null && !explicitFile.isBlank()) {
            Path p = Path.of(explicitFile);
            attempts.add("-Dvqrlib.library=" + p.toAbsolutePath());
            tryLoad(p, attempts);
            if (loaded) return;
        }

        // 2. Directory via -Dvqrlib.library.path
        String dirProp = System.getProperty("vqrlib.library.path");
        if (dirProp != null && !dirProp.isBlank()) {
            Path dir = Path.of(dirProp);
            Path candidate = dir.resolve(libFileName());
            attempts.add("-Dvqrlib.library.path=" + dir.toAbsolutePath() + " -> " + candidate);
            tryLoad(candidate, attempts);
            if (loaded) return;
        }

        // 3. java.library.path
        attempts.add("System.loadLibrary(\"" + LIB_BASENAME + "\") via java.library.path");
        try {
            System.loadLibrary(LIB_BASENAME);
            loaded = true;
            return;
        } catch (UnsatisfiedLinkError e) {
            attempts.set(attempts.size() - 1,
                    attempts.get(attempts.size() - 1) + " — " + e.getMessage());
        }

        // 4. Relative fallbacks: working dir and jar location
        List<Path> relatives = new ArrayList<>();
        Path cwd = Path.of("").toAbsolutePath();
        relatives.add(cwd);
        relatives.add(cwd.resolve("core/target/release"));
        relatives.add(cwd.resolve("lib"));
        try {
            Path jarDir = Path.of(NativeLoader.class.getProtectionDomain()
                    .getCodeSource().getLocation().toURI()).getParent();
            if (jarDir != null) {
                relatives.add(jarDir);
                relatives.add(jarDir.getParent()); // e.g. <root>/lib/vqrlib-java.jar -> <root>
                relatives.add(jarDir.resolve("core/target/release"));
            }
        } catch (Exception ignored) {}

        for (Path base : relatives) {
            Path candidate = base.resolve(libFileName());
            attempts.add("relative: " + candidate);
            tryLoad(candidate, attempts);
            if (loaded) return;
        }

        throw new VqrException("Could not load native vqrlib library. Tried:\n  - "
                + String.join("\n  - ", attempts)
                + "\nSet -Dvqrlib.library=<absolute path to " + libFileName() + "> and retry.");
    }

    private static void tryLoad(Path candidate, List<String> attempts) {
        if (candidate == null || !Files.isRegularFile(candidate)) {
            attempts.set(attempts.size() - 1, attempts.get(attempts.size() - 1) + " — file not found");
            return;
        }
        try {
            System.load(candidate.toAbsolutePath().toString());
            loaded = true;
        } catch (UnsatisfiedLinkError | SecurityException e) {
            attempts.set(attempts.size() - 1, attempts.get(attempts.size() - 1) + " — " + e.getMessage());
        }
    }

    private static String libFileName() {
        return IS_WINDOWS ? LIB_BASENAME + ".dll" : "lib" + LIB_BASENAME + ".so";
    }
}
