part of 'drawer_controller.dart';

/// The local P2P node: device registration, start and recovery, events.
extension DrawerP2p on DropDrawerController {
  Future<bool> _ensureNodeForLan() async {
    if (p2pReady) return true;
    if (isLoggedIn) {
      await _startLocalP2pNode();
      return p2pReady;
    }
    if (_lanOnlyNode) return true;
    if (!p2p.loadLibrary()) return false;
    try {
      final supportDir = await getApplicationSupportDirectory();
      p2p.start(
        dataDir: p.join(supportDir.path, 'iroh_node'),
        customRelayUrl: preferredP2pRelayUrl,
        logDir: AppLog.instance?.directory,
      );
      _lanOnlyNode = true;
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> setCustomP2pRelayUrl(String? relayUrl) async {
    final value = DropDrawerController.validatedP2pRelayUrl(relayUrl);
    if (value == null && relayUrl != null && relayUrl.trim().isNotEmpty) {
      throw const FormatException('Invalid HTTPS relay origin');
    }
    final api = _api;
    if (api != null) {
      final updated = await api.saveAccountRelay(value ?? '');
      if (!identical(api, _api)) return;
      if (updated != null) {
        clientConfig = updated;
        _changed();
        return;
      }
    }
    final prefs = await SharedPreferences.getInstance();
    if (value == null) {
      await prefs.remove('custom_p2p_relay_url');
    } else {
      await prefs.setString('custom_p2p_relay_url', value);
    }
    _deviceRelayUrl = value;
    _changed();
  }

  Future<String> _defaultDeviceName() async {
    if (Platform.isIOS || Platform.isAndroid) {
      try {
        final info = DeviceInfoPlugin();
        final model = Platform.isIOS
            ? (await info.iosInfo).model
            : (await info.androidInfo).model;
        if (model.trim().isNotEmpty) return model.trim();
      } catch (_) {}
      return Platform.isIOS ? 'iPhone / iPad' : 'Android';
    }
    return Platform.localHostname.replaceAll(
      RegExp(r'\.local$', caseSensitive: false),
      '',
    );
  }

  Future<DeviceInfo> _registerLocalDevice(ApiClient api) async {
    return api.registerDevice(
      deviceId: deviceId,
      name: deviceName,
      platform: _platformName(),
      irohNodeId: localNodeInfo?.nodeId,
      irohRelayUrl: localNodeInfo?.relayUrl,
      directAddrs: localNodeInfo?.directAddrs ?? const [],
      appVersion: await _appVersion(),
    );
  }

  Future<void> _recoverP2pNode(ApiClient api) {
    return _recoveringP2p ??= _recoverAndRegisterP2p(
      api,
    ).whenComplete(() => _recoveringP2p = null);
  }

  Future<void> _recoverAndRegisterP2p(ApiClient api) async {
    await _startLocalP2pNode();
    if (!p2pReady || !identical(api, _api)) return;
    // Publish the recovered identity before the server binds any new pull token.
    await _registerLocalDevice(api);
    if (!identical(api, _api)) return;
    final channel = _ws;
    if (channel != null && wsConnected) _advertiseP2p(channel);
  }

  Future<void> _startLocalP2pNode() {
    if (p2pReady) return Future.value();
    return _startingP2p ??= _initializeLocalP2pNode().whenComplete(
      () => _startingP2p = null,
    );
  }

  Future<void> _initializeLocalP2pNode() async {
    final api = _api;
    if (!p2p.loadLibrary()) {
      p2pReady = false;
      statusBanner = l10n.p2pNativeLibNotLoaded;
      return;
    }
    try {
      final supportDir = await getApplicationSupportDirectory();
      if (api == null || !identical(api, _api)) return;
      final p2pDir = p.join(supportDir.path, 'iroh_node');
      localNodeInfo = p2p.start(
        dataDir: p2pDir,
        customRelayUrl: preferredP2pRelayUrl,
        logDir: AppLog.instance?.directory,
      );
      p2pReady = true;
      // Starting replaced any LAN-only node; LAN settings go on this one.
      _lanOnlyNode = false;
      unawaited(lan.nodeRestarted());
      final previousCount = localFilePaths.length;
      // Re-register persisted local files so P2P seeding survives app restarts.
      for (final entry in localFilePaths.entries.toList()) {
        if (File(entry.value).existsSync()) {
          try {
            p2p.registerFile(entry.key, entry.value);
          } catch (_) {}
        } else {
          localFilePaths.remove(entry.key);
        }
      }
      if (localFilePaths.length != previousCount) {
        unawaited(_persistLocalFilePaths());
      }
      _p2pPollTimer?.cancel();
      _p2pPollTimer = Timer.periodic(
        const Duration(milliseconds: 220),
        (_) => _pollP2pEvents(),
      );
    } catch (e) {
      p2pReady = false;
      statusBanner = l10n.p2pInitWarning(e);
    }
  }

  void _pollP2pEvents() {
    if (!p2pReady) return;
    final events = p2p.pollEvents();
    if (events.isEmpty) return;

    // Progress-only events just tick the progress listeners; anything that
    // ends a transfer or saves a file changes what the drawer shows.
    var structural = false;
    final changedItems = <String>{};
    for (final ev in events) {
      final browserSession = ev['browser_session'] as String?;
      if (browserSession != null) {
        _reportBrowserShareDelivered(browserSession);
        continue;
      }
      if (LanController.ownsEvent(ev)) {
        lan.handleTransferEvent(ev);
        continue;
      }
      final itemId = ev['item_id'] as String;
      final pathKind = ev['path_kind'] as String? ?? 'unknown';
      final channel = switch (pathKind) {
        'direct'
            when ev['sending_to'] == null &&
                _replicaDownloads.contains(itemId) =>
          'p2p_replica',
        'direct' => 'p2p_direct',
        'relay' => 'p2p_relay',
        _ =>
          DropDrawerController._tracksLiveP2pPath
              ? 'p2p_connecting'
              : 'p2p_relay',
      };
      final savedPath = ev['saved_path'] as String?;
      final finished = ev['finished'] as bool? ?? false;
      final err = ev['error'] as String?;
      _reportP2pEvent(ev, pathKind, finished, err);

      final transferId = ev['transfer_id'] as String;
      final sendingTo = ev['sending_to'] as String?;
      final cancelled = ev['cancelled'] == true;
      final progress = TransferProgress(
        sendingTo: sendingTo,
        itemId: itemId,
        transferred: (ev['bytes_transferred'] as num?)?.toInt() ?? 0,
        total: (ev['total_bytes'] as num?)?.toInt() ?? 0,
        speedBps: (ev['speed_bps'] as num?)?.toInt() ?? 0,
        channel: channel,
        finished: finished,
        savedPath: savedPath,
        error: err,
      );

      if (sendingTo != null) {
        if (finished) {
          structural = true;
          if (_cancellingSends.remove(transferId) &&
              !cancelled &&
              err == null) {
            statusBanner = l10n.sent;
          }
          if (!cancelled && err == null) _notifyTransferFinished(itemId);
          outgoingTransfers.remove(transferId);
          if (cancelled) statusBanner = l10n.sendingCanceled;
          if (err != null) statusBanner = l10n.p2pSendFailed(err);
        } else {
          outgoingTransfers[transferId] = progress;
          changedItems.add(itemId);
        }
        continue;
      }
      if (_p2pDownloadIds[itemId] != transferId) continue;
      final token = _activeCancelTokens[itemId];
      if (finished || savedPath != null) structural = true;
      final wasReplica = finished && _replicaDownloads.remove(itemId);
      if (finished) {
        _p2pDownloadIds.remove(itemId);
        _downloadPaths.remove(token);
        _activeCancelTokens.remove(itemId);
      }
      if (cancelled) {
        structural = true;
        activeTransfers.remove(itemId);
        statusBanner = l10n.downloadCanceled;
        continue;
      }
      activeTransfers[itemId] = progress;
      changedItems.add(itemId);
      if (savedPath != null) {
        localFilePaths[itemId] = savedPath;
        unawaited(_persistLocalFilePaths());
      }
      if (finished && err == null) _notifyTransferFinished(itemId);
      if (finished && err != null) {
        final item = items.where((i) => i.id == itemId).firstOrNull;
        if (item != null && wasReplica && token?.isCancelled != true) {
          unawaited(downloadItem(item, preferReplica: false));
        } else if (item != null &&
            item.cloudReady &&
            token?.isCancelled != true) {
          unawaited(downloadItem(item, cloudOnly: true));
        }
      } else if (finished && savedPath != null) {
        final transport = switch (channel) {
          'p2p_replica' => l10n.lanCopy,
          'p2p_direct' => l10n.p2pDirect,
          'p2p_relay' => l10n.p2pRelay,
          _ => 'P2P',
        };
        statusBanner = l10n.downloadedVia(transport);
      }
    }
    if (structural) {
      _syncPlatformTransferState();
      _changed();
    } else {
      _syncPlatformTransferState();
      for (final itemId in changedItems) {
        notifyTransferProgress(itemId);
      }
    }
  }

  void _reportP2pEvent(
    Map<String, dynamic> ev,
    String pathKind,
    bool finished,
    String? err,
  ) {
    final key = 'p2p:${ev['transfer_id']}';
    if (!finished) {
      _transferReports.begin(key);
      return;
    }
    _transferReports.finish(
      key: key,
      direction: ev['sending_to'] == null
          ? TransferDirection.receive
          : TransferDirection.send,
      path: pathKind == 'relay'
          ? TransferPath.p2pRelay
          : TransferPath.p2pDirect,
      outcome: ev['cancelled'] == true
          ? TransferOutcome.cancelled
          : err != null
          ? TransferOutcome.failed
          : TransferOutcome.ok,
      bytes: (ev['bytes_transferred'] as num?)?.toInt() ?? 0,
      directBytes: (ev['direct_bytes'] as num?)?.toInt(),
      relayBytes: (ev['relay_bytes'] as num?)?.toInt(),
      error: err,
    );
    if (err != null) {
      AppLog.instance?.warn('p2p $pathKind transfer failed: $err');
    }
    final recipient = ev['sending_to'] as String?;
    if (recipient != null && err == null && ev['cancelled'] != true) {
      _announceDelivered(ev['item_id'] as String, recipient);
    }
  }

  /// Tells this account's other devices that a P2P send was confirmed saved.
  void _announceDelivered(String itemId, String recipientNodeId) => _sendWs(
    'item_delivered',
    {'item_id': itemId, 'recipient_node_id': recipientNodeId},
  );

  Future<void> _authorizePull(Map<String, dynamic> payload) async {
    final api = _api;
    if (api == null) return;
    try {
      if (!p2pReady) {
        await _startLocalP2pNode();
        if (!identical(api, _api) || !p2pReady) return;
        final channel = _ws;
        if (channel != null && wsConnected) _advertiseP2p(channel);
      }
      final itemId = payload['item_id'] as String;
      p2p.authorizeToken(
        itemId: itemId,
        token: e2ee.pullToken(itemId, payload['token'] as String),
        expiresAtIso: payload['expires_at'] as String,
        requesterNodeId: payload['requester_node_id'] as String?,
      );
    } catch (_) {}
  }
}
