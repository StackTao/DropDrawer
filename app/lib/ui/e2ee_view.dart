import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../l10n/l10n.dart';
import '../models/models.dart';
import '../state/drawer_controller.dart';
import 'phone_page.dart';
import 'teams_view.dart';
import 'theme.dart';

/// End-to-end encryption for the account (docs/E2EE.md): turn it on and keep
/// the recovery code, get the key onto this device, hand it to others.
class E2eeView extends StatefulWidget {
  const E2eeView({super.key, required this.controller, required this.onBack});

  final DropDrawerController controller;
  final VoidCallback onBack;

  @override
  State<E2eeView> createState() => _E2eeViewState();
}

class _E2eeViewState extends State<E2eeView> {
  bool _busy = false;

  DropDrawerController get c => widget.controller;

  @override
  void initState() {
    super.initState();
    c.addListener(_changed);
    unawaited(c.refreshE2ee());
  }

  @override
  void dispose() {
    c.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await action();
    } catch (e) {
      c.setBanner(l10n.e2eeFailed(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<bool> _confirm(String title, String body, String action) async {
    await c.windowService.setModalOpen(true);
    try {
      if (!mounted) return false;
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(title),
          content: Text(body),
          actions: [
            TextButton(onPressed: () => Navigator.of(ctx).pop(false), child: Text(l10n.cancel)),
            TextButton(onPressed: () => Navigator.of(ctx).pop(true), child: Text(action)),
          ],
        ),
      );
      return ok ?? false;
    } finally {
      await c.windowService.setModalOpen(false);
    }
  }

  Future<void> _turnOn() async {
    if (!await _confirm(l10n.e2eeTurnOn, l10n.e2eeTurnOnConfirm, l10n.e2eeTurnOn)) return;
    await _run(() async {
      final code = await c.enableE2ee();
      if (mounted) await _showRecoveryCode(code);
    });
  }

  Future<void> _showRecoveryCode(String code) async {
    await c.windowService.setModalOpen(true);
    try {
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (ctx) => AlertDialog(
          title: Text(l10n.e2eeRecoveryCodeTitle),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(l10n.e2eeRecoveryCodeBody),
              const SizedBox(height: 12),
              SelectableText(code, style: const TextStyle(fontFamily: 'Menlo', fontSize: 14, height: 1.5)),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => unawaited(Clipboard.setData(ClipboardData(text: code))),
              child: Text(l10n.copy),
            ),
            TextButton(onPressed: () => Navigator.of(ctx).pop(), child: Text(l10n.e2eeRecoveryCodeSaved)),
          ],
        ),
      );
    } finally {
      await c.windowService.setModalOpen(false);
    }
  }

  Future<void> _enterRecoveryCode() async {
    final code = await promptTeamText(
      context,
      c,
      title: l10n.e2eeEnterRecovery,
      hint: l10n.e2eeRecoveryHint,
      action: l10n.e2eeEnterRecovery,
    );
    if (code == null) return;
    await _run(() async {
      try {
        await c.recoverE2ee(code);
      } on FormatException {
        c.setBanner(l10n.e2eeRecoveryWrong);
        return;
      }
      c.setBanner(l10n.e2eeUnlocked);
    });
  }

  Future<void> _approve(E2eeDeviceKey device) async {
    final body = '${l10n.e2eeApproveConfirm}\n\n${c.e2ee.fingerprint(device.publicKey)}';
    if (!await _confirm('${l10n.e2eeApprove} ${device.deviceName}', body, l10n.e2eeApprove)) return;
    await _run(() async {
      await c.approveE2eeDevice(device);
      c.setBanner(l10n.e2eeApproved(device.deviceName));
    });
  }

  /// Asks which devices keep the key; null when cancelled, otherwise the
  /// devices to leave out.
  Future<Set<String>?> _pickDevicesToRemove() async {
    final others = c.e2ee.state.devices.where((d) => !d.waiting && d.deviceId != c.deviceId).toList();
    final removed = <String>{};
    await c.windowService.setModalOpen(true);
    try {
      if (!mounted) return null;
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setLocal) => AlertDialog(
            title: Text(l10n.e2eeRotate),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(l10n.e2eeRotateBody),
                  const SizedBox(height: 12),
                  Text(l10n.e2eeRotateKeep),
                  CheckboxListTile(
                    value: true,
                    onChanged: null,
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    title: Text(l10n.e2eeThisDevice(_ownName())),
                  ),
                  for (final d in others)
                    CheckboxListTile(
                      value: !removed.contains(d.deviceId),
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      title: Text(d.deviceName),
                      onChanged: (keep) => setLocal(() {
                        if (keep == true) {
                          removed.remove(d.deviceId);
                        } else {
                          removed.add(d.deviceId);
                        }
                      }),
                    ),
                ],
              ),
            ),
            actions: [
              TextButton(onPressed: () => Navigator.of(ctx).pop(false), child: Text(l10n.cancel)),
              TextButton(onPressed: () => Navigator.of(ctx).pop(true), child: Text(l10n.e2eeRotate)),
            ],
          ),
        ),
      );
      return ok == true ? removed : null;
    } finally {
      await c.windowService.setModalOpen(false);
    }
  }

  String _ownName() =>
      c.e2ee.state.devices.where((d) => d.deviceId == c.deviceId).firstOrNull?.deviceName ?? c.deviceName;

  Future<void> _rotate() async {
    final removed = await _pickDevicesToRemove();
    if (removed == null) return;
    await _run(() async {
      final code = await c.rotateE2ee(removed);
      c.setBanner(l10n.e2eeRotateDone);
      if (mounted) await _showRecoveryCode(code);
    });
  }

  String _statusText(E2eeStatus status) => switch (status) {
    E2eeStatus.unavailable => l10n.e2eeUnavailable,
    E2eeStatus.off => l10n.e2eeOff,
    E2eeStatus.locked => l10n.e2eeLocked,
    E2eeStatus.ready => l10n.e2eeOn,
  };

  Widget _note(String text) => Padding(
    padding: const EdgeInsets.fromLTRB(4, 6, 4, 0),
    child: Text(text, style: TextStyle(fontSize: 11, color: MacPalette.textTertiary)),
  );

  @override
  Widget build(BuildContext context) {
    final status = c.e2ee.status;
    final waiting = status == E2eeStatus.ready ? c.e2ee.waitingDevices(c.deviceId) : const <E2eeDeviceKey>[];
    return AdaptivePage(
      title: l10n.e2eeTitle,
      desktopHeader: TeamPageHeader(controller: c, title: l10n.e2eeTitle, onBack: widget.onBack),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(14, 10, 14, 14),
        children: [
          TeamGroup(
            children: [
              TeamRow(
                title: l10n.e2eeTitle,
                subtitle: _statusText(status),
                trailing: _busy ? const CupertinoActivityIndicator(radius: 8) : null,
              ),
              if (status == E2eeStatus.off)
                TeamRow(title: l10n.e2eeTurnOn, action: true, onTap: _busy ? null : () => unawaited(_turnOn())),
              if (status == E2eeStatus.ready)
                TeamRow(title: l10n.e2eeRotate, action: true, onTap: _busy ? null : () => unawaited(_rotate())),
              if (status == E2eeStatus.locked)
                TeamRow(
                  title: l10n.e2eeEnterRecovery,
                  action: true,
                  onTap: _busy ? null : () => unawaited(_enterRecoveryCode()),
                ),
            ],
          ),
          _note(status == E2eeStatus.locked ? l10n.e2eeLockedHint : l10n.e2eeIntro),
          if (waiting.isNotEmpty) ...[
            const SizedBox(height: 14),
            TeamGroup(
              header: l10n.e2eeWaitingDevices,
              children: [
                for (final d in waiting)
                  TeamRow(
                    title: d.deviceName,
                    trailing: TextButton(
                      onPressed: _busy ? null : () => unawaited(_approve(d)),
                      child: Text(l10n.e2eeApprove),
                    ),
                  ),
              ],
            ),
          ],
          if (status != E2eeStatus.unavailable) ...[
            const SizedBox(height: 10),
            _note(l10n.e2eeTrustNote),
          ],
        ],
      ),
    );
  }
}
