part of 'drawer_controller.dart';

/// Downloads, cloud uploads, cancelling and batch operations.
extension DrawerTransfers on DropDrawerController {
  void cancelTransfer(String itemId) {
    final token = _activeCancelTokens[itemId];
    if (token == null) return;
    token.cancel();
    notifyTransferProgress(itemId);
    _changed();
  }

  bool isCancelling(String itemId) =>
      _activeCancelTokens[itemId]?.isCancelled ?? false;
  bool isCancellingSend(String transferId) =>
      _cancellingSends.contains(transferId);

  void _reportCloud(
    String key,
    TransferDirection direction,
    TransferOutcome outcome,
    int bytes, [
    Object? error,
  ]) {
    _transferReports.finish(
      key: key,
      direction: direction,
      path: TransferPath.cloud,
      outcome: outcome,
      bytes: bytes,
      error: error,
    );
    if (outcome == TransferOutcome.failed) {
      AppLog.instance?.warn('cloud ${direction.name} failed: $error');
    }
  }

  void cancelOutgoingTransfer(String transferId) {
    if (!_cancellingSends.add(transferId)) return;
    try {
      p2p.cancelTransfer(transferId);
      setBanner(l10n.cancelingSend);
    } catch (e) {
      _cancellingSends.remove(transferId);
      setBanner(l10n.cancelSendFailed(e));
    }
  }

  Future<void> retryTransfer(DrawerItem item) async {
    final prev = activeTransfers[item.id];
    activeTransfers.remove(item.id);
    _changed();
    if (prev?.channel == 'upload') {
      final pending = _pendingCloudUploads[item.id];
      final path = pending?.path ?? localFilePaths[item.id];
      if (path != null) {
        await cacheItemToCloud(
          item.id,
          path,
          storageBackendId: pending?.storageBackendId,
        );
      }
      return;
    }
    await downloadItem(item);
  }

  Future<void> _persistPendingCloudUploads() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (_pendingCloudUploads.isEmpty) {
        await prefs.remove('pending_cloud_uploads');
        return;
      }
      final encoded = <String, dynamic>{
        for (final e in _pendingCloudUploads.entries)
          e.key: {
            'path': e.value.path,
            if (e.value.storageBackendId != null)
              'storage_backend_id': e.value.storageBackendId,
          },
      };
      await prefs.setString('pending_cloud_uploads', jsonEncode(encoded));
    } catch (_) {}
  }

  void _resumePendingCloudUploads() {
    if (_api == null || _pendingCloudUploads.isEmpty) return;
    final itemsById = {for (final item in items) item.id: item};
    var changed = false;
    final toResume = <({String itemId, String path, String? backendId})>[];
    for (final entry in _pendingCloudUploads.entries.toList()) {
      final item = itemsById[entry.key];
      // A snapshot only covers one drawer. Another team's file may still be pending.
      if (item?.cloudReady == true || !File(entry.value.path).existsSync()) {
        _pendingCloudUploads.remove(entry.key);
        changed = true;
        continue;
      }
      if (item != null && !_activeCancelTokens.containsKey(entry.key)) {
        toResume.add((
          itemId: entry.key,
          path: entry.value.path,
          backendId: entry.value.storageBackendId,
        ));
      }
    }
    if (changed) {
      unawaited(_persistPendingCloudUploads());
    }
    for (final task in toResume) {
      unawaited(
        cacheItemToCloud(
          task.itemId,
          task.path,
          storageBackendId: task.backendId,
        ),
      );
    }
  }

  void _syncPlatformTransferState() {
    final running = activeTransfers.values.where((t) => !t.finished).toList();
    final outgoingCount = outgoingTransfers.values
        .where((t) => !t.finished)
        .length;
    final count = running.length + outgoingCount;
    unawaited(windowService.setActiveTransferCount(count));
    if (!windowService.isAndroid) return;
    if (count == 0) {
      unawaited(windowService.updateMobileTransferService(active: false));
      return;
    }
    final primary = running.isNotEmpty
        ? running.first
        : outgoingTransfers.values.firstWhere((t) => !t.finished);
    final itemName =
        items.where((i) => i.id == primary.itemId).firstOrNull?.name ??
        l10n.file;
    final isUpload = primary.channel == 'upload';
    final pct = primary.total > 0
        ? ((primary.transferred * 100) ~/ primary.total).clamp(0, 100)
        : 0;
    final title = isUpload
        ? (count > 1
              ? l10n.uploadingFilesToCloud(count)
              : l10n.uploadingToTheCloud)
        : (count > 1 ? l10n.transferringFiles(count) : l10n.transferringFile);
    final detail = primary.awaitingUploadConfirmation
        ? l10n.itemAwaitingCloudConfirmation(itemName)
        : (primary.total > 0 ? '$itemName · $pct%' : itemName);
    unawaited(
      windowService.updateMobileTransferService(
        active: true,
        title: title,
        detail: detail,
        progress: primary.awaitingUploadConfirmation ? 0 : pct,
        max: primary.awaitingUploadConfirmation ? 0 : 100,
      ),
    );
  }

  /// Uploads a local drawer file to the user's configured cloud/server storage backend.
  Future<void> cacheItemToCloud(
    String itemId,
    String filePath, {
    String? storageBackendId,
    DrawerItem? sourceItem,
  }) async {
    final item = sourceItem ?? items.where((i) => i.id == itemId).firstOrNull;
    final api = _api;
    if (api == null) return;
    if (!canUploadToCloud) {
      statusBanner = l10n.cloudUploadsAreTurnedOffOn2;
      _changed();
      return;
    }
    final file = File(filePath);
    if (!await file.exists()) {
      if (!identical(_api, api)) return;
      if (_pendingCloudUploads.remove(itemId) != null) {
        unawaited(_persistPendingCloudUploads());
      }
      return;
    }
    final total = await file.length();
    if (!identical(_api, api) || _activeCancelTokens.containsKey(itemId)) {
      return;
    }
    final cancelToken = TransferCancelToken();
    _activeCancelTokens[itemId] = cancelToken;

    _pendingCloudUploads[itemId] = (
      path: filePath,
      storageBackendId: storageBackendId,
    );
    unawaited(_persistPendingCloudUploads());

    final sw = Stopwatch()..start();
    var lastNotifyMs = 0;
    final reportKey = 'upload:$itemId';
    _transferReports.begin(reportKey);

    activeTransfers[itemId] = TransferProgress(
      itemId: itemId,
      transferred: 0,
      total: total,
      speedBps: 0,
      channel: 'upload',
      finished: false,
    );
    _syncPlatformTransferState();
    _changed();

    File? upload;
    try {
      // Encrypted items upload an encrypted copy.
      // Only legacy servers without E2EE can safely resume without metadata.
      if (item == null && e2ee.serverSupports) throw StateError(l10n.e2eeNeedsKey);
      upload = await _uploadCopy(itemId, file, item?.encryption, item?.teamId);
      await api.uploadItemFile(
        itemId: itemId,
        file: upload,
        storageBackendId: storageBackendId,
        cancelToken: cancelToken,
        onProgress: (sent, tot) {
          if (cancelToken.isCancelled || !identical(_api, api)) return;
          final elapsedMs = sw.elapsedMilliseconds;
          if (elapsedMs - lastNotifyMs < 120 && sent < tot) return;
          lastNotifyMs = elapsedMs;
          final bps = elapsedMs > 0 ? (sent * 1000 ~/ elapsedMs) : 0;
          activeTransfers[itemId] = TransferProgress(
            itemId: itemId,
            transferred: sent,
            total: tot,
            speedBps: bps,
            channel: 'upload',
            finished: false,
          );
          _syncPlatformTransferState();
          notifyTransferProgress(itemId);
        },
        onAwaitingConfirmation: () {
          if (cancelToken.isCancelled || !identical(_api, api)) return;
          activeTransfers[itemId] = TransferProgress(
            itemId: itemId,
            transferred: total,
            total: total,
            speedBps: 0,
            channel: 'upload',
            finished: false,
            awaitingUploadConfirmation: true,
          );
          _syncPlatformTransferState();
          notifyTransferProgress(itemId);
        },
      );
      if (!identical(_api, api)) return;
      _pendingCloudUploads.remove(itemId);
      unawaited(_persistPendingCloudUploads());
      activeTransfers[itemId] = TransferProgress(
        itemId: itemId,
        transferred: total,
        total: total,
        speedBps: 0,
        channel: 'upload',
        finished: true,
        savedPath: filePath,
      );
      statusBanner = l10n.savedToBackend(defaultStorageBackendName);
      _notifyTransferFinished(itemId);
      _reportCloud(
        reportKey,
        TransferDirection.send,
        TransferOutcome.ok,
        total,
      );
    } catch (e) {
      if (!identical(_api, api) || _activeCancelTokens[itemId] != cancelToken) {
        return;
      }
      final cancelled =
          e is TransferCancelledException || cancelToken.isCancelled;
      _reportCloud(
        reportKey,
        TransferDirection.send,
        cancelled ? TransferOutcome.cancelled : TransferOutcome.failed,
        0,
        e,
      );
      if (cancelled) {
        _pendingCloudUploads.remove(itemId);
        unawaited(_persistPendingCloudUploads());
        activeTransfers.remove(itemId);
        statusBanner = l10n.uploadCanceled;
      } else {
        activeTransfers[itemId] = TransferProgress(
          itemId: itemId,
          transferred: 0,
          total: total,
          speedBps: 0,
          channel: 'upload',
          finished: true,
          error: e.toString(),
        );
        statusBanner = l10n.cloudUploadFailed(e);
      }
    } finally {
      if (upload != null && upload.path != file.path) {
        unawaited(upload.delete().then((_) {}, onError: (Object _) {}));
      }
      if (identical(_activeCancelTokens[itemId], cancelToken)) {
        _activeCancelTokens.remove(itemId);
      }
      _syncPlatformTransferState();
    }
    _changed();
  }

  /// Downloads an item using P2P-first strategy, automatically falling back to cloud storage.
  Future<void> downloadItem(
    DrawerItem item, {
    bool cloudOnly = false,
    bool preferReplica = true,
  }) async {
    if (_api == null ||
        deviceId == null ||
        _activeCancelTokens.containsKey(item.id)) {
      return;
    }
    final record = item.encryption;
    if (record != null) {
      try {
        e2ee.contentKeyFor(record, team: item.teamId);
      } catch (_) {
        setBanner(l10n.e2eeNeedsKey);
        return;
      }
    }
    final cancel = TransferCancelToken();
    _activeCancelTokens[item.id] = cancel;
    activeTransfers[item.id] = TransferProgress(
      itemId: item.id,
      transferred: 0,
      total: item.size,
      speedBps: 0,
      channel: 'preparing',
      finished: false,
    );
    cancel.attach(() {
      if (activeTransfers[item.id]?.channel == 'preparing') {
        _downloadPaths.remove(cancel);
        _activeCancelTokens.remove(item.id);
        activeTransfers.remove(item.id);
        setBanner(l10n.downloadCanceled);
      } else {
        setBanner(l10n.cancelingDownload);
      }
    });
    _changed();
    try {
      final downloadsDir = await _resolveDownloadDir();
      if (cancel.isCancelled) return;
      final destPath = availableDownloadPath(
        downloadsDir,
        _downloadFileName(item.name),
        previousPath: localFilePaths[item.id],
        reserved: [
          ..._downloadPaths.values,
          for (final entry in localFilePaths.entries)
            if (entry.key != item.id) entry.value,
        ],
      );
      _downloadPaths[cancel] = destPath;
      final api = _api!;
      if (!cloudOnly &&
          item.transferMode != 'cloud_cached' &&
          (!p2pReady || _recoveringP2p != null)) {
        await _recoverP2pNode(api);
        if (cancel.isCancelled || !identical(_api, api)) return;
      }
      Future<DownloadPlan> fetchPlan() => api.getDownloadPlan(
        item.id,
        requesterDeviceId: deviceId!,
        preferReplica: preferReplica && !cloudOnly,
        cancelToken: cancel,
      );
      var plan = await fetchPlan();
      // Presence can briefly disappear while the source WebSocket reconnects.
      if (!cancel.isCancelled &&
          !cloudOnly &&
          p2pReady &&
          _ownerOnline(item) &&
          item.transferMode != 'cloud_cached' &&
          plan.p2p == null &&
          plan.cloud == null) {
        await Future<void>.delayed(const Duration(seconds: 4));
        if (cancel.isCancelled || !identical(_api, api)) return;
        plan = await fetchPlan();
      }
      if (cancel.isCancelled) return;

      if (!cloudOnly &&
          plan.p2p != null &&
          p2pReady &&
          plan.p2p!.deviceId != deviceId) {
        final id = p2p.downloadFile(
          itemId: item.id,
          remoteNodeId: plan.p2p!.irohNodeId,
          remoteRelayUrl: plan.p2p!.irohRelayUrl,
          remoteDirectAddrs: plan.p2p!.directAddrs,
          transferToken: e2ee.pullToken(item.id, plan.p2p!.transferToken),
          replicaHash: plan.p2p!.replicaHash,
          destPath: destPath,
          skipLegacyResume: _legacyNameIsShared(item, destPath),
        );
        _p2pDownloadIds[item.id] = id;
        if (plan.p2p!.replicaHash != null) _replicaDownloads.add(item.id);
        cancel.attach(() {
          try {
            p2p.cancelTransfer(id);
          } catch (e) {
            setBanner(l10n.cancelDownloadFailed(e));
          }
        });
        activeTransfers[item.id] = TransferProgress(
          itemId: item.id,
          transferred: 0,
          total: item.size,
          speedBps: 0,
          channel: DropDrawerController._tracksLiveP2pPath
              ? 'p2p_connecting'
              : 'p2p_direct',
          finished: false,
        );
        _changed();

        return;
      }

      if (plan.cloud != null) {
        await _downloadViaCloud(
          item.id,
          item.storedSize,
          plan.cloud!,
          destPath,
          cancel,
          encryption: item.encryption,
          team: item.teamId,
        );
        return;
      }

      if (!cloudOnly && !p2pReady && item.transferMode != 'cloud_cached') {
        throw StateError(l10n.p2pLocalNotReady);
      }
      throw StateError(l10n.noDownloadSource);
    } catch (e) {
      if (_activeCancelTokens[item.id] != cancel) return;
      activeTransfers.remove(item.id);
      statusBanner = cancel.isCancelled
          ? l10n.downloadCanceled
          : l10n.downloadFailedError(e);
      _changed();
    } finally {
      if (!_p2pDownloadIds.containsKey(item.id)) {
        _downloadPaths.remove(cancel);
        if (_activeCancelTokens[item.id] == cancel) {
          _activeCancelTokens.remove(item.id);
        }
      }
    }
  }

  Future<void> _downloadViaCloud(
    String itemId,
    int expectedSize,
    CloudDownloadInfo cloud,
    String destPath,
    TransferCancelToken cancelToken, {
    ItemEncryption? encryption,
    String? team,
  }) async {
    final sw = Stopwatch()..start();
    // Encrypted content lands beside the destination first, then is
    // decrypted into place.
    final fetchPath = encryption == null
        ? destPath
        : p.join(p.dirname(destPath), '.${p.basename(destPath)}.$itemId.dde1');
    var lastNotifyMs = 0;
    final reportKey = 'cloud:$itemId';
    _transferReports.begin(reportKey);

    activeTransfers[itemId] = TransferProgress(
      itemId: itemId,
      transferred: 0,
      total: expectedSize,
      speedBps: 0,
      channel: 'cloud',
      finished: false,
    );
    _syncPlatformTransferState();
    _changed();

    try {
      var saved = await _api!.downloadFromCloud(
        cloud: cloud,
        destPath: fetchPath,
        expectedSize: expectedSize,
        cancelToken: cancelToken,
        onProgress: (rec, tot) {
          if (cancelToken.isCancelled ||
              _activeCancelTokens[itemId] != cancelToken) {
            return;
          }
          final elapsedMs = sw.elapsedMilliseconds;
          final effTot = tot > 0 ? tot : expectedSize;
          if (elapsedMs - lastNotifyMs < 120 &&
              (effTot <= 0 || rec != effTot)) {
            return;
          }
          lastNotifyMs = elapsedMs;
          final bps = elapsedMs > 0 ? (rec * 1000 ~/ elapsedMs) : 0;
          activeTransfers[itemId] = TransferProgress(
            itemId: itemId,
            transferred: rec,
            total: effTot,
            speedBps: bps,
            channel: 'cloud',
            finished: false,
          );
          _syncPlatformTransferState();
          notifyTransferProgress(itemId);
        },
      );

      if (encryption != null) {
        try {
          await _openDownload(encryption, saved, destPath, team);
        } finally {
          unawaited(File(saved).delete().then((_) {}, onError: (Object _) {}));
        }
        saved = destPath;
      }
      if (_activeCancelTokens[itemId] != cancelToken) return;
      localFilePaths[itemId] = saved;
      if (p2pReady) {
        try {
          p2p.registerFile(itemId, saved);
        } catch (_) {}
      }
      unawaited(_persistLocalFilePaths());
      activeTransfers[itemId] = TransferProgress(
        itemId: itemId,
        transferred: expectedSize,
        total: expectedSize,
        speedBps: 0,
        channel: 'cloud',
        finished: true,
        savedPath: saved,
      );
      statusBanner = l10n.downloadedFromBackend(cloud.backendName);
      _notifyTransferFinished(itemId);
      _reportCloud(
        reportKey,
        TransferDirection.receive,
        TransferOutcome.ok,
        expectedSize,
      );
    } catch (e) {
      if (_activeCancelTokens[itemId] != cancelToken) return;
      final cancelled =
          e is TransferCancelledException || cancelToken.isCancelled;
      _reportCloud(
        reportKey,
        TransferDirection.receive,
        cancelled ? TransferOutcome.cancelled : TransferOutcome.failed,
        0,
        e,
      );
      if (cancelled) {
        activeTransfers.remove(itemId);
        statusBanner = l10n.downloadCanceled;
      } else {
        activeTransfers[itemId] = TransferProgress(
          itemId: itemId,
          transferred: 0,
          total: expectedSize,
          speedBps: 0,
          channel: 'cloud',
          finished: true,
          error: e.toString(),
        );
        statusBanner = l10n.cloudDownloadFailed(e);
      }
    }
    _syncPlatformTransferState();
    _changed();
  }

  /// Batch downloads the given file items (or all downloadable files in drawer).
  Future<void> batchDownloadItems(List<DrawerItem> targets) async {
    final api = _api;
    if (api == null || deviceId == null) return;
    final files = targets.where((item) {
      if (item.kind != 'file' || !(canDownloadP2p(item) || item.cloudReady)) {
        return false;
      }
      final path = localFilePaths[item.id];
      return path == null || !File(path).existsSync();
    }).toList();
    if (files.isEmpty) {
      statusBanner = l10n.nothingToDownloadTextItemsAnd;
      _changed();
      return;
    }

    statusBanner = l10n.downloadingFilesBatch(files.length);
    _changed();
    var okCount = 0;
    for (final item in files) {
      final before = activeTransfers[item.id];
      await downloadItem(item);
      if (!identical(_api, api)) return;
      final after = activeTransfers[item.id];
      if (after != null && after != before && after.error == null) okCount++;
    }
    if (okCount == 0) return; // Keep the failure or cancellation message.
    final dir = await _resolveDownloadDir();
    if (!identical(_api, api)) return;
    statusBanner = l10n.downloadsStartedTo(okCount, dir);
    _changed();
  }

  /// Batch caches local P2P-only items to configured cloud storage.
  Future<void> batchCacheToCloud(List<DrawerItem> targets) async {
    final api = _api;
    if (api == null) return;
    final eligible = targets
        .where(
          (it) =>
              it.kind == 'file' &&
              !it.cloudReady &&
              localFilePaths.containsKey(it.id),
        )
        .toList();
    if (eligible.isEmpty) {
      statusBanner = l10n.theSelectedItemsAreAlreadyIn;
      _changed();
      return;
    }

    statusBanner = l10n.uploadingFilesBatchTo(
      eligible.length,
      defaultStorageBackendName,
    );
    _changed();
    var saved = 0;
    for (final item in eligible) {
      if (!identical(_api, api)) return;
      final path = localFilePaths[item.id];
      if (path == null || !File(path).existsSync()) {
        statusBanner = l10n.fileOnlyOnSourceDevice(item.name);
        _changed();
        continue;
      }
      final before = activeTransfers[item.id];
      await cacheItemToCloud(item.id, path);
      final after = activeTransfers[item.id];
      if (after != null &&
          after != before &&
          after.channel == 'upload' &&
          after.finished &&
          after.error == null) {
        saved++;
      }
    }
    if (!identical(_api, api) || saved == 0) return;
    statusBanner = l10n.savedFilesToCloud(saved);
    _changed();
  }

  /// Clears the entire cross-device drawer and deletes associated cloud blobs.
  Future<void> clearDrawer() async {
    if (items.isEmpty) return;
    await _batchDeleteDrawerItems(clearAll: true);
  }

  Future<void> _batchDeleteDrawerItems({
    List<String> itemIds = const [],
    bool clearAll = false,
  }) async {
    final api = _api;
    if (api == null) return;
    try {
      final result = await api.batchDeleteItems(
        itemIds: itemIds,
        clearAll: clearAll,
        teamId: teamId,
      );
      if (!identical(api, _api)) return;
      final deletedIds = result.deletedIds.toSet();
      items.removeWhere((item) => deletedIds.contains(item.id));
      for (final id in deletedIds) {
        localFilePaths.remove(id);
        _pendingCloudUploads.remove(id);
        activeTransfers.remove(id);
        if (p2pReady) {
          try {
            p2p.unregisterFile(id);
          } catch (_) {}
        }
      }
      unawaited(_persistLocalFilePaths());
      unawaited(_persistPendingCloudUploads());
      _syncPlatformTransferState();
      final deleted = deletedIds.length;
      final failed = result.failedIds.length;
      if (failed > 0) {
        statusBanner = l10n.clearedWithFailures(deleted, failed);
      } else if (clearAll && items.isEmpty) {
        statusBanner = l10n.drawerCleared(deleted);
      } else {
        statusBanner = l10n.removedItems(deleted);
      }
    } catch (_) {
      if (!identical(api, _api)) return;
      statusBanner = l10n.couldnTConfirmTheCleanupTry;
    }
    _changed();
  }
}
