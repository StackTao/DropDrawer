import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

class SessionTokenStore {
  static const _store = FlutterSecureStorage(
    mOptions: MacOsOptions(accountName: 'DropDrawer', useDataProtectionKeyChain: false),
    aOptions: AndroidOptions(encryptedSharedPreferences: true),
  );
  static const _active = 'secure_session_key';
  static const _deleting = 'delete:';

  static String _key(SharedPreferences prefs) =>
      'session-${sha256.convert(utf8.encode(jsonEncode([prefs.getString('server_url'), prefs.getString('user_id')])))}';

  static Future<String?> restore(SharedPreferences prefs) async {
    if (prefs.getString(_active)?.startsWith(_deleting) == true) {
      await clear(prefs);
      return null;
    }
    final legacy = prefs.getString('auth_token');
    if (legacy != null) {
      await save(prefs, legacy);
      return legacy;
    }
    final key = _key(prefs);
    return prefs.getString(_active) == key ? await _store.read(key: key) : null;
  }

  static Future<void> save(SharedPreferences prefs, String token) async {
    if (prefs.getString(_active)?.startsWith(_deleting) == true) {
      await clear(prefs);
      if (prefs.containsKey(_active)) throw StateError('Session storage unavailable');
    }
    final key = _key(prefs);
    await _store.write(key: key, value: token);
    if (await _store.read(key: key) != token || !await prefs.setString(_active, key)) {
      throw StateError('Session storage unavailable');
    }
    if (prefs.containsKey('auth_token') && !await prefs.remove('auth_token')) {
      throw StateError('Session migration incomplete');
    }
  }

  static Future<void> clear(SharedPreferences prefs) async {
    await prefs.remove('auth_token');
    final ref = prefs.getString(_active);
    if (ref == null) return;
    final key = ref.startsWith(_deleting) ? ref.substring(_deleting.length) : ref;
    if (!await prefs.setString(_active, '$_deleting$key')) {
      throw StateError('Session could not be cleared');
    }
    try {
      await _store.delete(key: key);
    } on PlatformException {
      // Locked vault. The inactive marker prevents sign-in and retries deletion on launch.
      return;
    }
    await prefs.remove(_active);
  }
}
