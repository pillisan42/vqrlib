/// vqr_camera — CameraX camera pipeline with vqrlib Rust decoding inside the
/// native layer. Only decoded wire frames cross to Dart, never raw pixels.
library;

export 'src/controller.dart';
export 'src/models.dart';