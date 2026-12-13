import Foundation

/// The account's plan, carried by `/api/client/config` on servers that sell
/// plans (docs/BILLING.md). The iOS app only shows it: plans are bought on the web.
public struct ClientBilling: Codable, Sendable, Equatable {
    public var planId: String?
    public var planName: String?
    public var until: Date?
    public var canUpgrade: Bool

    enum CodingKeys: String, CodingKey {
        case planId = "plan_id", planName = "plan_name", until, canUpgrade = "can_upgrade"
    }

    public init(planId: String? = nil, planName: String? = nil, until: Date? = nil, canUpgrade: Bool = false) {
        self.planId = planId
        self.planName = planName
        self.until = until
        self.canUpgrade = canUpgrade
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        planId = try c.decodeIfPresent(String.self, forKey: .planId)
        planName = try c.decodeIfPresent(String.self, forKey: .planName)
        until = DateParsing.parse(try? c.decodeIfPresent(String.self, forKey: .until))
        canUpgrade = (try? c.decodeIfPresent(Bool.self, forKey: .canUpgrade)) ?? false
    }
}

/// `GET /api/billing`: the plan in force and what the account uses.
public struct BillingOverview: Decodable, Sendable, Equatable {
    public struct Current: Decodable, Sendable, Equatable {
        public var planId: String?
        public var planName: String?
        public var until: Date?
        public var canceled: Bool
        public var localQuotaBytes: Int64?
        public var maxDevices: Int?
        public var maxItems: Int?
        public var maxTeams: Int?

        enum CodingKeys: String, CodingKey {
            case planId = "plan_id", planName = "plan_name", until, canceled
            case localQuotaBytes = "local_quota_bytes", maxDevices = "max_devices", maxItems = "max_items", maxTeams = "max_teams"
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            planId = try c.decodeIfPresent(String.self, forKey: .planId)
            planName = try c.decodeIfPresent(String.self, forKey: .planName)
            until = DateParsing.parse(try? c.decodeIfPresent(String.self, forKey: .until))
            canceled = (try? c.decodeIfPresent(Bool.self, forKey: .canceled)) ?? false
            localQuotaBytes = try c.decodeIfPresent(Int64.self, forKey: .localQuotaBytes)
            maxDevices = try c.decodeIfPresent(Int.self, forKey: .maxDevices)
            maxItems = try c.decodeIfPresent(Int.self, forKey: .maxItems)
            maxTeams = try c.decodeIfPresent(Int.self, forKey: .maxTeams)
        }
    }

    public struct Usage: Decodable, Sendable, Equatable {
        public var devices: Int
        public var items: Int
        public var cloudBytes: Int64
        public var ownedTeams: Int
        public var relayBytesThisMonth: Int64

        enum CodingKeys: String, CodingKey {
            case devices, items, cloudBytes = "cloud_bytes", ownedTeams = "owned_teams", relayBytesThisMonth = "relay_bytes_this_month"
        }
    }

    public var enabled: Bool
    public var current: Current
    public var usage: Usage
}

extension APIClient {
    public func billingOverview() async throws -> BillingOverview {
        try JSONDecoder().decode(BillingOverview.self, from: try await perform(try makeRequest("/api/billing")))
    }
}

extension DropDrawerStore {
    public var billing: ClientBilling? { clientConfig?.billing }

    public func loadBilling() async -> BillingOverview? {
        await teamAction { try await $0.billingOverview() }
    }
}
