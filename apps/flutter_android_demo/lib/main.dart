// Flutter 3.50 deprecates flutter/material.dart in favour of
// package:material_ui (which the desktop demo already uses). Migrating this
// app's widget layer is a separate change; until then the deprecation is
// silenced per-import so `flutter analyze` stays clean.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vqrlib/vqrlib.dart';

import 'receive_page.dart';
import 'send_page.dart';

void main() {
  // Eagerly resolve the native library (libvqrlib_ffi.so from the APK's
  // jniLibs on Android) so failures surface once, up front.
  WidgetsFlutterBinding.ensureInitialized();
  try {
    final lib = VqrLib.instance;
    debugPrint('vqrlib ${lib.version} @ ${lib.libraryPath} '
        '(capture compiled in: ${lib.captureCompiledIn})');
  } on Object catch (e) {
    // The app still opens; the pages will show the error when used.
    debugPrint('vqrlib failed to load: $e');
  }
  runApp(const VqrDemoApp());
}

class VqrDemoApp extends StatelessWidget {
  const VqrDemoApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'vqrlib demo',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF2E7D32)),
        useMaterial3: true,
      ),
      darkTheme: ThemeData(
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFF66BB6A),
          brightness: Brightness.dark,
        ),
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
  int _tab = 0;

  // Keep both pages alive so a Send session / Receive state survives tab
  // switches (a running camera is only released on app pause, not on tab
  // switch — the receive page handles that itself).
  final List<Widget> _pages = const [SendPage(), ReceivePage()];

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('vqrlib — animated QR transfer'),
        centerTitle: true,
      ),
      body: IndexedStack(index: _tab, children: _pages),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _tab,
        onDestinationSelected: (i) => setState(() => _tab = i),
        destinations: const [
          NavigationDestination(
            icon: Icon(Icons.qr_code_2),
            selectedIcon: Icon(Icons.qr_code_2, color: Colors.green),
            label: 'Send',
          ),
          NavigationDestination(
            icon: Icon(Icons.photo_camera_outlined),
            selectedIcon: Icon(Icons.photo_camera, color: Colors.green),
            label: 'Receive',
          ),
        ],
      ),
    );
  }
}
