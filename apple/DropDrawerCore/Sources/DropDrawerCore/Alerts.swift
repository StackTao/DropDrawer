import Foundation

extension DropDrawerStore {
    /// Someone downloaded from one of this account's shares.
    func handleShareDownloaded(_ payload: [String: Any]) {
        let count = (payload["download_count"] as? NSNumber)?.intValue ?? 0
        if let name = payload["name"] as? String {
            showToast(String(localized: "「\(name)」的外链被下载了（第 \(count) 次）", bundle: Bundle.module))
        } else {
            showToast(String(localized: "你的外链被下载了（第 \(count) 次）", bundle: Bundle.module))
        }
        if shareLinks.contains(where: { $0.code == payload["code"] as? String }) {
            Task { await refreshShareLinks() }
        }
    }

    /// Another device of this account finished sending an item. Shared text is
    /// never named, only described.
    func handleItemDelivered(_ payload: [String: Any]) {
        guard let item = items.first(where: { $0.id == payload["item_id"] as? String }) else { return }
        let name = item.isText ? String(localized: "一段文字", bundle: Bundle.module) : item.name
        let device = devices.first(where: { $0.id == payload["to_device_id"] as? String })?.displayName
            ?? String(localized: "另一台设备", bundle: Bundle.module)
        showToast(String(localized: "「\(name)」已送达 \(device)", bundle: Bundle.module))
    }
}
