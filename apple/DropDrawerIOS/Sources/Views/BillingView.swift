import DropDrawerCore
import SwiftUI

/// The account's plan and usage (docs/BILLING.md). Read-only: plans are
/// bought and managed on the web, not in the App Store app.
struct BillingView: View {
    @ObservedObject var store: DropDrawerStore
    @State private var overview: BillingOverview?

    var body: some View {
        List {
            if let o = overview {
                Section(String(localized: "当前套餐")) {
                    LabeledContent(String(localized: "套餐"), value: o.current.planName ?? String(localized: "未开通套餐"))
                    if let until = o.current.until {
                        LabeledContent(
                            o.current.canceled ? String(localized: "结束日期") : String(localized: "有效期至"),
                            value: until.formatted(date: .abbreviated, time: .omitted)
                        )
                    }
                }
                Section {
                    LabeledContent(String(localized: "云端存储"), value: bytes(o.usage.cloudBytes, of: o.current.localQuotaBytes))
                    LabeledContent(String(localized: "抽屉条目"), value: count(o.usage.items, of: o.current.maxItems))
                    LabeledContent(String(localized: "设备"), value: count(o.usage.devices, of: o.current.maxDevices))
                    LabeledContent(String(localized: "创建的团队"), value: count(o.usage.ownedTeams, of: o.current.maxTeams))
                    LabeledContent(String(localized: "本月中继流量"), value: ByteCountFormatter.string(fromByteCount: o.usage.relayBytesThisMonth, countStyle: .file))
                } header: {
                    Text(String(localized: "用量"))
                } footer: {
                    Text(String(localized: "套餐只能在网页端购买和管理。"))
                }
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
        }
        .navigationTitle(String(localized: "套餐与用量"))
        .task(id: store.clientConfig?.billing) { overview = await store.loadBilling() ?? overview }
    }

    private func count(_ used: Int, of max: Int?) -> String {
        guard let max else { return "\(used)" }
        return String(localized: "\(used) / \(max)")
    }

    private func bytes(_ used: Int64, of max: Int64?) -> String {
        let usedText = ByteCountFormatter.string(fromByteCount: used, countStyle: .file)
        guard let max else { return usedText }
        let maxText = ByteCountFormatter.string(fromByteCount: max, countStyle: .file)
        return String(localized: "\(usedText) / \(maxText)")
    }
}
