import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../l10n/l10n.dart';
import '../models/lan.dart';
import '../services/p2p_ffi.dart';

/// What [LanController] needs from the native P2P node; tests replace it.
abstract class LanBackend {
  /// Starts the P2P node if it isn't running (signed in or not).
  Future<bool> ensureNode();
  bool configure(Map<String, dynamic> request);
  LanPoll poll();
  String send(Map<String, dynamic> request);
  void respond(String offerId, String? inbox);

  /// Transfer events, when nothing else is draining them (signed out).
  List<Map<String, dynamic>> takeTransferEvents();
}

class FfiLanBackend implements LanBackend {
  FfiLanBackend(
    this.bridge, {
    required this.startNode,
    required this.signedInPolling,
    this.onDiscovery,
  });

  /// Told whether discovery runs (Android holds a multicast lock meanwhile).
  final void Function(bool browsing)? onDiscovery;

  final P2pFfiBridge bridge;
  final Future<bool> Function() startNode;

  /// While signed in the drawer drains transfer events and forwards ours.
  final bool Function() signedInPolling;

  @override
  Future<bool> ensureNode() async => await startNode() && bridge.supportsLan;
  @override
  bool configure(Map<String, dynamic> request) {
    onDiscovery?.call(request['discovery'] == true);
    return bridge.lanConfigure(request);
  }

  @override
  LanPoll poll() => LanPoll.fromJson(bridge.lanPoll());
  @override
  String send(Map<String, dynamic> request) => bridge.lanSend(request);
  @override
  void respond(String offerId, String? inbox) =>
      bridge.lanRespond(offerId, inbox);
  @override
  List<Map<String, dynamic>> takeTransferEvents() =>
      signedInPolling() ? const [] : bridge.pollEvents();
}

class LanReceivedFile {
  final String name;
  final String path;
  const LanReceivedFile(this.name, this.path);
}

/// No-account sharing with nearby devices: who can see this device, the
/// devices nearby, offers waiting for an answer, and files received.
class LanController extends ChangeNotifier {
  static const _visibilityKey = 'lan_visibility';
  static const _pollInterval = Duration(milliseconds: 700);

  LanController({
    required this.backend,
    required this.deviceName,
    required this.inbox,
    required this.onMessage,
  });

  final LanBackend backend;
  final Future<String> Function() deviceName;
  final Future<String> Function() inbox;
  final void Function(String message) onMessage;

  LanVisibility visibility = LanVisibility.off;
  bool available = false;
  bool _open = false;
  List<LanPeer> peers = const [];
  List<LanOffer> offers = const [];
  final Map<String, LanPeer> _sends = {};
  final Set<String> _pendingNodes = {};
  String? sendStatus;
  final Set<String> _announced = {};
  final Map<String, String> _incomingNames = {};
  final Map<String, double> progress = {};
  final List<LanReceivedFile> received = [];
  Timer? _timer;
  int _configuration = 0;

  /// Names of devices that have not answered an offer from here yet.
  List<String> get waitingFor =>
      _sends.values.map((peer) => peer.name).toList();

  bool waitingForPeer(LanPeer peer) => _pendingNodes.contains(peer.nodeId);

  String displayName(LanPeer peer) {
    if (peer.name.isNotEmpty &&
        !peers.any((p) => p.name == peer.name && p.nodeId != peer.nodeId)) {
      return peer.name;
    }
    final id = peer.nodeId.length > 8
        ? peer.nodeId.substring(0, 8)
        : peer.nodeId;
    return peer.name.isEmpty ? id : '${peer.name} · $id';
  }

  static bool ownsEvent(Map<String, dynamic> event) =>
      (event['item_id'] as String? ?? '').startsWith('lan-');

  /// Restores the saved visibility (at startup); a visible device keeps
  /// listening for offers even while the page is closed.
  Future<void> restore() async {
    final prefs = await SharedPreferences.getInstance();
    visibility = LanVisibility.parse(prefs.getString(_visibilityKey));
    // A timed window never survives a restart.
    if (visibility == LanVisibility.tenMinutes) visibility = LanVisibility.off;
    if (visibility != LanVisibility.off) await _apply();
  }

  /// The nearby page is showing: browse for devices.
  Future<void> open() async {
    _open = true;
    // The native node is already browsing while visible. Reconfiguring it
    // would restart discovery and reset the ten-minute visibility window.
    if (visibility != LanVisibility.off && available && _timer != null) return;
    await _apply();
  }

  Future<void> close() async {
    _open = false;
    if (visibility != LanVisibility.off) return;
    await _apply();
  }

  Future<void> setVisibility(LanVisibility value) async {
    visibility = value;
    notifyListeners();
    await _apply();
    await (await SharedPreferences.getInstance()).setString(
      _visibilityKey,
      value.name,
    );
  }

  /// The node restarted (sign-in or sign-out); apply the settings again.
  Future<void> nodeRestarted() async {
    _pendingNodes.clear();
    _sends.clear();
    _stopPollingIfIdle();
    if (_open || visibility != LanVisibility.off) await _apply();
  }

  void _stopPollingIfIdle() {
    if (_open || visibility != LanVisibility.off || _pendingNodes.isNotEmpty) {
      return;
    }
    _timer?.cancel();
    _timer = null;
  }

  Future<void> _apply() async {
    // Collapsing and expanding the edge drawer can replace the page while
    // the previous open/close is still waiting for the node or device name.
    final configuration = ++_configuration;
    final active = _open || visibility != LanVisibility.off;
    if (!active) {
      // Stop discovery but keep collecting replies to outstanding offers.
      _stopPollingIfIdle();
      if (available) {
        final name = await deviceName();
        if (configuration != _configuration) return;
        _configure(name, discovery: false);
      }
      peers = const [];
      notifyListeners();
      return;
    }
    final ready = await backend.ensureNode();
    if (configuration != _configuration) return;
    available = ready;
    if (!available) {
      notifyListeners();
      return;
    }
    final name = await deviceName();
    if (configuration != _configuration) return;
    _configure(name, discovery: true);
    _timer ??= Timer.periodic(_pollInterval, (_) => refresh());
    refresh();
  }

  void _configure(String name, {required bool discovery}) {
    try {
      backend.configure({
        'name': name,
        'visibility': visibility.toJson(),
        'discovery': discovery,
      });
    } catch (_) {
      available = false;
    }
  }

  /// Reads the latest state from the node.
  void refresh() {
    if (!available) return;
    final LanPoll poll;
    try {
      poll = backend.poll();
    } catch (_) {
      return;
    }
    if (!poll.visible && visibility == LanVisibility.tenMinutes) {
      visibility = LanVisibility.off;
      if (!_open) unawaited(_apply());
      unawaited(
        SharedPreferences.getInstance().then(
          (p) => p.setString(_visibilityKey, visibility.name),
        ),
      );
    }
    peers = poll.peers;
    offers = poll.offers;
    for (final offer in offers) {
      if (_announced.add(offer.offerId)) {
        onMessage(l10n.lanOfferArrived(offer.senderName, offer.files.length));
      }
    }
    for (final result in poll.sends) {
      final peer = _sends.remove(result.sendId);
      if (peer == null) continue;
      _pendingNodes.remove(peer.nodeId);
      final message = switch (result.outcome) {
        'accepted' => l10n.lanAccepted(displayName(peer)),
        'declined' => l10n.lanDeclined(displayName(peer)),
        _ => l10n.lanSendFailed(result.error ?? ''),
      };
      sendStatus = message;
      onMessage(message);
    }
    _stopPollingIfIdle();
    for (final event in backend.takeTransferEvents()) {
      if (ownsEvent(event)) handleTransferEvent(event);
    }
    notifyListeners();
  }

  Future<void> send(LanPeer peer, List<String> paths) async {
    if (paths.isEmpty || !available || !_pendingNodes.add(peer.nodeId)) return;
    sendStatus = null;
    notifyListeners();
    try {
      final id = backend.send({
        'peer': peer.toJson(),
        'sender_name': await deviceName(),
        'paths': paths,
      });
      _sends[id] = peer;
      onMessage(l10n.lanWaitingFor(displayName(peer)));
    } catch (e) {
      _pendingNodes.remove(peer.nodeId);
      _stopPollingIfIdle();
      final message = l10n.lanSendFailed(e);
      sendStatus = message;
      onMessage(message);
    }
    notifyListeners();
  }

  Future<void> accept(LanOffer offer) => _answer(offer, accept: true);
  Future<void> decline(LanOffer offer) => _answer(offer, accept: false);

  Future<void> _answer(LanOffer offer, {required bool accept}) async {
    try {
      backend.respond(offer.offerId, accept ? await inbox() : null);
      if (accept) {
        for (final file in offer.files) {
          _incomingNames[file.itemId] = file.name;
          progress[file.itemId] = 0;
        }
      }
    } catch (e) {
      onMessage(l10n.lanSendFailed(e));
    }
    offers = offers.where((o) => o.offerId != offer.offerId).toList();
    notifyListeners();
  }

  /// A transfer event for a LAN item (`lan-…`), received or sent.
  void handleTransferEvent(Map<String, dynamic> event) {
    final id = event['item_id'] as String;
    final total = (event['total_bytes'] as num?)?.toInt() ?? 0;
    final done = (event['bytes_transferred'] as num?)?.toInt() ?? 0;
    if (event['finished'] != true) {
      if (_incomingNames.containsKey(id)) {
        progress[id] = total > 0 ? done / total : 0;
      }
      notifyListeners();
      return;
    }
    progress.remove(id);
    final name = _incomingNames.remove(id);
    final saved = event['saved_path'] as String?;
    if (name != null && saved != null && event['error'] == null) {
      received.insert(0, LanReceivedFile(name, saved));
      onMessage(l10n.lanReceived(name));
    } else if (name != null && event['cancelled'] != true) {
      onMessage(l10n.lanSendFailed(event['error'] ?? ''));
    }
    notifyListeners();
  }

  @override
  void dispose() {
    _configuration++;
    _timer?.cancel();
    super.dispose();
  }
}
