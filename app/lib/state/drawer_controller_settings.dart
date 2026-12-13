part of 'drawer_controller.dart';

/// Preferences, notifications, clipboard sync, share links and storage backends.
extension DrawerSettings on DropDrawerController {
  /// Chosen targets that are still devices of this account.
  List<String> get activeSendTargets => [
    for (final d in devices)
      if (sendTargets.contains(d.id) && d.id != deviceId) d.id,
  ];

  List<String> get sendTargetNames => [
    for (final d in devices)
      if (activeSendTargets.contains(d.id))
        d.name.replaceFirst(RegExp(r'\.local$'), ''),
  ];

  /// Other devices of this account that items can be sent to.
  List<DeviceInfo> get sendableDevices =>
      devices.where((d) => d.id != deviceId).toList();

  void _restorePrefsSync(SharedPreferences prefs, String? restoredToken) {
    anonymousCrashes = prefs.getBool('anonymousCrashes') ?? false;
    _dismissedAnnouncementId = prefs.getString('dismissed_announcement');
    serverUrl = prefs.getString('server_url') ?? serverUrl;
    token = restoredToken;
    // The old unclaimed loopback default is safe to replace. A saved account
    // or session stays bound to its original server.
    if (serverUrl == 'http://127.0.0.1:8080' &&
        token == null &&
        prefs.getString('user_id') == null &&
        prefs.getString('device_id') == null) {
      serverUrl = DropDrawerController.defaultServerUrl;
    }
    defaultDropPolicy = prefs.getString('drop_policy') ?? 'smart';
    final savedThresholdMb = prefs.getInt('auto_cloud_threshold_mb');
    if (savedThresholdMb != null && savedThresholdMb > 0) {
      autoCloudThresholdBytes = savedThresholdMb * 1024 * 1024;
    }
    defaultTtlHours = prefs.getInt('default_ttl_hours') ?? 0;
    _deviceRelayUrl = DropDrawerController.validatedP2pRelayUrl(
      prefs.getString('custom_p2p_relay_url'),
    );
    customDownloadDir = prefs.getString('custom_download_dir');
    if (customDownloadDir != null && customDownloadDir!.trim().isEmpty) {
      customDownloadDir = null;
    }
    final savedUser = prefs.getString('username');
    final savedUserId = prefs.getString('user_id');

    final savedPathsRaw = prefs.getString('local_file_paths');
    if (savedPathsRaw != null) {
      try {
        final decoded = Map<String, dynamic>.from(
          jsonDecode(savedPathsRaw) as Map,
        );
        var removedMissingPath = false;
        for (final entry in decoded.entries) {
          final path = entry.value.toString();
          if (File(path).existsSync()) {
            localFilePaths[entry.key] = path;
          } else {
            localFilePaths.remove(entry.key);
            removedMissingPath = true;
          }
        }
        if (removedMissingPath) {
          unawaited(
            prefs.setString('local_file_paths', jsonEncode(localFilePaths)),
          );
        }
      } catch (_) {}
    }

    final savedUploadsRaw = prefs.getString('pending_cloud_uploads');
    if (savedUploadsRaw != null) {
      try {
        final decoded = Map<String, dynamic>.from(
          jsonDecode(savedUploadsRaw) as Map,
        );
        for (final entry in decoded.entries) {
          final raw = entry.value;
          if (raw is Map) {
            final path = raw['path']?.toString();
            final backendId = raw['storage_backend_id']?.toString();
            if (path != null && path.isNotEmpty && File(path).existsSync()) {
              _pendingCloudUploads[entry.key] = (
                path: path,
                storageBackendId: backendId,
              );
            }
          }
        }
      } catch (_) {}
    }

    if (token != null && savedUser != null && savedUserId != null) {
      user = UserProfile(id: savedUserId, username: savedUser);
      deviceId =
          prefs.getString('device_id.$savedUserId') ??
          prefs.getString('device_id');
      _api ??= ApiClient(baseUrl: serverUrl, token: token);
    }
  }

  String get deliveryReadyText => deliveryMcpTools.isEmpty
      ? l10n.aiDeliveryReady
      : '${l10n.aiDeliveryReady} ${l10n.aiDeliveryMcpAdded(deliveryMcpTools.join(', '))}';

  /// The MCP settings for AI tools this app doesn't set up itself.
  Future<void> copyDeliveryMcpConfig() async {
    await Clipboard.setData(ClipboardData(text: DesktopDelivery.mcpConfigText(DesktopDelivery.bundledHelper())));
    statusBanner = l10n.aiDeliveryMcpCopied;
    _changed();
  }

  Future<void> setDesktopDelivery(bool enabled, {bool restore = false}) async {
    if (_deliveryBusy || windowService.isMobile) return;
    _deliveryBusy = true;
    _changed();
    try {
      final prefs = await SharedPreferences.getInstance();
      if (enabled) {
        await _delivery.installSkill();
        await _delivery.start();
        try {
          deliveryMcpTools = await _delivery.installMcp();
        } catch (e) {
          // The skill already works; another tool's settings file is not ours to fix.
          deliveryMcpTools = const [];
          AppLog.instance?.warn('delivery: MCP settings not updated: ${e.runtimeType}');
        }
      } else {
        await _delivery.stop();
      }
      if (!restore) {
        if (!await prefs.setBool('desktop_delivery', enabled)) {
          throw StateError('Preferences');
        }
        statusBanner = enabled ? deliveryReadyText : null;
      }
    } catch (_) {
      if (enabled) await _delivery.stop();
      statusBanner = l10n.aiDeliveryFailed;
    } finally {
      _deliveryBusy = false;
      _changed();
    }
  }

  Future<void> loadOnboarding() async {
    final prefs = await SharedPreferences.getInstance();
    showOnboarding =
        !isLoggedIn &&
        prefs.getBool(DropDrawerController._onboardingKey) != true;
  }

  Future<void> finishOnboarding() async {
    showOnboarding = false;
    _changed();
    await (await SharedPreferences.getInstance()).setBool(
      DropDrawerController._onboardingKey,
      true,
    );
  }

  Future<void> setSystemNotifications(bool enabled) async {
    systemNotifications = enabled;
    _changed();
    await (await SharedPreferences.getInstance()).setBool(
      'system_notifications',
      enabled,
    );
  }

  void _notifyInBackground(String title, String body, {String? itemId}) {
    if (windowService.isMobile || !systemNotifications) return;
    if (SchedulerBinding.instance.lifecycleState == AppLifecycleState.resumed) {
      return;
    }
    unawaited(windowService.showNotification(title, body, itemId: itemId));
  }

  void _notifyNewItem(DrawerItem item) {
    if (item.ownerDeviceId == deviceId || !item.isForDevice(deviceId)) return;
    final name = item.kind == 'text' ? l10n.aTextSnippet : item.name;
    _notifyInBackground(
      l10n.fromDeviceName(_deviceName(item.ownerDeviceId)),
      name,
      itemId: item.id,
    );
  }

  void _notifyTransferFinished(String itemId) {
    final item = items.where((it) => it.id == itemId).firstOrNull;
    if (item == null) return;
    _notifyInBackground(
      l10n.transferFinishedNotice,
      item.kind == 'text' ? l10n.aTextSnippet : item.name,
      itemId: itemId,
    );
  }

  Future<void> setClipboardSync(bool enabled) async {
    _applyClipboardSync(enabled);
    _changed();
    await (await SharedPreferences.getInstance()).setBool(
      'clipboard_sync',
      enabled,
    );
  }

  void _applyClipboardSync(bool enabled) {
    _clipboardSync?.stop();
    _clipboardSync = null;
    if (!enabled) return;
    final sync = ClipboardSync.system(
      readText: windowService.readClipboardText,
      send: _sendClipboard,
    );
    _clipboardSync = sync;
    if (!windowService.isMobile) sync.start();
  }

  Future<void> setDropPolicy(String policy) async {
    defaultDropPolicy = policy;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('drop_policy', policy);
    final mb = autoCloudThresholdBytes ~/ (1024 * 1024);
    if (policy == 'p2p_only') {
      statusBanner = l10n.newFilesP2pOnlyNothingIs;
    } else if (policy == 'cloud_cached') {
      statusBanner = l10n.policyAlwaysUpload(defaultStorageBackendName);
    } else {
      statusBanner = l10n.policySmart(mb);
    }
    _changed();
  }

  Future<void> setDefaultTtlHours(int hours) async {
    defaultTtlHours = hours;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt('default_ttl_hours', hours);
    _changed();
  }

  Future<void> setAutoCloudThresholdMb(int mb) async {
    autoCloudThresholdBytes = mb * 1024 * 1024;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt('auto_cloud_threshold_mb', mb);
    _changed();
  }

  Future<void> setCustomDownloadDir(String? dirPath) async {
    customDownloadDir = (dirPath != null && dirPath.trim().isNotEmpty)
        ? dirPath.trim()
        : null;
    final prefs = await SharedPreferences.getInstance();
    if (customDownloadDir == null) {
      await prefs.remove('custom_download_dir');
    } else {
      await prefs.setString('custom_download_dir', customDownloadDir!);
    }
    statusBanner = customDownloadDir == null
        ? l10n.downloadFolderResetToTheDefault
        : l10n.downloadFolderChanged(customDownloadDir!);
    _changed();
  }

  String buildFullShareUrl(String sharePath) {
    final cleanBase = serverUrl.trim().replaceAll(RegExp(r'/+$'), '');
    return '$cleanBase$sharePath';
  }

  /// Creates a public share link for one or multiple drawer items (single file/text or multi-item bundle).
  /// Older servers require a cloud copy before creating a file share.
  Future<ShareLinkInfo> createShareLinkForItems(
    List<DrawerItem> targets, {
    String? title,
    String? passcode,
    int? expiresHours,
    int? maxDownloads,
  }) async {
    final api = _api;
    if (api == null) {
      throw StateError(l10n.notConnectedToTheServer);
    }
    void checkSession() {
      if (!identical(_api, api)) throw StateError(l10n.notConnectedToTheServer);
    }

    if (!canCreateShares) {
      throw StateError(l10n.shareLinksAreTurnedOffOn);
    }
    if (targets.isEmpty) {
      throw StateError(l10n.selectAtLeastOneItem);
    }

    // Only the cloud copy of an encrypted file can be decrypted in a browser.
    final shareKeys = _shareKeys(targets);
    for (final item in targets) {
      final needsCloud = !browserShareEnabled || item.encryption != null;
      if (needsCloud && item.kind == 'file' && !item.cloudReady) {
        final localPath = localFilePaths[item.id];
        if (localPath == null || !File(localPath).existsSync()) {
          throw StateError(l10n.fileOnlyOnSourceDevice(item.name));
        }
        statusBanner = l10n.savingBeforeSharing(item.name);
        _changed();
        if (!canUploadToCloud) throw StateError(l10n.cloudUploadsAreTurnedOffOn2);
        final previous = activeTransfers[item.id];
        await cacheItemToCloud(item.id, localPath, sourceItem: item);
        checkSession();
        final latestTransfer = activeTransfers[item.id];
        if (latestTransfer == null ||
            identical(previous, latestTransfer) ||
            latestTransfer.channel != 'upload' ||
            !latestTransfer.finished) {
          throw StateError(l10n.uploadCanceled);
        }
        if (latestTransfer.error != null) {
          throw StateError(
            l10n.autoUploadFailed(item.name, latestTransfer.error!),
          );
        }
      }
    }

    final link = targets.length == 1 && (title == null || title.trim().isEmpty)
        ? await api.createShareLink(
            itemId: targets.first.id,
            passcode: passcode,
            expiresHours: expiresHours,
            maxDownloads: maxDownloads,
            e2ee: shareKeys,
          )
        : await api.createBatchShareLink(
            itemIds: targets.map((e) => e.id).toList(),
            title: title,
            passcode: passcode,
            expiresHours: expiresHours,
            maxDownloads: maxDownloads,
            e2ee: shareKeys,
          );
    checkSession();
    await refreshShareLinks();
    checkSession();
    statusBanner = l10n.shareLinkCreated(shareLinkUrl(link));
    _changed();
    return link;
  }

  Future<ShareLinkInfo> createShareLinkForItem(
    DrawerItem item, {
    String? passcode,
    int? expiresHours,
    int? maxDownloads,
  }) {
    return createShareLinkForItems(
      [item],
      passcode: passcode,
      expiresHours: expiresHours,
      maxDownloads: maxDownloads,
    );
  }

  Future<void> revokeShareLink(String code) async {
    final api = _api;
    if (api == null) return;
    await api.deleteShareLink(code);
    if (!identical(_api, api)) return;
    shareLinks.removeWhere((e) => e.code == code);
    statusBanner = l10n.shareLinkRevoked;
    _changed();
  }

  Future<void> addStorageBackend({
    required String name,
    required Map<String, dynamic> config,
    bool isDefault = false,
  }) async {
    if (_api == null) return;
    await _api!.createStorageBackend(
      name: name,
      config: config,
      isDefault: isDefault,
    );
    await refreshStorageBackends();
  }

  Future<void> removeStorageBackend(String id) async {
    if (_api == null) return;
    await _api!.deleteStorageBackend(id);
    await refreshStorageBackends();
  }

  Future<(bool, String)> testStorageBackend(String id) async {
    if (_api == null) return (false, 'Not connected');
    return _api!.checkStorageHealth(id);
  }

  Future<({String url, String? confirmationCode})> startGoogleDriveOAuth({
    required String name,
    required String clientId,
    required String clientSecret,
    String folderId = 'root',
    bool isDefault = true,
  }) async {
    if (_api == null) throw StateError('Not connected');
    return _api!.startGoogleOAuth(
      name: name,
      clientId: clientId,
      clientSecret: clientSecret,
      folderId: folderId,
      isDefault: isDefault,
    );
  }
}
