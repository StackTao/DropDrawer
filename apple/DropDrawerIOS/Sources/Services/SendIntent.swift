import AppIntents
import DropDrawerCore
import Foundation

struct SendToDropDrawer: AppIntent {
    static let title: LocalizedStringResource = "发送到 DropDrawer"
    static let openAppWhenRun = true
    @MainActor static weak var store: DropDrawerStore?

    @Parameter(title: "文件", supportedTypeIdentifiers: ["public.item"])
    var files: [IntentFile]

    @MainActor
    func perform() async throws -> some IntentResult {
        guard let store = Self.store, store.isLoggedIn else { throw SignInRequired() }
        let fm = FileManager.default
        let staging = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: staging) }
        let urls = try files.map { file -> URL in
            if let url = file.fileURL { return url }
            // Some Shortcuts actions hand over data without a backing URL.
            let folder = staging.appendingPathComponent(UUID().uuidString)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let name = (file.filename as NSString).lastPathComponent
            guard !["", ".", "..", "/"].contains(name) else { throw CocoaError(.fileWriteInvalidFileName) }
            let url = folder.appendingPathComponent(name)
            try file.data.write(to: url)
            return url
        }
        await store.addFiles(urls)
        return .result()
    }

    private struct SignInRequired: Error, CustomLocalizedStringResourceConvertible {
        var localizedStringResource: LocalizedStringResource { "请先登录以同步分享的文件" }
    }
}
