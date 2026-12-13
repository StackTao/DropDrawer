import 'dart:convert';

import 'package:dropdrawer_app/l10n/l10n.dart';
import 'package:dropdrawer_app/services/api_client.dart';
import 'package:dropdrawer_app/services/drawer_window_service.dart';
import 'package:dropdrawer_app/state/drawer_controller.dart';
import 'package:dropdrawer_app/ui/preferences_view.dart';
import 'package:dropdrawer_app/ui/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Phone extends DrawerWindowService {
  @override
  bool get isLinux => false;
  @override
  bool get supportsEdgeDrawer => false;
  @override
  bool get isIOS => true;
  final modal = <bool>[];
  @override
  Future<void> setModalOpen(bool open) async => modal.add(open);
}

class _Controller extends DropDrawerController {
  final _window = _Phone();

  @override
  _Phone get windowService => _window;
  @override
  Future<String> getEffectiveDownloadDir() async => '/tmp/DropDrawer';
}

class _Account {
  _Account(this.tester, this.password, this.email);
  final WidgetTester tester;
  final bool password;
  final String? email;
  final controller = _Controller();
  final requests = <http.Request>[];
  bool failNext = false;

  Future<http.Response> handle(http.Request request) async {
    final profile = {
      'id': 'user1',
      'username': 'river',
      'email': email,
      'email_verified': email != null,
      'email_binding_available': true,
      'has_password': password,
      'google_linked': !password,
    };
    if (request.method == 'GET' && request.url.path == '/api/auth/me') {
      return http.Response(jsonEncode(profile), 200);
    }
    requests.add(request);
    if (failNext) {
      failNext = false;
      return http.Response('retry', 400);
    }
    final data = switch (request.url.path) {
      '/api/auth/me/password' => {'token': 'rotated', 'user': profile},
      '/api/auth/me/email/confirm' => {
        ...profile,
        'email': 'new@example.test',
        'email_verified': true,
      },
      '/api/auth/me/email/send-code' ||
      '/api/auth/me/delete' => <String, dynamic>{},
      _ => throw StateError('Unexpected request $request'),
    };
    return http.Response(jsonEncode(data), 200);
  }

  Future<void> show() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    addTearDown(controller.dispose);
    tester.view.physicalSize = const Size(450, 980);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    controller.token = 'fixture';
    controller.debugApi = ApiClient(
      baseUrl: 'https://drop.example.test',
      token: 'fixture',
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: UiDensity(
            touch: true,
            child: ListenableBuilder(
              listenable: controller,
              builder: (_, _) =>
                  PreferencesView(controller: controller, onBack: () {}),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('river'), findsOneWidget);
  }

  Future<void> submitFromKeyboard() async {
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
  }

  Future<void> tap(String label) async {
    await tester.tap(find.text(label).last);
    await tester.pumpAndSettle();
  }

  Finder get fields => find.descendant(
    of: find.byType(AlertDialog),
    matching: find.byType(TextField),
  );

  Future<void> enter(int index, String value) =>
      tester.enterText(fields.at(index), value);

  void expectRequest(String action, Map<String, String> body) {
    final req = requests.last;
    expect(req.method, 'POST');
    expect(req.url.path, '/api/auth/me/$action');
    expect(req.headers['Authorization'], 'Bearer fixture');
    expect(jsonDecode(req.body), body);
  }

  Future<void> reject(String label) async {
    failNext = true;
    await tap(label);
    expect(find.text('HTTP 400: retry'), findsOneWidget);
    expect(controller.token, 'fixture');
  }

  void closed() {
    expect(find.byType(AlertDialog), findsNothing);
    expect(controller.windowService.modal, [true, false]);
  }
}

void _accountTest(
  String title,
  Future<void> Function(_Account) run, {
  bool password = true,
  String? email,
}) {
  testWidgets(title, (tester) async {
    final account = _Account(tester, password, email);
    await http.runWithClient(() async {
      await account.show();
      await run(account);
    }, () => MockClient(account.handle));
  });
}

void main() {
  _accountTest(
    'change password validates locally and retries after rejection',
    (a) async {
      await a.tap(l10n.changePassword);
      expect(a.fields, findsNWidgets(3));
      expect(
        a.tester
            .widgetList<TextField>(a.fields)
            .every((field) => field.obscureText),
        isTrue,
      );
      await a.tap(l10n.save);
      expect(find.text(l10n.currentPassword), findsNWidgets(2));
      await a.enter(0, 'original');
      await a.enter(1, 'short');
      await a.tap(l10n.save);
      expect(find.text(l10n.newPasswordHint), findsWidgets);
      await a.enter(1, 'updated');
      await a.tap(l10n.save);
      expect(find.text(l10n.passwordsDoNotMatch), findsOneWidget);
      expect(a.requests, isEmpty);
      await a.enter(2, 'updated');
      await a.reject(l10n.save);
      await a.tap(l10n.save);
      a.closed();
      a.expectRequest('password', {
        'current_password': 'original',
        'new_password': 'updated',
      });
      expect(a.controller.token, 'rotated');
      expect(a.controller.statusBanner, l10n.passwordUpdated);
    },
  );

  _accountTest('first password needs no current password', (a) async {
    expect(find.text(l10n.googleAccountLinked), findsOneWidget);
    await a.tap(l10n.setPassword);
    expect(a.fields, findsNWidgets(2));
    await a.enter(0, 'updated');
    await a.enter(1, 'updated');
    await a.submitFromKeyboard();
    a.closed();
    a.expectRequest('password', {'new_password': 'updated'});
    expect(a.controller.accountInfo?.hasPassword, isTrue);
    expect(a.controller.statusBanner, l10n.passwordSetSuccess);
    expect(find.text(l10n.changePassword), findsOneWidget);
  }, password: false);

  _accountTest('bind email validates fields, throttles codes and retries', (
    a,
  ) async {
    await a.tap(l10n.bindEmail);
    await a.tap(l10n.sendCode);
    expect(find.text(l10n.emailAddressLabel), findsNWidgets(2));
    await a.enter(0, ' new@example.test ');
    await a.tap(l10n.save);
    expect(find.text(l10n.verificationCodeLabel), findsNWidgets(2));
    expect(a.requests, isEmpty);
    await a.reject(l10n.sendCode);
    await a.tap(l10n.sendCode);
    a.expectRequest('email/send-code', {'email': 'new@example.test'});
    expect(find.text(l10n.verificationCodeSent), findsOneWidget);
    expect(find.text(l10n.resendCodeCountdown(60)), findsOneWidget);
    await a.tester.pump(const Duration(seconds: 60));
    expect(find.text(l10n.sendCode), findsOneWidget);
    await a.enter(1, ' 123456 ');
    await a.submitFromKeyboard();
    expect(find.text(l10n.currentPassword), findsNWidgets(2));
    await a.enter(2, 'original');
    a.failNext = true;
    await a.submitFromKeyboard();
    expect(find.text('HTTP 400: retry'), findsOneWidget);
    await a.tap(l10n.save);
    a.closed();
    a.expectRequest('email/confirm', {
      'email': 'new@example.test',
      'code': '123456',
      'current_password': 'original',
    });
    expect(a.controller.user?.email, 'new@example.test');
    expect(a.controller.statusBanner, l10n.emailBoundSuccess);
    expect(find.text(l10n.emailVerifiedTag), findsOneWidget);
  });

  _accountTest(
    'changing a linked email starts with the current address',
    (a) async {
      await a.tap(l10n.changeEmail);
      expect(a.fields, findsNWidgets(2));
      expect(
        a.tester.widget<TextField>(a.fields.first).controller?.text,
        'old@example.test',
      );
      await a.enter(0, 'new@example.test');
      await a.enter(1, '123456');
      await a.tap(l10n.save);
      a.closed();
      a.expectRequest('email/confirm', {
        'email': 'new@example.test',
        'code': '123456',
      });
    },
    password: false,
    email: 'old@example.test',
  );

  _accountTest(
    'cancel while waiting to resend leaves the address intact',
    (a) async {
      await a.tap(l10n.changeEmail);
      await a.tap(l10n.sendCode);
      await a.tap(l10n.cancel);
      a.closed();
      await a.tester.pump(const Duration(seconds: 65));
      expect(a.requests, hasLength(1));
      expect(a.controller.accountInfo?.email, 'old@example.test');
    },
    email: 'old@example.test',
  );

  for (final password in [true, false]) {
    _accountTest(
      'delete confirms identity and clears session (hasPassword=$password)',
      (a) async {
        await a.tap(l10n.deleteAccount);
        expect(find.text(l10n.deleteAccountWarning), findsOneWidget);
        expect(a.tester.widget<TextField>(a.fields).obscureText, password);
        if (!password) {
          await a.enter(0, 'rivers');
          await a.submitFromKeyboard();
        }
        await a.tester.pump();
        expect(
          a.tester
              .widget<FilledButton>(
                find.widgetWithText(FilledButton, l10n.confirmDeleteAccount),
              )
              .onPressed,
          isNull,
        );
        expect(a.requests, isEmpty);
        await a.enter(0, password ? 'original' : ' river ');
        await a.tester.pump();
        await a.reject(l10n.confirmDeleteAccount);
        await a.tap(l10n.confirmDeleteAccount);
        a.closed();
        a.expectRequest(
          'delete',
          password ? {'password': 'original'} : {'confirm_username': 'river'},
        );
        expect(a.controller.token, isNull);
        expect(a.controller.user, isNull);
        expect(a.controller.statusBanner, l10n.accountDeletedBanner);
      },
      password: password,
    );
  }
}
