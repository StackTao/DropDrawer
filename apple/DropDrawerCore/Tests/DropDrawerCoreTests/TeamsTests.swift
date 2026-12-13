import Foundation
import Testing
@testable import DropDrawerCore

@Suite("Teams")
struct TeamsTests {
    private let server = "https://drop.example.com"
    private let code = "abcdefghijklmnopqrstuvwxyzAB_-12"

    @Test("Invite links round-trip and only work on their own server")
    func inviteLinks() throws {
        let link = TeamInviteLink(server: server, code: code).link
        #expect(link.hasPrefix("dropdrawer://team?"))
        let parsed = try #require(TeamInviteLink(parsing: link, currentServer: server))
        #expect(parsed == TeamInviteLink(server: server, code: code))
        #expect(parsed.matches("https://DROP.example.com/"))
        #expect(!parsed.matches("https://evil.example.com"))
        #expect(!parsed.matches("http://drop.example.com"))
    }

    @Test("A bare code belongs to the current server; anything else is refused")
    func bareCodes() {
        #expect(TeamInviteLink(parsing: "  \(code)\n", currentServer: server)?.server == server)
        #expect(TeamInviteLink(parsing: "short", currentServer: server) == nil)
        #expect(TeamInviteLink(parsing: "dropdrawer://pair?server=\(server)&code=\(code)", currentServer: server) == nil)
        #expect(TeamInviteLink(parsing: "dropdrawer://team?server=\(server)&code=has%20space", currentServer: server) == nil)
        #expect(TeamInviteLink(parsing: "\(code)é", currentServer: server) == nil)
    }

    @Test("Roles order owner > admin > member; unknown roles read as member")
    func roles() throws {
        #expect(TeamRole.owner > .admin && TeamRole.admin > .member)
        #expect(TeamRole(stored: "emperor") == .member)
        let json = #"[{"id":"t","name":"Design","role":"admin","member_count":3}]"#
        let team = try #require(try JSONDecoder().decode([TeamInfo].self, from: Data(json.utf8)).first)
        #expect(team.canManage && !team.isOwner && team.memberCount == 3)
    }

    @Test("The space query names the team, or nothing for the own drawer")
    func spaceQuery() {
        #expect(APIClient.spaceQuery(nil) == "")
        #expect(APIClient.spaceQuery("t1") == "?space=team%3At1")
        #expect(APIClient.spaceQuery("t1", first: false) == "&space=team%3At1")
    }

    @Test("Live events only change the drawer on screen") @MainActor
    func liveEvents() {
        let suite = "test.\(UUID().uuidString)"
        let store = DropDrawerStore(storage: SessionStorage(suiteName: suite, keychainService: suite))
        func item(_ id: String, team: String? = nil, by: String? = nil) -> String {
            var fields = [#""id":"\#(id)""#, #""user_id":"u""#, #""owner_device_id":"mac""#, #""name":"\#(id).pdf""#]
            if let team { fields.append(#""team_id":"\#(team)""#) }
            if let by { fields.append(#""added_by":"\#(by)""#) }
            return "{\(fields.joined(separator: ","))}"
        }
        store.handleWSMessage(#"{"type":"snapshot","payload":{"devices":[],"items":[\#(item("mine"))]}}"#)
        store.handleWSMessage(#"{"type":"item_added","payload":\#(item("team-1", team: "t1"))}"#)
        #expect(store.items.map(\.id) == ["mine"])

        store.teams = [TeamInfo(id: "t1", name: "Design", role: .member, memberCount: 2)]
        store.teamId = "t1"
        store.items = []
        store.handleWSMessage(#"{"type":"item_added","payload":\#(item("personal"))}"#)
        store.handleWSMessage(#"{"type":"item_added","payload":\#(item("team-2", team: "t1", by: "bob"))}"#)
        store.handleWSMessage(#"{"type":"item_updated","payload":\#(item("other", team: "t9"))}"#)
        store.handleWSMessage(#"{"type":"snapshot","payload":{"devices":[],"items":[\#(item("mine"))]}}"#)
        #expect(store.items.map(\.id) == ["team-2"])
        #expect(store.items.first?.addedBy == "bob")
        #expect(store.currentTeam?.name == "Design")
    }
}

@Suite("Team branding")
struct TeamBrandingTests {
    @Test("Branding decodes and colors are checked like the server does")
    func branding() throws {
        let json = ##"{"team_id":"t1","display_name":"Studio","accent_color":"#ff3300","has_logo":true,"logo_url":"/api/branding/t1/logo?v=1","allowed":true}"##
        let b = try JSONDecoder().decode(TeamBranding.self, from: Data(json.utf8))
        #expect(b.displayName == "Studio")
        #expect(b.logoUrl == "/api/branding/t1/logo?v=1")
        #expect(b.allowed)
        #expect(b.customDomain == nil)
        #expect(TeamBranding.isColor("#FF3300"))
        #expect(TeamBranding.isColor(""))
        #expect(!TeamBranding.isColor("red"))
        #expect(!TeamBranding.isColor("#ff330"))
        #expect(!TeamBranding.isColor("#gg3300"))
    }
}
