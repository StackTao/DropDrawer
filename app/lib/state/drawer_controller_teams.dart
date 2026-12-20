part of 'drawer_controller.dart';

/// Team drawers (docs/TEAMS.md). [DropDrawerController.teamId] is the space
/// on screen; like send targets it lasts only for this run, so the app always
/// opens on the account's own drawer.
extension DrawerTeams on DropDrawerController {
  TeamInfo? get currentTeam => teams.where((t) => t.id == teamId).firstOrNull;

  /// Fetches the account's teams. If the team on screen is gone (left,
  /// removed, deleted), switches back to the personal drawer.
  Future<void> refreshTeams() async {
    final api = _api;
    if (api == null) return;
    try {
      final fetched = await api.listTeams();
      if (!identical(_api, api)) return;
      teams = fetched;
      e2ee.teamKeys.removeWhere((id, _) => !fetched.any((t) => t.id == id && t.keyEpoch > 0));
      if (teamId != null && fetched.every((t) => t.id != teamId)) {
        await selectSpace(null);
        return;
      }
      _changed();
      if (e2ee.accountKey == null) return;
      for (final team in fetched) {
        if (!identical(teams, fetched) || !identical(_api, api)) return;
        if (team.keyEpoch > 0 && (team.rotationPending && team.canManage ||
            team.keyEpoch != e2ee.teamKeys[team.id]?.epoch)) {
          await loadTeamKeys(team.id);
        }
      }
    } catch (e) {
      if (identical(_api, api)) await _handleAuthFailure(e);
    }
  }

  Future<TeamKeyState?> loadTeamKeys(String id, {bool enable = false, TeamKeyDevice? approve}) =>
      _teamAction<TeamKeyState?>((api) async {
        final device = deviceId;
        final team = teams.where((t) => t.id == id).firstOrNull;
        if (device == null || team == null || e2ee.accountKey == null) return null;
        final before = e2ee.teamKeys[id]?.epoch;
        var snapshot = await api.teamKeys(id);
        bool current() => identical(_api, api) && device == deviceId && teams.any((t) => t.id == id);
        if (!current()) return null;
        e2ee.acceptTeamKey(id, device, snapshot);
        final rotate = team.canManage && snapshot.pending && e2ee.teamKeys.containsKey(id);
        if (enable && snapshot.epoch == 0 || approve != null && !snapshot.pending || rotate) {
          final change = e2ee.teamChange(id, device, snapshot, approve: rotate ? null : approve);
          snapshot = await api.teamKeys(id, change);
          if (!current()) return null;
          e2ee.acceptTeamKey(id, device, snapshot);
          await refreshTeams();
        }
        if (!current()) return null;
        if (teamId == id && before != e2ee.teamKeys[id]?.epoch) {
          await _reloadCurrentItems();
        }
        _changed();
        return snapshot;
      });

  /// Shows [team]'s drawer, or the account's own drawer for null.
  Future<void> selectSpace(String? team) async {
    if (team == teamId) return;
    teamId = team;
    items = [];
    // Storage settings follow the drawer on screen.
    _api?.storageTeamId = team;
    storageBackends = [];
    _changed();
    unawaited(refreshStorageBackends());
    await manualRefresh();
  }

  Future<TeamInfo?> createTeam(String name) => _teamAction((api) async {
    final team = await api.createTeam(name.trim());
    await refreshTeams();
    return team;
  });

  Future<void> renameTeam(String id, String name) => _teamAction((api) async {
    await api.renameTeam(id, name.trim());
    await refreshTeams();
  });

  Future<void> deleteTeam(String id) => _teamAction((api) async {
    await api.deleteTeam(id);
    await refreshTeams();
  });

  /// A `dropdrawer://team` link for this server that others can join with.
  Future<String?> createTeamInviteLink(
    String id, {
    TeamRole role = TeamRole.member,
    int maxUses = 1,
  }) => _teamAction((api) async {
    final code = await api.createTeamInvite(id, role: role, maxUses: maxUses);
    return TeamInviteLink(server: serverUrl, code: code).toLink();
  });

  /// Joins with a pasted link or code. Links for another server are refused.
  Future<TeamInfo?> joinTeam(String linkOrCode) async {
    final invite = TeamInviteLink.parse(linkOrCode, currentServer: serverUrl);
    if (invite == null || !invite.matches(serverUrl)) {
      statusBanner = l10n.teamInviteInvalid;
      _changed();
      return null;
    }
    return _teamAction((api) async {
      final team = await api.joinTeam(invite.code);
      await refreshTeams();
      return team;
    });
  }

  Future<List<TeamMember>> listTeamMembers(String id) async =>
      await _teamAction((api) => api.listTeamMembers(id)) ?? const [];

  Future<List<TeamAuditEntry>> listTeamAudit(String id) async =>
      await _teamAction((api) => api.listTeamAudit(id)) ?? const [];

  Future<void> removeTeamMember(String id, String userId) =>
      _teamAction((api) async {
        await api.removeTeamMember(id, userId);
        await refreshTeams();
      });

  Future<void> leaveTeam(String id) async {
    final me = user?.id;
    if (me != null) await removeTeamMember(id, me);
  }

  Future<void> setTeamMemberRole(String id, String userId, TeamRole role) =>
      _teamAction((api) async {
        await api.setTeamMemberRole(id, userId, role);
        await refreshTeams();
      });

  /// Runs a team request; failures become the status banner and return null.
  Future<TeamBranding?> loadTeamBranding(String id) =>
      _teamAction((api) => api.teamBranding(id));

  Future<TeamBranding?> saveTeamBranding(
    String id, {
    required String displayName,
    String? accentColor,
    String? backgroundColor,
    String? customDomain,
  }) {
    String? blank(String? v) =>
        (v == null || v.trim().isEmpty) ? null : v.trim();
    return _teamAction(
      (api) => api.saveTeamBranding(
        id,
        displayName: displayName.trim(),
        accentColor: blank(accentColor),
        backgroundColor: blank(backgroundColor),
        customDomain: blank(customDomain),
      ),
    );
  }

  Future<TeamBranding?> uploadTeamLogo(String id, List<int> bytes) =>
      _teamAction((api) => api.uploadTeamLogo(id, bytes));

  Future<TeamBranding?> deleteTeamLogo(String id) =>
      _teamAction((api) => api.deleteTeamLogo(id));

  Future<T?> _teamAction<T>(Future<T> Function(ApiClient api) run) async {
    final api = _api;
    if (api == null) return null;
    try {
      return await run(api);
    } catch (e) {
      if (!identical(_api, api) || await _handleAuthFailure(e)) return null;
      statusBanner = _serverMessage(e) ?? l10n.teamActionFailed;
      _changed();
      return null;
    }
  }

  /// The server's own (localized) message from an `HTTP nnn: text` error.
  static String? _serverMessage(Object error) {
    final match = RegExp(
      r'^HttpException: HTTP \d{3}: (.+)$',
      dotAll: true,
    ).firstMatch(error.toString());
    final text = match?.group(1)?.trim();
    return text == null ||
            text.isEmpty ||
            text.length > 200 ||
            text.startsWith('<')
        ? null
        : text;
  }
}
