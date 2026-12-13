import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Clipboard sync, receive side: while the app is open, text copied on the
/// account's other devices is written to this clipboard. iOS does not read the
/// clipboard in the background, so this device never sends.
extension DropDrawerStore {
    public func setClipboardSync(_ enabled: Bool) {
        clipboardSync = enabled
        storage.clipboardSync = enabled
    }

    func handleClipboardChanged(_ payload: [String: Any]) {
        guard clipboardSync, let text = receivedClipboardText(payload), !text.isEmpty else { return }
        clipboardWriter(text)
        let device = devices.first(where: { $0.id == payload["from_device_id"] as? String })?.displayName
            ?? String(localized: "另一台设备", bundle: Bundle.module)
        showToast(String(localized: "已收到 \(device) 复制的文字", bundle: Bundle.module))
    }

    static func writeSystemClipboard(_ text: String) {
        #if canImport(UIKit)
        UIPasteboard.general.string = text
        #endif
    }
}
