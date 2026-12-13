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
  }) async => E2eeState.fromJson(
    await _teamCall('PUT', '/api/e2ee/devices/${Uri.encodeComponent(deviceId)}', {
      'public_key': publicKey,
      'wrapped_account_key': ?wrappedAccountKey,
    }) as Map<String, dynamic>,
  );
}
