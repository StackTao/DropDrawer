import Foundation

/// Team drawers (docs/TEAMS.md): a team, its members, invites and audit log.
public enum TeamRole: String, Sendable, Comparable, CaseIterable {
    case member, admin, owner

    /// Unknown roles from a newer server read as the least privileged one.
    public init(stored: String?) {
        self = TeamRole(rawValue: stored ?? "") ?? .member
    }

    private var rank: Int { TeamRole.allCases.firstIndex(of: self) ?? 0 }

    public static func < (lhs: TeamRole, rhs: TeamRole) -> Bool { lhs.rank < rhs.rank }
}

public struct TeamInfo: Decodable, Sendable, Equatable, Identifiable, Hashable {
    public let id: String
    public let name: String
    public let role: TeamRole
    public let memberCount: Int
    public let keyEpoch: Int
    public let rotationPending: Bool

    public init(id: String, name: String, role: TeamRole, memberCount: Int) {
        self.id = id
        self.name = name
        self.role = role
        self.memberCount = memberCount
        keyEpoch = 0
        rotationPending = false
    }

    enum CodingKeys: String, CodingKey {
        case id, name, role
        case memberCount = "member_count"
        case keyEpoch = "key_epoch", rotationPending = "rotation_pending"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        role = TeamRole(stored: try c.decodeIfPresent(String.self, forKey: .role))
        memberCount = try c.decodeIfPresent(Int.self, forKey: .memberCount) ?? 1
        keyEpoch = try c.decodeIfPresent(Int.self, forKey: .keyEpoch) ?? 0
        rotationPending = try c.decodeIfPresent(Bool.self, forKey: .rotationPending) ?? false
    }

    public var canManage: Bool { role >= .admin }
    public var isOwner: Bool { role == .owner }
}

public struct TeamMember: Decodable, Sendable, Equatable, Identifiable {
    public let userId: String
    public let username: String
    public let role: TeamRole
    public var id: String { userId }

    enum CodingKeys: String, CodingKey {
        case userId = "user_id"
        case username, role
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        userId = try c.decode(String.self, forKey: .userId)
        username = try c.decode(String.self, forKey: .username)
        role = TeamRole(stored: try c.decodeIfPresent(String.self, forKey: .role))
    }
}

public struct TeamAuditEntry: Decodable, Sendable, Identifiable {
    public let at: Date
    public let actor: String?
    public let action: String
    public let targetUsername: String?
    public let detail: String?
    public var id: String { "\(at.timeIntervalSince1970)-\(action)-\(actor ?? "")-\(targetUsername ?? "")" }

    enum CodingKeys: String, CodingKey {
        case at, action, detail
        case actor = "actor_username"
        case targetUsername = "target_username"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        at = DateParsing.parse(try c.decodeIfPresent(String.self, forKey: .at)) ?? Date()
        actor = try c.decodeIfPresent(String.self, forKey: .actor)
        action = try c.decodeIfPresent(String.self, forKey: .action) ?? ""
        targetUsername = try c.decodeIfPresent(String.self, forKey: .targetUsername)
        detail = try c.decodeIfPresent(String.self, forKey: .detail)
    }
}

/// A `dropdrawer://team?server=…&code=…` invite link.
public struct TeamInviteLink: Equatable, Sendable {
    public let server: String
    public let code: String

    public init(server: String, code: String) {
        self.server = server
        self.code = code
    }

    static func isCode(_ text: String) -> Bool {
        (16...64).contains(text.count)
            && text.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) && $0.isASCII || $0 == "-" || $0 == "_" }
    }

    public var link: String {
        var parts = URLComponents()
        parts.scheme = "dropdrawer"
        parts.host = "team"
        parts.queryItems = [URLQueryItem(name: "server", value: server), URLQueryItem(name: "code", value: code)]
        return parts.string ?? ""
    }

    /// The link, or a bare code that belongs to `currentServer`.
    public init?(parsing raw: String, currentServer: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if Self.isCode(text) {
            self.init(server: currentServer, code: text)
            return
        }
        guard let parts = URLComponents(string: text), parts.scheme == "dropdrawer", parts.host == "team",
              let server = parts.queryItems?.first(where: { $0.name == "server" })?.value,
              let code = parts.queryItems?.first(where: { $0.name == "code" })?.value,
              Self.isCode(code)
        else { return nil }
        self.init(server: server, code: code)
    }

    /// Only invites for the server this app is signed in to are accepted.
    public func matches(_ currentServer: String) -> Bool {
        guard let a = Self.origin(server) else { return false }
        return a == Self.origin(currentServer)
    }

    private static func origin(_ raw: String) -> String? {
        guard let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased(), !host.isEmpty
        else { return nil }
        let port = url.port ?? (scheme == "https" ? 443 : 80)
        return "\(scheme)://\(host):\(port)"
    }
}

extension APIClient {
    func teamKeys(_ id: String, change: [String: Any]? = nil) async throws -> TeamKeyState {
        let req = try makeRequest("\(team(id))/keys", method: change == nil ? "GET" : "POST", jsonBody: change)
        return try JSONDecoder().decode(TeamKeyState.self, from: try await perform(req))
    }

    private func team(_ id: String) -> String {
        "/api/teams/\(id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id)"
    }

    /// `?space=team:<id>`, or nothing for the personal drawer.
    static func spaceQuery(_ teamId: String?, first: Bool = true) -> String {
        guard let teamId,
              let encoded = "team:\(teamId)".addingPercentEncoding(withAllowedCharacters: .alphanumerics)
        else { return "" }
        return "\(first ? "?" : "&")space=\(encoded)"
    }

    public func listTeams() async throws -> [TeamInfo] {
        try JSONDecoder().decode([TeamInfo].self, from: try await perform(try makeRequest("/api/teams")))
    }

    public func createTeam(name: String) async throws -> TeamInfo {
        let req = try makeRequest("/api/teams", method: "POST", jsonBody: ["name": name])
        return try JSONDecoder().decode(TeamInfo.self, from: try await perform(req))
    }

    public func renameTeam(_ id: String, name: String) async throws {
        _ = try await perform(try makeRequest(team(id), method: "PATCH", jsonBody: ["name": name]))
    }

    public func deleteTeam(_ id: String) async throws {
        _ = try await perform(try makeRequest(team(id), method: "DELETE"))
    }

    public func createTeamInvite(_ id: String, role: TeamRole = .member) async throws -> String {
        let req = try makeRequest("\(team(id))/invites", method: "POST", jsonBody: ["role": role.rawValue, "max_uses": 1])
        struct Invite: Decodable { let code: String }
        return try JSONDecoder().decode(Invite.self, from: try await perform(req)).code
    }

    public func joinTeam(code: String) async throws -> TeamInfo {
        let req = try makeRequest("/api/teams/join", method: "POST", jsonBody: ["code": code])
        return try JSONDecoder().decode(TeamInfo.self, from: try await perform(req))
    }

    public func listTeamMembers(_ id: String) async throws -> [TeamMember] {
        try JSONDecoder().decode([TeamMember].self, from: try await perform(try makeRequest("\(team(id))/members")))
    }

    public func removeTeamMember(_ id: String, userId: String) async throws {
        _ = try await perform(try makeRequest("\(team(id))/members/\(userId)", method: "DELETE"))
    }

    public func setTeamMemberRole(_ id: String, userId: String, role: TeamRole) async throws {
        let req = try makeRequest("\(team(id))/members/\(userId)", method: "PATCH", jsonBody: ["role": role.rawValue])
        _ = try await perform(req)
    }

    public func listTeamAudit(_ id: String) async throws -> [TeamAuditEntry] {
        try JSONDecoder().decode([TeamAuditEntry].self, from: try await perform(try makeRequest("\(team(id))/audit")))
    }
}
