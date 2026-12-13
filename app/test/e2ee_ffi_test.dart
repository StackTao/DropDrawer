import 'dart:convert';
import 'dart:io';

import 'package:dropdrawer_app/services/p2p_ffi.dart';
import 'package:flutter_test/flutter_test.dart';

/// Talks to the real native library when a workspace build is around
/// (`cargo build -p p2p-core`); skipped otherwise.
void main() {
  final bridge = P2pFfiBridge();
  final available = bridge.loadLibrary() && bridge.supportsE2ee;

  test('keys and content round-trip through the native library', () async {
    final account = bridge.e2ee({'op': 'new_account', 'user_id': 'u1'});
    final ak = account['account_key'] as String;
    final device = bridge.e2ee({'op': 'device_keypair'});
    final sealed = bridge.e2ee({'op': 'seal', 'public_key': device['public_key'], 'account_key': ak});
    final opened = bridge.e2ee({'op': 'open', 'secret_key': device['secret_key'], 'sealed': sealed['sealed']});
    expect(opened['account_key'], ak);
    final recovered = bridge.e2ee({
      'op': 'recover',
      'user_id': 'u1',
      'recovery_code': account['recovery_code'],
      'recovery_wrapped_key': account['recovery_wrapped_key'],
    });
    expect(recovered['account_key'], ak);

    final ck = bridge.e2ee({'op': 'new_content_key', 'account_key': ak});
    final text = bridge.e2ee({'op': 'encrypt_bytes', 'content_key': ck['content_key'], 'data': base64Encode(utf8.encode('秘密'))});
    final back = bridge.e2ee({'op': 'decrypt_bytes', 'content_key': ck['content_key'], 'data': text['data']});
    expect(utf8.decode(base64Decode(back['data'] as String)), '秘密');

    final dir = await Directory.systemTemp.createTemp('e2ee');
    addTearDown(() => dir.delete(recursive: true));
    final plain = File('${dir.path}/a')..writeAsBytesSync(List.generate(5000, (i) => i % 256));
    final enc = await bridge.e2eeInWorker({
      'op': 'encrypt_file', 'content_key': ck['content_key'], 'input': plain.path, 'output': '${dir.path}/a.enc',
    });
    expect(enc['stored_size'], File('${dir.path}/a.enc').lengthSync());
    expect(() => bridge.e2ee({'op': 'decrypt_bytes', 'content_key': ak, 'data': text['data']}), throwsStateError);
  }, skip: available ? false : 'native library not built');
}
