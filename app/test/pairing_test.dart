import 'package:dropdrawer_app/l10n/l10n.dart';
import 'package:dropdrawer_app/models/models.dart';
import 'package:dropdrawer_app/services/drawer_window_service.dart';
import 'package:dropdrawer_app/state/drawer_controller.dart';
import 'package:dropdrawer_app/ui/pairing_dialogs.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Window extends DrawerWindowService {
  @override
  bool get isLinux => false;
  @override
  bool get isWindows => false;
  @override
  bool get supportsEdgeDrawer => false;
}

class _Controller extends DropDrawerController {
  final _window = _Window();
  @override
  DrawerWindowService get windowService => _window;

  int starts = 0;
  int polls = 0;
  bool approveAfterPolls = true;
  final approved = <Map<String, String>>[];
  final inspected = <Map<String, String>>[];

  @override
  Future<PairStart> startPairingSignIn(String url) async {
    starts++;
    return PairStart(
      id: 'id-$starts',
      pollKey: 'pk',
      approveKey: 'ak$starts',
      code: '12345$starts',
      expiresIn: 120,
    );
  }

  @override
  Future<bool> pollPairingSignIn(PairStart start) async {
    polls++;
    return approveAfterPolls && polls >= 2;
  }

  @override
  Future<PairInfo> inspectPairing(PairTarget target) async {
    inspected.add(target.toJson());
    if (target.toJson()['code'] == '000000') throw Exception('not found');
    return const PairInfo(
      deviceName: 'Office Mac',
      platform: 'macos',
      expiresIn: 90,
    );
  }

  @override
  Future<void> approvePairing(PairTarget target, {String? e2eePublicKey}) async =>
      approved.add(target.toJson());
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('pairing links round-trip and reject other schemes', () {
    const start = PairStart(
      id: 'abc',
      pollKey: 'p',
      approveKey: 'k+/=',
      code: '123456',
      expiresIn: 120,
    );
    final link = start.link('https://drawer.example/');
    expect(link, startsWith('dropdrawer://pair?'));
    final parsed = PairTarget.parseLink(link)!;
    expect(parsed.server, 'https://drawer.example');
    expect(parsed.toJson(), {'id': 'abc', 'approve_key': 'k+/='});
    expect(PairTarget.parseLink('https://evil.example/pair?id=a&s=b'), isNull);
    expect(PairTarget.code(' 12 34 56 ').toJson(), {'code': '123456'});
  });

  test('scanned links are approved only when signed in to the same server', () {
    final ctrl = _Controller();
    addTearDown(ctrl.dispose);
    ctrl.serverUrl = 'https://drawer.example';
    const start = PairStart(
      id: 'a',
      pollKey: 'p',
      approveKey: 'k',
      code: '123456',
      expiresIn: 120,
    );

    ctrl.receivePairLink(start.link('https://drawer.example'));
    expect(ctrl.pendingPairing, isNull);
    expect(ctrl.statusBanner, l10n.pairSignInFirst);

    ctrl.token = 'session';
    ctrl.receivePairLink(start.link('https://other.example'));
    expect(ctrl.pendingPairing, isNull);
    expect(ctrl.statusBanner, l10n.pairOtherServer);

    ctrl.receivePairLink('dropdrawer://share?id=a&s=k');
    expect(ctrl.pendingPairing, isNull);

    ctrl.receivePairLink(start.link('https://Drawer.example/'));
    expect(ctrl.takePendingPairing()?.toJson(), {
      'id': 'a',
      'approve_key': 'k',
    });
    expect(ctrl.pendingPairing, isNull);
  });

  testWidgets(
    'the new device shows a QR code and the code until it is approved',
    (tester) async {
      final ctrl = _Controller();
      addTearDown(ctrl.dispose);
      bool? result;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () async => result = await showPairingSignInDialog(
                context,
                ctrl,
                'https://drawer.example',
              ),
              child: const Text('open'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pump();
      await tester.pump();
      expect(find.byType(QrImageView), findsOneWidget);
      expect(find.text('123 451'), findsOneWidget);
      expect(find.text(l10n.pairScanWithSignedInDevice), findsOneWidget);
      await tester.pump(const Duration(seconds: 2));
      await tester.pump(const Duration(seconds: 2));
      await tester.pumpAndSettle();
      expect(result, isTrue);
      expect(ctrl.polls, 2);
    },
  );

  testWidgets('approving by code shows the device before letting it in', (
    tester,
  ) async {
    final ctrl = _Controller();
    addTearDown(ctrl.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => showApprovePairingDialog(context, ctrl),
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '000000');
    await tester.tap(find.text(l10n.pairContinue));
    await tester.pumpAndSettle();
    expect(find.text(l10n.pairCodeNotFound), findsOneWidget);
    expect(ctrl.approved, isEmpty);

    await tester.enterText(find.byType(TextField), '123456');
    await tester.tap(find.text(l10n.pairContinue));
    await tester.pumpAndSettle();
    expect(find.text(l10n.pairAllowDevice('Office Mac')), findsOneWidget);
    expect(ctrl.approved, isEmpty);
    await tester.tap(find.text(l10n.pairAllow));
    await tester.pumpAndSettle();
    expect(ctrl.approved, [
      {'code': '123456'},
    ]);
    expect(find.byType(AlertDialog), findsNothing);
  });
}
