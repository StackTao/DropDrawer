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
    // MARK: - Adding Files & Text

    public func addText(_ text: String) async {
        _ = await importText(text)
    }

    func importText(_ text: String, retryKey: String? = nil, queuedTargets: [String]? = nil) async -> Bool {
        guard let api, let deviceId else { return false }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let firstLine = trimmed.split(whereSeparator: \.isNewline).first.map(String.init) ?? trimmed
        let title = firstLine.count > 48 ? String(firstLine.prefix(48)) + "…" : firstLine
        let size = Int64(trimmed.utf8.count)
        // Queued share-extension entries always go to the account's own drawer.
        let space = retryKey == nil ? teamId : nil
        do {
            let sealed = try sealNewItem(plainSize: size, text: trimmed, thumbnail: nil, teamId: space)
            let created = try await api.createItem(
                deviceId: deviceId,
                kind: "text",
                // An encrypted text's name must not carry its words.
                name: sealed.record == nil ? title : String(localized: "文字", bundle: Bundle.module),
                size: sealed.size,
                mimeType: "text/plain",
                textContent: sealed.text,
                transferMode: "cloud_cached",
                ttlHours: defaultTtlHours > 0 ? defaultTtlHours : nil,
                retryKey: retryKey,
                targetDeviceIds: queuedTargets ?? activeSendTargets,
                teamId: space,
                encryption: sealed.record
            )
            guard self.api === api else { return false }
            if teamId == created.teamId {
                items.removeAll { $0.id == created.id }
                items.insert(e2ee.readable(created), at: 0)
            }
            showToast(String(localized: "已同步文本", bundle: Bundle.module))
            return true
        } catch {
            guard self.api === api else { return false }
            showToast(String(localized: "发送文本失败：\(error.localizedDescription)", bundle: Bundle.module))
            return false
        }
    }

    public func addFiles(_ urls: [URL]) async {
        guard let api, deviceId != nil else { return }
        // Staging and uploading can outlast the drawer selection.
        let space = teamId, targets = activeSendTargets
        appendDiagnosticLog(String(localized: "开始导入 \(urls.count) 个文件", bundle: Bundle.module))
        var staged: [(file: URL, pending: PendingDrop)] = []
        for source in urls {
            let name = source.lastPathComponent.isEmpty ? "file_\(Int(Date().timeIntervalSince1970))" : source.lastPathComponent
            let pending = PendingDrop(name: name)
            pendingDrops.insert(pending, at: 0)
            do {
                let copy = try await copyIntoManagedDocuments(sourceURL: source, preferredName: name, api: api)
                guard self.api === api else { return }
                if Self.isInDocumentsInbox(source, inboxDirectory: documentsRoot.appendingPathComponent("Inbox")) {
                    try? FileManager.default.removeItem(at: source)
                }
                staged.append((copy, pending))
            } catch {
                guard self.api === api else { return }
                pendingDrops.removeAll { $0.id == pending.id }
                appendDiagnosticLog(String(localized: "文件暂存失败", bundle: Bundle.module))
                showToast(String(localized: "添加失败：\(error.localizedDescription)", bundle: Bundle.module))
            }
        }
        for entry in staged {
            guard self.api === api else { return }
            _ = await addFile(entry.file, preferredName: entry.pending.name, space: space,
                              targets: targets, stagedDrop: entry.pending)
        }
    }

    func addFile(
        _ sourceURL: URL,
        preferredName: String? = nil,
        retryKey: String? = nil,
        space: String?,
        targets: [String],
        stagedDrop: PendingDrop? = nil
    ) async -> Bool {
        guard let api, let deviceId else { return false }
        let name = preferredName ?? sourceURL.lastPathComponent
        let pending = stagedDrop ?? PendingDrop(name: name)
        if stagedDrop == nil { pendingDrops.insert(pending, at: 0) }
        defer { pendingDrops.removeAll { $0.id == pending.id } }

        do {
            let attrs = try FileManager.default.attributesOfItem(atPath: sourceURL.path)
            let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            appendDiagnosticLog(String(localized: "正在创建文件条目", bundle: Bundle.module))
            let mime = UTType(filenameExtension: sourceURL.pathExtension)?.preferredMIMEType
            let thumb = makeThumbnailBase64(for: sourceURL)

            let thresholdBytes = Int64(autoCloudThresholdMb) * 1024 * 1024
            let shouldUploadCloud: Bool
            let transferMode: String
            switch dropPolicy {
            case .p2pOnly:
                shouldUploadCloud = false
                transferMode = "p2p_only"
            case .cloudCached:
                shouldUploadCloud = true
                transferMode = "cloud_cached"
            case .smart:
                if size <= thresholdBytes {
                    shouldUploadCloud = true
                    transferMode = "hybrid"
                } else {
                    shouldUploadCloud = false
                    transferMode = "p2p_only"
                }
            }

            let sealed = try sealNewItem(plainSize: size, text: nil, thumbnail: thumb, teamId: space, name: name)
            // An encrypted name stays on this device; the server keeps a placeholder.
            let nameSealed = sealed.record?.sealedName != nil
            let created = e2ee.readable(try await api.createItem(
                deviceId: deviceId,
                kind: "file",
                name: nameSealed ? DrawerItem.sealedFileName : name,
                size: sealed.size,
                mimeType: nameSealed ? nil : mime,
                thumbnailBase64: sealed.thumbnail,
                transferMode: canUploadToCloud ? transferMode : "p2p_only",
                ttlHours: defaultTtlHours > 0 ? defaultTtlHours : nil,
                retryKey: retryKey,
                targetDeviceIds: targets,
                teamId: space,
                encryption: sealed.record
            ))
            guard self.api === api else { return false }
            // A prior run may have saved the managed copy before the queue entry was removed.
            let localCopy: URL
            if retryKey != nil, let existing = localFileURL(for: created.id) {
                localCopy = existing
            } else if retryKey != nil {
                localCopy = try await copyIntoManagedDocuments(sourceURL: sourceURL, preferredName: name, api: api)
                guard self.api === api else { return false }
            } else {
                localCopy = sourceURL
            }
            if teamId == created.teamId {
                items.removeAll { $0.id == created.id }
                items.insert(created, at: 0)
            }
            // Remove the placeholder row before cloud upload starts so the
            // list never shows both "正在加入…" and the uploading item row.
            pendingDrops.removeAll { $0.id == pending.id }
            localFilePaths[created.id] = localCopy.path
            storage.localFilePaths = localFilePaths

            if p2pReady {
                _ = try? p2p.registerFile(itemId: created.id, path: localCopy.path)
            }

            if created.cloudReady { return true }
            if created.transferMode != "p2p_only" && canUploadToCloud {
                await cacheItemToCloud(created, fileURL: localCopy)
            } else if shouldUploadCloud && !canUploadToCloud {
                showToast(String(localized: "服务器已关闭云端上传，文件将只通过 P2P 传输", bundle: Bundle.module))
            } else {
                showToast(String(localized: "已加入列表（P2P 直连）", bundle: Bundle.module))
            }
            return true
        } catch {
            guard self.api === api else { return false }
            appendDiagnosticLog(String(localized: "文件导入失败", bundle: Bundle.module))
            showToast(String(localized: "添加失败：\(error.localizedDescription)", bundle: Bundle.module))
            return false
        }
    }

    func syncBackgroundExecutionGuard() {
        #if os(iOS)
        let hasActive = activeTransfers.values.contains(where: { !$0.progress.finished })
            || outgoingTransfers.values.contains(where: { !$0.progress.finished })
        if hasActive && backgroundTaskId == .invalid {
            backgroundTaskId = UIApplication.shared.beginBackgroundTask(withName: "DropDrawerTransfer") { [weak self] in
                Task { @MainActor in
                    guard let self, self.backgroundTaskId != .invalid else { return }
                    let id = self.backgroundTaskId
                    self.backgroundTaskId = .invalid
                    UIApplication.shared.endBackgroundTask(id)
                }
            }
        } else if !hasActive && backgroundTaskId != .invalid {
            let id = backgroundTaskId
            backgroundTaskId = .invalid
            UIApplication.shared.endBackgroundTask(id)
        }
        #endif
    }

    func resumePendingCloudUploads() {
        guard let api, !pendingCloudUploads.isEmpty else { return }
        let itemsById = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        var changed = false
        var toResume: [(String, URL)] = []
        for (itemId, path) in pendingCloudUploads {
            guard let item = itemsById[itemId] else { continue }
            guard !item.cloudReady,
                  FileManager.default.fileExists(atPath: path)
            else {
                pendingCloudUploads.removeValue(forKey: itemId)
                changed = true
                continue
            }
            if activeCancelTokens[itemId] == nil {
                toResume.append((itemId, URL(fileURLWithPath: path)))
            }
        }
        if changed {
            storage.pendingCloudUploads = pendingCloudUploads
        }
        for (itemId, fileURL) in toResume {
            Task {
                guard self.api === api else { return }
                await cacheItemToCloud(itemId: itemId, fileURL: fileURL)
            }
        }
    }

    public func cacheItemToCloud(itemId: String, fileURL: URL) async {
        guard let item = items.first(where: { $0.id == itemId }) else { return }
        await cacheItemToCloud(item, fileURL: fileURL)
    }

    private func cacheItemToCloud(_ item: DrawerItem, fileURL: URL) async {
        let itemId = item.id
        guard let api, activeCancelTokens[itemId] == nil else { return }
        guard canUploadToCloud else {
            showToast(String(localized: "服务器已关闭云端上传，请使用设备间 P2P 传输", bundle: Bundle.module))
            return
        }
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            pendingCloudUploads.removeValue(forKey: itemId)
            storage.pendingCloudUploads = pendingCloudUploads
            return
        }
        let cancelToken = TransferCancelToken()
        activeCancelTokens[itemId] = cancelToken
        cloudTransferSpeedMeters[itemId] = TransferSpeedMeter()
        appendDiagnosticLog(String(localized: "开始云端上传", bundle: Bundle.module))
        transferReports.begin("upload:\(itemId)")
        pendingCloudUploads[itemId] = fileURL.path
        storage.pendingCloudUploads = pendingCloudUploads
        updateTransfer(TransferProgress(
            itemId: itemId,
            transferred: 0,
            total: 0,
            speedBps: 0,
            channel: "upload",
            finished: false
        ))
        syncBackgroundExecutionGuard()
        var upload: URL?
        defer {
            if let upload, upload != fileURL { try? FileManager.default.removeItem(at: upload) }
        }
        do {
            // Encrypted items upload an encrypted copy.
            let source = try await uploadCopy(item: item, file: fileURL)
            upload = source
            let updated = try await api.uploadItemFile(
                itemId: itemId,
                fileURL: source,
                onProgress: { [weak self] sent, total in
                    Task { @MainActor in
                        guard let self, self.activeCancelTokens[itemId] === cancelToken,
                              !cancelToken.isCancelled, let current = self.activeTransfers[itemId]?.progress,
                              !current.awaitingUploadConfirmation, sent >= current.transferred else { return }
                        let speedBps = self.cloudTransferSpeedMeters[itemId]?.sample(bytes: sent) ?? 0
                        self.updateTransfer(TransferProgress(
                            itemId: itemId,
                            transferred: sent,
                            total: total,
                            speedBps: speedBps,
                            channel: "upload",
                            finished: false
                        ))
                    }
                },
                onAwaitingConfirmation: { [weak self] total in
                    Task { @MainActor in
                        guard let self, self.activeCancelTokens[itemId] === cancelToken,
                              !cancelToken.isCancelled, let current = self.activeTransfers[itemId]?.progress,
                              !current.awaitingUploadConfirmation else { return }
                        self.cloudTransferSpeedMeters.removeValue(forKey: itemId)
                        self.updateTransfer(TransferProgress(
                            itemId: itemId,
                            transferred: total,
                            total: total,
                            speedBps: 0,
                            channel: "upload",
                            finished: false,
                            awaitingUploadConfirmation: true
                        ))
                    }
                },
                cancelToken: cancelToken
            )
            guard self.api === api else { return }
            pendingCloudUploads.removeValue(forKey: itemId)
            storage.pendingCloudUploads = pendingCloudUploads
            if let idx = items.firstIndex(where: { $0.id == updated.id }) {
                items[idx] = e2ee.readable(updated)
            }
            activeTransfers.removeValue(forKey: itemId)
            activeCancelTokens.removeValue(forKey: itemId)
            cloudTransferSpeedMeters.removeValue(forKey: itemId)
            syncBackgroundExecutionGuard()
            appendDiagnosticLog(String(localized: "已缓存到云盘", bundle: Bundle.module))
            reportCloud("upload:\(itemId)", .send, .ok, bytes: updated.size)
            showToast(String(localized: "已缓存到云盘", bundle: Bundle.module))
        } catch is TransferCancelledError {
            guard self.api === api else { return }
            pendingCloudUploads.removeValue(forKey: itemId)
            storage.pendingCloudUploads = pendingCloudUploads
            activeTransfers.removeValue(forKey: itemId)
            activeCancelTokens.removeValue(forKey: itemId)
            cloudTransferSpeedMeters.removeValue(forKey: itemId)
            syncBackgroundExecutionGuard()
            reportCloud("upload:\(itemId)", .send, .cancelled, bytes: 0)
            showToast(String(localized: "已取消上传", bundle: Bundle.module))
        } catch {
            guard self.api === api else { return }
            activeTransfers.removeValue(forKey: itemId)
            activeCancelTokens.removeValue(forKey: itemId)
            cloudTransferSpeedMeters.removeValue(forKey: itemId)
            syncBackgroundExecutionGuard()
            appendDiagnosticLog(String(localized: "云端上传失败", bundle: Bundle.module))
            reportCloud("upload:\(itemId)", .send, .failed, bytes: 0, error: error)
            showToast(String(localized: "云盘上传失败：\(error.localizedDescription)", bundle: Bundle.module))
        }
    }
}
