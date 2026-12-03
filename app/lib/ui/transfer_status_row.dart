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
    final style = DefaultTextStyle.of(
      context,
    ).style.copyWith(fontSize: fontSize);
    final label = Text(
      channel,
      style: style.copyWith(color: MacPalette.textSecondary),
    );
    final text = progress.progressText;
    return LayoutBuilder(
      builder: (context, bounds) {
        return Row(
          children: [
            Expanded(
              child: text == null
                  ? label
                  : _withProgress(label, channel, text, style),
            ),
            const SizedBox(width: 6),
            ConstrainedBox(
              constraints: BoxConstraints(maxWidth: bounds.maxWidth * 0.5),
              child: CupertinoButton(
                padding: const EdgeInsets.symmetric(horizontal: 4),
                minimumSize: const Size(0, 24),
                onPressed: onCancel,
                child: Text(
                  onCancel == null ? l10n.canceling : cancel,
                  style: TextStyle(fontSize: fontSize, color: MacPalette.red),
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _withProgress(
    Widget label,
    String channel,
    String text,
    TextStyle style,
  ) {
    final value = Text(
      text,
      textAlign: TextAlign.end,
      style: style.copyWith(color: MacPalette.textPrimary),
    );
    return LayoutBuilder(
      builder: (context, bounds) {
        // Reserve the same space when the speed changes or briefly drops to zero.
        const speed = '100% · 1024.0 MB/s';
        final sample = TextPainter(
          text: TextSpan(text: '$channel $speed', style: style),
          textDirection: Directionality.of(context),
          textScaler: MediaQuery.textScalerOf(context),
        )..layout();
        try {
          if (bounds.maxWidth >= sample.width + 8) {
            return Row(
              children: [
                Expanded(child: label),
                const SizedBox(width: 8),
                ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: bounds.maxWidth - 8),
                  child: value,
                ),
              ],
            );
          }
          sample
            ..text = TextSpan(text: speed, style: style)
            ..layout(maxWidth: bounds.maxWidth);
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              label,
              ConstrainedBox(
                constraints: BoxConstraints(minHeight: sample.height),
                child: value,
              ),
            ],
          );
        } finally {
          sample.dispose();
        }
      },
    );
  }
}
