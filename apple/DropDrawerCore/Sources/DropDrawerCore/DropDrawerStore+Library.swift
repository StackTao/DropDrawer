import Foundation
import CryptoKit
import ImageIO
import Combine
import SwiftUI
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
import UserNotifications
#endif

extension DropDrawerStore {
    // MARK: - Share Links

    public func createShareLink(
        items targetItems: [DrawerItem],
        title: String? = nil,
        passcode: String? = nil,
        expiresHours: Int? = nil,
        maxDownloads: Int? = nil
    ) async throws -> ShareLinkInfo {
        guard let api else { throw APIError.message(String(localized: "未登录", bundle: Bundle.module)) }
        guard canCreateShares else { throw APIError.message(String(localized: "服务器已关闭外链分享", bundle: Bundle.module)) }
        if clientConfig?.features.shareRequiresPasscode == true,
           (passcode ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw APIError.message(String(localized: "服务器要求外链必须设置提取码", bundle: Bundle.module))
        }
        let shareKeys = try e2ee.shareKeys(for: targetItems)
        // Older servers require a cloud copy before creating a file share, and
        // only the cloud copy of an encrypted file can be opened in a browser.
        for item in targetItems where (!browserShareEnabled || item.encryption != nil) && !item.isText && !item.cloudReady {
            guard self.api === api else { throw CancellationError() }
            if let local = localFileURL(for: item.id) {
                await cacheItemToCloud(itemId: item.id, fileURL: local)
            }
        }
        guard self.api === api else { throw CancellationError() }
        let info: ShareLinkInfo
        if targetItems.count == 1, let only = targetItems.first {
            info = try await api.createShareLink(
                itemId: only.id,
                passcode: passcode,
                expiresHours: expiresHours,
                maxDownloads: maxDownloads,
                e2ee: shareKeys
            )
        } else {
            info = try await api.createBatchShareLink(
                itemIds: targetItems.map(\.id),
                title: title,
                passcode: passcode,
                expiresHours: expiresHours,
                maxDownloads: maxDownloads,
                e2ee: shareKeys
            )
        }
        guard self.api === api else { throw CancellationError() }
        await refreshShareLinks()
        guard self.api === api else { throw CancellationError() }
        return info
    }

    public func deleteShareLink(code: String) async {
        guard let api else { return }
        do {
            try await api.deleteShareLink(code: code)
            guard self.api === api else { return }
            shareLinks.removeAll { $0.code == code }
            showToast(String(localized: "已撤销外链", bundle: Bundle.module))
        } catch {
            guard self.api === api else { return }
            showToast(String(localized: "撤销失败：\(error.localizedDescription)", bundle: Bundle.module))
        }
    }

    // MARK: - Storage Backends

    public func addStorageBackend(
        name: String,
        config: [String: JSONValue],
        isDefault: Bool
    ) async throws {
        guard let api else { throw APIError.message(String(localized: "未登录", bundle: Bundle.module)) }
        _ = try await api.createStorageBackend(name: name, config: config, isDefault: isDefault)
        await refreshStorageBackends()
    }

    public func getStorageCapacity(id: String) async throws -> Int? {
        guard let api else { throw APIError.message(String(localized: "未登录", bundle: Bundle.module)) }
        return try await api.getStorageCapacity(id: id)
    }

    public func updateStorageBackend(
        id: String,
        name: String,
        config: [String: JSONValue]
    ) async throws {
        guard let api else { throw APIError.message(String(localized: "未登录", bundle: Bundle.module)) }
        let backends = try await api.updateStorageBackend(id: id, name: name, config: config)
        guard self.api === api else { return }
        storageRevision += 1
        storageBackends = backends
    }

    public func setDefaultStorageBackend(id: String) async throws {
        guard let api else { throw APIError.message(String(localized: "未登录", bundle: Bundle.module)) }
        let backends = try await api.setDefaultStorageBackend(id: id)
        guard self.api === api else { return }
        storageRevision += 1
        storageBackends = backends
    }

    public func removeStorageBackend(id: String) async {
        guard let api else { return }
        do {
            try await api.deleteStorageBackend(id: id)
            guard self.api === api else { return }
            storageBackends.removeAll { $0.id == id }
            showToast(String(localized: "已删除存储策略", bundle: Bundle.module))
        } catch {
            guard self.api === api else { return }
            showToast(String(localized: "删除失败：\(error.localizedDescription)", bundle: Bundle.module))
        }
    }

    public func testStorageBackend(id: String) async throws -> (Bool, String) {
        guard let api else { throw APIError.message(String(localized: "未登录", bundle: Bundle.module)) }
        return try await api.checkStorageHealth(id: id)
    }

    public func startGoogleDriveOAuth(
        name: String,
        clientId: String,
        clientSecret: String,
        folderId: String,
        isDefault: Bool
    ) async throws -> (url: URL, confirmation: String?) {
        guard let api else { throw APIError.message(String(localized: "未登录", bundle: Bundle.module)) }
        return try await api.startGoogleOAuth(
            name: name,
            clientId: clientId,
            clientSecret: clientSecret,
            folderId: folderId,
            isDefault: isDefault
        )
    }

    // MARK: - App Group Share Queue Consumption

    public func consumeSharedAppGroupQueue() async {
        guard let api, deviceId != nil else { return }
        let fm = FileManager.default
        for queue in shareQueues {
            guard let entries = try? fm.contentsOfDirectory(at: queue, includingPropertiesForKeys: nil,
                                                           options: [.skipsHiddenFiles]) else { continue }
            for entry in entries {
                guard self.api === api else { return }
                guard entry.hasDirectoryPath else {
                    // Legacy queues contain loose files without target metadata.
                    await consume(entry, prefix: "", targets: nil)
                    continue
                }
                guard entry.lastPathComponent.hasPrefix("batch-"),
                      let data = try? Data(contentsOf: entry.appendingPathComponent(".targets")),
                      let targets = try? JSONDecoder().decode([String].self, from: data),
                      targets.allSatisfy({ !$0.isEmpty }),
                      let files = try? fm.contentsOfDirectory(at: entry, includingPropertiesForKeys: nil,
                                                              options: [.skipsHiddenFiles]) else { continue }
                for url in files { await consume(url, prefix: entry.lastPathComponent + "/", targets: targets) }
                if let remaining = try? fm.contentsOfDirectory(atPath: entry.path), remaining == [".targets"] {
                    try? fm.removeItem(at: entry)
                }
            }
        }

        func consume(_ url: URL, prefix: String, targets: [String]?) async {
            guard self.api === api else { return }
            guard importingQueueEntries.insert(url).inserted else { return }
            defer { importingQueueEntries.remove(url) }
            // The extension gives each handoff a unique queue name. Keep that
            // identifier across retries without putting the filename in a header.
            let retryKey = SHA256.hash(data: Data((prefix + url.lastPathComponent).utf8))
                .map { String(format: "%02x", $0) }.joined()
            let originalName = Self.queuedOriginalName(url.lastPathComponent)
            let imported: Bool
            if originalName == nil && url.pathExtension.lowercased() == "ddtext" {
                guard let text = try? String(contentsOf: url, encoding: .utf8) else { return }
                imported = await importText(text, retryKey: retryKey, queuedTargets: targets)
            } else {
                imported = await addFile(url, preferredName: originalName, retryKey: retryKey,
                                         space: nil, targets: targets ?? activeSendTargets)
            }
            if imported && self.api === api { try? fm.removeItem(at: url) }
        }
    }

    /// `"<milliseconds>_<name>"` as written by the Share Extension → `<name>`.
    nonisolated static func queuedOriginalName(_ queued: String) -> String? {
        guard let separator = queued.firstIndex(of: "_") else { return nil }
        let stamp = queued[..<separator]
        let name = String(queued[queued.index(after: separator)...])
        guard stamp.count >= 12, stamp.allSatisfy(\.isASCII), stamp.allSatisfy(\.isNumber),
              !name.isEmpty
        else { return nil }
        return name
    }

    // MARK: - Local File & Thumbnail Helpers

    /// Copies a security-scoped or FileProvider URL (such as iCloud Drive) into
    /// a local sandbox path via `NSFileCoordinator`, rejecting folders/packages
    /// that cannot be streamed directly as a single file.
    public nonisolated static func copyCoordinatedItem(from sourceURL: URL, to destURL: URL) throws {
        var coordError: NSError?
        var innerError: Error?
        let coordinator = NSFileCoordinator()
        coordinator.coordinate(readingItemAt: sourceURL, options: [], error: &coordError) { coordinatedURL in
            do {
                let fm = FileManager.default
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: coordinatedURL.path, isDirectory: &isDir), isDir.boolValue {
                    throw NSError(
                        domain: "DropDrawer",
                        code: 1001,
                        userInfo: [
                            NSLocalizedDescriptionKey: String(
                                localized: "暂不支持直接上传文件夹或文档包，请先压缩为 ZIP 后再上传",
                                bundle: Bundle.module
                            )
                        ]
                    )
                }
                let parent = destURL.deletingLastPathComponent()
                if !fm.fileExists(atPath: parent.path) {
                    try fm.createDirectory(at: parent, withIntermediateDirectories: true)
                }
                try fm.copyItem(at: coordinatedURL, to: destURL)
            } catch {
                innerError = error
            }
        }
        if let innerError { throw innerError }
        if let coordError { throw coordError }
    }

    func copyIntoManagedDocuments(sourceURL: URL, preferredName: String, api: APIClient) async throws -> URL {
        // A private temporary name keeps an unfinished copy out of Documents, including across logout.
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try await Task.detached(priority: .userInitiated) {
            let scoped = sourceURL.startAccessingSecurityScopedResource()
            defer { if scoped { sourceURL.stopAccessingSecurityScopedResource() } }
            try Self.copyCoordinatedItem(from: sourceURL, to: temporary)
        }.value
        guard self.api === api else { throw CancellationError() }
        // Select and publish the destination together on the main actor.
        let stamp = String(Int(Date().timeIntervalSince1970 * 1000))
        let dest = availableFileURL(for: preferredName, suffix: stamp)
        try FileManager.default.moveItem(at: temporary, to: dest)
        return dest
    }

    func reserveDownloadDestination(for fileName: String, itemId: String) -> URL {
        let otherPaths = Set(localFilePaths.filter { $0.key != itemId }.values.map { $0.lowercased() })
            .union(downloadDestinations.values.map { $0.lowercased() })
        let dest: URL
        if let current = localFilePaths[itemId], !otherPaths.contains(current.lowercased()) {
            dest = URL(fileURLWithPath: current)
        } else {
            // Names come from other devices: "." / ".." would point at a directory.
            let last = (fileName as NSString).lastPathComponent
            let safeName = ["", ".", "..", "/"].contains(last) ? itemId : last
            dest = availableFileURL(for: safeName, suffix: String(itemId.prefix(6)))
        }
        downloadDestinations[itemId] = dest.path
        return dest
    }

    func availableFileURL(for name: String, suffix: String) -> URL {
        let occupied = Set(localFilePaths.values.map { $0.lowercased() })
            .union(downloadDestinations.values.map { $0.lowercased() })
        let dir = downloadsDirectory()
        var dest = dir.appendingPathComponent(name)
        let stem = dest.deletingPathExtension().lastPathComponent
        let ext = dest.pathExtension
        var attempt = 0
        while occupied.contains(dest.path.lowercased()) || FileManager.default.fileExists(atPath: dest.path) {
            attempt += 1
            let base = attempt == 1 ? "\(stem)_\(suffix)" : "\(stem)_\(suffix)_\(attempt)"
            dest = dir.appendingPathComponent(ext.isEmpty ? base : "\(base).\(ext)")
        }
        return dest
    }

    func makeThumbnailBase64(for fileURL: URL) -> String? {
        guard let src = CGImageSourceCreateWithURL(fileURL as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 256,
        ]
        guard let cgImg = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary) else {
            return nil
        }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, cgImg, [kCGImageDestinationLossyCompressionQuality: 0.78] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return (out as Data).base64EncodedString()
    }
}
