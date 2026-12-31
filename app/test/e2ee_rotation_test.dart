import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dropdrawer_app/l10n/l10n.dart';
import 'package:dropdrawer_app/models/models.dart';
import 'package:dropdrawer_app/services/api_client.dart';
import 'package:dropdrawer_app/services/e2ee_key_store.dart';
import 'package:dropdrawer_app/services/p2p_ffi.dart';
import 'package:dropdrawer_app/state/drawer_controller.dart';
import 'package:dropdrawer_app/state/e2ee_session.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Encrypted file names, clipboard texts and account key rotation
/// (docs/E2EE.md, phase 4).
Map<String, dynamic> _item(String id, {Map<String, dynamic>? encryption, String name = 'n', int size = 10}) => {
  'id': id,
  'user_id': 'u1',
  'owner_device_id': 'local',
  'kind': 'file',
  'name': name,
  'size': size,
  'transfer_mode': 'cloud_cached',
  'cloud_ready': true,
  'created_at': '2026-12-13T00:00:00Z',
  'encryption': ?encryption,
};

/// A controller signed in as `u1` on device `local`, holding a fresh
/// account key at [epoch].
Future<DropDrawerController> _signedIn({int epoch = 1}) async {
  SharedPreferences.setMockInitialValues({});
  final controller = DropDrawerController();
  controller.deviceId = 'local';
  controller.user = UserProfile(id: 'u1', username: 'a');
  controller.serverUrl = 'https://drop.example.com/';
  expect(controller.p2p.loadLibrary(), isTrue);
  final e2ee = controller.e2ee..store = MemoryE2eeKeyStore();
  e2ee.state = E2eeState(enabled: true, keyEpoch: epoch);
  e2ee.keys = e2ee.newDeviceKeys().withAccountKey(e2ee.newAccount('u1').accountKey, epoch: epoch);
  controller.debugApi = ApiClient(baseUrl: 'https://drop.example.com', token: 't');
  return controller;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final bridge = P2pFfiBridge();
  final native = bridge.loadLibrary() && bridge.supportsE2ee;
  final skip = native ? false : 'native library not built';

  test('encrypted P2P uses the same challenge response as iOS', () {
    final session = E2eeSession(bridge, MemoryE2eeKeyStore());
    expect(() => session.pullToken('item', 'ak1:challenge'), throwsStateError);
    session.keys = E2eeKeys(secretKey: '', publicKey: '', accountKey: base64Encode(List.filled(32, 0)));
    expect(session.pullToken('item', 'ak1:challenge'), 'P/zSrCrynhjgRsOUityE8rKENxjHMkcGo0gcaCKfuZQ=');
    expect(session.pullToken('item', 'legacy'), 'legacy');
  });

  test('unknown and locked accounts cannot send plaintext', () async {
    final controller = await _signedIn();
    addTearDown(controller.dispose);
    controller.e2ee.reset();
    await expectLater(controller.addTextToDrawer('private'), throwsStateError);
    controller.e2ee.state = const E2eeState(enabled: true, keyEpoch: 1);
    await expectLater(controller.addTextToDrawer('private'), throwsStateError);
  }, skip: skip);

  test('a desktop snapshot restores sending after the first state request failed', () async {
    final controller = DropDrawerController()
      ..user = UserProfile(id: 'u1', username: 'a')
      ..deviceId = 'local'
      ..debugApi = ApiClient(baseUrl: 'https://drop.example.com', token: 't');
    addTearDown(controller.dispose);
    var checks = 0;
    final sent = <String>[];
    final client = MockClient((request) async {
      if (request.url.path == '/api/e2ee/state') {
        if (++checks == 1) throw const SocketException('offline');
        return http.Response('{"enabled":false}', 200);
      }
      expect(request.url.path, '/api/drawer/items');
      sent.add(jsonDecode(request.body)['text_content'] as String);
      return http.Response(jsonEncode({..._item('t1'), 'kind': 'text'}), 200);
    });
    const snapshot = '{"type":"snapshot","payload":{"devices":[],"items":[]}}';
    await http.runWithClient(() async {
      await controller.refreshE2ee();
      await expectLater(controller.addTextToDrawer('offline'), throwsStateError);
      expect(controller.debugClipboardPayload('offline'), isNull);
      expect(controller.debugReceivedClipboard({'text': 'offline'}), isNull);
      controller.debugHandleWsMessage(snapshot);
      controller.debugHandleWsMessage(snapshot);
      await Future<void>.delayed(Duration.zero);
      expect(controller.e2ee.stateKnown, isTrue);
      expect(controller.debugClipboardPayload('online'), {'text': 'online'});
      expect(controller.debugReceivedClipboard({'text': 'online'}), 'online');
      await controller.addTextToDrawer('online');
      controller.debugHandleWsMessage(snapshot);
      await Future<void>.delayed(Duration.zero);
    }, () => client);
    expect(checks, 2);
    expect(sent, ['online']);
  });

  test('a pending personal drop keeps its space and encryption', () async {
    final controller = await _signedIn();
    addTearDown(controller.dispose);
    final dir = await Directory.systemTemp.createTemp('dd-space');
    addTearDown(() => dir.delete(recursive: true));
    final file = await File('${dir.path}/private.txt').writeAsString('private');
    final requests = <http.Request>[];
    final client = MockClient((request) async {
      requests.add(request);
      return http.Response('stopped after checking the target', 409);
    });
    await http.runWithClient(() async {
      final pending = controller.addFilesToDrawer([file.path]);
      controller.teamId = 'other';
      await pending;
    }, () => client);
    expect(requests.single.url.queryParameters['space'], isNot('team:other'));
    expect(jsonDecode(requests.single.body)['encryption'], isNotNull);
  }, skip: skip);

  test('a stale state response cannot restore plaintext after an encryption change', () async {
    final controller = DropDrawerController()
      ..user = UserProfile(id: 'u1', username: 'a')
      ..deviceId = 'local'
      ..debugApi = ApiClient(baseUrl: 'https://drop.example.com', token: 't');
    addTearDown(controller.dispose);
    controller.e2ee.state = const E2eeState();
    final old = Completer<http.Response>();
    var reads = 0;
    final client = MockClient((request) async {
      expect(request.url.path, '/api/e2ee/state');
      if (++reads == 1) return old.future;
      return http.Response('{"enabled":true,"key_epoch":1}', 200);
    });
    await http.runWithClient(() async {
      final earlier = controller.refreshE2ee();
      await Future<void>.delayed(Duration.zero);
      controller.debugHandleWsMessage('{"type":"e2ee_changed"}');
      expect(controller.debugClipboardPayload('waiting'), isNull);
      await Future<void>.delayed(Duration.zero);
      old.complete(http.Response('{"enabled":false}', 200));
      await earlier;
      expect(controller.e2ee.state.enabled, isTrue);
      expect(controller.debugClipboardPayload('locked'), isNull);
      await expectLater(controller.addTextToDrawer('locked'), throwsStateError);
    }, () => client);
    expect(reads, 2);
  });

  test('file names are sealed before upload and opened on arrival', () async {
    final controller = await _signedIn();
    addTearDown(controller.dispose);
    final e2ee = controller.e2ee;
    const channel = MethodChannel('com.dropdrawer/drawer_window');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async => null);
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final dir = await Directory.systemTemp.createTemp('dd-e2ee');
    // Left for the system to clear: the cloud upload started here outlives the test.
    final file = await File('${dir.path}/报告.pdf').writeAsString('secret');

    final sent = <Map<String, dynamic>>[];
    final client = MockClient((req) async {
      if (req.method == 'POST' && req.url.path == '/api/drawer/items') {
        final body = jsonDecode(req.body) as Map<String, dynamic>;
        sent.add(body);
        return http.Response(jsonEncode(_item('f1', encryption: body['encryption'] as Map<String, dynamic>,
            name: body['name'] as String, size: body['size'] as int)), 200);
      }
      return http.Response('not found', 404);
    });
    controller.defaultDropPolicy = 'p2p_only';
    await http.runWithClient(() => controller.addFilesToDrawer([file.path]), () => client);

    final body = sent.single;
    expect(body['name'], 'encrypted', reason: 'the server only sees a placeholder');
    expect(body['mime_type'], isNull);
    expect(jsonEncode(body), isNot(contains('报告')));
    final record = ItemEncryption.fromJson(body['encryption'] as Map<String, dynamic>);
    expect(record.sealedName, isNotNull);
    expect(utf8.decode(e2ee.openBytes(e2ee.contentKeyFor(record), record.sealedName!)), '报告.pdf');
    expect(controller.items.single.name, '报告.pdf');
    expect(controller.items.single.isLocked, isFalse);

    // Another device without the key shows a neutral name, not the placeholder.
    final stored = DrawerItem.fromJson(_item('f1', encryption: record.toJson(), name: 'encrypted'));
    expect(stored.isLocked, isTrue);
    final locked = E2eeSession(bridge, MemoryE2eeKeyStore())
      ..state = const E2eeState(enabled: true, keyEpoch: 1)
      ..keys = e2ee.newDeviceKeys();
    final shown = locked.readable(stored);
    expect(shown.name, l10n.e2eeLockedFileName);
    expect(shown.isLocked, isTrue);
    expect(e2ee.readable(shown).name, '报告.pdf', reason: 'still opens once the key arrives');

    // The link list names untitled links after the opened file.
    ShareLinkInfo link(String name, {bool titled = false, int count = 1}) => ShareLinkInfo.fromJson({
      'code': 'c', 'item_id': 'f1', 'item_name': name, 'item_count': count, 'has_passcode': false,
      'download_count': 0, 'created_at': '2026-12-13T00:00:00Z', 'share_path': '/s/c', 'e2ee_key_id': 'k',
      'titled': titled,
    });
    expect(controller.shareLinkName(link('encrypted')), '报告.pdf');
    expect(controller.shareLinkName(link('encrypted 等 2 项', count: 2)), l10n.e2eeBundleName('报告.pdf', 2));
    expect(controller.shareLinkName(link('encrypted', titled: true)), 'encrypted');
    controller.items = [shown];
    expect(controller.shareLinkName(link('encrypted')), l10n.e2eeLockedFileName);
  }, skip: skip);

  test('clipboard plaintext requires confirmed opt-out or a legacy server', () {
    final controller = DropDrawerController();
    addTearDown(controller.dispose);
    const plain = {'text': 'plain'};
    expect(controller.debugReceivedClipboard(plain), isNull);
    expect(controller.debugClipboardPayload('plain'), isNull);
    controller.e2ee.serverSupports = false;
    expect(controller.debugReceivedClipboard(plain), 'plain');
    expect(controller.debugClipboardPayload('plain'), plain);
  });

  test('with encryption on, clipboard texts travel sealed and only between key holders', () async {
    final controller = await _signedIn();
    addTearDown(controller.dispose);
    final e2ee = controller.e2ee;
    final payload = controller.debugClipboardPayload('一段密码')!;
    expect(payload['sealed'], isTrue);
    expect(payload['text'], isNot(contains('一段密码')));
    expect(controller.debugReceivedClipboard(payload), '一段密码');
    expect(controller.debugReceivedClipboard({'text': 'plain'}), isNull);
    // A device with another key, or none, drops it.
    final keys = e2ee.keys!;
    e2ee.keys = keys.withAccountKey(e2ee.newAccount('u1').accountKey);
    expect(controller.debugReceivedClipboard(payload), isNull);
    e2ee.keys = keys.withAccountKey(null);
    expect(controller.debugReceivedClipboard(payload), isNull);
    expect(controller.debugClipboardPayload('x'), isNull, reason: 'the server would refuse plain text');
    e2ee.keys = keys;
    e2ee.state = const E2eeState();
    expect(controller.debugReceivedClipboard(payload), isNull);
    expect(controller.debugClipboardPayload('x'), {'text': 'x'});
  }, skip: skip);

  test('rotation hands a new key to kept devices and re-wraps every item at once', () async {
    final controller = await _signedIn();
    addTearDown(controller.dispose);
    final e2ee = controller.e2ee;
    final oldKey = e2ee.accountKey!;
    final content = e2ee.newContent(10);
    final kept = E2eeSession(bridge, MemoryE2eeKeyStore())..keys = e2ee.newDeviceKeys();
    final gone = e2ee.newDeviceKeys();
    final waiting = e2ee.newDeviceKeys();
    Map<String, dynamic> device(String id, E2eeKeys keys, {bool sealed = true}) => {
      'device_id': id, 'device_name': id, 'public_key': keys.publicKey, 'key_epoch': 1,
      if (sealed) 'wrapped_account_key': e2ee.seal(keys.publicKey, oldKey),
    };
    final state = {
      'enabled': true, 'key_epoch': 1, 'recovery_wrapped_key': 'r',
      'devices': [device('local', e2ee.keys!), device('kept', kept.keys!), device('gone', gone),
          device('waiting', waiting, sealed: false)],
    };
    Map<String, dynamic>? rotated;
    var conflicts = 1;
    final client = MockClient((req) async {
      switch (req.url.path) {
        case '/api/e2ee/state':
          return http.Response(jsonEncode(state), 200);
        case '/api/e2ee/items':
          return http.Response(jsonEncode([
            {'id': 'f1', 'key_id': content.record.keyId, 'wrapped_key': content.record.wrappedKey},
          ]), 200);
        case '/api/e2ee/rotate':
          // An item came or went meanwhile: the client starts over.
          if (conflicts-- > 0) return http.Response('HTTP 409', 409);
          rotated = jsonDecode(req.body) as Map<String, dynamic>;
          return http.Response(jsonEncode({...state, 'key_epoch': 2}), 200);
        case '/api/drawer/items':
          return http.Response('[]', 200);
      }
      return http.Response('not found', 404);
    });

    final code = await http.runWithClient(() => controller.rotateE2ee({'gone'}), () => client);
    final body = rotated!;
    expect(body['expected_epoch'], 1);
    expect((body['devices'] as Map).keys.toSet(), {'local', 'kept'});
    final newKey = e2ee.accountKey!;
    expect(newKey, isNot(oldKey));
    expect(e2ee.keys!.accountEpoch, 2);
    expect(e2ee.recover('u1', code, body['recovery_wrapped_key'] as String), newKey);
    expect(await e2ee.store.read('https://drop.example.com/', 'u1').then((k) => k!.accountKey), newKey);
    // Every item's content key is the same key, wrapped by the new account key.
    final rewrapped = ItemEncryption(chunkSize: e2eeChunkSize, keyEpoch: 2, keyId: content.record.keyId,
        wrappedKey: (body['items'] as Map)['f1'] as String, plainSize: 10);
    expect(e2ee.contentKeyFor(rewrapped), content.contentKey);
    // The kept device opens its copy and checks it came from the old key.
    final next = kept.open(kept.keys!, (body['devices'] as Map)['kept'] as String);
    expect(next, newKey);
    final proof = body['rotation_proof'] as String;
    expect(kept.rotationIsGenuine(oldKey, next, 2, proof), isTrue);
    expect(kept.rotationIsGenuine(oldKey, kept.newAccount('u1').accountKey, 2, proof), isFalse);
    expect(kept.rotationIsGenuine(oldKey, next, 3, proof), isFalse);
  }, skip: skip);

  test('a device follows a rotation only with a proof from its own key', () async {
    final controller = await _signedIn();
    addTearDown(controller.dispose);
    final e2ee = controller.e2ee;
    final keys = e2ee.keys!;
    final oldKey = keys.accountKey!;
    await e2ee.store.write('https://drop.example.com/', 'u1', keys);
    final newKey = e2ee.newAccount('u1').accountKey;
    final genuine = e2ee.rotationProof(newKey, 2);
    final wrongEpoch = e2ee.rotationProof(newKey, 3);
    final forged = e2ee.newAccount('u1').accountKey;
    final puts = <Map<String, dynamic>>[];

    Future<String?> follow(String key, String proof, {int epoch = 2}) async {
      puts.clear();
      e2ee.keys = keys;
      e2ee.state = const E2eeState(enabled: true, keyEpoch: 1);
      final state = {
        'enabled': true, 'key_epoch': epoch, 'rotation_proof': proof,
        'devices': [{'device_id': 'local', 'device_name': 'l', 'public_key': keys.publicKey,
          'wrapped_account_key': e2ee.seal(keys.publicKey, key), 'key_epoch': epoch}],
      };
      final client = MockClient((req) async => switch (req.url.path) {
        '/api/e2ee/state' => http.Response(jsonEncode(state), 200),
        '/api/drawer/items' => http.Response('[]', 200),
        _ => () {
          puts.add(jsonDecode(req.body) as Map<String, dynamic>);
          return http.Response('{}', 200);
        }(),
      });
      await http.runWithClient(controller.refreshE2ee, () => client);
      return e2ee.keys!.accountKey;
    }

    expect(await follow(newKey, genuine), newKey);
    expect(e2ee.keys!.accountEpoch, 2);
    expect(puts, isEmpty);
    for (final (key, proof, epoch) in [(forged, genuine, 2), (newKey, wrongEpoch, 2), (newKey, genuine, 3)]) {
      expect(await follow(key, proof, epoch: epoch), isNull, reason: '$epoch');
      // A fresh key pair, registered without a key: it waits for approval.
      expect(e2ee.keys!.publicKey, isNot(keys.publicKey));
      expect(puts.single['public_key'], e2ee.keys!.publicKey);
      expect(puts.single.containsKey('wrapped_account_key'), isFalse);
    }
    expect(oldKey, isNot(newKey));
  }, skip: skip);
}
