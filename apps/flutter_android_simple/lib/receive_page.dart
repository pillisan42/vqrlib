/// Receive mode: scan the animated QR codes with the camera, then let the
/// user choose **where to save** the received data (system save dialog,
/// Storage Access Framework — works on Android 10+ without storage
/// permissions).
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:camera/camera.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:vqrlib/vqrlib.dart';

import 'yplane.dart';

class ReceivePage extends StatefulWidget {
  const ReceivePage({super.key});

  @override
  State<ReceivePage> createState() => _ReceivePageState();
}

class _ReceivePageState extends State<ReceivePage> {
  CameraController? _camera;
  VqrReceiver? _rx;
  bool _scanning = false;
  bool _saving = false;
  String _status = 'Press START SCAN, then point the camera at the sender.';
  Uint8List? _received;
  String _receivedName = 'received.bin';

  /// Simple throttle: at most one decode attempt per ~80 ms.
  DateTime? _lastPushAt;
  int _framesScanned = 0;

  @override
  void dispose() {
    _teardown();
    super.dispose();
  }

  Future<void> _startScan() async {
    setState(() {
      _status = 'Requesting camera permission…';
      _received = null;
    });

    final perm = await Permission.camera.request();
    if (!perm.isGranted && !perm.isLimited) {
      _setStatus('Camera permission denied — cannot scan.');
      return;
    }

    try {
      final cameras = await availableCameras();
      if (cameras.isEmpty) {
        _setStatus('No camera available on this device.');
        return;
      }
      final back = cameras.firstWhere(
        (c) => c.lensDirection == CameraLensDirection.back,
        orElse: () => cameras.first,
      );
      final controller = CameraController(
        back,
        ResolutionPreset.medium, // ~720p; plenty for QR decoding
        enableAudio: false,
      );
      await controller.initialize();
      if (!mounted) {
        await controller.dispose();
        return;
      }

      _rx = VqrReceiver(scheme: Scheme.fast);
      _camera = controller;
      setState(() => _scanning = true);
      _setStatus('Scanning… point the camera at the animated QR codes.');

      await controller.startImageStream(_onFrame);
    } on Object catch (e) {
      _setStatus('Camera failed: $e');
      await _teardown();
    }
  }

  /// Camera callback (UI isolate): keep it cheap — throttle, extract the Y
  /// plane, push into the native receiver.
  void _onFrame(CameraImage image) {
    final rx = _rx;
    if (rx == null || !_scanning || _received != null) return;
    try {
      final now = DateTime.now();
      final last = _lastPushAt;
      if (last != null && now.difference(last).inMilliseconds < 80) return;
      _lastPushAt = now;

      if (image.format.group != ImageFormatGroup.yuv420 ||
          image.planes.isEmpty) {
        return;
      }
      final plane = image.planes.first; // Y (luma)
      final gray = extractYPlane(
        bytes: plane.bytes,
        width: image.width,
        height: image.height,
        rowStride: plane.bytesPerRow,
        pixelStride: plane.bytesPerPixel ?? 1,
      );

      _framesScanned++;
      final result = rx.pushGray(image.width, image.height, gray);
      if (result == PushResult.complete) {
        _onComplete(rx);
      } else if (mounted) {
        setState(() {
          _status =
              'Scanning… ${(rx.progress * 100).toStringAsFixed(0)}% '
              '($_framesScanned frames)';
        });
      }
    } on Object catch (e) {
      _setStatus('Decode error: $e');
    }
  }

  void _onComplete(VqrReceiver rx) {
    final data = rx.takeData();
    if (data == null) {
      _setStatus('Transfer completed but no data was returned.');
      return;
    }
    _teardown();
    setState(() {
      _received = data;
      // Guess a friendly name: text payloads get .txt, everything else .bin.
      final asText = String.fromCharCodes(data.take(64).toList());
      final looksText = data.length < 4096 &&
          data.every((b) => b == 9 || b == 10 || b == 13 || b >= 32);
      _receivedName = looksText && asText.isNotEmpty
          ? 'received.txt'
          : 'received.bin';
      _status =
          'Received ${data.length} bytes. Choose where to save it.';
    });
    // Offer the save dialog straight away; the user picks the location.
    unawaited(_saveDialog());
  }

  Future<void> _saveDialog() async {
    final data = _received;
    if (data == null || _saving) return;
    setState(() => _saving = true);
    try {
      // On Android 10+ this opens the system SAF dialog, so the user picks
      // the location; the plugin writes the bytes there. No storage
      // permission required.
      final path = await FilePicker.platform.saveFile(
        dialogTitle: 'Save received file',
        fileName: _receivedName,
        bytes: data,
      );
      _setStatus(path == null
          ? 'Save cancelled. Press SAVE FILE to try again.'
          : 'Saved to: $path');
    } on Object catch (e) {
      _setStatus('Save failed: $e');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _teardown() async {
    _scanning = false;
    final camera = _camera;
    _camera = null;
    if (camera != null) {
      try {
        await camera.stopImageStream();
      } on Object catch (_) {}
      await camera.dispose();
    }
    _rx?.dispose();
    _rx = null;
  }

  void _setStatus(String s) {
    if (mounted) setState(() => _status = s);
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: FilledButton.icon(
                  onPressed: _scanning ? _teardown : _startScan,
                  icon: Icon(_scanning ? Icons.stop : Icons.play_arrow),
                  label: Text(_scanning ? 'STOP SCAN' : 'START SCAN'),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: _received == null || _saving ? null : _saveDialog,
                  icon: const Icon(Icons.save_alt),
                  label: const Text('SAVE FILE…'),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Expanded(
            child: Center(
              child: _scanning && _camera != null && _camera!.value.isInitialized
                  ? ClipRRect(
                      borderRadius: BorderRadius.circular(12),
                      child: AspectRatio(
                        aspectRatio: 3 / 4,
                        child: CameraPreview(_camera!),
                      ),
                    )
                  : Text(
                      _status,
                      textAlign: TextAlign.center,
                      style: const TextStyle(color: Colors.grey),
                    ),
            ),
          ),
          if (_scanning)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(_status,
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.bodySmall),
            ),
          if (!_scanning && _received != null)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(_status,
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.bodySmall),
            ),
        ],
      ),
    );
  }
}