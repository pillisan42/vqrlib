/// Locating / reporting the native `vqrlib_ffi` library.
///
/// The Dart package resolves the DLL itself (env var `VQRLIB_LIBRARY`, then a
/// list of candidate directories). This file only probes the result so the UI
/// can show what was loaded, and lets the user point at a DLL explicitly.
library;

import 'package:vqrlib/vqrlib.dart';

class NativeStatus {
  const NativeStatus({
    required this.ok,
    this.version,
    this.libraryPath,
    this.captureAvailable = false,
    this.error,
  });

  final bool ok;
  final String? version;
  final String? libraryPath;
  final bool captureAvailable;
  final String? error;

  static const NativeStatus pending = NativeStatus(
    ok: false,
    error: 'Probing native library…',
  );
}

/// Load (or re-load) the native library on the current isolate.
///
/// [path] — explicit DLL path; when `null` the package resolver runs.
Future<NativeStatus> probeNative({String? path}) async {
  try {
    final lib = VqrLib.open(path: path);
    return NativeStatus(
      ok: true,
      version: lib.version,
      libraryPath: lib.libraryPath,
      captureAvailable: lib.captureCompiledIn,
    );
  } on VqrLibraryNotFoundException catch (e) {
    return NativeStatus(
      ok: false,
      error: 'Native library not found. Tried:\n  ${e.attempted.join('\n  ')}',
    );
  } on Object catch (e) {
    return NativeStatus(ok: false, error: e.toString());
  }
}

/// The library path the worker isolates should use (null = let each isolate
/// resolve it on its own).
String? workerLibraryPathOverride;
