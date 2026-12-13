import 'dart:convert';

import 'package:dropdrawer_app/models/models.dart';
import 'package:dropdrawer_app/services/api_client.dart';
import 'package:dropdrawer_app/services/e2ee_key_store.dart';
import 'package:dropdrawer_app/services/p2p_ffi.dart';
import 'package:dropdrawer_app/state/drawer_controller.dart';
import 'package:dropdrawer_app/state/e2ee_session.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

Map<String, dynamic> _itemJson({Map<String, dynamic>? encryption, String? text, String? thumb, int size = 10}) => {
  'id': 'i1',
  'user_id': 'u1',
  'owner_device_id': 'd1',
  'kind': text != null ? 'text' : 'file',
  'name': 'n',
  'size': size,
  'text_content': text,
  'thumbnail_base64': thumb,
  'transfer_mode': 'cloud_cached',
  'cloud_ready': true,
  'created_at': '2026-12-13T00:00:00Z',
  'encryption': ?encryption,
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final bridge = P2pFfiBridge();
  final native = bridge.loadLibrary() && bridge.supportsE2ee;

  test('encrypted items show the plaintext size and hide sealed content', () {
    final record = {
      'scheme': 'dde1', 'chunk_size': 1048576, 'key_epoch': 1, 'wrapped_key': 'w', 'key_id': 'k', 'plain_size': 5,
    };
    final item = DrawerItem.fromJson(_itemJson(encryption: record, text: 'REREMQ==', size: 38));
    expect(item.size, 5);
    expect(item.storedSize, 38);
    expect(item.textContent, isNull);
    expect(item.sealedText, 'REREMQ==');
    expect(item.isLocked, isTrue);
    expect(item.encryption!.toJson(), record);

    final plain = DrawerItem.fromJson(_itemJson(text: 'hello', size: 5));
    expect(plain.textContent, 'hello');
    expect(plain.storedSize, 5);
    expect(plain.isLocked, isFalse);
  });

  test('new items send their encryption record; pairing returns the sealed key', () async {
    final sent = <Map<String, dynamic>>[];
    final client = MockClient((req) async {
      if (req.url.path.endsWith('/pair/poll')) {
        return http.Response(
          jsonEncode({'token': 't', 'user': {'id': 'u1', 'username': 'a'}, 'e2ee_sealed_key': 'sealed', 'e2ee_key_epoch': 3}),
          200,
        );
      }
      sent.add(jsonDecode(req.body) as Map<String, dynamic>);
      return http.Response(jsonEncode(_itemJson()), 200);
    });
    final api = ApiClient(baseUrl: 'https://drop.example.com', token: 't');
    await http.runWithClient(() async {
      const record = ItemEncryption(chunkSize: 1048576, keyEpoch: 1, wrappedKey: 'w', keyId: 'k', plainSize: 3);
      await api.createItem(deviceId: 'd', kind: 'text', name: 'x', size: 36, transferMode: 'cloud_cached', encryption: record);
      await api.createItem(deviceId: 'd', kind: 'text', name: 'x', size: 3, transferMode: 'cloud_cached');
      final session = await api.pollPairing(
        const PairStart(id: 'p', pollKey: 'k', approveKey: 'a', code: '123456', expiresIn: 60),
      );
      expect(session!.$3, 'sealed');
      expect(session.$4, 3);
    }, () => client);
    expect(sent[0]['encryption']['key_id'], 'k');
    expect(sent[1].containsKey('encryption'), isFalse);
  });

  test('a device with the account key opens what another device sealed', () async {
    final store = MemoryE2eeKeyStore();
    final sender = E2eeSession(bridge, store);
    final account = sender.newAccount('u1');
    final senderKeys = sender.newDeviceKeys();
    sender.keys = senderKeys.withAccountKey(account.accountKey);
    sender.state = const E2eeState(enabled: true, keyEpoch: 1);
    expect(sender.status, E2eeStatus.ready);

    final content = sender.newContent(5);
    final sealedText = sender.sealBytes(content.contentKey, utf8.encode('hello'));
    final sealedThumb = sender.sealBytes(content.contentKey, [1, 2, 3]);
    expect(base64Decode(sealedText).length, sender.storedSize(5));
    final json = _itemJson(
      encryption: content.record.toJson(),
      text: sealedText,
      thumb: sealedThumb,
      size: sender.storedSize(5),
    );

    // A second device gets the key sealed to it, as when approved.
    final receiver = E2eeSession(bridge, store);
    final receiverKeys = receiver.newDeviceKeys();
    receiver.state = const E2eeState(enabled: true, keyEpoch: 1);
    receiver.keys = receiverKeys;
    expect(receiver.status, E2eeStatus.locked);
    expect(receiver.readable(DrawerItem.fromJson(json)).isLocked, isTrue);
    final ak = receiver.open(receiverKeys, sender.seal(receiverKeys.publicKey, account.accountKey));
    receiver.keys = receiverKeys.withAccountKey(ak);
    final opened = receiver.readable(DrawerItem.fromJson(json));
    expect(opened.isLocked, isFalse);
    expect(opened.textContent, 'hello');
    expect(base64Decode(opened.thumbnailBase64!), [1, 2, 3]);

    // The recovery code yields the same key; a wrong account doesn't.
    expect(receiver.recover('u1', account.recoveryCode, account.recoveryWrappedKey), account.accountKey);
    expect(() => receiver.recover('u2', account.recoveryCode, account.recoveryWrappedKey), throwsStateError);
    // Both screens show the same code for one key.
    expect(sender.fingerprint(receiverKeys.publicKey), receiver.fingerprint(receiverKeys.publicKey));
    // A wrong key leaves the item locked instead of failing.
    receiver.keys = receiverKeys.withAccountKey(sender.newAccount('u1').accountKey);
    expect(receiver.readable(DrawerItem.fromJson(json)).isLocked, isTrue);
  }, skip: native ? false : 'native library not built');

  test('items arriving over the socket open once the account key is here', () async {
    SharedPreferences.setMockInitialValues({});
    final controller = DropDrawerController();
    addTearDown(controller.dispose);
    controller.deviceId = 'local';
    expect(controller.p2p.loadLibrary(), isTrue);
    final e2ee = controller.e2ee..store = MemoryE2eeKeyStore();
    final account = e2ee.newAccount('u1');
    e2ee.state = const E2eeState(enabled: true, keyEpoch: 1);
    e2ee.keys = e2ee.newDeviceKeys().withAccountKey(account.accountKey);
    final content = e2ee.newContent(2);
    final json = _itemJson(
      encryption: content.record.toJson(),
      text: e2ee.sealBytes(content.contentKey, utf8.encode('hi')),
      size: e2ee.storedSize(2),
    );
    final keys = e2ee.keys!;

    e2ee.keys = E2eeKeys(secretKey: keys.secretKey, publicKey: keys.publicKey);
    controller.debugHandleWsMessage(jsonEncode({'type': 'item_added', 'payload': json}));
    expect(controller.items.single.isLocked, isTrue);
    expect(controller.items.single.size, 2);

    e2ee.keys = keys;
    controller.debugHandleWsMessage(jsonEncode({'type': 'item_updated', 'payload': json}));
    expect(controller.items.single.textContent, 'hi');
  }, skip: native ? false : 'native library not built');

  test('links to encrypted items carry wrapped keys, and the key only in the fragment', () async {
    SharedPreferences.setMockInitialValues({});
    final controller = DropDrawerController();
    addTearDown(controller.dispose);
    controller.deviceId = 'local';
    controller.serverUrl = 'https://drop.example.com/';
    expect(controller.p2p.loadLibrary(), isTrue);
    final e2ee = controller.e2ee..store = MemoryE2eeKeyStore();
    final account = e2ee.newAccount('u1');
    e2ee.state = const E2eeState(enabled: true, keyEpoch: 1);
    e2ee.keys = e2ee.newDeviceKeys().withAccountKey(account.accountKey);
    final content = e2ee.newContent(10);
    final sealed = DrawerItem.fromJson({..._itemJson(encryption: content.record.toJson(), size: e2ee.storedSize(10)), 'id': 'f1'});
    final plain = DrawerItem.fromJson({..._itemJson(), 'id': 'p1'});

    final sent = <Map<String, dynamic>>[];
    final client = MockClient((req) async {
      if (req.method == 'GET') return http.Response('[]', 200);
      final body = jsonDecode(req.body) as Map<String, dynamic>;
      sent.add(body);
      final keyId = (body['e2ee'] as Map<String, dynamic>?)?['key_id'];
      return http.Response(jsonEncode({
        'code': 'c1', 'item_id': 'f1', 'item_name': 'n', 'has_passcode': false, 'download_count': 0,
        'created_at': '2026-12-13T00:00:00Z', 'share_path': '/s/c1', 'e2ee_key_id': ?keyId,
      }), 200);
    });
    controller.debugApi = ApiClient(baseUrl: 'https://drop.example.com', token: 't');
    final link = await http.runWithClient(
      () => controller.createShareLinkForItems([sealed, plain], title: 'both'),
      () => client,
    );
    final keys = sent.single['e2ee'] as Map<String, dynamic>;
    expect((keys['items'] as Map).keys, ['f1'], reason: 'only encrypted items get a key');
    expect(link.e2eeKeyId, keys['key_id']);

    // The link's key, rebuilt from its id, opens the wrapped content key
    // under the share's own AAD (the browser does the same).
    final shareKey = e2ee.shareKey(link.e2eeKeyId!)!;
    final url = controller.shareLinkUrl(link, passcode: 'ab 1');
    expect(url, startsWith('https://drop.example.com/s/c1?p=ab+1#k='));
    expect(base64Url.decode(base64Url.normalize(url.split('#k=').last)), base64Decode(shareKey));
    final rewrapped = e2ee.wrapForShare((keyId: link.e2eeKeyId!, key: shareKey), 'f1', content.record);
    expect(base64Decode(rewrapped).length, base64Decode(keys['items']['f1'] as String).length);

    // Without the account key there is no link key, and no new keyed link.
    e2ee.keys = E2eeKeys(secretKey: e2ee.keys!.secretKey, publicKey: e2ee.keys!.publicKey);
    expect(controller.shareLinkUrl(link), 'https://drop.example.com/s/c1');
    await expectLater(
      http.runWithClient(() => controller.createShareLinkForItems([sealed]), () => client),
      throwsStateError,
    );
    expect(sent, hasLength(1));
  }, skip: native ? false : 'native library not built');

  test('the memory key store keeps keys per server and account', () async {
    final store = MemoryE2eeKeyStore();
    const keys = E2eeKeys(secretKey: 's', publicKey: 'p', accountKey: 'a');
    await store.write('https://a', 'u1', keys);
    expect((await store.read('https://a', 'u1'))!.accountKey, 'a');
    expect(await store.read('https://b', 'u1'), isNull);
    expect(E2eeKeys.fromJson(keys.toJson())!.publicKey, 'p');
    expect(E2eeKeys.fromJson({'secret_key': 1}), isNull);
    await store.delete('https://a', 'u1');
    expect(await store.read('https://a', 'u1'), isNull);
  });
}
