import Foundation

extension DropDrawerStore {
    /// Other devices of this account that items can be sent to.
    public var sendableDevices: [DeviceInfo] {
        devices.filter { $0.id != deviceId }
    }

    /// Chosen targets that are still devices of this account.
    public var activeSendTargets: [String] {
        sendableDevices.map(\.id).filter { sendTargets.contains($0) }
    }

    /// "All devices", or the chosen device names.
    public var sendTargetLabel: String {
        let names = sendableDevices.filter { sendTargets.contains($0.id) }.map(\.displayName)
        return names.isEmpty ? String(localized: "全部设备", bundle: Bundle.module) : names.joined(separator: ", ")
    }
}
