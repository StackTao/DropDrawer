part of 'api_client.dart';

/// `/api/e2ee/*` (docs/E2EE.md §4.2). Bodies carry public keys and wrapped
/// keys only.
extension E2eeApi on ApiClient {
  Future<E2eeState> e2eeState() async => E2eeState.fromJson(
    await _teamCall('GET', '/api/e2ee/state') as Map<String, dynamic>,
  );

  Future<E2eeState> enableE2ee({
    required String deviceId,
    required String publicKey,
    required String wrappedAccountKey,
    required String recoveryWrappedKey,
  }) async => E2eeState.fromJson(
    await _teamCall('POST', '/api/e2ee/enable', {
      'device_id': deviceId,
      'public_key': publicKey,
      'wrapped_account_key': wrappedAccountKey,
      'recovery_wrapped_key': recoveryWrappedKey,
    }) as Map<String, dynamic>,
  );

  /// Registers [deviceId]'s public key, and with [wrappedAccountKey] its copy
  /// of the account key.
  Future<E2eeState> putE2eeDeviceKey(
    String deviceId, {
    required String publicKey,
    String? wrappedAccountKey,
    int? keyEpoch,
  }) async => E2eeState.fromJson(
    await _teamCall('PUT', '/api/e2ee/devices/${Uri.encodeComponent(deviceId)}', {
      'public_key': publicKey,
      'wrapped_account_key': ?wrappedAccountKey,
      // The server refuses a key from before a rotation.
      if (wrappedAccountKey != null) 'key_epoch': ?keyEpoch,
    }) as Map<String, dynamic>,
  );

  /// Every encrypted item's wrapped content key, to rotate the account key.
  Future<List<({String id, String keyId, String wrappedKey})>> e2eeItemKeys() async =>
      ((await _teamCall('GET', '/api/e2ee/items')) as List<dynamic>)
          .cast<Map<String, dynamic>>()
          .map((k) => (id: k['id'] as String, keyId: k['key_id'] as String, wrappedKey: k['wrapped_key'] as String))
          .toList();

  /// Replaces the account key in one step (docs/E2EE.md §3).
  Future<E2eeState> rotateE2ee({
    required int expectedEpoch,
    required String recoveryWrappedKey,
    required String rotationProof,
    required Map<String, String> devices,
    required Map<String, String> items,
  }) async => E2eeState.fromJson(
    await _teamCall('POST', '/api/e2ee/rotate', {
      'expected_epoch': expectedEpoch,
      'recovery_wrapped_key': recoveryWrappedKey,
      'rotation_proof': rotationProof,
      'devices': devices,
      'items': items,
    }) as Map<String, dynamic>,
  );
}
