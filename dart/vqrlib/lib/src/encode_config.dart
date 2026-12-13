/// Enums and the encode configuration object for vqrlib.
library;

import 'dart:ffi';

import 'generated/vqr_bindings.g.dart';

/// Wire scheme — determines the fountain-code flavour and who can decode it.
enum Scheme {
  /// RaptorQ (RFC 6330). Any `k` distinct frames reconstruct the payload; the
  /// highest throughput and the most loss-tolerant option.
  fast(0, 'fast'),

  /// Byte-for-byte compatible with `github.com/divan/txqr` (Go implementation).
  /// Use this to interoperate with existing txqr senders/receivers.
  compat(1, 'compat');

  const Scheme(this.code, this.wireName);

  /// The `int32` value passed across the C ABI.
  final int code;

  /// The name reported by `vqr_scheme_name()`.
  final String wireName;

  /// Maps a C ABI code back to a [Scheme]; unknown codes become [Scheme.fast].
  static Scheme fromCode(int code) => Scheme.values.firstWhere(
        (s) => s.code == code,
        orElse: () => Scheme.fast,
      );
}

/// QR error-correction level (higher = more redundant = more damage tolerant,
/// fewer payload bytes per frame).
enum EcLevel {
  /// ~7% recovery.
  low(0, 'L'),

  /// ~15% recovery — the library default.
  medium(1, 'M'),

  /// ~25% recovery.
  high(2, 'Q'),

  /// ~30% recovery.
  highest(3, 'H');

  const EcLevel(this.code, this.label);

  /// The `int32` value passed across the C ABI.
  final int code;

  /// The QR spec label ("L", "M", "Q", "H").
  final String label;

  /// Maps a C ABI code back to an [EcLevel]; unknown codes become
  /// [EcLevel.medium].
  static EcLevel fromCode(int code) => EcLevel.values.firstWhere(
        (e) => e.code == code,
        orElse: () => EcLevel.medium,
      );
}

/// QR encoder backend — which native encoder produces the QR matrices.
///
/// Both backends emit identical wire-format frames; the choice only affects
/// how fast [VqrSender] encoding runs (and, with [QrBackend.fast], how dense
/// the codes may become).
enum QrBackend {
  /// The battle-tested `qrcode` crate (~1 ms/frame). The default.
  robust(0, 'robust'),

  /// `fast_qr`: ~12-16x faster matrix generation, verified with rqrr
  /// round-trips. Same version selection; only the mask choice may differ.
  fast(1, 'fast');

  const QrBackend(this.code, this.wireName);

  /// The `int32` value passed across the C ABI.
  final int code;

  /// The name reported on the wire.
  final String wireName;

  /// Maps a C ABI code back to a [QrBackend]; unknown codes become
  /// [QrBackend.robust].
  static QrBackend fromCode(int code) => QrBackend.values.firstWhere(
        (b) => b.code == code,
        orElse: () => QrBackend.robust,
      );
}

/// Outcome of a `vqr_receiver_push_*` call.
enum PushResult {
  /// Nothing usable in this input (no QR code found, or a foreign QR code).
  skipped(0),

  /// A vqrlib frame was ingested; the transfer is still incomplete.
  accepted(1),

  /// A vqrlib frame was ingested and it completed the transfer.
  complete(2),

  /// The native call failed; see `VqrReceiver.lastError` and `VqrException`.
  error(-1);

  const PushResult(this.code);

  /// The `int32` code returned by the C ABI.
  final int code;

  /// Maps a C ABI code to a [PushResult]; unknown codes become
  /// [PushResult.skipped].
  static PushResult fromCode(int code) => PushResult.values.firstWhere(
        (r) => r.code == code,
        orElse: () => PushResult.skipped,
      );

  /// `true` when the push made progress ([accepted] or [complete]).
  bool get ingested => this == accepted || this == complete;
}

/// Frame source kinds for `VqrCapture.open`.
enum CaptureKind {
  /// A webcam / V4L2 / DirectShow device. `arg` = device index as a decimal
  /// string, or `null` for the default device.
  webcam(0),

  /// A screen / monitor grab. `arg` = monitor index as a decimal string, or
  /// `null` for the primary monitor.
  screen(1),

  /// The system clipboard (image or text rendered to an image). `arg` ignored.
  clipboard(2),

  /// A GIF / still image / directory of images. `arg` = the path.
  file(3);

  const CaptureKind(this.code);

  /// The `int32` value passed across the C ABI.
  final int code;

  /// Maps a C ABI code to a [CaptureKind].
  static CaptureKind fromCode(int code) => CaptureKind.values.firstWhere(
        (k) => k.code == code,
        orElse: () => throw ArgumentError.value(code, 'code', 'unknown capture kind'),
      );
}

/// Sender / encode configuration.
///
/// Every field is optional. A `null` field means *"use the library default"*; the
/// binding translates that into the sentinel value the C ABI expects, so you
/// never have to know what the sentinels are.
///
/// Library defaults (from `vqrlib.h`):
///
/// | field        | default | sentinel that selects it |
/// |--------------|---------|------------------------|
/// | [scheme]     | fast    | `0`                    |
/// | [chunkLen]   | 100     | `<= 0`                 |
/// | [redundancy] | 0.5     | `< 0`                  |
/// | [compressed] | on      | `-1`                   |
/// | [ecLevel]    | M       | `< 0`                  |
/// | [scale]      | 6       | `<= 0`                 |
/// | [quietZone]  | 4       | `< 0`                  |
/// | [fps]        | 12      | `<= 0`                 |
/// | [qrBackend]  | robust  | `< 0`                  |
///
/// ```dart
/// final cfg = EncodeConfig(
///   chunkLen: 80,
///   scheme: Scheme.fast,
///   redundancy: 1.0,
///   fps: 12,
/// );
/// ```
class EncodeConfig {
  /// Builds an encode configuration.
  ///
  /// Leave any parameter `null` to take the library default.
  const EncodeConfig({
    this.scheme,
    this.chunkLen,
    this.redundancy,
    this.compressed,
    this.brotli,
    this.filename,
    this.ecLevel,
    this.scale,
    this.quietZone,
    this.fps,
    this.qrBackend,
  });

  /// All-library-defaults configuration.
  static const EncodeConfig defaults = EncodeConfig();

  /// Wire scheme. `null` → [Scheme.fast].
  final Scheme? scheme;

  /// Payload bytes carried per QR frame. `null`/`<= 0` → 100.
  final int? chunkLen;

  /// Extra repair frames per source frame (Fast scheme only).
  /// `null`/`< 0` → 0.5. `0` disables repair frames entirely.
  final double? redundancy;

  /// Whether to deflate-compress the payload before chunking.
  /// `null` → library default (on).
  final bool? compressed;

  /// Whether to brotli-compress the payload before chunking. The receiver
  /// auto-detects this (it travels in a small envelope), so it needs no
  /// matching setting. Skipped automatically when brotli cannot shrink the
  /// data. `null` → off.
  final bool? brotli;

  /// Filename to suggest to the receiver when it saves the payload (e.g. the
  /// file being sent). The receiver exposes it via [VqrReceiver.filename].
  /// `null` → none.
  final String? filename;

  /// QR error-correction level. `null` → [EcLevel.medium].
  final EcLevel? ecLevel;

  /// Pixels per QR module in rendered frames. `null`/`<= 0` → 6.
  final int? scale;

  /// Quiet-zone (white border) in modules. `null`/`< 0` → 4.
  final int? quietZone;

  /// Animation frame rate. `null`/`<= 0` → 12.
  final int? fps;

  /// Which native QR encoder produces the matrices. `null` →
  /// [QrBackend.robust]. [QrBackend.fast] is ~12-16x faster to encode; the
  /// wire format is identical either way.
  final QrBackend? qrBackend;

  /// Returns a copy with the given fields replaced.
  EncodeConfig copyWith({
    Scheme? scheme,
    int? chunkLen,
    double? redundancy,
    bool? compressed,
    bool? brotli,
    String? filename,
    EcLevel? ecLevel,
    int? scale,
    int? quietZone,
    int? fps,
    QrBackend? qrBackend,
  }) =>
      EncodeConfig(
        scheme: scheme ?? this.scheme,
        chunkLen: chunkLen ?? this.chunkLen,
        redundancy: redundancy ?? this.redundancy,
        compressed: compressed ?? this.compressed,
        brotli: brotli ?? this.brotli,
        filename: filename ?? this.filename,
        ecLevel: ecLevel ?? this.ecLevel,
        scale: scale ?? this.scale,
        quietZone: quietZone ?? this.quietZone,
        fps: fps ?? this.fps,
        qrBackend: qrBackend ?? this.qrBackend,
      );

  /// Writes this configuration into the C struct [cfg].
  ///
  /// `null` fields are translated to the documented sentinels. [cfg] must point
  /// at writable native memory of the right size (see
  /// `withEncodeConfigStruct`).
  ///
  /// [filenamePtr]/[filenameLen] describe the suggested filename; the bytes
  /// must stay alive until the consuming FFI call returns (see
  /// `withEncodeConfig`, which manages them).
  void applyTo(
    Pointer<VqrEncodeConfig> cfg, {
    Pointer<Uint8>? filenamePtr,
    int filenameLen = 0,
  }) {
    cfg.ref.scheme = scheme?.code ?? 0; // 0 == VQR_SCHEME_FAST
    cfg.ref.chunk_len = chunkLen ?? 0; // <= 0 -> library default
    cfg.ref.redundancy = redundancy ?? -1.0; // < 0 -> library default
    cfg.ref.compressed = switch (compressed) {
      null => -1,
      true => 1,
      false => 0,
    };
    cfg.ref.brotli = brotli == true ? 1 : 0;
    cfg.ref.filename =
        (filenameLen > 0 && filenamePtr != null) ? filenamePtr : nullptr;
    cfg.ref.filename_len = filenameLen > 0 ? filenameLen : 0;
    cfg.ref.ec_level = ecLevel?.code ?? -1; // < 0 -> library default (M)
    cfg.ref.scale = scale ?? 0; // <= 0 -> library default
    cfg.ref.quiet_zone = quietZone ?? -1; // < 0 -> library default
    cfg.ref.fps = fps ?? 0; // <= 0 -> library default
    cfg.ref.qr_backend = qrBackend?.code ?? -1; // < 0 -> library default (robust)
  }

  /// Converts a filled-in native [VqrEncodeConfig] (e.g. the one produced by
  /// `vqr_encode_config_default`) into a Dart [EncodeConfig].
  static EncodeConfig fromNativeStruct(VqrEncodeConfig cfg) => EncodeConfig(
        scheme: Scheme.fromCode(cfg.scheme),
        chunkLen: cfg.chunk_len,
        redundancy: cfg.redundancy,
        compressed: cfg.compressed != 0,
        ecLevel: EcLevel.fromCode(cfg.ec_level),
        scale: cfg.scale,
        quietZone: cfg.quiet_zone,
        fps: cfg.fps,
        qrBackend: QrBackend.fromCode(cfg.qr_backend),
      );

  @override
  String toString() => 'EncodeConfig(scheme: ${scheme ?? "default"}, '
      'chunkLen: ${chunkLen ?? "default"}, '
      'redundancy: ${redundancy ?? "default"}, '
      'compressed: ${compressed ?? "default"}, '
      'brotli: ${brotli ?? false}, '
      'filename: ${filename ?? "none"}, '
      'ecLevel: ${ecLevel ?? "default"}, scale: ${scale ?? "default"}, '
      'quietZone: ${quietZone ?? "default"}, fps: ${fps ?? "default"}, '
      'qrBackend: ${qrBackend ?? "default"})';
}
