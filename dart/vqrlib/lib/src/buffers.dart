/// Buffer plumbing between Rust-owned memory and Dart.
///
/// ## The one rule that matters
///
/// Every `uint8_t*` returned by a `vqr_*` call is `malloc`'d **inside the Rust
/// cdylib** and MUST be released with `vqr_free()`. It must never be freed with
/// `package:ffi`'s `malloc`/`calloc` (a different allocator, possibly a different
/// CRT) and it must never be leaked.
///
/// [takeBytes] is the only place in this package that frees returned buffers, and
/// it does so in a `finally` block, so every code path — including a throwing
/// copy — releases the memory exactly once.
///
/// Buffers allocated on the Dart side (scratch space for *inputs* such as the
/// payload passed to `vqr_sender_new`) use `package:ffi`'s `malloc` and are freed
/// with `malloc.free()` — also always in a `finally`.
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'encode_config.dart';
import 'generated/vqr_bindings.g.dart';

/// Copies a Rust-allocated buffer into a Dart [Uint8List] and releases it with
/// `vqr_free()`.
///
/// * [ffi] — the binding used to call `vqr_free`.
/// * [ptr] — the pointer returned by a `vqr_*` call. `nullptr` is allowed and
///   yields `null` (nothing is freed).
/// * [length] — the value read from the call's `out_len` parameter.
///
/// The copy happens before the free, so the returned list is fully owned by Dart.
/// The free runs in a `finally` block: it also runs if the copy throws, and it
/// runs exactly once.
Uint8List? takeBytes(VqrNative ffi, Pointer<Uint8> ptr, int length) {
  if (ptr == nullptr) return null;
  try {
    if (length <= 0) return Uint8List(0);
    // `asTypedList` is a *view* over native memory; `Uint8List.fromList` copies
    // it into the Dart heap so the native block can be released immediately.
    return Uint8List.fromList(ptr.asTypedList(length));
  } finally {
    ffi.vqr_free(ptr.cast());
  }
}

/// Same as [takeBytes] but decodes the buffer as UTF-8 into a `String`.
///
/// Used for `vqr_capture_description()` and similar text results. Returns `null`
/// for a `nullptr` result.
String? takeString(VqrNative ffi, Pointer<Uint8> ptr, int length) {
  final bytes = takeBytes(ffi, ptr, length);
  if (bytes == null) return null;
  return utf8.decode(bytes, allowMalformed: true);
}

/// Reads the thread-local error message set by the native library.
///
/// Returns `null` when `vqr_last_error()` is `NULL` (no error on this thread).
/// The returned String is a copy; the native pointer is never freed (it is owned
/// by a Rust thread-local and stays valid only until the next error).
String? lastNativeError(VqrNative ffi) {
  final ptr = ffi.vqr_last_error();
  if (ptr == nullptr) return null;
  final s = ptr.cast<Utf8>().toDartString();
  return s.isEmpty ? null : s;
}

/// Clears the thread-local error slot.
///
/// Call this before an operation whose "failure" return value is ambiguous (most
/// notably `vqr_capture_next_gray`, where `NULL` means either "nothing new" or
/// "error").
void clearNativeError(VqrNative ffi) => ffi.vqr_clear_error();

/// Runs [body] with a native copy of [data] (NUL-terminated not added).
///
/// The scratch buffer is allocated with `package:ffi`'s `malloc` and freed with
/// `malloc.free()` in a `finally` block. An empty list still yields a valid
/// 1-byte allocation so that callees never see a NULL data pointer.
T withNativeBytes<T>(Uint8List data, T Function(Pointer<Uint8> ptr) body) {
  final ptr = malloc<Uint8>(data.isEmpty ? 1 : data.length);
  try {
    if (data.isNotEmpty) {
      ptr.asTypedList(data.length).setAll(0, data);
    }
    return body(ptr);
  } finally {
    malloc.free(ptr);
  }
}

/// Runs [body] with a NUL-terminated UTF-8 copy of [value], freed in `finally`.
T withNativeString<T>(String value, T Function(Pointer<Utf8> ptr) body) {
  final ptr = value.toNativeUtf8(allocator: calloc);
  try {
    return body(ptr);
  } finally {
    calloc.free(ptr);
  }
}

/// Calls a native function of the shape `uint8_t *fn(size_t *out_len)` and
/// returns the copied result.
///
/// The `size_t` out-parameter is scratch memory owned by this function; the
/// returned buffer is released with `vqr_free()` inside [takeBytes]. Returns
/// `null` when the native call returned `NULL`.
Uint8List? callOutLen(
    VqrNative ffi, Pointer<Uint8> Function(Pointer<Size> outLen) fn) {
  final outLen = calloc<Size>(1);
  try {
    final ptr = fn(outLen);
    return takeBytes(ffi, ptr, outLen.value);
  } finally {
    calloc.free(outLen);
  }
}

/// Calls a native render function of the shape
/// `uint8_t *fn(int32_t *out_w, int32_t *out_h, size_t *out_len)` and returns
/// the copied pixels plus dimensions.
({int width, int height, Uint8List bytes})? callOutWhLen(
    VqrNative ffi,
    Pointer<Uint8> Function(Pointer<Int32> outW, Pointer<Int32> outH,
            Pointer<Size> outLen)
        fn) {
  final outW = calloc<Int32>(1);
  final outH = calloc<Int32>(1);
  final outLen = calloc<Size>(1);
  try {
    final ptr = fn(outW, outH, outLen);
    final bytes = takeBytes(ffi, ptr, outLen.value);
    if (bytes == null) return null;
    return (width: outW.value, height: outH.value, bytes: bytes);
  } finally {
    calloc.free(outLen);
    calloc.free(outH);
    calloc.free(outW);
  }
}

/// Runs [body] with a zeroed [VqrEncodeConfig] struct, freed in `finally`.
///
/// The struct is zero-initialised with `calloc`, so unset fields read as `0`;
/// callers that need the "use library default" sentinel for a signed field must
/// set it explicitly (see `EncodeConfig.applyTo`).
T withEncodeConfigStruct<T>(
    T Function(Pointer<VqrEncodeConfig> ptr) body) {
  final ptr = calloc<VqrEncodeConfig>(1);
  try {
    return body(ptr);
  } finally {
    calloc.free(ptr);
  }
}

/// Runs [body] with a [VqrEncodeConfig] struct filled from [config], including
/// the UTF-8 bytes of `config.filename` (allocated here, freed in `finally`).
///
/// The filename bytes stay alive for the whole of [body], so any FFI call inside
/// it (e.g. `vqr_sender_new`) sees a valid pointer.
T withEncodeConfig<T>(
    EncodeConfig config, T Function(Pointer<VqrEncodeConfig> ptr) body) {
  final ptr = calloc<VqrEncodeConfig>(1);
  final name = config.filename;
  final nameBytes = (name == null || name.isEmpty) ? const <int>[] : utf8.encode(name);
  Pointer<Uint8> namePtr = nullptr;
  try {
    if (nameBytes.isNotEmpty) {
      namePtr = calloc<Uint8>(nameBytes.length);
      namePtr.asTypedList(nameBytes.length).setAll(0, nameBytes);
    }
    config.applyTo(ptr, filenamePtr: namePtr, filenameLen: nameBytes.length);
    return body(ptr);
  } finally {
    if (namePtr != nullptr) calloc.free(namePtr);
    calloc.free(ptr);
  }
}
