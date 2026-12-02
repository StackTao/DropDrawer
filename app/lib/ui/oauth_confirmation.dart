import 'package:flutter/material.dart';

import '../l10n/l10n.dart';

Future<bool> showOAuthConfirmation(BuildContext context, String code) async {
  return await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      content: SelectableText(l10n.oauthDeviceCode(code)),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context, false), child: Text(l10n.cancel)),
        TextButton(onPressed: () => Navigator.pop(context, true), child: Text(l10n.continueLabel)),
      ],
    ),
  ) ?? false;
}
