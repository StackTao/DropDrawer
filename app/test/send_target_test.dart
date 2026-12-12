import 'package:dropdrawer_app/l10n/l10n.dart';
import 'package:dropdrawer_app/models/models.dart';
import 'package:dropdrawer_app/services/drawer_window_service.dart';
import 'package:dropdrawer_app/state/drawer_controller.dart';
import 'package:dropdrawer_app/ui/send_target.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Window extends DrawerWindowService {
  @override
  bool get isLinux => false;
  @override
  bool get supportsEdgeDrawer => false;
}

class _Controller extends DropDrawerController {
  final _window = _Window();
  @override
  DrawerWindowService get windowService => _window;
}

DeviceInfo _device(String id, String name, {bool online = true}) => DeviceInfo(
  id: id,
  userId: 'u',
  name: name,
  platform: 'macos',
  directAddrs: const [],
  online: online,
);

_Controller _controller() {
  final c = _Controller()
    ..deviceId = 'mac'
    ..devices = [
      _device('mac', 'Mac'),
      _device('phone', 'Phone'),
      _device('pc', 'PC.local', online: false),
    ];
  return c;
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('items with targets show only on the sender and the chosen devices', () {
    final item = DrawerItem.fromJson({
      'id': 'i',
      'user_id': 'u',
      'owner_device_id': 'mac',
      'name': 'a.txt',
      'created_at': '2026-01-01T00:00:00Z',
      'target_device_ids': ['phone'],
    });
    expect(item.targetDeviceIds, ['phone']);
    expect(item.isForDevice('phone'), isTrue);
    expect(item.isForDevice('mac'), isTrue);
    expect(item.isForDevice('pc'), isFalse);
    final everywhere = DrawerItem.fromJson({
      'id': 'j',
      'user_id': 'u',
      'owner_device_id': 'mac',
      'name': 'b.txt',
      'created_at': '2026-01-01T00:00:00Z',
    });
    expect(everywhere.isForDevice('pc'), isTrue);
  });

  test('only other devices that still exist are used as targets', () {
    final c = _controller();
    addTearDown(c.dispose);
    expect(c.sendableDevices.map((d) => d.id), ['phone', 'pc']);
    c.setSendTargets({'mac', 'pc', 'gone'});
    expect(c.activeSendTargets, ['pc']);
    expect(c.sendTargetNames, ['PC']);
    expect(sendTargetLabel(c), 'PC');
    c.setSendTargets({});
    expect(sendTargetLabel(c), l10n.allDevices);
  });

  testWidgets('the picker chooses devices and the bar sends to all again', (
    tester,
  ) async {
    final c = _controller();
    addTearDown(c.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ListenableBuilder(
            listenable: c,
            builder: (context, _) => Column(
              children: [
                TextButton(
                  onPressed: () => showSendTargetPicker(context, c),
                  child: const Text('pick'),
                ),
                SendTargetBar(controller: c, mobile: false),
              ],
            ),
          ),
        ),
      ),
    );
    expect(find.text(l10n.sendingOnlyTo('Phone')), findsNothing);
    await tester.tap(find.text('pick'));
    await tester.pumpAndSettle();
    expect(
      find.text('Mac'),
      findsNothing,
      reason: 'this device is always included',
    );
    await tester.tap(find.text('Phone'));
    await tester.tap(find.text(l10n.done));
    await tester.pumpAndSettle();
    expect(c.activeSendTargets, ['phone']);
    expect(find.text(l10n.sendingOnlyTo('Phone')), findsOneWidget);

    await tester.tap(find.byTooltip(l10n.sendToAllDevices));
    await tester.pumpAndSettle();
    expect(c.activeSendTargets, isEmpty);
    expect(find.text(l10n.sendingOnlyTo('Phone')), findsNothing);
  });
}
