import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
import '../state/drawer_controller.dart';
import 'theme.dart';

/// "All devices", or the chosen device names.
String sendTargetLabel(DropDrawerController c) {
  final names = c.sendTargetNames;
  return names.isEmpty ? l10n.allDevices : names.join(', ');
}

/// Picks which devices new items go to. Empty selection means every device.
Future<void> showSendTargetPicker(
  BuildContext context,
  DropDrawerController c,
) => showDialog<void>(
  context: context,
  builder: (_) => _SendTargetDialog(controller: c),
);

class _SendTargetDialog extends StatefulWidget {
  const _SendTargetDialog({required this.controller});

  final DropDrawerController controller;

  @override
  State<_SendTargetDialog> createState() => _SendTargetDialogState();
}

class _SendTargetDialogState extends State<_SendTargetDialog> {
  late final Set<String> _chosen = widget.controller.activeSendTargets.toSet();

  @override
  Widget build(BuildContext context) {
    final devices = widget.controller.sendableDevices;
    return AlertDialog(
      title: Text(l10n.sendToDevicesTitle),
      content: SizedBox(
        width: 320,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              l10n.sendToDevicesHint,
              style: TextStyle(fontSize: 12, color: MacPalette.textSecondary),
            ),
            const SizedBox(height: 8),
            CheckboxListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              value: _chosen.isEmpty,
              title: Text(l10n.allDevices),
              onChanged: (_) => setState(_chosen.clear),
            ),
            if (devices.isEmpty)
              Text(
                l10n.noOtherDevices,
                style: TextStyle(fontSize: 12, color: MacPalette.textTertiary),
              )
            else
              for (final d in devices)
                CheckboxListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  value: _chosen.contains(d.id),
                  title: Text(
                    d.name.replaceFirst(RegExp(r'\.local$'), ''),
                    overflow: TextOverflow.ellipsis,
                  ),
                  subtitle: Text(d.online ? l10n.online : l10n.offline),
                  onChanged: (on) => setState(
                    () => on == true ? _chosen.add(d.id) : _chosen.remove(d.id),
                  ),
                ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(l10n.cancel),
        ),
        TextButton(
          onPressed: () {
            widget.controller.setSendTargets(_chosen);
            Navigator.of(context).pop();
          },
          child: Text(l10n.done),
        ),
      ],
    );
  }
}

/// Reminds that new items go only to some devices, with a way back to all.
class SendTargetBar extends StatelessWidget {
  const SendTargetBar({
    super.key,
    required this.controller,
    required this.mobile,
  });

  final DropDrawerController controller;
  final bool mobile;

  @override
  Widget build(BuildContext context) {
    if (controller.activeSendTargets.isEmpty) return const SizedBox.shrink();
    final size = mobile ? 14.0 : 12.0;
    return Padding(
      padding: EdgeInsets.fromLTRB(mobile ? 16 : 12, 6, mobile ? 8 : 6, 6),
      child: Row(
        children: [
          Icon(CupertinoIcons.scope, size: size + 2, color: MacPalette.accent),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              l10n.sendingOnlyTo(sendTargetLabel(controller)),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: size, color: MacPalette.textPrimary),
            ),
          ),
          TextButton(
            onPressed: () => showSendTargetPicker(context, controller),
            child: Text(l10n.change, style: TextStyle(fontSize: size)),
          ),
          IconButton(
            tooltip: l10n.sendToAllDevices,
            iconSize: size + 4,
            onPressed: () => controller.setSendTargets({}),
            icon: const Icon(CupertinoIcons.xmark_circle_fill),
          ),
        ],
      ),
    );
  }
}
