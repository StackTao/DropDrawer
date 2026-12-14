import 'dart:async';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:super_drag_and_drop/super_drag_and_drop.dart';

import '../l10n/l10n.dart';
import '../models/lan.dart';
import '../models/models.dart';
import '../state/drawer_controller.dart';
import '../state/lan_controller.dart';
import 'file_drop.dart';
import 'phone_page.dart';
import 'teams_view.dart';
import 'theme.dart';

/// Standalone route for the login screen. Signed-in desktops use the drawer.
Future<void> openNearbyPage(
  BuildContext context,
  DropDrawerController controller,
) {
  return Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (context) => Scaffold(
        backgroundColor: MacPalette.background,
        body: SafeArea(
          child: NearbyPage(
            controller: controller,
            onBack: () => Navigator.of(context).maybePop(),
          ),
        ),
      ),
    ),
  );
}

/// Send to and receive from devices on the same network, no account needed.
class NearbyPage extends StatefulWidget {
  final DropDrawerController controller;
  final VoidCallback onBack;

  const NearbyPage({super.key, required this.controller, required this.onBack});

  @override
  State<NearbyPage> createState() => _NearbyPageState();
}

class _NearbyPageState extends State<NearbyPage> {
  LanController get _lan => widget.controller.lan;
  String? _hoveredNode;
  String? _fileError;

  @override
  void initState() {
    super.initState();
    unawaited(_lan.open());
  }

  @override
  void dispose() {
    unawaited(_lan.close());
    super.dispose();
  }

  Future<void> _send(LanPeer peer) async {
    setState(() => _fileError = null);
    final window = widget.controller.windowService;
    await window.setModalOpen(true);
    try {
      final List<String> paths;
      if (window.hasDesktopChannel) {
        paths = await window.pickFilesNative();
      } else {
        final result = await FilePicker.platform.pickFiles(allowMultiple: true);
        paths = result?.paths.whereType<String>().toList() ?? const [];
      }
      await _lan.send(peer, paths);
    } catch (e) {
      if (mounted) setState(() => _fileError = l10n.filePickerFailed(e));
    } finally {
      await window.setModalOpen(false);
    }
  }

  Future<void> _drop(LanPeer peer, PerformDropEvent event) async {
    if (_hoveredNode != peer.nodeId ||
        event.acceptedOperation != DropOperation.copy) {
      return;
    }
    setState(() {
      _hoveredNode = null;
      _fileError = null;
    });
    try {
      final paths = await Future.wait(event.session.items.map(droppedFilePath));
      if (!mounted) return;
      if (paths.isEmpty ||
          paths.contains(null) ||
          !_lan.peers.any((p) => p.nodeId == peer.nodeId)) {
        setState(() => _fileError = l10n.nearbyDropFailed);
        return;
      }
      await _lan.send(peer, paths.cast<String>());
    } catch (_) {
      if (mounted) setState(() => _fileError = l10n.nearbyDropFailed);
    }
  }

  Widget _peerRow(LanPeer peer) {
    final window = widget.controller.windowService;
    final waiting = _lan.waitingForPeer(peer);
    final hovered = _hoveredNode == peer.nodeId;
    final name = _lan.displayName(peer);
    final row = _Row(
      icon: hovered ? Icons.file_upload_outlined : Icons.devices_other_outlined,
      title: hovered ? l10n.nearbyDropTo(name) : name,
      subtitle: waiting ? l10n.lanWaitingFor(name) : null,
      trailing: TextButton(
        onPressed: waiting ? null : () => unawaited(_send(peer)),
        child: Text(
          l10n.nearbySendFiles,
          style: TextStyle(
            color: waiting ? MacPalette.textTertiary : MacPalette.accent,
          ),
        ),
      ),
    );
    if (window.isMobile) return row;
    void clearHover() {
      if (mounted && _hoveredNode == peer.nodeId) {
        setState(() => _hoveredNode = null);
      }
    }

    return DropRegion(
      key: ValueKey(peer.nodeId),
      formats: const [Formats.fileUri],
      hitTestBehavior: HitTestBehavior.opaque,
      onDropOver: (event) {
        final session = event.session;
        // Returning none delegates to the drawer, which could upload the file.
        if (window.modalOpen ||
            _lan.waitingForPeer(peer) ||
            !session.allowedOperations.contains(DropOperation.copy) ||
            session.items.isEmpty ||
            !session.items.every((i) => i.canProvide(Formats.fileUri))) {
          clearHover();
          return DropOperation.forbidden;
        }
        if (_hoveredNode != peer.nodeId) {
          setState(() => _hoveredNode = peer.nodeId);
        }
        return DropOperation.copy;
      },
      onDropLeave: (_) => clearHover(),
      onDropEnded: (_) => clearHover(),
      onPerformDrop: (event) => _drop(peer, event),
      child: DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: DrawerStyle.panelRadius,
          color: hovered ? MacPalette.accent.withValues(alpha: 0.15) : null,
          border: hovered ? Border.all(color: MacPalette.accent) : null,
        ),
        child: row,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AdaptivePage(
      title: l10n.nearby,
      desktopHeader: TeamPageHeader(
        controller: widget.controller,
        title: l10n.nearby,
        onBack: widget.onBack,
      ),
      body: ListenableBuilder(
        listenable: _lan,
        builder: (context, _) => _body(context),
      ),
    );
  }

  Widget _body(BuildContext context) {
    final lan = _lan;
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
      children: [
        Text(
          widget.controller.windowService.isMobile
              ? l10n.nearbyHint
              : l10n.nearbyDropHint,
          style: TextStyle(
            fontSize: 12,
            height: 1.4,
            color: MacPalette.textSecondary,
          ),
        ),
        const SizedBox(height: 16),
        _Label(l10n.nearbyVisibility),
        MacSegmentedControl<LanVisibility>(
          items: [
            (LanVisibility.off, l10n.lanVisibilityOff),
            (LanVisibility.tenMinutes, l10n.lanVisibilityTenMinutes),
            (LanVisibility.everyone, l10n.lanVisibilityEveryone),
          ],
          selected: lan.visibility,
          onChanged: (value) => unawaited(lan.setVisibility(value)),
        ),
        if (lan.offers.isNotEmpty) ...[
          const SizedBox(height: 20),
          _Label(l10n.nearbyOffers),
          GroupPanel(
            child: Column(
              children: [
                for (final offer in lan.offers)
                  _Row(
                    icon: Icons.download_outlined,
                    title: offer.senderName,
                    subtitle:
                        '${offer.files.map((f) => f.name).take(3).join('、')}'
                        ' · ${l10n.lanOfferFiles(offer.files.length, formatBytes(offer.totalSize))}',
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        TextButton(
                          onPressed: () => unawaited(lan.decline(offer)),
                          child: Text(
                            l10n.decline,
                            style: TextStyle(color: MacPalette.textSecondary),
                          ),
                        ),
                        TextButton(
                          onPressed: () => unawaited(lan.accept(offer)),
                          child: Text(
                            l10n.accept,
                            style: TextStyle(color: MacPalette.accent),
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        ],
        const SizedBox(height: 20),
        _Label(l10n.nearbyDevices),
        GroupPanel(
          child: !lan.available
              ? _Row(icon: Icons.info_outline, title: l10n.nearbyNotSupported)
              : lan.peers.isEmpty
              ? _Row(icon: Icons.wifi_tethering, title: l10n.nearbySearching)
              : Column(
                  children: [for (final peer in lan.peers) _peerRow(peer)],
                ),
        ),
        if ((_fileError ?? lan.sendStatus) case final status?)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              status,
              style: TextStyle(fontSize: 12, color: MacPalette.textSecondary),
            ),
          ),
        if (lan.progress.isNotEmpty || lan.received.isNotEmpty) ...[
          const SizedBox(height: 20),
          _Label(l10n.nearbyReceived),
          GroupPanel(
            child: Column(
              children: [
                for (final value in lan.progress.values)
                  Padding(
                    padding: const EdgeInsets.all(12),
                    child: LinearProgressIndicator(
                      value: value,
                      color: MacPalette.accent,
                    ),
                  ),
                for (final file in lan.received)
                  _Row(
                    icon: Icons.insert_drive_file_outlined,
                    title: file.name,
                    subtitle: file.path,
                    onTap: () => unawaited(
                      widget.controller.windowService.isMobile
                          ? widget.controller.windowService.openFileNative(
                              file.path,
                            )
                          : widget.controller.windowService.revealInFinder(
                              file.path,
                            ),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ],
    );
  }
}

class _Label extends StatelessWidget {
  final String text;
  const _Label(this.text);

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(left: 4, bottom: 6),
    child: Text(
      text,
      style: TextStyle(
        fontSize: 12,
        fontWeight: FontWeight.w600,
        color: MacPalette.textSecondary,
      ),
    ),
  );
}

class _Row extends StatelessWidget {
  final IconData icon;
  final String title;
  final String? subtitle;
  final Widget? trailing;
  final VoidCallback? onTap;

  const _Row({
    required this.icon,
    required this.title,
    this.subtitle,
    this.trailing,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        child: Row(
          children: [
            Icon(icon, size: 18, color: MacPalette.textSecondary),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13,
                      color: MacPalette.textPrimary,
                    ),
                  ),
                  if (subtitle case final subtitle?)
                    Text(
                      subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11,
                        color: MacPalette.textTertiary,
                      ),
                    ),
                ],
              ),
            ),
            ?trailing,
          ],
        ),
      ),
    );
  }
}
