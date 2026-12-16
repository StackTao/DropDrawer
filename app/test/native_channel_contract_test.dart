import 'dart:async';

import 'package:dropdrawer_app/services/drawer_window_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

const desktop = MethodChannel('com.dropdrawer/drawer_window');
const mobile = MethodChannel('com.dropdrawer/mobile');

class _Paths extends PathProviderPlatform {
  @override
  Future<String> getApplicationSupportPath() async => 'support';
}

enum _Host { windows, linux, android, ios, macOS }

class _Window extends DrawerWindowService {
  _Window(this.host);
  final _Host host;
  @override
  bool get isWindows => host == _Host.windows;
  @override
  bool get isLinux => host == _Host.linux;
  @override
  bool get isAndroid => host == _Host.android;
  @override
  bool get isIOS => host == _Host.ios;
  @override
  bool get supportsEdgeDrawer =>
      host == _Host.macOS || isWindows || (isLinux && linuxEdgeDrawerSupported);
}

void main() {
  final messenger =
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  final calls = <MethodCall>[];
  final replies = <String, Object?>{};

  Future<void> send(MethodChannel channel, String method, [Object? args]) =>
      messenger.handlePlatformMessage(
        channel.name,
        channel.codec.encodeMethodCall(MethodCall(method, args)),
        null,
      );

  void mock(MethodChannel channel) {
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      final reply = replies[call.method];
      if (reply is Exception) throw reply;
      return reply;
    });
  }

  test(
    'desktop file picker, directory and thumbnail methods use native paths',
    () async {
      mock(desktop);
      final window = _Window(_Host.macOS);
      replies.addAll({
        'pickFiles': ['a', 'b'],
        'pickDirectory': '/folder',
        'openDirectory': true,
        'generateThumbnail': 'AA==',
        'openExternalUrl': true,
      });
      expect(await window.pickFilesNative(), ['a', 'b']);
      expect(await window.pickDirectoryNative(), '/folder');
      expect(await window.openDirectoryNative('/folder'), isTrue);
      expect(calls.last.arguments, {'path': '/folder'});
      expect(await window.generateThumbnailBase64('/image'), 'AA==');
      expect(calls.last.arguments, {'path': '/image'});
      expect(await window.openExternalUrl('https://example.org'), isTrue);
      await window.setShowDockIcon(true);
      expect(calls.last.arguments, {'shown': true});
      await window.setHideInFullscreen(true);
      expect(calls.last.method, 'setHideInFullscreen');
      expect(calls.last.arguments, {'enabled': true});
      expect(window.hideInFullscreen, isTrue);
      await window.quitApp();
      expect(calls.last.method, 'quitApp');
    },
  );

  test(
    'manual paste asks for an image destination and falls back to text only on mobile',
    () async {
      final previous = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _Paths();
      addTearDown(() {
        PathProviderPlatform.instance = previous;
        messenger.setMockMethodCallHandler(SystemChannels.platform, null);
      });
      mock(desktop);
      mock(mobile);
      mock(SystemChannels.platform);
      replies['Clipboard.getData'] = {'text': 'plain'};
      final pc = _Window(_Host.windows);
      final phone = _Window(_Host.android);
      expect(await pc.readClipboardSmart(), {'kind': 'empty'});
      expect(calls.single.method, 'readClipboard');
      expect(
        calls.single.arguments['imagePath'],
        matches(r'clipboard[/\\]Screenshot-\d+\.png$'),
      );
      replies['readClipboard'] = {
        'kind': 'files',
        'paths': ['a'],
      };
      expect(await phone.readClipboardSmart(), replies['readClipboard']);
      expect(calls.last.arguments['imagePath'], endsWith('.png'));
      replies['readClipboard'] = {'kind': 'empty'};
      expect(await phone.readClipboardSmart(), {
        'kind': 'text',
        'text': 'plain',
      });
      replies['Clipboard.getData'] = {'text': ' '};
      expect(await phone.readClipboardSmart(), {'kind': 'empty'});
      final count = calls.length;
      expect(await phone.readClipboardText(), isNull);
      expect(
        calls.length,
        count,
        reason: 'background clipboard sync must never read on phones',
      );
    },
  );

  tearDown(() {
    for (final channel in [desktop, mobile]) {
      channel.setMethodCallHandler(null);
      messenger.setMockMethodCallHandler(channel, null);
    }
    calls.clear();
    replies.clear();
  });

  testWidgets(
    'the runner is acknowledged only for the most recent rendered mode',
    (tester) async {
      mock(desktop);
      final window = _Window(_Host.windows);
      final modes = <String>[];
      window.onStateChanged = () => modes.add(window.drawerMode);
      await send(desktop, 'onDrawerStateChanged', {
        'edgeMode': true,
        'mode': 'drag_pill',
        'dockSide': 'left',
        'backdrop': true,
        'pinned': false,
        'hotkeyEngine': 'system',
        'launchAtLogin': true,
        'hideInFullscreen': true,
      });
      await send(desktop, 'onDrawerStateChanged', {'expanded': false});
      expect(calls, isEmpty);
      await tester.pump();
      expect(modes, ['drag_pill', 'collapsed']);
      expect(window.dockSide, 'left');
      expect(window.hotkeyEngine, 'system');
      expect(window.launchAtLogin, isTrue);
      expect(window.hideInFullscreen, isTrue);
      expect(window.windowsBackdrop, isTrue);
      expect(calls.single.method, 'drawerFrameReady');
      expect(calls.single.arguments, {'mode': 'collapsed'});
    },
  );

  test(
    'desktop sends state changes and suppresses duplicate transfer counts',
    () async {
      mock(desktop);
      final window = _Window(_Host.windows);
      await window.setLoginVisible(false);
      await window.setEdgeDrawerMode(true);
      await window.setPinned(true);
      await window.collapseDrawer();
      expect(window.pinned, isFalse);
      expect(window.expanded, isFalse);
      await window.expandDrawer();
      await window.setDockSide('invalid');
      expect(window.dockSide, 'right');
      await window.setModalOpen(true);
      await window.setMainDrawerActive(true);
      await window.setWindowsBackdrop(false);
      await window.setNativeStrings({'quit': 'Quit'});
      for (final count in [0, 2, 2, -1, 0]) {
        await window.setActiveTransferCount(count);
      }
      expect(calls.map((c) => c.method), [
        'setLoginVisible',
        'setEdgeDrawerMode',
        'setPinned',
        'collapseDrawer',
        'expandDrawer',
        'setDockSide',
        'setModalOpen',
        'setMainDrawerActive',
        'setBackdrop',
        'setNativeStrings',
        'setActiveTransferCount',
        'setActiveTransferCount',
      ]);
      expect(calls[5].arguments, {'side': 'right'});
      expect(calls[8].arguments, {'enabled': false});
      expect(calls.skip(10).map((c) => c.arguments), [
        {'count': 2},
        {'count': 0},
      ]);
    },
  );

  test(
    'a pending drag event does not swallow the final saved position',
    () async {
      mock(desktop);
      final window = _Window(_Host.windows)..drawerMode = 'collapsed';
      final pending = Completer<void>();
      replies['moveDrawerHandle'] = pending.future;
      final move = window.moveDrawerHandle();
      await window.moveDrawerHandle();
      final save = window.moveDrawerHandle(save: true);
      pending.complete();
      await Future.wait([move, save]);
      expect(calls.map((c) => c.arguments), [
        {'save': false},
        {'save': true},
      ]);
      calls.clear();
      await Future.wait([window.showDragGuide(), window.showDragGuide()]);
      expect(calls.single.method, 'showDragGuide');
      calls.clear();
      await window.dragExpandedDrawer(DrawerDragPhase.start);
      await Future.wait([
        window.dragExpandedDrawer(DrawerDragPhase.update),
        window.dragExpandedDrawer(DrawerDragPhase.update),
      ]);
      await window.dragExpandedDrawer(DrawerDragPhase.end);
      expect(calls.map((c) => c.arguments), ['start', 'update', 'end']);
    },
  );

  test(
    'Linux reloads native settings after startup registration fails',
    () async {
      mock(desktop);
      final window = _Window(_Host.linux);
      expect(window.supportsEdgeDrawer, isFalse);
      replies['setLaunchAtLogin'] = false;
      replies['getSystemSettings'] = {
        'launchAtLogin': false,
        'edgeDrawerSupported': true,
        'hotkeyLabel': 'Alt+D',
        'hotkeyEnabled': true,
        'hasGlobalHotkeyPermission': true,
        'hotkeyEngine': 'x11',
        'dockSide': 'left',
        'showDockIcon': true,
        'hideInFullscreen': true,
      };
      expect(await window.setLaunchAtLogin(true), isFalse);
      expect(window.launchAtLogin, isFalse);
      expect(window.supportsEdgeDrawer, isTrue);
      expect(window.hideInFullscreen, isTrue);
      expect(window.hotkeyLabel, 'Alt+D');
      expect(window.hasGlobalHotkeyPermission, isTrue);
      replies['startHotkeyRecording'] = {'recorded': true, 'label': 'Alt+E'};
      expect((await window.recordHotkeyNative())['recorded'], isTrue);
      expect(window.hotkeyLabel, 'Alt+E');
      await window.cancelHotkeyRecording();
      replies['setHotkeyPreset'] = {'ok': true, 'label': 'Ctrl+D'};
      expect(
        await window.setHotkeyPreset(keyCode: 68, modifiers: ['ctrl']),
        isTrue,
      );
      expect(calls.last.arguments, {
        'keyCode': 68,
        'modifiers': ['ctrl'],
      });
      expect(window.hotkeyLabel, 'Ctrl+D');
      await window.setHotkeyEnabled(false);
      expect(window.hotkeyEnabled, isFalse);
    },
  );

  for (final host in [_Host.windows, _Host.linux, _Host.android]) {
    test(
      '$host selects the correct installation channel and fails closed on unknown statuses',
      () async {
        mock(host == _Host.android ? mobile : desktop);
        final window = _Window(host);
        const path = '/path with spaces/包';
        const statuses = {
          'installing': UpdateInstallResult.installing,
          'permission_required': UpdateInstallResult.permissionRequired,
          'signature_mismatch': UpdateInstallResult.signatureMismatch,
          'not_writable': UpdateInstallResult.notWritable,
          'version_too_old': UpdateInstallResult.versionTooOld,
          'unexpected': UpdateInstallResult.unavailable,
          null: UpdateInstallResult.unavailable,
        };
        for (final entry in statuses.entries) {
          replies['installUpdate'] = entry.key;
          expect(await window.installUpdate(path), entry.value);
          expect(calls.last.method, 'installUpdate');
          expect(calls.last.arguments, {'path': path});
        }
        replies['openUpdatePackage'] = 'opened';
        expect(await window.openUpdatePackage(path), host == _Host.linux);
      },
    );
  }

  test('iOS never invokes an installer or an Android-only service', () async {
    mock(mobile);
    final window = _Window(_Host.ios);
    expect(
      await window.installUpdate('/package'),
      UpdateInstallResult.unavailable,
    );
    await window.setLanMulticast(true);
    await window.updateMobileTransferService(active: true);
    expect(await window.configurePush({}), isNull);
    await window.disablePush();
    expect(calls, isEmpty);
  });

  test(
    'mobile startup and live callbacks preserve non-empty shares and pairing links',
    () async {
      mock(mobile);
      final window = _Window(_Host.android);
      const link = 'dropdrawer://pair?id=1';
      const payload = {
        'files': ['', '文 件'],
        'texts': [' ', ' text '],
      };
      final links = <String>[];
      final shares = <Map<String, List<String>>>[];
      window.onPairLink = links.add;
      window.onSharedPayload = (files, texts) =>
          shares.add({'files': files, 'texts': texts});
      await send(mobile, 'onPairLink', link);
      await send(mobile, 'onSharedPayload', payload);
      await send(mobile, 'onSharedPayload', {
        'texts': [' '],
      });
      await send(mobile, 'onSharedPayload', 'malformed');
      expect(links, [link]);
      expect(shares.single, {
        'files': ['文 件'],
        'texts': [' text '],
      });
      replies['consumePendingShares'] = payload;
      replies['consumePairLink'] = link;
      expect(await window.consumePendingShares(), shares.single);
      expect(await window.consumePairLink(), link);
      await window.scanPairCode();
      expect(calls.last.method, 'scanPairCode');
    },
  );

  test(
    'Android forwards only non-empty files and throttles transfer progress',
    () async {
      mock(mobile);
      final window = _Window(_Host.android);
      expect(await window.shareFilesNative([]), isFalse);
      expect(await window.shareTextNative('  '), isFalse);
      expect(await window.openFileNative(''), isFalse);
      expect(await window.saveToGalleryNative(''), isFalse);
      expect(calls, isEmpty);
      replies.addAll({
        'shareFiles': true,
        'shareText': true,
        'openFile': true,
        'saveToGallery': true,
        'openExternalUrl': true,
        'pickMedia': ['', 'picture'],
        'configurePush': 'token',
      });
      expect(await window.pickMediaNative(), ['picture']);
      expect(await window.shareFilesNative(['picture']), isTrue);
      expect(await window.shareTextNative('text'), isTrue);
      expect(await window.openFileNative('picture'), isTrue);
      expect(await window.saveToGalleryNative('picture'), isTrue);
      expect(await window.openExternalUrl('https://example.org/'), isTrue);
      expect(await window.configurePush({'project': 'test'}), 'token');
      await window.disablePush();
      await window.setLanMulticast(true);
      expect(calls.last.arguments, {'enabled': true});
      calls.clear();
      await window.updateMobileTransferService(active: false);
      await window.updateMobileTransferService(
        active: true,
        title: 'File',
        progress: 5,
        max: 8,
      );
      await window.updateMobileTransferService(active: true, progress: 6);
      await window.updateMobileTransferService(active: false);
      await window.updateMobileTransferService(active: false);
      expect(calls.map((c) => c.method), [
        'updateTransferNotification',
        'updateTransferNotification',
      ]);
      expect(calls.first.arguments, {
        'active': true,
        'title': 'File',
        'detail': '',
        'progress': 5,
        'max': 8,
      });
      expect(calls.last.arguments['active'], isFalse);
    },
  );

  test(
    'desktop paste and notification callbacks stay distinct from file handling',
    () async {
      mock(desktop);
      final window = _Window(_Host.windows);
      var pasted = 0;
      final opened = <String>[];
      window.onPasteShortcut = () => pasted++;
      window.onNotificationClicked = opened.add;
      await send(desktop, 'onPasteShortcut');
      await send(desktop, 'onNotificationClicked', 'item');
      await send(desktop, 'onNotificationClicked', 1);
      expect(pasted, 1);
      expect(opened, ['item']);
      await window.showNotification('Title', 'Body');
      expect(calls.single.arguments, {'title': 'Title', 'body': 'Body'});
      replies['readClipboardText'] = PlatformException(code: 'unavailable');
      expect(await window.readClipboardText(), isNull);
      replies['readClipboardText'] = 'public';
      expect(await window.readClipboardText(), 'public');
      messenger.setMockMethodCallHandler(desktop, null);
      expect(await window.readClipboardText(), isNull);
      await window.showNotification('Title', 'Body');
    },
  );
}
