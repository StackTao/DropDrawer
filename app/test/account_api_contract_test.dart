import 'dart:convert';
import 'dart:io';

import 'package:dropdrawer_app/l10n/l10n.dart';
import 'package:dropdrawer_app/models/models.dart';
import 'package:dropdrawer_app/services/api_client.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  const base = 'https://drawer.example/subpath';
  const user = {'id': 'u', 'username': 'alice'};
  const session = {'token': 'test-session', 'user': user};
  const email = 'alice@example.test';
  const relay = 'https://relay.example';
  const google = 'https://accounts.google.com/auth';
  late ApiClient api;

  setUp(() => api = ApiClient(baseUrl: ' $base/// ', token: 'current'));

  // Check the actual request outside MockClient so even methods with a
  // catch-all fallback cannot swallow an assertion failure.
  Future<T> exchange<T>(
    String route,
    Future<T> Function() invoke, {
    Object? body,
    Object? reply,
    int status = 200,
  }) async {
    final sent = <http.Request>[];
    final before = api.token;
    try {
      return await http.runWithClient(
        invoke,
        () => MockClient((request) async {
          sent.add(request);
          return http.Response(
            status == 204 ? '' : jsonEncode(reply),
            status,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }),
      );
    } finally {
      final request = sent.single;
      final parts = route.split(' ');
      expect(request.method, parts.first);
      expect(request.url.toString(), '$base/api/${parts.last}');
      expect(request.headers['accept-language'], AppLocale.tag);
      expect(request.headers['authorization'], before == null ? null : 'Bearer $before');
      if (body != null) {
        expect(request.headers['content-type'], startsWith('application/json'));
        expect(jsonDecode(request.body), body);
      } else {
        expect(request.bodyBytes, isEmpty);
      }
    }
  }

  test('invitation registration trims codes, keeps passwords intact and stores session', () async {
    api.token = null;
    final config = await exchange(
      'GET auth/config',
      api.fetchAuthConfig,
      reply: {'registration_mode': 'invite_only', 'email_verification_required': true},
    );
    expect(config!.inviteCodeRequired, isTrue);
    expect(config.emailVerificationRequired, isTrue);
    await exchange(
      'POST auth/email/send-code',
      () => api.sendEmailCode(email: ' $email ', purpose: 'register'),
      body: {'email': email, 'purpose': 'register'},
      status: 204,
    );
    final result = await exchange(
      'POST auth/register',
      () => api.register(
        'alice',
        ' sample ',
        email: ' $email ',
        emailCode: ' 012345 ',
        inviteCode: ' invite ',
        acceptedTermsVersion: 'v2',
      ),
      body: {
        'username': 'alice',
        'password': ' sample ',
        'email': email,
        'email_code': '012345',
        'invite_code': 'invite',
        'accepted_terms_version': 'v2',
      },
      reply: session,
    );
    expect(result.$1, 'test-session');
    expect(result.$2.username, 'alice');
    expect(api.token, result.$1);
    await exchange('POST auth/me/terms', () => api.acceptTerms('v2'), body: {'version': 'v2'}, status: 204);
  });

  test('failed login keeps credentials unchanged and empty registration options are omitted', () async {
    api.token = null;
    const body = {'username': 'alice', 'password': 'sample'};
    await expectLater(
      exchange('POST auth/login', () => api.login('alice', 'sample'), body: body, status: 401),
      throwsA(isA<HttpException>()),
    );
    expect(api.token, isNull);
    final login = await exchange(
      'POST auth/login',
      () => api.login('alice', 'sample'),
      body: body,
      reply: session,
    );
    expect(login.$2.id, 'u');
    expect(api.token, 'test-session');
    api.token = null;
    await exchange(
      'POST auth/register',
      () => api.register('alice', 'sample', email: ' ', inviteCode: '', emailCode: ''),
      body: body,
      reply: session,
    );
  });

  test('reset, password rotation, binding and delete use distinct contracts', () async {
    api.token = null;
    await exchange(
      'POST auth/password/reset',
      () => api.resetPassword(email: ' $email ', code: ' 001122 ', newPassword: 'next'),
      body: {'email': email, 'code': '001122', 'new_password': 'next'},
      status: 204,
    );
    api.token = 'current';
    final me = await exchange(
      'GET auth/me',
      api.getAccountInfo,
      reply: {...user, 'google_linked': true, 'has_password': false},
    );
    expect(me!.googleLinked, isTrue);
    expect(me.hasPassword, isFalse);
    await exchange(
      'POST auth/me/password',
      () => api.changePassword(currentPassword: 'old', newPassword: 'next', deviceId: 'd'),
      body: {'current_password': 'old', 'new_password': 'next', 'device_id': 'd'},
      reply: session,
    );
    expect(api.token, 'test-session');
    await exchange(
      'POST auth/me/email/send-code',
      () => api.sendBindEmailCode(' $email '),
      body: {'email': email},
      status: 204,
    );
    final bound = await exchange(
      'POST auth/me/email/confirm',
      () => api.confirmBindEmail(email: ' $email ', code: ' 123456 ', currentPassword: 'next'),
      body: {'email': email, 'code': '123456', 'current_password': 'next'},
      reply: {...user, 'email': email, 'email_verified': true},
    );
    expect(bound.emailVerified, isTrue);
    expect(bound.email, email);
    await exchange(
      'POST auth/me/delete',
      () => api.deleteOwnAccount(password: '', confirmUsername: ' alice '),
      body: {'confirm_username': 'alice'},
      status: 204,
    );
  });

  test('Google sign-in keeps polling credentials in POST bodies and validates the redirect', () async {
    api.token = null;
    final start = await exchange(
      'POST auth/google/start',
      () => api.startGoogleSignIn(inviteCode: ' invite ', acceptedTermsVersion: 'v2'),
      body: {'invite_code': 'invite', 'accepted_terms_version': 'v2'},
      reply: {
        'authorization_url': google,
        'state': 'state',
        'poll_key': 'poll',
        'expires_in': 120,
        'confirmation_code': '123',
      },
    );
    expect(start.confirmationCode, '123');
    expect(start.url, google);
    Future<(String, UserProfile)?> poll() => api.pollGoogleSignIn(state: start.state, pollKey: start.pollKey);
    const body = {'state': 'state', 'poll_key': 'poll'};
    expect(await exchange('POST auth/google/poll', poll, body: body), isNull);
    expect(api.token, isNull);
    expect((await exchange('POST auth/google/poll', poll, body: body, reply: session))!.$2.id, 'u');
    expect(api.token, 'test-session');
    await expectLater(
      exchange(
        'POST auth/google/start',
        api.startGoogleSignIn,
        reply: {'authorization_url': 'https://other.example/auth'},
      ),
      throwsA(isA<HttpException>()),
    );
    await expectLater(
      exchange('POST auth/google/start', api.startGoogleSignIn, status: 503),
      throwsA(isA<HttpException>()),
    );
    api.baseUrl = 'http://drawer.example';
    await expectLater(api.startGoogleSignIn(), throwsA(isA<HttpException>()));
  });

  test('pair start and poll isolate the approval key and preserve the sealed key epoch', () async {
    api.token = null;
    final start = await exchange(
      'POST auth/pair/start',
      () => api.startPairing(deviceName: 'tablet', platform: 'ios', e2eePublicKey: 'public'),
      body: {'device_name': 'tablet', 'platform': 'ios', 'e2ee_public_key': 'public'},
      reply: {'id': 'p', 'poll_key': 'poll', 'approve_key': 'approve', 'code': '001234', 'expires_in': 120},
    );
    expect(start.code, '001234');
    expect(start.link(base), isNot(contains('poll')));
    const body = {'id': 'p', 'poll_key': 'poll'};
    expect(await exchange('POST auth/pair/poll', () => api.pollPairing(start), body: body), isNull);
    expect(api.token, isNull);
    final result = await exchange(
      'POST auth/pair/poll',
      () => api.pollPairing(start),
      body: body,
      reply: {...session, 'e2ee_sealed_key': 'sealed', 'e2ee_key_epoch': 9},
    );
    expect(result!.$3, 'sealed');
    expect(result.$4, 9);
    expect(api.token, 'test-session');
    await expectLater(
      exchange('POST auth/pair/poll', () => api.pollPairing(start), body: body, status: 410),
      throwsA(isA<PairingExpiredException>()),
    );
  });

  test('approval uses the scanned secret or the six-digit code and handles expiry', () async {
    final target = PairTarget.parseLink('dropdrawer://pair?id=p&s=approve')!;
    const body = {'id': 'p', 'approve_key': 'approve'};
    final info = await exchange(
      'POST auth/pair/inspect',
      () => api.inspectPairing(target),
      body: body,
      reply: {'device_name': 'tablet', 'platform': 'ios', 'e2ee_public_key': 'public', 'expires_in': 50},
    );
    expect(info.e2eePublicKey, 'public');
    await exchange(
      'POST auth/pair/approve',
      () => api.approvePairing(target, e2eeSealedKey: 'sealed', keyEpoch: 9),
      body: {...body, 'e2ee_sealed_key': 'sealed', 'e2ee_key_epoch': 9},
      status: 204,
    );
    final code = PairTarget.code('001 234');
    await expectLater(
      exchange(
        'POST auth/pair/inspect',
        () => api.inspectPairing(code),
        body: {'code': '001234'},
        status: 404,
      ),
      throwsA(isA<PairingExpiredException>()),
    );
    await expectLater(
      exchange(
        'POST auth/pair/approve',
        () => api.approvePairing(code),
        body: {'code': '001234'},
        status: 404,
      ),
      throwsA(isA<PairingExpiredException>()),
    );
  });

  test('device registration, scoped client config and push tokens encode reserved characters', () async {
    const device = {
      'name': 'tablet',
      'platform': 'ios',
      'iroh_node_id': 'node',
      'iroh_relay_url': relay,
      'direct_addrs': ['127.0.0.1:3210'],
    };
    const saved = {
      ...device,
      'id': 'd/1',
      'user_id': 'u',
      'online': true,
      'replica_items': ['item'],
    };
    final registered = await exchange(
      'POST devices',
      () => api.registerDevice(
        deviceId: 'd/1',
        name: 'tablet',
        platform: 'ios',
        irohNodeId: 'node',
        irohRelayUrl: relay,
        directAddrs: ['127.0.0.1:3210'],
        appVersion: '1.2.3',
      ),
      body: {...device, 'device_id': 'd/1', 'app_version': '1.2.3'},
      reply: saved,
    );
    expect(registered.irohNodeId, 'node');
    expect((await exchange('GET devices', api.listDevices, reply: [saved])).single.replicaItems, {'item'});
    final cfg = await exchange(
      'GET client/config?device_id=d%2F1',
      () => api.fetchClientConfig(deviceId: 'd/1'),
      reply: {'terms_outdated': true, 'sentry_dsn': 'https://public@errors.example/1'},
    );
    expect(cfg!.sentryDsn, 'https://public@errors.example/1');
    expect(cfg.termsOutdated, isTrue);
    final account = await exchange(
      'PUT client/relay',
      () => api.saveAccountRelay(relay),
      body: {'relay_url': relay},
      reply: {'account_p2p_relay_url': relay},
    );
    expect(account!.accountP2pRelayUrl, relay);
    await exchange(
      'PUT devices/d%2F1/push-token',
      () => api.registerPushToken(deviceId: 'd/1', provider: 'apns', pushToken: 'test-push'),
      body: {'provider': 'apns', 'token': 'test-push'},
      status: 204,
    );
    await exchange('DELETE devices/d%2F1/push-token', () => api.deletePushToken('d/1'), status: 204);
    const reports = [
      {'path': 'cloud', 'direction': 'send', 'outcome': 'ok', 'duration_ms': 15, 'bytes': 128},
    ];
    await exchange(
      'POST telemetry/transfers',
      () => api.reportTransfers(reports),
      body: {'reports': reports},
      status: 204,
    );
  });

  test('legacy servers omit unsupported config and account endpoints', () async {
    expect(await exchange('GET auth/config', api.fetchAuthConfig, status: 404), isNull);
    expect(await exchange('GET auth/config', api.fetchAuthConfig, status: 503), isNull);
    expect(await exchange('GET auth/me', api.getAccountInfo, status: 404), isNull);
    expect(await exchange('GET client/config', api.fetchClientConfig, status: 404), isNull);
    expect(
      await exchange(
        'PUT client/relay',
        () => api.saveAccountRelay(''),
        body: {'relay_url': ''},
        status: 405,
      ),
      isNull,
    );
  });

  test('storage operations keep team scope and encode backend IDs', () async {
    const backend = {'id': 'b/1', 'name': 'lab', 'kind': 'local', 'is_default': true};
    const config = {'kind': 'local', 'max_bytes': 1024};
    expect(await exchange('GET storage', api.listStorageBackends, reply: []), isEmpty);
    api.storageTeamId = 't/2';
    const query = '?space=team%3At%2F2';
    final result = await exchange(
      'POST storage$query',
      () => api.createStorageBackend(name: 'lab', config: config, isDefault: true),
      body: {'name': 'lab', 'config': config, 'is_default': true},
      reply: backend,
    );
    expect(result.isDefault, isTrue);
    final changed = await exchange(
      'PATCH storage/b%2F1$query',
      () => api.updateStorageBackend(result.id, name: 'new', config: config),
      body: {'name': 'new', 'config': config},
      reply: [
        {...backend, 'name': 'new'},
      ],
    );
    expect(changed.single.name, 'new');
    final defaults = await exchange(
      'PUT storage/b%2F1/default$query',
      () => api.setDefaultStorageBackend(result.id),
      reply: [backend],
    );
    expect(defaults.single.id, result.id);
    expect(
      await exchange(
        'GET storage/b%2F1$query',
        () => api.getStorageCapacity(result.id),
        reply: {'max_bytes': 1024},
      ),
      1024,
    );
    expect(
      await exchange(
        'POST storage/b%2F1/health$query',
        () => api.checkStorageHealth(result.id),
        reply: {'ok': false, 'message': 'offline'},
      ),
      (false, 'offline'),
    );
    await exchange('DELETE storage/b%2F1$query', () => api.deleteStorageBackend(result.id), status: 204);
  });

  test('Google Drive authorization and reconnect use the configured callback only', () async {
    const callback = '$base/api/oauth/google/callback';
    final auth = await exchange(
      'POST oauth/google/start',
      () => api.startGoogleOAuth(name: 'drive', clientId: 'id', clientSecret: 'test-only'),
      body: {
        'name': 'drive',
        'client_id': 'id',
        'client_secret': 'test-only',
        'folder_id': 'root',
        'is_default': true,
        'redirect_uri': callback,
      },
      reply: {'auth_url': google, 'confirmation_code': '12'},
    );
    expect(auth.confirmationCode, '12');
    final reconnected = await exchange(
      'POST storage/b%2F1/google/reauthorize',
      () => api.reconnectGoogleDrive('b/1'),
      body: {'redirect_uri': callback},
      reply: {'auth_url': google},
    );
    expect(reconnected.url, google);
    await expectLater(
      exchange(
        'POST storage/b%2F1/google/reauthorize',
        () => api.reconnectGoogleDrive('b/1'),
        body: {'redirect_uri': callback},
        reply: {'auth_url': 'https://bad@accounts.google.com/auth'},
      ),
      throwsA(isA<HttpException>()),
    );
  });
}
