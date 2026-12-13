/// vqrlib — simple Android receiver / sender.
///
/// Two modes, **Receive first** (the app opens on it — pointing the camera at
/// a sender is the common case):
///  * **Receive** — scan the codes with the camera, then choose **where to
///    save** the received file with the system save dialog (SAF, Android 10+).
///    The original file name proposed by the sender pre-fills the dialog.
///  * **Send** — load a file ("what to load"), optionally brotli-compressed,
///    then flash it as a loop of animated QR codes.
///
/// Works on Android 10 (API 29) up to the latest release.
library;

import 'package:flutter/material.dart';

import 'receive_page.dart';
import 'send_page.dart';

void main() {
  runApp(const VqrSimpleApp());
}

class VqrSimpleApp extends StatelessWidget {
  const VqrSimpleApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'vqrlib simple',
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: Colors.teal),
        useMaterial3: true,
      ),
      home: const HomePage(),
    );
  }
}

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  /// Receive is the default (first) tab.
  int _tab = 0;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('vqrlib — simple transfer')),
      body: IndexedStack(
        index: _tab,
        children: const [ReceivePage(), SendPage()],
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _tab,
        onDestinationSelected: (i) => setState(() => _tab = i),
        destinations: const [
          NavigationDestination(
            icon: Icon(Icons.camera_alt),
            label: 'Receive',
            tooltip: 'Scan and save received data',
          ),
          NavigationDestination(
            icon: Icon(Icons.qr_code_2),
            label: 'Send',
            tooltip: 'Flash data as animated QR codes',
          ),
        ],
      ),
    );
  }
}