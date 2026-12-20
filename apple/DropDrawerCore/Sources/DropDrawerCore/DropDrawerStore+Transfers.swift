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
    // MARK: - Download & Cancel

    public func downloadItem(
        _ item: DrawerItem,
        preferReplica: Bool = true,
        cloudOnly: Bool = false
    ) async {
        guard let api, let deviceId, activeCancelTokens[item.id] == nil else { return }
        if item.isText { return }
        if let record = item.encryption {
            guard let key = try? e2ee.spaceKey(item.teamId, record.keyEpoch),
                  (try? E2eeCrypto.contentKey(accountKey: key, record: record)) != nil else {
                showToast(E2eeError.needsKey.localizedDescription)
                return
            }
        }
        let cancelToken = TransferCancelToken()
        activeCancelTokens[item.id] = cancelToken
        updateTransfer(TransferProgress(
            itemId: item.id,
            transferred: 0,
            total: item.size,
            speedBps: 0,
            channel: "preparing",
            finished: false
        ))

        do {
            if !cloudOnly, item.transferMode != "cloud_cached", !p2pReady {
                startP2P()
                if p2pReady {
                    await registerCurrentDevice()
                    guard self.api === api else { return }
                    if cancelToken.isCancelled { throw TransferCancelledError() }
                    reRegisterLocalFilesForP2P()
                    if let wsTask { publishNodeAddress(task: wsTask, force: true) }
                }
            }
            let planning = Task {
                @MainActor func fetch() async throws -> DownloadPlan {
                    try Task.checkCancellation()
                    guard self.api === api else { throw TransferCancelledError() }
                    return try await api.getDownloadPlan(
                        itemId: item.id, requesterDeviceId: deviceId,
                        preferReplica: preferReplica && !cloudOnly
                    )
                }
                let first = try await fetch()
                // The source can briefly disappear while its WebSocket changes networks.
                guard !cloudOnly, p2pReady, item.ownerOnline, item.transferMode != "cloud_cached",
                      first.p2p == nil, first.cloud == nil else { return first }
                try await Task.sleep(for: .seconds(4))
                return try await fetch()
            }
            cancelToken.attach { planning.cancel() }
            let plan = try await withTaskCancellationHandler {
                try await planning.value
            } onCancel: {
                planning.cancel()
            }
            guard self.api === api else { return }
            if cancelToken.isCancelled || Task.isCancelled { throw TransferCancelledError() }
            let destURL = reserveDownloadDestination(for: item.name, itemId: item.id)
            defer {
                // A native download keeps its reservation until the terminal event.
                if self.api === api && p2pDownloadIds[item.id] == nil {
                    downloadDestinations.removeValue(forKey: item.id)
                }
            }

            if !cloudOnly, p2pReady, let p2pSrc = plan.p2p {
                let transferId = try p2p.downloadFile(
                    itemId: item.id,
                    remoteNodeId: p2pSrc.irohNodeId,
                    remoteRelayUrl: p2pSrc.irohRelayUrl,
                    remoteDirectAddrs: p2pSrc.directAddrs,
                    transferToken: e2ee.pullToken(itemId: item.id, challenge: p2pSrc.transferToken),
                    destPath: destURL.path,
                    replicaHash: p2pSrc.replicaHash
                )
                p2pDownloadIds[item.id] = transferId
                if p2pSrc.replicaHash != nil {
                    replicaDownloads.insert(item.id)
                }
                cancelToken.attach { [p2p] in
                    _ = try? p2p.cancelTransfer(transferId: transferId)
                }
                wakeP2PPoller()
                return
            }

            guard let cloud = plan.cloud else {
                activeTransfers.removeValue(forKey: item.id)
                activeCancelTokens.removeValue(forKey: item.id)
                showToast(!cloudOnly && !p2pReady && item.transferMode != "cloud_cached"
                    ? String(localized: "本机 P2P 节点未能启动，可再次点下载重试。", bundle: Bundle.module)
                    : String(localized: "暂时没有可用的 P2P 来源或已完成的云端副本。", bundle: Bundle.module))
                return
            }

            cloudTransferSpeedMeters[item.id] = TransferSpeedMeter()
            transferReports.begin("cloud:\(item.id)")
            // Encrypted content lands beside the destination first, then is
            // decrypted into place.
            let fetchURL = item.encryption == nil ? destURL : sealedDownloadURL(for: destURL, itemId: item.id)
            let downloaded = try await api.downloadFromCloud(
                cloud: cloud,
                destURL: fetchURL,
                expectedSize: item.storedSize,
                onProgress: { [weak self] received, total in
                    Task { @MainActor in
                        guard let self, self.activeCancelTokens[item.id] === cancelToken,
                              !cancelToken.isCancelled else { return }
                        let speedBps = self.cloudTransferSpeedMeters[item.id]?.sample(bytes: received) ?? 0
                        self.updateTransfer(TransferProgress(
                            itemId: item.id,
                            transferred: received,
                            total: total > 0 ? total : item.storedSize,
                            speedBps: speedBps,
                            channel: "cloud",
                            finished: false
                        ))
                    }
                },
                cancelToken: cancelToken
            )
            if let record = item.encryption {
                try await openDownload(record, teamId: item.teamId, sealed: downloaded, dest: destURL)
            }
            guard self.api === api else { return }
            localFilePaths[item.id] = destURL.path
            storage.localFilePaths = localFilePaths
            if p2pReady {
                _ = try? p2p.registerFile(itemId: item.id, path: destURL.path)
            }
            activeTransfers.removeValue(forKey: item.id)
            activeCancelTokens.removeValue(forKey: item.id)
            cloudTransferSpeedMeters.removeValue(forKey: item.id)
            reportCloud("cloud:\(item.id)", .receive, .ok, bytes: item.size)
            showToast(String(localized: "已从云端下载完成", bundle: Bundle.module))
        } catch where error is TransferCancelledError || cancelToken.isCancelled || Task.isCancelled {
            guard self.api === api else { return }
            activeTransfers.removeValue(forKey: item.id)
            activeCancelTokens.removeValue(forKey: item.id)
            cloudTransferSpeedMeters.removeValue(forKey: item.id)
            if transferReports.isStarted("cloud:\(item.id)") { reportCloud("cloud:\(item.id)", .receive, .cancelled, bytes: 0) }
            showToast(String(localized: "已取消下载", bundle: Bundle.module))
        } catch {
            guard self.api === api else { return }
            activeTransfers.removeValue(forKey: item.id)
            activeCancelTokens.removeValue(forKey: item.id)
            cloudTransferSpeedMeters.removeValue(forKey: item.id)
            if transferReports.isStarted("cloud:\(item.id)") { reportCloud("cloud:\(item.id)", .receive, .failed, bytes: 0, error: error) }
            showToast(String(localized: "下载失败：\(error.localizedDescription)", bundle: Bundle.module))
        }
    }

    public func cancelTransfer(for itemId: String) {
        if let cur = activeTransfers[itemId]?.progress {
            updateTransfer(TransferProgress(
                itemId: itemId,
                transferred: cur.transferred,
                total: cur.total,
                speedBps: 0,
                channel: "cancelling",
                finished: false,
                awaitingUploadConfirmation: cur.awaitingUploadConfirmation
            ))
        }
        // Keep p2pDownloadIds[itemId] until native reports terminal event (`AGENTS.md` #6).
        activeCancelTokens[itemId]?.cancel()
    }

    public func cancelOutgoingTransfer(transferId: String) {
        // Keep transferId in `cancellingSends` until native reports terminal event (`AGENTS.md` #6).
        cancellingSends.insert(transferId)
        if let cur = outgoingTransfers[transferId]?.progress {
            updateTransfer(TransferProgress(
                itemId: cur.itemId,
                transferred: cur.transferred,
                total: cur.total,
                speedBps: 0,
                channel: "cancelling",
                finished: false,
                sendingTo: cur.sendingTo
            ), outgoingId: transferId)
        }
        _ = try? p2p.cancelTransfer(transferId: transferId)
    }

    public func downloadAllPending() async {
        guard let api else { return }
        let targets = items.filter { !$0.isText && localFileURL(for: $0.id) == nil }
        for item in targets {
            guard self.api === api else { return }
            await downloadItem(item)
        }
    }

    // MARK: - Deletion & Local Cache

    public func deleteItem(_ itemId: String) async {
        guard let api else { return }
        do {
            try await api.deleteItem(itemId)
            guard self.api === api else { return }
            items.removeAll { $0.id == itemId }
            cleanupLocalFile(for: itemId)
            if p2pReady { _ = try? p2p.unregisterFile(itemId: itemId) }
        } catch {
            guard self.api === api else { return }
            showToast(String(localized: "移出失败：\(error.localizedDescription)", bundle: Bundle.module))
        }
    }

    public func batchDelete(itemIds: [String] = [], clearAll: Bool = false) async {
        guard let api else { return }
        do {
            let res = try await api.batchDeleteItems(itemIds: itemIds, clearAll: clearAll, teamId: teamId)
            guard self.api === api else { return }
            let removed = Set(res.deletedIds)
            items.removeAll { removed.contains($0.id) }
            for id in removed {
                cleanupLocalFile(for: id)
                if p2pReady { _ = try? p2p.unregisterFile(itemId: id) }
            }
            showToast(clearAll ? String(localized: "已清空 \(removed.count) 项", bundle: Bundle.module, locale: AppLanguage.locale) : String(localized: "已移出 \(removed.count) 项", bundle: Bundle.module, locale: AppLanguage.locale))
        } catch {
            guard self.api === api else { return }
            showToast(String(localized: "批量清理失败：\(error.localizedDescription)", bundle: Bundle.module))
        }
    }

    func cleanupLocalFile(for itemId: String) {
        thumbnailCache.removeValue(forKey: itemId)
        if pendingCloudUploads.removeValue(forKey: itemId) != nil {
            storage.pendingCloudUploads = pendingCloudUploads
        }
        guard let path = localFilePaths.removeValue(forKey: itemId) else { return }
        storage.localFilePaths = localFilePaths
        let managedPrefix = downloadsDirectory().standardizedFileURL.path
        let fileURL = URL(fileURLWithPath: path).standardizedFileURL
        if fileURL.path.hasPrefix(managedPrefix + "/") {
            try? FileManager.default.removeItem(at: fileURL)
        }
    }

    func removableDownloads() -> [(id: String, url: URL, size: Int64)] {
        guard let deviceId, let user else { return [] }
        let dir = downloadsDirectory().standardizedFileURL
        func pathKey(_ path: String) -> String {
            URL(fileURLWithPath: path).standardizedFileURL.path.lowercased()
        }
        let owners = Dictionary(grouping: localFilePaths.values, by: pathKey)
        let busy = Set(pendingCloudUploads.values.map(pathKey))
            .union(downloadDestinations.values.map(pathKey))
        let sending = Set(outgoingTransfers.values.map { $0.progress.itemId })
        return items.compactMap { item in
            guard item.userId == user.id, item.cloudReady, item.ownerDeviceId != deviceId,
                  activeCancelTokens[item.id] == nil, !sending.contains(item.id),
                  let path = localFilePaths[item.id],
                  owners[pathKey(path)]?.count == 1, !busy.contains(pathKey(path)) else { return nil }
            let url = URL(fileURLWithPath: path).standardizedFileURL
            guard url.deletingLastPathComponent().path == dir.path,
                  let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  info.isRegularFile == true, let size = info.fileSize else { return nil }
            return (item.id, url, Int64(size))
        }
    }

    public func localCacheSizeBytes() -> Int64 {
        removableDownloads().reduce(0) { $0 + $1.size }
    }

    @discardableResult
    public func clearLocalCache() -> Int {
        var removedCount = 0
        for file in removableDownloads() {
            guard (try? FileManager.default.removeItem(at: file.url)) != nil else { continue }
            removedCount += 1
            localFilePaths.removeValue(forKey: file.id)
            thumbnailCache.removeValue(forKey: file.id)
            if p2pReady { _ = try? p2p.unregisterFile(itemId: file.id) }
        }
        storage.localFilePaths = localFilePaths
        showToast(removedCount > 0 ? String(localized: "已清理 \(removedCount) 个本地缓存文件", bundle: Bundle.module, locale: AppLanguage.locale) : String(localized: "本地缓存已清空", bundle: Bundle.module))
        return removedCount
    }
}
