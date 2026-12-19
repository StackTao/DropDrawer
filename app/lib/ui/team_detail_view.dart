import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../l10n/l10n.dart';
import '../models/teams.dart';
import '../state/drawer_controller.dart';
import 'phone_page.dart';
import 'teams_view.dart';
import 'theme.dart';
import 'team_branding_view.dart';

/// One team: open its drawer, members and roles, invites, activity, and
/// renaming, leaving or deleting it. What is offered follows the caller's role;
/// the server checks every action again.
class TeamDetailView extends StatefulWidget {
  const TeamDetailView({
    super.key,
    required this.controller,
    required this.team,
    required this.onBack,
    required this.onOpenDrawer,
  });

  final DropDrawerController controller;
  final TeamInfo team;
  final VoidCallback onBack;
  final VoidCallback onOpenDrawer;

  @override
  State<TeamDetailView> createState() => _TeamDetailViewState();
}

class _TeamDetailViewState extends State<TeamDetailView> {
  List<TeamMember> _members = const [];
  List<TeamAuditEntry> _activity = const [];
  bool _branding = false;
  TeamKeyState? _keys;
  bool _updating = false;

  Future<void> _updateKeys({bool enable = false, TeamKeyDevice? approve}) async {
    if (_updating) return;
    final id = team.id;
    final title = enable ? l10n.teamKeyEnable : l10n.teamKeyApprove;
    if (enable || approve != null) {
      final detail = approve == null ? l10n.teamKeyExplain :
          '${approve.username} · ${approve.name}\n${c.e2ee.fingerprint(approve.publicKey)}\n${l10n.teamKeyCheck}';
      if (!await _confirm(title, detail, title, destructive: false) || !mounted || team.id != id) return;
    }
    setState(() => _updating = true);
    final keys = await c.loadTeamKeys(id, enable: enable, approve: approve);
    if (!mounted) return;
    setState(() {
      _updating = false;
      _keys = team.id == id ? keys : null;
    });
  }

  Widget _encryption() {
    final ready = c.e2ee.accountKey != null;
    final granted = c.e2ee.teamKeys[team.id]?.epoch == team.keyEpoch;
    return TeamGroup(header: l10n.teamKeyTitle, children: [
      if (!ready)
        TeamRow(title: l10n.teamKeyPersonal)
      else if (team.keyEpoch == 0)
        TeamRow(title: l10n.teamKeyEnable, action: true,
          onTap: _updating ? null : () => _updateKeys(enable: true))
      else ...[
        TeamRow(title: team.rotationPending ? l10n.teamKeyPending :
          granted ? l10n.teamKeyReady : l10n.teamKeyLocked,
          subtitle: c.e2ee.fingerprint(c.e2ee.keys!.publicKey)),
        if (team.canManage && granted && !team.rotationPending)
          for (final d in _keys?.devices ?? const <TeamKeyDevice>[])
            if (!d.approved)
              TeamRow(title: '${l10n.teamKeyApprove} · ${d.username} · ${d.name}',
                subtitle: c.e2ee.fingerprint(d.publicKey), action: true,
                onTap: _updating ? null : () => _updateKeys(approve: d)),
        TeamRow(title: l10n.teamKeyRefresh, action: true, onTap: _updating ? null : () => _updateKeys()),
      ],
    ]);
  }

  DropDrawerController get c => widget.controller;
  TeamInfo get team => widget.team;

  @override
  void initState() {
    super.initState();
    unawaited(_reload());
  }

  @override
  void didUpdateWidget(TeamDetailView old) {
    super.didUpdateWidget(old);
    // Roles or the member count changed (TeamsChanged): refetch.
    if (old.team.keyEpoch != team.keyEpoch || old.team.rotationPending != team.rotationPending ||
        old.team.role != team.role ||
        old.team.memberCount != team.memberCount) {
      unawaited(_reload());
    }
  }

  Future<void> _reload() async {
    if (team.keyEpoch > 0 && c.e2ee.accountKey != null) unawaited(_updateKeys());
    final members = await c.listTeamMembers(team.id);
    final activity = team.canManage
        ? await c.listTeamAudit(team.id)
        : const <TeamAuditEntry>[];
    if (!mounted) return;
    setState(() {
      _members = members;
      _activity = activity;
    });
  }

  @override
  Widget build(BuildContext context) {
    if (_branding) {
      return TeamBrandingView(
        controller: c,
        team: team,
        onBack: () => setState(() => _branding = false),
      );
    }
    final viewing = c.teamId == team.id;
    return AdaptivePage(
      title: team.name,
      desktopHeader: TeamPageHeader(
        controller: c,
        title: team.name,
        onBack: widget.onBack,
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(14, 10, 14, 14),
        children: [
          TeamGroup(
            children: [
              TeamRow(
                title: viewing ? l10n.viewingTeamDrawer : l10n.openTeamDrawer,
                action: !viewing,
                leading: Icon(
                  CupertinoIcons.tray_full,
                  size: 16,
                  color: MacPalette.accent,
                ),
                onTap: viewing ? null : widget.onOpenDrawer,
              ),
            ],
          ),
          const SizedBox(height: 14),
          if (team.isOwner || team.keyEpoch > 0) ...[
            _encryption(),
            const SizedBox(height: 14),
          ],
          TeamGroup(
            header: l10n.teamMembers,
            children: [
              for (final m in _members) _memberRow(m),
              if (team.canManage)
                TeamRow(
                  title: l10n.inviteMember,
                  action: true,
                  onTap: () => _invite(TeamRole.member),
                ),
              if (team.isOwner)
                TeamRow(
                  title: l10n.inviteAdmin,
                  action: true,
                  onTap: () => _invite(TeamRole.admin),
                ),
            ],
          ),
          if (_activity.isNotEmpty) ...[
            const SizedBox(height: 14),
            TeamGroup(
              header: l10n.teamActivity,
              children: [
                for (final e in _activity.take(50))
                  TeamRow(
                    title: '${e.actor ?? '—'} ${teamAuditLabel(e.action)}',
                    subtitle: [
                      AppLocale.dateTime(e.at),
                      ?e.targetUsername,
                      ?e.detail,
                    ].join(' · '),
                  ),
              ],
            ),
          ],
          const SizedBox(height: 14),
          TeamGroup(
            children: [
              if (team.canManage)
                TeamRow(title: l10n.renameTeam, action: true, onTap: _rename),
              if (team.canManage)
                TeamRow(
                  title: l10n.brandTitle,
                  action: true,
                  onTap: () => setState(() => _branding = true),
                ),
              if (!team.isOwner)
                TeamRow(
                  title: l10n.leaveTeam,
                  destructive: true,
                  onTap: _leave,
                ),
              if (team.isOwner)
                TeamRow(
                  title: l10n.deleteTeam,
                  destructive: true,
                  onTap: _delete,
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _memberRow(TeamMember m) {
    final me = m.userId == c.user?.id;
    final name = me ? l10n.teamYou(m.username) : m.username;
    // Owners manage everyone else; admins manage plain members.
    final manageable =
        !me &&
        m.role != TeamRole.owner &&
        (team.isOwner || (team.canManage && m.role == TeamRole.member));
    return TeamRow(
      title: name,
      subtitle: teamRoleLabel(m.role),
      leading: Icon(
        CupertinoIcons.person_crop_circle,
        size: 16,
        color: MacPalette.textSecondary,
      ),
      trailing: manageable
          ? PopupMenuButton<String>(
              tooltip: l10n.more,
              icon: Icon(
                CupertinoIcons.ellipsis,
                size: 14,
                color: MacPalette.textSecondary,
              ),
              onSelected: (action) => unawaited(_memberAction(m, action)),
              itemBuilder: (_) => [
                if (team.isOwner && m.role == TeamRole.member)
                  PopupMenuItem(value: 'admin', child: Text(l10n.makeAdmin)),
                if (team.isOwner && m.role == TeamRole.admin)
                  PopupMenuItem(value: 'member', child: Text(l10n.makeMember)),
                if (team.isOwner)
                  PopupMenuItem(
                    value: 'owner',
                    child: Text(l10n.transferOwnership),
                  ),
                PopupMenuItem(
                  value: 'remove',
                  child: Text(
                    l10n.removeFromTeam,
                    style: TextStyle(color: MacPalette.red),
                  ),
                ),
              ],
            )
          : null,
    );
  }

  Future<bool> _confirm(String title, String message, String action, {bool destructive = true}) async {
    await c.windowService.setModalOpen(true);
    try {
      if (!mounted) return false;
      return await showAdaptiveConfirm(
        context,
        title: title,
        message: message,
        confirmLabel: action,
        destructive: destructive,
      );
    } finally {
      await c.windowService.setModalOpen(false);
    }
  }

  Future<void> _memberAction(TeamMember m, String action) async {
    switch (action) {
      case 'admin':
        await c.setTeamMemberRole(team.id, m.userId, TeamRole.admin);
      case 'member':
        await c.setTeamMemberRole(team.id, m.userId, TeamRole.member);
      case 'owner':
        if (!await _confirm(
          l10n.transferOwnership,
          l10n.transferOwnershipConfirm(m.username),
          l10n.transferOwnership,
        )) {
          return;
        }
        await c.setTeamMemberRole(team.id, m.userId, TeamRole.owner);
      case 'remove':
        if (!await _confirm(
          l10n.removeFromTeam,
          l10n.removeMemberConfirm(m.username),
          l10n.removeFromTeam,
        )) {
          return;
        }
        await c.removeTeamMember(team.id, m.userId);
    }
    await _reload();
  }

  Future<void> _invite(TeamRole role) async {
    final link = await c.createTeamInviteLink(team.id, role: role);
    if (link == null) return;
    await Clipboard.setData(ClipboardData(text: link));
    c.setBanner(l10n.teamInviteCopied);
    await _reload();
  }

  Future<void> _rename() async {
    final name = await promptTeamText(
      context,
      c,
      title: l10n.renameTeam,
      hint: l10n.teamName,
      action: l10n.done,
      initial: team.name,
    );
    if (name != null) await c.renameTeam(team.id, name);
  }

  Future<void> _leave() async {
    if (!await _confirm(
      l10n.leaveTeam,
      l10n.leaveTeamConfirm(team.name),
      l10n.leaveTeam,
    )) {
      return;
    }
    await c.leaveTeam(team.id);
    widget.onBack();
  }

  Future<void> _delete() async {
    if (!await _confirm(
      l10n.deleteTeam,
      l10n.deleteTeamConfirm(team.name),
      l10n.deleteTeam,
    )) {
      return;
    }
    await c.deleteTeam(team.id);
    widget.onBack();
  }
}
