# javafx-linux-demo

Linux build/run scripts for the JavaFX Send/Receive demo. The Java sources are
shared with [`../javafx-demo`](../javafx-demo) (Windows) — only the toolchain
and JavaFX jars differ.

## Requirements

- JDK 17+ (Zulu 17 recommended; resolved via `$VQR_JDK`, `$JAVA_HOME`,
  `~/.local/opt/jdk17`, `/usr/lib/jvm/*`, then `PATH`)
- A built native library: `core/target/release/libvqrlib_jni.so`
  (run `scripts/build-rust.sh --host-only` from the repo root)
- JavaFX 21 SDK (linux-x64). Resolved via `$VQR_JAVAFX`,
  `java/lib/javafx-linux`, `~/.local/opt/javafx`, `/usr/share/openjfx`;
  if none is found, `build.sh` downloads OpenJFX 21.0.5 automatically.
- AtlantaFX 2.0.1 jar — auto-downloaded to `java/lib/atlantafx/` if missing.
- A display (WSLg, X11 or Wayland) to actually open the demo window.

## Usage

```bash
./build.sh          # compile binding + test + demo, package vqrlib-java.jar
./run.sh            # launch the JavaFX demo
./run-test.sh       # headless round-trip test (no display needed)
./run-selftest.sh -m all   # JavaFX self-tests (needs a display)
```

All toolchain locations can be overridden with environment variables
(`VQR_JDK`, `JAVA_HOME`, `VQR_JAVAFX`, `vqrlibDll`). Nothing is hard-coded
to a particular machine — every path is resolved relative to this repository
or through the environment.