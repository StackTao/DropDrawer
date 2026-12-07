import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../l10n/l10n.dart';

Future<bool> showOAuthConfirmation(BuildContext context, String code) async {
  return await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          scrollable: true,
          content: Column(
            children: [Text(l10n.deviceCodePrompt), DeviceCode(code)],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(l10n.cancel),
            ),
            TextButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(l10n.continueLabel),
            ),
          ],
        ),
      ) ??
      false;
}

class DeviceCode extends StatefulWidget {
  const DeviceCode(this.code, {super.key});
  final String code;

  @override
  State<DeviceCode> createState() => _DeviceCodeState();
}

class _DeviceCodeState extends State<DeviceCode> {
  bool? _copied;

  Future<void> _copy() async {
    try {
      await Clipboard.setData(ClipboardData(text: widget.code));
      if (mounted) setState(() => _copied = true);
    } on PlatformException {
      if (mounted) setState(() => _copied = false);
    }
  }

  @override
  Widget build(BuildContext context) => Column(
    children: [
      const SizedBox(height: 12),
      SelectableText(
        widget.code,
        style: Theme.of(
          context,
        ).textTheme.headlineSmall?.copyWith(letterSpacing: 2),
      ),
      TextButton.icon(
        onPressed: _copy,
        icon: Icon(
          _copied == true ? Icons.check : Icons.content_copy,
          size: 18,
        ),
        label: Text(
          _copied == true ? l10n.copiedToClipboard : l10n.copyDeviceCode,
        ),
      ),
      if (_copied == false) Text(l10n.copyDeviceCodeFailed),
    ],
  );
}
