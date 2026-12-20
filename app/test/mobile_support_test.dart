import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:dropdrawer_app/models/models.dart';
import 'package:dropdrawer_app/services/api_client.dart';
import 'package:dropdrawer_app/services/drawer_window_service.dart';
import 'package:dropdrawer_app/state/drawer_controller.dart';
import 'package:dropdrawer_app/ui/drawer_screen.dart';
import 'package:dropdrawer_app/ui/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeMobileWindowService extends DrawerWindowService {
  // Linux CI runs these tests; keep the fake on the platform it models.
  @override
  bool get isLinux => false;
  final bool ios;
  _FakeMobileWindowService({this.ios = true});

  @override
  bool get isWindows => false;

  @override
  bool get isIOS => ios;

  @override
  bool get isAndroid => !ios;

  @override
  bool get supportsEdgeDrawer => false;
}

class _MobileTestController extends DropDrawerController {
  final DrawerWindowService _mobileWindow;
  @override
  DrawerWindowService get windowService => _mobileWindow;

  final List<String> addedFiles = [];
  final List<String> addedTexts = [];

  _MobileTestController({bool ios = true})
      : _mobileWindow = _FakeMobileWindowService(ios: ios);

  @override
  Future<void> addFilesToDrawer(List<String> filePaths) async {
    addedFiles.addAll(filePaths);
  }

  @override
  Future<void> addTextToDrawer(String text) async {
    addedTexts.add(text);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('cold Android server link reaches login before onboarding ends', () async {
    SharedPreferences.setMockInitialValues({});
    const channel = MethodChannel('com.dropdrawer/mobile');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'consumePairLink') {
        return 'dropdrawer://server?url=https%3A%2F%2Ftest.example.com';
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final ctrl = _MobileTestController(ios: false);
    addTearDown(ctrl.dispose);
    await ctrl.bootstrap();
    expect(ctrl.showOnboarding, isTrue);
    expect(ctrl.serverUrl, 'https://test.example.com');
    expect(ctrl.serverLinkRevision, 1);
    expect(ctrl.isLoggedIn, isFalse);
  });

  test('Mobile thumbnail generation returns valid PNG without double-dispose', () async {
    final dir = await Directory.systemTemp.createTemp('dropdrawer-mobile-thumb-');
    try {
      final rec = ui.PictureRecorder();
      ui.Canvas(rec).drawColor(const ui.Color(0xff00aa88), ui.BlendMode.src);
      final pic = rec.endRecording();
      final img = await pic.toImage(6, 6);
      final png = await img.toByteData(format: ui.ImageByteFormat.png);
      img.dispose();
      pic.dispose();

      final file = File('${dir.path}/photo.png');
      await file.writeAsBytes(png!.buffer.asUint8List());

      final thumb = await _FakeMobileWindowService().generateThumbnailBase64(file.path);
      expect(thumb, isNotNull);
      expect(base64Decode(thumb!).take(4), [137, 80, 78, 71]);
    } finally {
      await dir.delete(recursive: true);
    }
  });

  test('Incoming mobile share payload queues while logged out and reports banner', () async {
    final ctrl = _MobileTestController();
    await ctrl.handleIncomingSharePayload(['/tmp/a.png'], ['hello mobile']);
    expect(ctrl.addedFiles, isEmpty);
    expect(ctrl.addedTexts, isEmpty);
    expect(ctrl.statusBanner, contains('登录后将自动同步'));
    ctrl.dispose();
  });

  test('cold mobile shares wait for encryption state and drain once', () async {
    final ctrl = _MobileTestController(ios: false)
      ..user = UserProfile(id: 'one', username: 'one')
      ..token = 'session'
      ..deviceId = 'phone'
      ..debugApi = ApiClient(baseUrl: 'https://test.example.com');
    addTearDown(ctrl.dispose);
    const channel = MethodChannel('com.dropdrawer/mobile');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var pending = true;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'consumePendingShares' && pending) {
        pending = false;
        return {'files': ['photo.png'], 'texts': ['note']};
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await ctrl.checkPendingMobileShares();
    expect(ctrl.addedFiles, isEmpty);
    expect(ctrl.addedTexts, isEmpty);
    ctrl.e2ee.state = const E2eeState(enabled: true);
    await ctrl.checkPendingMobileShares();
    expect(ctrl.addedTexts, isEmpty);
    ctrl.e2ee.state = const E2eeState();
    ctrl.teamId = 'other';
    await ctrl.checkPendingMobileShares();
    expect(ctrl.addedFiles, isEmpty);
    expect(ctrl.addedTexts, isEmpty);
    ctrl.teamId = null;
    await ctrl.checkPendingMobileShares();
    await ctrl.checkPendingMobileShares();
    expect(ctrl.addedFiles, ['photo.png']);
    expect(ctrl.addedTexts, ['note']);
  });

  test('a reconnect after offline launch resumes a pending mobile share', () async {
    final ctrl = _MobileTestController(ios: false)
      ..user = UserProfile(id: 'one', username: 'one')
      ..token = 'session'
      ..deviceId = 'phone'
      ..debugApi = ApiClient(baseUrl: 'https://test.example.com', token: 'session');
    addTearDown(ctrl.dispose);
    await ctrl.handleIncomingSharePayload([], ['offline']);
    final client = MockClient((req) async {
      expect(req.url.path, '/api/e2ee/state');
      return http.Response('{"enabled":false}', 200);
    });
    await http.runWithClient(() async {
      ctrl.debugHandleWsMessage('{"type":"snapshot","payload":{"devices":[],"items":[]}}');
      await Future<void>.delayed(Duration.zero);
      expect(ctrl.e2ee.stateKnown, isTrue);
    }, () => client);
    expect(ctrl.addedTexts, ['offline']);
  });

  test('logout drops shared content queued for the previous account', () async {
    SharedPreferences.setMockInitialValues({});
    final ctrl = _MobileTestController(ios: false)
      ..user = UserProfile(id: 'one', username: 'one')
      ..token = 'session'
      ..debugApi = ApiClient(baseUrl: 'https://test.example.com');
    addTearDown(ctrl.dispose);
    await ctrl.handleIncomingSharePayload(['private.png'], ['private']);
    await ctrl.logout();
    ctrl
      ..user = UserProfile(id: 'two', username: 'two')
      ..token = 'another'
      ..deviceId = 'other'
      ..debugApi = ApiClient(baseUrl: 'https://test.example.com');
    ctrl.e2ee.state = const E2eeState();
    await ctrl.checkPendingMobileShares();
    expect(ctrl.addedFiles, isEmpty);
    expect(ctrl.addedTexts, isEmpty);
  });

  test('Mobile consumePendingShares parses files and texts from method channel', () async {
    const channel = MethodChannel('com.dropdrawer/mobile');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'consumePendingShares') {
        return {
          'files': ['/tmp/shared.jpg'],
          'texts': ['https://example.com'],
        };
      }
      return null;
    });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    final service = _FakeMobileWindowService(ios: false);
    final payload = await service.consumePendingShares();
    expect(payload['files'], ['/tmp/shared.jpg']);
    expect(payload['texts'], ['https://example.com']);
  });

  test('Android pickMediaNative uses native com.dropdrawer/mobile photo picker', () async {
    const channel = MethodChannel('com.dropdrawer/mobile');
    String? invokedMethod;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      invokedMethod = call.method;
      if (call.method == 'pickMedia') {
        return ['/tmp/photo_1.jpg', '/tmp/video_2.mp4'];
      }
      return null;
    });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    final service = _FakeMobileWindowService(ios: false);
    final paths = await service.pickMediaNative();
    expect(invokedMethod, 'pickMedia');
    expect(paths, ['/tmp/photo_1.jpg', '/tmp/video_2.mp4']);
  });

  testWidgets('Mobile DrawerScreen renders touch quick actions and mobile empty copy', (tester) async {
    final ctrl = _MobileTestController();
    ctrl.user = UserProfile(id: 'u1', username: 'alice');
    ctrl.token = 'tok';

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(useMaterial3: true).copyWith(
          scaffoldBackgroundColor: const Color(0xFF141417),
          dividerColor: MacPalette.hairline,
        ),
        home: DrawerScreen(controller: ctrl),
      ),
    );
    await tester.pump();

    expect(find.textContaining('分享 → DropDrawer'), findsOneWidget);
    // Android: the floating add button opens a sheet with the add choices.
    await tester.tap(find.byTooltip('添加'));
    await tester.pumpAndSettle();
    expect(find.text('选取文件'), findsOneWidget);
    expect(find.text('照片图库'), findsOneWidget);
    expect(find.text('粘贴'), findsOneWidget);
    ctrl.dispose();
  });
}
