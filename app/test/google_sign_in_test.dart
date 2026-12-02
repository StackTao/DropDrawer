import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dropdrawer_app/services/drawer_window_service.dart';
import 'package:dropdrawer_app/state/drawer_controller.dart';
import 'package:flutter_test/flutter_test.dart';

class _LocalHttp extends HttpOverrides {}

class _Browser extends DrawerWindowService {
  // Linux CI runs these tests; keep the fake on the platform it models.
  @override
  bool get isLinux => false;
  @override
  Future<bool> openExternalUrl(String url) async =>
      Uri.parse(url).host == 'accounts.google.com';
}

class _Controller extends DropDrawerController {
  final _browser = _Browser();

  @override
  DrawerWindowService get windowService => _browser;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'Google poll resumes on foreground and retries a dropped socket',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final controller = _Controller();
      addTearDown(controller.dispose);
      addTearDown(() => server.close(force: true));

      final polls = <Object?>[];
      server.listen((request) async {
        final body = await utf8.decoder.bind(request).join();
        final response = request.response;
        response.headers.contentType = ContentType.json;
        if (request.uri.path == '/api/auth/google/start') {
          response.write(
            jsonEncode({
              'authorization_url':
                  'https://accounts.google.com/o/oauth2/v2/auth',
              'state': 'fixture-state',
              'poll_key': 'fixture-key',
              'expires_in': 10,
              'confirmation_code': '76543210',
            }),
          );
        } else if (request.uri.path == '/api/auth/google/poll') {
          polls.add(jsonDecode(body));
          if (polls.length == 1) {
            final socket = await response.detachSocket(writeHeaders: false);
            socket.destroy();
            return;
          }
          response.statusCode = HttpStatus.badRequest;
          response.write('{"error":"Authorization denied"}');
        }
        await response.close();
      });

      final browserOpened = Completer<void>();
      var foreground = false;
      final signIn = HttpOverrides.runWithHttpOverrides(
        () => controller.authenticateWithGoogle(
          url: 'http://127.0.0.1:${server.port}',
          isCancelled: () => false,
          canPoll: () => foreground,
          confirmDevice: (code) async => code == '76543210',
          onBrowserOpened: browserOpened.complete,
        ),
        _LocalHttp(),
      );
      final completed = expectLater(
        signIn,
        throwsA(
          isA<HttpException>().having(
            (error) => error.message,
            'message',
            contains('HTTP 400'),
          ),
        ),
      );

      await browserOpened.future.timeout(const Duration(seconds: 3));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(polls, isEmpty);
      foreground = true;
      await completed;
      expect(polls, [
        {'state': 'fixture-state', 'poll_key': 'fixture-key'},
        {'state': 'fixture-state', 'poll_key': 'fixture-key'},
      ]);
    },
  );
}
