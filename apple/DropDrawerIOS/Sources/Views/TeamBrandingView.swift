import DropDrawerCore
import PhotosUI
import SwiftUI
import UIKit

/// A team's share-page branding: name, colors, logo and custom domain
/// (docs/TEAMS.md §12). Admins edit it when the owner's plan allows.
struct TeamBrandingView: View {
    @ObservedObject var store: DropDrawerStore
    let team: TeamInfo

    @State private var branding: TeamBranding?
    @State private var name = ""
    @State private var accent = ""
    @State private var background = ""
    @State private var domain = ""
    @State private var logoItem: PhotosPickerItem?
    @State private var saving = false

    private var editable: Bool { (branding?.allowed ?? false) && team.canManage }

    var body: some View {
        Form {
            if let b = branding {
                if !b.allowed {
                    Section { Text(String(localized: "团队所有者的套餐不含品牌页，升级后可以设置。")).foregroundStyle(.secondary) }
                }
                Section(String(localized: "分享页")) {
                    TextField(String(localized: "显示名称"), text: $name, prompt: Text(team.name))
                    TextField(String(localized: "主色（#RRGGBB）"), text: $accent, prompt: Text(verbatim: "#2165d6"))
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    TextField(String(localized: "背景色（#RRGGBB）"), text: $background, prompt: Text(verbatim: "#1f2430"))
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                }
                .disabled(!editable)
                Section {
                    PhotosPicker(selection: $logoItem, matching: .images) {
                        Text(b.logoUrl == nil ? String(localized: "选择 Logo") : String(localized: "更换 Logo"))
                    }
                    if b.logoUrl != nil {
                        Button(String(localized: "移除 Logo"), role: .destructive) {
                            Task { if let saved = await store.deleteTeamLogo(team.id) { branding = saved } }
                        }
                    }
                } header: {
                    Text(verbatim: "Logo")
                } footer: {
                    Text(String(localized: "PNG、JPEG 或 WebP，不超过 256 KB"))
                }
                .disabled(!editable)
                Section {
                    TextField(String(localized: "域名"), text: $domain, prompt: Text(verbatim: "files.example.com"))
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                } header: {
                    Text(String(localized: "自定义域名"))
                } footer: {
                    Text(String(localized: "把域名解析到本服务器并配置好 HTTPS 后，团队成员分享的链接也可以用这个域名打开。这个域名只显示本团队的分享。"))
                }
                .disabled(!editable)
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
        }
        .navigationTitle(String(localized: "分享页品牌"))
        .toolbar {
            if editable {
                Button(String(localized: "保存")) { Task { await save() } }.disabled(saving)
            }
        }
        .task { if let b = await store.teamBranding(team.id) { show(b) } }
        .onChange(of: logoItem) { item in
            guard let item else { return }
            Task { await upload(item) }
        }
    }

    private func show(_ b: TeamBranding) {
        branding = b
        name = b.displayName
        accent = b.accentColor ?? ""
        background = b.backgroundColor ?? ""
        domain = b.customDomain ?? ""
    }

    private func save() async {
        guard TeamBranding.isColor(accent), TeamBranding.isColor(background) else {
            store.showToast(String(localized: "颜色格式应为 #RRGGBB"))
            return
        }
        saving = true
        defer { saving = false }
        if let saved = await store.saveTeamBranding(team.id, name: name, accent: accent, background: background, domain: domain) {
            show(saved)
            store.showToast(String(localized: "分享页品牌已保存"))
        }
    }

    /// Photos may be HEIC: re-encode as PNG, scaled down until it fits.
    private func upload(_ item: PhotosPickerItem) async {
        defer { logoItem = nil }
        guard let data = try? await item.loadTransferable(type: Data.self), let image = UIImage(data: data) else { return }
        var side: CGFloat = 512
        var png = Self.png(image, maxSide: side)
        while let current = png, current.count > TeamBranding.maxLogoBytes, side > 64 {
            side /= 2
            png = Self.png(image, maxSide: side)
        }
        guard let png, png.count <= TeamBranding.maxLogoBytes else {
            store.showToast(String(localized: "Logo 不能超过 256 KB"))
            return
        }
        if let saved = await store.uploadTeamLogo(team.id, data: png) { branding = saved }
    }

    private static func png(_ image: UIImage, maxSide: CGFloat) -> Data? {
        let scale = min(1, maxSide / max(image.size.width, image.size.height))
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }.pngData()
    }
}
