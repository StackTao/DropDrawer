/// End-to-end encryption records (docs/E2EE.md §4).
library;

/// How an item's content is encrypted. The server stores it; only devices
/// holding the account key can open [wrappedKey].
class ItemEncryption {
  final String scheme;
  final int chunkSize;
  final int keyEpoch;
  final String wrappedKey;
  final String keyId;
  final int plainSize;

  const ItemEncryption({
    this.scheme = 'dde1',
    required this.chunkSize,
    required this.keyEpoch,
    required this.wrappedKey,
    required this.keyId,
    required this.plainSize,
  });

  factory ItemEncryption.fromJson(Map<String, dynamic> json) => ItemEncryption(
    scheme: json['scheme'] as String? ?? '',
    chunkSize: (json['chunk_size'] as num?)?.toInt() ?? 0,
    keyEpoch: (json['key_epoch'] as num?)?.toInt() ?? 0,
    wrappedKey: json['wrapped_key'] as String? ?? '',
    keyId: json['key_id'] as String? ?? '',
    plainSize: (json['plain_size'] as num?)?.toInt() ?? 0,
  );

  Map<String, dynamic> toJson() => {
    'scheme': scheme,
    'chunk_size': chunkSize,
    'key_epoch': keyEpoch,
    'wrapped_key': wrappedKey,
    'key_id': keyId,
    'plain_size': plainSize,
  };
}

/// One device's record in `GET /api/e2ee/state`.
class E2eeDeviceKey {
  final String deviceId;
  final String deviceName;
  final String publicKey;

  /// The account key sealed to [publicKey]; null while it waits for approval.
  final String? wrappedAccountKey;

  const E2eeDeviceKey({
    required this.deviceId,
    required this.deviceName,
    required this.publicKey,
    this.wrappedAccountKey,
  });

  bool get waiting => wrappedAccountKey == null;

  factory E2eeDeviceKey.fromJson(Map<String, dynamic> json) => E2eeDeviceKey(
    deviceId: json['device_id'] as String? ?? '',
    deviceName: json['device_name'] as String? ?? '',
    publicKey: json['public_key'] as String? ?? '',
    wrappedAccountKey: json['wrapped_account_key'] as String?,
  );
}

/// The account's end-to-end encryption state.
class E2eeState {
  final bool enabled;
  final int keyEpoch;
  final String? recoveryWrappedKey;
  final List<E2eeDeviceKey> devices;

  const E2eeState({
    this.enabled = false,
    this.keyEpoch = 0,
    this.recoveryWrappedKey,
    this.devices = const [],
  });

  factory E2eeState.fromJson(Map<String, dynamic> json) => E2eeState(
    enabled: json['enabled'] == true,
    keyEpoch: (json['key_epoch'] as num?)?.toInt() ?? 0,
    recoveryWrappedKey: json['recovery_wrapped_key'] as String?,
    devices: (json['devices'] as List<dynamic>? ?? const [])
        .map((e) => E2eeDeviceKey.fromJson(e as Map<String, dynamic>))
        .toList(),
  );
}

/// What this device can do with end-to-end encryption right now.
enum E2eeStatus {
  /// The native library or the server doesn't support it.
  unavailable,

  /// The account hasn't turned it on.
  off,

  /// On for the account, but this device doesn't have the key yet: it waits
  /// for another device to approve it, or for the recovery code.
  locked,

  /// This device holds the account key.
  ready,
}
