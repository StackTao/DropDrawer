/// Team drawers (docs/TEAMS.md): a team, its members, invites and audit log.
library;

enum TeamRole {
  member,
  admin,
  owner;

  /// Unknown roles from a newer server read as the least privileged one.
  static TeamRole parse(String? raw) =>
      TeamRole.values.where((r) => r.name == raw).firstOrNull ??
      TeamRole.member;

  bool atLeast(TeamRole other) => index >= other.index;
}

class TeamInfo {
  final String id;
  final String name;
  final TeamRole role;
  final int memberCount;
  final int keyEpoch;
  final bool rotationPending;

  const TeamInfo({
    required this.id,
    required this.name,
    required this.role,
    required this.memberCount,
    this.keyEpoch = 0,
    this.rotationPending = false,
  });

  factory TeamInfo.fromJson(Map<String, dynamic> json) => TeamInfo(
    id: json['id'] as String,
    name: json['name'] as String,
    role: TeamRole.parse(json['role'] as String?),
    keyEpoch: json['key_epoch'] as int? ?? 0,
    rotationPending: json['rotation_pending'] == true,
    memberCount: (json['member_count'] as num?)?.toInt() ?? 1,
  );

  bool get canManage => role.atLeast(TeamRole.admin);
  bool get isOwner => role == TeamRole.owner;
}

class TeamMember {
  final String userId;
  final String username;
  final TeamRole role;

  const TeamMember({
    required this.userId,
    required this.username,
    required this.role,
  });

  factory TeamMember.fromJson(Map<String, dynamic> json) => TeamMember(
    userId: json['user_id'] as String,
    username: json['username'] as String,
    role: TeamRole.parse(json['role'] as String?),
  );
}

class TeamAuditEntry {
  final DateTime at;
  final String? actor;
  final String action;
  final String? targetUsername;
  final String? detail;

  const TeamAuditEntry({
    required this.at,
    required this.actor,
    required this.action,
    this.targetUsername,
    this.detail,
  });

  factory TeamAuditEntry.fromJson(Map<String, dynamic> json) => TeamAuditEntry(
    at:
        DateTime.tryParse(json['at'] as String? ?? '')?.toLocal() ??
        DateTime.now(),
    actor: json['actor_username'] as String?,
    action: json['action'] as String? ?? '',
    targetUsername: json['target_username'] as String?,
    detail: json['detail'] as String?,
  );
}

/// A `dropdrawer://team?server=…&code=…` invite link.
class TeamInviteLink {
  final String server;
  final String code;

  const TeamInviteLink({required this.server, required this.code});

  static const _codePattern = r'^[A-Za-z0-9_-]{16,64}$';

  String toLink() => Uri(
    scheme: 'dropdrawer',
    host: 'team',
    queryParameters: {'server': server, 'code': code},
  ).toString();

  /// The link, or a bare code that belongs to [currentServer].
  static TeamInviteLink? parse(String raw, {required String currentServer}) {
    final text = raw.trim();
    if (RegExp(_codePattern).hasMatch(text)) {
      return TeamInviteLink(server: currentServer, code: text);
    }
    final uri = Uri.tryParse(text);
    if (uri == null || uri.scheme != 'dropdrawer' || uri.host != 'team') {
      return null;
    }
    final server = uri.queryParameters['server'];
    final code = uri.queryParameters['code'];
    if (server == null ||
        code == null ||
        !RegExp(_codePattern).hasMatch(code)) {
      return null;
    }
    return TeamInviteLink(server: server, code: code);
  }

  /// Only invites for the server this app is signed in to are accepted.
  bool matches(String currentServer) =>
      _origin(server) == _origin(currentServer);

  static String? _origin(String raw) {
    final uri = Uri.tryParse(raw.trim());
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) return null;
    return '${uri.scheme.toLowerCase()}://${uri.host.toLowerCase()}:${uri.port}';
  }
}

/// A team's share-page branding (`/api/teams/{id}/branding`, docs/TEAMS.md §12).
class TeamBranding {
  final String displayName;
  final String? accentColor;
  final String? backgroundColor;
  final String? customDomain;
  final String? logoUrl;

  /// The owner's plan includes branded pages.
  final bool allowed;

  const TeamBranding({
    this.displayName = '',
    this.accentColor,
    this.backgroundColor,
    this.customDomain,
    this.logoUrl,
    this.allowed = false,
  });

  factory TeamBranding.fromJson(Map<String, dynamic> json) => TeamBranding(
    displayName: json['display_name'] as String? ?? '',
    accentColor: json['accent_color'] as String?,
    backgroundColor: json['background_color'] as String?,
    customDomain: json['custom_domain'] as String?,
    logoUrl: json['logo_url'] as String?,
    allowed: json['allowed'] == true,
  );
}

/// `#rrggbb`, or null for an empty field; anything else is not a color.
bool isBrandColor(String value) =>
    value.trim().isEmpty || RegExp(r'^#[0-9a-fA-F]{6}$').hasMatch(value.trim());

class TeamKeyDevice {
  final String id, username, name, publicKey;
  final String? sealed;
  final bool approved;
  TeamKeyDevice(Map<String, dynamic> json)
      : id = json['device_id'] as String,
        username = json['username'] as String,
        name = json['name'] as String,
        publicKey = json['public_key'] as String,
        approved = json['approved'] == true,
        sealed = json['sealed'] as String?;
}

class TeamKeyState {
  final int epoch;
  final bool pending;
  final String? proof, backupId, backup;
  final List<TeamKeyDevice> devices;
  final List<Map<String, dynamic>> items;
  TeamKeyState(Map<String, dynamic> json)
      : epoch = json['epoch'] as int,
        pending = json['pending'] == true,
        proof = json['proof'] as String?,
        backupId = json['backup_id'] as String?,
        backup = json['backup'] as String?,
        devices = (json['devices'] as List).map((d) => TeamKeyDevice(d)).toList(),
        items = (json['items'] as List).cast<Map<String, dynamic>>();
}
