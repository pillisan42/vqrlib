# Dart ↔ Rust FFI

How this package wraps the `vqrlib_ffi` C ABI, and how not to break it.

---

## 1. Shape of the binding

```
 Dart / Flutter code
        │  package:vqrlib/vqrlib.dart          (high-level, safe)
        ▼
 lib/src/sender.dart / receiver.dart / capture.dart
        │  uses only: Uint8List, String, enums, value types
        ▼
 lib/src/buffers.dart                          (memory ownership lives HERE)
        │  takeBytes / withNativeBytes / callOutLen / vqr_free
        ▼
 lib/src/generated/vqr_bindings.g.dart        (ffigen output, `VqrNative`)
        │  dart:ffi, 1:1 with the C signatures
        ▼
 vqrlib_ffi.dll / .so / .dylib               (Rust, #[no_mangle] extern "C")
```

Two rules govern everything:

1. **The C header is the contract.** `core/vqrlib-ffi/include/vqrlib.h`.
   The generated bindings are byte-accurate to it.
2. **Ownership is explicit at every boundary crossing.** Either Dart owns a copy
   (the normal case) or Rust owns a handle (and Dart only holds an opaque
   `Pointer` that it must pass back, never dereference).

---

## 2. The C ABI in one page

| group | functions |
|---|---|
| memory | `vqr_free` |
| error | `vqr_last_error`, `vqr_clear_error` |
| meta | `vqr_version`, `vqr_scheme_name` |
| config | `vqr_encode_config_default` |
| sender | `vqr_sender_new/free`, `frame_count`, `payload_len`, `wire_payload_len`, `loop_duration_secs`, `wire_frame`, `render_rgba/gray/png`, `gif` |
| receiver | `vqr_receiver_new/free`, `push_wire/gray/rgba/png`, `is_complete`, `progress`, `total_chunks`, `received_chunks`, `missed_frames`, `foreign_frames`, `take_data`, `reset` |
| one-shot | `vqr_encode_gif`, `vqr_decode_gif_file` |
| capture | `vqr_capture_open`, `next_gray`, `description`, `close`, `list_cameras` |

38 exported symbols; all of them are bound in
`lib/src/generated/vqr_bindings.g.dart` (verified: the generated file contains
exactly the 38 `vqr_*` symbols declared in the header).

---

## 3. The malloc / `vqr_free` rule

> Every `uint8_t*` returned by a `vqr_*` call is `malloc`'d **inside the Rust
> cdylib** and must be released with `vqr_free()`.

Why it bites:

* The Rust side allocates with `libc::malloc` against the CRT the cdylib was
  built with.
* `package:ffi`'s `malloc`/`calloc` in Dart is a *different* allocator.
* Freeing a Rust pointer with Dart's allocator (or vice-versa) is undefined
  behaviour: heap corruption that may crash much later, in an unrelated place,
  or silently corrupt memory.
* On Windows with two different CRTs (e.g. Rust's `vcrt` vs the app's UCRT) it
  is guaranteed to be wrong.

The package funnels **every** returned buffer through one function:

```dart
Uint8List? takeBytes(VqrNative ffi, Pointer<Uint8> ptr, int length) {
  if (ptr == nullptr) return null;
  try {
    if (length <= 0) return Uint8List(0);
    return Uint8List.fromList(ptr.asTypedList(length)); // copy into the Dart heap
  } finally {
    ffi.vqr_free(ptr.cast());   // always runs, exactly once
  }
}
```

Properties:

* `nullptr` → `null`, nothing freed (`vqr_free(NULL)` is also safe by contract).
* The copy happens **before** the free, so the Dart list is independent.
* The free is in `finally`: it runs even if the copy throws (OOM, bad length).
* `vqr_free` is called exactly once per pointer.

Buffers that **Dart** allocates (scratch space for *inputs* — the payload bytes
passed to `vqr_sender_new`, the NUL-terminated path for
`vqr_decode_gif_file`, the `VqrEncodeConfig` struct) use `package:ffi`'s
allocator and are freed with `malloc.free` / `calloc.free`, also always in a
`finally`. **Never mix the two directions.**

### Out-parameters

`out_len`, `out_w`, `out_h` are allocated by Dart with `calloc`, passed in,
read, and freed in `finally` (`callOutLen`, `callOutWhLen`). The header allows
them to be `NULL`; this package always passes valid pointers so no information
is lost.

---

## 4. Handle ownership

`VqrSender`, `VqrReceiver`, `VqrCapture` are opaque `Pointer`s to `Box`ed Rust
values.

* Created by `*_new` / `*_open`, destroyed by the matching `*_free` /
  `*_close`.
* Dart code never dereferences them and never frees them itself — the wrapper
  classes own that transition.
* Each wrapper holds `Pointer<...>? _handle`:
  * `dispose()` nulls the field **first**, then calls the native free, so a
    re-entrant or repeated `dispose()` cannot double-free.
  * Every method starts with `_ref(op)`, which throws `VqrDisposedException`
    if the handle is `null`. Use-after-dispose is a Dart exception, never a
    segfault.
* Forgetting `dispose()` leaks the Rust object (no finaliser is registered —
  finalisers are unreliable). Always `dispose()` in a `finally` / `onDispose`.

```dart
final sender = VqrSender(payload);
try {
  ...
} finally {
  sender.dispose();   // idempotent, safe
}
```

---

## 5. Threads and isolates

* **Handles are single-threaded.** A handle belongs to the thread that created
  it. In Dart, that means: create and use a sender / receiver / capture on the
  **same isolate**, and never pass the handle across `Isolate.spawn` /
  `SendPort`.
* Dart isolates have separate heaps, so you cannot send a wrapper object with a
  live handle anyway — the pointer would be meaningless in the other isolate.
* **Errors are thread-local.** `vqr_last_error()` returns the error for the
  *calling thread* and the pointer stays valid only until the next error on that
  thread. The wrapper copies it immediately (`lastNativeError`).
* **Never call into the same handle from two threads concurrently** (e.g. a
  Dart `compute()` plus the UI isolate). If you need parallelism, create one
  handle per isolate.
* Flutter: do the sending on the UI isolate (encoding is fast and up-front);
  for very large payloads, create the `VqrSender` inside `Isolate.run` and send
  the resulting GIF bytes (plain `Uint8List`) back to the UI isolate.

### The `nextGray() == null` subtlety

`vqr_capture_next_gray` returns `NULL` for **two different reasons**:

1. nothing new right now (normal — poll again), and
2. a real failure.

The ABI distinguishes them only via the thread-local error. The wrapper
therefore calls `vqr_clear_error()` **before** every `nextGray()`, then:

```dart
if (ptr == nullptr) {
  final err = lastNativeError(ffi);
  if (err != null) throw VqrException('Capture failed.', nativeMessage: err);
  return null;              // nothing new — not an error
}
```

Never treat `null` from `nextGray()` as an error in your own code.

---

## 6. Panic safety

Every Rust entry point is wrapped in `catch_unwind` (`guard!` / `guard_res!` in
`core/vqrlib-ffi/src/lib.rs`). A Rust panic never unwinds into Dart: it
surfaces as `NULL` / `-1` plus the message
`"panic inside vqrlib (see host stderr for the panic message)"`. The Dart
wrappers turn those into `VqrException` so failures are visible instead of
silent.

---

## 7. Library resolution (`native_lib.dart`)

Order of resolution, implemented in `VqrLib.open`:

1. `path:` argument, else `VQRLIB_LIBRARY` env var → `DynamicLibrary.open(path)`.
2. **Android**: `DynamicLibrary.open('libvqrlib_ffi.so')` — the system loads it
   from the APK's `jniLibs`.
3. **iOS**: `DynamicLibrary.process()` — statically linked into the app binary.
4. Desktop: platform file name searched in
   `VQRLIB_DIR`, the executable's directory, the entry script's directory,
   `<script>/../core/target/release`, `<script>/../../core/target/release`,
   the current directory, `./core/target/release`, `../core/target/release`,
   `../../core/target/release`, and
   `C:/P/200.DEV/vqrlib/core/target/release`.
5. Bare file name — lets the OS search `PATH` / `LD_LIBRARY_PATH`.

Failure throws `VqrLibraryNotFoundException` whose `attempted` list shows every
path tried, in order:

```
VqrException[VqrLib.open]: Could not load the vqrlib native library. ...
Tried: C:\custom\vqrlib_ffi.dll, C:\...\vqrlib\..\..\core\target\release\vqrlib_ffi.dll, ...
```

File names: `vqrlib_ffi.dll` (Windows), `libvqrlib_ffi.so` (Linux/Android),
`libvqrlib_ffi.dylib` (macOS).

---

## 8. Regenerating the bindings

```powershell
cd C:\P\200.DEV\vqrlib\dart\vqrlib
dart pub get
dart run ffigen --config ffigen.yaml
```

Requirements: `clang` on `PATH` (this project used `C:\Program Files\LLVM\bin`).
The config (`ffigen.yaml`):

```yaml
name: VqrNative
output: 'lib/src/generated/vqr_bindings.g.dart'
headers:
  entry-points:
    - '../../core/vqrlib-ffi/include/vqrlib.h'
functions:
  include:
    - 'vqr_.*'
```

Notes:

* The `functions.include` filter matters: without it ffigen also emits bindings
  for CRT symbols declared in the MSVC headers (`__security_init_cookie`,
  `__va_start`, …) that the cdylib does **not** export.
* The generated file is committed, so consumers do not need clang.
* `float` in C maps to `@ffi.Float()` with a Dart `double` view — that is
  correct; the native struct field is still 4 bytes.
* After regenerating, run `dart analyze` and the full test suite: the tests
  round-trip against the real DLL, so a signature drift shows up immediately.
* ffigen emits warnings about MSVC-internal macro declarations starting with
  `_`; they are harmless.

---

## 9. Common mistakes

| mistake | consequence | do instead |
|---|---|---|
| Freeing a returned buffer with `malloc.free()` / `calloc.free()` | heap corruption, crash later, silent memory damage | always `vqr_free` (i.e. use `takeBytes`) |
| Not freeing at all | leak of every frame you render | `takeBytes` frees for you; never keep the raw pointer |
| Keeping `asTypedList(len)` after the free | reading freed memory — garbage or crash | copy with `Uint8List.fromList` **before** the free (what `takeBytes` does) |
| Using a handle from another isolate / thread | data race in Rust, undefined behaviour | one handle per isolate; never share |
| Treating `nextGray() == null` as an error | your poll loop aborts immediately | `null` = nothing new; only a thrown `VqrException` is a failure |
| Treating `takeData() == null` as an error | spurious failures | it just means "not complete yet" |
| Using a disposed object | would be use-after-free | the wrapper throws `VqrDisposedException`; keep `dispose()` in `finally` |
| Calling `dispose()` twice expecting a crash | nothing happens (by design) | `dispose()` is idempotent |
| Decoding `compat` frames with a `fast` receiver | `VqrException: integrity check failed` | match the scheme on both ends |
| Assuming `progress` is `-1` on error | the wrapper clamps it to `0.0` | use `totalChunks`/`receivedChunks` for detail |
| Binding against a stale generated file | signature mismatch → wrong sizes / crash | regenerate with ffigen and run the tests |
| Expecting `vqr_last_error()` to be stable | it changes on the next error on that thread | copy it immediately (the wrappers do) |

---

## 10. Verifying the binding is honest

Quick checks that the generated bindings match the DLL:

```powershell
# 1. every vqr_* symbol in the header is bound
grep -o "vqr_[a-z_]*" ..\..\core\vqrlib-ffi\include\vqrlib.h | sort -u
grep -o "_lookup<ffi.NativeFunction<.*>>('vqr_[a-z_]*')" lib\src\generated\vqr_bindings.g.dart

# 2. the round-trip tests exercise the real ABI
dart test
```

`dart test` runs against the actual built `vqrlib_ffi.dll` — no mocks — so a
wrong struct layout, a wrong `size_t` width, or a mismatched calling convention
fails loudly rather than silently.
