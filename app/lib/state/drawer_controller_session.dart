part of 'drawer_controller.dart';

/// Start-up, resume and manual refresh of the signed-in session.
extension DrawerSession on DropDrawerController {
  AppUpdateController _createUpdates() {
    _updatesCreated = true;
    return AppUpdateController(window: windowService);
  }

  Future<void> bootstrap() async {
    _bootstrapping = true;
    unawaited(updates.start());
    final prefs = await SharedPreferences.getInstance();
    try {
      _restorePrefsSync(prefs, await SessionTokenStore.restore(prefs));
    } catch (_) {
      token = null;
      user = null;
      _api = null;
      statusBanner = l10n.sessionStoreLocked;
    }

    showOnboarding =
        !isLoggedIn &&
        prefs.getBool(DropDrawerController._onboardingKey) != true;
    systemNotifications = prefs.getBool('system_notifications') ?? true;
    _applyClipboardSync(prefs.getBool('clipboard_sync') ?? false);
    if (!windowService.isMobile && prefs.getBool('desktop_delivery') == true) {
      await setDesktopDelivery(true, restore: true);
    }
    if (isLoggedIn) {
      // Transition immediately to DrawerScreen before network/P2P init so the
      // login screen never flashes on relaunch.
      _bootstrapping = false;
      _changed();

      // Keep previous cache paths through this cleanup pass, even if persisting
      // the migrated paths was interrupted. A later launch can reclaim them.
      final previousImportPaths = windowService.isAndroid
          ? {
              ...localFilePaths.values,
              ..._pendingCloudUploads.values.map((u) => u.path),
            }
          : const <String>{};
      if (previousImportPaths.isNotEmpty) {
        final api = _api;
        await _migrateAndroidImports(api, previousImportPaths);
        if (!identical(api, _api)) return;
      }
      await windowService.refreshSystemSettings();
      if (localFilePaths.isNotEmpty) {
        await windowService.pruneClipboardFiles(localFilePaths.values);
      }
      unawaited(
        windowService.pruneCacheFiles([
          ...previousImportPaths,
          ...localFilePaths.values,
          ..._pendingCloudUploads.values.map((upload) => upload.path),
        ]),
      );
      try {
        await _postLoginInit();
      } catch (e) {
        final isUnauthorized = e.toString().contains('HTTP 401');
        final upgradeRequired = e.toString().contains('HTTP 426');
        if (upgradeRequired) {
          // The administrator requires a newer app; keep the session and point to the updater.
          statusBanner = _serverMessage(e) ?? l10n.thisVersionIsTooOldUpdate;
          unawaited(updates.check());
        } else if (isUnauthorized) {
          statusBanner = l10n.yourSessionHasExpiredSignIn;
          // The server rejected this token; don't keep it on disk.
          await SessionTokenStore.clear(prefs);
          _clearPendingShares();
          token = null;
          user = null;
          _api = null;
          if (windowService.supportsEdgeDrawer) {
            await windowService.setEdgeDrawerMode(false);
          }
        } else {
          statusBanner = l10n.canTReachTheServerRight;
          if (deviceId != null) {
            unawaited(_connectWs());
          }
        }
      }
    } else {
      await windowService.refreshSystemSettings();
      // A cold Android intent is queued before the mobile channel is ready.
      // Signed-out users need the server address before opening the drawer.
      if (await windowService.consumePairLink() case final link?) {
        receivePairLink(link);
      }
      _bootstrapping = false;
      if (windowService.supportsEdgeDrawer) {
        await windowService.setEdgeDrawerMode(false);
      }
    }
    unawaited(lan.restore());
    _changed();
  }

  Future<void> refreshOnResume() async {
    if (!isLoggedIn || _api == null || deviceId == null) {
      if (windowService.isMobile) {
        await checkPendingMobileShares();
      }
      return;
    }
    final api = _api!;
    if (!p2pReady) {
      try {
        await _recoverP2pNode(api);
      } catch (_) {}
      if (!identical(_api, api)) return;
    }
    final channel = _ws;
    if (wsConnected && channel != null) _publishNodeAddress(channel);
    await manualRefresh();
    if (windowService.isMobile) {
      await checkPendingMobileShares();
    }
  }

  Future<void> manualRefresh() async {
    final api = _api;
    if (api == null || !isLoggedIn) return;
    final stateRefresh = wsConnected ? _refreshMissingE2eeState() : null;
    unawaited(_connectWs());
    unawaited(refreshClientConfig());
    final revision = _deviceRevision;
    final deviceRefresh = api.listDevices().then<void>((fetched) {
      if (identical(_api, api) && revision == _deviceRevision) {
        devices = fetched;
        _deviceRevision++;
        _changed();
      }
    }, onError: (Object _) {});
    try {
      final space = teamId;
      final fetched = await api.listItems(deviceId: deviceId, teamId: space);
      if (identical(_api, api) && space == teamId) {
        items = fetched.where((i) => i.isForDevice(deviceId)).map(e2ee.readable).toList();
        _resumePendingCloudUploads();
        await refreshStorageBackends();
        if (identical(_api, api)) _changed();
      }
    } catch (e) {
      if (identical(_api, api) && await _handleAuthFailure(e)) return;
    }
    await deviceRefresh;
    await stateRefresh;
  }

  void setSendTargets(Set<String> targets) {
    sendTargets = Set.of(targets);
    _changed();
  }

  String recipientName(String nodeId) =>
      devices.where((d) => d.irohNodeId == nodeId).firstOrNull?.name ??
      (nodeId.length > 8 ? nodeId.substring(0, 8) : nodeId);
}
