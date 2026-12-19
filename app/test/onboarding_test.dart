import 'package:dropdrawer_app/l10n/l10n.dart';
import 'package:dropdrawer_app/models/models.dart';
import 'package:dropdrawer_app/services/drawer_window_service.dart';
import 'package:dropdrawer_app/state/drawer_controller.dart';
import 'package:dropdrawer_app/ui/login_screen.dart';
import 'package:dropdrawer_app/ui/onboarding/onboarding_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Window extends DrawerWindowService {
  @override
  bool get isLinux => false;
  @override
  bool get supportsEdgeDrawer => false;
  @override
  Future<void> setLoginVisible(bool visible) async {}
}

class _Controller extends DropDrawerController {
  final _window = _Window();
  @override
  DrawerWindowService get windowService => _window;
  @override
  Future<AuthPublicConfig?> fetchServerAuthConfig(String url) async =>
      url.contains('offline') ? null : const AuthPublicConfig();
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('onboarding shows once, before the first sign-in', () async {
    final c = _Controller();
    addTearDown(c.dispose);
    await c.loadOnboarding();
    expect(c.showOnboarding, isTrue);
    await c.finishOnboarding();
    expect(c.showOnboarding, isFalse);

    final again = _Controller();
    addTearDown(again.dispose);
    await again.loadOnboarding();
    expect(again.showOnboarding, isFalse);
  });

  testWidgets('three steps, then the app starts', (tester) async {
    final c = _Controller();
    addTearDown(c.dispose);
    await tester.runAsync(c.loadOnboarding);
    await tester.pumpWidget(MaterialApp(home: OnboardingScreen(controller: c)));
    expect(find.text(l10n.onboardingDropTitle), findsOneWidget);
    await tester.tap(find.text(l10n.next));
    await tester.pumpAndSettle();
    expect(find.text(l10n.onboardingDirectTitle), findsOneWidget);
    await tester.tap(find.text(l10n.next));
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      await tester.tap(find.text(l10n.getStarted));
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    expect(c.showOnboarding, isFalse);
  });

  testWidgets('the server address waits under Advanced on the default server', (
    tester,
  ) async {
    final c = _Controller();
    addTearDown(c.dispose);
    await tester.pumpWidget(MaterialApp(home: LoginScreen(controller: c)));
    expect(find.text(l10n.server), findsNothing);
    await tester.tap(find.text(l10n.useYourOwnServer));
    await tester.pump();
    expect(find.text(l10n.server), findsOneWidget);
  });

  testWidgets('a custom server keeps its address visible', (tester) async {
    final c = _Controller()..serverUrl = 'https://drawer.example';
    addTearDown(c.dispose);
    await tester.pumpWidget(MaterialApp(home: LoginScreen(controller: c)));
    expect(find.text(l10n.server), findsOneWidget);
  });

  testWidgets('custom server failure can be retried or reset', (tester) async {
    final c = _Controller()..serverUrl = 'https://offline.example';
    addTearDown(c.dispose);
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: LoginScreen(controller: c))));
    await tester.pumpAndSettle();
    expect(find.text(l10n.serverUnreachable), findsOneWidget);
    await tester.ensureVisible(find.text(l10n.serverRetry));
    await tester.tap(find.text(l10n.serverRetry));
    await tester.pumpAndSettle();
    await tester.tap(find.text(l10n.serverReset));
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pumpAndSettle();
    expect(find.text(l10n.server), findsNothing);
    expect(find.text(l10n.serverUnreachable), findsNothing);
  });

  test('server links from the admin dashboard', () {
    expect(
      DropDrawerController.serverFromLink(
        'dropdrawer://server?url=https%3A%2F%2Fdrawer.example%2F',
      ),
      'https://drawer.example',
    );
    expect(
      DropDrawerController.serverFromLink(
        'dropdrawer://server?url=javascript%3Aalert(1)',
      ),
      isNull,
    );
    expect(
      DropDrawerController.serverFromLink(
        'dropdrawer://pair?server=https://x&id=1&s=2',
      ),
      isNull,
    );
  });

  testWidgets('a scanned server link fills the sign-in form', (tester) async {
    final c = _Controller();
    addTearDown(c.dispose);
    await tester.pumpWidget(MaterialApp(home: LoginScreen(controller: c)));
    c.receivePairLink('dropdrawer://server?url=https%3A%2F%2Fdrawer.example');
    await tester.pump();
    expect(find.text(l10n.server), findsOneWidget);
    expect(find.text('https://drawer.example'), findsOneWidget);
  });

  test('a server link does not switch a signed-in account', () {
    final c = _Controller()..token = 'session';
    addTearDown(c.dispose);
    c.receivePairLink('dropdrawer://server?url=https%3A%2F%2Fdrawer.example');
    expect(c.serverUrl, DropDrawerController.defaultServerUrl);
    expect(c.statusBanner, l10n.serverLinkWhileSignedIn);
  });
}
