import 'package:dropdrawer_app/l10n/l10n.dart';
import 'package:dropdrawer_app/services/drawer_window_service.dart';
import 'package:dropdrawer_app/state/drawer_controller.dart';
import 'package:dropdrawer_app/ui/pickup_dialogs.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Window extends DrawerWindowService {
  @override
  bool get isLinux => false;
  @override
  bool get supportsEdgeDrawer => false;
}

class _Controller extends DropDrawerController {
  final _window = _Window();
  @override
  DrawerWindowService get windowService => _window;

  final opened = <String>[];

  @override
  Future<(String, int)> createPickupCode(String shareCode) async =>
      ('042917', 600);

  @override
  Future<String?> openPickupCode(String code) async {
    opened.add(code);
    return code == '000000' ? l10n.pickupCodeNotFound : null;
  }
}

Future<void> _open(
  WidgetTester tester,
  void Function(BuildContext) show,
) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Builder(
        builder: (context) => TextButton(
          onPressed: () => show(context),
          child: const Text('open'),
        ),
      ),
    ),
  );
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('a share shows its pickup code and where to enter it', (
    tester,
  ) async {
    final c = _Controller()..serverUrl = 'https://drawer.example/';
    addTearDown(c.dispose);
    await _open(tester, (context) => showPickupCodeDialog(context, c, 'abc'));
    expect(find.text('042 917'), findsOneWidget);
    expect(
      find.text(l10n.pickupCodeHint(10, 'https://drawer.example/p')),
      findsOneWidget,
    );
  });

  testWidgets('entering a code opens it, or explains why not', (tester) async {
    final c = _Controller();
    addTearDown(c.dispose);
    await _open(tester, (context) => showEnterPickupCodeDialog(context, c));
    await tester.enterText(find.byType(TextField), '000000');
    await tester.tap(find.text(l10n.open));
    await tester.pumpAndSettle();
    expect(find.text(l10n.pickupCodeNotFound), findsOneWidget);

    await tester.enterText(find.byType(TextField), '042917');
    await tester.tap(find.text(l10n.open));
    await tester.pumpAndSettle();
    expect(c.opened, ['000000', '042917']);
    expect(find.byType(AlertDialog), findsNothing);
  });
}
