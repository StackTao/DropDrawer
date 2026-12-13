import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:flutter/scheduler.dart';
import 'package:http/http.dart' as http;
import 'package:mime/mime.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../models/billing.dart';
import '../models/models.dart';
import '../models/teams.dart';
import '../services/api_client.dart';
import '../services/desktop_delivery.dart';
import '../services/e2ee_key_store.dart';
import '../services/session_token_store.dart';
import '../services/drawer_window_service.dart';
import '../services/app_log.dart';
import '../services/p2p_ffi.dart';
import '../services/transfer_reporter.dart';
import 'app_update_controller.dart';
import 'clipboard_sync.dart';
import 'e2ee_session.dart';
import 'lan_controller.dart';
import '../l10n/l10n.dart';

part 'drawer_controller_session.dart';

part 'drawer_controller_account.dart';
part 'drawer_controller_p2p.dart';
part 'drawer_controller_socket.dart';
part 'drawer_controller_transfers.dart';
part 'drawer_controller_files.dart';
part 'drawer_controller_settings.dart';
part 'drawer_controller_teams.dart';
part 'drawer_controller_billing.dart';
part 'drawer_controller_e2ee.dart';
part 'drawer_controller_support.dart';

/// Keep a listener group only while a row or detail view is mounted.
class _ItemTransferListenable implements Listenable {
  _ItemTransferListenable(this.groups, this.itemId);

  final Map<String, _TransferListeners> groups;
  final String itemId;

  @override
  void addListener(VoidCallback listener) {
    (groups[itemId] ??= _TransferListeners()).addListener(listener);
  }

  @override
  void removeListener(VoidCallback listener) {
    final group = groups[itemId];
    if (group == null) return;
    group.removeListener(listener);
    if (group.isEmpty) groups.remove(itemId);
  }
}

class _TransferListeners extends ChangeNotifier {
  bool get isEmpty => !hasListeners;
  void tick() => notifyListeners();
}

class DropDrawerController extends ChangeNotifier {
  static final bool _tracksLiveP2pPath =
      Platform.isWindows ||
      Platform.isMacOS ||
      Platform.isLinux ||
      Platform.isIOS ||
      Platform.isAndroid;

  final DrawerWindowService windowService = DrawerWindowService();
  final P2pFfiBridge p2p = P2pFfiBridge();

  /// End-to-end encryption keys and state (`drawer_controller_e2ee.dart`).
  late final E2eeSession e2ee = E2eeSession(p2p, SecureE2eeKeyStore());

  /// Sharing with nearby devices, signed in or not.
  late final LanController lan = LanController(
    backend: FfiLanBackend(
      p2p,
      startNode: _ensureNodeForLan,
      signedInPolling: () => p2pReady,
      onDiscovery: (browsing) =>
          unawaited(windowService.setLanMulticast(browsing)),
    ),
    deviceName: _defaultDeviceName,
    inbox: _resolveDownloadDir,
    onMessage: announce,
  );

  /// The node runs for LAN sharing only (nobody signed in).
  bool _lanOnlyNode = false;

  late final TransferReporter _transferReports = TransferReporter(
    send: (batch) async {
      final api = _api;
      if (api != null) await api.reportTransfers(batch);
    },
  );

  ApiClient? _api;
  @visibleForTesting
  set debugApi(ApiClient api) => _api = api;
  late final _delivery = DesktopDelivery(() {
    final api = _api, profile = user, device = deviceId;
    return api == null || profile == null || device == null
        ? null
        : (
            api: api,
            username: profile.username,
            device: device,
            cloud: canUploadToCloud,
          );
  });
  bool _deliveryBusy = false;
  bool get desktopDeliveryEnabled => _delivery.running;
  bool get desktopDeliveryBusy => _deliveryBusy;

  /// AI tools the delivery's MCP server was added to (Claude Desktop, Cursor).
  List<String> deliveryMcpTools = const [];
  WebSocketChannel? _ws;
  StreamSubscription<dynamic>? _wsSub;
  Timer? _p2pPollTimer;
  Timer? _wsReconnectTimer;

  /// Failed reconnects in a row; resets once a socket is open.
  int _wsReconnectAttempt = 0;
  static final _jitter = math.Random();
  Timer? _nodeAddressTimer;
  Map<String, String> _publishedFiles = const {};
  final Set<String> _replicaDownloads = {};
  int _deviceRevision = 0;

  static const defaultServerUrl = 'https://drop.stacktao.cn';
  String serverUrl = defaultServerUrl;
  String? token;
  UserProfile? user;
  AccountInfo? accountInfo;
  String? deviceId;
  String deviceName = Platform.localHostname.replaceAll(
    RegExp(r'\.local$', caseSensitive: false),
    '',
  );

  bool p2pReady = false;
  LocalNodeInfo? localNodeInfo;
  bool wsConnected = false;
  bool _bootstrapping = false;
  bool get isBootstrapping => _bootstrapping;

  /// 'smart' (auto-cloud below threshold, P2P for large), 'p2p_only', 'cloud_cached'
  String defaultDropPolicy = 'smart';
  int autoCloudThresholdBytes = 20 * 1024 * 1024; // 20 MB default
  /// Default item TTL in hours (0 = never expires)
  int defaultTtlHours = 0;
  String? customDownloadDir;
  String? _deviceRelayUrl;
  String? get customP2pRelayUrl {
    final account = clientConfig?.accountP2pRelayUrl;
    return account == null ? _deviceRelayUrl : validatedP2pRelayUrl(account);
  }

  static String? validatedP2pRelayUrl(String? raw) {
    final value = raw?.trim() ?? '';
    final uri = Uri.tryParse(value);
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.host.isEmpty ||
        uri.port < 1 ||
        uri.port > 65535 ||
        uri.userInfo.isNotEmpty ||
        (uri.path.isNotEmpty && uri.path != '/') ||
        uri.hasQuery ||
        uri.hasFragment) {
      return null;
    }
    return value;
  }

  String? get preferredP2pRelayUrl =>
      customP2pRelayUrl ?? validatedP2pRelayUrl(clientConfig?.p2pRelayUrl);

  List<DeviceInfo> devices = [];
  List<DrawerItem> items = [];

  /// The account's teams, and the team drawer on screen (null: own drawer).
  List<TeamInfo> teams = [];
  String? teamId;
  List<StorageBackendSummary> storageBackends = [];
  List<ShareLinkInfo> shareLinks = [];

  /// Local file paths owned or already downloaded by this device (enables instant drag-out).
  final Map<String, String> localFilePaths = {};

  /// Persisted cloud uploads interrupted by app exit/network loss, resumed automatically.
  final Map<String, ({String path, String? storageBackendId})>
  _pendingCloudUploads = {};
  final Map<String, TransferProgress> activeTransfers = {};
  final Map<String, TransferProgress> outgoingTransfers = {};
  final Set<String> _cancellingSends = {};
  final Map<String, String> _p2pDownloadIds = {};
  final Map<TransferCancelToken, String> _downloadPaths = {};
  final Map<String, TransferCancelToken> _activeCancelTokens = {};
  final List<String> _pendingSharedFiles = [];
  final List<String> _pendingSharedTexts = [];
  String? _statusBanner;

  /// Increases with every new status message, so the UI can tell a repeated
  /// message apart from one it has already shown (mobile shows each as a toast).
  int bannerSerial = 0;
  String? get statusBanner => _statusBanner;
  set statusBanner(String? message) {
    _statusBanner = message;
    if (message != null) bannerSerial++;
  }

  /// Files dropped into the drawer that are still being packed, hashed or
  /// created on the server. Shown at the top of the list right away.
  final List<PendingDrop> pendingDrops = [];
  int _pendingDropSeq = 0;

  final _transferListeners = <String, _TransferListeners>{};

  Listenable transferTicksFor(String itemId) =>
      _ItemTransferListenable(_transferListeners, itemId);

  void notifyTransferProgress(String itemId) =>
      _transferListeners[itemId]?.tick();

  /// Lets the extensions in the part files notify listeners
  /// (`notifyListeners` is protected).
  void _changed() => notifyListeners();

  /// App updates. Started by [bootstrap], so tests that never bootstrap make
  /// no update requests.
  late final AppUpdateController updates = _createUpdates();
  bool _updatesCreated = false;

  DropDrawerController({
    SharedPreferences? initialPrefs,
    String? initialToken,
  }) {
    if (initialPrefs != null) {
      _restorePrefsSync(
        initialPrefs,
        initialToken ?? initialPrefs.getString('auth_token'),
      );
    }
    windowService.onStateChanged = notifyListeners;
    windowService.onSharedPayload = (files, texts) {
      unawaited(handleIncomingSharePayload(files, texts));
    };
    windowService.onPairLink = receivePairLink;
  }

  /// A scanned sign-in request waiting for this device to approve it.
  PairTarget? pendingPairing;

  /// The server address in a `dropdrawer://server?url=…` link, as shown by
  /// the admin dashboard of a self-hosted server; null for anything else.
  static String? serverFromLink(String link) {
    final uri = Uri.tryParse(link);
    if (uri == null || uri.scheme != 'dropdrawer' || uri.host != 'server') {
      return null;
    }
    final server = Uri.tryParse(uri.queryParameters['url'] ?? '');
    if (server == null ||
        !{'http', 'https'}.contains(server.scheme) ||
        server.host.isEmpty) {
      return null;
    }
    return server.origin;
  }

  /// Bumped when a scanned server link changes [serverUrl], so the sign-in
  /// form can show the new address.
  int serverLinkRevision = 0;

  static bool _sameServer(String? a, String b) {
    String norm(String s) =>
        s.trim().replaceFirst(RegExp(r'/+$'), '').toLowerCase();
    return a != null && norm(a) == norm(b);
  }

  bool get isLoggedIn => token != null && user != null;

  // ---- Server policy (admin console switches & announcement) ----

  /// Effective switches for this account; `null` until loaded or on old servers.
  ClientConfig? clientConfig;
  String? _dismissedAnnouncementId;

  bool get browserShareEnabled =>
      clientConfig?.features.browserShareEnabled ?? false;

  bool get canCreateShares => clientConfig?.features.shareCreateEnabled ?? true;
  bool get canUploadToCloud =>
      clientConfig?.features.cloudUploadEnabled ?? true;
  bool get shareRequiresPasscode =>
      clientConfig?.features.shareRequiresPasscode ?? false;
  int? get maxShareExpiresHours => clientConfig?.features.maxShareExpiresHours;
  int? get maxShareDownloads => clientConfig?.features.maxShareDownloads;

  /// Whether a storage backend kind may be added (admin console storage policy).
  bool isStorageKindAllowed(String kind) =>
      !(clientConfig?.features.disabledStorageKinds.contains(kind) ?? false);

  /// The announcement to show, unless the user already closed this revision.
  String? _acceptedTermsVersion;
  bool acceptingTerms = false;

  /// New terms this account has not accepted yet; `null` when up to date.
  TermsInfo? get termsToAccept {
    final cfg = clientConfig;
    final terms = cfg?.terms;
    if (cfg == null || terms == null || !cfg.termsOutdated) return null;
    return terms.version == _acceptedTermsVersion ? null : terms;
  }

  @protected
  Future<void> postTermsAcceptance(String version) async {
    final api = _api;
    if (api == null) throw StateError('signed out');
    await api.acceptTerms(version);
  }

  ClientAnnouncement? get activeAnnouncement {
    final a = clientConfig?.announcement;
    if (a == null || a.id == _dismissedAnnouncementId) return null;
    return a;
  }

  /// `<device id>|<token>` the server last accepted, to avoid re-sending it on
  /// every reconnect.
  String? _registeredPushKey;
  bool _pushForeground = true;

  /// Retention choices for new items, capped by the administrator's maximum.
  int? get maxItemTtlHours => clientConfig?.features.maxItemTtlHours;

  int get activeTransferCount =>
      activeTransfers.values.where((t) => !t.finished).length +
      outgoingTransfers.values.where((t) => !t.finished).length;
  bool get hasActiveTransfers => activeTransferCount > 0;
  @visibleForTesting
  int get pendingCloudUploadCount => _pendingCloudUploads.length;
  DeviceInfo? _ownerOf(DrawerItem item) =>
      devices.where((d) => d.id == item.ownerDeviceId).firstOrNull;

  bool _ownerOnline(DrawerItem item) =>
      _ownerOf(item)?.online ?? item.ownerOnline;

  bool canDownloadP2p(DrawerItem item) {
    if (item.transferMode == 'cloud_cached') return false;
    final owner = _ownerOf(item);
    final fromOwner = owner == null
        ? item.canP2p
        : owner.online && (owner.irohNodeId?.isNotEmpty ?? false);
    return fromOwner ||
        devices.any(
          (d) =>
              d.id != deviceId && d.online && d.replicaItems.contains(item.id),
        );
  }

  String unavailableSourceLabel(DrawerItem item) =>
      _ownerOnline(item) ? l10n.waitingForDownloadSource : l10n.sourceOffline;

  int get onlineDeviceCount => displayedDevices.where((d) => d.online).length;

  List<DeviceInfo> get displayedDevices {
    final unique = <(String, bool, String), DeviceInfo>{};
    for (final device in devices) {
      final nodeId = device.irohNodeId;
      final hasNode = nodeId != null && nodeId.isNotEmpty;
      final key = (device.platform, hasNode, hasNode ? nodeId : device.id);
      final shown = unique[key];
      if (shown == null ||
          (device.online && !shown.online) ||
          (device.online == shown.online && device.id == deviceId)) {
        unique[key] = device;
      }
    }
    return unique.values.toList();
  }

  String get defaultStorageBackendName {
    for (final b in storageBackends) {
      if (b.isDefault) return b.name;
    }
    return storageBackends.isNotEmpty
        ? storageBackends.first.name
        : l10n.defaultCloudStorage;
  }

  void setBanner(String? message) {
    statusBanner = message;
    notifyListeners();
  }

  Future<AuthPublicConfig?> fetchServerAuthConfig(String url) async {
    final clean = url.trim().replaceAll(RegExp(r'/+$'), '');
    final uri = Uri.tryParse(clean);
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty) {
      return null;
    }
    return ApiClient(baseUrl: clean).fetchAuthConfig();
  }

  Future<void> authenticate({
    required String url,
    required String username,
    required String password,
    required bool isRegister,
    String? email,
    String? emailCode,
    String? inviteCode,
    String? acceptedTermsVersion,
  }) async {
    final api = ApiClient(baseUrl: url.trim().replaceAll(RegExp(r'/+$'), ''));
    final (tok, profile) = isRegister
        ? await api.register(
            username,
            password,
            email: email,
            emailCode: emailCode,
            inviteCode: inviteCode,
            acceptedTermsVersion: acceptedTermsVersion,
          )
        : await api.login(username, password);
    await _finishAuthentication(api, tok, profile);
  }

  Future<void> authenticateWithGoogle({
    required String url,
    required bool Function() isCancelled,
    required bool Function() canPoll,
    required void Function() onBrowserOpened,
    Future<bool> Function(String code)? confirmDevice,
    String? inviteCode,
    String? acceptedTermsVersion,
  }) async {
    final api = ApiClient(baseUrl: url.trim().replaceAll(RegExp(r'/+$'), ''));
    final clock = Stopwatch()..start();
    final attempt = await api.startGoogleSignIn(
      inviteCode: inviteCode,
      acceptedTermsVersion: acceptedTermsVersion,
    );
    if (isCancelled()) return;
    if (attempt.confirmationCode case final code?) {
      if (confirmDevice == null ||
          !await confirmDevice(code) ||
          isCancelled()) {
        return;
      }
    }
    if (!await windowService.openExternalUrl(attempt.url)) {
      throw HttpException(l10n.couldnTOpenTheBrowser);
    }
    if (isCancelled()) return;
    onBrowserOpened();
    final expires = Duration(seconds: attempt.expiresIn);
    while (!isCancelled() && clock.elapsed < expires) {
      if (canPoll()) {
        // Switching back from the browser can interrupt an in-flight request.
        // Keep polling the same attempt until it expires or the user cancels.
        (String, UserProfile)? session;
        try {
          session = await api.pollGoogleSignIn(
            state: attempt.state,
            pollKey: attempt.pollKey,
          );
        } catch (error) {
          if (error is! SocketException &&
              error is! http.ClientException &&
              error is! TimeoutException) {
            rethrow;
          }
        }
        if (isCancelled()) return;
        if (session != null) {
          final (tok, profile) = session;
          await _finishAuthentication(api, tok, profile);
          return;
        }
      }
      await Future<void>.delayed(const Duration(seconds: 1));
    }
    if (!isCancelled()) throw HttpException(l10n.googleSignInTimedOutTry);
  }

  ApiClient? _pairingApi;

  /// Opens a sign-in request this device shows as a QR code.
  Future<PairStart> startPairingSignIn(String url) async {
    final api = ApiClient(baseUrl: url.trim().replaceAll(RegExp(r'/+$'), ''));
    _pairingApi = api;
    // A key pair the approving device can hand the encryption key to.
    e2ee.pairingKeys = p2p.supportsE2ee ? e2ee.newDeviceKeys() : null;
    return api.startPairing(
      deviceName: deviceName,
      platform: _platformName(),
      e2eePublicKey: e2ee.pairingKeys?.publicKey,
    );
  }

  /// Checks once whether another device approved [start]; signs in if so.
  Future<bool> pollPairingSignIn(PairStart start) async {
    final api = _pairingApi;
    if (api == null) return false;
    final session = await api.pollPairing(start);
    if (session == null || !identical(api, _pairingApi)) return false;
    _pairingApi = null;
    final (tok, profile, sealedKey, epoch) = session;
    final pairing = e2ee.pairingKeys;
    if (pairing != null && sealedKey != null) {
      try {
        e2ee.pairingKeys = pairing.withAccountKey(e2ee.open(pairing, sealedKey), epoch: epoch);
      } catch (_) {
        // Not for this key: the device asks for approval after signing in.
      }
    }
    await _finishAuthentication(api, tok, profile);
    return true;
  }

  Future<PairInfo> inspectPairing(PairTarget target) async {
    final api = _api;
    if (api == null) throw StateError('signed out');
    return api.inspectPairing(target);
  }

  /// Approves a sign-in; hands over the encryption key when the new device
  /// sent a public key ([PairInfo.e2eePublicKey]) and this device has it.
  Future<void> approvePairing(PairTarget target, {String? e2eePublicKey}) async {
    final api = _api;
    if (api == null) throw StateError('signed out');
    await api.approvePairing(
      target,
      e2eeSealedKey: _pairingSealedKey(e2eePublicKey),
      keyEpoch: e2ee.keys?.accountEpoch,
    );
  }

  Future<void>? _recoveringP2p;

  Future<void>? _startingP2p;

  /// Something happened elsewhere on the account that the user should hear
  /// about even if they are not looking at this device.
  void announce(String message) {
    statusBanner = message;
    _notifyInBackground('DropDrawer', message);
  }

  /// First-run introduction, shown once before the first sign-in.
  bool showOnboarding = false;
  static const _onboardingKey = 'onboarding_done';

  /// Desktop system notifications, shown only while DropDrawer is not in front.
  bool systemNotifications = true;

  /// Live clipboard sync with this account's other devices (opt-in). Desktop
  /// sends and receives; phones only receive while open.
  ClipboardSync? _clipboardSync;
  bool get clipboardSyncEnabled => _clipboardSync != null;

  @override
  void dispose() {
    _clipboardSync?.stop();
    lan.dispose();
    unawaited(_delivery.stop());
    _transferReports.dispose();
    _api = null;
    _wsReconnectTimer?.cancel();
    _p2pPollTimer?.cancel();
    _closeWs();
    unawaited(windowService.setActiveTransferCount(0));
    unawaited(windowService.updateMobileTransferService(active: false));
    _transferListeners.clear();
    if (_updatesCreated) updates.dispose();
    super.dispose();
  }

  /// Drops one or more local files or folders into the cross-device drawer.
  /// Folders are seamlessly zipped (preserving structure & UTF-8 names) before syncing.
  Future<void> addFilesToDrawer(List<String> paths) async {
    final api = _api;
    final device = deviceId;
    if (api == null || device == null) return;
    // Show every dropped entry immediately; each placeholder is replaced by the
    // real item once it has been created on the server.
    final space = teamId;
    final targets = activeSendTargets;
    final drops = [
      for (final path in paths)
        PendingDrop(
          id: 'pending-${_pendingDropSeq++}',
          name: FileSystemEntity.isDirectorySync(path)
              ? '${p.basename(path)}.zip'
              : p.basename(path),
        ),
    ];
    pendingDrops.addAll(drops);
    notifyListeners();
    for (var i = 0; i < paths.length; i++) {
      try {
        if (!identical(_api, api)) return;
        await _addFileToDrawer(paths[i], api, device, space, targets);
      } finally {
        if (pendingDrops.remove(drops[i]) && identical(_api, api)) {
          notifyListeners();
        }
      }
    }
  }

  Future<void> addTextToDrawer(String text) async {
    final api = _api;
    if (api == null || deviceId == null || text.trim().isEmpty) return;
    final trimmed = text.trim();
    final preview = trimmed.length > 36
        ? '${trimmed.substring(0, 36)}...'
        : trimmed;
    final sealed = _sealText(trimmed);
    await api.createItem(
      deviceId: deviceId!,
      kind: 'text',
      // An encrypted text's name must not carry its words.
      name: sealed.record == null ? preview : l10n.e2eeTextItemName,
      size: sealed.size,
      mimeType: 'text/plain',
      textContent: sealed.text,
      encryption: sealed.record,
      transferMode: 'cloud_cached',
      ttlHours: defaultTtlHours > 0 ? defaultTtlHours : null,
      targetDeviceIds: activeSendTargets,
      teamId: teamId,
    );
    if (!identical(_api, api)) return;
    final team = currentTeam;
    statusBanner = team != null
        ? l10n.addedToTeam(team.name)
        : activeSendTargets.isEmpty
        ? l10n.textSyncedToAllDevices
        : l10n.sentToDevices(sendTargetNames.join(', '));
    notifyListeners();
  }

  /// Devices new items go to; empty means every device. Kept for this
  /// session only, so a forgotten choice can't hide items for long.
  Set<String> sendTargets = {};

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

  void cancelTransfer(String itemId) {
    final token = _activeCancelTokens[itemId];
    if (token == null) return;
    token.cancel();
    notifyTransferProgress(itemId);
    notifyListeners();
  }

  bool isCancelling(String itemId) =>
      _activeCancelTokens[itemId]?.isCancelled ?? false;
  bool isCancellingSend(String transferId) =>
      _cancellingSends.contains(transferId);

  Future<void> deleteItem(String itemId) async {
    if (_api == null) return;
    await _api!.deleteItem(itemId);
    localFilePaths.remove(itemId);
    if (_pendingCloudUploads.remove(itemId) != null) {
      unawaited(_persistPendingCloudUploads());
    }
    unawaited(_persistLocalFilePaths());
    activeTransfers.remove(itemId);
    _syncPlatformTransferState();
    notifyListeners();
  }

  Future<void> batchDeleteItems(List<String> ids) async {
    if (ids.isEmpty) return;
    await _batchDeleteDrawerItems(itemIds: ids);
  }

  Future<String> getEffectiveDownloadDir() => _resolveDownloadDir();

  Future<void> refreshShareLinks() async {
    final api = _api;
    if (api == null) return;
    final links = await api.listShareLinks();
    if (!identical(_api, api)) return;
    shareLinks = links;
    notifyListeners();
  }

  Future<(String, int)> createPickupCode(String shareCode) async {
    final api = _api;
    if (api == null) throw StateError('signed out');
    return api.createPickupCode(shareCode);
  }

  /// Opens the share behind a pickup code in the browser. Returns an error
  /// message, or `null` when it opened.
  Future<String?> openPickupCode(String code) async {
    final api = _api;
    if (api == null) return l10n.pickupCodeNotFound;
    try {
      final path = await api.redeemPickupCode(
        code.replaceAll(RegExp(r'\s'), ''),
      );
      if (path == null) return l10n.pickupCodeNotFound;
      await windowService.openExternalUrl('${api.baseUrl}$path');
      return null;
    } catch (e) {
      return e.toString().contains('HTTP 429')
          ? l10n.pairTooManyAttempts
          : l10n.pickupFailed(e);
    }
  }

  int _storageRevision = 0;

  Future<void> refreshStorageBackends() async {
    final api = _api;
    if (api == null) return;
    final revision = ++_storageRevision;
    final backends = await api.listStorageBackends();
    if (!identical(api, _api) || revision != _storageRevision) return;
    storageBackends = backends;
    notifyListeners();
  }

  Future<void> setDefaultStorageBackend(String id) async {
    final api = _api;
    if (api == null) throw StateError(l10n.notConnectedToServer);
    final backends = await api.setDefaultStorageBackend(id);
    if (!identical(api, _api)) return;
    _storageRevision++;
    storageBackends = backends;
    notifyListeners();
  }

  Future<int?> getStorageCapacity(String id) async {
    final api = _api;
    if (api == null) throw StateError(l10n.notConnectedToServer);
    return api.getStorageCapacity(id);
  }

  Future<void> updateStorageBackend(
    String id, {
    required String name,
    required Map<String, dynamic> config,
  }) async {
    final api = _api;
    if (api == null) throw StateError(l10n.notConnectedToServer);
    final backends = await api.updateStorageBackend(
      id,
      name: name,
      config: config,
    );
    if (!identical(api, _api)) return;
    _storageRevision++;
    storageBackends = backends;
    notifyListeners();
  }

  Future<({String url, String? confirmationCode})> reconnectGoogleDrive(
    String id,
  ) {
    final api = _api;
    if (api == null) throw StateError('Not connected');
    return api.reconnectGoogleDrive(id);
  }
}
