# Building the native library

The Dart package is useless without the Rust cdylib next to it (or pointed at by
`VQRLIB_LIBRARY`). This covers every target this project cares about.

All commands are run from the Rust workspace root:

```powershell
cd C:\P\200.DEV\vqrlib\core
```

The cdylib produced by `vqrlib-ffi` is what the Dart package loads:

| OS | artifact |
|---|---|
| Windows | `vqrlib_ffi.dll` |
| Linux | `libvqrlib_ffi.so` |
| macOS | `libvqrlib_ffi.dylib` |
| Android | `libvqrlib_ffi.so` (per ABI) |
| iOS | `libvqrlib_ffi.a` (static, linked into the app) |

---

## 1. Windows (MSVC) — the dev build

Already built in this workspace:
`C:\P\200.DEV\vqrlib\core\target\release\vqrlib_ffi.dll` (1.8 MB, 38 exports).

```powershell
# prerequisites: Rust (stable) + Visual Studio Build Tools (MSVC v14x + Windows SDK)
cd C:\P\200.DEV\vqrlib\core
cargo build --release -p vqrlib-ffi
# -> core\target\release\vqrlib_ffi.dll
```

Debug build (faster iteration, ~10x slower runtime):

```powershell
cargo build -p vqrlib-ffi          # core\target\debug\vqrlib_ffi.dll
```

Features:

```powershell
cargo build --release -p vqrlib-ffi                     # default: capture ON (webcam/screen/clipboard/file)
cargo build --release -p vqrlib-ffi --no-default-features  # capture OFF (core + one-shot only)
```

With capture off, `vqr_capture_*` symbols still exist (stable symbol table) but
return `NULL`/error: `"capture sources are not compiled into this build"`.
`VqrLib.captureCompiledIn` reports `false`.

The Dart package finds `core/target/release` automatically from the dev tree; no
configuration needed. To point it elsewhere:

```powershell
set VQRLIB_LIBRARY=C:\some\other\path\vqrlib_ffi.dll
dart test
```

or in code:

```dart
VqrLib.open(path: r'C:\some\other\path\vqrlib_ffi.dll');
```

---

## 2. Android

The camera / screen / clipboard are **not** available from native code on
Android: they must be driven from Kotlin/Flutter. Build the FFI crate with
capture disabled and push frames in with `VqrReceiver.pushGray`.

NDK installed at: `C:\Users\mapst\AppData\Local\Android\Sdk\ndk`
Available versions: `27.0.12077973`, `28.2.13676358`, `29.0.13113456`,
`29.0.14206865`, `30.0.15729638`, `android-ndk-r23c`.
(Any of them works; `cargo-ndk` picks the newest by default. R23c is legacy.)

### 2a. With `cargo-ndk` (recommended)

```powershell
cargo install cargo-ndk

cd C:\P\200.DEV\vqrlib\core
rustup target add aarch64-linux-android armv7-linux-androideabi x86_64-linux-android

cargo ndk -t arm64-v8a -t armeabi-v7a -o android/app/src/main/jniLibs `
    build --release -p vqrlib-ffi --no-default-features
```

That drops:

```
android/app/src/main/jniLibs/arm64-v8a/libvqrlib_ffi.so
android/app/src/main/jniLibs/armeabi-v7a/libvqrlib_ffi.so
```

Pin a specific NDK if needed:

```powershell
$env:ANDROID_NDK_HOME = "C:\Users\mapst\AppData\Local\Android\Sdk\ndk\27.0.12077973"
cargo ndk -t arm64-v8a build --release -p vqrlib-ffi --no-default-features
```

### 2b. Without `cargo-ndk` (manual toolchain)

Create `.cargo/config.toml` in the workspace:

```toml
[target.aarch64-linux-android]
ar = "C:/Users/mapst/AppData/Local/Android/Sdk/ndk/27.0.12077973/toolchains/llvm/prebuilt/windows-x86_64/bin/llvm-ar.exe"
linker = "C:/Users/mapst/AppData/Local/Android/Sdk/ndk/27.0.12077973/toolchains/llvm/prebuilt/windows-x86_64/bin/aarch64-linux-android21-clang.cmd"
rustflags = ["-C", "link-arg=-landroid", "-C", "link-arg=-llog"]

[target.armv7-linux-androideabi]
ar = "C:/Users/mapst/AppData/Local/Android/Sdk/ndk/27.0.12077973/toolchains/llvm/prebuilt/windows-x86_64/bin/llvm-ar.exe"
linker = "C:/Users/mapst/AppData/Local/Android/Sdk/ndk/27.0.12077973/toolchains/llvm/prebuilt/windows-x86_64/bin/armv7a-linux-androideabi21-clang.cmd"
rustflags = ["-C", "link-arg=-landroid", "-C", "link-arg=-llog"]
```

Then:

```powershell
cargo build --release -p vqrlib-ffi --no-default-features --target aarch64-linux-android
# -> core\target\aarch64-linux-android\release\libvqrlib_ffi.so
```

Copy the `.so` files into the Flutter/Android project's `jniLibs/<abi>/`
directory. Flutter's Gradle picks them up automatically; `dart:ffi`'s
`DynamicLibrary.open('libvqrlib_ffi.so')` (what `VqrLib` does on Android)
resolves them from the APK.

### Android: what changes in Dart

```dart
// Capture is compiled out on Android:
print(VqrLib.instance.captureCompiledIn);   // false

// Use the platform camera instead (camera plugin / CameraX via a platform
// channel), convert the frame to 8-bit grayscale, and push it:
final rx = VqrReceiver(scheme: Scheme.fast);
final result = rx.pushGray(width, height, grayBytes);
```

Everything else — `VqrSender`, `VqrLib.encodeGif`, `pushWire`, `pushPng` —
works unchanged on Android.

---

## 3. Linux

```bash
cd /path/to/vqrlib/core
cargo build --release -p vqrlib-ffi
# -> target/release/libvqrlib_ffi.so
```

Webcam capture needs `libv4l`; screen capture needs X11/Wayland dev libraries.
If those are unavailable, build with `--no-default-features` and push frames
yourself.

---

## 4. macOS / iOS

```bash
# macOS desktop
cargo build --release -p vqrlib-ffi
# -> target/release/libvqrlib_ffi.dylib

# iOS device (static lib, linked into the Xcode app target)
cargo build --release -p vqrlib-ffi --target aarch64-apple-ios --no-default-features
# iOS simulator
cargo build --release -p vqrlib-ffi --target aarch64-apple-ios-sim --no-default-features
```

On iOS the Dart side uses `DynamicLibrary.process()` — the symbols must be
linked into the app binary (add the `.a` to the Xcode target's "Link Binary
With Libraries").

---

## 5. Pointing the Dart package at an artifact

Four ways, in resolution order:

```powershell
# 1. explicit in code (or via the example CLI's --library flag)
dart run example/vqrlib_example.dart --library C:\build\vqrlib_ffi.dll "hello"
```

```dart
VqrLib.open(path: r'C:\build\vqrlib_ffi.dll');   // becomes VqrLib.instance
```

```powershell
# 2. environment variable (works for dart test / dart run / Flutter)
set VQRLIB_LIBRARY=C:\build\vqrlib_ffi.dll
dart test

# 3. a directory to search
set VQRLIB_DIR=C:\build
dart test
```

```
# 4. drop the library next to the Dart executable / package root
copy C:\P\200.DEV\vqrlib\core\target\release\vqrlib_ffi.dll  dart\vqrlib\
dart test
```

In a Flutter app, put the desktop library next to the built executable, or use
`VqrLib.open(path: ...)` after locating it with `Platform.resolvedExecutable`.

---

## 6. Verifying a build

```powershell
# exports (Windows; any dumpbin / objdump / strings works)
dumpbin /exports core\target\release\vqrlib_ffi.dll | findstr vqr_     # expect 38

# from Dart: run the round-trip suite against it
cd dart\vqrlib
dart pub get
dart analyze
dart test
```

`dart test` prints which library it loaded:

```
native library: C:\P\200.DEV\vqrlib\dart\vqrlib\../../core/target/release/vqrlib_ffi.dll
native version: 0.1.0
capture compiled in: true
```

---

## 7. Regenerating the Dart bindings after a Rust ABI change

```powershell
cd C:\P\200.DEV\vqrlib\dart\vqrlib
dart run ffigen --config ffigen.yaml     # needs clang on PATH
dart analyze
dart test
```

See `doc/BINDING.md` §8 for the config details and the pitfalls.
