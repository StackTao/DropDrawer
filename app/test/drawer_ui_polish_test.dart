import 'dart:async';
import 'dart:convert';
import 'dart:ui' as ui;

import 'package:dropdrawer_app/l10n/l10n.dart';
import 'package:dropdrawer_app/models/models.dart';
import 'package:dropdrawer_app/services/drawer_window_service.dart';
import 'package:dropdrawer_app/state/drawer_controller.dart';
import 'package:dropdrawer_app/ui/drawer_screen.dart';
import 'package:dropdrawer_app/ui/item_preview_view.dart';
import 'package:dropdrawer_app/ui/login_screen.dart';
import 'package:dropdrawer_app/ui/transfer_status_row.dart';
import 'package:dropdrawer_app/ui/phone_page.dart';
import 'package:dropdrawer_app/ui/preferences_view.dart';
import 'package:dropdrawer_app/ui/storage_settings_view.dart';
import 'package:dropdrawer_app/ui/theme.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:super_drag_and_drop/super_drag_and_drop.dart';

class _FakeWindowService extends DrawerWindowService {
  // Linux CI runs these tests; keep the fake on the platform it models.
  @override
  bool get isLinux => false;
  final loginVisibility = <bool>[];
  @override
  Future<void> setLoginVisible(bool visible) async => loginVisibility.add(visible);

  String? openedUrl;
  @override
  Future<bool> openExternalUrl(String url) async {
    openedUrl = url;
    return true;
  }
  final bool mobile;
  final bool windows;

  _FakeWindowService({this.mobile = false, this.windows = false});

  @override
  bool get isIOS => mobile;
  @override
  bool get isAndroid => false;
  @override
  bool get isWindows => windows;
  @override
  bool get supportsEdgeDrawer => windows;
}

class _TestController extends DropDrawerController {
  final DrawerWindowService _window;
  final List<String> deleted = [];
  final List<String> addedTexts = [];

  _TestController(this._window);

  @override
  DrawerWindowService get windowService => _window;

  @override
  Future<String> getEffectiveDownloadDir() async => '/tmp/DropDrawer';

  @override
  Future<AuthPublicConfig?> fetchServerAuthConfig(String url) async =>
      const AuthPublicConfig(
        emailVerificationRequired: true,
        emailPasswordResetEnabled: true,
      );

  @override
  Future<void> refreshShareLinks() async {}

  @override
  Future<void> refreshStorageBackends() async {}

  @override
  Future<void> addTextToDrawer(String text) async {
    addedTexts.add(text);
  }

  @override
  Future<void> deleteItem(String itemId) async {
    deleted.add(itemId);
    items.removeWhere((e) => e.id == itemId);
    notifyListeners();
  }

  @override
  Future<void> batchDeleteItems(List<String> ids) async {
    deleted.addAll(ids);
    items.removeWhere((e) => ids.contains(e.id));
    notifyListeners();
  }
}

class _LoginController extends _TestController {
  _LoginController(super.window);
  final finished = Completer<void>();

  @override
  Future<AuthPublicConfig?> fetchServerAuthConfig(String url) async => null;

  @override
  Future<void> authenticateWithGoogle({
    required String url,
    required bool Function() isCancelled,
    required bool Function() canPoll,
    required void Function() onBrowserOpened,
    Future<bool> Function(String code)? confirmDevice,
    String? inviteCode,
    String? acceptedTermsVersion,
  }) async {
    if (!await confirmDevice!('00123456')) return;
    onBrowserOpened();
    await finished.future;
  }
}

class _FakeDropSession extends DropSession {
  @override
  final List<DropItem> items;
  @override
  final Set<DropOperation> allowedOperations;

  _FakeDropSession(
    this.items, {
    this.allowedOperations = const {DropOperation.copy},
  });

  @override
  Listenable get onDisposed => ChangeNotifier();
}

Future<String> _pngBase64() async {
  final recorder = ui.PictureRecorder();
  ui.Canvas(recorder).drawColor(const ui.Color(0xff3366ff), ui.BlendMode.src);
  final image = await recorder.endRecording().toImage(4, 4);
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  return base64Encode(data!.buffer.asUint8List());
}

DrawerItem _item(
  String id, {
  String kind = 'file',
  String? name,
  String? text,
  String? thumbnail,
  bool online = true,
  bool cloud = false,
}) {
  return DrawerItem(
    id: id,
    userId: 'u1',
    ownerDeviceId: 'other-device',
    ownerDeviceName: 'Studio MacBook Pro.local',
    ownerOnline: online,
    ownerDirectAddrs: const [],
    kind: kind,
    name: name ?? '$id-一个相当长的文件名称用于测试省略效果.pdf',
    size: 123456,
    textContent: text,
    thumbnailBase64: thumbnail,
    transferMode: cloud ? 'hybrid' : 'p2p_only',
    storageBackendName: cloud ? 'Server Local Disk' : null,
    cloudReady: cloud,
    createdAt: DateTime.now().subtract(const Duration(minutes: 5)),
  );
}

Future<_TestController> _pumpPhone(
  WidgetTester tester, {
  List<DrawerItem> items = const [],
  double textScale = 1.0,
  TargetPlatform platform = TargetPlatform.android,
}) async {
  tester.view.physicalSize = const Size(390 * 3, 844 * 3);
  tester.view.devicePixelRatio = 3;
  addTearDown(tester.view.reset);
  final ctrl = _TestController(_FakeWindowService(mobile: true));
  ctrl.user = UserProfile(id: 'u1', username: 'alice');
  ctrl.token = 'tok';
  ctrl.items.addAll(items);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(
        mobile: true,
        android: platform == TargetPlatform.android,
      ).copyWith(platform: platform),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(
          textScaler: TextScaler.linear(textScale),
        ),
        child: child!,
      ),
      home: AnimatedBuilder(
        animation: ctrl,
        builder: (_, _) => ctrl.isLoggedIn
            ? DrawerScreen(controller: ctrl)
            : const Text('signed out'),
      ),
    ),
  );
  await tester.pump();
  addTearDown(ctrl.dispose);
  return ctrl;
}

void main() {
  testWidgets('locked drawer rows do not offer to copy placeholder text', (tester) async {
    final locked = DrawerItem.fromJson({
      'id': 'locked',
      'user_id': 'u1',
      'owner_device_id': 'other',
      'kind': 'text',
      'name': 'encrypted',
      'text_content': 'sealed',
      'encryption': {'plain_size': 4},
      'created_at': '2026-01-01T00:00:00Z',
    });
    await _pumpPhone(tester, items: [locked]);
    expect(find.text(l10n.e2eeLockedItem), findsWidgets);
    expect(find.byTooltip(l10n.copyText), findsNothing);
    expect(find.text('sealed'), findsNothing);
  });

  TestWidgetsFlutterBinding.ensureInitialized();

  group('phone layout', () {
    for (final (platform, scale) in [
      (TargetPlatform.android, 1.0),
      (TargetPlatform.android, 1.3),
      (TargetPlatform.iOS, 1.0),
      (TargetPlatform.iOS, 1.3),
    ]) {
      testWidgets('lays out without overflow on ${platform.name} at text scale $scale', (tester) async {
        final thumb = await tester.runAsync(_pngBase64);
        final ctrl = await _pumpPhone(
          tester,
          textScale: scale,
          platform: platform,
          items: [
            _item('img', name: 'Design preview.png', thumbnail: thumb, cloud: true),
            _item('note', kind: 'text', name: 'Meeting notes',
                text: '第一行会议纪要内容\n第二行：下周一前完成移动端适配与拖入动画优化'),
            _item('pdf', online: false),
          ],
        );
        expect(tester.takeException(), isNull);
        // Adding sits behind "+" (iOS) or the floating button (Android); the
        // desktop footer is gone.
        expect(find.byTooltip(l10n.add), findsOneWidget);
        expect(find.textContaining('iroh P2P'), findsNothing);
        // Meta leads with origin and time; text items preview their content.
        expect(find.textContaining(l10n.fromDevice('Studio MacBook Pro')), findsWidgets);
        expect(find.textContaining(l10n.minutesAgo(5)), findsWidgets);
        expect(find.textContaining('第二行'), findsOneWidget);
        expect(find.textContaining(l10n.sourceOffline), findsOneWidget);
        ctrl.pendingDrops.add(PendingDrop(id: 'p1', name: 'Big video.mov'));
        ctrl.notifyListeners();
        await tester.pump();
        expect(find.text('Big video.mov'), findsOneWidget);
        expect(find.text(l10n.addingToTheDrawer), findsOneWidget);
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('long press starts selection with the pressed item', (tester) async {
      await _pumpPhone(tester, items: [_item('a', cloud: true), _item('b', cloud: true)]);
      await tester.longPress(find.text(_item('a').name));
      await tester.pump();
      // The large app bar becomes a selection bar.
      expect(find.text(l10n.selectedCount(1)), findsWidgets);
      expect(find.text(l10n.removeCount(1)), findsOneWidget);
    });

    testWidgets('swipe to remove asks for confirmation before deleting', (tester) async {
      final ctrl = await _pumpPhone(
        tester,
        items: [_item('a', cloud: true), _item('b', cloud: true)],
      );
      final tileA = find.text(_item('a').name);

      await tester.drag(tileA, const Offset(-500, 0));
      await tester.pumpAndSettle();
      expect(find.text(l10n.removeItemTitle), findsOneWidget);
      await tester.tap(find.text(l10n.cancel));
      await tester.pumpAndSettle();
      expect(tileA, findsOneWidget);
      expect(ctrl.deleted, isEmpty);

      await tester.drag(tileA, const Offset(-500, 0));
      await tester.pumpAndSettle();
      expect(find.text(l10n.removeItemTitle), findsOneWidget);
      await tester.tap(find.text(l10n.remove));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 50));
      expect(ctrl.deleted, ['a']);
      expect(tileA, findsNothing);
    });

    testWidgets('each status message is shown once as a toast', (tester) async {
      final ctrl = await _pumpPhone(tester, items: [_item('a', cloud: true)]);
      ctrl.setBanner(l10n.copiedToClipboard);
      await tester.pump();
      await tester.pump();
      expect(find.text(l10n.copiedToClipboard), findsOneWidget);
      // Let the entrance finish, then outlast the display duration.
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
      expect(find.text(l10n.copiedToClipboard), findsNothing);
      // The same text again is a new message and shows again.
      ctrl.setBanner(l10n.copiedToClipboard);
      await tester.pump();
      await tester.pump();
      expect(find.text(l10n.copiedToClipboard), findsOneWidget);
    });

    testWidgets('thumbnails are decoded once and reused across rebuilds', (tester) async {
      final thumb = await tester.runAsync(_pngBase64);
      final ctrl = await _pumpPhone(
        tester,
        items: [_item('img', name: 'photo.png', thumbnail: thumb, cloud: true)],
      );
      ImageProvider provider() => tester
          .widgetList<Image>(find.byType(Image))
          .firstWhere((image) => image.image is MemoryImage)
          .image;
      final first = provider();
      ctrl.notifyListeners();
      await tester.pump();
      expect(identical(provider(), first), isTrue);
    });

    testWidgets('preferences page fits a phone and offers the drop policy', (tester) async {
      SharedPreferences.setMockInitialValues({});
      tester.view.physicalSize = const Size(390 * 3, 844 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      final ctrl = _TestController(_FakeWindowService(mobile: true));
      addTearDown(ctrl.dispose);
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(useMaterial3: true),
          home: Scaffold(
            body: UiDensity(
              touch: true,
              child: MediaQuery(
                data: const MediaQueryData(
                  size: Size(390, 844),
                  textScaler: TextScaler.linear(1.15),
                ),
                // Pushed pages rebuild with the controller.
                child: ListenableBuilder(
                  listenable: ctrl,
                  builder: (_, _) => PreferencesView(controller: ctrl, onBack: () {}),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.text(l10n.transferPolicyForNewFiles), findsOneWidget);
      // Each choice opens its own list (a dialog on Android).
      await tester.tap(find.text(l10n.transferPolicyForNewFiles));
      await tester.pumpAndSettle();
      await tester.tap(find.text(l10n.p2pOnly));
      await tester.pumpAndSettle();
      expect(ctrl.defaultDropPolicy, 'p2p_only');
      expect(find.text(l10n.p2pOnly), findsOneWidget); // the row's value
    });

    testWidgets('retention choices respect the administrator maximum', (tester) async {
      SharedPreferences.setMockInitialValues({});
      tester.view.physicalSize = const Size(390 * 3, 844 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      final ctrl = _TestController(_FakeWindowService(mobile: true));
      addTearDown(ctrl.dispose);
      ctrl.clientConfig = const ClientConfig(features: ClientFeatures(maxItemTtlHours: 72));
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(useMaterial3: true),
          home: Scaffold(
            body: UiDensity(
              touch: true,
              child: MediaQuery(
                data: const MediaQueryData(size: Size(390, 844)),
                child: ListenableBuilder(
                  listenable: ctrl,
                  builder: (_, _) => PreferencesView(controller: ctrl, onBack: () {}),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      // The stored default follows server policy, even when there is a cap.
      await tester.scrollUntilVisible(find.text(l10n.defaultExpiration), 200);
      expect(find.text(l10n.serverDefault), findsOneWidget);
      await tester.tap(find.text(l10n.defaultExpiration));
      await tester.pumpAndSettle();
      expect(find.text(l10n.neverExpires), findsNothing);
      expect(find.text(l10n.n30Days), findsNothing);
      expect(find.text(l10n.n24Hours), findsOneWidget);
      expect(find.text(l10n.valueAtCap(l10n.daysCount(3))), findsOneWidget);
    });
  });

  testWidgets('transfer progress updates without rebuilding the drawer', (tester) async {
    final ctrl = _TestController(_FakeWindowService(mobile: true));
    addTearDown(ctrl.dispose);
    ctrl.user = UserProfile(id: 'u1', username: 'alice');
    ctrl.token = 'tok';
    ctrl.items.add(_item('a', cloud: true));
    ctrl.items.add(_item('b', cloud: true));
    var drawerBuilds = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: AnimatedBuilder(
          animation: ctrl,
          builder: (_, _) {
            drawerBuilds++;
            return DrawerScreen(controller: ctrl);
          },
        ),
      ),
    );
    await tester.pump();
    final buildsBefore = drawerBuilds;

    TransferProgress progressAt(String id, int done) => TransferProgress(
          itemId: id,
          transferred: done,
          total: 100,
          speedBps: 0,
          channel: 'cloud',
          finished: false,
        );
    // Leave an unpublished value in the second row to detect a stray rebuild.
    ctrl.activeTransfers['b'] = progressAt('b', 37);
    ctrl.activeTransfers['a'] = progressAt('a', 25);
    ctrl.notifyTransferProgress('a');
    await tester.pump();
    expect(find.text('25%'), findsOneWidget);
    ctrl.activeTransfers['a'] = progressAt('a', 60);
    ctrl.notifyTransferProgress('a');
    await tester.pump();
    expect(find.text('60%'), findsOneWidget);
    expect(find.text('37%'), findsNothing);
    ctrl.notifyTransferProgress('b');
    await tester.pump();
    expect(find.text('37%'), findsOneWidget);
    expect(drawerBuilds, buildsBefore);
  });

  testWidgets('upload row waits for storage confirmation without showing 100%', (tester) async {
    final ctrl = await _pumpPhone(tester, items: [_item('upload')]);
    TransferProgress progress({required bool awaiting}) => TransferProgress(
      itemId: 'upload',
      transferred: awaiting ? 10000 : 9999,
      total: 10000,
      speedBps: awaiting ? 0 : 1024,
      channel: 'upload',
      finished: false,
      awaitingUploadConfirmation: awaiting,
    );

    ctrl.activeTransfers['upload'] = progress(awaiting: false);
    ctrl.notifyTransferProgress('upload');
    await tester.pump();
    expect(find.text(l10n.sendingFile), findsOneWidget);
    expect(find.text('99% · 1.0 KB/s'), findsOneWidget);

    ctrl.activeTransfers['upload'] = progress(awaiting: true);
    ctrl.notifyTransferProgress('upload');
    await tester.pump();
    expect(find.text(l10n.waitingForStorageConfirmation), findsOneWidget);
    expect(find.text('100%'), findsNothing);
    expect(find.textContaining('KB/s'), findsNothing);
    expect(find.text(l10n.cancelUpload).hitTestable(), findsOneWidget);
    expect(tester.widget<LinearProgressIndicator>(find.byType(LinearProgressIndicator)).value, isNull);
  });

  testWidgets('desktop edge drawer lays out without overflow', (tester) async {
    tester.view.physicalSize = const Size(410, 645);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final window = _FakeWindowService(windows: true)
      ..edgeMode = true
      ..drawerMode = 'expanded';
    final ctrl = _TestController(window);
    addTearDown(ctrl.dispose);
    ctrl.user = UserProfile(id: 'u1', username: 'alice');
    ctrl.token = 'tok';
    ctrl.items.addAll([
      _item('a', cloud: true),
      _item('t', kind: 'text', name: 'note', text: 'hello'),
    ]);
    ctrl.pendingDrops.add(PendingDrop(id: 'p', name: 'incoming.zip'));
    await tester.pumpWidget(MaterialApp(home: DrawerScreen(controller: ctrl)));
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.text('incoming.zip'), findsOneWidget);
    // Desktop keeps its drop header and status footer.
    expect(find.textContaining(l10n.dropPickOrPaste(window.pasteShortcutLabel)), findsOneWidget);
    expect(find.text(AppLocale.isChinese ? '选文件' : 'Choose file'), findsNothing);
  });

  testWidgets('Windows guide pill shows its whole label even with larger text', (tester) async {
    tester.view.physicalSize = const Size(252, 48);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final window = _FakeWindowService(windows: true)
      ..edgeMode = true
      ..drawerMode = 'drag_pill';
    final ctrl = _TestController(window);
    addTearDown(ctrl.dispose);
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(textScaler: const TextScaler.linear(1.25)),
          child: child!,
        ),
        home: DrawerScreen(controller: ctrl),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    final label = tester.widget<Text>(find.text(l10n.dragHereToDropIntoThe));
    expect(label.overflow, isNot(TextOverflow.ellipsis));
    final labelBox = tester.getRect(find.text(l10n.dragHereToDropIntoThe));
    expect(labelBox.right, lessThanOrEqualTo(252));
  });

  testWidgets('native window is told when Flutter has drawn a new drawer mode', (tester) async {
    final binding = TestDefaultBinaryMessengerBinding.instance;
    const channel = MethodChannel('com.dropdrawer/drawer_window');
    final calls = <MethodCall>[];
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return true;
    });
    addTearDown(() => binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));

    final service = _FakeWindowService(windows: true);
    await binding.defaultBinaryMessenger.handlePlatformMessage(
      channel.name,
      channel.codec.encodeMethodCall(
        const MethodCall('onDrawerStateChanged', {'mode': 'drag_pill', 'edgeMode': true}),
      ),
      (_) {},
    );
    expect(service.drawerMode, 'drag_pill');
    await tester.pump();
    await tester.pump();
    expect(
      calls.where((c) => c.method == 'drawerFrameReady').map((c) => c.arguments),
      [
        {'mode': 'drag_pill'},
      ],
    );
  });

  group('light mode', () {
    tearDown(() => MacPalette.use(Brightness.dark));

    testWidgets('phone screen uses the light palette and fits', (tester) async {
      expect(MacPalette.use(Brightness.light), isTrue);
      expect(MacPalette.use(Brightness.light), isFalse);
      // iOS: white grouped rows on the grey grouped background.
      final ctrl = await _pumpPhone(
        tester,
        items: [_item('a', cloud: true)],
        platform: TargetPlatform.iOS,
      );
      expect(tester.takeException(), isNull);
      final surfaces = [
        ...tester
            .widgetList<AnimatedContainer>(find.byType(AnimatedContainer))
            .map((w) => (w.decoration as BoxDecoration?)?.color),
        ...tester
            .widgetList<DecoratedBox>(find.byType(DecoratedBox))
            .map((w) => w.decoration)
            .whereType<BoxDecoration>()
            .map((d) => d.color),
      ];
      expect(surfaces, contains(const Color(0xFFF2F2F7)));
      expect(surfaces, contains(const Color(0xFFFFFFFF)));
      expect(ctrl.items, hasLength(1));
    });

    testWidgets('Android uses Material 3 tonal colors and a search bar header', (tester) async {
      expect(MacPalette.use(Brightness.light, material: true), isTrue);
      final scheme = materialScheme(Brightness.light);
      expect(MacPalette.background, scheme.surface);
      expect(MacPalette.accent, scheme.primary);
      expect(MacPalette.onAccent, scheme.onPrimary);
      expect(buildAppTheme(mobile: true, android: true).colorScheme.surfaceContainer,
          scheme.surfaceContainer);

      await _pumpPhone(tester, items: [_item('a', cloud: true)]);
      expect(tester.takeException(), isNull);
      // The search bar heads the page and holds the overflow menu; no large title.
      expect(find.byType(SearchBar), findsOneWidget);
      expect(find.text(l10n.searchDropdrawer), findsOneWidget);
      expect(
        find.descendant(of: find.byType(SearchBar), matching: find.byTooltip(l10n.more)),
        findsOneWidget,
      );
      expect(find.text('DropDrawer'), findsNothing);
      expect(find.widgetWithText(ActionChip, l10n.connecting), findsOneWidget);
      expect(find.text(l10n.itemsCount(1)), findsOneWidget);

      // Searching shows filter chips; the back arrow leaves search.
      await tester.tap(find.byType(SearchBar));
      await tester.pump();
      expect(find.widgetWithText(FilterChip, l10n.text), findsOneWidget);
      await tester.tap(find.byTooltip(l10n.closeSearch));
      await tester.pump();
      expect(find.byType(FilterChip), findsNothing);
      expect(find.byTooltip(l10n.more), findsOneWidget);
    });

    testWidgets('Windows drawer, input and action text inherit Chinese UI fonts', (tester) async {
      final input = TextEditingController();
      addTearDown(input.dispose);
      await tester.pumpWidget(MaterialApp(
        theme: buildAppTheme(mobile: false, android: false),
        home: Scaffold(body: Column(children: [
          const Text('抽屉'),
          MacFormField(controller: input, label: '文件'),
          CupertinoButton(onPressed: () {}, child: const Text('取消')),
          Text('路径 C:/文件', style: TextStyle(fontFamily: appMonospaceFont)),
        ])),
      ));
      final inputStyle = tester.widget<EditableText>(find.byType(EditableText)).style;
      TextStyle rendered(String label) => tester
          .widget<RichText>(find.descendant(of: find.text(label), matching: find.byType(RichText)))
          .text.style!;
      for (final style in [rendered('抽屉'), inputStyle, rendered('取消')]) {
        expect(style.fontFamily, 'Segoe UI');
        expect(style.fontFamilyFallback?.first, 'Microsoft YaHei UI');
      }
      expect(rendered('路径 C:/文件').fontFamily, 'Consolas');
      expect(rendered('路径 C:/文件').fontFamilyFallback?.first, 'Microsoft YaHei UI');
    }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

    test('theme switches brightness and keeps hairline dividers', () {
      MacPalette.use(Brightness.light);
      final light = buildAppTheme(mobile: true, android: false);
      expect(light.brightness, Brightness.light);
      expect(light.scaffoldBackgroundColor, const Color(0xFFF2F2F7));
      expect(light.colorScheme.outlineVariant, MacPalette.hairline);
      MacPalette.use(Brightness.dark);
      final dark = buildAppTheme(mobile: false, android: false);
      expect(dark.brightness, Brightness.dark);
      expect(dark.colorScheme.outlineVariant, MacPalette.hairline);
      expect(dark.splashFactory, NoSplash.splashFactory);
      expect(buildAppTheme(mobile: true, android: true).splashFactory,
          InkRipple.splashFactory);
    });
  });

  testWidgets('Android settings keeps its tap target across the first online snapshot', (tester) async {
    final ctrl = await _pumpPhone(tester);
    final more = find.byTooltip(l10n.more);
    final preferences = find.text(l10n.preferences);
    await tester.tap(more);
    await tester.pumpAndSettle();
    final settingsPosition = tester.getCenter(preferences);

    ctrl.wsConnected = true;
    ctrl.items.add(_item('synced', cloud: true));
    ctrl.notifyListeners();
    await tester.pumpAndSettle();
    await tester.tapAt(settingsPosition);
    await tester.pumpAndSettle();
    expect(find.byType(PreferencesView), findsOneWidget);

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tester.tap(more);
    await tester.pumpAndSettle();
    expect(tester.getCenter(preferences), settingsPosition);
    final select = find.widgetWithText(PopupMenuItem<PhoneMenuEntry>, l10n.select);
    expect(tester.widget<PopupMenuItem<PhoneMenuEntry>>(select).enabled, isTrue);

    ctrl.items.clear();
    ctrl.notifyListeners();
    await tester.pumpAndSettle();
    await tester.tapAt(settingsPosition);
    await tester.pumpAndSettle();
    expect(find.byType(PreferencesView), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tester.tap(more);
    await tester.pumpAndSettle();
    expect(tester.widget<PopupMenuItem<PhoneMenuEntry>>(select).enabled, isFalse);
    expect(tester.getCenter(preferences), settingsPosition);
  });

  testWidgets('Android back leaves settings and selection before the app', (tester) async {
    await _pumpPhone(tester, items: [_item('a', cloud: true)]);
    await tester.tap(find.byTooltip(l10n.more));
    await tester.pumpAndSettle();
    await tester.tap(find.text(l10n.preferences));
    await tester.pumpAndSettle();
    expect(find.text(l10n.transferPolicyForNewFiles), findsOneWidget);
    // A Material 3 top app bar with a back button.
    expect(find.widgetWithText(AppBar, l10n.preferences), findsOneWidget);
    expect(find.byType(BackButton), findsOneWidget);

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text(l10n.transferPolicyForNewFiles), findsNothing);
    expect(find.byTooltip(l10n.add), findsOneWidget);

    await tester.longPress(find.text(_item('a').name));
    await tester.pump();
    expect(find.text(l10n.selectedCount(1)), findsWidgets);
    await tester.binding.handlePopRoute();
    await tester.pump();
    expect(find.text(l10n.selectedCount(1)), findsNothing);
  });

  group('phone navigation', () {
    testWidgets('iOS uses a large title and pushes pages with a back button', (tester) async {
      await _pumpPhone(
        tester,
        items: [_item('a', cloud: true)],
        platform: TargetPlatform.iOS,
      );
      expect(find.byType(CupertinoSliverNavigationBar), findsOneWidget);
      expect(find.textContaining(l10n.connecting), findsOneWidget);

      await tester.tap(find.byTooltip(l10n.more));
      await tester.pumpAndSettle();
      await tester.tap(find.text(l10n.preferences));
      await tester.pumpAndSettle();
      expect(find.byType(CupertinoNavigationBar), findsOneWidget);
      expect(find.text(l10n.transferPolicyForNewFiles), findsOneWidget);
      // Right-hand setting values must sit flush against the right edge, not
      // float in the middle of the row.
      final rowRect = tester.getRect(find.ancestor(
        of: find.text(l10n.transferPolicyForNewFiles),
        matching: find.byType(PhoneRow),
      ));
      final valRect = tester.getRect(find.text(l10n.smart));
      expect(valRect.right, greaterThan(rowRect.left + rowRect.width * 0.72));
      // The back button is titled after the previous page.
      expect(find.widgetWithText(CupertinoNavigationBarBackButton, l10n.back), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.tap(find.byType(CupertinoNavigationBarBackButton));
      await tester.pumpAndSettle();
      expect(find.text(l10n.transferPolicyForNewFiles), findsNothing);
      expect(find.byType(CupertinoSliverNavigationBar), findsOneWidget);
    });

    testWidgets('opening an item pushes its preview, which closes once removed', (tester) async {
      final ctrl = await _pumpPhone(
        tester,
        items: [_item('a', cloud: true)],
        platform: TargetPlatform.iOS,
      );
      await tester.tap(find.text(_item('a').name));
      await tester.pumpAndSettle();
      expect(find.text(l10n.fileDetails), findsOneWidget);

      ctrl.items.clear();
      ctrl.notifyListeners();
      await tester.pumpAndSettle();
      expect(find.text(l10n.fileDetails), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('signing out closes pushed pages', (tester) async {
      final ctrl = await _pumpPhone(tester, items: [_item('a', cloud: true)]);
      ctrl.wsConnected = true;
      ctrl.notifyListeners();
      await tester.pump();
      await tester.tap(find.textContaining(l10n.devicesOnline(ctrl.onlineDeviceCount)));
      await tester.pumpAndSettle();
      expect(find.text(l10n.devicesP2p), findsOneWidget);

      ctrl.user = null;
      ctrl.notifyListeners();
      await tester.pumpAndSettle();
      expect(find.text(l10n.devicesP2p), findsNothing);
      expect(find.text('signed out'), findsOneWidget);
    });

    testWidgets('iOS adds from the + menu and keeps menus working once collapsed', (tester) async {
      await _pumpPhone(
        tester,
        items: [for (var i = 0; i < 12; i++) _item('i$i', cloud: true)],
        platform: TargetPlatform.iOS,
      );
      await tester.tap(find.byTooltip(l10n.add));
      await tester.pumpAndSettle();
      expect(find.text(l10n.chooseFiles), findsOneWidget);
      expect(find.text(l10n.photoLibrary), findsOneWidget);
      expect(find.text(l10n.paste), findsOneWidget);
      // Pull-down menus render in a PopupRoute outside Scaffold; verify they
      // have an explicit no-underline text style rather than Flutter's yellow
      // debug fallback.
      final menuText = tester.widget<Text>(find.text(l10n.chooseFiles));
      expect(menuText.style?.decoration, TextDecoration.none);
      expect(
        DefaultTextStyle.of(tester.element(find.text(l10n.chooseFiles))).style.decoration,
        TextDecoration.none,
      );
      await tester.tapAt(const Offset(20, 600)); // outside: dismiss
      await tester.pumpAndSettle();
      expect(find.text(l10n.chooseFiles), findsNothing);

      // Collapse the large title, then open the other menu.
      await tester.drag(find.byType(CustomScrollView), const Offset(0, -400));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip(l10n.more));
      await tester.pumpAndSettle();
      expect(find.text(l10n.preferences), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('iOS swipe reveals 移出 and asks for confirmation before removing', (tester) async {
      final ctrl = await _pumpPhone(
        tester,
        items: [_item('a', cloud: true), _item('b', cloud: true)],
        platform: TargetPlatform.iOS,
      );
      await tester.drag(find.text(_item('a').name), const Offset(-120, 0));
      await tester.pumpAndSettle();
      expect(find.text(l10n.remove), findsOneWidget);
      await tester.tap(find.text(l10n.remove));
      await tester.pumpAndSettle();
      expect(find.text(l10n.removeItemTitle), findsOneWidget);
      await tester.tap(find.text(l10n.cancel));
      await tester.pumpAndSettle();
      expect(find.text(_item('a').name), findsOneWidget);
      expect(ctrl.deleted, isEmpty);

      await tester.drag(find.text(_item('a').name), const Offset(-120, 0));
      await tester.pumpAndSettle();
      await tester.tap(find.text(l10n.remove));
      await tester.pumpAndSettle();
      await tester.tap(find.text(l10n.remove).last);
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 50)); // deletion timer
      expect(find.text(_item('a').name), findsNothing);
      expect(ctrl.deleted, ['a']);
      // No undo bar on iOS.
      expect(find.text(l10n.undo), findsNothing);
    });

    testWidgets('iOS long press shows the item menu', (tester) async {
      await _pumpPhone(
        tester,
        items: [_item('a', cloud: true)],
        platform: TargetPlatform.iOS,
      );
      final gesture =
          await tester.startGesture(tester.getCenter(find.text(_item('a').name)));
      await tester.pump(const Duration(milliseconds: 900));
      await tester.pumpAndSettle();
      expect(find.text(l10n.createShareLink2), findsOneWidget);
      expect(find.text(l10n.remove), findsOneWidget);
      await gesture.up();
      await tester.pumpAndSettle();
      await tester.tap(find.text(l10n.select));
      await tester.pumpAndSettle();
      // Selecting: the bar offers select-all and 完成.
      expect(find.text(l10n.selectedCount(1)), findsWidgets);
      // The only item is selected, so the leading button deselects all.
      expect(find.text(l10n.deselectAll), findsOneWidget);
      await tester.tap(find.text(l10n.done));
      await tester.pumpAndSettle();
      expect(find.text(l10n.selectedCount(1)), findsNothing);
    });

    testWidgets('iOS shows status messages as a capsule, not a snack bar', (tester) async {
      final ctrl = await _pumpPhone(
        tester,
        items: [_item('a', cloud: true)],
        platform: TargetPlatform.iOS,
      );
      ctrl.setBanner(l10n.copiedToClipboard);
      await tester.pump();
      await tester.pump();
      expect(find.text(l10n.copiedToClipboard), findsOneWidget);
      expect(find.byType(SnackBar), findsNothing);
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
      expect(find.text(l10n.copiedToClipboard), findsNothing);
    });

    test('iOS dark uses a black background with raised rows', () {
      addTearDown(() => MacPalette.use(Brightness.dark));
      MacPalette.use(Brightness.dark, trueBlack: true);
      expect(MacPalette.background, const Color(0xFF000000));
      expect(MacPalette.group(0.22), MacPalette.cardBg);
      MacPalette.use(Brightness.dark);
      expect(MacPalette.background, const Color(0xFF141417));
    });

    testWidgets('iOS share links are rows that offer copy, open and revoke', (tester) async {
      final ctrl = await _pumpPhone(
        tester,
        items: [_item('a', cloud: true)],
        platform: TargetPlatform.iOS,
      );
      ctrl.shareLinks.add(ShareLinkInfo(
        code: 'abc',
        itemId: 'a',
        itemName: '季度报告',
        itemKind: 'file',
        itemSize: 1024,
        itemCount: 1,
        hasPasscode: true,
        downloadCount: 2,
        createdAt: DateTime.now(),
        sharePath: '/s/abc',
      ));
      await tester.tap(find.byTooltip(l10n.more));
      await tester.pumpAndSettle();
      await tester.tap(find.text(l10n.shareLinksTitle));
      await tester.pumpAndSettle();
      expect(find.text('季度报告'), findsOneWidget);
      expect(find.textContaining(l10n.passcodeRequired2), findsOneWidget);
      await tester.tap(find.text('季度报告'));
      await tester.pumpAndSettle();
      expect(find.byType(CupertinoActionSheet), findsOneWidget);
      expect(find.text(l10n.revokeLink), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('Android storage page lists backends and adds by kind', (tester) async {
      final ctrl = await _pumpPhone(tester, items: [_item('a', cloud: true)]);
      ctrl.storageBackends.add(StorageBackendSummary(
        id: 'b1',
        name: '家里的 NAS',
        kind: 'web_dav',
        isDefault: true,
        displayTarget: 'https://nas.local/dav',
      ));
      await tester.tap(find.byTooltip(l10n.more));
      await tester.pumpAndSettle();
      await tester.tap(find.text(l10n.cloudStorage));
      await tester.pumpAndSettle();
      expect(find.text('家里的 NAS'), findsOneWidget);
      expect(find.text(l10n.defaultLabel), findsOneWidget);

      await tester.tap(find.text(l10n.addStorage));
      await tester.pumpAndSettle();
      await tester.tap(find.text(l10n.typeLabel));
      await tester.pumpAndSettle();
      await tester.tap(find.text('WebDAV'));
      await tester.pumpAndSettle();
      expect(find.text(l10n.url), findsOneWidget);
      expect(find.text(l10n.password), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('iOS item page shows the file, its actions and details', (tester) async {
      await _pumpPhone(
        tester,
        items: [_item('a', name: 'Q4-Proposal.pdf', cloud: true)],
        platform: TargetPlatform.iOS,
      );
      await tester.tap(find.text('Q4-Proposal.pdf'));
      await tester.pumpAndSettle();
      expect(find.text(l10n.fileDetails), findsOneWidget);
      expect(find.text(l10n.downloadFromCloud), findsOneWidget);
      expect(find.text(l10n.info), findsOneWidget);
      expect(find.text(l10n.sourceDevice), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    test('phone type ramp maps desktop sizes onto the system scale', () {
      const ios = PhoneTypeScaler(TextScaler.noScaling, material: false);
      expect(ios.scale(10.5), 13);
      expect(ios.scale(11.5), 14.5);
      expect(ios.scale(12), 16);
      expect(ios.scale(12.5), 16.5);
      expect(ios.scale(13), 17);
      const android = PhoneTypeScaler(TextScaler.linear(2), material: true);
      expect(android.scale(10.5), 24);
      expect(android.scale(11.5), 27);
      expect(android.scale(12), 30);
      expect(android.scale(12.5), 31);
    });
  });

  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    testWidgets('switches follow the platform style on ${platform.name}', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(platform: platform),
          home: Scaffold(
            body: UiDensity(
              touch: true,
              child: AdaptiveSwitch(value: true, onChanged: (_) {}),
            ),
          ),
        ),
      );
      expect(find.byType(Switch), platform == TargetPlatform.android ? findsOneWidget : findsNothing);
      expect(find.byType(CupertinoSwitch), platform == TargetPlatform.android ? findsNothing : findsOneWidget);
    });
  }

  testWidgets('Windows drawer is translucent only while the backdrop is applied', (tester) async {
    tester.view.physicalSize = const Size(410, 645);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final window = _FakeWindowService(windows: true)
      ..edgeMode = true
      ..drawerMode = 'expanded';
    final ctrl = _TestController(window);
    addTearDown(ctrl.dispose);
    ctrl.user = UserProfile(id: 'u1', username: 'alice');
    ctrl.token = 'tok';
    Future<Color?> surface() async {
      await tester.pumpWidget(MaterialApp(
        home: AnimatedBuilder(
          animation: ctrl,
          builder: (_, _) => DrawerScreen(controller: ctrl),
        ),
      ));
      await tester.pump();
      return (tester.widget<AnimatedContainer>(find.byType(AnimatedContainer).first).decoration
              as BoxDecoration)
          .color;
    }

    expect(await surface(), const Color(0xFF202020));
    window.windowsBackdrop = true;
    ctrl.notifyListeners();
    expect(await surface(), const Color(0x99202020));
  });

  testWidgets('backdrop state is read from the native window', (tester) async {
    final binding = TestDefaultBinaryMessengerBinding.instance;
    const channel = MethodChannel('com.dropdrawer/drawer_window');
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async => true);
    addTearDown(() => binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));
    final service = _FakeWindowService(windows: true);
    await binding.defaultBinaryMessenger.handlePlatformMessage(
      channel.name,
      channel.codec.encodeMethodCall(const MethodCall('onDrawerStateChanged', {
        'mode': 'expanded',
        'backdrop': true,
        'backdropEnabled': true,
      })),
      (_) {},
    );
    expect(service.windowsBackdrop, isTrue);
    expect(service.windowsBackdropEnabled, isTrue);
    await tester.pump();
  });

  testWidgets('desktop secondary pages accept drops, show glow overlay, and return home on drop', (tester) async {
    final binding = TestDefaultBinaryMessengerBinding.instance;
    const channel = MethodChannel('com.dropdrawer/drawer_window');
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (_) async => true);
    addTearDown(() => binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));

    tester.view.physicalSize = const Size(420 * 2, 660 * 2);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);

    final window = _FakeWindowService(windows: true)..edgeMode = true;
    final ctrl = _TestController(window)
      ..user = UserProfile(id: 'u1', username: 'alice')
      ..token = 'tok';
    addTearDown(ctrl.dispose);

    await tester.pumpWidget(MaterialApp(
      theme: buildAppTheme(mobile: false, android: false),
      home: AnimatedBuilder(
        animation: ctrl,
        builder: (_, _) => DrawerScreen(controller: ctrl),
      ),
    ));
    await tester.pump();

    // Navigate to a secondary page (Storage Settings).
    await tester.tap(find.byTooltip(l10n.cloudStorage));
    await tester.pump();
    expect(find.byType(StorageSettingsView), findsOneWidget);

    // DropRegion must remain active on secondary pages.
    final regionFinder = find.byType(DropRegion);
    expect(regionFinder, findsOneWidget);
    final region = tester.widget<DropRegion>(regionFinder);
    expect(region.formats, containsAll([Formats.fileUri, Formats.plainText]));

    final pos = DropPosition(local: const Offset(100, 100), global: const Offset(100, 100));
    final session = _FakeDropSession(const []);

    // Modal open blocks drag acceptance.
    await window.setModalOpen(true);
    expect(
      await region.onDropOver(DropOverEvent(session: session, position: pos)),
      DropOperation.none,
    );
    await window.setModalOpen(false);

    // Hovering over the secondary page activates the drop overlay + inner glow.
    expect(
      await region.onDropOver(DropOverEvent(session: session, position: pos)),
      DropOperation.copy,
    );
    await tester.pump();
    expect(find.text(l10n.releaseToDropIntoTheDrawer), findsOneWidget);

    // Move-only drags (e.g. Windows browser/editor text drags) must negotiate
    // `move` instead of forcing `copy` (which Win32 OLE rejects as NONE).
    final moveOnlySession = _FakeDropSession(
      const [],
      allowedOperations: const {DropOperation.move},
    );
    expect(
      await region.onDropOver(
        DropOverEvent(session: moveOnlySession, position: pos),
      ),
      DropOperation.move,
    );

    // Brief single-frame Win32 OLE DragLeave -> DragEnter jitter must not
    // tear down the hover overlay before the debounce window expires.
    region.onDropLeave?.call(DropEvent(session: moveOnlySession));
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text(l10n.releaseToDropIntoTheDrawer), findsOneWidget);
    expect(
      await region.onDropOver(
        DropOverEvent(session: moveOnlySession, position: pos),
      ),
      DropOperation.move,
    );
    await tester.pump(const Duration(milliseconds: 120));
    expect(find.text(l10n.releaseToDropIntoTheDrawer), findsOneWidget);

    // Leaving without dropping dismisses the overlay after the debounce window
    // and keeps the secondary page.
    region.onDropLeave?.call(DropEvent(session: session));
    await tester.pump(const Duration(milliseconds: 160));
    expect(find.text(l10n.releaseToDropIntoTheDrawer), findsNothing);
    expect(find.byType(StorageSettingsView), findsOneWidget);

    // Performing a drop switches back to the home drawer immediately.
    await region.onPerformDrop(
      PerformDropEvent(
        session: session,
        position: pos,
        acceptedOperation: DropOperation.copy,
      ),
    );
    await tester.pump();
    expect(find.byType(StorageSettingsView), findsNothing);
    expect(find.textContaining(l10n.dropPickOrPaste(window.pasteShortcutLabel)), findsOneWidget);
  });

  test('status messages bump the serial even when the text repeats', () {
    final ctrl = _TestController(_FakeWindowService());
    final start = ctrl.bannerSerial;
    ctrl.setBanner('done');
    ctrl.setBanner('done');
    ctrl.setBanner(null);
    expect(ctrl.bannerSerial, start + 2);
    ctrl.dispose();
  });

  test('relative time labels', () {
    final now = DateTime(2026, 11, 25, 15, 0);
    expect(relativeTimeLabel(now.subtract(const Duration(seconds: 20)), now: now), AppLocale.isChinese ? '刚刚' : 'Just now');
    expect(relativeTimeLabel(now.subtract(const Duration(minutes: 7)), now: now), AppLocale.isChinese ? '7 分钟前' : '7 minutes ago');
    expect(relativeTimeLabel(now.subtract(const Duration(hours: 3)), now: now), AppLocale.isChinese ? '3 小时前' : '3 hours ago');
    expect(relativeTimeLabel(DateTime(2026, 11, 24, 23, 0), now: now), AppLocale.isChinese ? '昨天' : 'Yesterday');
    expect(relativeTimeLabel(DateTime(2026, 3, 2, 9, 0), now: now), AppLocale.isChinese ? '3月2日' : 'Mar 2');
    expect(relativeTimeLabel(DateTime(2025, 3, 2, 9, 0), now: now), AppLocale.isChinese ? '2025年3月2日' : 'Mar 2, 2025');
  });

  test('AuthPublicConfig parses registration mode, email rules and providers', () {
    final cfg = AuthPublicConfig.fromJson({
      'registration_mode': 'invite_only',
      'password_login_enabled': true,
      'email_verification_required': true,
      'email_password_reset_enabled': true,
      'providers': [
        {'id': 'google', 'name': 'Google', 'kind': 'oauth2_oidc', 'enabled': true},
      ],
    });
    expect(cfg.registrationAllowed, isTrue);
    expect(cfg.inviteCodeRequired, isTrue);
    expect(cfg.emailVerificationRequired, isTrue);
    expect(cfg.emailPasswordResetEnabled, isTrue);
    expect(cfg.googleEnabled, isTrue);

    final closed = AuthPublicConfig.fromJson({
      'registration_mode': 'closed',
      'password_login_enabled': false,
      'email_verification_required': false,
      'email_password_reset_enabled': false,
      'providers': const [],
    });
    expect(closed.registrationAllowed, isFalse);
    expect(closed.googleEnabled, isFalse);
  });

  testWidgets('toolbar buttons support keyboard activation and disabled semantics', (tester) async {
    var taps = 0;
    Widget button(bool enabled) => MaterialApp(
      home: Scaffold(body: Center(child: MacIconButton(
        icon: Icons.add,
        tooltip: 'Add',
        onPressed: enabled ? () => taps++ : null,
      ))),
    );
    await tester.pumpWidget(button(true));
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(taps, 2);
    final node = tester.getSemantics(find.byIcon(Icons.add));
    expect(node.flagsCollection.isButton, isTrue);
    expect(node.label, 'Add');
    expect(node.getSemanticsData().hasAction(ui.SemanticsAction.tap), isTrue);
    await tester.pumpWidget(button(false));
    await tester.pumpAndSettle();
    expect(tester.getSemantics(find.byIcon(Icons.add)).getSemanticsData()
        .hasAction(ui.SemanticsAction.tap), isFalse);
  });

  testWidgets('toolbar hover brightens the icon and pinned state is exposed', (tester) async {
    Widget button(bool active) => MaterialApp(
      home: Scaffold(body: Center(child: MacIconButton(
        icon: Icons.push_pin,
        tooltip: 'Pin',
        active: active,
        onPressed: () {},
      ))),
    );
    await tester.pumpWidget(button(false));
    final icon = find.byIcon(Icons.push_pin);
    Color? tint() => IconTheme.of(tester.element(icon)).color;
    expect(tint(), MacPalette.textSecondary);
    final mouse = await tester.createGesture(kind: ui.PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);
    await mouse.moveTo(tester.getCenter(icon));
    await tester.pumpAndSettle();
    expect(tint(), MacPalette.textPrimary);
    await mouse.moveTo(Offset.zero);
    await tester.pumpAndSettle();
    expect(tint(), MacPalette.textSecondary);
    await tester.pumpWidget(button(true));
    await tester.pumpAndSettle();
    expect(tester.getSemantics(icon).flagsCollection.isSelected, ui.Tristate.isTrue);
  });

  testWidgets('login keeps the exact code available until authorization ends', (tester) async {
    final window = _FakeWindowService();
    final ctrl = _LoginController(window);
    addTearDown(ctrl.dispose);
    final copies = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copies.add(call.arguments['text'] as String);
      return null;
    });
    await tester.pumpWidget(MaterialApp(home: LoginScreen(controller: ctrl)));
    await tester.pumpAndSettle();
    expect(window.loginVisibility, [true]);
    Future<void> tap(String label) async {
      final target = find.text(label).last;
      await tester.ensureVisible(target);
      await tester.pump();
      await tester.tap(target);
      // The sign-in spinner runs until the browser completes authorization.
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
    }
    await tap(l10n.signInWithGoogle);
    expect(copies, isEmpty);
    await tap(l10n.copyDeviceCode);
    expect(find.text(l10n.copiedToClipboard), findsOneWidget);
    await tap(l10n.continueLabel);
    await tap(l10n.copyDeviceCode);
    expect(copies, ['00123456', '00123456']);
    ctrl.finished.complete();
    await tester.pumpAndSettle();
    expect(find.text('00123456'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(window.loginVisibility, [true, false]);
  });

  testWidgets('phone login links retain caption size and system scaling', (tester) async {
    final ctrl = _TestController(_FakeWindowService(mobile: true));
    addTearDown(ctrl.dispose);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 800);
    addTearDown(tester.view.reset);
    for (final platform in [TargetPlatform.iOS, TargetPlatform.android]) {
      await tester.pumpWidget(MaterialApp(
        theme: ThemeData(platform: platform),
        home: MediaQuery(
          data: const MediaQueryData(textScaler: TextScaler.linear(1.25)),
          child: LoginScreen(controller: ctrl),
        ),
      ));
      await tester.pumpAndSettle();
      void expectCaption(String label) {
        final link = find.text(label);
        final scaler = MediaQuery.textScalerOf(tester.element(link));
        expect(scaler.scale(tester.widget<Text>(link).style!.fontSize!),
            (platform == TargetPlatform.iOS ? 13 : 12) * 1.25);
      }
      expectCaption(l10n.privacy);
      expectCaption(l10n.forgotPassword);
      await tester.ensureVisible(find.text(l10n.noAccountCreateOne));
      await tester.tap(find.text(l10n.noAccountCreateOne));
      await tester.pumpAndSettle();
      expectCaption(l10n.sendCode);
      expectCaption(l10n.haveAnAccountSignIn);
      await tester.pumpWidget(const SizedBox.shrink());
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('changing transfer speed keeps cancel right aligned and stable', (tester) async {
    for (final width in [220.0, 260.0, 320.0, 600.0]) {
      Rect? previous;
      for (final speed in [0, 9, 1023999, 12345678]) {
        final progress = TransferProgress(
          itemId: 'x', transferred: 42, total: 100, speedBps: speed,
          channel: 'upload', finished: false,
        );
        await tester.pumpWidget(MaterialApp(home: Scaffold(body: SizedBox(
          width: width,
          child: TransferStatusRow(progress: progress, onCancel: () {}, fontSize: 12),
        ))));
        final cancel = tester.getRect(find.byType(CupertinoButton));
        expect(cancel.right, width);
        if (previous != null) expect(cancel, previous);
        previous = cancel;
        final value = tester.getRect(find.text(progress.progressText!));
        expect(cancel.left - value.right, closeTo(6, 0.1));
        expect(find.text(l10n.cancelUpload).hitTestable(), findsOneWidget);
        expect(tester.takeException(), isNull);
      }
    }
  });

  testWidgets('touch buttons reserve the platform target size', (tester) async {
    for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
      await tester.pumpWidget(MaterialApp(
        theme: ThemeData(platform: platform),
        home: const Scaffold(body: Center(child: UiDensity(
          touch: true,
          child: MacIconButton(icon: Icons.add, tooltip: 'Add'),
        ))),
      ));
      await tester.pumpAndSettle();
      expect(tester.getSize(find.byType(MacIconButton)),
          Size.square(platform == TargetPlatform.android ? 48 : 44));
    }
  });

  testWidgets('group dividers stay visible at standard and high density', (tester) async {
    for (final ratio in [1.0, 2.0, 3.0]) {
      await tester.pumpWidget(MediaQuery(
        data: MediaQueryData(devicePixelRatio: ratio),
        child: const Directionality(
          textDirection: TextDirection.ltr,
          child: GroupDivider(),
        ),
      ));
      final line = tester.widget<Divider>(find.byType(Divider));
      expect(line.thickness, ratio == 1 ? 1.0 : 0.5);
    }
  });

  testWidgets('tablet keeps the add button inside the list column', (tester) async {
    await _pumpPhone(tester, items: [_item('tablet')]);
    tester.view.physicalSize = const Size(1024 * 3, 768 * 3);
    await tester.pumpAndSettle();
    final add = tester.getRect(find.byType(FloatingActionButton));
    expect(add.right, lessThanOrEqualTo((1024 + 720) / 2));
    expect(find.byType(FloatingActionButton).hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('phone pages center wide content and keep narrow content full width', (tester) async {
    const body = ValueKey('page-body');
    for (final width in [1024.0, 360.0]) {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = Size(width, 768);
      addTearDown(tester.view.reset);
      await tester.pumpWidget(const MaterialApp(home: Scaffold(
        body: PhonePage(title: 'Page', body: SizedBox.expand(key: body)),
      )));
      final rect = tester.getRect(find.byKey(body));
      expect(rect.width, width > 720 ? 720 : width);
      expect(rect.center.dx, width / 2);
    }
  });

  group('English layout', () {
    setUp(() {
      final previous = AppLocale.preference;
      addTearDown(() => AppLocale.apply(previous));
      AppLocale.apply(AppLanguage.english);
    });

    TransferProgress progress({required String channel, bool awaiting = false}) =>
        TransferProgress(
          itemId: 'x',
          transferred: 990,
          total: 1000,
          speedBps: 1024 * 1024,
          channel: channel,
          finished: false,
          awaitingUploadConfirmation: awaiting,
        );

    testWidgets('waiting for storage keeps the cancel action visible', (tester) async {
      final ctrl = await _pumpPhone(tester, textScale: 1.3, items: [_item('x')]);
      ctrl.activeTransfers['x'] = progress(channel: 'upload');
      ctrl.notifyTransferProgress('x');
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.text(l10n.cancelUpload).hitTestable(), findsOneWidget);
      ctrl.activeTransfers['x'] = progress(channel: 'upload', awaiting: true);
      ctrl.notifyTransferProgress('x');
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.text(l10n.waitingForStorageConfirmation), findsOneWidget);
      expect(find.text(l10n.cancelUpload).hitTestable(), findsOneWidget);
    });

    testWidgets('preview leaves room for English labels and long values', (tester) async {
      final item = _item('x', cloud: true);
      final ctrl = _TestController(_FakeWindowService(windows: true));
      addTearDown(ctrl.dispose);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(368, 560);
      addTearDown(tester.view.reset);
      ctrl.activeTransfers[item.id] = progress(channel: 'upload');
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(body: ItemPreviewView(
          controller: ctrl,
          item: item,
          onBack: () {},
          onShare: () {},
        )),
      ));
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.text(l10n.transferStatus), findsOneWidget);
      expect(tester.getSize(find.text(l10n.transferStatus)).width, greaterThan(64));
      expect(find.text(l10n.sourceDevice), findsOneWidget);
      double baseline(Finder finder) {
        final box = tester.renderObject<RenderBox>(finder);
        return tester.getTopLeft(finder).dy +
            box.getDryBaseline(box.constraints, TextBaseline.alphabetic)!;
      }
      expect(baseline(find.text(l10n.sourceDevice)),
          closeTo(baseline(find.text(item.ownerDeviceName!)), 0.1));
      expect(tester.getTopLeft(find.text(l10n.transferStatus)).dx,
          tester.getTopLeft(find.text(l10n.sourceDevice)).dx);
    });

    testWidgets('desktop edge drawer with transfers', (tester) async {
      tester.view.physicalSize = const Size(410, 645);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final window = _FakeWindowService(windows: true)
        ..edgeMode = true
        ..drawerMode = 'expanded';
      final ctrl = _TestController(window);
      addTearDown(ctrl.dispose);
      ctrl.user = UserProfile(id: 'u1', username: 'alice');
      ctrl.token = 'tok';
      ctrl.items.addAll([
        _item('a', cloud: true),
        _item('b', name: 'A rather long quarterly report name.pdf'),
        _item('t', kind: 'text', name: 'note', text: 'hello'),
      ]);
      ctrl.activeTransfers['a'] = progress(channel: 'p2p_relay');
      ctrl.activeTransfers['b'] = progress(channel: 'upload', awaiting: true);
      ctrl.pendingDrops.add(PendingDrop(id: 'p', name: 'incoming.zip'));
      await tester.pumpWidget(MaterialApp(home: DrawerScreen(controller: ctrl)));
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.textContaining('Drop, choose or paste'), findsOneWidget);
      expect(find.text('Cancel upload'), findsOneWidget);
    });

    testWidgets('Windows guide pill fits with larger text', (tester) async {
      tester.view.physicalSize = const Size(252, 48);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final window = _FakeWindowService(windows: true)
        ..edgeMode = true
        ..drawerMode = 'drag_pill';
      final ctrl = _TestController(window);
      addTearDown(ctrl.dispose);
      await tester.pumpWidget(
        MaterialApp(
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(textScaler: const TextScaler.linear(1.25)),
            child: child!,
          ),
          home: DrawerScreen(controller: ctrl),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
      final label = find.text(l10n.dragHereToDropIntoThe);
      expect(tester.getRect(label).right, lessThanOrEqualTo(252));
    });

    for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
      testWidgets('phone home on ${platform.name}', (tester) async {
        await _pumpPhone(
          tester,
          platform: platform,
          textScale: 1.3,
          items: [
            _item('a', cloud: true),
            _item('t', kind: 'text', name: 'note', text: 'hello'),
          ],
        );
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('desktop and phone preferences', (tester) async {
      SharedPreferences.setMockInitialValues({});
      for (final mobile in [false, true]) {
        tester.view.physicalSize = mobile ? const Size(390, 844) : const Size(410, 645);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final ctrl = _TestController(_FakeWindowService(mobile: mobile, windows: !mobile));
        addTearDown(ctrl.dispose);
        ctrl.user = UserProfile(id: 'u1', username: 'alice', email: 'alice@example.com');
        ctrl.accountInfo = const AccountInfo(
          id: 'u1',
          username: 'alice',
          email: 'alice@example.com',
          emailVerified: true,
          hasPassword: true,
          googleLinked: true,
          emailBindingAvailable: true,
        );
        await tester.pumpWidget(
          MaterialApp(
            theme: buildAppTheme(mobile: mobile, android: false),
            home: Scaffold(
              body: PreferencesView(controller: ctrl, onBack: () {}),
            ),
          ),
        );
        await tester.pump();
        expect(tester.takeException(), isNull, reason: 'mobile=$mobile');
        if (!mobile) {
          expect(find.text('Language'), findsWidgets);
          final guide = find.text('Skill installation guide');
          await tester.scrollUntilVisible(guide, 240, scrollable: find.byType(Scrollable).first);
          await tester.ensureVisible(guide);
          await tester.pumpAndSettle();
          await tester.tap(guide);
          expect((ctrl.windowService as _FakeWindowService).openedUrl,
              'https://drop.stacktao.cn/?lang=en#ai-install');
        }
        // The list keeps its scroll offset across the two passes; start at the top.
        await tester.drag(find.byType(ListView), const Offset(0, 6000));
        await tester.pumpAndSettle();
        // Row heights vary by platform. Check for each section as it passes
        // through the viewport instead of assuming it remains built at the end.
        final account = find.text('Account & Security');
        final relay = find.text('P2P relay');
        var sawAccount = account.evaluate().isNotEmpty;
        var sawRelay = relay.evaluate().isNotEmpty;
        for (var i = 0; i < 10; i++) {
          await tester.drag(find.byType(ListView), const Offset(0, -340));
          await tester.pump();
          expect(tester.takeException(), isNull, reason: 'mobile=$mobile step=$i');
          sawAccount |= account.evaluate().isNotEmpty;
          sawRelay |= relay.evaluate().isNotEmpty;
        }
        expect(sawAccount, isTrue, reason: 'account settings, mobile=$mobile');
        expect(sawRelay, isTrue, reason: 'relay settings, mobile=$mobile');
      }
    });
  });

  testWidgets('desktop selection Done aligns right and batch delete confirms', (tester) async {
    tester.view.physicalSize = const Size(380, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final ctrl = _TestController(_FakeWindowService(mobile: false, windows: false));
    addTearDown(ctrl.dispose);
    ctrl.items = [_item('a', cloud: true), _item('b', cloud: true)];
    ctrl.user = UserProfile(id: 'u1', username: 'alice');

    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(mobile: false, android: false),
        home: DrawerScreen(controller: ctrl),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text(l10n.multiSelect));
    await tester.pumpAndSettle();

    // Done button must sit flush to the right edge of the 380px strip, not
    // halfway across because of Flexible + Spacer splitting free space.
    final doneRect = tester.getRect(find.text(l10n.done));
    expect(doneRect.right, greaterThan(350));

    // Select one item and verify batch delete asks for confirmation.
    await tester.tap(find.text(_item('a').name));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text(l10n.removeCount(1)).hitTestable(), findsOneWidget);
    await tester.tap(find.text(l10n.removeCount(1)));
    await tester.pumpAndSettle();
    expect(find.text(l10n.removeSelectedTitle), findsOneWidget);

    await tester.tap(find.text(l10n.cancel));
    await tester.pumpAndSettle();
    expect(ctrl.deleted, isEmpty);

    await tester.tap(find.text(l10n.removeCount(1)));
    await tester.pumpAndSettle();
    await tester.tap(find.text(l10n.removeCount(1)).last);
    await tester.pumpAndSettle();
    expect(ctrl.deleted, ['a']);
  });

  test('AccountInfo parses self-service account metadata', () {
    final info = AccountInfo.fromJson({
      'id': 'u-1',
      'username': 'alice',
      'email': 'alice@example.com',
      'email_verified': true,
      'has_password': false,
      'google_linked': true,
      'email_binding_available': true,
    });
    expect(info.id, 'u-1');
    expect(info.username, 'alice');
    expect(info.email, 'alice@example.com');
    expect(info.emailVerified, isTrue);
    expect(info.hasPassword, isFalse);
    expect(info.googleLinked, isTrue);
    expect(info.emailBindingAvailable, isTrue);
  });
}
