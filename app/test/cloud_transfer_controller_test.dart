import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dropdrawer_app/l10n/l10n.dart';
import 'package:dropdrawer_app/models/models.dart';
import 'package:dropdrawer_app/services/api_client.dart';
import 'package:dropdrawer_app/services/drawer_window_service.dart';
import 'package:dropdrawer_app/state/drawer_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

Map<String, dynamic> _json(String id, {bool cached = false}) => {
  'id': id,
  'name': '$id.txt',
  'user_id': 'account',
  'owner_device_id': 'source',
  'size': 4,
  'kind': 'file',
  'cloud_ready': cached,
  'transfer_mode': cached ? 'cloud_cached' : 'p2p_only',
};

class _Window extends DrawerWindowService {
  final updates = <({bool active, int percent, int max})>[];
  @override
  bool get isLinux => false;
  @override
  bool get isAndroid => true;
  @override
  bool get hasDesktopChannel => false;
  @override
  Future<void> updateMobileTransferService({
    required bool active,
    String title = '',
    String detail = '',
    int progress = 0,
    int max = 0,
  }) async {
    updates.add((active: active, percent: progress, max: max));
  }
}

class _Controller extends DropDrawerController {
  final _window = _Window();
  @override
  _Window get windowService => _window;
}

class _Api extends ApiClient {
  _Api() : super(baseUrl: 'https://drawer.example');
  final uploads = <({String id, String? backend})>[];
  int shareCalls = 0;

  @override
  Future<List<DrawerItem>> listItems({String? deviceId, String? teamId}) async =>
      [DrawerItem.fromJson({..._json('team-file'), 'team_id': teamId})];

  @override
  Future<ShareLinkInfo> createShareLink({
    required String itemId,
    String? passcode,
    int? expiresHours,
    int? maxDownloads,
    Map<String, dynamic>? e2ee,
  }) async {
    shareCalls++;
    throw StateError('unexpected share request');
  }

  final plans = <String>[];
  final downloads = <String>[];
  final failing = <String>{};
  final started = Completer<void>();
  final release = Completer<void>();
  bool pause = false;
  bool noSource = false;
  bool socketClosedOnCancel = false;
  Completer<void>? planning;

  Future<void> finish(String id, TransferCancelToken token) async {
    if (!started.isCompleted) started.complete();
    if (pause) await release.future;
    if (token.isCancelled) {
      if (socketClosedOnCancel) throw const SocketException('stream closed');
      throw TransferCancelledException();
    }
    if (failing.contains(id)) throw const SocketException('offline');
  }

  @override
  Future<DrawerItem> uploadItemFile({
    required String itemId,
    required File file,
    String? storageBackendId,
    void Function(int sent, int total)? onProgress,
    void Function()? onAwaitingConfirmation,
    TransferCancelToken? cancelToken,
    int maxPrehashBytes = maxClientPrehashBytes,
  }) async {
    uploads.add((id: itemId, backend: storageBackendId));
    final total = await file.length();
    onProgress?.call(total, total);
    onAwaitingConfirmation?.call();
    await finish(itemId, cancelToken!);
    return DrawerItem.fromJson(_json(itemId, cached: true));
  }

  @override
  Future<DownloadPlan> getDownloadPlan(
    String itemId, {
    required String requesterDeviceId,
    bool preferReplica = true,
    TransferCancelToken? cancelToken,
  }) async {
    plans.add(itemId);
    await planning?.future;
    return DownloadPlan(
      itemId: itemId,
      cloud: noSource ? null : CloudDownloadInfo(url: itemId, isDirectUrl: false, backendName: 'Remote'),
    );
  }

  @override
  Future<String> downloadFromCloud({
    required CloudDownloadInfo cloud,
    required String destPath,
    int? expectedSize,
    void Function(int received, int total)? onProgress,
    TransferCancelToken? cancelToken,
  }) async {
    expect(expectedSize, 4);
    downloads.add(cloud.url);
    onProgress?.call(4, 0);
    await finish(cloud.url, cancelToken!);
    await File(destPath).writeAsString('data');
    return destPath;
  }

  @override
  Future<({List<String> deletedIds, List<String> failedIds})> batchDeleteItems({
    List<String> itemIds = const [],
    bool clearAll = false,
    String? teamId,
  }) async => (deletedIds: ['local'], failedIds: ['remote']);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late File source;
  late SharedPreferences prefs;
  late _Controller c;
  late _Api api;
  final local = DrawerItem.fromJson(_json('local'));
  final remote = DrawerItem.fromJson(_json('remote', cached: true));

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    dir = await Directory.systemTemp.createTemp('drawer-cloud-');
    source = await File('${dir.path}/local.txt').writeAsString('data');
    api = _Api();
    c = _Controller()
      ..debugApi = api
      ..deviceId = 'this-device'
      ..customDownloadDir = dir.path
      ..items = [local, remote];
    c.localFilePaths[local.id] = source.path;
  });

  tearDown(() async {
    c.dispose();
    await dir.delete(recursive: true);
  });

  test(
    'upload remains active through confirmation, rejects duplicate starts, then clears pending state',
    () async {
      api.pause = true;
      final upload = c.cacheItemToCloud(local.id, source.path, storageBackendId: 'chosen');
      await api.started.future;
      final waiting = c.activeTransfers[local.id]!;
      expect(waiting.awaitingUploadConfirmation, isTrue);
      expect(waiting.finished, isFalse);
      expect(c.activeTransferCount, 1);
      expect(c.windowService.updates.last, (active: true, percent: 0, max: 0));
      final pending = jsonDecode(prefs.getString('pending_cloud_uploads')!);
      expect(pending[local.id], {'path': source.path, 'storage_backend_id': 'chosen'});
      await c.cacheItemToCloud(local.id, source.path);
      expect(api.uploads, hasLength(1));
      api.release.complete();
      await upload;
      await Future<void>.delayed(Duration.zero);
      expect(c.activeTransfers[local.id]!.savedPath, source.path);
      expect(c.windowService.updates.last.active, isFalse);
      expect(c.pendingCloudUploadCount, 0);
      expect(prefs.containsKey('pending_cloud_uploads'), isFalse);
      expect(await source.readAsString(), 'data');
    },
  );

  test('a failed upload retries the original backend, not the current default', () async {
    api.failing.add(local.id);
    await c.cacheItemToCloud(local.id, source.path, storageBackendId: 'chosen');
    expect(c.pendingCloudUploadCount, 1);
    expect(c.activeTransfers[local.id]!.error, contains('offline'));
    expect(c.activeTransferCount, 0);
    api.failing.clear();
    await c.retryTransfer(local);
    expect(api.uploads.last, (id: local.id, backend: 'chosen'));
    expect(c.activeTransfers[local.id]!.error, isNull);
    expect(c.pendingCloudUploadCount, 0);
  });

  test('a snapshot retries only pending files still missing from the cloud', () async {
    api.failing.add(local.id);
    await c.cacheItemToCloud(local.id, source.path, storageBackendId: 'chosen');
    api.failing.clear();
    final complete = Completer<void>();
    c.addListener(() {
      if (!complete.isCompleted && c.pendingCloudUploadCount == 0) complete.complete();
    });
    c.debugHandleWsMessage(
      jsonEncode({
        'type': 'snapshot',
        'payload': {
          'items': [_json('local')],
          'devices': [],
        },
      }),
    );
    await complete.future.timeout(const Duration(seconds: 3));
    expect(api.uploads, [(id: 'local', backend: 'chosen'), (id: 'local', backend: 'chosen')]);
    expect(c.activeTransfers[local.id]!.finished, isTrue);
  });

  test('a personal snapshot preserves a pending team upload until the team reopens', () async {
    final team = DrawerItem.fromJson({..._json('team-file'), 'team_id': 't1'});
    c.teamId = 't1';
    c.items = [team];
    api.failing.add(team.id);
    await c.cacheItemToCloud(team.id, source.path, storageBackendId: 'chosen');
    api.failing.clear();
    c.teamId = null;
    final snapshot = jsonEncode({
      'type': 'snapshot',
      'payload': {'devices': [], 'items': [_json('local')]},
    });
    c.debugHandleWsMessage(snapshot);
    expect(c.pendingCloudUploadCount, 1);
    expect(api.uploads, hasLength(1));

    final complete = Completer<void>();
    c.addListener(() {
      if (!complete.isCompleted && c.pendingCloudUploadCount == 0) complete.complete();
    });
    c.teamId = 't1';
    c.debugHandleWsMessage(snapshot);
    await complete.future.timeout(const Duration(seconds: 3));
    expect(api.uploads, List.filled(2, (id: team.id, backend: 'chosen')));
  });

  test('cancel upload clears its retry entry and leaves the source intact', () async {
    api.pause = true;
    final upload = c.cacheItemToCloud(local.id, source.path);
    await api.started.future;
    c.cancelTransfer(local.id);
    expect(c.isCancelling(local.id), isTrue);
    api.release.complete();
    await upload;
    expect(c.statusBanner, l10n.uploadCanceled);
    expect(c.pendingCloudUploadCount, 0);
    expect(c.activeTransfers, isEmpty);
    expect(c.isCancelling(local.id), isFalse);
    expect(await source.readAsString(), 'data');
  });

  test('cancelled prerequisite upload prevents any request to create a share', () async {
    api.pause = true;
    api.socketClosedOnCancel = true;
    final sharing = expectLater(c.createShareLinkForItem(local), throwsA(isA<StateError>()));
    await api.started.future;
    c.cancelTransfer(local.id);
    api.release.complete();
    await sharing;
    expect(api.shareCalls, 0);
    expect(c.activeTransfers, isEmpty);
    expect(c.pendingCloudUploadCount, 0);
  });

  test('download with unknown length uses the expected size and persists the completed copy', () async {
    api.pause = true;
    final download = c.downloadItem(remote);
    await api.started.future;
    expect(c.windowService.updates.last, (active: true, percent: 100, max: 100));
    expect(c.activeTransfers[remote.id]!.total, 4);
    await c.downloadItem(remote);
    expect(api.plans, [remote.id]);
    api.release.complete();
    await download;
    await Future<void>.delayed(Duration.zero);
    final path = c.localFilePaths[remote.id]!;
    expect(await File(path).readAsString(), 'data');
    expect(jsonDecode(prefs.getString('local_file_paths')!)[remote.id], path);
    expect(c.activeTransfers[remote.id]!.savedPath, path);
    expect(c.statusBanner, l10n.downloadedFromBackend('Remote'));
    expect(c.windowService.updates.last.active, isFalse);
  });

  test('failed downloads can retry without losing a previous copy', () async {
    final previous = await File('${dir.path}/remote.txt').writeAsString('original');
    c.localFilePaths[remote.id] = previous.path;
    api.failing.add(remote.id);
    await c.downloadItem(remote);
    expect(c.activeTransfers[remote.id]!.error, contains('offline'));
    expect(await previous.readAsString(), 'original');
    expect(c.activeTransferCount, 0);
    api.failing.clear();
    await c.retryTransfer(remote);
    expect(api.downloads, hasLength(2));
    expect(c.activeTransfers[remote.id]!.error, isNull);
  });

  for (final socketError in [false, true]) {
    test('download cancellation stops Android service (socket closed: $socketError)', () async {
      api.pause = true;
      api.socketClosedOnCancel = socketError;
      final download = c.downloadItem(remote);
      await api.started.future;
      c.cancelTransfer(remote.id);
      expect(c.isCancelling(remote.id), isTrue);
      api.release.complete();
      await download;
      expect(c.activeTransfers, isEmpty);
      expect(c.statusBanner, l10n.downloadCanceled);
      expect(c.windowService.updates.last.active, isFalse);
      expect(c.localFilePaths.containsKey(remote.id), isFalse);
    });
  }

  test('preparation cancellation discards a late download plan and releases the path', () async {
    api.planning = Completer<void>();
    final preparing = c.downloadItem(remote);
    await Future<void>.delayed(Duration.zero);
    expect(api.plans, [remote.id]);
    c.cancelTransfer(remote.id);
    expect(c.activeTransfers, isEmpty);
    api.planning!.complete();
    await preparing;
    expect(api.downloads, isEmpty);
    await c.downloadItem(remote);
    expect(c.activeTransfers[remote.id]!.savedPath, dir.uri.resolve('remote.txt').toFilePath());
  });

  test('batch download excludes failed and unavailable sources from success count', () async {
    api.noSource = true;
    await c.batchDownloadItems([local, remote]);
    expect(c.statusBanner, contains(l10n.noDownloadSource));
    expect(c.activeTransfers, isEmpty);
    api.noSource = false;
    await c.batchDownloadItems([local, remote]);
    expect(api.downloads, [remote.id]);
    await c.batchDownloadItems([remote]);
    expect(c.statusBanner, l10n.nothingToDownloadTextItemsAnd);
  });

  test('batch cache never reports failed or prohibited uploads as saved', () async {
    api.failing.add(local.id);
    await c.batchCacheToCloud(c.items);
    expect(c.statusBanner, contains('offline'));
    c.clientConfig = const ClientConfig(features: ClientFeatures(cloudUploadEnabled: false));
    await c.batchCacheToCloud(c.items);
    expect(c.statusBanner, l10n.cloudUploadsAreTurnedOffOn2);
    expect(api.uploads, hasLength(1));
  });

  test('mixed batches count only actual successes', () async {
    api.failing.add('broken');
    final broken = DrawerItem.fromJson(_json('broken'));
    c.localFilePaths[broken.id] = source.path;
    await c.batchCacheToCloud([local, broken]);
    expect(c.statusBanner, l10n.savedFilesToCloud(1));
    c.localFilePaths.remove(broken.id);
    await c.batchDownloadItems([remote, DrawerItem.fromJson(_json('broken', cached: true))]);
    expect(c.statusBanner, l10n.downloadsStartedTo(1, dir.path));
  });

  test('partial batch delete only clears confirmed items and their pending uploads', () async {
    api.failing.add(local.id);
    await c.cacheItemToCloud(local.id, source.path);
    await c.clearDrawer();
    expect(c.items.single.id, remote.id);
    expect(c.localFilePaths, isEmpty);
    expect(c.pendingCloudUploadCount, 0);
    expect(c.statusBanner, l10n.clearedWithFailures(1, 1));
    expect(await source.exists(), isTrue);
  });
}
