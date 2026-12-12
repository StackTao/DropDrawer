import 'package:dropdrawer_app/l10n/l10n.dart';
import 'package:dropdrawer_app/models/models.dart';
import 'package:dropdrawer_app/services/drawer_window_service.dart';
import 'package:dropdrawer_app/state/drawer_controller.dart';
import 'package:dropdrawer_app/ui/login_screen.dart';
import 'package:dropdrawer_app/ui/terms_update_banner.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Window extends DrawerWindowService {
  @override
  bool get isLinux => false;
  @override
  bool get isIOS => false;
  @override
  bool get isAndroid => false;
  @override
  bool get isWindows => false;
  @override
  bool get supportsEdgeDrawer => false;
  @override
  Future<void> setLoginVisible(bool visible) async {}

  String? openedUrl;
  @override
  Future<bool> openExternalUrl(String url) async {
    openedUrl = url;
    return true;
  }
}

class _Controller extends DropDrawerController {
  _Controller(this._window, this.config);
  final _Window _window;
  final AuthPublicConfig config;
  final registrations = <String?>[];

  @override
  DrawerWindowService get windowService => _window;

  @override
  Future<AuthPublicConfig?> fetchServerAuthConfig(String url) async => config;

  @override
  Future<void> authenticate({
    required String url,
    required String username,
    required String password,
    required bool isRegister,
    String? email,
    String? emailCode,
    String? inviteCode,
    String? acceptedTermsVersion,
  }) async {
    registrations.add(acceptedTermsVersion);
  }

  final accepted = <String>[];
  @override
  Future<void> postTermsAcceptance(String version) async => accepted.add(version);
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({'server_url': 'https://drawer.example'}));

  test('auth config reads the server terms when present', () {
    final cfg = AuthPublicConfig.fromJson({
      'registration_mode': 'open',
      'terms': {'version': '2026-12', 'url': '/terms'},
    });
    expect(cfg.terms?.version, '2026-12');
    expect(cfg.terms?.resolve('https://drawer.example/'), 'https://drawer.example/terms');
    expect(
      const TermsInfo(version: '1', url: 'https://legal.example/t').resolve('https://drawer.example'),
      'https://legal.example/t',
    );
    expect(AuthPublicConfig.fromJson({'registration_mode': 'open'}).terms, isNull);
    expect(AuthPublicConfig.fromJson({'terms': {'version': ' '}}).terms, isNull);
  });

  testWidgets('sign-up waits for the terms checkbox and sends the accepted version', (tester) async {
    final window = _Window();
    final ctrl = _Controller(
      window,
      const AuthPublicConfig(terms: TermsInfo(version: '2026-12', url: '/terms')),
    );
    addTearDown(ctrl.dispose);
    await tester.pumpWidget(MaterialApp(home: LoginScreen(controller: ctrl)));
    await tester.tap(find.text(l10n.useYourOwnServer));
    await tester.pump();
    await tester.enterText(find.byType(TextField).first, 'https://drawer.example');
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pumpAndSettle();

    Future<void> tap(Finder target) async {
      await tester.ensureVisible(target);
      await tester.pumpAndSettle();
      await tester.tap(target);
      await tester.pumpAndSettle();
    }

    expect(find.text(l10n.termsOfService), findsNothing, reason: 'sign-in does not ask for consent');
    await tap(find.text(l10n.noAccountCreateOne));
    await tap(find.text(l10n.createAccountAndConnect));
    expect(ctrl.registrations, isEmpty);
    expect(find.text(l10n.acceptTermsFirst), findsOneWidget);

    await tap(find.text(l10n.termsOfService));
    expect(window.openedUrl, 'https://drawer.example/terms');

    await tap(find.byKey(const ValueKey('terms-checkbox')));
    await tap(find.text(l10n.createAccountAndConnect));
    expect(ctrl.registrations, ['2026-12']);
  });

  testWidgets('servers without terms show no checkbox', (tester) async {
    final ctrl = _Controller(_Window(), const AuthPublicConfig());
    addTearDown(ctrl.dispose);
    await tester.pumpWidget(MaterialApp(home: LoginScreen(controller: ctrl)));
    await tester.tap(find.text(l10n.useYourOwnServer));
    await tester.pump();
    await tester.enterText(find.byType(TextField).first, 'https://drawer.example');
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pumpAndSettle();
    await tester.tap(find.text(l10n.noAccountCreateOne));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('terms-checkbox')), findsNothing);
    final submit = find.text(l10n.createAccountAndConnect);
    await tester.ensureVisible(submit);
    await tester.tap(submit);
    await tester.pumpAndSettle();
    expect(ctrl.registrations, [null]);
  });

  test('client config carries the terms and whether this account accepted them', () {
    final cfg = ClientConfig.fromJson({
      'terms': {'version': 'v2', 'url': '/terms'},
      'terms_outdated': true,
    });
    expect(cfg.terms?.version, 'v2');
    expect(cfg.termsOutdated, isTrue);
    expect(ClientConfig.fromJson({}).termsOutdated, isFalse);
  });

  testWidgets('accounts that accepted older terms see a banner until they agree', (tester) async {
    final window = _Window();
    final ctrl = _Controller(window, const AuthPublicConfig());
    addTearDown(ctrl.dispose);
    ctrl.serverUrl = 'https://drawer.example';
    ctrl.clientConfig = ClientConfig.fromJson({
      'terms': {'version': 'v2', 'url': '/terms'},
      'terms_outdated': true,
    });
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: TermsUpdateBanner(controller: ctrl, mobile: false)),
    ));
    expect(find.text(l10n.termsUpdated), findsOneWidget);

    await tester.tap(find.text(l10n.termsView));
    expect(window.openedUrl, 'https://drawer.example/terms');

    await tester.tap(find.text(l10n.termsAgree));
    await tester.pumpAndSettle();
    expect(ctrl.accepted, ['v2']);
    expect(find.text(l10n.termsUpdated), findsNothing);
  });

  testWidgets('no banner without new terms', (tester) async {
    final ctrl = _Controller(_Window(), const AuthPublicConfig());
    addTearDown(ctrl.dispose);
    ctrl.clientConfig = ClientConfig.fromJson({'terms': {'version': 'v2'}, 'terms_outdated': false});
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: TermsUpdateBanner(controller: ctrl, mobile: true))));
    expect(find.text(l10n.termsUpdated), findsNothing);
  });
}
