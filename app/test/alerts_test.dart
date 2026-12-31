import 'dart:convert';

import 'package:dropdrawer_app/l10n/l10n.dart';
import 'package:dropdrawer_app/models/models.dart';
import 'package:dropdrawer_app/services/drawer_window_service.dart';
import 'package:dropdrawer_app/state/drawer_controller.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Window extends DrawerWindowService {
  @override
  bool get isLinux => false;
}

class _Controller extends DropDrawerController {
  final _window = _Window();
  @override
  DrawerWindowService get windowService => _window;
}

DrawerItem _item(String id, String kind, String name) => DrawerItem.fromJson({
  'id': id,
  'user_id': 'u',
  'owner_device_id': 'mac',
  'kind': kind,
  'name': name,
  'created_at': '2026-01-01T00:00:00Z',
});

String _event(String type, Map<String, dynamic> payload) =>
    jsonEncode({'type': type, 'payload': payload});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('downloads of a share are announced by name or count', () {
    final c = _Controller();
    addTearDown(c.dispose);
    c.debugHandleWsMessage(
      _event('share_downloaded', {
        'code': 'abc',
        'name': 'a.pdf',
        'download_count': 2,
      }),
    );
    expect(c.statusBanner, l10n.shareDownloadedNamed('a.pdf', 2));
    c.debugHandleWsMessage(
      _event('share_downloaded', {
        'code': 'abc',
        'name': null,
        'download_count': 3,
      }),
    );
    expect(c.statusBanner, l10n.shareDownloadedCount(3));
  });

  test('deliveries name the item and the receiving device, never the text', () {
    final c = _Controller()
      ..devices = [
        DeviceInfo(
          id: 'phone',
          userId: 'u',
          name: 'Phone.local',
          platform: 'ios',
          directAddrs: const [],
          online: true,
        ),
      ]
      ..items = [
        _item('f', 'file', 'a.pdf'),
        _item('t', 'text', 'secret plan'),
      ];
    addTearDown(c.dispose);
    c.debugHandleWsMessage(
      _event('item_delivered', {
        'item_id': 'f',
        'from_device_id': 'mac',
        'to_device_id': 'phone',
      }),
    );
    expect(c.statusBanner, l10n.itemDeliveredTo('a.pdf', 'Phone'));
    c.debugHandleWsMessage(
      _event('item_delivered', {
        'item_id': 't',
        'from_device_id': 'mac',
        'to_device_id': null,
      }),
    );
    expect(
      c.statusBanner,
      l10n.itemDeliveredTo(l10n.aTextSnippet, l10n.anotherDevice),
    );
    c.statusBanner = null;
    c.debugHandleWsMessage(
      _event('item_delivered', {'item_id': 'gone', 'from_device_id': 'mac'}),
    );
    expect(c.statusBanner, isNull);
  });

  test(
    'clipboard text from another device is written only with sync on',
    () async {
      final written = <String>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
            if (call.method == 'Clipboard.setData') {
              written.add((call.arguments as Map)['text'] as String);
            }
            return null;
          });
      final c = _Controller();
      addTearDown(c.dispose);
      final event = _event('clipboard_changed', {
        'text': 'hello',
        'from_device_id': 'mac',
      });
      c.debugHandleWsMessage(event);
      await Future<void>.delayed(Duration.zero);
      expect(written, isEmpty);

      await c.setClipboardSync(true);
      c.debugHandleWsMessage(event);
      await Future<void>.delayed(Duration.zero);
      expect(written, isEmpty, reason: 'encryption status is still unknown');
      c.e2ee.state = const E2eeState();
      c.debugHandleWsMessage(event);
      await Future<void>.delayed(Duration.zero);
      expect(written, ['hello']);
      expect(c.statusBanner, l10n.clipboardFrom(l10n.anotherDevice));
      await c.setClipboardSync(false);
    },
  );
}
