import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Native iOS Share Extension: copies shared files/images/videos/text into the
/// shared App Group queue and launches DropDrawer (`dropdrawer://share`) to sync.
///
/// NOTE: Do NOT add `@objc(ShareViewController)` here — `Info.plist` declares
/// `NSExtensionPrincipalClass = $(PRODUCT_MODULE_NAME).ShareViewController`, so
/// Swift's default module-qualified Objective-C class name is required.
final class ShareViewController: UIViewController {
    private nonisolated static let defaultAppGroupId = "group.com.dropdrawer.shared"
    private static let pasteboardMetaType = "com.dropdrawer.share.meta"
    private static let pasteboardDataType = "com.dropdrawer.share.data"
    /// Keep pasteboard fallback under the Share Extension's ~120 MB RAM limit.
    private static let maxPasteboardFileBytes: Int64 = 25 * 1024 * 1024
    private let viewModel = ShareExtensionViewModel()

    override func viewDidLoad() {
        super.viewDidLoad()
        let host = UIHostingController(
            rootView: ShareProgressView(viewModel: viewModel) { [weak self] in
                self?.finish()
            }
        )
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        host.view.backgroundColor = .clear
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        host.didMove(toParent: self)

        if Self.resolveSharedContainerURL() != nil,
           let devices = UserDefaults(suiteName: Self.defaultAppGroupId)?
               .dictionary(forKey: "shareDestinations") as? [String: String], !devices.isEmpty {
            viewModel.status = .choosing(devices)
            viewModel.submit = { [weak self] ids in
                self?.viewModel.status = .processing
                self?.viewModel.submit = nil
                Task { await self?.processAttachments(targets: ids) }
            }
        } else {
            Task { await processAttachments(targets: []) }
        }
    }

    private func processAttachments(targets: [String]) async {
        let items = extensionContext?.inputItems as? [NSExtensionItem] ?? []
        if let groupURL = Self.resolveSharedContainerURL() {
            // Publish a complete batch in one move. The host must never see a
            // partial file or send a targeted share before its metadata exists.
            let fm = FileManager.default
            let root = groupURL.appendingPathComponent("pending_shares", isDirectory: true)
            let batch = "batch-" + UUID().uuidString
            let queueDir = root.appendingPathComponent("." + batch, isDirectory: true)
            defer { try? fm.removeItem(at: queueDir) }
            do {
                try fm.createDirectory(at: queueDir, withIntermediateDirectories: true)
                try JSONEncoder().encode(targets).write(to: queueDir.appendingPathComponent(".targets"))
            } catch {
                viewModel.status = .failed(String(localized: "未能读取所选内容。"))
                return
            }

            var enqueuedCount = 0
            for item in items {
                for provider in item.attachments ?? [] {
                    if await handleAttachment(provider: provider, queueDir: queueDir) {
                        enqueuedCount += 1
                    }
                }
            }

            guard enqueuedCount > 0 else {
                viewModel.status = .failed(String(localized: "未能读取所选内容。"))
                return
            }

            do {
                try fm.moveItem(at: queueDir, to: root.appendingPathComponent(batch))
            } catch {
                viewModel.status = .failed(String(localized: "未能读取所选内容。"))
                return
            }

            if let openURL = URL(string: "dropdrawer://share") {
                let opened = await openHostApp(openURL)
                if opened {
                    finish()
                    return
                }
            }

            viewModel.status = .queued(enqueuedCount)
            try? await Task.sleep(for: .milliseconds(1400))
            if !Task.isCancelled {
                finish()
            }
            return
        }

        // Sideloaded builds signed without an App Group entitlement have no
        // shared container. Fall back to a local-only, 2-minute expiring
        // pasteboard handoff for text or a single file <= 25 MB.
        await processViaPasteboardFallback(items: items)
    }

    private func processViaPasteboardFallback(items: [NSExtensionItem]) async {
        let stagingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dd_ext_\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: stagingDir) }

        var stagedCount = 0
        for item in items {
            for provider in item.attachments ?? [] {
                if await handleAttachment(provider: provider, queueDir: stagingDir) {
                    stagedCount += 1
                    break
                }
            }
            if stagedCount > 0 { break }
        }

        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: stagingDir,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ),
              let first = entries.first
        else {
            // Nothing could be read; that, not the missing App Group, is the problem.
            viewModel.status = .failed(String(localized: "未能读取所选内容。"))
            return
        }

        // The app only accepts a handoff stamped within the last two minutes
        // (the pasteboard entry expires then too), and asks before adding it.
        let stamp = String(Int(Date().timeIntervalSince1970))
        let pbItem: [String: Any]
        if first.pathExtension.lowercased() == "ddtext",
           let text = try? String(contentsOf: first, encoding: .utf8),
           let metaData = try? JSONSerialization.data(
               withJSONObject: ["kind": "text", "text": text, "ts": stamp]
           )
        {
            pbItem = [Self.pasteboardMetaType: metaData]
        } else {
            let size = (try? first.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
            guard size > 0, size <= Self.maxPasteboardFileBytes else {
                viewModel.status = .failed(String(localized: "当前自签证书未含 App Group，超过 25 MB 的文件请在 DropDrawer 内选择发送。"))
                return
            }
            guard let fileData = try? Data(contentsOf: first, options: .mappedIfSafe) else {
                viewModel.status = .failed(String(localized: "未能读取所选内容。"))
                return
            }
            let originalName = Self.stripTimestampPrefix(first.lastPathComponent)
            guard let metaData = try? JSONSerialization.data(
                withJSONObject: ["kind": "file", "name": originalName, "ts": stamp]
            ) else {
                viewModel.status = .failed(String(localized: "未能读取所选内容。"))
                return
            }
            pbItem = [
                Self.pasteboardMetaType: metaData,
                Self.pasteboardDataType: fileData,
            ]
        }

        UIPasteboard.general.setItems(
            [pbItem],
            options: [
                .localOnly: true,
                .expirationDate: Date().addingTimeInterval(120),
            ]
        )

        if let openURL = URL(string: "dropdrawer://share?source=pasteboard") {
            let opened = await openHostApp(openURL)
            if opened {
                finish()
                return
            }
        }

        viewModel.status = .handedOff
        try? await Task.sleep(for: .milliseconds(2600))
        if !Task.isCancelled {
            finish()
        }
    }

    private nonisolated static func stripTimestampPrefix(_ queued: String) -> String {
        guard let sep = queued.firstIndex(of: "_") else { return queued }
        let stamp = queued[..<sep]
        let rest = String(queued[queued.index(after: sep)...])
        guard stamp.count >= 12, stamp.allSatisfy(\.isASCII), stamp.allSatisfy(\.isNumber), !rest.isEmpty else {
            return queued
        }
        return rest
    }

    /// Reads the actual App Group entitlement from `embedded.mobileprovision`
    /// first so re-signed / sideloaded builds with custom group IDs work automatically.
    private nonisolated static func resolveSharedContainerURL() -> URL? {
        var candidates: [String] = []
        func appendUnique(_ id: String) {
            let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.contains("*"), !candidates.contains(trimmed) else { return }
            candidates.append(trimmed)
        }

        if let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
           let profile = try? Data(contentsOf: url)
        {
            let plist: Data
            if let start = profile.range(of: Data("<plist".utf8)),
               let end = profile.range(of: Data("</plist>".utf8), in: start.upperBound..<profile.endIndex)
            {
                plist = profile.subdata(in: start.lowerBound..<end.upperBound)
            } else {
                plist = profile
            }
            if let contents = (try? PropertyListSerialization.propertyList(
                from: plist, options: [], format: nil
            )) as? [String: Any],
               let entitlements = contents["Entitlements"] as? [String: Any],
               let groups = entitlements["com.apple.security.application-groups"] as? [String]
            {
                for group in groups {
                    appendUnique(group)
                }
            }
        }

        appendUnique(defaultAppGroupId)
        if let bundleId = Bundle.main.bundleIdentifier, !bundleId.isEmpty {
            let hostId: String
            if let dot = bundleId.lastIndex(of: ".") {
                hostId = String(bundleId[..<dot])
            } else {
                hostId = bundleId
            }
            appendUnique("group.\(hostId)")
            appendUnique("group.\(hostId).shared")
        }

        let fm = FileManager.default
        for id in candidates {
            if let url = fm.containerURL(forSecurityApplicationGroupIdentifier: id) {
                return url
            }
        }
        return nil
    }

    private func handleAttachment(provider: NSItemProvider, queueDir: URL) async -> Bool {
        // 1. Photos / images: prefer `loadFileRepresentation` so 48 MP photos copy
        //    from disk without decoding into RAM (120 MB Share Extension ceiling).
        if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
            if await saveFileRepresentation(
                provider: provider,
                typeId: UTType.image.identifier,
                queueDir: queueDir,
                fallbackExt: "jpg"
            ) {
                return true
            }
            if await saveImageItemFallback(provider: provider, queueDir: queueDir) {
                return true
            }
        }

        // 2. Videos: stream via file representation first (handles Photos/iCloud).
        if provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier) {
            if await saveFileRepresentation(
                provider: provider,
                typeId: UTType.movie.identifier,
                queueDir: queueDir,
                fallbackExt: "mov"
            ) {
                return true
            }
            if let url = await loadFileURL(provider: provider, typeId: UTType.movie.identifier),
               await Self.copyToQueueInBackground(
                   source: url,
                   suggestedName: provider.suggestedName,
                   queueDir: queueDir
               )
            {
                return true
            }
        }

        // 3. Files (Files app, third-party document providers): copy security-scoped URL
        //    or fall back to `loadFileRepresentation` for virtual/promised files.
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            if let url = await loadFileURL(provider: provider, typeId: UTType.fileURL.identifier),
               await Self.copyToQueueInBackground(
                   source: url,
                   suggestedName: provider.suggestedName,
                   queueDir: queueDir
               )
            {
                return true
            }
            if await saveFileRepresentation(
                provider: provider,
                typeId: UTType.item.identifier,
                queueDir: queueDir,
                fallbackExt: nil
            ) {
                return true
            }
        }

        // 4. Generic binary / document data (PDF, ZIP, audio, Office docs, etc.)
        //    that weren't advertised as `public.file-url`.
        let isPlainTextOnly = provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier)
            && !provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
        if !isPlainTextOnly, provider.hasItemConformingToTypeIdentifier(UTType.data.identifier) {
            let bestType = Self.preferredFileTypeIdentifier(for: provider) ?? UTType.data.identifier
            if await saveFileRepresentation(
                provider: provider,
                typeId: bestType,
                queueDir: queueDir,
                fallbackExt: UTType(bestType)?.preferredFilenameExtension
            ) {
                return true
            }
        }

        // 5. Plain text snippets.
        if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier),
           let text = await loadString(provider: provider, typeId: UTType.plainText.identifier),
           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            let dest = queueDir.appendingPathComponent("text_\(UUID().uuidString).ddtext")
            if (try? text.write(to: dest, atomically: true, encoding: .utf8)) != nil {
                return true
            }
        }

        // 6. URLs (treat local `file://` URLs as files, web URLs as text).
        if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier),
           let url = await loadURL(provider: provider)
        {
            if url.isFileURL {
                if await Self.copyToQueueInBackground(
                    source: url,
                    suggestedName: provider.suggestedName,
                    queueDir: queueDir
                ) {
                    return true
                }
            } else {
                let dest = queueDir.appendingPathComponent("url_\(UUID().uuidString).ddtext")
                if (try? url.absoluteString.write(to: dest, atomically: true, encoding: .utf8)) != nil {
                    return true
                }
            }
        }

        return false
    }

    private nonisolated static func preferredFileTypeIdentifier(for provider: NSItemProvider) -> String? {
        for typeId in provider.registeredTypeIdentifiers {
            guard let ut = UTType(typeId) else { continue }
            if ut == .url || ut == .plainText || ut == .utf8PlainText || ut == .text {
                continue
            }
            if ut.conforms(to: .data) || ut.conforms(to: .content) {
                return typeId
            }
        }
        return nil
    }

    /// Large files/videos take a while to copy; keep that off the main thread.
    private nonisolated static func copyToQueueInBackground(
        source: URL,
        suggestedName: String?,
        queueDir: URL
    ) async -> Bool {
        await Task.detached(priority: .userInitiated) {
            ShareViewController.copyToQueue(
                source: source,
                suggestedName: suggestedName,
                fallbackExt: nil,
                queueDir: queueDir
            )
        }.value
    }

    private nonisolated static func copyToQueue(
        source: URL,
        suggestedName: String?,
        fallbackExt: String?,
        queueDir: URL
    ) -> Bool {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let rawName = resolvedFileName(
            source: source,
            suggestedName: suggestedName,
            fallbackExt: fallbackExt
        )
        // "<digits>_<name>": the app strips the prefix again (queuedOriginalName);
        // the random tail keeps two same-named files from one share apart.
        let stamp = "\(Int(Date().timeIntervalSince1970 * 1000))\(Int.random(in: 1000...9999))"
        let dest = queueDir.appendingPathComponent("\(stamp)_\(rawName)")
        // The app may already be consuming this directory. Publish only complete copies.
        let staging = queueDir.appendingPathComponent(".\(UUID().uuidString)")
        let fm = FileManager.default
        defer { try? fm.removeItem(at: staging) }
        do {
            try fm.copyItem(at: source, to: staging)
            try fm.moveItem(at: staging, to: dest)
            return true
        } catch {
            return false
        }
    }

    private nonisolated static func resolvedFileName(
        source: URL,
        suggestedName: String?,
        fallbackExt: String?
    ) -> String {
        let sourceName = source.lastPathComponent
        let sourceExt = source.pathExtension
        if let suggested = suggestedName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !suggested.isEmpty
        {
            let clean = suggested.replacingOccurrences(of: "/", with: "_")
            if !(clean as NSString).pathExtension.isEmpty {
                return clean
            }
            if !sourceExt.isEmpty {
                return "\(clean).\(sourceExt)"
            }
            if let fallbackExt, !fallbackExt.isEmpty {
                return "\(clean).\(fallbackExt)"
            }
            return clean
        }
        if !sourceName.isEmpty && sourceName != "/" {
            return sourceName
        }
        if let fallbackExt, !fallbackExt.isEmpty {
            return "shared_\(UUID().uuidString).\(fallbackExt)"
        }
        return "shared_\(UUID().uuidString)"
    }

    private func saveFileRepresentation(
        provider: NSItemProvider,
        typeId: String,
        queueDir: URL,
        fallbackExt: String?
    ) async -> Bool {
        let suggested = provider.suggestedName
        return await withCheckedContinuation { cont in
            _ = provider.loadFileRepresentation(forTypeIdentifier: typeId) { url, _ in
                // The file is only valid inside this handler, which runs off the main thread.
                guard let url else {
                    cont.resume(returning: false)
                    return
                }
                cont.resume(
                    returning: Self.copyToQueue(
                        source: url,
                        suggestedName: suggested,
                        fallbackExt: fallbackExt,
                        queueDir: queueDir
                    )
                )
            }
        }
    }

    private func loadFileURL(provider: NSItemProvider, typeId: String) async -> URL? {
        await withCheckedContinuation { cont in
            provider.loadItem(forTypeIdentifier: typeId, options: nil) { item, _ in
                if let url = item as? URL {
                    cont.resume(returning: url)
                } else if let data = item as? Data,
                          let str = String(data: data, encoding: .utf8),
                          let url = URL(string: str),
                          url.isFileURL
                {
                    cont.resume(returning: url)
                } else {
                    cont.resume(returning: nil)
                }
            }
        }
    }

    private func loadURL(provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { cont in
            provider.loadItem(forTypeIdentifier: UTType.url.identifier, options: nil) { item, _ in
                if let url = item as? URL {
                    cont.resume(returning: url)
                } else if let str = item as? String, let url = URL(string: str) {
                    cont.resume(returning: url)
                } else {
                    cont.resume(returning: nil)
                }
            }
        }
    }

    private func loadString(provider: NSItemProvider, typeId: String) async -> String? {
        await withCheckedContinuation { cont in
            provider.loadItem(forTypeIdentifier: typeId, options: nil) { item, _ in
                cont.resume(returning: item as? String)
            }
        }
    }

    private func saveImageItemFallback(provider: NSItemProvider, queueDir: URL) async -> Bool {
        let suggested = provider.suggestedName
        return await withCheckedContinuation { cont in
            provider.loadItem(forTypeIdentifier: UTType.image.identifier, options: nil) { item, _ in
                if let url = item as? URL {
                    cont.resume(
                        returning: Self.copyToQueue(
                            source: url,
                            suggestedName: suggested,
                            fallbackExt: "jpg",
                            queueDir: queueDir
                        )
                    )
                } else if let image = item as? UIImage, let data = image.jpegData(compressionQuality: 0.92) {
                    let stamp = "\(Int(Date().timeIntervalSince1970 * 1000))\(Int.random(in: 1000...9999))"
                    let dest = queueDir.appendingPathComponent("\(stamp)_image.jpg")
                    cont.resume(returning: (try? data.write(to: dest, options: .atomic)) != nil)
                } else if let data = item as? Data {
                    let stamp = "\(Int(Date().timeIntervalSince1970 * 1000))\(Int.random(in: 1000...9999))"
                    let dest = queueDir.appendingPathComponent("\(stamp)_image.jpg")
                    cont.resume(returning: (try? data.write(to: dest, options: .atomic)) != nil)
                } else {
                    cont.resume(returning: false)
                }
            }
        }
    }

    /// Opens the host app if the system lets the extension do so.
    private func openHostApp(_ url: URL) async -> Bool {
        await withCheckedContinuation { cont in
            var responder: UIResponder? = self
            while let current = responder {
                if let app = current as? UIApplication {
                    app.open(url, options: [:]) { success in
                        cont.resume(returning: success)
                    }
                    return
                }
                responder = current.next
            }
            cont.resume(returning: false)
        }
    }

    private func finish() {
        extensionContext?.completeRequest(returningItems: nil)
    }
}

@MainActor
private final class ShareExtensionViewModel: ObservableObject {
    var submit: (([String]) -> Void)?

    enum Status {
        case choosing([String: String])
        case processing
        case queued(Int)
        /// Passed on through the pasteboard; the app must be opened to confirm.
        case handedOff
        case failed(String)
    }

    @Published var status: Status = .processing
}

private struct ShareProgressView: View {
    @ObservedObject var viewModel: ShareExtensionViewModel
    let onDismiss: () -> Void
    @State private var selected = Set<String>()

    var body: some View {
        VStack(spacing: 12) {
            switch viewModel.status {
            case .choosing(let devices):
                Text("发送给").font(.headline)
                List(devices.keys.sorted(), id: \.self) { id in
                    Button {
                        if !selected.insert(id).inserted { selected.remove(id) }
                    } label: {
                        Label(devices[id] ?? id, systemImage: selected.contains(id) ? "checkmark.circle.fill" : "circle")
                    }
                }
                Button(selected.isEmpty ? String(localized: "发送到全部设备") : String(localized: "发送到所选设备")) {
                    viewModel.submit?(selected.sorted())
                }
                .buttonStyle(.borderedProminent)
                Button(String(localized: "取消"), role: .cancel, action: onDismiss)
            case .processing:
                ProgressView()
                Text(String(localized: "正在发送到 DropDrawer…"))
                    .font(.subheadline.weight(.medium))
            case .queued(let count):
                Image(systemName: "checkmark.circle.fill")
                    .font(.title)
                    .foregroundStyle(.green)
                Text(String(localized: "已加入 \(count) 项到 DropDrawer"))
                    .font(.subheadline.weight(.semibold))
                Text(String(localized: "打开 DropDrawer 即可自动同步"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button(String(localized: "完成"), action: onDismiss)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .padding(.top, 2)
            case .handedOff:
                Image(systemName: "checkmark.circle.fill")
                    .font(.title)
                    .foregroundStyle(.green)
                Text(String(localized: "已交给 DropDrawer"))
                    .font(.subheadline.weight(.semibold))
                Text(String(localized: "请在 2 分钟内打开 DropDrawer，确认后加入抽屉"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button(String(localized: "完成"), action: onDismiss)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .padding(.top, 2)
            case .failed(let message):
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.title)
                    .foregroundStyle(.orange)
                Text(message)
                    .font(.subheadline)
                    .multilineTextAlignment(.center)
                Button(String(localized: "关闭"), action: onDismiss)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .padding(.top, 2)
            }
        }
        .padding(24)
        .frame(maxWidth: 280)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }
}
