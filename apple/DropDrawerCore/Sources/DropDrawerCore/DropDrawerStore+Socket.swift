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
    // MARK: - WebSocket

    func connectWebSocket() {
        guard let api, let deviceId, wsTask == nil else { return }
        guard let task = try? api.makeWebSocketTask(deviceId: deviceId) else { return }
        wsTask = task
        task.resume()
        sendWSJSON(task: task, type: "push_visibility", payload: ["foreground": isPushForeground])
        wsConnected = true

        wsPingTask?.cancel()
        wsPingTask = Task { [weak self, weak task] in
            while !Task.isCancelled, let task {
                try? await Task.sleep(for: .seconds(20))
                guard !Task.isCancelled else { break }
                task.sendPing { [weak self] err in
                    if err != nil {
                        Task { @MainActor in self?.handleWSDisconnect(task) }
                    }
                }
            }
        }

        nodeAddrTask?.cancel()
        nodeAddrTask = Task { [weak self, weak task] in
            if let self, let task { self.publishNodeAddress(task: task, force: true) }
            while !Task.isCancelled, let task {
                try? await Task.sleep(for: .seconds(3))
                guard let self else { break }
                self.publishNodeAddress(task: task, force: false)
            }
        }

        wsLoopTask?.cancel()
        wsLoopTask = Task { [weak self, weak task] in
            while !Task.isCancelled, let task {
                do {
                    let message = try await task.receive()
                    guard self?.wsTask === task else { return }
                    switch message {
                    case .string(let text):
                        self?.handleWSMessage(text)
                    case .data(let data):
                        if let text = String(data: data, encoding: .utf8) {
                            self?.handleWSMessage(text)
                        }
                    @unknown default:
                        break
                    }
                } catch {
                    self?.handleWSDisconnect(task)
                    return
                }
            }
        }
    }

    func handleWSDisconnect(_ task: URLSessionWebSocketTask) {
        guard wsTask === task else { return }
        wsTask?.cancel(with: .goingAway, reason: nil)
        wsTask = nil
        wsPingTask?.cancel()
        nodeAddrTask?.cancel()
        wsConnected = false
        guard isLoggedIn else { return }
        // The server also closes the socket when it revokes this session.
        Task { await refreshClientConfig() }
        let delaySecs = min(30, 1 << min(wsReconnectAttempt, 5))
        wsReconnectAttempt += 1
        wsLoopTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delaySecs))
            guard !Task.isCancelled else { return }
            self?.connectWebSocket()
        }
    }

    func stopBackgroundTasks() {
        wsLoopTask?.cancel()
        wsPingTask?.cancel()
        nodeAddrTask?.cancel()
        p2pPollTask?.cancel()
        wsTask?.cancel(with: .normalClosure, reason: nil)
        wsTask = nil
    }

    func publishNodeAddress(task: URLSessionWebSocketTask, force: Bool) {
        guard p2pReady, wsTask === task, let info = try? p2p.nodeInfo() else { return }
        if force {
            sendWSJSON(task: task, type: "browser_share_ready", payload: [:])
        }
        let visibleIds = Set(items.map(\.id))
        let readyFiles = info.readyFiles.filter { visibleIds.contains($0.key) }
        if force || readyFiles != publishedFiles {
            sendWSJSON(task: task, type: "update_ready_files", payload: ["files": readyFiles])
            publishedFiles = readyFiles
        }
        let unchanged = localNodeInfo?.nodeId == info.nodeId
            && localNodeInfo?.relayUrl == info.relayUrl
            && localNodeInfo?.directAddrs == info.directAddrs
        if !force && unchanged { return }
        sendWSJSON(
            task: task,
            type: "update_node_addr",
            payload: [
                "iroh_node_id": info.nodeId,
                "iroh_relay_url": info.relayUrl ?? NSNull(),
                "direct_addrs": info.directAddrs,
            ]
        )
        localNodeInfo = info
    }

    func sendWSJSON(task: URLSessionWebSocketTask, type: String, payload: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: ["type": type, "payload": payload]),
              let text = String(data: data, encoding: .utf8)
        else { return }
        task.send(.string(text)) { _ in }
    }

    /// Exposed internally for unit testing WebSocket state reduction.
    public func handleWSMessage(_ raw: String) {
        guard let data = raw.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = root["type"] as? String
        else { return }
        if wsReconnectAttempt > 0 { Task { await refreshTeams() } }
        wsReconnectAttempt = 0
        let payload = root["payload"]

        switch type {
        case "config_changed":
            Task { await refreshClientConfig() }
        case "share_downloaded":
            guard let dict = payload as? [String: Any] else { return }
            handleShareDownloaded(dict)
        case "item_delivered":
            guard let dict = payload as? [String: Any] else { return }
            handleItemDelivered(dict)
        case "clipboard_changed":
            guard let dict = payload as? [String: Any] else { return }
            handleClipboardChanged(dict)
        case "snapshot":
            guard let dict = payload as? [String: Any] else { return }
            if let devsObj = dict["devices"],
               let devsData = try? JSONSerialization.data(withJSONObject: devsObj),
               let parsed = try? JSONDecoder().decode([DeviceInfo].self, from: devsData) {
                devices = parsed
            }
            // The snapshot carries the account's own drawer only.
            if let teamId {
                Task { [api] in
                    guard self.api === api, self.teamId == teamId else { return }
                    await reloadCurrentItems(resumeUploads: true)
                }
            } else if let itemsObj = dict["items"],
               let itemsData = try? JSONSerialization.data(withJSONObject: itemsObj),
               let parsed = try? JSONDecoder().decode([DrawerItem].self, from: itemsData) {
                let previousIDs = Set(items.map(\.id))
                items = parsed.map(e2ee.readable)
                reRegisterLocalFilesForP2P(parsed.filter { !previousIDs.contains($0.id) })
                resumePendingCloudUploads()
            }
        case "device_updated":
            guard let payload,
                  let pData = try? JSONSerialization.data(withJSONObject: payload),
                  let dev = try? JSONDecoder().decode(DeviceInfo.self, from: pData)
            else { return }
            if let idx = devices.firstIndex(where: { $0.id == dev.id }) {
                devices[idx] = dev
            } else {
                devices.insert(dev, at: 0)
            }
            items = items.map { item in
                guard item.ownerDeviceId == dev.id else { return item }
                var copy = item
                copy.ownerDeviceName = dev.name
                copy.ownerOnline = dev.online
                copy.ownerIrohNodeId = dev.irohNodeId
                copy.ownerIrohRelayUrl = dev.irohRelayUrl
                copy.ownerDirectAddrs = dev.directAddrs
                return copy
            }
        case "item_added":
            guard let payload,
                  let pData = try? JSONSerialization.data(withJSONObject: payload),
                  let decoded = try? JSONDecoder().decode(DrawerItem.self, from: pData),
                  decoded.teamId == teamId
            else { return }
            let item = e2ee.readable(decoded)
            items.removeAll { $0.id == item.id }
            items.insert(item, at: 0)
            // Only addFiles knows which local placeholder this request owns.
        case "item_updated":
            guard let payload,
                  let pData = try? JSONSerialization.data(withJSONObject: payload),
                  let decoded = try? JSONDecoder().decode(DrawerItem.self, from: pData),
                  decoded.teamId == teamId
            else { return }
            let item = e2ee.readable(decoded)
            if let idx = items.firstIndex(where: { $0.id == item.id }) {
                items[idx] = item
            } else {
                items.insert(item, at: 0)
            }
        case "teams_changed":
            Task { await refreshTeams() }
        case "e2ee_changed":
            Task { await refreshE2ee() }
        case "item_deleted":
            guard let dict = payload as? [String: Any],
                  let itemId = dict["item_id"] as? String
            else { return }
            items.removeAll { $0.id == itemId }
            cleanupLocalFile(for: itemId)
            if p2pReady { _ = try? p2p.unregisterFile(itemId: itemId) }
        case "browser_share_offer":
            guard p2pReady, let socket = wsTask,
                  let payload = payload as? [String: Any],
                  let data = try? JSONSerialization.data(withJSONObject: payload),
                  let offer = try? JSONDecoder().decode(P2PBridge.BrowserShareOffer.self, from: data)
            else { return }
            let bridge = p2p
            Task {
                let answer = await Task.detached {
                    try? bridge.prepareBrowserShare(offer)
                }.value
                guard wsTask === socket else { return }
                sendWSJSON(task: socket, type: "browser_share_answer", payload: [
                    "session_id": offer.session_id,
                    "sdp": answer.map { $0 as Any } ?? NSNull(),
                ])
            }
        case "authorize_p2p_token":
            if !p2pReady {
                startP2P()
                reRegisterLocalFilesForP2P()
                if let wsTask { publishNodeAddress(task: wsTask, force: true) }
            }
            guard p2pReady,
                  let dict = payload as? [String: Any],
                  let itemId = dict["item_id"] as? String,
                  let token = dict["token"] as? String,
                  let expiresAt = dict["expires_at"] as? String
            else { return }
            let requester = dict["requester_node_id"] as? String
            _ = try? p2p.authorizeToken(
                itemId: itemId,
                token: e2ee.pullToken(itemId: itemId, challenge: token),
                expiresAtIso: expiresAt,
                requesterNodeId: requester
            )
            wakeP2PPoller()
        default:
            break
        }
    }
}
