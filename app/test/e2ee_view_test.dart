import 'dart:convert';

import 'package:dropdrawer_app/l10n/l10n.dart';
import 'package:dropdrawer_app/models/models.dart';
import 'package:dropdrawer_app/services/api_client.dart';
import 'package:dropdrawer_app/services/e2ee_key_store.dart';
import 'package:dropdrawer_app/services/p2p_ffi.dart';
import 'package:dropdrawer_app/state/drawer_controller.dart';
import 'package:dropdrawer_app/ui/e2ee_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<void> _press(WidgetTester tester, String label) async {
  await tester.tap(find.text(label).last);
  // The busy spinner stays animated until the recovery dialog closes.
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
  await tester.pump();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final bridge = P2pFfiBridge();
  final native = bridge.loadLibrary() && bridge.supportsE2ee;
  testWidgets(
    'enable, approve, rotate and recover without sending the recovery code',
    (tester) async {
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('com.dropdrawer/drawer_window'),
        (call) async => null,
      );
      SharedPreferences.setMockInitialValues({});
      final c = DropDrawerController()
        ..user = UserProfile(id: 'alice', username: 'alice')
        ..deviceId = 'local'
        ..debugApi = ApiClient(
          baseUrl: 'https://drawer.example.test',
          token: 'test',
        );
      addTearDown(c.dispose);
      c.p2p.loadLibrary();
      c.e2ee.store = MemoryE2eeKeyStore();
      final peer = c.e2ee.newDeviceKeys();
      final me = <String, dynamic>{
        'device_id': 'local',
        'device_name': 'Desktop',
      };
      final other = <String, dynamic>{
        'device_id': 'phone',
        'device_name': 'Phone',
        'public_key': peer.publicKey,
      };
      final state = <String, dynamic>{'enabled': false};
      final writes = <String>[];
      final client = MockClient((request) async {
        final path = request.url.path;
        if (request.method == 'GET') {
          if (path == '/api/e2ee/state') {
            return http.Response(jsonEncode(state), 200);
          }
          expect(path, anyOf('/api/e2ee/items', '/api/drawer/items'));
          return http.Response('[]', 200);
        }
        writes.add(request.body);
        final body = jsonDecode(request.body);
        switch (path) {
          case '/api/e2ee/enable':
            me['public_key'] = body['public_key'];
            me['wrapped_account_key'] = body['wrapped_account_key'];
            state.addAll({
              'enabled': true,
              'key_epoch': 1,
              'recovery_wrapped_key': body['recovery_wrapped_key'],
              'devices': [me, other],
            });
          case '/api/e2ee/devices/phone':
            expect(body['key_epoch'], 1);
            other['wrapped_account_key'] = body['wrapped_account_key'];
          case '/api/e2ee/rotate':
            expect(body['devices'].keys, ['local']);
            expect(body['expected_epoch'], 1);
            expect(body['rotation_proof'], isNotEmpty);
            state.addAll({
              'key_epoch': 2,
              'devices': [me],
              'recovery_wrapped_key': body['recovery_wrapped_key'],
            });
            me['wrapped_account_key'] = body['devices']['local'];
          case '/api/e2ee/devices/local':
            expect(body['key_epoch'], 2);
            me['wrapped_account_key'] = body['wrapped_account_key'];
          default:
            fail('unexpected write: $path');
        }
        return http.Response(jsonEncode(state), 200);
      });
      await http.runWithClient(() async {
        Future<void> show() async {
          await tester.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: E2eeView(controller: c, onBack: () {}),
              ),
            ),
          );
          await tester.pumpAndSettle();
        }

        await show();
        await _press(tester, l10n.e2eeTurnOn);
        await _press(tester, l10n.cancel);
        expect(writes, isEmpty);
        await _press(tester, l10n.e2eeTurnOn);
        await _press(tester, l10n.e2eeTurnOn);
        final first = tester
            .widget<SelectableText>(find.byType(SelectableText))
            .data!;
        await _press(tester, l10n.e2eeRecoveryCodeSaved);
        expect(find.text('Phone'), findsOneWidget);
        await _press(tester, l10n.e2eeApprove);
        await _press(tester, l10n.e2eeApprove);
        expect(
          c.e2ee.open(peer, other['wrapped_account_key']),
          c.e2ee.accountKey,
        );
        await _press(tester, l10n.e2eeRotate);
        await _press(tester, 'Phone');
        await _press(tester, l10n.e2eeRotate);
        final next = tester
            .widget<SelectableText>(find.byType(SelectableText))
            .data!;
        expect(next, isNot(first));
        await _press(tester, l10n.e2eeRecoveryCodeSaved);
        final key = c.e2ee.accountKey;
        await tester.pumpWidget(const SizedBox());
        c.e2ee.keys = c.e2ee.keys!.withAccountKey(null);
        me.remove('wrapped_account_key');
        await show();
        expect(find.text(l10n.e2eeLocked), findsOneWidget);
        for (final code in [first, next]) {
          await _press(tester, l10n.e2eeEnterRecovery);
          await tester.enterText(find.byType(TextField), code);
          await _press(tester, l10n.e2eeEnterRecovery);
          expect(c.e2ee.accountKey, code == first ? isNull : equals(key));
        }
        expect(writes, hasLength(4));
        for (final secret in [first, next, key!]) {
          expect(writes.join(), isNot(contains(secret)));
        }
      }, () => client);
    },
    skip: !native,
  );
}
