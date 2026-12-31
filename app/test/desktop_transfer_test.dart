import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;
import 'package:dropdrawer_app/services/drawer_window_service.dart';
import 'package:dropdrawer_app/models/models.dart';
import 'package:dropdrawer_app/l10n/l10n.dart';
import 'package:dropdrawer_app/services/p2p_ffi.dart';
import 'package:dropdrawer_app/state/drawer_controller.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

class PlatformPaths extends PathProviderPlatform {
  PlatformPaths(this.dir);
  final String dir;
  @override
  Future<String?> getApplicationSupportPath() async => dir;
  @override
  Future<String?> getTemporaryPath() async => '$dir/cache';
}

class LocalHttp extends HttpOverrides {}

class Bridge extends P2pFfiBridge {
  final events = <Map<String, dynamic>>[];
  int sequence = 0;
  final startedRelays = <String?>[];
  bool skippedLegacyResume = false;
  bool available = true;
  @override
  bool loadLibrary() => available;
  @override
  LocalNodeInfo start({
    required String dataDir,
    String? customRelayUrl,
    bool disableRelay = false,
    String? logDir,
  }) {
    startedRelays.add(customRelayUrl);
    return nodeInfo();
  }
  @override
  LocalNodeInfo nodeInfo() => address;
  LocalNodeInfo address = LocalNodeInfo(nodeId: 'local', directAddrs: []);
  @override
  List<Map<String, dynamic>> pollEvents() {
    final batch = [...events];
    events.clear();
    return batch;
  }

  @override
  String downloadFile({
    required String itemId,
    required String remoteNodeId,
    String? remoteRelayUrl,
    required List<String> remoteDirectAddrs,
    required String transferToken,
    required String destPath,
    bool skipLegacyResume = false,
    String? replicaHash,
  }) {
    skippedLegacyResume = skipLegacyResume;
    return '${++sequence}';
  }

  @override
  void cancelTransfer(String id) {}
  @override
  void shutdown() {}
}

class WindowsDrawer extends DrawerWindowService {
  // Linux CI runs these tests; keep the fake on the platform it models.
  @override
  bool get isLinux => false;
  @override
  bool get isWindows => true;
}

class Controller extends DropDrawerController {
  Controller({super.initialPrefs});
  final _bridge = Bridge();
  @override
  Bridge get p2p => _bridge;
}

class AndroidDrawer extends DrawerWindowService {
  @override
  bool get isAndroid => true;
  @override
  bool get hasDesktopChannel => false;
  @override
  bool get supportsEdgeDrawer => false;
}

class AndroidController extends Controller {
  final _window = AndroidDrawer();
  @override
  AndroidDrawer get windowService => _window;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('Android upgrades indexed cache copies and pending uploads before cache eviction', () async {
    final dir = await Directory.systemTemp.createTemp();
    final previousPaths = PathProviderPlatform.instance;
    final cache = Directory('${dir.path}/cache');
    final old = File('${cache.path}/shared_incoming/photo.jpg');
    final picked = File('${cache.path}/file_picker/123/photo.jpg');
    final existing = File('${dir.path}/drawer_imports/photo.jpg');
    for (final file in [old, picked, existing]) {
      await file.parent.create(recursive: true);
      await file.writeAsString(file.path);
    }
    PathProviderPlatform.instance = PlatformPaths(dir.path);
    SharedPreferences.setMockInitialValues({
      'auth_token': 'test',
      'username': 'tester',
      'user_id': 'u',
      'device_id': 'd',
      'server_url': 'http://127.0.0.1:1',
      'local_file_paths': jsonEncode({'old': old.path, 'alias': old.path}),
      'pending_cloud_uploads': jsonEncode({'old': {'path': old.path, 'storage_backend_id': 'b'}}),
    });
    final ctrl = AndroidController();
    ctrl.p2p.available = false;
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const mobile = MethodChannel('com.dropdrawer/mobile');
    messenger.setMockMethodCallHandler(mobile, (_) async => null);
    try {
      await ctrl.bootstrap();
      final prefs = await SharedPreferences.getInstance();
      final paths = jsonDecode(prefs.getString('local_file_paths')!) as Map;
      final uploads = jsonDecode(prefs.getString('pending_cloud_uploads')!) as Map;
      final migrated = paths['old'] as String;
      expect(migrated, isNot(old.path));
      expect(paths['alias'], migrated);
      expect(uploads['old'], {'path': migrated, 'storage_backend_id': 'b'});
      final second = await ctrl.windowService.retainAndroidImport(picked.path);
      expect(second, isNot(migrated));
      expect(await ctrl.windowService.retainAndroidImport(existing.path), existing.path);
      await cache.delete(recursive: true);
      expect(await File(migrated).readAsString(), old.path);
      expect(await File(second).readAsString(), picked.path);
      expect(await existing.readAsString(), existing.path);
    } finally {
      ctrl.dispose();
      messenger.setMockMethodCallHandler(mobile, null);
      PathProviderPlatform.instance = previousPaths;
      await dir.delete(recursive: true);
    }
  });

  test(
    'clipboard cleanup preserves registered screenshots and unrelated files',
    () async {
      final root = await Directory.systemTemp.createTemp();
      try {
        PathProviderPlatform.instance = PlatformPaths(root.path);
        final dir = Directory('${root.path}/clipboard');
        await dir.create();
        for (final name in [
          'Screenshot-1.png',
          'Screenshot-2.png',
          'unrelated.png',
        ]) {
          final f = File('${dir.path}/$name');
          await f.writeAsString('fixture');
          await f.setLastModified(
            DateTime.now().subtract(const Duration(days: 2)),
          );
        }
        final retained = File('${dir.path}/Screenshot-1.png');
        await WindowsDrawer().pruneClipboardFiles([retained.path]);
        expect(await retained.exists(), true);
        expect(await File('${dir.path}/Screenshot-2.png').exists(), false);
        expect(await File('${dir.path}/unrelated.png').exists(), true);
      } finally {
        await root.delete(recursive: true);
      }
    },
  );

  test('Windows thumbnail returns valid PNG data', () async {
    final dir = await Directory.systemTemp.createTemp();
    try {
      final rec = ui.PictureRecorder();
      ui.Canvas(rec).drawColor(const ui.Color(0xffff0000), ui.BlendMode.src);
      final pic = rec.endRecording();
      final img = await pic.toImage(4, 4);
      final png = await img.toByteData(format: ui.ImageByteFormat.png);
      img.dispose();
      pic.dispose();
      final file = File('${dir.path}/sample.png');
      await file.writeAsBytes(png!.buffer.asUint8List());
      final thumbnail = await WindowsDrawer().generateThumbnailBase64(
        file.path,
      );
      expect(base64Decode(thumbnail!).take(4), [137, 80, 78, 71]);
    } finally {
      await dir.delete(recursive: true);
    }
  });

  test('sign-out discards pending imports and share responses', () async {
    await HttpOverrides.runWithHttpOverrides(() async {
      final dir = await Directory.systemTemp.createTemp();
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final importStarted = Completer<void>();
      final sharesStarted = Completer<void>();
      final uploadStarted = Completer<void>();
      final release = Completer<void>();
      var creates = 0;
      server.listen((request) async {
        await request.drain<void>();
        final isImport = request.uri.path == '/api/drawer/items';
        if (isImport) {
          creates++;
          if (!importStarted.isCompleted) importStarted.complete();
        } else if (request.uri.path.endsWith('/upload-plan')) {
          uploadStarted.complete();
          await release.future;
          await request.response.close();
          return;
        } else if (request.uri.path == '/api/shares') {
          sharesStarted.complete();
        }
        await release.future;
        request.response.write(jsonEncode(isImport
            ? {'id': 'old', 'user_id': 'u', 'owner_device_id': 'd', 'name': 'old'}
            : [{'code': 'old', 'item_id': 'old', 'item_name': 'old', 'share_path': '/s/old'}]));
        await request.response.close();
      });
      SharedPreferences.setMockInitialValues({
        'server_url': 'http://127.0.0.1:${server.port}',
        'auth_token': 'fixture',
        'username': 'old',
        'user_id': 'u',
        'device_id': 'd',
      });
      final ctrl = Controller(initialPrefs: await SharedPreferences.getInstance());
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const channel = MethodChannel('com.dropdrawer/drawer_window');
      messenger.setMockMethodCallHandler(channel, (_) async => null);
      try {
        final file = await File('${dir.path}/fixture.txt').writeAsString('fixture');
        ctrl.e2ee.serverSupports = false; // Legacy server fixture.
        final operations = Future.wait([
          ctrl.addFilesToDrawer([file.path, file.path]),
          ctrl.refreshShareLinks(),
          ctrl.cacheItemToCloud('upload', file.path),
        ]);
        await Future.wait([importStarted.future, sharesStarted.future, uploadStarted.future])
            .timeout(const Duration(seconds: 5));
        await ctrl.logout();
        release.complete();
        await operations;
        expect(creates, 1);
        expect(ctrl.items, isEmpty);
        expect(ctrl.localFilePaths, isEmpty);
        expect(ctrl.shareLinks, isEmpty);
        expect(ctrl.pendingDrops, isEmpty);
        expect(ctrl.activeTransfers, isEmpty);
        expect(ctrl.statusBanner, isNot(l10n.uploadCanceled));
      } finally {
        if (!release.isCompleted) release.complete();
        ctrl.dispose();
        messenger.setMockMethodCallHandler(channel, null);
        await server.close(force: true);
        await dir.delete(recursive: true);
      }
    }, LocalHttp());
  });

  test(
    'a connected client publishes new P2P addresses and retains a late download',
    () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final dir = await Directory.systemTemp.createTemp(
          'dropdrawer-controller-',
        );
        final root = 'http://127.0.0.1:${server.port}';
        var plans = 0;
        var firstConfig = true;
        var encryptionEnabled = false;
        var failStateRead = false;
        final bothCloudDownloads = Completer<void>();
        var cloudDownloads = 0;
        var offerReplica = false;
        String? accountRelay;
        final preferences = <String?>[];
        WebSocket? socket;
        final addresses = <List<dynamic>>[];
        server.listen((r) async {
          final path = r.uri.path;
          if (path == '/ws') {
            socket = await WebSocketTransformer.upgrade(r);
            socket!.listen((message) {
              final event = jsonDecode(message as String);
              if (event['type'] == 'update_node_addr') {
                addresses.add(event['payload']['direct_addrs'] as List<dynamic>);
              }
            });
            return;
          }
          final requestBody = await utf8.decoder.bind(r).join();
          dynamic body;
          if (path == '/api/e2ee/state') {
            if (failStateRead) {
              r.response.statusCode = HttpStatus.serviceUnavailable;
              await r.response.close();
              return;
            }
            body = {'enabled': encryptionEnabled};
          } else if (path == '/api/devices') {
            body = {
              'id': 'rx',
              'user_id': 'u',
              'name': 'test',
              'platform': 'macos',
            };
          } else if (path == '/api/client/relay' || path == '/api/client/config') {
            if (path == '/api/client/config' && firstConfig) {
              firstConfig = false;
              r.response.statusCode = HttpStatus.serviceUnavailable;
              await r.response.close();
              return;
            }
            if (r.method == 'PUT') {
              accountRelay = jsonDecode(requestBody)['relay_url'] as String;
            }
            body = {'account_p2p_relay_url': accountRelay,
              'p2p_relay_url': accountRelay == null || accountRelay!.isEmpty
                  ? 'https://default.example' : accountRelay};
          } else if (path.contains('/same-name-') && path.endsWith('/download-plan')) {
            final id = r.uri.pathSegments[r.uri.pathSegments.length - 2];
            body = {
              'item_id': id,
              'cloud': {'url': '/bytes/$id', 'is_direct_url': false, 'backend_name': 'mock'},
            };
          } else if (path.startsWith('/bytes/')) {
            if (++cloudDownloads == 2) bothCloudDownloads.complete();
            await bothCloudDownloads.future.timeout(const Duration(seconds: 5));
            r.response.write(r.uri.pathSegments.last);
            await r.response.close();
            return;
          } else if (path.endsWith('download-plan')) {
            plans++;
            preferences.add(r.uri.queryParameters['prefer_replica']);
            body = {
              'item_id': 'item',
              'p2p': {
                'device_id': 'src',
                'iroh_node_id': 'fake',
                'transfer_token': 'test',
                if (offerReplica && preferences.last == 'true')
                  'replica_hash': 'fixture-hash',
              },
              'cloud': null,
            };
          } else {
            body = [];
          }
          r.response.write(jsonEncode(body));
          await r.response.close();
        });
        final ctrl = Controller();
        try {
          PathProviderPlatform.instance = PlatformPaths(dir.path);
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(
                const MethodChannel('com.dropdrawer/drawer_window'),
                (_) async => null,
              );
          SharedPreferences.setMockInitialValues({
            'server_url': root,
            'auth_token': 'fake',
            'username': 'test',
            'user_id': 'u',
            'custom_download_dir': dir.path,
          });
          await ctrl.bootstrap();
          expect(ctrl.p2pReady, true);
          expect(ctrl.p2p.startedRelays, ['https://default.example']);
          await ctrl.setCustomP2pRelayUrl('https://account.example');
          expect(accountRelay, 'https://account.example');
          expect(ctrl.preferredP2pRelayUrl, accountRelay);
          accountRelay = ''; // Another device selects the deployment default.
          await ctrl.refreshClientConfig();
          expect(ctrl.customP2pRelayUrl, isNull);
          expect(ctrl.preferredP2pRelayUrl, 'https://default.example');
          final item = DrawerItem.fromJson({
            'id': 'item',
            'user_id': 'u',
            'owner_device_id': 'src',
            'name': 'test.bin',
            'cloud_ready': false,
            'size': 5 * 1024 * 1024 * 1024,
            'owner_online': true,
          });
          ctrl.items = [
            item,
            DrawerItem.fromJson({
              'id': 'other',
              'user_id': 'u',
              'owner_device_id': 'src',
              'name': 'test.jpg',
            }),
          ];
          Future<void> until(bool Function() predicate) async {
            for (var i = 0; i < 200; i++) {
              if (predicate()) return;
              await Future<void>.delayed(const Duration(milliseconds: 30));
            }
            fail('missing expected state');
          }

          final pending = DrawerItem.fromJson({
            'id': 'pending', 'user_id': 'u', 'owner_device_id': 'src',
            'owner_online': true, 'name': 'pending.bin', 'cloud_ready': false,
          });
          expect(ctrl.canDownloadP2p(pending), false);
          expect(ctrl.unavailableSourceLabel(pending), l10n.waitingForDownloadSource);
          ctrl.devices = [DeviceInfo.fromJson({
            'id': 'src', 'user_id': 'u', 'name': 'source', 'platform': 'macos',
            'online': true, 'iroh_node_id': 'source-node',
          })];
          expect(ctrl.canDownloadP2p(pending), true);

          // The source is online but the receiving node failed to initialize.
          // With no cloud copy, the first attempt must diagnose the local failure,
          // then a fresh tap must recover the node and use the P2P plan.
          ctrl.p2pReady = false;
          ctrl.p2p.available = false;
          await ctrl.downloadItem(item);
          expect(ctrl.p2p.sequence, 0);
          expect(ctrl.statusBanner, contains(l10n.p2pLocalNotReady));
          ctrl.p2p.available = true;
          await ctrl.downloadItem(item);
          expect(ctrl.p2pReady, true);
          expect(ctrl.p2p.skippedLegacyResume, true);
          final dest = File('${dir.path}/test.bin');
          await dest.writeAsString('finished');
          ctrl.p2p.events.add({
            'item_id': 'item',
            'transfer_id': '1',
            'finished': true,
            'saved_path': dest.path,
          });
          // Native download has already saved the file, before the next 220 ms UI poll.
          ctrl.cancelTransfer(item.id);
          await ctrl.downloadItem(item);
          expect(plans, 2);
          await until(() => ctrl.p2p.events.isEmpty);
          expect(await dest.exists(), true);
          expect(ctrl.localFilePaths[item.id], dest.path);
          expect(ctrl.activeTransfers[item.id]?.finished, true);

          await until(() => addresses.isNotEmpty);
          expect(addresses.last, isEmpty);
          final previousAddresses = addresses.length;
          ctrl.p2p.address = LocalNodeInfo(
            nodeId: 'local',
            relayUrl: 'https://relay.example',
            directAddrs: ['192.0.2.5:1234'],
          );
          await until(() => addresses.length > previousAddresses);
          expect(addresses.last, ['192.0.2.5:1234']);

          // A bulk download must skip this verified local copy. If its file
          // disappears, the same item remains eligible for a download.
          await ctrl.batchDownloadItems([item]);
          expect(plans, 2);
          await dest.delete();
          offerReplica = true;
          await ctrl.batchDownloadItems([item]);
          ctrl.p2p.events.add({
            'item_id': 'item', 'transfer_id': '2',
            'finished': true, 'error': 'LAN replica unreachable',
          });
          await until(() => ctrl.p2p.sequence == 3);
          expect(preferences, ['true', 'true', 'true', 'false']);

          final pair = ['same-name-a', 'same-name-b'].map((id) => DrawerItem.fromJson({
            'id': id, 'user_id': 'u', 'owner_device_id': 'src', 'name': 'same.txt',
            'cloud_ready': true, 'transfer_mode': 'cloud_cached', 'size': utf8.encode(id).length,
          })).toList();
          await Future.wait(pair.map((item) => ctrl.downloadItem(item, cloudOnly: true)));
          for (final item in pair) {
            expect(await File(ctrl.localFilePaths[item.id]!).readAsString(), item.id);
          }

          // A transient failure can outlive the reconnect snapshot. Refresh
          // must recover without forcing another socket disconnect.
          ctrl.e2ee.invalidatePlaintext();
          failStateRead = true;
          await ctrl.refreshE2ee();
          expect(ctrl.debugClipboardPayload('retrying'), isNull);
          failStateRead = false;
          await ctrl.manualRefresh();

          // Another device can enable encryption while this socket is down.
          expect(ctrl.debugClipboardPayload('before'), {'text': 'before'});
          await socket!.close();
          await until(() => !ctrl.wsConnected);
          encryptionEnabled = true;
          expect(ctrl.debugClipboardPayload('offline'), isNull);
          await expectLater(ctrl.addTextToDrawer('offline'), throwsStateError);
          await ctrl.manualRefresh();
          await until(() => ctrl.wsConnected);
          socket!.add('{"type":"snapshot","payload":{"devices":[],"items":[]}}');
          await until(() => ctrl.e2ee.state.enabled);
          expect(ctrl.debugClipboardPayload('locked'), isNull);
          await expectLater(ctrl.addTextToDrawer('locked'), throwsStateError);
        } finally {
          await ctrl.logout();
          await socket?.close();
          await server.close(force: true);
          await dir.delete(recursive: true);
        }
      }, LocalHttp());
    },
  );
}
