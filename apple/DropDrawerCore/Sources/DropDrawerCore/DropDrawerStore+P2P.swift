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
    // MARK: - Refresh & Device Registration

    func currentDeviceNameAndPlatform() -> (String, String) {
        #if os(iOS)
        return (UIDevice.current.name, "ios")
        #elseif os(macOS)
        return (Host.current().localizedName ?? "Mac", "macos")
        #else
        return ("Apple Device", "ios")
        #endif
    }

    func registerCurrentDevice() async {
        guard let api else { return }
        let (name, platform) = currentDeviceNameAndPlatform()
        do {
            let info = try await api.registerDevice(
                deviceId: deviceId,
                name: name,
                platform: platform,
                irohNodeId: localNodeInfo?.nodeId,
                irohRelayUrl: localNodeInfo?.relayUrl,
                directAddrs: localNodeInfo?.directAddrs ?? [],
                appVersion: appVersion
            )
            guard self.api === api else { return }
            deviceId = info.id
            storage.deviceId = info.id
        } catch APIError.httpStatus(426, let body) {
            guard self.api === api else { return }
            // The administrator requires a newer app version.
            showToast(body.isEmpty ? String(localized: "当前版本过低，请更新 DropDrawer", bundle: Bundle.module) : body)
        } catch APIError.httpStatus(401, let body) {
            guard self.api === api else { return }
            // Session revoked or this device was removed by an administrator.
            logout()
            authError = body.isEmpty ? String(localized: "登录状态已失效，请重新登录", bundle: Bundle.module) : body
        } catch {
            guard self.api === api else { return }
            showToast(String(localized: "设备注册失败：\(error.localizedDescription)", bundle: Bundle.module))
        }
    }

    public func refreshAll() async {
        guard let api else { return }
        loadCachedE2eeKeysIfNeeded()
        let space = teamId
        async let fetchedItems = api.listItems(deviceId: deviceId, teamId: space)
        async let fetchedTeams = api.listTeams()
        async let fetchedDevices = api.listDevices()
        async let refreshedBackends: Void = refreshStorageBackends()
        async let fetchedShares = api.listShareLinks()
        async let refreshedConfig: Void = refreshClientConfig()
        async let refreshedE2ee: Void = refreshE2ee()

        if let list = try? await fetchedItems, self.api === api, space == teamId {
            items = list.filter { $0.isForDevice(deviceId) }.map(e2ee.readable)
        }
        if let list = try? await fetchedTeams, self.api === api { applyTeams(list) }
        if let devs = try? await fetchedDevices, self.api === api { devices = devs }
        await refreshedBackends
        if let links = try? await fetchedShares, self.api === api { shareLinks = links }
        await refreshedConfig
        await refreshedE2ee
        guard self.api === api else { return }
        await syncTeamKeys()
        guard self.api === api else { return }
        openLockedItems()
        reRegisterLocalFilesForP2P()
        resumePendingCloudUploads()
    }

    public func refreshShareLinks() async {
        guard let api else { return }
        if let links = try? await api.listShareLinks(), self.api === api {
            shareLinks = links
        }
    }

    public func refreshStorageBackends() async {
        guard let api else { return }
        storageRevision += 1
        let revision = storageRevision
        if let backends = try? await api.listStorageBackends(),
           self.api === api, storageRevision == revision {
            storageBackends = backends
        }
    }

    // MARK: - P2P Lifecycle

    func p2pDataDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("DropDrawerP2P", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    public func downloadsDirectory() -> URL {
        let dir = documentsRoot.appendingPathComponent("DropDrawer", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func startP2P() {
        guard !p2pReady else { return }
        do {
            let info = try p2p.start(
                dataDir: p2pDataDirectory().path,
                customRelayUrl: preferredP2pRelayUrl,
                logDir: AppLog.shared?.directory.path
            )
            localNodeInfo = info
            p2pReady = true
            // Starting replaced any LAN-only node; LAN settings go on this one.
            lanOnlyNode = nil
            Task { await lan.nodeRestarted() }
            startP2PPoller()
        } catch {
            p2pReady = false
        }
    }

    func reRegisterLocalFilesForP2P(_ candidates: [DrawerItem]? = nil) {
        guard p2pReady else { return }
        // A failed refresh or a paged list cannot establish that an item was removed.
        for item in candidates ?? items {
            if let url = localFileURL(for: item.id) {
                _ = try? p2p.registerFile(itemId: item.id, path: url.path)
            }
        }
    }

    func startP2PPoller() {
        p2pPollTask?.cancel()
        p2pPollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { break }
                let hasActiveTransfer = !self.p2pDownloadIds.isEmpty || !self.outgoingTransfers.isEmpty
                let interval: Duration = if hasActiveTransfer {
                    .milliseconds(180)
                } else if self.isSceneActive {
                    .milliseconds(1000)
                } else {
                    .seconds(5)
                }
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, self.p2pReady else { continue }
                if self.isSceneActive || !self.p2pDownloadIds.isEmpty || !self.outgoingTransfers.isEmpty {
                    self.pollP2PEvents()
                }
            }
        }
    }

    func wakeP2PPoller() {
        guard p2pReady else { return }
        startP2PPoller()
    }

    func reportP2PEvent(_ ev: P2PEvent) {
        let key = "p2p:\(ev.transferId)"
        guard ev.finished else {
            transferReports.begin(key)
            return
        }
        let outcome: TransferReporter.Outcome = ev.cancelled ? .cancelled : ev.error != nil ? .failed : .ok
        transferReports.finish(
            key: key,
            direction: ev.sendingTo == nil ? .receive : .send,
            path: ev.pathKind == "relay" ? .p2pRelay : .p2pDirect,
            outcome: outcome,
            bytes: ev.bytesTransferred, directBytes: ev.directBytes, relayBytes: ev.relayBytes,
            error: ev.error.map { NSError(domain: "p2p", code: 0, userInfo: [NSLocalizedDescriptionKey: $0]) }
        )
        if let err = ev.error { AppLog.shared?.warn("p2p \(ev.pathKind) transfer failed: \(err)") }
        if let recipient = ev.sendingTo, outcome == .ok, let task = wsTask {
            // Tell this account's other devices that the recipient saved it.
            sendWSJSON(task: task, type: "item_delivered",
                       payload: ["item_id": ev.itemId, "recipient_node_id": recipient])
        }
    }

    func reportCloud(_ key: String, _ direction: TransferReporter.Direction,
                             _ outcome: TransferReporter.Outcome, bytes: Int64, error: Error? = nil) {
        transferReports.finish(key: key, direction: direction, path: .cloud, outcome: outcome,
                               bytes: bytes, error: error)
        if outcome == .failed, let error {
            AppLog.shared?.warn("cloud \(direction.rawValue) failed: \(error.localizedDescription)")
        }
    }

    func updateTransfer(_ progress: TransferProgress, outgoingId: String? = nil) {
        let current = if let outgoingId { outgoingTransfers[outgoingId] } else { activeTransfers[progress.itemId] }
        if let current, current.progress.finished == progress.finished {
            if current.progress != progress { current.progress = progress }
        } else if let outgoingId {
            outgoingTransfers[outgoingId] = TransferProgressState(progress)
        } else {
            activeTransfers[progress.itemId] = TransferProgressState(progress)
        }
    }

    func pollP2PEvents() {
        guard p2pReady, let events = try? p2p.pollEvents(), !events.isEmpty else { return }
        for ev in events {
            if let session = ev.browserSession {
                // The visitor received every byte over the LAN, so the server
                // ends this session's free cloud fallback.
                if let wsTask {
                    sendWSJSON(task: wsTask, type: "browser_share_delivered", payload: ["session_id": session])
                }
                continue
            }
            if LanSession.ownsEvent(itemId: ev.itemId) {
                lan.handleTransferEvent(ev)
                continue
            }
            let channel: String = switch ev.pathKind {
            case "direct" where ev.sendingTo == nil && replicaDownloads.contains(ev.itemId):
                "p2p_replica"
            case "direct":
                "p2p_direct"
            case "relay":
                "p2p_relay"
            default:
                "p2p_connecting"
            }
            reportP2PEvent(ev)
            let progress = TransferProgress(
                itemId: ev.itemId,
                transferred: ev.bytesTransferred,
                total: ev.totalBytes,
                speedBps: ev.speedBps,
                channel: channel,
                finished: ev.finished,
                savedPath: ev.savedPath,
                sendingTo: ev.sendingTo,
                error: ev.error
            )

            if ev.sendingTo != nil {
                if ev.finished {
                    let wasCancelling = cancellingSends.remove(ev.transferId) != nil
                    outgoingTransfers.removeValue(forKey: ev.transferId)
                    if ev.cancelled {
                        showToast(String(localized: "已取消发送", bundle: Bundle.module))
                    } else if let err = ev.error {
                        showToast(String(localized: "P2P 发送失败：\(err)", bundle: Bundle.module))
                    } else if wasCancelling {
                        showToast(String(localized: "发送已完成", bundle: Bundle.module))
                    }
                } else {
                    updateTransfer(progress, outgoingId: ev.transferId)
                }
                continue
            }

            // Keep transfer IDs intact until native reports terminal event (`AGENTS.md` #6).
            guard p2pDownloadIds[ev.itemId] == ev.transferId else { continue }
            let token = activeCancelTokens[ev.itemId]
            let wasReplica = ev.finished && replicaDownloads.remove(ev.itemId) != nil
            if ev.finished {
                downloadDestinations.removeValue(forKey: ev.itemId)
                p2pDownloadIds.removeValue(forKey: ev.itemId)
                activeCancelTokens.removeValue(forKey: ev.itemId)
            }
            if ev.cancelled {
                activeTransfers.removeValue(forKey: ev.itemId)
                showToast(String(localized: "已取消下载", bundle: Bundle.module))
                continue
            }
            updateTransfer(progress)
            if let saved = ev.savedPath {
                localFilePaths[ev.itemId] = saved
                storage.localFilePaths = localFilePaths
                _ = try? p2p.registerFile(itemId: ev.itemId, path: saved)
            }
            if ev.finished, ev.error != nil {
                if let item = items.first(where: { $0.id == ev.itemId }), token?.isCancelled != true {
                    if let api, wasReplica || item.cloudReady {
                        Task {
                            guard self.api === api else { return }
                            await downloadItem(item, preferReplica: false, cloudOnly: !wasReplica)
                        }
                    } else {
                        showToast(String(localized: "下载失败：\(ev.error ?? "")", bundle: Bundle.module))
                    }
                }
            } else if ev.finished, ev.savedPath != nil {
                let transport = switch channel {
                case "p2p_replica": String(localized: "局域网副本", bundle: Bundle.module)
                case "p2p_direct": String(localized: "P2P 直连", bundle: Bundle.module)
                case "p2p_relay": String(localized: "P2P 加密中继", bundle: Bundle.module)
                default: "P2P"
                }
                showToast(String(localized: "已通过\(transport)下载完成", bundle: Bundle.module))
                activeTransfers.removeValue(forKey: ev.itemId)
            }
        }
    }
}
