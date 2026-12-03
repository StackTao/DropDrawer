import 'package:flutter/cupertino.dart';

import '../l10n/l10n.dart';
import '../models/models.dart';
import 'theme.dart';

/// Let long progress messages wrap without squeezing the cancel action.
class TransferStatusRow extends StatelessWidget {
  const TransferStatusRow({
    super.key,
    required this.progress,
    required this.onCancel,
    required this.fontSize,
  });

  final TransferProgress progress;
  final VoidCallback? onCancel;
  final double fontSize;

  @override
  Widget build(BuildContext context) {
    final channel = switch (progress.channel) {
      'preparing' => l10n.preparingDownload,
      'upload' => progress.uploadLabel,
      'p2p_connecting' => l10n.connectingOverP2p,
      'p2p_replica' => l10n.p2pLanCopy,
      'p2p_direct' => l10n.p2pDirectConnection,
      'p2p_relay' => l10n.p2pEncryptedRelay,
      _ => l10n.cloudDownload,
    };
    final cancel = progress.channel == 'upload'
        ? l10n.cancelUpload
        : l10n.cancelDownload;
    return SizedBox(
      width: double.infinity,
      child: Wrap(
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 8,
        runSpacing: 4,
        children: [
          Text(
            channel,
            style: TextStyle(
              fontSize: fontSize,
              color: MacPalette.textSecondary,
            ),
          ),
          if (progress.progressText case final text?)
            Text(
              text,
              style: TextStyle(
                fontSize: fontSize,
                color: MacPalette.textPrimary,
              ),
            ),
          CupertinoButton(
            padding: const EdgeInsets.symmetric(horizontal: 4),
            minimumSize: const Size(0, 24),
            onPressed: onCancel,
            child: Text(
              onCancel == null ? l10n.canceling : cancel,
              style: TextStyle(fontSize: fontSize, color: MacPalette.red),
            ),
          ),
        ],
      ),
    );
  }
}
