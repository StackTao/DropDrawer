import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../l10n/l10n.dart';
import '../models/models.dart';
import '../models/teams.dart';
import '../services/e2ee_key_store.dart';
import '../services/p2p_ffi.dart';

/// Chunk size new encrypted items use (`DEFAULT_CHUNK` in `e2ee.rs`).
const e2eeChunkSize = 1024 * 1024;

/// A new item's content key and the record that goes to the server.
typedef SealedContent = ({String contentKey, ItemEncryption record});

/// This device's end-to-end encryption keys and the account's state, and the
/// crypto done with them (all of it in the native library, docs/E2EE.md §5).
/// The controller (`drawer_controller_e2ee.dart`) talks to the server.
class E2eeSession {
  E2eeSession(this._bridge, this.store);

  final P2pFfiBridge _bridge;
  E2eeKeyStore store;

  E2eeState? _state;
  E2eeState get state => _state ?? const E2eeState();
  set state(E2eeState value) => _state = value;
  bool get stateKnown => _state != null;
  bool get allowsPlaintext => !state.enabled && (stateKnown || !serverSupports);

  // A different device can enable encryption during a socket outage.
  // Preserve enabled accounts and all locally held keys.
  void invalidatePlaintext() {
    if (serverSupports && !state.enabled) _state = null;
  }

  /// This device's keys for the signed-in account.
  E2eeKeys? keys;

  /// False when the server has no `/api/e2ee` (an older server).
  bool serverSupports = true;

  /// Keys made for a pairing sign-in, before the account is known.
  E2eeKeys? pairingKeys;

  bool get supported => _bridge.supportsE2ee && serverSupports;
  String? get accountKey => keys?.accountKey;

  E2eeStatus get status {
    if (!supported) return E2eeStatus.unavailable;
    if (!state.enabled) return E2eeStatus.off;
    return accountKey == null ? E2eeStatus.locked : E2eeStatus.ready;
  }

  /// Devices waiting for the account key, other than this one.
  List<E2eeDeviceKey> waitingDevices(String? thisDevice) =>
      state.devices.where((d) => d.waiting && d.deviceId != thisDevice).toList();

  final teamKeys = <String, ({int epoch, String key})>{};

  String _spaceKey(String? team, [int? epoch]) {
    if (accountKey == null) throw StateError(l10n.e2eeNeedsKey);
    if (team == null) return accountKey!;
    final current = teamKeys[team];
    if (current == null || (epoch != null && epoch != current.epoch)) {
      throw StateError(l10n.teamKeyLocked);
    }
    return current.key;
  }

  /// The issuing administrator also has a recovery copy wrapped by their AK.
  void acceptTeamKey(String team, String device, TeamKeyState snapshot) {
    final previous = teamKeys[team];
    if (accountKey == null || snapshot.epoch == 0 ||
        (previous != null && snapshot.epoch < previous.epoch)) {
      return;
    }
    final mine = snapshot.devices.where((d) => d.id == device && d.publicKey == keys?.publicKey).firstOrNull;
    String? next;
    if (mine?.sealed != null) {
      next = open(keys!, mine!.sealed!);
    } else if (mine != null && snapshot.backup != null && snapshot.backupId != null) {
      next = _call({'op':'unwrap_content_key','account_key':accountKey!,
        'key_id':snapshot.backupId,'wrapped_key':snapshot.backup})['content_key'] as String;
    }
    if (next == null) {
      teamKeys.remove(team);
      return;
    }
    if (previous != null && (previous.epoch == snapshot.epoch ? previous.key != next :
        previous.epoch + 1 != snapshot.epoch ||
        !rotationIsGenuine(previous.key, next, snapshot.epoch, snapshot.proof ?? ''))) {
      throw StateError(l10n.teamKeyLocked);
    }
    teamKeys[team] = (epoch: snapshot.epoch, key: next);
  }

  Map<String,dynamic> teamChange(String team, String device, TeamKeyState snapshot, {TeamKeyDevice? approve}) {
    final mine = snapshot.devices.where((d) => d.id == device && d.publicKey == keys?.publicKey).firstOrNull;
    if (mine == null || accountKey == null) throw StateError(l10n.teamKeyLocked);
    final old = snapshot.epoch == 0 ? null : _spaceKey(team, snapshot.epoch);
    final replace = old == null || snapshot.pending;
    if (replace == (approve != null)) throw StateError(l10n.teamKeyLocked);
    final fresh = replace ? newContent(0) : null;
    final tk = fresh?.contentKey ?? old!;
    final targets = replace ? snapshot.devices.where((d) => d.approved || d.id == device) : [approve!];
    return {
      'expected_epoch':snapshot.epoch,
      'devices':{for(final d in targets) d.id:{'public_key':d.publicKey,'sealed':seal(d.publicKey,tk)}},
      if (fresh != null) ...{'backup':fresh.record.wrappedKey,'backup_id':fresh.record.keyId},
      if (snapshot.pending) ...{
        'proof':rotationProof(tk, snapshot.epoch+1, previous:old!),
        'items':{for(final item in snapshot.items) item['id'] as String:
          rewrap(tk,item['key_id'],item['wrapped_key'],previous:old)},
      },
    };
  }

  void reset() {
    teamKeys.clear();
    _state = null;
    keys = null;
    pairingKeys = null;
    serverSupports = true;
  }

  Map<String, dynamic> _call(Map<String, dynamic> request) => _bridge.e2ee(request);

  E2eeKeys newDeviceKeys() {
    final k = _call({'op': 'device_keypair'});
    return E2eeKeys(secretKey: k['secret_key'] as String, publicKey: k['public_key'] as String);
  }

  /// A new account key, the recovery code to show once, and the recovery
  /// copy for the server.
  ({String accountKey, String recoveryCode, String recoveryWrappedKey}) newAccount(String userId) {
    final a = _call({'op': 'new_account', 'user_id': userId});
    return (
      accountKey: a['account_key'] as String,
      recoveryCode: a['recovery_code'] as String,
      recoveryWrappedKey: a['recovery_wrapped_key'] as String,
    );
  }

  String recover(String userId, String code, String recoveryWrappedKey) => _call({
    'op': 'recover',
    'user_id': userId,
    'recovery_code': code,
    'recovery_wrapped_key': recoveryWrappedKey,
  })['account_key'] as String;

  /// [accountKey] sealed to a device's [publicKey].
  String seal(String publicKey, String accountKey) =>
      _call({'op': 'seal', 'public_key': publicKey, 'account_key': accountKey})['sealed'] as String;

  String open(E2eeKeys own, String sealed) =>
      _call({'op': 'open', 'secret_key': own.secretKey, 'sealed': sealed})['account_key'] as String;

  /// Eight digits both devices show while pairing.
  String fingerprint(String publicKey) =>
      _call({'op': 'fingerprint', 'public_key': publicKey})['fingerprint'] as String;

  /// A content key for a new item of [plainSize] bytes, with a file's [name]
  /// sealed under it. Needs the account key.
  SealedContent newContent(int plainSize, {String? name, String? team}) {
    final ck = _call({'op': 'new_content_key', 'account_key': _spaceKey(team)});
    final contentKey = ck['content_key'] as String;
    return (
      contentKey: contentKey,
      record: ItemEncryption(
        sealedName: name == null ? null : sealBytes(contentKey, utf8.encode(name)),
        chunkSize: e2eeChunkSize,
        keyEpoch: team == null ? keys?.accountEpoch ?? state.keyEpoch : teamKeys[team]!.epoch,
        wrappedKey: ck['wrapped_key'] as String,
        keyId: ck['key_id'] as String,
        plainSize: plainSize,
      ),
    );
  }

  int storedSize(int plainSize) =>
      (_call({'op': 'encrypted_len', 'plain_size': plainSize, 'chunk_size': e2eeChunkSize})['stored_size']
              as num)
          .toInt();

  /// A server challenge alone cannot authorize an encrypted P2P pull.
  String pullToken(String itemId, String challenge) {
    if (!challenge.startsWith('ak1:')) return challenge;
    final key = _spaceKey(challenge.startsWith('ak1:team:') ? challenge.split(':')[2] : null);
    final mac = Hmac(sha256, base64Decode(key));
    return base64Encode(mac.convert(utf8.encode('dd-pull-v1:$itemId:$challenge')).bytes);
  }

  String contentKeyFor(ItemEncryption record, {String? team}) => _call({
    'op': 'unwrap_content_key',
    'account_key': _spaceKey(team, record.keyEpoch),
    'key_id': record.keyId,
    'wrapped_key': record.wrappedKey,
  })['content_key'] as String;

  /// A new share link's key, derived from the account key and a fresh id, so
  /// any device with the account key can rebuild it from the id
  /// (docs/E2EE.md §4.4).
  ({String keyId, String key}) newShareKey() {
    final k = _call({'op': 'new_share_key', 'account_key': accountKey!});
    return (keyId: k['share_key_id'] as String, key: k['share_key'] as String);
  }

  /// The key of an existing link, or null without the account key.
  String? shareKey(String keyId) => accountKey == null
      ? null
      : _call({'op': 'share_key', 'account_key': accountKey!, 'share_key_id': keyId})['share_key'] as String;

  /// [record]'s content key wrapped for a share link, bound to the link's key
  /// id and the item.
  String wrapForShare(({String keyId, String key}) share, String itemId, ItemEncryption record, {String? team}) => _call({
    'op': 'wrap_for_share',
    'share_key': share.key,
    'share_key_id': share.keyId,
    'item_id': itemId,
    'content_key': contentKeyFor(record, team: team),
  })['wrapped_key'] as String;

  /// base64 `DDE1` ciphertext of [plain].
  String sealBytes(String contentKey, List<int> plain) =>
      _call({'op': 'encrypt_bytes', 'content_key': contentKey, 'data': base64Encode(plain)})['data'] as String;

  List<int> openBytes(String contentKey, String sealed) =>
      base64Decode(_call({'op': 'decrypt_bytes', 'content_key': contentKey, 'data': sealed})['data'] as String);

  /// Encrypts a file into [output] (which must not exist) off the UI isolate.
  Future<void> sealFile(String contentKey, String input, String output) => _bridge.e2eeInWorker({
    'op': 'encrypt_file',
    'content_key': contentKey,
    'input': input,
    'output': output,
    'chunk_size': e2eeChunkSize,
  });

  Future<void> openFile(String contentKey, String input, String output) =>
      _bridge.e2eeInWorker({'op': 'decrypt_file', 'content_key': contentKey, 'input': input, 'output': output});

  /// [item] with its text, thumbnail and name decrypted, when this device
  /// can. Otherwise it stays [DrawerItem.isLocked], an encrypted name shown
  /// as "encrypted file" rather than the server's placeholder.
  DrawerItem readable(DrawerItem item) {
    final record = item.encryption;
    if (record == null || !item.isLocked) return item;
    final locked = item.sealedName == null ? item : item.lockedAs(l10n.e2eeLockedFileName);
    if (accountKey == null) return locked;
    try {
      final ck = contentKeyFor(record, team: item.teamId);
      final text = item.sealedText == null ? null : utf8.decode(openBytes(ck, item.sealedText!));
      final thumb = item.sealedThumbnail == null ? null : base64Encode(openBytes(ck, item.sealedThumbnail!));
      final name = item.sealedName == null ? null : utf8.decode(openBytes(ck, item.sealedName!));
      return item.opened(text: text, thumbnail: thumb, name: name);
    } catch (_) {
      return locked;
    }
  }

  /// Clipboard text for the account's other devices (salt ‖ `DDE1`, base64).
  String clipboardSeal(String text) =>
      _call({'op': 'clipboard_seal', 'account_key': accountKey!, 'text': text})['data'] as String;

  /// Clipboard text from another device, or null when this device can't open it.
  String? clipboardOpen(String data) {
    if (accountKey == null) return null;
    try {
      return _call({'op': 'clipboard_open', 'account_key': accountKey!, 'data': data})['text'] as String;
    } catch (_) {
      return null;
    }
  }

  /// [record]'s content key wrapped by [newAccountKey] instead.
  String rewrap(String newAccountKey, String keyId, String wrappedKey, {String? previous}) => _call({
    'op': 'rewrap_content_key',
    'account_key': previous ?? accountKey!,
    'new_account_key': newAccountKey,
    'key_id': keyId,
    'wrapped_key': wrappedKey,
  })['wrapped_key'] as String;

  /// Proof, made with the current account key, that this device rotated to
  /// [newAccountKey] at [epoch].
  String rotationProof(String newAccountKey, int epoch, {String? previous}) => _call({
    'op': 'rotation_proof',
    'account_key': previous ?? accountKey!,
    'new_account_key': newAccountKey,
    'key_epoch': epoch,
  })['proof'] as String;

  /// Whether [proof] shows [newAccountKey] came from a device holding
  /// [oldAccountKey].
  bool rotationIsGenuine(String oldAccountKey, String newAccountKey, int epoch, String proof) {
    try {
      return _call({
        'op': 'verify_rotation',
        'account_key': oldAccountKey,
        'new_account_key': newAccountKey,
        'key_epoch': epoch,
        'proof': proof,
      })['valid'] == true;
    } catch (_) {
      return false;
    }
  }
}
