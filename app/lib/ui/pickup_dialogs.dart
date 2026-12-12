import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../l10n/l10n.dart';
import '../state/drawer_controller.dart';
import 'theme.dart';

/// Creates a one-time pickup code for a share and shows it.
Future<void> showPickupCodeDialog(
  BuildContext context,
  DropDrawerController c,
  String shareCode,
) async {
  final String code;
  final int seconds;
  try {
    (code, seconds) = await c.createPickupCode(shareCode);
  } catch (e) {
    c.setBanner(l10n.pickupFailed(e));
    return;
  }
  if (!context.mounted) return;
  final pickupUrl = '${c.serverUrl.replaceFirst(RegExp(r'/+$'), '')}/p';
  await showDialog<void>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(l10n.pickupCode),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          SelectableText(
            '${code.substring(0, 3)} ${code.substring(3)}',
            style: TextStyle(
              fontSize: 34,
              fontWeight: FontWeight.w600,
              letterSpacing: 3,
              color: MacPalette.textPrimary,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
          const SizedBox(height: 10),
          Text(
            l10n.pickupCodeHint(seconds ~/ 60, pickupUrl),
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 12, color: MacPalette.textSecondary),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () {
            Clipboard.setData(ClipboardData(text: code));
            c.setBanner(l10n.pickupCodeCopied);
            Navigator.of(context).pop();
          },
          child: Text(l10n.copy),
        ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(l10n.done),
        ),
      ],
    ),
  );
}

/// Asks for a pickup code and opens the share it leads to.
Future<void> showEnterPickupCodeDialog(
  BuildContext context,
  DropDrawerController c,
) => showDialog<void>(
  context: context,
  builder: (_) => _EnterPickupCode(controller: c),
);

class _EnterPickupCode extends StatefulWidget {
  const _EnterPickupCode({required this.controller});

  final DropDrawerController controller;

  @override
  State<_EnterPickupCode> createState() => _EnterPickupCodeState();
}

class _EnterPickupCodeState extends State<_EnterPickupCode> {
  final _code = TextEditingController();
  String? _error;
  bool _busy = false;

  @override
  void dispose() {
    _code.dispose();
    super.dispose();
  }

  Future<void> _open() async {
    if (_code.text.length != 6 || _busy) return;
    setState(() => _busy = true);
    final error = await widget.controller.openPickupCode(_code.text);
    if (!mounted) return;
    if (error == null) {
      Navigator.of(context).pop();
    } else {
      setState(() {
        _busy = false;
        _error = error;
      });
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(l10n.enterPickupCode),
    content: SizedBox(
      width: 280,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextField(
            controller: _code,
            autofocus: true,
            keyboardType: TextInputType.number,
            inputFormatters: [
              FilteringTextInputFormatter.digitsOnly,
              LengthLimitingTextInputFormatter(6),
            ],
            style: const TextStyle(fontSize: 22, letterSpacing: 4),
            onSubmitted: (_) => _open(),
          ),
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
        onPressed: () => Navigator.of(context).pop(),
        child: Text(l10n.cancel),
      ),
      TextButton(onPressed: _busy ? null : _open, child: Text(l10n.open)),
    ],
  );
}
