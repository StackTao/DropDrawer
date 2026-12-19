import 'dart:io';

import 'package:dropdrawer_app/services/app_update_service.dart';
import 'package:dropdrawer_app/services/drawer_window_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

/// A Linux desktop without X11: the native runner answers the desktop
/// channel, but there is no edge drawer.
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
    final counts = <int>[];
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      if (call.method == 'setActiveTransferCount') counts.add(call.arguments['count'] as int);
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

    // Global shortcuts can use the portal even without an edge drawer.
    await window.setHotkeyEnabled(false);
    await window.setShowDockIcon(true);
    await window.setActiveTransferCount(2);
    await window.setActiveTransferCount(0);
    await window.expandDrawer();
    await window.setWindowsBackdrop(false);

    expect(counts, [2, 0]);
    expect(calls, [
      'revealInFinder',
      'copyFileToClipboard',
      'copyFilesToClipboard',
      'getSystemSettings',
      'setLaunchAtLogin',
      'setHotkeyEnabled',
      'setActiveTransferCount',
      'setActiveTransferCount',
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

  group('Linux updates', () {
    tearDown(() => LinuxInstall.debugOverride = null);

    test('installer cleanup uses the per-user cache on Linux', () async {
      final root = await Directory.systemTemp.createTemp('dropdrawer-update-test');
      final paths = _UpdatePaths(root.path);
      final original = PathProviderPlatform.instance;
      PathProviderPlatform.instance = paths;
      final service = AppUpdateService();
      addTearDown(() async {
        service.close();
        PathProviderPlatform.instance = original;
        await root.delete(recursive: true);
      });
      final shared = Directory('${paths.temp}/${AppUpdateService.cacheFolder}');
      final owned = Directory('${paths.cache}/${AppUpdateService.cacheFolder}');
      await shared.create(recursive: true);
      await owned.create(recursive: true);
      await service.clearDownloads();
      expect(await shared.exists(), Platform.isLinux);
      expect(await owned.exists(), !Platform.isLinux);
    });

    test('an AppImage updates from the AppImage asset', () {
      expect(
        LinuxInstall.detect(
          environment: {'APPIMAGE': '/home/a/Apps/DropDrawer.AppImage', 'HOME': '/home/a'},
          executable: '/tmp/.mount_DropDr/usr/lib/dropdrawer/dropdrawer',
        ),
        LinuxInstall.appImage,
      );
      LinuxInstall.debugOverride = LinuxInstall.appImage;
      expect(UpdatePlatform.linuxX64.assetNames, ['DropDrawer-Linux-x64.AppImage']);
      expect(UpdatePlatform.linuxArm64.assetNames, ['DropDrawer-Linux-arm64.AppImage']);
      expect(UpdatePlatform.linuxX64.isDesktop, isTrue);
    });

    test('a folder install in the home folder updates from the tarball', () async {
      final home = await Directory.systemTemp.createTemp('dd_home');
      addTearDown(() => home.delete(recursive: true));
      final app = Directory('${home.path}/.local/lib/dropdrawer');
      await Directory('${app.path}/data').create(recursive: true);
      await File('${app.path}/data/icudtl.dat').writeAsString('icu');
      expect(
        LinuxInstall.detect(
          environment: {'HOME': home.path},
          executable: '${app.path}/dropdrawer',
        ),
        LinuxInstall.bundle,
      );
      // Not a Flutter bundle, or outside the home folder: no in-app update.
      expect(
        LinuxInstall.detect(
          environment: {'HOME': home.path},
          executable: '${home.path}/elsewhere/dropdrawer',
        ),
        LinuxInstall.none,
      );
      expect(
        LinuxInstall.detect(
          environment: {'HOME': home.path},
          executable: '/opt/dropdrawer/dropdrawer',
        ),
        LinuxInstall.none,
      );
      LinuxInstall.debugOverride = LinuxInstall.bundle;
      expect(UpdatePlatform.linuxX64.assetNames, ['DropDrawer-Linux-x64.tar.gz']);
      LinuxInstall.debugOverride = LinuxInstall.none;
      expect(UpdatePlatform.linuxX64.assetNames, isEmpty);
    });

    test('Linux sends installUpdate and the manual fallback to the runner', () async {
      final calls = <String>[];
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        return call.method == 'installUpdate' ? 'installing' : 'opened';
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final window = _LinuxWindow();
      expect(await window.installUpdate('/tmp/DropDrawer-Linux-x64.AppImage'),
          UpdateInstallResult.installing);
      expect(await window.openUpdatePackage('/tmp/DropDrawer-Linux-x64.AppImage'), isTrue);
      expect(calls, ['installUpdate', 'openUpdatePackage']);
    });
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

class _UpdatePaths extends PathProviderPlatform {
  final String root;
  _UpdatePaths(this.root);

  String get temp => '$root/shared-tmp';
  String get cache => '$root/user-cache';

  @override
  Future<String?> getTemporaryPath() async => temp;
  @override
  Future<String?> getApplicationCachePath() async => cache;
}
