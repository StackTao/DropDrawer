import DropDrawerCore
import SwiftUI

/// End-to-end encryption for the account (docs/E2EE.md): turn it on and keep
/// the recovery code, get the key onto this device, hand it to others.
struct E2eeView: View {
    @ObservedObject var store: DropDrawerStore
    @State private var busy = false
    @State private var refreshing = false
    @State private var confirmTurnOn = false
    @State private var recoveryCode: String?
    @State private var enteringCode = false
    @State private var typedCode = ""
    @State private var approving: E2eeDeviceKey?
    @State private var rotating = false
    @State private var errorText: String?

    static func statusText(_ status: E2eeStatus, stateKnown: Bool = true) -> String {
        if !stateKnown && status != .unavailable {
            return String(localized: "正在同步")
        }
        return switch status {
        case .unavailable: String(localized: "这个版本或服务器不支持端到端加密")
        case .off: String(localized: "未开启")
        case .locked: String(localized: "已开启，这台设备还没有密钥")
        case .ready: String(localized: "已开启")
        }
    }

    var body: some View {
        let status = store.e2ee.status
        let stateKnown = store.e2ee.stateKnown
        let isWorking = busy || refreshing
        List {
            Section {
                LabeledContent(String(localized: "端到端加密")) {
                    if isWorking {
                        ProgressView()
                    } else if !stateKnown && status != .unavailable {
                        Text(String(localized: "状态获取失败"))
                            .foregroundStyle(.secondary)
                    } else {
                        Text(Self.statusText(status))
                    }
                }
                if !stateKnown && status != .unavailable {
                    Button(String(localized: "重新获取状态")) {
                        Task { await loadState() }
                    }
                    .disabled(isWorking)
                }
                if stateKnown && status == .off {
                    Button(String(localized: "开启端到端加密")) { confirmTurnOn = true }.disabled(isWorking)
                }
                if stateKnown && status == .locked {
                    Button(String(localized: "输入恢复码")) { enteringCode = true }.disabled(isWorking)
                }
                if stateKnown && status == .ready {
                    Button(String(localized: "更换加密密钥")) { rotating = true }.disabled(isWorking)
                }
            } footer: {
                Text(status == .locked
                    ? String(localized: "在另一台已有密钥的设备上打开「端到端加密」批准这台设备，或输入恢复码。")
                    : String(localized: "开启后，新放进个人抽屉的文件、文件名、文字和缩略图在本机加密后再上传，服务器只存密文；剪贴板同步也只传密文。大小和时间仍是明文。"))
            }
            let waiting = status == .ready ? store.e2ee.waitingDevices(except: store.deviceId) : []
            if !waiting.isEmpty {
                Section(String(localized: "等待批准的设备")) {
                    ForEach(waiting) { device in
                        HStack {
                            Text(device.deviceName)
                            Spacer()
                            Button(String(localized: "批准")) { approving = device }.disabled(isWorking)
                        }
                    }
                }
            }
            if let displayError = errorText ?? store.e2eeRefreshError {
                Text(displayError).font(.footnote).foregroundStyle(.red)
            }
            if status != .unavailable {
                Section {
                } footer: {
                    Text(String(localized: "加密条目的外链在浏览器里解密，密钥只在链接里；它们不能用取件码和外部预览服务。团队抽屉暂不加密。"))
                }
            }
        }
        .navigationTitle(String(localized: "端到端加密"))
        .task { await loadState() }
        .alert(String(localized: "开启端到端加密"), isPresented: $confirmTurnOn) {
            Button(String(localized: "取消"), role: .cancel) {}
            Button(String(localized: "开启")) { run { recoveryCode = try await store.enableE2ee() } }
        } message: {
            Text(String(localized: "开启后会生成一个恢复码。丢失所有设备又没有恢复码时，加密内容将无法找回，服务器也帮不了你。"))
        }
        .alert(String(localized: "输入恢复码"), isPresented: $enteringCode) {
            TextField(String(localized: "56 位字母和数字，可以带空格或连字符"), text: $typedCode)
                .textInputAutocapitalization(.characters)
                .autocorrectionDisabled()
            Button(String(localized: "取消"), role: .cancel) { typedCode = "" }
            Button(String(localized: "确定")) {
                let code = typedCode
                typedCode = ""
                run { try await store.recoverE2ee(code: code) }
            }
        }
        .alert(
            approving.map { String(localized: "批准「\($0.deviceName)」") } ?? "",
            isPresented: Binding(get: { approving != nil }, set: { if !$0 { approving = nil } }),
            presenting: approving
        ) { device in
            Button(String(localized: "取消"), role: .cancel) {}
            Button(String(localized: "批准")) { run { try await store.approveE2eeDevice(device) } }
        } message: { device in
            Text(String(localized: "只批准你自己的设备。确认后这台设备可以解开所有加密内容。")
                + "\n\n" + (store.fingerprint(of: device) ?? ""))
        }
        .sheet(isPresented: $rotating) {
            RotateKeySheet(store: store) { removed in
                rotating = false
                run { recoveryCode = try await store.rotateE2ee(removing: removed) }
            }
        }
        .sheet(item: Binding(get: { recoveryCode.map(RecoveryCode.init) }, set: { recoveryCode = $0?.code })) { shown in
            RecoveryCodeSheet(code: shown.code) { recoveryCode = nil }
        }
    }

    private func loadState() async {
        refreshing = true
        defer { refreshing = false }
        await store.refreshE2ee()
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        Task { @MainActor in
            busy = true
            defer { busy = false }
            do {
                try await action()
                errorText = nil
            } catch {
                errorText = error.localizedDescription
            }
        }
    }
}

private struct RecoveryCode: Identifiable {
    let code: String
    var id: String { code }
}

/// Picks the devices that keep the key before replacing it.
private struct RotateKeySheet: View {
    @ObservedObject var store: DropDrawerStore
    let confirm: (Set<String>) -> Void
    @State private var removed: Set<String> = []
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let others = store.e2ee.state.devices.filter { !$0.waiting && $0.deviceId != store.deviceId }
        NavigationStack {
            Form {
                Section {
                    Text(String(localized: "生成新的账号密钥和恢复码，旧恢复码随即作废。取消勾选的设备会失去密钥，要重新批准才能打开加密内容。已有外链仍能打开，但这台设备不能再复制它们的完整地址。"))
                        .foregroundStyle(.secondary)
                }
                Section(String(localized: "保留这些设备")) {
                    Toggle(String(localized: "这台设备"), isOn: .constant(true)).disabled(true)
                    ForEach(others) { device in
                        Toggle(device.deviceName, isOn: Binding(
                            get: { !removed.contains(device.deviceId) },
                            set: { keep in
                                if keep { removed.remove(device.deviceId) } else { removed.insert(device.deviceId) }
                            }))
                    }
                }
            }
            .navigationTitle(String(localized: "更换加密密钥"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "取消")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "更换")) { confirm(removed) }
                }
            }
        }
    }
}

/// Shown once after turning encryption on or replacing the key.
private struct RecoveryCodeSheet: View {
    let code: String
    let done: () -> Void

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                Text(String(localized: "把下面的恢复码抄下来或存进密码管理器。它只显示这一次。"))
                    .foregroundStyle(.secondary)
                Text(code)
                    .font(.body.monospaced())
                    .textSelection(.enabled)
                    .padding()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
                Button(String(localized: "拷贝")) { UIPasteboard.general.string = code }
                Spacer()
            }
            .padding(20)
            .navigationTitle(String(localized: "保存恢复码"))
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled()
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "我已保存"), action: done)
                }
            }
        }
    }
}
