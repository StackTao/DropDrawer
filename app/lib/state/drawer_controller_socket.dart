part of 'drawer_controller.dart';

/// The WebSocket to the server: connect, reconnect and incoming messages.
extension DrawerSocket on DropDrawerController {
  /// Best-effort command over the live socket; dropped while disconnected.
  void _sendWs(String type, Map<String, dynamic> payload) {
    final channel = _ws;
    if (!wsConnected || channel == null) return;
    try {
      channel.sink.add(jsonEncode({'type': type, 'payload': payload}));
    } on StateError {
      // The socket is closing; these notes are not retried.
    }
  }

  String _deviceName(String? id) =>
      devices
          .where((d) => d.id == id)
          .firstOrNull
          ?.name
          .replaceFirst(RegExp(r'\.local$'), '') ??
      l10n.anotherDevice;

  void _handleClipboardChanged(Map<String, dynamic> payload) {
    final sync = _clipboardSync;
    final text = _receivedClipboard(payload);
    if (sync == null || text == null) return;
    unawaited(sync.receive(text));
    statusBanner = l10n.clipboardFrom(
      _deviceName(payload['from_device_id'] as String?),
    );
  }

  void _handleShareDownloaded(Map<String, dynamic> payload) {
    final name = payload['name'] as String?;
    final count = (payload['download_count'] as num?)?.toInt() ?? 0;
    announce(
      name == null
          ? l10n.shareDownloadedCount(count)
          : l10n.shareDownloadedNamed(name, count),
    );
    if (shareLinks.any((s) => s.code == payload['code'])) {
      unawaited(refreshShareLinks());
    }
  }

  void _handleItemDelivered(Map<String, dynamic> payload) {
    final item = items.where((i) => i.id == payload['item_id']).firstOrNull;
    if (item == null) return;
    final name = item.kind == 'text' ? l10n.aTextSnippet : item.name;
    announce(
      l10n.itemDeliveredTo(
        name,
        _deviceName(payload['to_device_id'] as String?),
      ),
    );
  }

  Future<void> _connectWs() async {
    final api = _api;
    final id = deviceId;
    if (api == null || id == null || _ws != null) return;
    _wsReconnectTimer?.cancel();

    final channel = api.connectWebSocket(id);
    _ws = channel;
    _wsSub = channel.stream.listen(
      (message) {
        if (!identical(_ws, channel)) return;
        try {
          _onWsMessage(message);
        } catch (e) {
          // One malformed event must not end the subscription.
          debugPrint('ignored WebSocket event: $e');
        }
      },
      onError: (Object _) => _scheduleReconnect(channel),
      onDone: () => _scheduleReconnect(channel),
    );
    try {
      await channel.ready;
    } catch (_) {
      _scheduleReconnect(channel);
      return;
    }

    if (!identical(_ws, channel)) return;
    wsConnected = true;
    // The personal snapshot does not include team changes missed offline.
    if (_wsReconnectAttempt > 0) unawaited(refreshTeams());
    _wsReconnectAttempt = 0;
    _publishPushVisibility(channel);
    _changed();
    _advertiseP2p(channel);
  }

  void _advertiseP2p(WebSocketChannel channel) {
    if (!p2pReady || !identical(_ws, channel)) return;
    _nodeAddressTimer?.cancel();
    _publishNodeAddress(channel, force: true);
    _nodeAddressTimer = Timer.periodic(const Duration(seconds: 3), (_) {
      _publishNodeAddress(channel);
    });
  }

  Future<void> _answerBrowserShare(
    WebSocketChannel channel,
    Map<String, dynamic> request,
  ) async {
    String? answer;
    try {
      answer = await p2p.prepareBrowserShare(request);
    } catch (_) {
      // The browser can use its cloud fallback if the local file is unavailable.
    }
    if (!identical(_ws, channel)) return;
    channel.sink.add(
      jsonEncode({
        'type': 'browser_share_answer',
        'payload': {'session_id': request['session_id'], 'sdp': answer},
      }),
    );
  }

  /// A browser visitor received every byte of a shared file over the LAN, so
  /// the server ends that session's free cloud fallback.
  void _reportBrowserShareDelivered(String sessionId) {
    try {
      _ws?.sink.add(
        jsonEncode({
          'type': 'browser_share_delivered',
          'payload': {'session_id': sessionId},
        }),
      );
    } on StateError {
      // A closed socket leaves the normal fallback available.
    }
  }

  void _publishNodeAddress(WebSocketChannel channel, {bool force = false}) {
    if (!p2pReady || !identical(_ws, channel)) return;
    try {
      final info = p2p.nodeInfo();
      if (force && p2p.supportsBrowserShare) {
        channel.sink.add('{"type":"browser_share_ready","payload":{}}');
      }
      final visible = {for (final item in items) item.id};
      final files = Map<String, String>.fromEntries(
        info.readyFiles.entries.where((entry) => visible.contains(entry.key)),
      );
      if (force || !mapEquals(_publishedFiles, files)) {
        channel.sink.add(
          jsonEncode({
            'type': 'update_ready_files',
            'payload': {'files': files},
          }),
        );
        _publishedFiles = files;
      }
      final previous = localNodeInfo;
      if (!force &&
          previous?.nodeId == info.nodeId &&
          previous?.relayUrl == info.relayUrl &&
          listEquals(previous?.directAddrs, info.directAddrs)) {
        return;
      }
      channel.sink.add(
        jsonEncode({
          'type': 'update_node_addr',
          'payload': {
            'iroh_node_id': info.nodeId,
            'iroh_relay_url': info.relayUrl,
            'direct_addrs': info.directAddrs,
          },
        }),
      );
      localNodeInfo = info;
    } catch (_) {}
  }

  void _closeWs() {
    _nodeAddressTimer?.cancel();
    final channel = _ws;
    _ws = null;
    _e2eeStateRead = null;
    e2ee.invalidatePlaintext();
    final subscription = _wsSub;
    _wsSub = null;
    if (subscription != null) unawaited(subscription.cancel());
    if (channel != null) {
      unawaited(channel.sink.close().catchError((Object _) {}));
    }
    wsConnected = false;
  }

  /// 3 s, 6 s, 12 s … up to a minute, with jitter so devices that lost the
  /// same server don't all come back at once (and phones don't spin the radio).
  Duration _nextReconnectDelay() {
    final step = math.min(_wsReconnectAttempt, 5);
    _wsReconnectAttempt++;
    final base = math.min(3000 * (1 << step), 60000);
    return Duration(
      milliseconds: base + DropDrawerController._jitter.nextInt(1000),
    );
  }

  void _scheduleReconnect(WebSocketChannel channel) {
    if (!identical(_ws, channel)) return;
    _closeWs();
    if (isLoggedIn) {
      // The server also drops the socket when it revokes this session; a cheap
      // authenticated call tells the two cases apart.
      unawaited(refreshClientConfig());
      _wsReconnectTimer = Timer(_nextReconnectDelay(), _connectWs);
    }
    _changed();
  }

  @visibleForTesting
  void debugHandleWsMessage(String raw) => _onWsMessage(raw);

  void _onWsMessage(dynamic raw) {
    final map = jsonDecode(raw as String) as Map<String, dynamic>;
    final type = map['type'] as String;
    final payload = map['payload'];

    switch (type) {
      case 'config_changed':
        unawaited(refreshClientConfig());
        break;
      case 'share_downloaded':
        _handleShareDownloaded(payload as Map<String, dynamic>);
        break;
      case 'item_delivered':
        _handleItemDelivered(payload as Map<String, dynamic>);
        break;
      case 'clipboard_changed':
        _handleClipboardChanged(payload as Map<String, dynamic>);
        break;
      case 'snapshot':
        _deviceRevision++;
        final pMap = payload as Map<String, dynamic>;
        devices = (pMap['devices'] as List<dynamic>)
            .map((e) => DeviceInfo.fromJson(e as Map<String, dynamic>))
            .toList();
        // An offline cold start can miss the initial encryption state.
        if (!e2ee.stateKnown && e2ee.serverSupports && _e2eeStateRead == null) {
          unawaited(windowService.isMobile ? _refreshMobileShareState() : refreshE2ee());
        }
        // The snapshot carries the account's own drawer only.
        if (teamId == null) {
          items = (pMap['items'] as List<dynamic>)
              .map((e) => e2ee.readable(DrawerItem.fromJson(e as Map<String, dynamic>)))
              .toList();
          _resumePendingCloudUploads();
        } else {
          unawaited(_reloadCurrentItems(resumeUploads: true));
        }
        break;
      case 'teams_changed':
        unawaited(refreshTeams());
        break;
      case 'e2ee_changed':
        e2ee.invalidatePlaintext();
        unawaited(refreshE2ee());
        break;
      case 'device_updated':
        _deviceRevision++;
        final dev = DeviceInfo.fromJson(payload as Map<String, dynamic>);
        final idx = devices.indexWhere((d) => d.id == dev.id);
        if (idx >= 0) {
          devices[idx] = dev;
        } else {
          devices.insert(0, dev);
        }
        // Refresh ownerOnline flag on items owned by this device.
        items = items.map((it) {
          if (it.ownerDeviceId != dev.id) return it;
          return DrawerItem(
            id: it.id,
            userId: it.userId,
            ownerDeviceId: it.ownerDeviceId,
            ownerDeviceName: dev.name,
            ownerOnline: dev.online,
            ownerIrohNodeId: dev.irohNodeId,
            ownerIrohRelayUrl: dev.irohRelayUrl,
            ownerDirectAddrs: dev.directAddrs,
            kind: it.kind,
            name: it.name,
            size: it.size,
            mimeType: it.mimeType,
            blake3Hash: it.blake3Hash,
            textContent: it.textContent,
            thumbnailBase64: it.thumbnailBase64,
            transferMode: it.transferMode,
            storageBackendId: it.storageBackendId,
            storageBackendName: it.storageBackendName,
            cloudReady: it.cloudReady,
            expiresAt: it.expiresAt,
            createdAt: it.createdAt,
            targetDeviceIds: it.targetDeviceIds,
            teamId: it.teamId,
            addedBy: it.addedBy,
            encryption: it.encryption,
            storedSize: it.storedSize,
            sealedText: it.sealedText,
            sealedThumbnail: it.sealedThumbnail,
          );
        }).toList();
        break;
      case 'item_added':
        final item = e2ee.readable(DrawerItem.fromJson(payload as Map<String, dynamic>));
        if (item.teamId != teamId) break;
        final isNew = items.every((e) => e.id != item.id);
        items.removeWhere((e) => e.id == item.id);
        items.insert(0, item);
        if (isNew) _notifyNewItem(item);
        break;
      case 'item_updated':
        final item = e2ee.readable(DrawerItem.fromJson(payload as Map<String, dynamic>));
        if (item.teamId != teamId) break;
        final idx = items.indexWhere((e) => e.id == item.id);
        if (idx >= 0) {
          items[idx] = item;
        } else {
          items.insert(0, item);
        }
        break;
      case 'item_deleted':
        final itemId = (payload as Map<String, dynamic>)['item_id'] as String;
        items.removeWhere((e) => e.id == itemId);
        if (localFilePaths.remove(itemId) != null) {
          unawaited(_persistLocalFilePaths());
        }
        if (_pendingCloudUploads.remove(itemId) != null) {
          unawaited(_persistPendingCloudUploads());
        }
        if (p2pReady) {
          try {
            p2p.unregisterFile(itemId);
          } catch (_) {}
        }
        break;
      case 'browser_share_offer':
        final channel = _ws;
        if (channel != null &&
            p2pReady &&
            p2p.supportsBrowserShare &&
            payload is Map<String, dynamic>) {
          unawaited(_answerBrowserShare(channel, payload));
        }
        break;
      case 'authorize_p2p_token':
        unawaited(_authorizePull(payload as Map<String, dynamic>));
        break;
    }
    _changed();
  }
}
