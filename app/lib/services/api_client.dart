import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:http/retry.dart';
import 'package:mime/mime.dart';
import 'package:web_socket_channel/io.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../models/models.dart';
import '../models/billing.dart';
import '../models/teams.dart';
import '../l10n/l10n.dart';

part 'api_client_billing.dart';
part 'api_client_e2ee.dart';
part 'api_client_teams.dart';

/// Files larger than this skip pure-Dart client-side pre-hashing before
/// `/upload-plan` so multi-GB uploads start immediately without stalling at 0%
/// for a full disk read; the Rust server still computes SHA-256 while streaming.
const int maxClientPrehashBytes = 128 * 1024 * 1024;

Future<void> _sha256IsolateEntry((SendPort, String) args) async {
  final (replyPort, path) = args;
  final commands = ReceivePort();
  final ready = Completer<void>();
  var cancelled = false;
  commands.listen((message) {
    cancelled = message == true;
    if (!ready.isCompleted) ready.complete();
  });
  replyPort.send(commands.sendPort);

  String? result;
  try {
    await ready.future;
    if (!cancelled) {
      final chunks = StreamIterator(File(path).openRead());
      Stream<List<int>> readChunks() async* {
        while (!cancelled && await chunks.moveNext()) {
          if (cancelled) break;
          yield chunks.current;
        }
      }

      try {
        final digest = await sha256.bind(readChunks()).first;
        if (!cancelled) result = digest.toString();
      } finally {
        // Wait for the file stream to release its handle before replying.
        await chunks.cancel();
      }
    }
  } finally {
    commands.close();
  }
  Isolate.exit(replyPort, result);
}

Future<String> _computeFileSha256Cancellable(
  String path,
  TransferCancelToken? cancelToken,
) {
  bool isCancelled() => cancelToken?.isCancelled ?? false;
  if (isCancelled()) return Future.error(TransferCancelledException());

  final events = ReceivePort();
  final result = Completer<String>();
  SendPort? commands;
  cancelToken?.attach(() => commands?.send(true));
  events.listen((message) {
    if (message is SendPort) {
      commands = message;
      // The worker waits for this reply before attempting to open the file.
      message.send(isCancelled());
      return;
    }

    events.close();
    commands = null;
    if (isCancelled()) {
      result.completeError(TransferCancelledException());
    } else if (message is String) {
      result.complete(message);
    } else if (message is List && message.length == 2) {
      result.completeError(
        Exception('${message[0]}'),
        StackTrace.fromString('${message[1]}'),
      );
    } else {
      result.completeError(StateError('Hash worker exited without a result'));
    }
  });

  // Return the future while the worker is starting so callers can subscribe
  // before a cancellation is reported.
  unawaited(
    Isolate.spawn(
      _sha256IsolateEntry,
      (events.sendPort, path),
      onError: events.sendPort,
    ).then<void>(
      (_) {},
      onError: (Object error, StackTrace stack) {
        events.close();
        result.completeError(
          isCancelled() ? TransferCancelledException() : error,
          stack,
        );
      },
    ),
  );
  return result.future;
}

class TransferCancelledException implements Exception {
  @override
  String toString() => l10n.transferCanceled;
}

class TransferCancelToken {
  bool _cancelled = false;
  final List<void Function()> _listeners = [];

  bool get isCancelled => _cancelled;

  void attach(void Function() onCancel) {
    if (_cancelled) {
      try {
        onCancel();
      } catch (_) {}
      return;
    }
    _listeners.add(onCancel);
  }

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    final callbacks = List<void Function()>.of(_listeners);
    _listeners.clear();
    for (final fn in callbacks) {
      try {
        fn();
      } catch (_) {}
    }
  }
}

class ApiClient {
  String baseUrl;
  String? token;

  ApiClient({required this.baseUrl, this.token});

  String get _cleanBase => baseUrl.trim().replaceAll(RegExp(r'/+$'), '');

  /// A server-relative path from an API response, resolved against this
  /// server. The bearer token goes with these requests, so a value such as
  /// `@evil.example/x` or `//evil.example/x` must never change the host.
  Uri _serverPath(String path) {
    final base = Uri.parse(_cleanBase);
    final uri = Uri.parse('$_cleanBase$path');
    if (!path.startsWith('/') ||
        path.startsWith('//') ||
        uri.scheme != base.scheme ||
        uri.host != base.host ||
        uri.port != base.port) {
      throw const FormatException('The server returned an unexpected path');
    }
    return uri;
  }

  Map<String, String> _headers({bool json = true}) => {
        'Accept-Language': AppLocale.tag,
        if (json) 'Content-Type': 'application/json',
        if (token != null) 'Authorization': 'Bearer $token',
      };

  Future<AuthPublicConfig?> fetchAuthConfig() async {
    try {
      final resp = await http
          .get(Uri.parse('$_cleanBase/api/auth/config'), headers: _headers(json: false))
          .timeout(const Duration(seconds: 6));
      if (resp.statusCode == 404) return null;
      _check(resp);
      return AuthPublicConfig.fromJson(
        jsonDecode(resp.body) as Map<String, dynamic>,
      );
    } catch (_) {
      return null;
    }
  }

  Future<void> sendEmailCode({
    required String email,
    required String purpose,
  }) async {
    final resp = await http.post(
      Uri.parse('$_cleanBase/api/auth/email/send-code'),
      headers: _headers(),
      body: jsonEncode({'email': email.trim(), 'purpose': purpose}),
    );
    _check(resp);
  }

  Future<void> resetPassword({
    required String email,
    required String code,
    required String newPassword,
  }) async {
    final resp = await http.post(
      Uri.parse('$_cleanBase/api/auth/password/reset'),
      headers: _headers(),
      body: jsonEncode({
        'email': email.trim(),
        'code': code.trim(),
        'new_password': newPassword,
      }),
    );
    _check(resp);
  }

  Future<(String, UserProfile)> register(
    String username,
    String password, {
    String? email,
    String? emailCode,
    String? inviteCode,
    String? acceptedTermsVersion,
  }) async {
    final resp = await http.post(
      Uri.parse('$_cleanBase/api/auth/register'),
      headers: _headers(),
      body: jsonEncode({
        'username': username,
        'password': password,
        if (email != null && email.trim().isNotEmpty) 'email': email.trim(),
        if (emailCode != null && emailCode.trim().isNotEmpty)
          'email_code': emailCode.trim(),
        if (inviteCode != null && inviteCode.trim().isNotEmpty)
          'invite_code': inviteCode.trim(),
        'accepted_terms_version': ?acceptedTermsVersion,
      }),
    );
    _check(resp);
    final data = jsonDecode(resp.body) as Map<String, dynamic>;
    token = data['token'] as String;
    return (token!, UserProfile.fromJson(data['user'] as Map<String, dynamic>));
  }

  Future<(String, UserProfile)> login(String username, String password) async {
    final resp = await http.post(
      Uri.parse('$_cleanBase/api/auth/login'),
      headers: _headers(),
      body: jsonEncode({'username': username, 'password': password}),
    );
    _check(resp);
    final data = jsonDecode(resp.body) as Map<String, dynamic>;
    token = data['token'] as String;
    return (token!, UserProfile.fromJson(data['user'] as Map<String, dynamic>));
  }

  Future<({String url, String state, String pollKey, int expiresIn, String? confirmationCode})>
      startGoogleSignIn({String? inviteCode, String? acceptedTermsVersion}) async {
    final server = Uri.parse(_cleanBase);
    final loopback = const ['localhost', '127.0.0.1', '::1'].contains(
      server.host,
    );
    if (server.scheme != 'https' && !(server.scheme == 'http' && loopback)) {
      throw HttpException(l10n.googleSignInRequiresAnHttps);
    }
    final trimmedInvite = inviteCode?.trim() ?? '';
    final start = {
      if (trimmedInvite.isNotEmpty) 'invite_code': trimmedInvite,
      'accepted_terms_version': ?acceptedTermsVersion,
    };
    final response = await http
        .post(
          Uri.parse('$_cleanBase/api/auth/google/start'),
          headers: _headers(json: start.isNotEmpty),
          body: start.isNotEmpty ? jsonEncode(start) : null,
        )
        .timeout(const Duration(seconds: 10));
    if (response.statusCode == 404 || response.statusCode == 503) {
      throw HttpException(l10n.googleSignInIsNotEnabled);
    }
    _check(response);
    final data = jsonDecode(response.body) as Map<String, dynamic>;
    final url = Uri.parse(data['authorization_url'] as String);
    if (url.scheme != 'https' ||
        url.host != 'accounts.google.com' ||
        url.userInfo.isNotEmpty) {
      throw HttpException(l10n.theServerReturnedAnInvalidGoogle);
    }
    return (
      url: url.toString(),
      state: data['state'] as String,
      pollKey: data['poll_key'] as String,
      confirmationCode: data['confirmation_code'] as String?,
      expiresIn: data['expires_in'] as int,
    );
  }

  Future<(String, UserProfile)?> pollGoogleSignIn({
    required String state,
    required String pollKey,
  }) async {
    final response = await http
        .post(
          Uri.parse('$_cleanBase/api/auth/google/poll'),
          headers: _headers(),
          body: jsonEncode({'state': state, 'poll_key': pollKey}),
        )
        .timeout(const Duration(seconds: 10));
    _check(response);
    final data = jsonDecode(response.body) as Map<String, dynamic>?;
    if (data == null) return null;
    token = data['token'] as String;
    return (token!, UserProfile.fromJson(data['user'] as Map<String, dynamic>));
  }

  Future<PairStart> startPairing({
    required String deviceName,
    required String platform,
    String? e2eePublicKey,
  }) async {
    final response = await http
        .post(
          Uri.parse('$_cleanBase/api/auth/pair/start'),
          headers: _headers(),
          body: jsonEncode({
            'device_name': deviceName,
            'platform': platform,
            'e2ee_public_key': ?e2eePublicKey,
          }),
        )
        .timeout(const Duration(seconds: 10));
    _check(response);
    return PairStart.fromJson(jsonDecode(response.body) as Map<String, dynamic>);
  }

  /// `null` while waiting for approval; throws [PairingExpiredException] once
  /// the request is gone. The third value is the encryption account key
  /// sealed to this device, when the approver handed it over.
  Future<(String, UserProfile, String?, int)?> pollPairing(PairStart start) async {
    final response = await http
        .post(
          Uri.parse('$_cleanBase/api/auth/pair/poll'),
          headers: _headers(),
          body: jsonEncode({'id': start.id, 'poll_key': start.pollKey}),
        )
        .timeout(const Duration(seconds: 10));
    if (response.statusCode == 410) throw const PairingExpiredException();
    _check(response);
    final data = jsonDecode(response.body) as Map<String, dynamic>?;
    if (data == null) return null;
    token = data['token'] as String;
    return (
      token!,
      UserProfile.fromJson(data['user'] as Map<String, dynamic>),
      data['e2ee_sealed_key'] as String?,
      data['e2ee_key_epoch'] as int? ?? 1,
    );
  }

  Future<PairInfo> inspectPairing(PairTarget target) async {
    final response = await http
        .post(
          Uri.parse('$_cleanBase/api/auth/pair/inspect'),
          headers: _headers(),
          body: jsonEncode(target.toJson()),
        )
        .timeout(const Duration(seconds: 10));
    if (response.statusCode == 404) throw const PairingExpiredException();
    _check(response);
    return PairInfo.fromJson(jsonDecode(response.body) as Map<String, dynamic>);
  }

  Future<void> approvePairing(PairTarget target, {String? e2eeSealedKey, int? keyEpoch}) async {
    final response = await http
        .post(
          Uri.parse('$_cleanBase/api/auth/pair/approve'),
          headers: _headers(),
          body: jsonEncode({...target.toJson(), 'e2ee_sealed_key': ?e2eeSealedKey, 'e2ee_key_epoch': ?keyEpoch}),
        )
        .timeout(const Duration(seconds: 10));
    if (response.statusCode == 404) throw const PairingExpiredException();
    _check(response);
  }

  /// Self-service account summary (`GET /api/auth/me`). Returns `null` on
  /// older servers without the endpoint.
  Future<AccountInfo?> getAccountInfo() async {
    final resp = await http
        .get(Uri.parse('$_cleanBase/api/auth/me'), headers: _headers(json: false))
        .timeout(const Duration(seconds: 10));
    if (resp.statusCode == 404) return null;
    _check(resp);
    return AccountInfo.fromJson(jsonDecode(resp.body) as Map<String, dynamic>);
  }

  Future<(String, UserProfile)> changePassword({
    String? currentPassword,
    required String newPassword,
    String? deviceId,
  }) async {
    final resp = await http
        .post(
          Uri.parse('$_cleanBase/api/auth/me/password'),
          headers: _headers(),
          body: jsonEncode({
            if (currentPassword != null && currentPassword.isNotEmpty)
              'current_password': currentPassword,
            'new_password': newPassword,
            // The server keeps this device's live connection and closes the others.
            'device_id': ?deviceId,
          }),
        )
        .timeout(const Duration(seconds: 15));
    _check(resp);
    final data = jsonDecode(resp.body) as Map<String, dynamic>;
    token = data['token'] as String;
    return (token!, UserProfile.fromJson(data['user'] as Map<String, dynamic>));
  }

  Future<void> sendBindEmailCode(String email) async {
    final resp = await http
        .post(
          Uri.parse('$_cleanBase/api/auth/me/email/send-code'),
          headers: _headers(),
          body: jsonEncode({'email': email.trim()}),
        )
        .timeout(const Duration(seconds: 15));
    _check(resp);
  }

  Future<AccountInfo> confirmBindEmail({
    required String email,
    required String code,
    String? currentPassword,
  }) async {
    final resp = await http
        .post(
          Uri.parse('$_cleanBase/api/auth/me/email/confirm'),
          headers: _headers(),
          body: jsonEncode({
            'email': email.trim(),
            'code': code.trim(),
            if (currentPassword != null && currentPassword.isNotEmpty)
              'current_password': currentPassword,
          }),
        )
        .timeout(const Duration(seconds: 15));
    _check(resp);
    return AccountInfo.fromJson(jsonDecode(resp.body) as Map<String, dynamic>);
  }

  Future<void> deleteOwnAccount({
    String? password,
    String? confirmUsername,
  }) async {
    final resp = await http
        .post(
          Uri.parse('$_cleanBase/api/auth/me/delete'),
          headers: _headers(),
          body: jsonEncode({
            if (password != null && password.isNotEmpty) 'password': password,
            if (confirmUsername != null && confirmUsername.trim().isNotEmpty)
              'confirm_username': confirmUsername.trim(),
          }),
        )
        .timeout(const Duration(seconds: 30));
    _check(resp);
  }

  Future<DeviceInfo> registerDevice({
    String? deviceId,
    required String name,
    required String platform,
    String? irohNodeId,
    String? irohRelayUrl,
    List<String> directAddrs = const [],
    String? appVersion,
  }) async {
    final resp = await http.post(
      Uri.parse('$_cleanBase/api/devices'),
      headers: _headers(),
      body: jsonEncode({
        'device_id': deviceId,
        'name': name,
        'platform': platform,
        'iroh_node_id': irohNodeId,
        'iroh_relay_url': irohRelayUrl,
        'direct_addrs': directAddrs,
        'app_version': ?appVersion,
      }),
    );
    _check(resp);
    return DeviceInfo.fromJson(jsonDecode(resp.body) as Map<String, dynamic>);
  }

  /// Feature switches and announcement for this account. `null` when the
  /// server predates the endpoint (everything is then allowed).
  Future<ClientConfig?> fetchClientConfig({String? deviceId}) async {
    final query = deviceId == null ? '' : '?device_id=${Uri.encodeQueryComponent(deviceId)}';
    // The node chooses its relay at startup. Retry a transient failure once
    // within the original deadline before falling back to public relays.
    final client = RetryClient(
      http.Client(),
      retries: 1,
      when: (response) => const {502, 503, 504}.contains(response.statusCode),
      whenError: (error, _) => error is SocketException || error is http.ClientException,
    );
    try {
      final resp = await client
          .get(Uri.parse('$_cleanBase/api/client/config$query'), headers: _headers())
          .timeout(const Duration(seconds: 10));
      if (resp.statusCode == 404) return null;
      _check(resp);
      return ClientConfig.fromJson(jsonDecode(resp.body) as Map<String, dynamic>);
    } finally {
      client.close();
    }
  }

  /// Records that this account accepts the server's current terms.
  Future<void> acceptTerms(String version) async {
    final resp = await http
        .post(
          Uri.parse('$_cleanBase/api/auth/me/terms'),
          headers: _headers(),
          body: jsonEncode({'version': version}),
        )
        .timeout(const Duration(seconds: 10));
    _check(resp);
  }

  /// Older servers only support a device-local preference.
  Future<ClientConfig?> saveAccountRelay(String relayUrl) async {
    final response = await http.put(
      Uri.parse('$_cleanBase/api/client/relay'),
      headers: _headers(),
      body: jsonEncode({'relay_url': relayUrl}),
    ).timeout(const Duration(seconds: 10));
    if (response.statusCode == 404 || response.statusCode == 405) return null;
    _check(response);
    return ClientConfig.fromJson(jsonDecode(response.body) as Map<String, dynamic>);
  }

  /// Registers this device's push token so the server can notify it while the
  /// app is in the background.
  Future<void> registerPushToken({
    required String deviceId,
    required String provider,
    required String pushToken,
  }) async {
    final resp = await http
        .put(
          Uri.parse('$_cleanBase/api/devices/${Uri.encodeComponent(deviceId)}/push-token'),
          headers: _headers(),
          body: jsonEncode({'provider': provider, 'token': pushToken}),
        )
        .timeout(const Duration(seconds: 10));
    _check(resp);
  }

  /// Anonymous transfer outcomes for the server's statistics.
  Future<void> reportTransfers(List<Map<String, dynamic>> reports) async {
    final resp = await http
        .post(
          Uri.parse('$_cleanBase/api/telemetry/transfers'),
          headers: _headers(),
          body: jsonEncode({'reports': reports}),
        )
        .timeout(const Duration(seconds: 10));
    _check(resp);
  }

  Future<void> deletePushToken(String deviceId) async {
    final resp = await http
        .delete(
          Uri.parse('$_cleanBase/api/devices/${Uri.encodeComponent(deviceId)}/push-token'),
          headers: _headers(json: false),
        )
        .timeout(const Duration(seconds: 10));
    _check(resp);
  }

  Future<List<DeviceInfo>> listDevices() async {
    final resp = await http.get(
      Uri.parse('$_cleanBase/api/devices'),
      headers: _headers(),
    );
    _check(resp);
    return (jsonDecode(resp.body) as List<dynamic>)
        .map((e) => DeviceInfo.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  /// [deviceId] leaves out items sent only to other devices; [teamId] lists
  /// that team's drawer instead of the account's own.
  Future<List<DrawerItem>> listItems({String? deviceId, String? teamId}) async {
    final query = (deviceId == null ? '' : '?device_id=${Uri.encodeQueryComponent(deviceId)}') +
        _spaceQuery(teamId, first: deviceId == null);
    final resp = await http.get(
      Uri.parse('$_cleanBase/api/drawer/items$query'),
      headers: _headers(),
    );
    _check(resp);
    final list = jsonDecode(resp.body) as List<dynamic>;
    return list
        .map((e) => DrawerItem.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  Future<DrawerItem> createItem({
    required String deviceId,
    required String kind,
    required String name,
    required int size,
    String? mimeType,
    String? blake3Hash,
    String? textContent,
    String? thumbnailBase64,
    required String transferMode,
    String? storageBackendId,
    int? ttlHours,
    String? idempotencyKey,
    List<String> targetDeviceIds = const [],
    String? teamId,
    ItemEncryption? encryption,
  }) async {
    final resp = await http.post(
      Uri.parse('$_cleanBase/api/drawer/items${_spaceQuery(teamId)}'),
      headers: {..._headers(), 'Idempotency-Key': ?idempotencyKey},
      body: jsonEncode({
        'device_id': deviceId,
        'kind': kind,
        'name': name,
        'size': size,
        'mime_type': mimeType,
        'blake3_hash': blake3Hash,
        'text_content': textContent,
        'thumbnail_base64': thumbnailBase64,
        'transfer_mode': transferMode,
        'storage_backend_id': storageBackendId,
        'ttl_hours': ttlHours,
        if (targetDeviceIds.isNotEmpty) 'target_device_ids': targetDeviceIds,
        'encryption': ?encryption?.toJson(),
      }),
    );
    _check(resp);
    return DrawerItem.fromJson(jsonDecode(resp.body) as Map<String, dynamic>);
  }

  Future<Map<String, dynamic>> deliverDesktopFile({
    required String device, required String name, required int size,
    required String hash, required Stream<List<int>> bytes, required TransferCancelToken cancel,
  }) async {
    final key = sha256.convert([...utf8.encode(name), 0,
      for (var i = 0; i < hash.length; i += 2) int.parse(hash.substring(i, i + 2), radix: 16),
    ]).toString();
    var item = await createItem(deviceId: device, kind: 'file', name: name, size: size,
        mimeType: lookupMimeType(name), transferMode: 'cloud_cached', idempotencyKey: key);
    final id = item.id;
    final cached = item.cloudReady;
    if (cancel.isCancelled) throw TransferCancelledException();
    if (cached) {
      await bytes.drain<void>();
    } else {
      final client = _createHttpClient();
      cancel.attach(() => client.close(force: true));
      try {
        final put = await client.putUrl(_serverPath('/api/drawer/items/$id/upload'));
        put.followRedirects = false;
        _headers(json: false).forEach(put.headers.set);
        put.headers.contentType = ContentType.binary;
        put.contentLength = size;
        await put.addStream(bytes);
        final response = await put.close();
        final body = await response.transform(utf8.decoder).join();
        if (response.statusCode < 200 || response.statusCode >= 300) throw HttpException('HTTP ${response.statusCode}');
        item = DrawerItem.fromJson(jsonDecode(body) as Map<String, dynamic>);
      } finally {
        client.close(force: true);
      }
    }
    if (cancel.isCancelled) throw TransferCancelledException();
    final plan = await getDownloadPlan(id, requesterDeviceId: device, cancelToken: cancel);
    if (item.id != id || !item.cloudReady || item.size != size || plan.itemId != id ||
        plan.cloud?.contentSha256 != hash || (plan.cloud?.url.isEmpty ?? true)) {
      throw const FormatException('Unverified cloud copy');
    }
    return {'item_id': id, 'name': name, 'size': size, 'sha256': hash,
      'cloud_ready': true, 'already_available': cached, 'expires_at': item.expiresAt?.toIso8601String()};
  }

  Future<void> deleteItem(String itemId) async {
    final resp = await http.delete(
      Uri.parse('$_cleanBase/api/drawer/items/$itemId'),
      headers: _headers(),
    );
    _check(resp);
  }

  Future<({List<String> deletedIds, List<String> failedIds})> batchDeleteItems({
    List<String> itemIds = const [],
    bool clearAll = false,
    String? teamId,
  }) async {
    final resp = await http.post(
      Uri.parse('$_cleanBase/api/drawer/items/batch-delete${_spaceQuery(teamId)}'),
      headers: _headers(),
      body: jsonEncode({
        'item_ids': itemIds,
        'clear_all': clearAll,
      }),
    );
    _check(resp);
    final data = jsonDecode(resp.body) as Map<String, dynamic>;
    return (
      deletedIds: (data['item_ids'] as List<dynamic>).cast<String>(),
      failedIds:
          (data['failed_item_ids'] as List<dynamic>?)?.cast<String>() ?? const [],
    );
  }

  Future<DrawerItem> uploadItemFile({
    required String itemId,
    required File file,
    String? storageBackendId,
    void Function(int sent, int total)? onProgress,
    void Function()? onAwaitingConfirmation,
    TransferCancelToken? cancelToken,
    int maxPrehashBytes = maxClientPrehashBytes,
  }) async {
    if (cancelToken?.isCancelled ?? false) {
      throw TransferCancelledException();
    }
    final total = await file.length();
    final contentSha256 = total <= maxPrehashBytes
        ? await _computeFileSha256Cancellable(file.path, cancelToken)
        : null;
    if (cancelToken?.isCancelled ?? false) {
      throw TransferCancelledException();
    }

    final plan = await _postJsonCancellable(
      Uri.parse('$_cleanBase/api/drawer/items/$itemId/upload-plan'),
      {
        'storage_backend_id': storageBackendId,
        'content_sha256': contentSha256,
        'size': total,
      },
      cancelToken,
    );
    final strategy = plan['strategy'] as String;

    if (strategy == 'already_cached') {
      return DrawerItem.fromJson(plan['item'] as Map<String, dynamic>);
    }

    if (strategy == 'direct_presigned_put') {
      final putUrl = plan['url'] as String;
      final extraHeaders = <String, String>{};
      for (final pair in (plan['headers'] as List<dynamic>? ?? const [])) {
        final list = pair as List<dynamic>;
        extraHeaders[list[0].toString()] = list[1].toString();
      }
      await _streamPutFile(
        Uri.parse(putUrl),
        file,
        extraHeaders,
        total,
        onProgress,
        onAwaitingConfirmation,
        cancelToken,
      );

      final confirmed = await _postJsonCancellable(
        Uri.parse('$_cleanBase/api/drawer/items/$itemId/confirm-upload'),
        {
          'storage_backend_id': plan['storage_backend_id'],
          'remote_key': plan['remote_key'],
          'size': total,
          'content_sha256': contentSha256,
        },
        cancelToken,
      );
      return DrawerItem.fromJson(confirmed);
    } else {
      final relUrl = plan['url'] as String;
      final targetUri = _serverPath(relUrl);
      final bodyStr = await _streamPutFile(
        targetUri,
        file,
        {..._headers(json: false), 'Content-Type': 'application/octet-stream'},
        total,
        onProgress,
        onAwaitingConfirmation,
        cancelToken,
      );
      return DrawerItem.fromJson(jsonDecode(bodyStr) as Map<String, dynamic>);
    }
  }

  Future<Map<String, dynamic>> _postJsonCancellable(
    Uri uri,
    Map<String, dynamic> payload,
    TransferCancelToken? cancelToken,
  ) async {
    if (cancelToken?.isCancelled ?? false) {
      throw TransferCancelledException();
    }
    final client = _createHttpClient();
    cancelToken?.attach(() => client.close(force: true));
    try {
      final req = await client.postUrl(uri);
      _headers().forEach((k, v) => req.headers.set(k, v));
      final bytes = utf8.encode(jsonEncode(payload));
      req.contentLength = bytes.length;
      req.add(bytes);
      final resp = await req.close();
      final body = await resp.transform(utf8.decoder).join();
      if (cancelToken?.isCancelled ?? false) {
        throw TransferCancelledException();
      }
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        throw HttpException('HTTP ${resp.statusCode}: $body');
      }
      return jsonDecode(body) as Map<String, dynamic>;
    } catch (e) {
      if (cancelToken?.isCancelled ?? false) {
        throw TransferCancelledException();
      }
      rethrow;
    } finally {
      client.close();
    }
  }

  HttpClient _createHttpClient() {
    final client = HttpClient();
    client.findProxy = (uri) {
      if (uri.host == '127.0.0.1' || uri.host == 'localhost') {
        return 'DIRECT';
      }
      return HttpClient.findProxyFromEnvironment(uri);
    };
    return client;
  }

  Future<String> _streamPutFile(
    Uri uri,
    File file,
    Map<String, String> headers,
    int total,
    void Function(int sent, int total)? onProgress,
    void Function()? onAwaitingConfirmation,
    TransferCancelToken? cancelToken,
  ) async {
    final client = _createHttpClient();
    final cancelCompleter = Completer<Never>();
    final controller = StreamController<List<int>>();
    StreamSubscription<List<int>>? fileSub;

    cancelToken?.attach(() {
      unawaited(fileSub?.cancel());
      if (!controller.isClosed) {
        controller.addError(TransferCancelledException());
        unawaited(controller.close());
      }
      client.close(force: true);
      if (!cancelCompleter.isCompleted) {
        cancelCompleter.completeError(TransferCancelledException());
      }
    });
    // Prevent unhandled async error if cancel completes after upload finishes.
    unawaited(cancelCompleter.future.then<void>((_) {}, onError: (_) {}));

    HttpClientRequest? req;
    try {
      if (cancelToken?.isCancelled ?? false) {
        throw TransferCancelledException();
      }
      req = await Future.any<HttpClientRequest>([
        client.putUrl(uri),
        cancelCompleter.future,
      ]);
      // Observe req.done so forced closes never leak unhandled async errors and
      // early HTTP error responses (e.g. 413/500/502) can be read on reset.
      final reqDone = req.done;
      unawaited(reqDone.then<void>((_) {}, onError: (_) {}));

      headers.forEach((k, v) => req!.headers.set(k, v));
      req.contentLength = total;

      var sent = 0;
      fileSub = file.openRead().listen(
        (chunk) {
          if (cancelToken?.isCancelled ?? false) {
            unawaited(fileSub?.cancel());
            if (!controller.isClosed) {
              controller.addError(TransferCancelledException());
              unawaited(controller.close());
            }
            return;
          }
          sent += chunk.length;
          if (sent < total) onProgress?.call(sent, total);
          controller.add(chunk);
        },
        onError: (Object err, StackTrace st) {
          if (!controller.isClosed) {
            controller.addError(err, st);
            unawaited(controller.close());
          }
        },
        onDone: () {
          if (!controller.isClosed) unawaited(controller.close());
        },
        cancelOnError: true,
      );
      controller.onPause = () => fileSub?.pause();
      controller.onResume = () => fileSub?.resume();
      controller.onCancel = () => fileSub?.cancel();

      await Future.any<void>([
        req.addStream(controller.stream).then((_) => req!.flush()),
        cancelCompleter.future,
      ]);
      if (cancelToken?.isCancelled ?? false) {
        throw TransferCancelledException();
      }
      onAwaitingConfirmation?.call();
      final resp = await Future.any<HttpClientResponse>([
        req.close(),
        cancelCompleter.future,
      ]);
      final body = await Future.any<String>([
        resp.transform(utf8.decoder).join(),
        cancelCompleter.future,
      ]);
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        throw HttpException('Upload failed (${resp.statusCode}): $body');
      }
      return body;
    } catch (e) {
      if (cancelToken?.isCancelled ?? false) {
        throw TransferCancelledException();
      }
      // If the server or reverse proxy rejected the upload mid-stream (e.g.
      // 413 Payload Too Large or 500) before resetting the socket, surface the
      // actual HTTP response instead of an opaque "Connection reset by peer".
      if (req != null && e is! HttpException) {
        try {
          final earlyResp = await req.done.timeout(
            const Duration(milliseconds: 300),
          );
          final earlyBody = await earlyResp
              .transform(utf8.decoder)
              .join()
              .timeout(const Duration(milliseconds: 500));
          if (earlyResp.statusCode >= 400) {
            throw HttpException(
              'Upload failed (${earlyResp.statusCode}): $earlyBody',
            );
          }
        } on HttpException {
          rethrow;
        } catch (_) {}
      }
      rethrow;
    } finally {
      unawaited(fileSub?.cancel());
      if (!controller.isClosed) unawaited(controller.close());
      client.close(force: cancelToken?.isCancelled ?? false);
    }
  }

  Future<DownloadPlan> getDownloadPlan(
    String itemId, {
    required String requesterDeviceId,
    bool preferReplica = true,
    TransferCancelToken? cancelToken,
  }) async {
    final uri = Uri.parse(
      '$_cleanBase/api/drawer/items/$itemId/download-plan?prefer_replica=$preferReplica&requester_device_id=${Uri.encodeQueryComponent(requesterDeviceId)}',
    );
    if (cancelToken?.isCancelled ?? false) throw TransferCancelledException();
    final client = http.Client();
    cancelToken?.attach(client.close);
    try {
      final resp = await client.get(uri, headers: _headers()).timeout(const Duration(seconds: 30));
      if (cancelToken?.isCancelled ?? false) throw TransferCancelledException();
      _check(resp);
      return DownloadPlan.fromJson(jsonDecode(resp.body) as Map<String, dynamic>);
    } catch (_) {
      if (cancelToken?.isCancelled ?? false) throw TransferCancelledException();
      rethrow;
    } finally {
      client.close();
    }
  }

  Future<String> downloadFromCloud({
    required CloudDownloadInfo cloud,
    required String destPath,
    int? expectedSize,
    void Function(int received, int total)? onProgress,
    TransferCancelToken? cancelToken,
  }) async {
    final uri = cloud.isDirectUrl
        ? Uri.parse(cloud.url)
        : _serverPath(cloud.url);
    const idleTimeout = Duration(seconds: 30);
    final client = _createHttpClient()..connectionTimeout = idleTimeout;
    cancelToken?.attach(() => client.close(force: true));
    IOSink? sink;
    Directory? staging;
    try {
      if (cancelToken?.isCancelled ?? false) {
        throw TransferCancelledException();
      }
      final req = await client.getUrl(uri);
      if (!cloud.isDirectUrl && token != null) {
        req.headers.set('Authorization', 'Bearer $token');
        req.headers.set('Accept-Language', AppLocale.tag);
      }
      final resp = await req.close().timeout(idleTimeout);
      // No Range was requested. A 206 response is not a complete copy.
      if (resp.statusCode != HttpStatus.ok) {
        throw HttpException('Cloud download failed (${resp.statusCode})');
      }
      final total = resp.contentLength > 0 ? resp.contentLength : 0;
      final outFile = File(destPath);
      await outFile.parent.create(recursive: true);
      staging = await outFile.parent.createTemp('.dropdrawer-');
      final partial = File('${staging.path}/download.part');
      sink = partial.openWrite();
      var received = 0;
      await for (final chunk in resp.timeout(idleTimeout)) {
        if (cancelToken?.isCancelled ?? false) {
          throw TransferCancelledException();
        }
        sink.add(chunk);
        received += chunk.length;
        onProgress?.call(received, total);
      }
      await sink.flush();
      await sink.close();
      sink = null;
      if (cancelToken?.isCancelled ?? false) throw TransferCancelledException();
      if (expectedSize != null && received != expectedSize) {
        throw FormatException(l10n.cloudChecksumMismatch);
      }
      if (cloud.contentSha256 case final expected?) {
        final actual = await _computeFileSha256Cancellable(partial.path, cancelToken);
        if (actual != expected) throw FormatException(l10n.cloudChecksumMismatch);
        if (cancelToken?.isCancelled ?? false) throw TransferCancelledException();
      }
      // Staging is on the same volume. A failed replacement preserves the destination.
      await partial.rename(destPath);
      return destPath;
    } catch (e) {
      try {
        await sink?.close();
      } catch (_) {}
      if (cancelToken?.isCancelled ?? false) {
        throw TransferCancelledException();
      }
      rethrow;
    } finally {
      client.close(force: true);
      try {
        if (staging != null && await staging.exists()) {
          await staging.delete(recursive: true);
        }
      } catch (_) {}
    }
  }

  // ---- Public Share Links ----

  Future<ShareLinkInfo> createShareLink({
    required String itemId,
    String? passcode,
    int? expiresHours,
    int? maxDownloads,
    Map<String, dynamic>? e2ee,
  }) async {
    final resp = await http.post(
      Uri.parse('$_cleanBase/api/drawer/items/$itemId/share'),
      headers: _headers(),
      body: jsonEncode({
        'passcode': (passcode != null && passcode.trim().isNotEmpty)
            ? passcode.trim()
            : null,
        'expires_hours': expiresHours,
        'max_downloads': maxDownloads,
        'e2ee': ?e2ee,
      }),
    );
    _check(resp);
    return ShareLinkInfo.fromJson(
      jsonDecode(resp.body) as Map<String, dynamic>,
    );
  }

  Future<ShareLinkInfo> createBatchShareLink({
    required List<String> itemIds,
    String? title,
    String? passcode,
    int? expiresHours,
    int? maxDownloads,
    Map<String, dynamic>? e2ee,
  }) async {
    final resp = await http.post(
      Uri.parse('$_cleanBase/api/shares'),
      headers: _headers(),
      body: jsonEncode({
        'item_ids': itemIds,
        'title': (title != null && title.trim().isNotEmpty) ? title.trim() : null,
        'passcode': (passcode != null && passcode.trim().isNotEmpty)
            ? passcode.trim()
            : null,
        'expires_hours': expiresHours,
        'max_downloads': maxDownloads,
        'e2ee': ?e2ee,
      }),
    );
    _check(resp);
    return ShareLinkInfo.fromJson(
      jsonDecode(resp.body) as Map<String, dynamic>,
    );
  }

  Future<List<ShareLinkInfo>> listShareLinks() async {
    final resp = await http.get(
      Uri.parse('$_cleanBase/api/shares'),
      headers: _headers(),
    );
    _check(resp);
    final list = jsonDecode(resp.body) as List<dynamic>;
    return list
        .map((e) => ShareLinkInfo.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  /// A one-time 6-digit code for the share; returns (code, seconds valid).
  Future<(String, int)> createPickupCode(String shareCode) async {
    final resp = await http.post(
      Uri.parse('$_cleanBase/api/shares/${Uri.encodeComponent(shareCode)}/pickup-code'),
      headers: _headers(),
    );
    _check(resp);
    final data = jsonDecode(resp.body) as Map<String, dynamic>;
    return (data['pickup_code'] as String, (data['expires_in'] as num?)?.toInt() ?? 600);
  }

  /// The share path (`/s/…`) behind a pickup code; `null` when it is unknown,
  /// expired or used. Throws on rate limiting and other errors.
  Future<String?> redeemPickupCode(String code) async {
    final resp = await http.post(
      Uri.parse('$_cleanBase/api/pickup'),
      headers: _headers(),
      body: jsonEncode({'code': code}),
    );
    if (resp.statusCode == 404) return null;
    _check(resp);
    final path = (jsonDecode(resp.body) as Map<String, dynamic>)['share_path'] as String? ?? '';
    return path.startsWith('/s/') ? path : null;
  }

  Future<void> deleteShareLink(String code) async {
    final resp = await http.delete(
      Uri.parse('$_cleanBase/api/shares/$code'),
      headers: _headers(),
    );
    _check(resp);
  }

  // ---- Storage Backends ----

  /// When set, storage calls act on this team's backends (`?space=team:<id>`).
  String? storageTeamId;

  String get _storageSpace => storageTeamId == null
      ? ''
      : '?space=${Uri.encodeQueryComponent('team:$storageTeamId')}';

  Future<List<StorageBackendSummary>> listStorageBackends() async {
    final resp = await http.get(
      Uri.parse('$_cleanBase/api/storage$_storageSpace'),
      headers: _headers(),
    );
    return _decodeStorageBackends(resp);
  }

  Future<StorageBackendSummary> createStorageBackend({
    required String name,
    required Map<String, dynamic> config,
    bool isDefault = false,
  }) async {
    final resp = await http.post(
      Uri.parse('$_cleanBase/api/storage$_storageSpace'),
      headers: _headers(),
      body: jsonEncode({
        'name': name,
        'config': config,
        'is_default': isDefault,
      }),
    );
    _check(resp);
    return StorageBackendSummary.fromJson(
        jsonDecode(resp.body) as Map<String, dynamic>);
  }

  Future<int?> getStorageCapacity(String id) async {
    final resp = await http.get(
      Uri.parse('$_cleanBase/api/storage/${Uri.encodeComponent(id)}$_storageSpace'),
      headers: _headers(),
    );
    _check(resp);
    return (jsonDecode(resp.body) as Map<String, dynamic>)['max_bytes'] as int?;
  }

  Future<List<StorageBackendSummary>> updateStorageBackend(
    String id, {
    required String name,
    required Map<String, dynamic> config,
  }) async {
    final resp = await http.patch(
      Uri.parse('$_cleanBase/api/storage/${Uri.encodeComponent(id)}$_storageSpace'),
      headers: _headers(),
      body: jsonEncode({'name': name, 'config': config}),
    );
    return _decodeStorageBackends(resp);
  }

  Future<List<StorageBackendSummary>> setDefaultStorageBackend(String id) async {
    final resp = await http.put(
      Uri.parse('$_cleanBase/api/storage/${Uri.encodeComponent(id)}/default$_storageSpace'),
      headers: _headers(),
    );
    return _decodeStorageBackends(resp);
  }

  List<StorageBackendSummary> _decodeStorageBackends(http.Response resp) {
    _check(resp);
    return (jsonDecode(resp.body) as List<dynamic>)
        .map((entry) => StorageBackendSummary.fromJson(entry as Map<String, dynamic>))
        .toList();
  }

  Future<void> deleteStorageBackend(String id) async {
    final resp = await http.delete(
      Uri.parse('$_cleanBase/api/storage/${Uri.encodeComponent(id)}$_storageSpace'),
      headers: _headers(),
    );
    _check(resp);
  }

  Future<(bool, String)> checkStorageHealth(String id) async {
    final resp = await http.post(
      Uri.parse('$_cleanBase/api/storage/${Uri.encodeComponent(id)}/health$_storageSpace'),
      headers: _headers(),
    );
    _check(resp);
    final data = jsonDecode(resp.body) as Map<String, dynamic>;
    return (data['ok'] as bool? ?? false, data['message'] as String? ?? '');
  }

  Future<({String url, String? confirmationCode})> startGoogleOAuth({
    required String name,
    required String clientId,
    required String clientSecret,
    String folderId = 'root',
    bool isDefault = true,
  }) async {
    final redirectUri = '$_cleanBase/api/oauth/google/callback';
    final resp = await http.post(
      Uri.parse('$_cleanBase/api/oauth/google/start'),
      headers: _headers(),
      body: jsonEncode({
        'name': name,
        'client_id': clientId,
        'client_secret': clientSecret,
        'folder_id': folderId,
        'is_default': isDefault,
        'redirect_uri': redirectUri,
      }),
    );
    return _googleAuthorization(resp);
  }

  Future<({String url, String? confirmationCode})> reconnectGoogleDrive(String id) async {
    final resp = await http.post(
      Uri.parse('$_cleanBase/api/storage/${Uri.encodeComponent(id)}/google/reauthorize'),
      headers: _headers(),
      body: jsonEncode({'redirect_uri': '$_cleanBase/api/oauth/google/callback'}),
    );
    return _googleAuthorization(resp);
  }

  ({String url, String? confirmationCode}) _googleAuthorization(http.Response resp) {
    _check(resp);
    final data = jsonDecode(resp.body) as Map<String, dynamic>;
    final url = Uri.parse(data['auth_url'] as String);
    if (url.scheme != 'https' ||
        url.host != 'accounts.google.com' ||
        url.userInfo.isNotEmpty) {
      throw HttpException(l10n.theServerReturnedAnInvalidGoogle);
    }
    return (url: url.toString(), confirmationCode: data['confirmation_code'] as String?);
  }

  WebSocketChannel connectWebSocket(String deviceId) {
    final wsBase = _cleanBase
        .replaceFirst(RegExp(r'^https://'), 'wss://')
        .replaceFirst(RegExp(r'^http://'), 'ws://');
    // The JWT goes in a header, not the URL, so proxies do not log it.
    final uri = Uri.parse(
      '$wsBase/ws?device_id=${Uri.encodeQueryComponent(deviceId)}',
    );
    return IOWebSocketChannel.connect(
      uri,
      headers: {
        'Authorization': 'Bearer ${token ?? ''}',
        'Accept-Language': AppLocale.tag,
      },
      pingInterval: const Duration(seconds: 20),
      connectTimeout: const Duration(seconds: 10),
    );
  }

  void _check(http.Response resp) {
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      throw HttpException('HTTP ${resp.statusCode}: ${resp.body}');
    }
  }
}
