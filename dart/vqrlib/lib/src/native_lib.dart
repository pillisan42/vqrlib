/// Native library resolution and the `VqrLib` entry point.
library;

import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'buffers.dart';
import 'encode_config.dart';
import 'errors.dart';
import 'generated/vqr_bindings.g.dart';

/// The loaded vqrlib native library, plus one-shot helpers.
///
/// Most applications never need to touch this class: `VqrSender`, `VqrReceiver`
/// and `VqrCapture` all default to [VqrLib.instance], which resolves the library
/// lazily on first use.
///
/// Use [open] (or the `VQRLIB_LIBRARY` environment variable) when the DLL /
/// `.so` / `.dylib` lives somewhere the resolver cannot guess:
///
/// ```dart
/// VqrLib.open(path: r'C:\build\release\vqrlib_ffi.dll');
/// ```
class VqrLib {
  VqrLib._(this.ffi, this.libraryPath);

  static VqrLib? _default;

  /// The lazily-created default library handle.
  ///
  /// Resolution order is documented on [open].
  static VqrLib get instance => _default ??= open();

  /// Loads the native library and returns a handle to it.
  ///
  /// Resolution order:
  ///
  /// 1. [path], if given, else `VQRLIB_LIBRARY` from the environment.
  /// 2. On **Android**: `DynamicLibrary.open('libvqrlib_ffi.so')` — the system
  ///    loads it from the APK's `jniLibs`.
  /// 3. On **iOS**: `DynamicLibrary.process()` — the library is statically
  ///    linked into the app binary.
  /// 4. The platform file name (`vqrlib_ffi.dll` / `libvqrlib_ffi.so` /
  ///    `libvqrlib_ffi.dylib`) looked for in, in order:
  ///    `VQRLIB_DIR`, the directory of the running executable, the directory of
  ///    the entry-point script, `<script dir>/../core/target/release`,
  ///    `<script dir>/../../core/target/release`, the current directory,
  ///    `<cwd>/core/target/release`, `<cwd>/../core/target/release`, and
  ///    `C:/P/200.DEV/vqrlib/core/target/release` (the development tree).
  /// 5. The bare platform file name, letting the OS search `PATH`.
  ///
  /// Pass [setDefault] `true` (the default) to make the result
  /// [VqrLib.instance].
  ///
  /// Throws [VqrLibraryNotFoundException] listing every path tried.
  static VqrLib open({String? path, bool setDefault = true}) {
    final loaded = _load(path);
    final lib = VqrLib._(VqrNative(loaded.library), loaded.path);
    if (setDefault) _default = lib;
    return lib;
  }

  /// Point [instance] at [path] (or re-run resolution when [path] is `null`).
  static void useLibrary({String? path}) => open(path: path);

  /// The raw ffigen bindings. Public so advanced callers can reach any export.
  final VqrNative ffi;

  /// Human-readable description of where the library came from
  /// (`null` for `DynamicLibrary.process()`).
  final String? libraryPath;

  /// `vqr_version()` — e.g. `"0.1.0"`.
  String get version {
    final ptr = ffi.vqr_version();
    if (ptr == nullptr) return 'unknown';
    return ptr.cast<Utf8>().toDartString();
  }

  bool? _captureCompiledIn;

  /// Whether this build includes the `capture` feature (webcam / screen /
  /// clipboard sources).
  ///
  /// Android builds compile capture out (the camera lives in Kotlin/Dart there);
  /// `VqrCapture.open` then throws with a message telling you to push frames
  /// with `VqrReceiver.pushGray` instead.
  bool get captureCompiledIn {
    if (_captureCompiledIn != null) return _captureCompiledIn!;
    clearNativeError(ffi);
    final out = calloc<Size>(1);
    try {
      final ptr = ffi.vqr_capture_list_cameras(out);
      if (ptr != nullptr) {
        takeBytes(ffi, ptr, out.value);
        return _captureCompiledIn = true;
      }
      final err = lastNativeError(ffi) ?? '';
      return _captureCompiledIn =
          !err.contains('not compiled into this build');
    } finally {
      calloc.free(out);
      clearNativeError(ffi);
    }
  }

  /// Encode [data] straight to a looping animated GIF, in one call.
  ///
  /// Equivalent to building a `VqrSender` and calling `gifBytes()`.
  ///
  /// Throws [VqrException] when the payload is empty or the encoder fails.
  static Uint8List encodeGif(
    List<int> data, {
    EncodeConfig config = EncodeConfig.defaults,
    VqrLib? lib,
  }) {
    final native = (lib ?? instance).ffi;
    final bytes = Uint8List.fromList(data);
    if (bytes.isEmpty) {
      throw const VqrException('Cannot encode an empty payload.',
          operation: 'VqrLib.encodeGif');
    }
    final gif = withEncodeConfigStruct((cfg) {
      config.applyTo(cfg);
      return withNativeBytes(bytes, (ptr) => callOutLen(
            native,
            (outLen) => native.vqr_encode_gif(ptr, bytes.length, cfg, outLen),
          ));
    });
    if (gif == null) {
      throw VqrException('vqr_encode_gif returned no data.',
          nativeMessage: lastNativeError(native),
          operation: 'VqrLib.encodeGif');
    }
    return gif;
  }

  /// Decode every frame of the GIF / still image at [path] and return the
  /// reassembled payload.
  ///
  /// [scheme] must match the scheme the file was encoded with.
  ///
  /// Throws [VqrException] when the file cannot be read or contains no complete
  /// transfer.
  static Uint8List decodeGifFile(
    String path, {
    Scheme scheme = Scheme.fast,
    VqrLib? lib,
  }) {
    final native = (lib ?? instance).ffi;
    final payload = withNativeString(path, (cPath) {
      final out = calloc<Size>(1);
      try {
        return takeBytes(
            native,
            native.vqr_decode_gif_file(cPath.cast<Char>(), scheme.code, out),
            out.value);
      } finally {
        calloc.free(out);
      }
    });
    if (payload == null) {
      throw VqrException('No complete transfer found in "$path".',
          nativeMessage: lastNativeError(native),
          operation: 'VqrLib.decodeGifFile');
    }
    return payload;
  }

  @override
  String toString() => 'VqrLib(version: $version, library: ${libraryPath ?? "?"})';
}

// ---------------------------------------------------------------------------
// Resolver
// ---------------------------------------------------------------------------

class _Loaded {
  _Loaded(this.library, this.path);
  final DynamicLibrary library;
  final String? path;
}

_Loaded _load(String? explicitPath) {
  final attempted = <String>[];

  final fromEnv = Platform.environment['VQRLIB_LIBRARY'];
  final explicit = explicitPath ?? fromEnv;
  if (explicit != null && explicit.isNotEmpty) {
    attempted.add(explicit);
    try {
      return _Loaded(DynamicLibrary.open(explicit), explicit);
    } on Object catch (e) {
      throw VqrLibraryNotFoundException(
          attempted, 'Explicit path could not be opened ($e).');
    }
  }

  if (Platform.isAndroid) {
    attempted.add("DynamicLibrary.open('libvqrlib_ffi.so') (APK jniLibs)");
    try {
      return _Loaded(DynamicLibrary.open('libvqrlib_ffi.so'),
          'libvqrlib_ffi.so (android jniLibs)');
    } on Object catch (e) {
      throw VqrLibraryNotFoundException(
          attempted, 'Android jniLibs lookup failed ($e).');
    }
  }

  if (Platform.isIOS) {
    attempted.add('DynamicLibrary.process() (statically linked)');
    try {
      return _Loaded(DynamicLibrary.process(), 'process() (iOS static link)');
    } on Object catch (e) {
      throw VqrLibraryNotFoundException(
          attempted, 'DynamicLibrary.process() failed ($e).');
    }
  }

  final fileName = Platform.isWindows
      ? 'vqrlib_ffi.dll'
      : Platform.isMacOS
          ? 'libvqrlib_ffi.dylib'
          : 'libvqrlib_ffi.so';

  for (final dir in _candidateDirs()) {
    final full = _join(dir, fileName);
    attempted.add(full);
    if (File(full).existsSync()) {
      try {
        return _Loaded(DynamicLibrary.open(full), full);
      } on Object catch (_) {
        // Exists but could not be opened (wrong arch, missing dependencies):
        // keep looking, the message will be in `attempted`.
      }
    }
  }

  // Last resort: let the OS search PATH / LD_LIBRARY_PATH.
  attempted.add('$fileName (OS default search)');
  try {
    return _Loaded(DynamicLibrary.open(fileName), fileName);
  } on Object catch (e) {
    throw VqrLibraryNotFoundException(
        attempted, 'No candidate could be opened ($e).');
  }
}

List<String> _candidateDirs() {
  final dirs = <String>[];

  void add(String? d) {
    if (d == null || d.isEmpty) return;
    if (!dirs.contains(d)) dirs.add(d);
  }

  add(Platform.environment['VQRLIB_DIR']);

  // Next to the running executable (packaged apps, `dart compile exe`).
  try {
    add(File(Platform.resolvedExecutable).parent.path);
  } on Object catch (_) {}

  // Next to the entry-point script (works for `dart run` and `dart file.dart`).
  final scriptDir = _scriptDir();
  add(scriptDir);
  if (scriptDir != null) {
    add(_join(scriptDir, '..'));
    add(_join(scriptDir, '../core/target/release'));
    add(_join(scriptDir, '../../core/target/release'));
  }

  // Relative to the current working directory.
  final cwd = Directory.current.path;
  add(cwd);
  add(_join(cwd, 'core/target/release'));
  add(_join(cwd, '../core/target/release'));
  add(_join(cwd, '../../core/target/release'));

  // The development tree this binding was written against.
  add(r'C:/P/200.DEV/vqrlib/core/target/release');

  return dirs;
}

String? _scriptDir() {
  try {
    final script = Platform.script;
    if (script.scheme == 'file' || script.scheme == 'org-dartlang-app') {
      return File(script.toFilePath()).parent.path;
    }
  } on Object catch (_) {
    // `dart run` from a data URI / isolate: no script dir, that is fine.
  }
  return null;
}

String _join(String a, String b) {
  final sep = Platform.pathSeparator;
  final trimmed = a.endsWith('/') || a.endsWith(sep) ? a.substring(0, a.length - 1) : a;
  return '$trimmed$sep$b';
}
