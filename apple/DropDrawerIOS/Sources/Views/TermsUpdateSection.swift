import DropDrawerCore
import SwiftUI

/// Shown at the top of the home list when the server's terms changed after this
/// account accepted them. It stays until the user agrees.
struct TermsUpdateSection: View {
    let terms: TermsInfo
    let server: String
    let onAgree: () async -> Void
    @Environment(\.openURL) private var openURL
    @State private var busy = false

    var body: some View {
        Section {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "doc.text.fill")
                    .font(.title3)
                    .foregroundStyle(Color.accentColor)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 6) {
                    Text(String(localized: "服务条款已更新"))
                        .font(.subheadline.weight(.semibold))
                    Text(String(localized: "请阅读新版条款并确认同意。"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 16) {
                        if let link = terms.resolved(server: server) {
                            Button(String(localized: "查看")) { openURL(link) }
                        }
                        Button(String(localized: "同意")) {
                            busy = true
                            Task {
                                await onAgree()
                                busy = false
                            }
                        }
                        .disabled(busy)
                    }
                    .font(.footnote.weight(.semibold))
                    .buttonStyle(.borderless)
                }
            }
            .padding(.vertical, 4)
        }
        .listRowBackground(Color.accentColor.opacity(0.12))
    }
}
