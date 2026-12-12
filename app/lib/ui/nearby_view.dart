import 'dart:async';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
import '../models/lan.dart';
import '../models/models.dart';
import '../state/drawer_controller.dart';
import '../state/lan_controller.dart';
import 'phone_page.dart';
import 'theme.dart';

/// Opens the nearby-sharing page (works signed in or not).
Future<void> openNearbyPage(
  BuildContext context,
  DropDrawerController controller,
) {
  return Navigator.of(context).push(
    MaterialPageRoute<void>(builder: (_) => NearbyPage(controller: controller)),
  );
}

/// Send to and receive from devices on the same network, no account needed.
class NearbyPage extends StatefulWidget {
  final DropDrawerController controller;

  const NearbyPage({super.key, required this.controller});

  @override
  State<NearbyPage> createState() => _NearbyPageState();
}

class _NearbyPageState extends State<NearbyPage> {
  LanController get _lan => widget.controller.lan;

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
      widget.controller.setBanner(l10n.filePickerFailed(e));
    } finally {
      await window.setModalOpen(false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: MacPalette.background,
      body: SafeArea(
        child: AdaptivePage(
          title: l10n.nearby,
          desktopHeader: Padding(
            padding: const EdgeInsets.fromLTRB(4, 6, 12, 6),
            child: Row(
              children: [
                IconButton(
                  icon: const Icon(Icons.arrow_back, size: 18),
                  color: MacPalette.textSecondary,
                  onPressed: () => Navigator.of(context).maybePop(),
                ),
                Text(
                  l10n.nearby,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: MacPalette.textPrimary,
                  ),
                ),
              ],
            ),
          ),
          body: ListenableBuilder(
            listenable: _lan,
            builder: (context, _) => _body(context),
          ),
        ),
      ),
    );
  }

  Widget _body(BuildContext context) {
    final lan = _lan;
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
      children: [
        Text(
          l10n.nearbyHint,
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
                  children: [
                    for (final peer in lan.peers)
                      _Row(
                        icon: Icons.devices_other_outlined,
                        title: peer.name.isEmpty
                            ? peer.nodeId.substring(0, 8)
                            : peer.name,
                        subtitle: lan.waitingFor.contains(peer.name)
                            ? l10n.lanWaitingFor(peer.name)
                            : null,
                        trailing: TextButton(
                          onPressed: () => unawaited(_send(peer)),
                          child: Text(
                            l10n.nearbySendFiles,
                            style: TextStyle(color: MacPalette.accent),
                          ),
                        ),
                      ),
                  ],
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
