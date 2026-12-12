import DropDrawerCore
import SwiftUI
import UniformTypeIdentifiers

/// Send to and receive from devices on the same network, no account needed.
struct NearbyView: View {
    @ObservedObject var store: DropDrawerStore
    @ObservedObject var lan: LanSession

    @State private var sendingTo: LanPeer?

    var body: some View {
        List {
            Section {
                Picker(String(localized: "谁能发给我"), selection: Binding(
                    get: { lan.visibility },
                    set: { value in Task { await lan.setVisibility(value) } }
                )) {
                    Text(String(localized: "不接收")).tag(LanVisibility.off)
                    Text(String(localized: "所有人（10 分钟）")).tag(LanVisibility.tenMinutes)
                    Text(String(localized: "所有人")).tag(LanVisibility.everyone)
                }
            } footer: {
                Text(String(localized: "同一个 Wi-Fi 下打开 DropDrawer 的设备会显示在这里，不需要登录。对方确认后才会开始传，文件不经过服务器。"))
            }

            if !lan.offers.isEmpty {
                Section(String(localized: "等你确认")) {
                    ForEach(lan.offers) { offer in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(offer.senderName).font(.headline)
                            Text(offer.files.prefix(3).map(\.name).joined(separator: "、"))
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                            Text(String(localized: "\(offer.files.count) 个文件 · \(ByteCountFormatter.string(fromByteCount: offer.totalSize, countStyle: .file))"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            HStack {
                                Button(String(localized: "拒绝"), role: .destructive) { lan.decline(offer) }
                                Spacer()
                                Button(String(localized: "接收")) { lan.accept(offer) }
                                    .buttonStyle(.borderedProminent)
                            }
                            .buttonStyle(.bordered)
                        }
                        .padding(.vertical, 4)
                    }
                }
            }

            Section(String(localized: "附近的设备")) {
                if !lan.available {
                    Label(String(localized: "这个版本的传输组件不支持附近传输。"), systemImage: "info.circle")
                        .foregroundStyle(.secondary)
                } else if lan.peers.isEmpty {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text(String(localized: "正在找附近的设备…")).foregroundStyle(.secondary)
                    }
                } else {
                    ForEach(lan.peers) { peer in
                        Button {
                            sendingTo = peer
                        } label: {
                            HStack {
                                Label(peer.name.isEmpty ? String(peer.nodeId.prefix(8)) : peer.name,
                                      systemImage: "laptopcomputer.and.iphone")
                                Spacer()
                                if lan.waitingFor.contains(peer.name) {
                                    ProgressView()
                                } else {
                                    Text(String(localized: "发送文件")).foregroundStyle(.tint)
                                }
                            }
                        }
                        .foregroundStyle(.primary)
                    }
                }
            }

            if !lan.progress.isEmpty || !lan.received.isEmpty {
                Section(String(localized: "收到的文件")) {
                    ForEach(Array(lan.progress.keys.sorted()), id: \.self) { key in
                        ProgressView(value: lan.progress[key] ?? 0)
                    }
                    ForEach(lan.received) { file in
                        ShareLink(item: URL(fileURLWithPath: file.path)) {
                            Label(file.name, systemImage: "doc")
                        }
                    }
                }
            }
        }
        .navigationTitle(String(localized: "附近"))
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(
            isPresented: Binding(get: { sendingTo != nil }, set: { if !$0 { sendingTo = nil } }),
            allowedContentTypes: [.item],
            allowsMultipleSelection: true
        ) { result in
            guard let peer = sendingTo, case let .success(urls) = result else { return }
            lan.send(to: peer, paths: Self.copyIntoOutbox(urls))
        }
        .task { await lan.open() }
        .onDisappear { Task { await lan.close() } }
    }

    /// Picked files are only readable while their security scope is open;
    /// the P2P core reads them later, so they are copied first.
    private static func copyIntoOutbox(_ urls: [URL]) -> [String] {
        let outbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("lan-outbox", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: outbox, withIntermediateDirectories: true)
        return urls.compactMap { url in
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let dest = outbox.appendingPathComponent(url.lastPathComponent)
            do {
                try FileManager.default.copyItem(at: url, to: dest)
                return dest.path
            } catch {
                return nil
            }
        }
    }
}
