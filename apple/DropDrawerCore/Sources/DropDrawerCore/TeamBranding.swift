import Foundation

/// A team's share-page branding (`/api/teams/{id}/branding`, docs/TEAMS.md §12).
public struct TeamBranding: Decodable, Sendable, Equatable {
    public var displayName: String
    public var accentColor: String?
    public var backgroundColor: String?
    public var customDomain: String?
    public var logoUrl: String?
    /// The owner's plan includes branded pages.
    public var allowed: Bool

    enum CodingKeys: String, CodingKey {
        case displayName = "display_name", accentColor = "accent_color", backgroundColor = "background_color"
        case customDomain = "custom_domain", logoUrl = "logo_url", allowed
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        displayName = try c.decodeIfPresent(String.self, forKey: .displayName) ?? ""
        accentColor = try c.decodeIfPresent(String.self, forKey: .accentColor)
        backgroundColor = try c.decodeIfPresent(String.self, forKey: .backgroundColor)
        customDomain = try c.decodeIfPresent(String.self, forKey: .customDomain)
        logoUrl = try c.decodeIfPresent(String.self, forKey: .logoUrl)
        allowed = (try? c.decodeIfPresent(Bool.self, forKey: .allowed)) ?? false
    }

    /// `#rrggbb`, or an empty field.
    public static func isColor(_ value: String) -> Bool {
        let v = value.trimmingCharacters(in: .whitespaces)
        guard !v.isEmpty else { return true }
        return v.count == 7 && v.first == "#" && v.dropFirst().allSatisfy(\.isHexDigit)
    }

    /// Largest logo the server accepts.
    public static let maxLogoBytes = 256 * 1024
}

extension APIClient {
    private func branding(_ team: String) -> String {
        "/api/teams/\(team.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? team)/branding"
    }

    public func teamBranding(_ team: String) async throws -> TeamBranding {
        try JSONDecoder().decode(TeamBranding.self, from: try await perform(try makeRequest(branding(team))))
    }

    public func saveTeamBranding(_ team: String, name: String, accent: String?, background: String?, domain: String?) async throws -> TeamBranding {
        func value(_ s: String?) -> Any { s.map { $0 as Any } ?? NSNull() }
        let body: [String: Any] = [
            "display_name": name, "accent_color": value(accent), "background_color": value(background), "custom_domain": value(domain),
        ]
        let req = try makeRequest(branding(team), method: "PUT", jsonBody: body)
        return try JSONDecoder().decode(TeamBranding.self, from: try await perform(req))
    }

    public func uploadTeamLogo(_ team: String, data: Data) async throws -> TeamBranding {
        var req = try makeRequest(branding(team) + "/logo", method: "PUT")
        req.httpBody = data
        return try JSONDecoder().decode(TeamBranding.self, from: try await perform(req))
    }

    public func deleteTeamLogo(_ team: String) async throws -> TeamBranding {
        try JSONDecoder().decode(TeamBranding.self, from: try await perform(try makeRequest(branding(team) + "/logo", method: "DELETE")))
    }
}

extension DropDrawerStore {
    public func teamBranding(_ team: String) async -> TeamBranding? {
        await teamAction { try await $0.teamBranding(team) }
    }

    public func saveTeamBranding(_ team: String, name: String, accent: String, background: String, domain: String) async -> TeamBranding? {
        func blank(_ s: String) -> String? {
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : t
        }
        return await teamAction {
            try await $0.saveTeamBranding(
                team, name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                accent: blank(accent), background: blank(background), domain: blank(domain)
            )
        }
    }

    public func uploadTeamLogo(_ team: String, data: Data) async -> TeamBranding? {
        await teamAction { try await $0.uploadTeamLogo(team, data: data) }
    }

    public func deleteTeamLogo(_ team: String) async -> TeamBranding? {
        await teamAction { try await $0.deleteTeamLogo(team) }
    }
}
