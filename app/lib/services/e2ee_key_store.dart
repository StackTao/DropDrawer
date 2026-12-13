import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// This device's end-to-end encryption keys for one account on one server:
/// its X25519 key pair and, once it has it, the account key. Kept in the
/// system keychain (macOS Keychain, Windows DPAPI, libsecret, Android
/// Keystore), never in preferences or logs.
class E2eeKeys {
  final String secretKey;
  final String publicKey;
  final String? accountKey;

  /// The epoch of [accountKey]; keys saved before rotation existed are 1.
  final int accountEpoch;

  const E2eeKeys({required this.secretKey, required this.publicKey, this.accountKey, this.accountEpoch = 1});

  E2eeKeys withAccountKey(String? key, {int? epoch}) =>
      E2eeKeys(secretKey: secretKey, publicKey: publicKey, accountKey: key, accountEpoch: epoch ?? accountEpoch);

  Map<String, dynamic> toJson() => {
    'secret_key': secretKey,
    'public_key': publicKey,
    'account_key': ?accountKey,
    'account_epoch': accountEpoch,
  };

  static E2eeKeys? fromJson(Object? json) {
    if (json is! Map<String, dynamic>) return null;
    final secret = json['secret_key'], public = json['public_key'];
    if (secret is! String || public is! String) return null;
    return E2eeKeys(
      secretKey: secret,
      publicKey: public,
      accountKey: json['account_key'] as String?,
      accountEpoch: (json['account_epoch'] as num?)?.toInt() ?? 1,
    );
  }
}

abstract class E2eeKeyStore {
  Future<E2eeKeys?> read(String server, String userId);
  Future<void> write(String server, String userId, E2eeKeys keys);
  Future<void> delete(String server, String userId);
}

class SecureE2eeKeyStore implements E2eeKeyStore {
  static const _store = FlutterSecureStorage(
    mOptions: MacOsOptions(accountName: 'DropDrawer', useDataProtectionKeyChain: false),
    aOptions: AndroidOptions(encryptedSharedPreferences: true),
  );

  static String _key(String server, String userId) =>
      'e2ee-${sha256.convert(utf8.encode(jsonEncode([server, userId])))}';

  @override
  Future<E2eeKeys?> read(String server, String userId) async {
    final raw = await _store.read(key: _key(server, userId));
    if (raw == null) return null;
    try {
      return E2eeKeys.fromJson(jsonDecode(raw));
    } on FormatException {
      return null;
    }
  }

  @override
  Future<void> write(String server, String userId, E2eeKeys keys) async {
    final key = _key(server, userId);
    final value = jsonEncode(keys.toJson());
    await _store.write(key: key, value: value);
    // Refuse to go on with keys the keychain didn't keep.
    if (await _store.read(key: key) != value) {
      throw StateError('Key storage unavailable');
    }
  }

  @override
  Future<void> delete(String server, String userId) => _store.delete(key: _key(server, userId));
}

/// In memory, for tests.
class MemoryE2eeKeyStore implements E2eeKeyStore {
  final Map<String, E2eeKeys> keys = {};

  @override
  Future<E2eeKeys?> read(String server, String userId) async => keys['$server|$userId'];

  @override
  Future<void> write(String server, String userId, E2eeKeys k) async => keys['$server|$userId'] = k;

  @override
  Future<void> delete(String server, String userId) async => keys.remove('$server|$userId');
}
