import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../l10n/l10n.dart';
import '../models/models.dart';
import '../state/drawer_controller.dart';
import 'theme.dart';

String _spaced(String code) =>
    code.length == 6 ? '${code.substring(0, 3)} ${code.substring(3)}' : code;

/// New device: shows a QR code and the 6-digit code until a signed-in device
/// approves it. Returns `true` once signed in.
Future<bool?> showPairingSignInDialog(
  BuildContext context,
  DropDrawerController controller,
  String serverUrl,
) => showDialog<bool>(
  context: context,
  builder: (_) =>
      _PairingSignInDialog(controller: controller, serverUrl: serverUrl),
);

class _PairingSignInDialog extends StatefulWidget {
  const _PairingSignInDialog({
    required this.controller,
    required this.serverUrl,
  });

  final DropDrawerController controller;
  final String serverUrl;

  @override
  State<_PairingSignInDialog> createState() => _PairingSignInDialogState();
}

class _PairingSignInDialogState extends State<_PairingSignInDialog> {
  static const _pollEvery = Duration(seconds: 2);

  PairStart? _start;
  DateTime? _expires;
  String? _error;
  Timer? _timer;
  bool _polling = false;

  @override
  void initState() {
    super.initState();
    _open();
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _open() async {
    try {
      final start = await widget.controller.startPairingSignIn(
        widget.serverUrl,
      );
      if (!mounted) return;
      setState(() {
        _start = start;
        _expires = DateTime.now().add(Duration(seconds: start.expiresIn));
        _error = null;
      });
      _timer?.cancel();
      _timer = Timer.periodic(_pollEvery, (_) => _tick());
    } catch (e) {
      if (mounted) setState(() => _error = l10n.pairFailed(e));
    }
  }

  Future<void> _tick() async {
    final start = _start;
    if (start == null || _polling) return;
    if (_expires != null && DateTime.now().isAfter(_expires!)) {
      _timer?.cancel();
      await _open();
      return;
    }
    _polling = true;
    try {
      if (await widget.controller.pollPairingSignIn(start) && mounted) {
        _timer?.cancel();
        Navigator.of(context).pop(true);
        return;
      }
      if (mounted) setState(() {});
    } on PairingExpiredException {
      _timer?.cancel();
      await _open();
    } catch (_) {
      // Network hiccups: keep polling until the request expires.
    } finally {
      _polling = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final start = _start;
    final left = _expires?.difference(DateTime.now()).inSeconds ?? 0;
    return AlertDialog(
      title: Text(l10n.pairSignInWithAnotherDevice),
      content: SizedBox(
        width: 280,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              l10n.pairScanWithSignedInDevice,
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 12, color: MacPalette.textSecondary),
            ),
            const SizedBox(height: 14),
            if (_error != null)
              Text(
                _error!,
                style: TextStyle(color: MacPalette.red, fontSize: 12),
              )
            else if (start == null)
              const Padding(
                padding: EdgeInsets.all(40),
                child: CircularProgressIndicator(),
              )
            else ...[
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: QrImageView(
                  data: start.link(widget.serverUrl),
                  size: 190,
                  semanticsLabel: l10n.pairSignInWithAnotherDevice,
                ),
              ),
              const SizedBox(height: 12),
              SelectableText(
                _spaced(start.code),
                style: TextStyle(
                  fontSize: 26,
                  fontWeight: FontWeight.w600,
                  letterSpacing: 2,
                  color: MacPalette.textPrimary,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
              const SizedBox(height: 6),
              Text(
                '${l10n.pairWaiting} · ${l10n.pairExpiresIn(left < 0 ? 0 : left)}',
                style: TextStyle(fontSize: 11, color: MacPalette.textSecondary),
              ),
              // The approving device shows the same code before it hands
              // over the encryption key.
              if (widget.controller.ownPairingFingerprint case final code?) ...[
                const SizedBox(height: 8),
                Text(
                  l10n.e2eePairFingerprint(code),
                  style: TextStyle(fontSize: 12, color: MacPalette.textSecondary),
                ),
              ],
            ],
          ],
        ),
      ),
      actions: [
        if (_error != null)
          TextButton(onPressed: _open, child: Text(l10n.retry)),
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: Text(l10n.cancel),
        ),
      ],
    );
  }
}

/// Signed-in device: enter the new device's code (or pass a scanned link),
/// see which device it is, then allow it.
Future<bool?> showApprovePairingDialog(
  BuildContext context,
  DropDrawerController controller, {
  PairTarget? scanned,
}) => showDialog<bool>(
  context: context,
  builder: (_) =>
      _ApprovePairingDialog(controller: controller, scanned: scanned),
);

class _ApprovePairingDialog extends StatefulWidget {
  const _ApprovePairingDialog({required this.controller, this.scanned});

  final DropDrawerController controller;
  final PairTarget? scanned;

  @override
  State<_ApprovePairingDialog> createState() => _ApprovePairingDialogState();
}

class _ApprovePairingDialogState extends State<_ApprovePairingDialog> {
  final _code = TextEditingController();
  PairTarget? _target;
  PairInfo? _info;
  String? _error;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    if (widget.scanned != null) _lookUp(widget.scanned!);
  }

  @override
  void dispose() {
    _code.dispose();
    super.dispose();
  }

  Future<void> _lookUp(PairTarget target) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final info = await widget.controller.inspectPairing(target);
      if (!mounted) return;
      setState(() {
        _target = target;
        _info = info;
      });
    } on PairingExpiredException {
      if (mounted) setState(() => _error = l10n.pairCodeNotFound);
    } catch (e) {
      if (mounted) {
        setState(
          () => _error = e.toString().contains('HTTP 429')
              ? l10n.pairTooManyAttempts
              : l10n.pairCodeNotFound,
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _allow() async {
    final target = _target;
    if (target == null) return;
    setState(() => _busy = true);
    try {
      await widget.controller.approvePairing(target, e2eePublicKey: _info?.e2eePublicKey);
      widget.controller.setBanner(l10n.pairApproved);
      if (mounted) Navigator.of(context).pop(true);
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = e is PairingExpiredException
              ? l10n.pairCodeNotFound
              : l10n.pairFailed(e);
          _info = null;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final info = _info;
    final note = TextStyle(fontSize: 12, color: MacPalette.textSecondary);
    return AlertDialog(
      title: Text(l10n.pairApproveTitle),
      content: SizedBox(
        width: 300,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (info == null) ...[
              Text(l10n.pairEnterCode, style: note),
              const SizedBox(height: 10),
              TextField(
                controller: _code,
                autofocus: widget.scanned == null,
                keyboardType: TextInputType.number,
                inputFormatters: [
                  FilteringTextInputFormatter.digitsOnly,
                  LengthLimitingTextInputFormatter(6),
                ],
                style: const TextStyle(fontSize: 22, letterSpacing: 4),
                onSubmitted: (_) => _lookUp(PairTarget.code(_code.text)),
              ),
            ] else ...[
              Text(
                l10n.pairAllowDevice(info.deviceName),
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                  color: MacPalette.textPrimary,
                ),
              ),
              const SizedBox(height: 4),
              Text(info.platform, style: note),
              const SizedBox(height: 10),
              Text(l10n.pairAllowHint, style: note),
              if (widget.controller.pairingFingerprint(info.e2eePublicKey) case final code?) ...[
                const SizedBox(height: 10),
                Text(
                  l10n.e2eePairFingerprint(code),
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: MacPalette.textPrimary),
                ),
                Text(l10n.e2eePairFingerprintHint, style: note),
              ],
            ],
            if (_error != null) ...[
              const SizedBox(height: 8),
              Text(
                _error!,
                style: TextStyle(fontSize: 12, color: MacPalette.red),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: Text(l10n.cancel),
        ),
        if (info == null)
          TextButton(
            onPressed: _busy
                ? null
                : () => _lookUp(PairTarget.code(_code.text)),
            child: Text(l10n.pairContinue),
          )
        else
          TextButton(
            onPressed: _busy ? null : _allow,
            child: Text(l10n.pairAllow),
          ),
      ],
    );
  }
}
