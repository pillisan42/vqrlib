/// Shared test helpers: locate the built native library and provide fixtures.
library;

import 'dart:io';

import 'package:vqrlib/vqrlib.dart';

/// Absolute path of the built Rust cdylib used by the tests.
///
/// Honours `VQRLIB_LIBRARY`; otherwise looks for the workspace build output
/// relative to the package root (`../../core/target/release`).
String findNativeLibrary() {
  final fromEnv = Platform.environment['VQRLIB_LIBRARY'];
  if (fromEnv != null && fromEnv.isNotEmpty) return fromEnv;

  final name = Platform.isWindows
      ? 'vqrlib_ffi.dll'
      : Platform.isMacOS
          ? 'libvqrlib_ffi.dylib'
          : 'libvqrlib_ffi.so';

  // Paths are resolved relative to this file (…/dart/vqrlib/test/helpers.dart),
  // so they work in any checkout location.
  final here = File.fromUri(Platform.script).parent.path;
  final candidates = <String>[
    '../../core/target/release/$name',
    '../../../core/target/release/$name',
    'core/target/release/$name',
    '$here/../../../core/target/release/$name',
  ];
  for (final c in candidates) {
    if (File(c).existsSync()) return File(c).absolute.path;
  }
  throw StateError(
      'Native library not found. Build it (see doc/BUILD.md) or set '
      'VQRLIB_LIBRARY. Tried: ${candidates.join(", ")}');
}

/// Loads the native library once for the whole test isolate and returns it.
VqrLib? _lib;
VqrLib loadLib() => _lib ??= VqrLib.open(path: findNativeLibrary());

/// A temp directory that is removed at the end of the test run.
Directory tempDir(String tag) {
  final d = Directory.systemTemp.createTempSync('vqrlib_test_$tag');
  return d;
}

/// Deterministic pseudo-random payload of [length] bytes (same every run).
List<int> pseudoPayload(int length, [int seed = 0x5eed]) {
  var x = seed;
  return List<int>.generate(length, (i) {
    x = (x * 1103515245 + 12345) & 0x7FFFFFFF;
    return (x >> ((i % 3) * 8)) & 0xFF;
  });
}
