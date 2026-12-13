import DropDrawerCore
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

enum AppRoute: Hashable {
    case detail(String)
    case shares([DrawerItem])
    case devices
    case nearby
    case teams
}

struct HomeView: View {
    @ObservedObject var store: DropDrawerStore

    @State private var path: [AppRoute] = []
    @State private var editMode: EditMode = .inactive
    @State private var selectedIds: Set<String> = []

    @State private var showDocumentPicker = false
    @AppStorage("quickSend") private var quickSend = false
    @State private var scanningPair = false
    @State private var scannedPair: URL?
    @State private var pickingTargets = false
    @State private var showPhotosPicker: Bool = false
    @State private var pickedPhotos: [PhotosPickerItem] = []
    @State private var confirmClearAll: Bool = false
    @State private var pendingDeleteItem: DrawerItem?
    @State private var confirmBatchDelete: Bool = false

    private var isSelecting: Bool { editMode.isEditing }

    private var sortedOutgoingTransfers: [(id: String, state: TransferProgressState)] {
        store.outgoingTransfers
            .filter { !$0.value.progress.finished }
            .sorted { $0.key < $1.key }
            .map { (id: $0.key, state: $0.value) }
    }

    var body: some View {
        NavigationStack(path: $path) {
            List(selection: $selectedIds) {
                if !isSelecting, let announcement = store.activeAnnouncement {
                    AnnouncementSection(announcement: announcement) {
                        withAnimation { store.dismissAnnouncement() }
                    }
                }
                if !isSelecting, let terms = store.termsToAccept {
                    TermsUpdateSection(terms: terms, server: store.serverUrl) {
                        await store.acceptCurrentTerms()
                    }
                }
                if !isSelecting, !store.activeSendTargets.isEmpty {
                    SendTargetSection(store: store) { pickingTargets = true }
                }
                if !isSelecting {
                    quickActionsSection
                }

                if !isSelecting && !sortedOutgoingTransfers.isEmpty {
                    Section(String(localized: "正在向其他设备发送")) {
                        ForEach(sortedOutgoingTransfers, id: \.id) { entry in
                            let itemName = store.items.first(where: { $0.id == entry.state.progress.itemId })?.name ?? String(localized: "文件")
                            LiveTransfer(state: entry.state) { progress in
                                VStack(alignment: .leading, spacing: 6) {
                                    HStack(spacing: 10) {
                                        Image(systemName: "arrow.up.circle.fill")
                                            .font(.title3)
                                            .foregroundStyle(Color.accentColor)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(itemName)
                                                .font(.subheadline.weight(.medium))
                                                .lineLimit(1)
                                            Text(progress.channelLabel)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                        Spacer(minLength: 8)
                                        if let summary = progress.progressSummary {
                                            Text(summary)
                                                .font(.caption.monospacedDigit())
                                                .foregroundStyle(.secondary)
                                        }
                                        Button {
                                            store.cancelOutgoingTransfer(transferId: entry.id)
                                        } label: {
                                            Image(systemName: "xmark.circle.fill")
                                                .font(.title3)
                                                .foregroundStyle(.secondary)
                                        }
                                        .buttonStyle(.borderless)
                                        .accessibilityLabel(String(localized: "取消发送"))
                                    }
                                    ProgressView(value: progress.indicatorValue)
                                        .tint(.accentColor)
                                }
                                .padding(.vertical, 2)
                            }
                        }
                    }
                }

                if store.items.isEmpty && store.pendingDrops.isEmpty {
                    Section {
                        DrawerEmptyState(title: String(localized: "暂无内容"), systemImage: "tray",
                                         message: String(localized: "点上方快捷按钮发送照片、文件或剪贴板，也可在其他 App 中「分享 → DropDrawer」。"))
                        .padding(.vertical, 12)
                        .listRowBackground(Color.clear)
                    }
                } else {
                    Section {
                        ForEach(store.pendingDrops) { pending in
                            HStack(spacing: 12) {
                                ProgressView()
                                    .frame(width: 44, height: 44)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(pending.name)
                                        .font(.body)
                                        .lineLimit(1)
                                    Text(String(localized: "正在加入…"))
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }

                        ForEach(store.items) { item in
                            HomeItemRow(
                                store: store,
                                item: item,
                                isSelecting: isSelecting,
                                onOpen: { path.append(.detail(item.id)) }
                            )
                            .tag(item.id)
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button(role: .destructive) {
                                    pendingDeleteItem = item
                                } label: {
                                    Label(String(localized: "移出"), systemImage: "trash")
                                }
                            }
                            .contextMenu {
                                itemContextMenu(for: item)
                            }
                        }
                    } header: {
                        HStack {
                            Text(String(localized: "最近传输 · \(store.items.count) 项", locale: AppLanguage.locale))
                            Spacer()
                        }
                        .textCase(nil)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .refreshable {
                await store.refreshAll()
            }
            .navigationTitle(isSelecting ? String(localized: "已选 \(selectedIds.count) 项", locale: AppLanguage.locale) : "")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(isSelecting ? .hidden : .visible, for: .tabBar)
            .toolbar {
                if isSelecting {
                    ToolbarItem(placement: .topBarLeading) {
                        let allIds = Set(store.items.map(\.id))
                        let allSelected = !allIds.isEmpty && allIds.isSubset(of: selectedIds)
                        Button(allSelected ? String(localized: "取消全选") : String(localized: "全选")) {
                            if allSelected {
                                selectedIds.subtract(allIds)
                            } else {
                                selectedIds.formUnion(allIds)
                            }
                        }
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(String(localized: "完成")) {
                            withAnimation {
                                editMode = .inactive
                                selectedIds.removeAll()
                            }
                        }
                        .fontWeight(.semibold)
                    }
                    ToolbarItemGroup(placement: .bottomBar) {
                        if store.canCreateShares {
                            Button {
                                let targets = store.items.filter { selectedIds.contains($0.id) }
                                editMode = .inactive
                                selectedIds.removeAll()
                                path.append(.shares(targets))
                            } label: {
                                Label(String(localized: "打包外链"), systemImage: "link")
                            }
                            .disabled(selectedIds.isEmpty)
                        }

                        Spacer()

                        Button(role: .destructive) {
                            confirmBatchDelete = true
                        } label: {
                            Label(String(localized: "移出 (\(selectedIds.count))"), systemImage: "trash")
                        }
                        .disabled(selectedIds.isEmpty)
                    }
                } else {
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            path.append(.devices)
                        } label: {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(store.wsConnected ? (store.p2pReady ? Color.green : Color.accentColor) : Color.red)
                                    .frame(width: 7, height: 7)
                                Text(store.wsConnected ? String(localized: "\(store.onlineDeviceCount) 台在线") : String(localized: "连接中…"))
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.primary)
                            }
                            .padding(.horizontal, 4)
                        }
                    }

                    if !store.teams.isEmpty {
                        ToolbarItem(placement: .principal) {
                            SpaceMenu(store: store) { path.append(.teams) }
                        }
                    }

                    if !store.items.isEmpty {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button(String(localized: "选择")) {
                                withAnimation { editMode = .active }
                            }
                        }
                        ToolbarItem(placement: .topBarTrailing) {
                            Menu {
                                Button {
                                    scanningPair = true
                                } label: {
                                    Label(String(localized: "扫描登录二维码"), systemImage: "qrcode.viewfinder")
                                }
                                Button {
                                    Task { await store.downloadAllPending() }
                                } label: {
                                    Label(String(localized: "全部下载"), systemImage: "arrow.down.circle")
                                }
                                Button {
                                    Task { await store.refreshAll() }
                                } label: {
                                    Label(String(localized: "刷新列表"), systemImage: "arrow.clockwise")
                                }
                                Button {
                                    path.append(.nearby)
                                } label: {
                                    Label(String(localized: "附近"), systemImage: "dot.radiowaves.left.and.right")
                                }
                                Button {
                                    path.append(.teams)
                                } label: {
                                    Label(String(localized: "团队"), systemImage: "person.2")
                                }
                                if !store.sendableDevices.isEmpty {
                                    Button {
                                        pickingTargets = true
                                    } label: {
                                        Label(String(localized: "发给指定设备"), systemImage: "scope")
                                    }
                                }
                                Divider()
                                Button(role: .destructive) {
                                    confirmClearAll = true
                                } label: {
                                    Label(String(localized: "清空全部"), systemImage: "trash")
                                }
                            } label: {
                                Image(systemName: "ellipsis")
                            }
                            .accessibilityLabel(String(localized: "更多"))
                        }
                    }
                }
            }
            .environment(\.editMode, $editMode)
            .navigationDestination(for: AppRoute.self) { route in
                switch route {
                case .detail(let itemId):
                    if let item = store.items.first(where: { $0.id == itemId }) {
                        ItemDetailView(store: store, item: item) {
                            path.append(.shares([item]))
                        }
                    } else {
                        DrawerEmptyState(title: String(localized: "条目已移出"), systemImage: "tray")
                    }
                case .shares(let targets):
                    ShareLinksView(store: store, targetItems: targets)
                case .devices:
                    DevicesView(store: store)
                case .nearby:
                    NearbyView(store: store, lan: store.lan)
                case .teams:
                    TeamsView(store: store) { path = [] }
                }
            }
            .task(id: quickSend) {
                if quickSend {
                    quickSend = false
                    showDocumentPicker = true
                }
            }
            .sheet(isPresented: $scanningPair, onDismiss: {
                if let scannedPair { store.receivePairLink(scannedPair) }
                scannedPair = nil
            }) {
                PairScanner { url in
                    scannedPair = url
                    scanningPair = false
                }
            }
            .sheet(isPresented: $pickingTargets) {
                SendTargetPicker(store: store)
            }
            .modifier(TeamInviteAlert(store: store))
            .sheet(isPresented: $showDocumentPicker) {
                DocumentPicker { urls in
                    showDocumentPicker = false
                    guard !urls.isEmpty else { return }
                    Task {
                        defer { for url in urls { try? FileManager.default.removeItem(at: url) } }
                        await store.addFiles(urls)
                    }
                }
            }
            .photosPicker(
                isPresented: $showPhotosPicker,
                selection: $pickedPhotos,
                maxSelectionCount: 20,
                matching: .any(of: [.images, .videos])
            )
            .onChange(of: pickedPhotos) { newItems in
                guard !newItems.isEmpty else { return }
                let toLoad = newItems
                pickedPhotos = []
                Task { await importPickedPhotos(toLoad) }
            }
            .confirmationDialog(
                String(localized: "清空全部内容？"),
                isPresented: $confirmClearAll,
                titleVisibility: .visible
            ) {
                Button(String(localized: "清空全部 (\(store.items.count) 项)"), role: .destructive) {
                    Task { await store.batchDelete(clearAll: true) }
                }
                Button(String(localized: "取消"), role: .cancel) {}
            } message: {
                Text(String(localized: "将清理列表中的 \(store.items.count) 项内容及其在服务器或网盘的副本。本机原文件会保留。", locale: AppLanguage.locale))
            }
            .confirmationDialog(
                String(localized: "移出此项？"),
                isPresented: Binding(
                    get: { pendingDeleteItem != nil },
                    set: { if !$0 { pendingDeleteItem = nil } }
                ),
                titleVisibility: .visible,
                presenting: pendingDeleteItem
            ) { item in
                Button(String(localized: "移出"), role: .destructive) {
                    pendingDeleteItem = nil
                    Task { await store.deleteItem(item.id) }
                }
                Button(String(localized: "取消"), role: .cancel) {
                    pendingDeleteItem = nil
                }
            } message: { item in
                Text(String(localized: "将从抽屉中移出「\(item.name)」。本机原文件会保留。", locale: AppLanguage.locale))
            }
            .confirmationDialog(
                String(localized: "移出已选内容？"),
                isPresented: $confirmBatchDelete,
                titleVisibility: .visible
            ) {
                Button(String(localized: "移出 (\(selectedIds.count) 项)", locale: AppLanguage.locale), role: .destructive) {
                    let ids = Array(selectedIds)
                    editMode = .inactive
                    selectedIds.removeAll()
                    Task { await store.batchDelete(itemIds: ids) }
                }
                Button(String(localized: "取消"), role: .cancel) {}
            } message: {
                Text(String(localized: "将从抽屉中移出已选的 \(selectedIds.count) 项内容。本机原文件会保留。", locale: AppLanguage.locale))
            }
        }
    }

    private var quickActionsSection: some View {
        Section {
            HStack(spacing: 10) {
                QuickActionTile(
                    title: String(localized: "照片"),
                    systemImage: "photo.fill",
                    tint: .blue
                ) {
                    showPhotosPicker = true
                }
                QuickActionTile(
                    title: String(localized: "文件"),
                    systemImage: "doc.fill",
                    tint: .indigo
                ) {
                    store.appendDiagnosticLog(String(localized: "打开文件选择器"))
                    showDocumentPicker = true
                }
                QuickActionTile(
                    title: String(localized: "粘贴"),
                    systemImage: "doc.on.clipboard.fill",
                    tint: .teal
                ) {
                    Task { await MediaExportHelper.pasteFromClipboard(into: store) }
                }
            }
            .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
            .listRowBackground(Color.clear)
        }
    }

    @ViewBuilder
    private func itemContextMenu(for item: DrawerItem) -> some View {
        if item.isText {
            Button {
                UIPasteboard.general.string = item.textContent ?? item.name
                store.showToast(String(localized: "已复制到剪贴板"))
            } label: {
                Label(String(localized: "复制文本"), systemImage: "doc.on.doc")
            }
        } else if let local = store.localFileURL(for: item.id) {
            ShareLink(item: local) {
                Label(String(localized: "分享…"), systemImage: "square.and.arrow.up")
            }
            if item.canSaveToPhotos {
                Button {
                    Task {
                        let ok = await MediaExportHelper.saveToPhotos(fileURL: local)
                        store.showToast(ok ? String(localized: "已保存到相册") : String(localized: "保存相册失败"))
                    }
                } label: {
                    Label(String(localized: "保存到相册"), systemImage: "square.and.arrow.down")
                }
            }
        } else {
            Button {
                Task { await store.downloadItem(item) }
            } label: {
                Label(String(localized: "下载"), systemImage: "arrow.down.circle")
            }
        }

        if store.canCreateShares {
            Button {
                path.append(.shares([item]))
            } label: {
                Label(String(localized: "创建外链"), systemImage: "link")
            }
        }

        if store.canUploadToCloud, !item.isText && !item.cloudReady, let local = store.localFileURL(for: item.id) {
            Button {
                Task { await store.cacheItemToCloud(itemId: item.id, fileURL: local) }
            } label: {
                Label(String(localized: "存到云盘"), systemImage: "icloud.and.arrow.up")
            }
        }

        Button {
            withAnimation {
                editMode = .active
                selectedIds.insert(item.id)
            }
        } label: {
            Label(String(localized: "选择"), systemImage: "checkmark.circle")
        }

        Divider()

        Button(role: .destructive) {
            pendingDeleteItem = item
        } label: {
            Label(String(localized: "移出"), systemImage: "trash")
        }
    }

    private func importPickedPhotos(_ items: [PhotosPickerItem]) async {
        var urls: [URL] = []
        for (idx, pickerItem) in items.enumerated() {
            if let picked = try? await pickerItem.loadTransferable(type: PickedMediaFile.self) {
                urls.append(picked.url)
                continue
            }
            // Fallback for types that only vend in-memory Data (e.g., some live/generated items).
            if let data = try? await pickerItem.loadTransferable(type: Data.self) {
                let ext = pickerItem.supportedContentTypes.first?.preferredFilenameExtension ?? "jpg"
                let temp = FileManager.default.temporaryDirectory
                    .appendingPathComponent("photo_\(Int(Date().timeIntervalSince1970 * 1000))_\(idx).\(ext)")
                if (try? data.write(to: temp)) != nil {
                    urls.append(temp)
                }
            }
        }
        if !urls.isEmpty {
            await store.addFiles(urls)
            for u in urls { try? FileManager.default.removeItem(at: u) }
        }
    }
}

/// Streams picked photos and large videos directly from disk via `FileRepresentation`
/// instead of buffering the entire media file into memory.
private struct PickedMediaFile: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in
            try Self.copyToTemp(received.file, defaultExt: "mov")
        }
        FileRepresentation(importedContentType: .image) { received in
            try Self.copyToTemp(received.file, defaultExt: "jpg")
        }
        FileRepresentation(importedContentType: .data) { received in
            try Self.copyToTemp(received.file, defaultExt: "bin")
        }
    }

    private static func copyToTemp(_ source: URL, defaultExt: String) throws -> PickedMediaFile {
        let ext = source.pathExtension.isEmpty ? defaultExt : source.pathExtension
        let stem = source.deletingPathExtension().lastPathComponent
        let baseName = stem.isEmpty ? "media" : stem
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(baseName)_\(UUID().uuidString.prefix(8)).\(ext)")
        try FileManager.default.copyItem(at: source, to: dest)
        return PickedMediaFile(url: dest)
    }
}

/// Native iOS 26 Search tab (renders as detached circular Liquid Glass search orb).
struct SearchTabView: View {
    @ObservedObject var store: DropDrawerStore
    @State private var path: [AppRoute] = []
    @State private var searchText: String = ""
    @State private var filterKind: ItemFilterKind = .all
    @State private var pendingDeleteItem: DrawerItem?

    private var results: [DrawerItem] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return store.items.filter { item in
            if filterKind == .file && item.isText { return false }
            if filterKind == .text && !item.isText { return false }
            if q.isEmpty { return true }
            if item.name.lowercased().contains(q) { return true }
            if (item.textContent ?? "").lowercased().contains(q) { return true }
            if (item.cleanOwnerDeviceName ?? "").lowercased().contains(q) { return true }
            return false
        }
    }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                if results.isEmpty {
                    Group {
                        if #available(iOS 17, *) {
                            ContentUnavailableView.search(text: searchText)
                        } else {
                            DrawerEmptyState(title: String(localized: "没有搜索结果"), systemImage: "magnifyingglass", message: searchText)
                        }
                    }
                    .listRowBackground(Color.clear)
                } else {
                    Section(String(localized: "匹配结果（\(results.count)）")) {
                        ForEach(results) { item in
                            HomeItemRow(
                                store: store,
                                item: item,
                                isSelecting: false,
                                onOpen: { path.append(.detail(item.id)) }
                            )
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button(role: .destructive) {
                                    pendingDeleteItem = item
                                } label: {
                                    Label(String(localized: "移出"), systemImage: "trash")
                                }
                            }
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .refreshable {
                await store.refreshAll()
            }
            .navigationTitle(String(localized: "搜索"))
            .navigationBarTitleDisplayMode(.inline)
            .searchable(
                text: $searchText,
                placement: .navigationBarDrawer(displayMode: .always),
                prompt: String(localized: "搜索文件名、文本或来源设备")
            )
            .searchScopes($filterKind) {
                ForEach(ItemFilterKind.allCases) { scope in
                    Text(scope.title).tag(scope)
                }
            }
            .navigationDestination(for: AppRoute.self) { route in
                switch route {
                case .detail(let itemId):
                    if let item = store.items.first(where: { $0.id == itemId }) {
                        ItemDetailView(store: store, item: item) {
                            path.append(.shares([item]))
                        }
                    } else {
                        DrawerEmptyState(title: String(localized: "条目已移出"), systemImage: "tray")
                    }
                case .shares(let targets):
                    ShareLinksView(store: store, targetItems: targets)
                case .devices:
                    DevicesView(store: store)
                case .nearby:
                    NearbyView(store: store, lan: store.lan)
                case .teams:
                    TeamsView(store: store) { path = [] }
                }
            }
            .confirmationDialog(
                String(localized: "移出此项？"),
                isPresented: Binding(
                    get: { pendingDeleteItem != nil },
                    set: { if !$0 { pendingDeleteItem = nil } }
                ),
                titleVisibility: .visible,
                presenting: pendingDeleteItem
            ) { item in
                Button(String(localized: "移出"), role: .destructive) {
                    pendingDeleteItem = nil
                    Task { await store.deleteItem(item.id) }
                }
                Button(String(localized: "取消"), role: .cancel) {
                    pendingDeleteItem = nil
                }
            } message: { item in
                Text(String(localized: "将从抽屉中移出「\(item.name)」。本机原文件会保留。", locale: AppLanguage.locale))
            }
        }
    }
}

private struct QuickActionTile: View {
    let title: String
    let systemImage: String
    let tint: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 7) {
                Image(systemName: systemImage)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(tint)
                Text(title)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.primary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 13)
            .background(
                Color(.secondarySystemGroupedBackground),
                in: RoundedRectangle(cornerRadius: 16, style: .continuous)
            )
        }
        .buttonStyle(.plain)
    }
}

struct LiveTransfer<Content: View>: View {
    @ObservedObject var state: TransferProgressState
    @ViewBuilder var content: (TransferProgress) -> Content

    var body: some View { content(state.progress) }
}

struct HomeItemRow: View {
    @ObservedObject var store: DropDrawerStore
    let item: DrawerItem
    let isSelecting: Bool
    let onOpen: () -> Void

    var body: some View {
        Button {
            onOpen()
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 12) {
                    ItemThumbnailView(store: store, item: item, size: 46)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.name)
                            .font(.body)
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        HStack(spacing: 5) {
                            Circle()
                                .fill(availabilityColor)
                                .frame(width: 7, height: 7)
                            Text(metaSummary)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }

                        if item.isLocked {
                            Label(String(localized: "已加密，这台设备还没有密钥"), systemImage: "lock.fill")
                                .font(.footnote)
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        } else if item.isText,
                           let preview = item.textContent?.trimmingCharacters(in: .whitespacesAndNewlines),
                           !preview.isEmpty, preview != item.name {
                            Text(preview)
                                .font(.footnote)
                                .foregroundStyle(.tertiary)
                                .lineLimit(2)
                        }
                    }

                    Spacer(minLength: 4)

                    if !isSelecting {
                        trailingControl
                    }
                }

                if let state = store.activeTransfers[item.id], !state.progress.finished {
                    LiveTransfer(state: state) { progress in
                        VStack(alignment: .leading, spacing: 3) {
                            ProgressView(value: progress.indicatorValue)
                                .tint(.accentColor)
                            HStack {
                                Text(progress.channelLabel)
                                Spacer()
                                if let summary = progress.progressSummary {
                                    Text(summary)
                                        .monospacedDigit()
                                }
                            }
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        }
                        .padding(.leading, 58)
                    }
                }
            }
            .padding(.vertical, 2)
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var trailingControl: some View {
        if store.activeTransfers[item.id]?.progress.finished == false {
            Button {
                store.cancelTransfer(for: item.id)
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(String(localized: "取消传输"))
        } else if item.isText {
            Button {
                UIPasteboard.general.string = item.textContent ?? item.name
                store.showToast(String(localized: "已复制到剪贴板"))
            } label: {
                Image(systemName: "doc.on.doc")
                    .font(.body)
                    .foregroundStyle(Color.accentColor)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(String(localized: "复制文本"))
        } else if let local = store.localFileURL(for: item.id) {
            ShareLink(item: local) {
                Image(systemName: "square.and.arrow.up")
                    .font(.body)
                    .foregroundStyle(Color.accentColor)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(String(localized: "分享或用其他 App 打开"))
        } else {
            Button {
                Task { await store.downloadItem(item) }
            } label: {
                Image(systemName: "arrow.down.circle")
                    .font(.title3)
                    .foregroundStyle(Color.accentColor)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(String(localized: "下载"))
        }
    }

    private var availabilityColor: Color {
        if store.canDownloadP2P(item) { return .green }
        if item.cloudReady { return .accentColor }
        return Color(.tertiaryLabel)
    }

    private var metaSummary: String {
        var parts = [
            formatBytes(item.size),
            DateParsing.formatRelative(item.createdAt),
        ]
        if let member = item.addedBy {
            parts.append(String(localized: "\(member) 放入"))
        }
        if let dev = item.cleanOwnerDeviceName {
            parts.append(String(localized: "来自 \(dev)"))
        }
        if !item.isText && !store.canDownloadP2P(item) && !item.cloudReady {
            parts.append(String(localized: "来源离线"))
        }
        return parts.joined(separator: " · ")
    }
}

private struct DrawerEmptyState: View {
    let title: String
    let systemImage: String
    var message: String? = nil

    var body: some View {
        if #available(iOS 17, *) {
            ContentUnavailableView {
                Label(title, systemImage: systemImage)
            } description: {
                if let message { Text(message) }
            }
        } else {
            VStack(spacing: 8) {
                Image(systemName: systemImage).font(.largeTitle).foregroundStyle(.secondary)
                Text(title).font(.headline)
                if let message { Text(message).font(.subheadline).foregroundStyle(.secondary) }
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
        }
    }
}
