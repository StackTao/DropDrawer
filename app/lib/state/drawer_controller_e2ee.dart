part of 'drawer_controller.dart';

/// End-to-end encryption (docs/E2EE.md): turning it on, getting the account
/// key onto this device (from another device, while pairing or with the
/// recovery code), and encrypting what goes to the server.
extension DrawerE2ee on DropDrawerController {
  String? get _e2eeUser => user?.id;

  Future<void> _saveE2eeKeys(E2eeKeys keys) async {
    final userId = _e2eeUser;
    if (userId == null) return;
    await e2ee.store.write(serverUrl, userId, keys);
    e2ee.keys = keys;
  }

  /// Loads the account's state and this device's keys, registers this
  /// device's public key while the account uses encryption, and picks up an
  /// account key another device handed over.
  Future<void> refreshE2ee() async {
    final api = _api, userId = _e2eeUser, device = deviceId;
    if (api == null || userId == null || device == null || !p2p.supportsE2ee) return;
    try {
      var state = await api.e2eeState();
      if (!identical(_api, api)) return;
      var keys = e2ee.keys ?? await e2ee.store.read(serverUrl, userId);
      // Keys made for a pairing sign-in become this account's keys.
      final paired = e2ee.pairingKeys;
      if (paired != null && (keys == null || keys.accountKey == null)) keys = paired;
      e2ee.pairingKeys = null;
      keys ??= e2ee.newDeviceKeys();
      if (state.enabled) {
        final mine = state.devices.where((d) => d.deviceId == device).firstOrNull;
        if (mine == null || mine.publicKey != keys.publicKey) {
          state = await api.putE2eeDeviceKey(
            device,
            publicKey: keys.publicKey,
            wrappedAccountKey: keys.accountKey == null ? null : e2ee.seal(keys.publicKey, keys.accountKey!),
          );
        } else if (keys.accountKey == null && mine.wrappedAccountKey != null) {
          keys = keys.withAccountKey(e2ee.open(keys, mine.wrappedAccountKey!));
        }
      }
      if (!identical(_api, api)) return;
      await _saveE2eeKeys(keys);
      e2ee.state = state;
      _openLockedItems();
    } on HttpException catch (e) {
      // An older server without `/api/e2ee`.
      if (e.message.startsWith('HTTP 404')) e2ee.serverSupports = false;
      AppLog.instance?.warn('e2ee: refresh failed (${e.message.split(':').first})');
    } catch (e) {
      AppLog.instance?.warn('e2ee: refresh failed: ${e.runtimeType}');
    }
    _changed();
  }

  void _openLockedItems() {
    if (e2ee.accountKey == null || !items.any((i) => i.isLocked)) return;
    items = items.map(e2ee.readable).toList();
  }

  /// Turns encryption on for the account. Returns the recovery code to show
  /// once; the server never sees it.
  Future<String> enableE2ee() async {
    final api = _api, userId = _e2eeUser, device = deviceId;
    if (api == null || userId == null || device == null) throw StateError('signed out');
    final keys = e2ee.keys ?? e2ee.newDeviceKeys();
    final account = e2ee.newAccount(userId);
    // Keep the key before the server knows encryption is on, so a crash in
    // between can't leave the account with a key no device has.
    await _saveE2eeKeys(keys.withAccountKey(account.accountKey));
    e2ee.state = await api.enableE2ee(
      deviceId: device,
      publicKey: keys.publicKey,
      wrappedAccountKey: e2ee.seal(keys.publicKey, account.accountKey),
      recoveryWrappedKey: account.recoveryWrappedKey,
    );
    _changed();
    return account.recoveryCode;
  }

  /// Gets the account key from the recovery code. Throws on a wrong code.
  Future<void> recoverE2ee(String code) async {
    final api = _api, userId = _e2eeUser, device = deviceId;
    final recovery = e2ee.state.recoveryWrappedKey;
    if (api == null || userId == null || device == null || recovery == null) throw StateError('unavailable');
    final keys = e2ee.keys ?? e2ee.newDeviceKeys();
    final String accountKey;
    try {
      accountKey = e2ee.recover(userId, code, recovery);
    } on StateError {
      throw const FormatException('wrong recovery code');
    }
    e2ee.state = await api.putE2eeDeviceKey(
      device,
      publicKey: keys.publicKey,
      wrappedAccountKey: e2ee.seal(keys.publicKey, accountKey),
    );
    await _saveE2eeKeys(keys.withAccountKey(accountKey));
    _openLockedItems();
    _changed();
  }

  /// Hands the account key to a device waiting for it.
  Future<void> approveE2eeDevice(E2eeDeviceKey device) async {
    final api = _api, accountKey = e2ee.accountKey;
    if (api == null || accountKey == null) throw StateError('unavailable');
    e2ee.state = await api.putE2eeDeviceKey(
      device.deviceId,
      publicKey: device.publicKey,
      wrappedAccountKey: e2ee.seal(device.publicKey, accountKey),
    );
    _changed();
  }

  /// Whether new items in the current space are encrypted.
  bool get _encryptsNewItems => teamId == null && e2ee.status == E2eeStatus.ready;

  /// Text for a new item: as is, or encrypted with its record.
  ({String text, int size, ItemEncryption? record}) _sealText(String text) {
    final plain = utf8.encode(text);
    if (!_encryptsNewItems) return (text: text, size: plain.length, record: null);
    final content = e2ee.newContent(plain.length);
    final sealed = e2ee.sealBytes(content.contentKey, plain);
    return (text: sealed, size: e2ee.storedSize(plain.length), record: content.record);
  }

  /// The record and sealed thumbnail for a new file item, or nulls when new
  /// items aren't encrypted.
  ({ItemEncryption? record, String? thumbnail, int size}) _sealFileItem(int plainSize, String? thumbnail) {
    if (!_encryptsNewItems) return (record: null, thumbnail: thumbnail, size: plainSize);
    final content = e2ee.newContent(plainSize);
    final sealedThumb = thumbnail == null ? null : e2ee.sealBytes(content.contentKey, base64Decode(thumbnail));
    return (record: content.record, thumbnail: sealedThumb, size: e2ee.storedSize(plainSize));
  }

  /// For an encrypted item, encrypts [file] next to the app's cache and
  /// returns that copy to upload (the caller deletes it). Plain items upload
  /// [file] itself.
  Future<File> _uploadCopy(String itemId, File file) async {
    final record = items.where((i) => i.id == itemId).firstOrNull?.encryption;
    if (record == null) return file;
    if (e2ee.accountKey == null) throw StateError(l10n.e2eeNeedsKey);
    final dir = Directory(p.join((await getApplicationSupportDirectory()).path, 'e2ee_uploads'));
    await dir.create(recursive: true);
    final out = p.join(dir.path, '$itemId.dde1');
    final stale = File(out);
    if (await stale.exists()) await stale.delete();
    await e2ee.sealFile(e2ee.contentKeyFor(record), file.path, out);
    return File(out);
  }

  /// Decrypts a downloaded copy into [destPath]: through a temporary file in
  /// the same folder, renamed into place, so a failure never leaves a half
  /// file or touches what was there (rule 7).
  Future<void> _openDownload(ItemEncryption record, String sealedPath, String destPath) async {
    if (e2ee.accountKey == null) throw StateError(l10n.e2eeNeedsKey);
    final tmp = p.join(p.dirname(destPath), '.${p.basename(destPath)}.dropdrawer-open');
    final stale = File(tmp);
    if (await stale.exists()) await stale.delete();
    await e2ee.openFile(e2ee.contentKeyFor(record), sealedPath, tmp);
    await File(tmp).rename(destPath);
  }

  /// The account key sealed to a pairing device, when this device can.
  String? _pairingSealedKey(String? publicKey) {
    final accountKey = e2ee.accountKey;
    if (publicKey == null || accountKey == null) return null;
    return e2ee.seal(publicKey, accountKey);
  }

  /// Fingerprint of a pairing device's key, to compare with its screen.
  String? pairingFingerprint(String? publicKey) {
    if (publicKey == null || e2ee.accountKey == null) return null;
    try {
      return e2ee.fingerprint(publicKey);
    } catch (_) {
      return null;
    }
  }

  /// This device's pairing key fingerprint, while it waits for approval.
  String? get ownPairingFingerprint {
    final keys = e2ee.pairingKeys;
    return keys == null ? null : e2ee.fingerprint(keys.publicKey);
  }

  /// Forgets this device's keys for the account being signed out.
  /// Wrapped content keys for a new link to [targets], or null when none is
  /// encrypted. Without the account key such a link can't be made.
  Map<String, dynamic>? _shareKeys(List<DrawerItem> targets) {
    final sealed = targets.where((item) => item.encryption != null).toList();
    if (sealed.isEmpty) return null;
    if (e2ee.accountKey == null) throw StateError(l10n.e2eeShareNeedsKey);
    final share = e2ee.newShareKey();
    return {
      'key_id': share.keyId,
      'items': {for (final item in sealed) item.id: e2ee.wrapForShare(share, item.id, item.encryption!)},
    };
  }

  /// The address to hand out for [link]: with its passcode when given, and
  /// for encrypted items the key in the fragment, which browsers never send
  /// to the server.
  String shareLinkUrl(ShareLinkInfo link, {String? passcode}) {
    final base = buildFullShareUrl(link.sharePath);
    final query = passcode == null || passcode.isEmpty ? '' : '?p=${Uri.encodeQueryComponent(passcode)}';
    final keyId = link.e2eeKeyId;
    final key = keyId == null ? null : e2ee.shareKey(keyId);
    if (key == null) return '$base$query';
    final fragment = base64Url.encode(base64Decode(key)).replaceAll('=', '');
    return '$base$query#k=$fragment';
  }

  Future<void> _forgetE2eeKeys() async {
    final userId = _e2eeUser;
    e2ee.reset();
    if (userId == null) return;
    try {
      await e2ee.store.delete(serverUrl, userId);
    } catch (_) {}
  }
}
