/// Error types thrown by the `vqrlib` Dart bindings.
library;

/// Base class for every error raised by the vqrlib bindings.
///
/// A `VqrException` always carries a human-readable [message]. When the error
/// originated inside the native library, [nativeMessage] holds the string returned
/// by `vqr_last_error()` on the calling thread (the raw Rust error / panic text).
class VqrException implements Exception {
  /// Creates a binding-level error.
  ///
  /// [message] is the Dart-side description; [nativeMessage] is the message
  /// reported by the native library, if any.
  const VqrException(this.message, {this.nativeMessage, this.operation});

  /// Human-readable description of what went wrong.
  final String message;

  /// The message reported by `vqr_last_error()`, or `null` when the error was
  /// raised purely on the Dart side.
  final String? nativeMessage;

  /// Name of the failing operation (e.g. `'VqrSender.new'`), when known.
  final String? operation;

  @override
  String toString() {
    final buf = StringBuffer('VqrException');
    if (operation != null) buf.write('[$operation]');
    buf.write(': $message');
    if (nativeMessage != null) buf.write(' (native: $nativeMessage)');
    return buf.toString();
  }
}

/// Thrown when a disposed object (sender / receiver / capture) is used.
///
/// Every handle-owning class checks its handle before crossing the FFI boundary,
/// so a disposed object can never cause a use-after-free / segfault — it throws
/// this instead.
class VqrDisposedException extends VqrException {
  /// Creates a disposed-object error for [typeName].
  const VqrDisposedException(String typeName, [String? operation])
      : super(
          '$typeName has already been disposed; create a new instance to continue.',
          operation: operation,
        );
}

/// Thrown when the native library cannot be located or loaded.
///
/// [attempted] lists every path / strategy that was tried, in order.
class VqrLibraryNotFoundException extends VqrException {
  /// Creates a library-resolution error.
  VqrLibraryNotFoundException(this.attempted, String detail)
      : super(
          'Could not load the vqrlib native library. $detail '
          'Tried: ${attempted.join(', ')}',
          operation: 'VqrLib.open',
        );

  /// Every path / lookup strategy that was attempted, in order.
  final List<String> attempted;
}
