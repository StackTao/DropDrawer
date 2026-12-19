part of 'drawer_controller.dart';

/// Sign-in, account, terms, announcements and push registration.
extension DrawerAccount on DropDrawerController {
  void receiveServerLink(String url) {
    if (token != null) {
      statusBanner = l10n.serverLinkWhileSignedIn;
    } else {
      serverUrl = url;
      serverLinkRevision++;
      statusBanner = l10n.serverLinkApplied(url);
    }
    _changed();
  }

  void receivePairLink(String link) {
    if (DropDrawerController.serverFromLink(link) case final url?) {
      receiveServerLink(url);
      return;
    }
    final target = PairTarget.parseLink(link);
    if (target == null) return;
    if (token == null) {
      statusBanner = l10n.pairSignInFirst;
    } else if (!DropDrawerController._sameServer(target.server, serverUrl)) {
      statusBanner = l10n.pairOtherServer;
    } else {
      pendingPairing = target;
    }
    _changed();
  }

  PairTarget? takePendingPairing() {
    final target = pendingPairing;
    pendingPairing = null;
    return target;
  }

  Future<void> acceptCurrentTerms() async {
    final terms = termsToAccept;
    if (terms == null || acceptingTerms) return;
    acceptingTerms = true;
    _changed();
    try {
      await postTermsAcceptance(terms.version);
      _acceptedTermsVersion = terms.version;
    } catch (e) {
      statusBanner = l10n.saveFailedColon(e);
    } finally {
      acceptingTerms = false;
      _changed();
    }
  }

  Future<void> dismissAnnouncement() async {
    final a = clientConfig?.announcement;
    if (a == null) return;
    _dismissedAnnouncementId = a.id;
    _changed();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('dismissed_announcement', a.id);
  }

  Future<void> refreshClientConfig({bool registerPush = true}) async {
    final api = _api;
    if (api == null) return;
    try {
      final cfg = await api.fetchClientConfig(deviceId: deviceId);
      if (identical(_api, api)) {
        clientConfig = cfg;
        _changed();
        if (registerPush) unawaited(_syncPushRegistration(api, cfg));
      }
    } catch (e) {
      if (identical(_api, api)) await _handleAuthFailure(e);
    }
  }

  void setPushForeground(bool foreground) {
    if (_pushForeground == foreground) return;
    _pushForeground = foreground;
    final channel = _ws;
    if (wsConnected && channel != null) _publishPushVisibility(channel);
  }

  void _publishPushVisibility(WebSocketChannel channel) {
    if (!windowService.isAndroid) return;
    try {
      channel.sink.add(
        jsonEncode({
          'type': 'push_visibility',
          'payload': {'foreground': _pushForeground},
        }),
      );
    } on StateError {
      // The next socket will publish the current state after reconnecting.
    }
  }

  /// Registers this Android device for notifications while it is in the background.
  Future<void> _syncPushRegistration(ApiClient api, ClientConfig? cfg) async {
    final options = cfg?.fcm;
    final device = deviceId;
    if (options == null || device == null || !windowService.isAndroid) return;
    final pushToken = await windowService.configurePush(options.toMap());
    if (pushToken == null || pushToken.isEmpty || !identical(_api, api)) return;
    final key = '$device|$pushToken';
    if (_registeredPushKey == key) return;
    try {
      await api.registerPushToken(
        deviceId: device,
        provider: 'fcm',
        pushToken: pushToken,
      );
      _registeredPushKey = key;
    } catch (_) {
      // Retried on the next config refresh.
    }
  }

  /// Returns to the login screen when the server rejects this session (forced
  /// sign-out, password reset, disabled account). Returns `true` if it did.
  Future<bool> _handleAuthFailure(Object error) async {
    if (!isLoggedIn || !error.toString().contains('HTTP 401')) return false;
    await logout();
    statusBanner = l10n.yourSessionHasExpiredAnAdministrator;
    return true;
  }

  Future<String?> _appVersion() async {
    try {
      return (await PackageInfo.fromPlatform()).version;
    } catch (_) {
      return null;
    }
  }

  Future<void> sendEmailVerificationCode({
    required String url,
    required String email,
    required String purpose,
  }) async {
    final api = ApiClient(baseUrl: url.trim().replaceAll(RegExp(r'/+$'), ''));
    await api.sendEmailCode(email: email, purpose: purpose);
  }

  Future<void> resetPasswordWithEmail({
    required String url,
    required String email,
    required String code,
    required String newPassword,
  }) async {
    final api = ApiClient(baseUrl: url.trim().replaceAll(RegExp(r'/+$'), ''));
    await api.resetPassword(email: email, code: code, newPassword: newPassword);
  }

  Future<void> refreshAccountInfo() async {
    final api = _api;
    if (api == null) return;
    try {
      final info = await api.getAccountInfo();
      if (identical(_api, api) && info != null) {
        accountInfo = info;
        user = UserProfile(
          id: info.id,
          username: info.username,
          email: info.email,
        );
        _changed();
      }
    } catch (e) {
      if (identical(_api, api)) await _handleAuthFailure(e);
    }
  }

  Future<void> changeOwnPassword({
    String? currentPassword,
    required String newPassword,
  }) async {
    final api = _api;
    if (api == null) return;
    final (tok, profile) = await api.changePassword(
      currentPassword: currentPassword,
      newPassword: newPassword,
      deviceId: deviceId,
    );
    if (!identical(_api, api)) return;
    token = tok;
    user = profile;
    if (accountInfo != null) {
      accountInfo = AccountInfo(
        id: accountInfo!.id,
        username: profile.username,
        email: profile.email,
        emailVerified: accountInfo!.emailVerified,
        hasPassword: true,
        googleLinked: accountInfo!.googleLinked,
        emailBindingAvailable: accountInfo!.emailBindingAvailable,
      );
    }
    final prefs = await SharedPreferences.getInstance();
    try {
      await SessionTokenStore.save(prefs, tok);
    } catch (_) {
      statusBanner = l10n.sessionOnlyUntilQuit;
    }
    // Reconnect WS with the newly issued token_version so live sync stays up.
    _closeWs();
    unawaited(_connectWs());
    _changed();
  }

  Future<void> sendBindEmailCode(String email) async {
    final api = _api;
    if (api == null) return;
    await api.sendBindEmailCode(email);
  }

  Future<void> confirmBindEmail({
    required String email,
    required String code,
    String? currentPassword,
  }) async {
    final api = _api;
    if (api == null) return;
    final info = await api.confirmBindEmail(
      email: email,
      code: code,
      currentPassword: currentPassword,
    );
    if (!identical(_api, api)) return;
    accountInfo = info;
    user = UserProfile(id: info.id, username: info.username, email: info.email);
    _changed();
  }

  Future<void> deleteOwnAccount({
    String? password,
    String? confirmUsername,
  }) async {
    final api = _api;
    if (api == null) return;
    await api.deleteOwnAccount(
      password: password,
      confirmUsername: confirmUsername,
    );
    await logout();
    statusBanner = l10n.accountDeletedBanner;
    _changed();
  }

  Future<void> _finishAuthentication(
    ApiClient api,
    String tok,
    UserProfile profile,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    deviceId = prefs.getString('device_id.${profile.id}');
    if (deviceId == null &&
        prefs.getString('server_url') == api.baseUrl &&
        prefs.getString('user_id') == profile.id) {
      deviceId = prefs.getString('device_id');
    }
    if (deviceId == null) await prefs.remove('device_id');
    await SessionTokenStore.clear(prefs);
    await prefs.setString('server_url', api.baseUrl);
    await prefs.setString('username', profile.username);
    await prefs.setString('user_id', profile.id);
    try {
      await SessionTokenStore.save(prefs, tok);
    } catch (_) {
      statusBanner = l10n.sessionOnlyUntilQuit;
    }
    _delivery.cancelTransfers();
    serverUrl = api.baseUrl;
    _api = api;
    token = tok;
    user = profile;

    await _postLoginInit();
    _changed();
  }

  Future<void> logout() async {
    _delivery.cancelTransfers();
    // A signed-out phone must not keep receiving notifications for this account.
    final pushApi = _api;
    final pushDevice = deviceId;
    if (_registeredPushKey != null && pushApi != null && pushDevice != null) {
      unawaited(pushApi.deletePushToken(pushDevice).catchError((_) {}));
    }
    _registeredPushKey = null;
    unawaited(windowService.disablePush());
    _wsReconnectTimer?.cancel();
    _p2pPollTimer?.cancel();
    _closeWs();
    for (final token in _activeCancelTokens.values.toList()) {
      token.cancel();
    }
    _activeCancelTokens.clear();
    _p2pDownloadIds.clear();
    _downloadPaths.clear();
    _replicaDownloads.clear();
    _cancellingSends.clear();
    outgoingTransfers.clear();
    pendingDrops.clear();
    activeTransfers.clear();
    _pendingCloudUploads.clear();
    _syncPlatformTransferState();
    p2p.shutdown();
    _lanOnlyNode = false;
    unawaited(_transferReports.flush());
    _transferReports.reset();

    await _forgetE2eeKeys();
    token = null;
    user = null;
    accountInfo = null;
    _api = null;
    devices = [];
    items = [];
    teams = [];
    teamId = null;
    sendTargets = {};
    storageBackends = [];
    shareLinks = [];
    clientConfig = null;
    p2pReady = false;
    localNodeInfo = null;
    // Nearby sharing keeps working signed out, on a node of its own.
    unawaited(lan.nodeRestarted());

    final prefs = await SharedPreferences.getInstance();
    await SessionTokenStore.clear(prefs);
    await prefs.remove('pending_cloud_uploads');
    await windowService.setEdgeDrawerMode(false);
    _changed();
  }

  Future<void> _postLoginInit() async {
    final api = _api;
    if (api == null) return;
    await refreshClientConfig(registerPush: false);
    if (!identical(_api, api)) return;
    await _startLocalP2pNode();
    if (!identical(_api, api)) return;

    final prefs = await SharedPreferences.getInstance();
    deviceName = prefs.getString('device_name') ?? await _defaultDeviceName();
    if (!identical(_api, api)) return;
    final dev = await _registerLocalDevice(api);
    if (!identical(_api, api)) return;
    deviceId = dev.id;
    unawaited(_syncPushRegistration(api, clientConfig));
    await prefs.setString('device_id.${user!.id}', dev.id);
    await prefs.setString('device_id', dev.id);

    if (!identical(_api, api)) return;
    await refreshStorageBackends();
    if (!identical(_api, api)) return;
    try {
      await refreshShareLinks();
    } catch (_) {}
    if (!identical(_api, api)) return;
    await refreshE2ee();
    unawaited(refreshTeams());
    if (!identical(_api, api)) return;
    unawaited(_connectWs());

    if (windowService.supportsEdgeDrawer) {
      await windowService.setEdgeDrawerMode(true);
    }
    if (windowService.isMobile) {
      await checkPendingMobileShares();
    } else if (_pendingSharedFiles.isNotEmpty ||
        _pendingSharedTexts.isNotEmpty) {
      // Files handed over by the system before signing in.
      final files = List.of(_pendingSharedFiles);
      final texts = List.of(_pendingSharedTexts);
      _pendingSharedFiles.clear();
      _pendingSharedTexts.clear();
      await handleIncomingSharePayload(files, texts);
    }
  }
}
