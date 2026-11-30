import 'package:dropdrawer_app/services/drawer_window_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// A Linux desktop: the native runner answers the desktop channel, but there
/// is no edge drawer, global hotkey or dock icon yet.
class _LinuxWindow extends DrawerWindowService {
  @override
  bool get isLinux => true;
  @override
  bool get isWindows => false;
  @override
  bool get isIOS => false;
  @override
  bool get isAndroid => false;
  @override
  bool get supportsEdgeDrawer => false;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.dropdrawer/drawer_window');

  test('Linux uses Ctrl shortcuts and the desktop channel, but no edge drawer calls', () async {
    final calls = <String>[];
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      return switch (call.method) {
        'copyFilesToClipboard' || 'copyFileToClipboard' || 'setLaunchAtLogin' => true,
        'getSystemSettings' => {'launchAtLogin': true},
        _ => null,
      };
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    final window = _LinuxWindow();
    expect(window.hasDesktopChannel, isTrue);
    expect(window.usesControlKey, isTrue);
    expect(window.pasteShortcutLabel, 'Ctrl+V');

    await window.revealInFinder('/tmp/report.pdf');
    expect(await window.copyFileToClipboard('/tmp/report.pdf'), isTrue);
    expect(await window.copyFilesToClipboard(['/tmp/a', '/tmp/b']), isTrue);
    await window.refreshSystemSettings();
    expect(window.launchAtLogin, isTrue);
    expect(await window.setLaunchAtLogin(false), isTrue);
    expect(window.launchAtLogin, isFalse);

    // Edge drawer, hotkey and dock calls stay macOS / Windows only.
    await window.setHotkeyEnabled(false);
    await window.setShowDockIcon(true);
    await window.expandDrawer();
    await window.setWindowsBackdrop(false);

    expect(calls, [
      'revealInFinder',
      'copyFileToClipboard',
      'copyFilesToClipboard',
      'getSystemSettings',
      'setLaunchAtLogin',
    ]);
  });

  test('Linux turns on the edge drawer when the runner reports X11', () async {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      return call.method == 'getSystemSettings'
          ? {'edgeDrawerSupported': true, 'hotkeyEngine': 'xgrabkey', 'hasGlobalHotkeyPermission': true}
          : null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    final window = _LinuxX11Window();
    expect(window.linuxEdgeDrawerSupported, isFalse);
    await window.refreshSystemSettings();
    expect(window.linuxEdgeDrawerSupported, isTrue);
    expect(window.supportsEdgeDrawer, isTrue);
    expect(window.isWindowsLike, isTrue);
    expect(window.hotkeyEngine, 'xgrabkey');
  });

  test('macOS keeps the Command shortcut label', () {
    final mac = _MacWindow();
    expect(mac.usesControlKey, isFalse);
    expect(mac.pasteShortcutLabel, '⌘V');
  });
}

/// Linux whose edge drawer support comes from the runner, as in the app.
class _LinuxX11Window extends DrawerWindowService {
  @override
  bool get isLinux => true;
  @override
  bool get isWindows => false;
  @override
  bool get isIOS => false;
  @override
  bool get isAndroid => false;
}

class _MacWindow extends DrawerWindowService {
  @override
  bool get isLinux => false;
  @override
  bool get isWindows => false;
  @override
  bool get isIOS => false;
  @override
  bool get isAndroid => false;
  @override
  bool get supportsEdgeDrawer => true;
}
