import DropDrawerCore
import SwiftUI

/// Reminds that new items go only to some devices, with a way back to all.
struct SendTargetSection: View {
    @ObservedObject var store: DropDrawerStore
    let change: () -> Void

    var body: some View {
        Section {
            HStack(spacing: 10) {
                Image(systemName: "scope").foregroundStyle(Color.accentColor)
                Text(String(localized: "只发给：\(store.sendTargetLabel)"))
                    .lineLimit(1)
                Spacer()
                Button(String(localized: "更改"), action: change)
                    .buttonStyle(.borderless)
                Button {
                    withAnimation { store.sendTargets = [] }
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(String(localized: "恢复发给全部设备"))
            }
        }
    }
}

/// Picks which devices new items go to. No selection means every device.
struct SendTargetPicker: View {
    @ObservedObject var store: DropDrawerStore
    @Environment(\.dismiss) private var dismiss
    @State private var chosen: Set<String> = []

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        chosen = []
                    } label: {
                        row(String(localized: "全部设备"), detail: nil, on: chosen.isEmpty)
                    }
                    ForEach(store.sendableDevices) { device in
                        Button {
                            if chosen.contains(device.id) { chosen.remove(device.id) } else { chosen.insert(device.id) }
                        } label: {
                            row(device.displayName,
                                detail: device.online ? String(localized: "在线") : String(localized: "离线"),
                                on: chosen.contains(device.id))
                        }
                    }
                } footer: {
                    Text(String(localized: "之后添加的文件和文字只出现在选中的设备上，发送设备自己也能看到。重新打开应用后恢复为全部设备。"))
                }
            }
            .navigationTitle(String(localized: "发给指定设备"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "取消")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "完成")) {
                        store.sendTargets = chosen
                        dismiss()
                    }
                }
            }
            .onAppear { chosen = Set(store.activeSendTargets) }
        }
    }

    private func row(_ title: String, detail: String?, on: Bool) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).foregroundStyle(.primary)
                if let detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
            }
            Spacer()
            if on { Image(systemName: "checkmark").foregroundStyle(Color.accentColor) }
        }
        .contentShape(Rectangle())
    }
}
