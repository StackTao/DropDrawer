import CoreImage.CIFilterBuiltins
import DropDrawerCore
import SwiftUI

/// New device: shows a QR code and the 6-digit code until a signed-in device
/// approves it, then signs in.
struct PairingSignInSheet: View {
    @ObservedObject var store: DropDrawerStore
    let server: String
    @Environment(\.dismiss) private var dismiss

    @State private var start: PairStart?
    @State private var expires = Date()
    @State private var errorText: String?
    @State private var attempt = 0

    var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                Text(String(localized: "在已登录的手机或电脑上扫描二维码，或输入下面的配对码"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                if let errorText {
                    Text(errorText).foregroundStyle(.red).font(.footnote)
                    Button(String(localized: "重试")) { attempt += 1 }
                } else if let start {
                    if let image = qrImage(start.link(server: server)) {
                        Image(uiImage: image)
                            .interpolation(.none)
                            .resizable()
                            .frame(width: 220, height: 220)
                            .padding(12)
                            .background(.white, in: RoundedRectangle(cornerRadius: 14))
                            .accessibilityLabel(String(localized: "登录二维码"))
                    }
                    Text(start.spacedCode)
                        .font(.system(size: 32, weight: .semibold, design: .rounded).monospacedDigit())
                        .textSelection(.enabled)
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        let left = max(0, Int(expires.timeIntervalSince(context.date)))
                        Text(String(localized: "等待批准 · \(left) 秒后刷新"))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    // The approving device shows the same code before it
                    // hands over the encryption key.
                    if let code = store.ownPairingFingerprint {
                        Text(String(localized: "核对安全码：\(code)"))
                            .font(.footnote.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                } else {
                    ProgressView().padding(60)
                }
                Spacer()
            }
            .padding(24)
            .navigationTitle(String(localized: "扫码登录"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "取消")) { dismiss() }
                }
            }
            .task(id: attempt) { await run() }
        }
    }

    /// Opens a request, polls it every two seconds, and opens a new one when it expires.
    private func run() async {
        while !Task.isCancelled {
            do {
                let opened = try await store.startPairingSignIn(server: server)
                start = opened
                errorText = nil
                expires = Date().addingTimeInterval(TimeInterval(opened.expiresIn))
                while Date() < expires {
                    try await Task.sleep(for: .seconds(2))
                    do {
                        if try await store.pollPairingSignIn(opened) {
                            dismiss()
                            return
                        }
                    } catch PairingError.notFound {
                        break
                    } catch is URLError {
                        continue
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                errorText = String(localized: "配对失败: \(error.localizedDescription)")
                return
            }
        }
    }

    private func qrImage(_ text: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)),
              let cg = CIContext().createCGImage(output, from: output.extent)
        else { return nil }
        return UIImage(cgImage: cg)
    }
}

/// Signed-in device: enter the new device's code (or open a scanned link),
/// see which device it is, then allow it.
struct ApprovePairingSheet: View {
    @ObservedObject var store: DropDrawerStore
    let scanned: PairTarget?
    @Environment(\.dismiss) private var dismiss

    @State private var code = ""
    @State private var target: PairTarget?
    @State private var info: PairInfo?
    @State private var errorText: String?
    @State private var busy = false

    var body: some View {
        NavigationStack {
            Form {
                if let info {
                    Section {
                        Text(String(localized: "允许「\(info.deviceName)」登录你的账号？"))
                            .font(.headline)
                        LabeledContent(String(localized: "平台"), value: info.platform)
                        if let code = store.pairingFingerprint(info.e2eePublicKey) {
                            LabeledContent(String(localized: "安全码"), value: code)
                                .font(.body.monospacedDigit())
                        }
                    } footer: {
                        if store.pairingFingerprint(info.e2eePublicKey) != nil {
                            Text(String(localized: "确认新设备上显示的安全码相同，再批准。"))
                        } else {
                            Text(String(localized: "只批准你自己正在使用的设备。它登录后可以看到你抽屉里的全部内容。"))
                        }
                    }
                } else {
                    Section {
                        TextField(String(localized: "6 位配对码"), text: $code)
                            .keyboardType(.numberPad)
                            .textContentType(.oneTimeCode)
                            .font(.title2.monospacedDigit())
                    } footer: {
                        Text(String(localized: "输入新设备上显示的 6 位配对码"))
                    }
                }
                if let errorText {
                    Text(errorText).foregroundStyle(.red).font(.footnote)
                }
            }
            .navigationTitle(String(localized: "批准新设备登录"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "取消")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if info == nil {
                        Button(String(localized: "继续")) {
                            if let typed = PairTarget(code: code) { Task { await lookUp(typed) } }
                        }
                        .disabled(busy || PairTarget(code: code) == nil)
                    } else {
                        Button(String(localized: "允许")) { Task { await allow() } }
                            .disabled(busy)
                    }
                }
            }
            .task {
                if let scanned { await lookUp(scanned) }
            }
        }
    }

    private func lookUp(_ candidate: PairTarget) async {
        busy = true
        defer { busy = false }
        do {
            info = try await store.inspectPairing(candidate)
            target = candidate
            errorText = nil
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func allow() async {
        guard let target else { return }
        busy = true
        defer { busy = false }
        do {
            try await store.approvePairing(target, e2eePublicKey: info?.e2eePublicKey)
            dismiss()
        } catch {
            info = nil
            errorText = error.localizedDescription
        }
    }
}
