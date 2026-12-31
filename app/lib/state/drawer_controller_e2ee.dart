part of 'drawer_controller.dart';

/// End-to-end encryption (docs/E2EE.md): turning it on, getting the account
/// key onto this device (from another device, while pairing or with the
/// recovery code), and encrypting what goes to the server.
extension DrawerE2ee on DropDrawerController {
  String? get _e2eeUser => user?.id;

  // A cold start or reconnect can miss the account state even with a live socket.
  Future<void> _refreshMissingE2eeState() async {
    if (e2ee.stateKnown || !e2ee.serverSupports || _e2eeStateRead != null) return;
    await (windowService.isMobile ? _refreshMobileShareState() : refreshE2ee());
  }

  Future<void> _saveE2eeKeys(E2eeKeys keys) async {
    final userId = _e2eeUser;
    if (userId == null) return;
    await e2ee.store.write(serverUrl, userId, keys);
    final unlocked = e2ee.accountKey == null && keys.accountKey != null;
    e2ee.keys = keys;
    if (keys.accountKey == null) e2ee.teamKeys.clear();
    if (unlocked && teams.any((t) => t.keyEpoch > 0)) unawaited(refreshTeams());
  }

  Future<E2eeState> _syncDeviceKey(
    ApiClient api,
    String device,
    E2eeDeviceKey? serverDevice, {
    required String publicKey,
    required String? wrappedAccountKey,
    int? keyEpoch,
  }) async {
    if (wrappedAccountKey != null &&
        serverDevice != null &&
        serverDevice.publicKey != publicKey) {
      await api.putE2eeDeviceKey(device, publicKey: publicKey);
    }
    return api.putE2eeDeviceKey(
      device,
      publicKey: publicKey,
      wrappedAccountKey: wrappedAccountKey,
      keyEpoch: keyEpoch,
    );
  }

  /// Loads the account's state and this device's keys, registers this
  /// device's public key while the account uses encryption, and picks up an
  /// account key another device handed over.
  Future<void> refreshE2ee() async {
    final api = _api, userId = _e2eeUser, device = deviceId;
    if (api == null || userId == null || device == null) return;
    E2eeState state;
    final request = _e2eeStateRead = api.e2eeState();
    try {
      state = await request;
      if (!identical(_e2eeStateRead, request)) return;
    } on HttpException catch (e) {
      if (!identical(_api, api) || !identical(_e2eeStateRead, request)) return;
      // An older server without `/api/e2ee`.
      if (e.message.startsWith('HTTP 404')) e2ee.serverSupports = false;
      AppLog.instance?.warn('e2ee: refresh failed (${e.message.split(':').first})');
      _changed();
      return;
    } catch (e) {
      if (!identical(_api, api) || !identical(_e2eeStateRead, request)) return;
      AppLog.instance?.warn('e2ee: refresh failed: ${e.runtimeType}');
      _changed();
      return;
    } finally {
      if (identical(_e2eeStateRead, request)) _e2eeStateRead = null;
    }
    if (!identical(_api, api)) return;
    final wasEnabled = e2ee.state.enabled;
    final previousEpoch = e2ee.state.keyEpoch;
    e2ee.state = state;
    if (!p2p.supportsE2ee) {
      _changed();
      return;
    }
    try {
      var keys = e2ee.keys ?? await e2ee.store.read(serverUrl, userId);
      // Keys made for a pairing sign-in become this account's keys; the
      // approving device handed over the current key.
      final paired = e2ee.pairingKeys;
      if (paired != null && (keys == null || keys.accountKey == null)) {
        keys = paired.accountEpoch == state.keyEpoch ? paired : paired.withAccountKey(null);
      }
      e2ee.pairingKeys = null;
      keys ??= e2ee.newDeviceKeys();
      if (state.enabled) {
        keys = _followRotation(state, keys, device);
        if (keys.accountKey != null && keys.accountEpoch > state.keyEpoch) {
          keys = keys.withAccountKey(null);
        }
        final mine = state.devices.where((d) => d.deviceId == device).firstOrNull;
        if (mine == null || mine.publicKey != keys.publicKey) {
          state = await _syncDeviceKey(
            api,
            device,
            mine,
            publicKey: keys.publicKey,
            wrappedAccountKey: keys.accountKey == null ? null : e2ee.seal(keys.publicKey, keys.accountKey!),
            keyEpoch: keys.accountEpoch,
          );
        } else if (keys.accountKey == null && mine.wrappedAccountKey != null) {
          try {
            keys = keys.withAccountKey(e2ee.open(keys, mine.wrappedAccountKey!), epoch: state.keyEpoch);
          } catch (_) {
            keys = e2ee.newDeviceKeys();
            state = await api.putE2eeDeviceKey(device, publicKey: keys.publicKey);
          }
        } else if (keys.accountKey != null &&
            mine.wrappedAccountKey == null &&
            keys.accountEpoch == state.keyEpoch) {
          state = await api.putE2eeDeviceKey(
            device,
            publicKey: keys.publicKey,
            wrappedAccountKey: e2ee.seal(keys.publicKey, keys.accountKey!),
            keyEpoch: keys.accountEpoch,
          );
        }
      }
      if (!identical(_api, api)) return;
      final rotated = wasEnabled && previousEpoch != state.keyEpoch;
      await _saveE2eeKeys(keys);
      // A disconnect during key storage may have invalidated a plaintext state.
      if (state.enabled) e2ee.state = state;
      _openLockedItems();
      // Rotation re-wrapped every item's content key: fetch the new records.
      if (rotated) unawaited(_reloadCurrentItems());
    } on HttpException catch (e) {
      AppLog.instance?.warn('e2ee: refresh failed (${e.message.split(':').first})');
    } catch (e) {
      AppLog.instance?.warn('e2ee: refresh failed: ${e.runtimeType}');
    }
    _changed();
  }

  /// After another device rotated the account key, takes the new key only
  /// when the rotation's proof shows it came from a holder of the key this
  /// device has, so the server can't slip in a key of its own. A device left
  /// out of the rotation keeps its key pair and waits for approval. A key it
  /// can't check (a bad proof, or more than one rotation missed) is never
  /// used: a fresh key pair makes the server drop that copy, and the device
  /// waits for approval (with the safety code) or the recovery code.
  E2eeKeys _followRotation(E2eeState state, E2eeKeys keys, String device) {
    final old = keys.accountKey;
    if (old == null || keys.accountEpoch >= state.keyEpoch) return keys;
    final mine = state.devices.where((d) => d.deviceId == device).firstOrNull;
    final sealed = mine?.wrappedAccountKey;
    if (mine == null || sealed == null || mine.publicKey != keys.publicKey) return keys.withAccountKey(null);
    final proof = state.rotationProof;
    if (proof != null && state.keyEpoch == keys.accountEpoch + 1) {
      try {
        final next = e2ee.open(keys, sealed);
        if (e2ee.rotationIsGenuine(old, next, state.keyEpoch, proof)) {
          return keys.withAccountKey(next, epoch: state.keyEpoch);
        }
      } catch (_) {}
    }
    AppLog.instance?.warn('e2ee: refused a new account key that could not be checked');
    return e2ee.newDeviceKeys();
  }

  /// Replaces the account key: [removeDeviceIds] lose it, every other
  /// device holding it gets the new one, every item's content key is wrapped
  /// again (contents stay as they are). Returns the new recovery code to show
  /// once; the old one stops working.
  Future<String> rotateE2ee(Set<String> removeDeviceIds) async {
    final api = _api, userId = _e2eeUser, device = deviceId, keys = e2ee.keys;
    if (api == null || userId == null || device == null || keys?.accountKey == null) {
      throw StateError(l10n.e2eeNeedsKey);
    }
    for (var attempt = 0;; attempt++) {
      final state = await api.e2eeState();
      if (state.keyEpoch != keys!.accountEpoch) throw StateError(l10n.e2eeKeyChangedRefresh);
      final next = e2ee.newAccount(userId);
      final epoch = state.keyEpoch + 1;
      final devices = {
        for (final d in state.devices)
          if (!d.waiting && !removeDeviceIds.contains(d.deviceId)) d.deviceId: e2ee.seal(d.publicKey, next.accountKey),
        device: e2ee.seal(keys.publicKey, next.accountKey),
      };
      final items = {
        for (final k in await api.e2eeItemKeys()) k.id: e2ee.rewrap(next.accountKey, k.keyId, k.wrappedKey),
      };
      try {
        final rotated = await api.rotateE2ee(
          expectedEpoch: state.keyEpoch,
          recoveryWrappedKey: next.recoveryWrappedKey,
          rotationProof: e2ee.rotationProof(next.accountKey, epoch),
          devices: devices,
          items: items,
        );
        // Kept only once the server switched; until then the old key is the
        // right one (and a crash here is recovered by `_followRotation`).
        await _saveE2eeKeys(keys.withAccountKey(next.accountKey, epoch: epoch));
        e2ee.state = rotated;
        unawaited(_reloadCurrentItems());
        _changed();
        return next.recoveryCode;
      } on HttpException catch (e) {
        // An item was added or removed meanwhile: start over.
        if (!e.message.startsWith('HTTP 409') || attempt >= 2) rethrow;
      }
    }
  }

  /// Refresh the visible drawer after a key rotation or a team reconnect.
  Future<void> _reloadCurrentItems({bool resumeUploads = false}) async {
    final api = _api, space = teamId;
    if (api == null) return;
    try {
      final fetched = await api.listItems(deviceId: deviceId, teamId: space);
      if (!identical(_api, api) || space != teamId) return;
      items = fetched.where((i) => i.isForDevice(deviceId)).map(e2ee.readable).toList();
      if (resumeUploads) _resumePendingCloudUploads();
      _changed();
    } catch (e) {
      AppLog.instance?.warn('reloading items failed: ${e.runtimeType}');
    }
  }

  void _openLockedItems() {
    if (windowService.isMobile && e2ee.status == E2eeStatus.ready) {
      unawaited(_drainPendingShares());
    }
    if (e2ee.accountKey == null || !items.any((i) => i.isLocked)) return;
    items = items.map(e2ee.readable).toList();
  }

  /// Turns encryption on for the account. Returns the recovery code to show
  /// once; the server never sees it.
  Future<String> enableE2ee() async {
    final api = _api, userId = _e2eeUser, device = deviceId;
    if (api == null || userId == null || device == null) throw StateError('signed out');
    final previousKeys = e2ee.keys ?? await e2ee.store.read(serverUrl, userId);
    final keys = previousKeys ?? e2ee.newDeviceKeys();
    final account = e2ee.newAccount(userId);
    // Keep the key before the server knows encryption is on, so a crash in
    // between can't leave the account with a key no device has.
    await _saveE2eeKeys(keys.withAccountKey(account.accountKey, epoch: 1));
    try {
      e2ee.state = await api.enableE2ee(
        deviceId: device,
        publicKey: keys.publicKey,
        wrappedAccountKey: e2ee.seal(keys.publicKey, account.accountKey),
        recoveryWrappedKey: account.recoveryWrappedKey,
      );
      _changed();
      return account.recoveryCode;
    } on HttpException catch (e) {
      final status = int.tryParse(RegExp(r'^HTTP (\d{3})').firstMatch(e.message)?.group(1) ?? '');
      if (status != null && status >= 400 && status < 500) {
        if (previousKeys != null) {
          await _saveE2eeKeys(previousKeys);
        } else {
          await e2ee.store.delete(serverUrl, userId);
          e2ee.keys = null;
        }
        if (status == 409) await refreshE2ee();
      }
      rethrow;
    }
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
    final epoch = e2ee.state.keyEpoch;
    final mine = e2ee.state.devices.where((d) => d.deviceId == device).firstOrNull;
    e2ee.state = await _syncDeviceKey(
      api,
      device,
      mine,
      publicKey: keys.publicKey,
      wrappedAccountKey: e2ee.seal(keys.publicKey, accountKey),
      keyEpoch: epoch,
    );
    await _saveE2eeKeys(keys.withAccountKey(accountKey, epoch: epoch));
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
      keyEpoch: e2ee.keys?.accountEpoch,
    );
    _changed();
  }

  /// Whether new items in the current space are encrypted.
  bool _encryptsNewItems(String? space) {
    if (space != null) {
      final team = teams.where((t) => t.id == space).firstOrNull;
      if (team == null || team.rotationPending) throw StateError(l10n.teamKeyLocked);
      if (team.keyEpoch == 0) return false;
      if (e2ee.teamKeys[space]?.epoch != team.keyEpoch) throw StateError(l10n.teamKeyLocked);
      return true;
    }
    if (e2ee.allowsPlaintext) return false;
    if (e2ee.status != E2eeStatus.ready) throw StateError(l10n.e2eeNeedsKey);
    return true;
  }

  /// Text for a new item: as is, or encrypted with its record.
  ({String text, int size, ItemEncryption? record}) _sealText(String text) {
    final plain = utf8.encode(text);
    if (!_encryptsNewItems(teamId)) return (text: text, size: plain.length, record: null);
    final content = e2ee.newContent(plain.length, team: teamId);
    final sealed = e2ee.sealBytes(content.contentKey, plain);
    return (text: sealed, size: e2ee.storedSize(plain.length), record: content.record);
  }

  /// The record and sealed thumbnail for a new file item, or nulls when new
  /// items aren't encrypted.
  ({ItemEncryption? record, String? thumbnail, int size}) _sealFileItem(int plainSize, String? thumbnail, String name, String? space) {
    if (!_encryptsNewItems(space)) return (record: null, thumbnail: thumbnail, size: plainSize);
    final content = e2ee.newContent(plainSize, name: name, team: space);
    final sealedThumb = thumbnail == null ? null : e2ee.sealBytes(content.contentKey, base64Decode(thumbnail));
    return (record: content.record, thumbnail: sealedThumb, size: e2ee.storedSize(plainSize));
  }

  /// For an encrypted item, encrypts [file] next to the app's cache and
  /// returns that copy to upload (the caller deletes it). Plain items upload
  /// [file] itself.
  Future<File> _uploadCopy(String itemId, File file, ItemEncryption? record, String? team) async {
    if (record == null) return file;
    if (e2ee.accountKey == null) throw StateError(l10n.e2eeNeedsKey);
    final dir = Directory(p.join((await getApplicationSupportDirectory()).path, 'e2ee_uploads'));
    await dir.create(recursive: true);
    final out = p.join(dir.path, '$itemId.dde1');
    final stale = File(out);
    if (await stale.exists()) await stale.delete();
    await e2ee.sealFile(e2ee.contentKeyFor(record, team: team), file.path, out);
    return File(out);
  }

  /// Decrypts a downloaded copy into [destPath]: through a temporary file in
  /// the same folder, renamed into place, so a failure never leaves a half
  /// file or touches what was there (rule 7).
  Future<void> _openDownload(ItemEncryption record, String sealedPath, String destPath, String? team) async {
    if (e2ee.accountKey == null) throw StateError(l10n.e2eeNeedsKey);
    final tmp = p.join(p.dirname(destPath), '.${p.basename(destPath)}.dropdrawer-open');
    final stale = File(tmp);
    if (await stale.exists()) await stale.delete();
    await e2ee.openFile(e2ee.contentKeyFor(record, team: team), sealedPath, tmp);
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
      'items': {for (final item in sealed) item.id: e2ee.wrapForShare(share, item.id, item.encryption!, team: item.teamId)},
    };
  }

  /// The address to hand out for [link]: with its passcode when given, and
  /// for encrypted items the key in the fragment, which browsers never send
  /// to the server.
  String shareLinkUrl(ShareLinkInfo link, {String? passcode}) {
    final base = buildFullShareUrl(link.sharePath);
    final query = passcode == null || passcode.isEmpty ? '' : '?p=${Uri.encodeQueryComponent(passcode)}';
    final keyId = link.e2eeKeyId;
    // After a rotation the old key id leads to a different key: the link
    // still works for whoever has it, but this device can't rebuild it.
    final current = (link.e2eeKeyEpoch ?? 1) == e2ee.keys?.accountEpoch;
    final key = keyId == null || !current ? null : e2ee.shareKey(keyId);
    if (key == null) return '$base$query';
    final fragment = base64Url.encode(base64Decode(key)).replaceAll('=', '');
    return '$base$query#k=$fragment';
  }

  /// Clipboard text for the account's other devices: encrypted when the
  /// account uses encryption, and not sent at all from a device without the
  /// key (the server would refuse plain text).
  void _sendClipboard(String text) {
    final payload = _clipboardPayload(text);
    if (payload == null) return;
    final targets = activeSendTargets;
    if (sendTargets.isEmpty) {
      _sendWs('clipboard_set', payload);
    } else if (targets.isNotEmpty) {
      _sendWs('clipboard_set_targeted', {...payload, 'target_device_ids': targets});
    }
  }

  Map<String, dynamic>? _clipboardPayload(String text) {
    if (e2ee.allowsPlaintext) return {'text': text};
    if (!e2ee.state.enabled || e2ee.accountKey == null) return null;
    return {'text': e2ee.clipboardSeal(text), 'sealed': true};
  }

  @visibleForTesting
  Map<String, dynamic>? debugClipboardPayload(String text) => _clipboardPayload(text);

  @visibleForTesting
  String? debugReceivedClipboard(Map<String, dynamic> payload) => _receivedClipboard(payload);

  /// Text from another device's clipboard, or null when it can't be opened.
  String? _receivedClipboard(Map<String, dynamic> payload) {
    final text = payload['text'] as String?;
    if (text == null) return null;
    if (payload['sealed'] != true) return e2ee.allowsPlaintext ? text : null;
    return e2ee.state.enabled ? e2ee.clipboardOpen(text) : null;
  }

  /// The name to show for [link]. A name the server made from an encrypted
  /// file starts with a placeholder, so the local item's opened name is used.
  String shareLinkName(ShareLinkInfo link) {
    if (link.titled || link.e2eeKeyId == null) return link.itemName;
    final item = items.where((i) => i.id == link.itemId).firstOrNull;
    final record = item?.encryption;
    final sealed = record != null
        ? record.sealedName != null
        : link.itemName == SealedFileName.value ||
              (link.itemCount > 1 && link.itemName.startsWith('${SealedFileName.value} '));
    if (!sealed) return link.itemName;
    final name = item == null || item.isLocked ? l10n.e2eeLockedFileName : item.name;
    return link.itemCount > 1 ? l10n.e2eeBundleName(name, link.itemCount) : name;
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
