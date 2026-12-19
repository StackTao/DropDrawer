import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
import '../models/teams.dart';
import '../state/drawer_controller.dart';
import 'phone_page.dart';
import 'team_detail_view.dart';
import 'theme.dart';

/// Team drawers: the account's teams, creating one and joining by invite.
/// Opening a team shows [TeamDetailView] in place.
class TeamsView extends StatefulWidget {
  const TeamsView({super.key, required this.controller, required this.onBack});

  final DropDrawerController controller;
  final VoidCallback onBack;

  @override
  State<TeamsView> createState() => _TeamsViewState();
}

class _TeamsViewState extends State<TeamsView> {
  String? _openTeamId;

  DropDrawerController get c => widget.controller;

  @override
  void initState() {
    super.initState();
    unawaited(c.refreshTeams());
  }

  @override
  Widget build(BuildContext context) {
    final open = c.teams.where((t) => t.id == _openTeamId).firstOrNull;
    if (open != null) {
      return TeamDetailView(
        controller: c,
        team: open,
        onBack: () => setState(() => _openTeamId = null),
        onOpenDrawer: () {
          unawaited(c.selectSpace(open.id));
          widget.onBack();
        },
      );
    }
    return AdaptivePage(
      title: l10n.teams,
      actions: [
        PageAction(
          icon: CupertinoIcons.add,
          tooltip: l10n.createTeam,
          onPressed: _create,
        ),
      ],
      desktopHeader: TeamPageHeader(
        controller: c,
        title: l10n.teams,
        onBack: widget.onBack,
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(14, 10, 14, 14),
        children: [
          if (c.teams.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Text(
                l10n.noTeamsYet,
                style: TextStyle(fontSize: 12, color: MacPalette.textSecondary),
              ),
            )
          else
            TeamGroup(
              children: [
                for (final team in c.teams)
                  TeamRow(
                    title: team.name,
                    subtitle: l10n.teamSummary(
                      team.memberCount,
                      teamRoleLabel(team.role),
                    ),
                    leading: Icon(
                      team.id == c.teamId
                          ? CupertinoIcons.checkmark_circle_fill
                          : CupertinoIcons.person_2,
                      size: 16,
                      color: team.id == c.teamId
                          ? MacPalette.accent
                          : MacPalette.textSecondary,
                    ),
                    onTap: () => setState(() => _openTeamId = team.id),
                  ),
              ],
            ),
          const SizedBox(height: 12),
          TeamGroup(
            children: [
              TeamRow(title: l10n.createTeam, action: true, onTap: _create),
              TeamRow(title: l10n.joinTeam, action: true, onTap: _join),
            ],
          ),
          const SizedBox(height: 10),
          Text(
            l10n.teamItemsNote,
            style: TextStyle(fontSize: 11, color: MacPalette.textTertiary),
          ),
        ],
      ),
    );
  }

  Future<void> _create() async {
    final name = await promptTeamText(
      context,
      c,
      title: l10n.createTeam,
      hint: l10n.teamName,
      action: l10n.teamCreateAction,
    );
    if (name == null) return;
    final team = await c.createTeam(name);
    if (team != null && mounted) setState(() => _openTeamId = team.id);
  }

  Future<void> _join() async {
    final link = await promptTeamText(
      context,
      c,
      title: l10n.joinTeam,
      hint: l10n.teamInviteHint,
      action: l10n.teamJoinAction,
    );
    if (link == null) return;
    final team = await c.joinTeam(link);
    if (team == null || !mounted) return;
    c.setBanner(l10n.joinedTeam(team.name));
    setState(() => _openTeamId = team.id);
  }
}

/// Asks for one line of text; null when cancelled or left empty.
Future<String?> promptTeamText(
  BuildContext context,
  DropDrawerController c, {
  required String title,
  required String hint,
  required String action,
  String initial = '',
}) async {
  var text = initial;
  await c.windowService.setModalOpen(true);
  try {
    if (!context.mounted) return null;
    final value = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: TextFormField(
          initialValue: initial,
          onChanged: (value) => text = value,
          autofocus: true,
          maxLength: 300,
          decoration: InputDecoration(hintText: hint, counterText: ''),
          onFieldSubmitted: (v) => Navigator.of(ctx).pop(v),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text(l10n.cancel),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(text),
            child: Text(action),
          ),
        ],
      ),
    );
    final trimmed = value?.trim();
    return trimmed == null || trimmed.isEmpty ? null : trimmed;
  } finally {
    await c.windowService.setModalOpen(false);
  }
}

/// The compact desktop header shared by the team pages.
class TeamPageHeader extends StatelessWidget {
  const TeamPageHeader({
    super.key,
    required this.controller,
    required this.title,
    required this.onBack,
    this.trailing,
  });

  final DropDrawerController controller;
  final String title;
  final VoidCallback onBack;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) => Padding(
    padding: controller.windowService.needsMacTrafficLightPadding
        ? const EdgeInsets.fromLTRB(78, 1, 10, 3)
        : const EdgeInsets.fromLTRB(10, 10, 12, 9),
    child: SizedBox(
      height: UiDensity.headerHeight(context),
      child: Row(
        children: [
          MacIconButton(
            icon: CupertinoIcons.chevron_left,
            tooltip: l10n.backToDrawer,
            size: 15,
            onPressed: onBack,
          ),
          const SizedBox(width: 4),
          Expanded(
            child: Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
            ),
          ),
          ?trailing,
        ],
      ),
    ),
  );
}

/// A rounded group of [TeamRow]s.
class TeamGroup extends StatelessWidget {
  const TeamGroup({super.key, this.header, required this.children});

  final String? header;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      if (header != null)
        Padding(
          padding: const EdgeInsets.fromLTRB(4, 0, 4, 6),
          child: Text(
            header!,
            style: TextStyle(fontSize: 11, color: MacPalette.textSecondary),
          ),
        ),
      ClipRRect(
        borderRadius: BorderRadius.circular(10),
        child: ColoredBox(
          color: MacPalette.group(0.06),
          child: Column(
            children: [
              for (var i = 0; i < children.length; i++) ...[
                if (i > 0)
                  Divider(
                    height: DrawerStyle.stroke(context),
                    indent: 12,
                    color: MacPalette.hairline,
                  ),
                children[i],
              ],
            ],
          ),
        ),
      ),
    ],
  );
}

class TeamRow extends StatelessWidget {
  const TeamRow({
    super.key,
    required this.title,
    this.subtitle,
    this.leading,
    this.trailing,
    this.onTap,
    this.action = false,
    this.destructive = false,
  });

  final String title;
  final String? subtitle;
  final Widget? leading;
  final Widget? trailing;
  final VoidCallback? onTap;

  /// A button row: tinted title.
  final bool action;
  final bool destructive;

  @override
  Widget build(BuildContext context) {
    final touch = UiDensity.isTouch(context);
    final color = destructive
        ? MacPalette.red
        : (action ? MacPalette.accent : MacPalette.textPrimary);
    return InkWell(
      onTap: onTap,
      child: ConstrainedBox(
        constraints: BoxConstraints(minHeight: touch ? 46 : 34),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          child: Row(
            children: [
              if (leading != null) ...[leading!, const SizedBox(width: 10)],
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12.5, color: color),
                    ),
                    if (subtitle != null)
                      Text(
                        subtitle!,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11,
                          color: MacPalette.textSecondary,
                        ),
                      ),
                  ],
                ),
              ),
              ?trailing,
              if (trailing == null && onTap != null && !action && !destructive)
                Icon(
                  CupertinoIcons.chevron_right,
                  size: 12,
                  color: MacPalette.textTertiary,
                ),
            ],
          ),
        ),
      ),
    );
  }
}

String teamRoleLabel(TeamRole role) => switch (role) {
  TeamRole.owner => l10n.teamRoleOwner,
  TeamRole.admin => l10n.teamRoleAdmin,
  TeamRole.member => l10n.teamRoleMember,
};

/// What an audit entry's action did, e.g. `item.add`.
String teamAuditLabel(String action) => switch (action) {
  'key.enable' => l10n.teamKeyEnabled,
  'key.approve' => l10n.teamKeyApproved,
  'key.rotate' => l10n.teamKeyRotate,
  'team.create' => l10n.auditTeamCreate,
  'team.rename' => l10n.auditTeamRename,
  'invite.create' => l10n.auditInviteCreate,
  'member.join' => l10n.auditMemberJoin,
  'member.leave' => l10n.auditMemberLeave,
  'member.remove' => l10n.auditMemberRemove,
  'member.role' => l10n.auditMemberRole,
  'item.add' => l10n.auditItemAdd,
  'item.remove' => l10n.auditItemRemove,
  'share.create' => l10n.auditShareCreate,
  'storage.create' => l10n.auditStorageCreate,
  'storage.delete' => l10n.auditStorageDelete,
  'branding.update' => l10n.auditBrandingUpdate,
  'branding.logo' => l10n.auditBrandingLogo,
  _ => l10n.auditOther,
};
