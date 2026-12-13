import Foundation

/// Team drawers (docs/TEAMS.md). `teamId` is the drawer on screen; the app
/// always opens on the account's own drawer.
extension DropDrawerStore {
    public var currentTeam: TeamInfo? { teams.first { $0.id == teamId } }

    /// Stores the team list; leaves a team drawer that is no longer listed.
    func applyTeams(_ list: [TeamInfo]) {
        teams = list
        if let teamId, !list.contains(where: { $0.id == teamId }) {
            Task { await selectSpace(nil) }
        }
    }

    public func refreshTeams() async {
        guard let api else { return }
        if let list = try? await api.listTeams(), self.api === api { applyTeams(list) }
    }

    /// Shows `team`'s drawer, or the account's own drawer for nil.
    public func selectSpace(_ team: String?) async {
        guard team != teamId else { return }
        teamId = team
        items = []
        // Storage settings follow the drawer on screen.
        api?.storageTeamId = team
        storageBackends = []
        await refreshAll()
    }

    @discardableResult
    public func createTeam(name: String) async -> TeamInfo? {
        await teamAction { api in
            let team = try await api.createTeam(name: name.trimmingCharacters(in: .whitespacesAndNewlines))
            await self.refreshTeams()
            return team
        }
    }

    public func renameTeam(_ id: String, name: String) async {
        _ = await teamAction { api in
            try await api.renameTeam(id, name: name.trimmingCharacters(in: .whitespacesAndNewlines))
            await self.refreshTeams()
        }
    }

    public func deleteTeam(_ id: String) async {
        _ = await teamAction { api in
            try await api.deleteTeam(id)
            await self.refreshTeams()
        }
    }

    /// A `dropdrawer://team` link for this server.
    public func createTeamInviteLink(_ id: String, role: TeamRole = .member) async -> String? {
        await teamAction { api in
            TeamInviteLink(server: self.serverUrl, code: try await api.createTeamInvite(id, role: role)).link
        }
    }

    /// Joins with a pasted link or code; links for another server are refused.
    @discardableResult
    public func joinTeam(_ linkOrCode: String) async -> TeamInfo? {
        guard let invite = TeamInviteLink(parsing: linkOrCode, currentServer: serverUrl),
              invite.matches(serverUrl)
        else {
            showToast(String(localized: "邀请链接无效，或不属于当前服务器", bundle: Bundle.module))
            return nil
        }
        return await teamAction { api in
            let team = try await api.joinTeam(code: invite.code)
            await self.refreshTeams()
            return team
        }
    }

    /// An opened invite link: asks before joining, and only for this server.
    public func receiveTeamLink(_ url: URL) {
        guard let invite = TeamInviteLink(parsing: url.absoluteString, currentServer: serverUrl),
              url.host?.lowercased() == "team"
        else { return }
        if !isLoggedIn {
            showToast(String(localized: "请先登录，再打开团队邀请", bundle: Bundle.module))
        } else if !invite.matches(serverUrl) {
            showToast(String(localized: "邀请链接无效，或不属于当前服务器", bundle: Bundle.module))
        } else {
            pendingTeamInvite = invite
        }
    }

    public func teamMembers(_ id: String) async -> [TeamMember] {
        await teamAction { api in try await api.listTeamMembers(id) } ?? []
    }

    public func teamActivity(_ id: String) async -> [TeamAuditEntry] {
        await teamAction { api in try await api.listTeamAudit(id) } ?? []
    }

    public func removeTeamMember(_ id: String, userId: String) async {
        _ = await teamAction { api in
            try await api.removeTeamMember(id, userId: userId)
            await self.refreshTeams()
        }
    }

    public func leaveTeam(_ id: String) async {
        guard let me = user?.id else { return }
        await removeTeamMember(id, userId: me)
    }

    public func setTeamMemberRole(_ id: String, userId: String, role: TeamRole) async {
        _ = await teamAction { api in
            try await api.setTeamMemberRole(id, userId: userId, role: role)
            await self.refreshTeams()
        }
    }

    /// Runs a team request; a failure shows the server's message and returns nil.
    private func teamAction<T>(_ run: (APIClient) async throws -> T) async -> T? {
        guard let api else { return nil }
        do {
            return try await run(api)
        } catch APIError.httpStatus(let status, let body) {
            guard self.api === api else { return nil }
            let text = body.trimmingCharacters(in: .whitespacesAndNewlines)
            let fallback = String(localized: "操作失败，请稍后再试", bundle: Bundle.module)
            showToast(status != 401 && !text.isEmpty && text.count <= 200 && !text.hasPrefix("<") ? text : fallback)
            return nil
        } catch {
            guard self.api === api else { return nil }
            showToast(String(localized: "操作失败，请稍后再试", bundle: Bundle.module))
            return nil
        }
    }
}
