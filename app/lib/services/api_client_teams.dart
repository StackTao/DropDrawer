part of 'api_client.dart';

/// `/api/teams/*` (docs/TEAMS.md).
extension TeamApi on ApiClient {
  Future<dynamic> _teamCall(String method, String path, [Object? body]) async {
    final request = http.Request(method, Uri.parse('$_cleanBase$path'))
      ..headers.addAll(_headers());
    if (body != null) request.body = jsonEncode(body);
    final resp = await http.Response.fromStream(await request.send());
    _check(resp);
    return resp.body.isEmpty ? null : jsonDecode(resp.body);
  }

  String _team(String id) => '/api/teams/${Uri.encodeComponent(id)}';

  Future<List<TeamInfo>> listTeams() async =>
      ((await _teamCall('GET', '/api/teams')) as List<dynamic>)
          .map((e) => TeamInfo.fromJson(e as Map<String, dynamic>))
          .toList();

  Future<TeamInfo> createTeam(String name) async => TeamInfo.fromJson(
    await _teamCall('POST', '/api/teams', {'name': name})
        as Map<String, dynamic>,
  );

  Future<void> renameTeam(String id, String name) =>
      _teamCall('PATCH', _team(id), {'name': name});

  Future<void> deleteTeam(String id) => _teamCall('DELETE', _team(id));

  /// A new invite code; the link is built by the caller from this server's URL.
  Future<String> createTeamInvite(
    String id, {
    TeamRole role = TeamRole.member,
    int maxUses = 1,
  }) async {
    final body = await _teamCall('POST', '${_team(id)}/invites', {
      'role': role.name,
      'max_uses': maxUses,
    });
    return (body as Map<String, dynamic>)['code'] as String;
  }

  Future<TeamInfo> joinTeam(String code) async => TeamInfo.fromJson(
    await _teamCall('POST', '/api/teams/join', {'code': code})
        as Map<String, dynamic>,
  );

  Future<List<TeamMember>> listTeamMembers(String id) async =>
      ((await _teamCall('GET', '${_team(id)}/members')) as List<dynamic>)
          .map((e) => TeamMember.fromJson(e as Map<String, dynamic>))
          .toList();

  Future<void> removeTeamMember(String id, String userId) => _teamCall(
    'DELETE',
    '${_team(id)}/members/${Uri.encodeComponent(userId)}',
  );

  Future<void> setTeamMemberRole(String id, String userId, TeamRole role) =>
      _teamCall(
        'PATCH',
        '${_team(id)}/members/${Uri.encodeComponent(userId)}',
        {'role': role.name},
      );

  Future<List<TeamAuditEntry>> listTeamAudit(String id) async =>
      ((await _teamCall('GET', '${_team(id)}/audit')) as List<dynamic>)
          .map((e) => TeamAuditEntry.fromJson(e as Map<String, dynamic>))
          .toList();
}

/// `?space=team:<id>`, or nothing for the personal drawer.
String _spaceQuery(String? teamId, {bool first = true}) => teamId == null
    ? ''
    : '${first ? '?' : '&'}space=${Uri.encodeQueryComponent('team:$teamId')}';
