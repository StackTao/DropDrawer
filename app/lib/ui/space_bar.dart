import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
import '../state/drawer_controller.dart';
import 'theme.dart';

/// Which drawer is on screen: the account's own, or a team's. Shown only to
/// accounts in a team; picking one switches the list and where new items go.
class SpaceBar extends StatelessWidget {
  const SpaceBar({
    super.key,
    required this.controller,
    required this.mobile,
    required this.onManage,
  });

  final DropDrawerController controller;
  final bool mobile;
  final VoidCallback onManage;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    if (c.teams.isEmpty) return const SizedBox.shrink();
    final team = c.currentTeam;
    final label = team == null
        ? l10n.personalDrawer
        : l10n.teamDrawerLabel(team.name);
    final size = mobile ? 14.0 : 12.0;
    return Padding(
      padding: EdgeInsets.fromLTRB(mobile ? 12 : 8, 4, mobile ? 12 : 8, 4),
      child: Align(
        alignment: Alignment.centerLeft,
        child: PopupMenuButton<String>(
          tooltip: l10n.teams,
          position: PopupMenuPosition.under,
          onOpened: () => unawaited(c.windowService.setModalOpen(true)),
          onCanceled: () => unawaited(c.windowService.setModalOpen(false)),
          onSelected: (value) {
            unawaited(c.windowService.setModalOpen(false));
            if (value == '#manage') {
              onManage();
            } else {
              unawaited(c.selectSpace(value.isEmpty ? null : value));
            }
          },
          itemBuilder: (_) => [
            _entry('', l10n.personalDrawer, selected: team == null),
            for (final t in c.teams)
              _entry(t.id, t.name, selected: t.id == c.teamId),
            const PopupMenuDivider(),
            PopupMenuItem(value: '#manage', child: Text(l10n.manageTeams)),
          ],
          child: Container(
            padding: EdgeInsets.symmetric(
              horizontal: 10,
              vertical: mobile ? 6 : 4,
            ),
            decoration: BoxDecoration(
              color: team == null
                  ? MacPalette.fill(0.06)
                  : MacPalette.accent.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(999),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  team == null ? CupertinoIcons.tray : CupertinoIcons.person_2,
                  size: size + 1,
                  color: team == null
                      ? MacPalette.textSecondary
                      : MacPalette.accent,
                ),
                const SizedBox(width: 6),
                Flexible(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: size,
                      fontWeight: FontWeight.w500,
                      color: MacPalette.textPrimary,
                    ),
                  ),
                ),
                const SizedBox(width: 4),
                Icon(
                  CupertinoIcons.chevron_down,
                  size: size - 2,
                  color: MacPalette.textSecondary,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  PopupMenuItem<String> _entry(
    String value,
    String label, {
    required bool selected,
  }) => PopupMenuItem(
    value: value,
    child: Row(
      children: [
        SizedBox(
          width: 20,
          child: selected
              ? const Icon(CupertinoIcons.checkmark, size: 14)
              : null,
        ),
        Expanded(
          child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
        ),
      ],
    ),
  );
}
