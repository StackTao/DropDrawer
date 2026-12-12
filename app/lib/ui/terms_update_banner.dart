import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
import '../state/drawer_controller.dart';
import 'theme.dart';

/// Shown when the server's terms changed after this account accepted them.
/// It stays until the user agrees; reading the terms opens them in the browser.
class TermsUpdateBanner extends StatelessWidget {
  const TermsUpdateBanner({super.key, required this.controller, required this.mobile});

  final DropDrawerController controller;
  final bool mobile;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final terms = controller.termsToAccept;
        if (terms == null) return const SizedBox.shrink();
        final tint = MacPalette.accent;
        final linkStyle = TextButton.styleFrom(
          padding: EdgeInsets.symmetric(horizontal: mobile ? 10 : 6),
          minimumSize: Size(0, mobile ? 36 : 26),
          textStyle: TextStyle(fontSize: mobile ? 14 : 11.5, fontWeight: FontWeight.w600),
        );
        return Semantics(
          container: true,
          label: l10n.termsUpdated,
          child: Container(
            margin: mobile ? const EdgeInsets.fromLTRB(14, 0, 14, 8) : const EdgeInsets.fromLTRB(12, 0, 12, 6),
            padding: EdgeInsets.fromLTRB(12, mobile ? 10 : 7, 4, mobile ? 6 : 4),
            decoration: BoxDecoration(
              color: tint.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(mobile ? 12 : 9),
              border: Border.all(color: tint.withValues(alpha: 0.35), width: DrawerStyle.stroke(context)),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 1),
                  child: Icon(CupertinoIcons.doc_text, size: mobile ? 18 : 14, color: tint),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        l10n.termsUpdated,
                        style: TextStyle(
                          fontSize: mobile ? 14 : 11.5,
                          fontWeight: FontWeight.w600,
                          color: MacPalette.textPrimary,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        l10n.termsUpdatedBody,
                        style: TextStyle(fontSize: mobile ? 13 : 11, color: MacPalette.textSecondary),
                      ),
                      Wrap(
                        spacing: 4,
                        children: [
                          TextButton(
                            style: linkStyle,
                            onPressed: () => controller.windowService
                                .openExternalUrl(terms.resolve(controller.serverUrl)),
                            child: Text(l10n.termsView),
                          ),
                          TextButton(
                            style: linkStyle,
                            onPressed: controller.acceptingTerms ? null : controller.acceptCurrentTerms,
                            child: Text(l10n.termsAgree),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}
