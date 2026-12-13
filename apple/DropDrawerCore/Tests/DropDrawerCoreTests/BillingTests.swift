import Foundation
import Testing
@testable import DropDrawerCore

@Suite("Billing")
struct BillingTests {
    @Test("The plan summary in the client config decodes, and older servers have none")
    func clientConfig() throws {
        let json = #"{"server_version":"1","billing":{"plan_id":"pro","plan_name":"Pro","until":"2027-01-01T00:00:00Z","can_upgrade":true}}"#
        let config = try JSONDecoder().decode(ClientConfig.self, from: Data(json.utf8))
        let billing = try #require(config.billing)
        #expect(billing.planName == "Pro")
        #expect(billing.until == DateParsing.parse("2027-01-01T00:00:00Z"))
        #expect(billing.canUpgrade)
        let old = try JSONDecoder().decode(ClientConfig.self, from: Data(#"{"server_version":"1"}"#.utf8))
        #expect(old.billing == nil)
    }

    @Test("The overview decodes limits and usage")
    func overview() throws {
        let json = #"""
        {"enabled":true,"currency":"CNY","plans":[],"can_manage":false,
         "current":{"plan_id":"free","plan_name":"Free","until":null,"canceled":false,"max_items":50,"local_quota_bytes":1073741824,"teams":false},
         "usage":{"devices":2,"items":12,"cloud_bytes":1048576,"owned_teams":0,"relay_bytes_this_month":5}}
        """#
        let o = try JSONDecoder().decode(BillingOverview.self, from: Data(json.utf8))
        #expect(o.current.planName == "Free")
        #expect(o.current.maxItems == 50)
        #expect(o.current.maxDevices == nil)
        #expect(o.current.localQuotaBytes == 1_073_741_824)
        #expect(o.usage.items == 12)
        #expect(o.usage.relayBytesThisMonth == 5)
    }
}
