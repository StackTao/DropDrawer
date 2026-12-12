import Foundation

extension DropDrawerStore {
    func makeLanSession() -> LanSession {
        #if os(iOS)
        let discovery: LanDiscovering? = LanBonjour()
        #else
        let discovery: LanDiscovering? = nil
        #endif
        return LanSession(
            backend: StoreLanBackend(store: self),
            discovery: discovery,
            deviceName: { [weak self] in self?.currentDeviceNameAndPlatform().0 ?? "iPhone" },
            inbox: { [weak self] in self?.downloadsDirectory().path ?? NSTemporaryDirectory() },
            onMessage: { [weak self] in self?.showToast($0) }
        )
    }

    /// Starts the node for nearby sharing: the signed-in node when there is
    /// a session, otherwise one of its own.
    func ensureNodeForLan() async -> Bool {
        if p2pReady || lanOnlyNode != nil { return true }
        if isLoggedIn {
            startP2P()
            return p2pReady
        }
        do {
            lanOnlyNode = try p2p.start(
                dataDir: p2pDataDirectory().path,
                customRelayUrl: preferredP2pRelayUrl,
                logDir: AppLog.shared?.directory.path
            )
            return true
        } catch {
            return false
        }
    }

    var lanNodeInfo: LocalNodeInfo? { p2pReady ? localNodeInfo : lanOnlyNode }
}

@MainActor
final class StoreLanBackend: LanBackend {
    private weak var store: DropDrawerStore?

    init(store: DropDrawerStore) {
        self.store = store
    }

    private var bridge: P2PBridge? { store?.p2p }

    func ensureNode() async -> Bool { await store?.ensureNodeForLan() ?? false }

    func configure(name: String, visibility: LanVisibility, discovery: Bool) throws -> Bool {
        try bridge?.lanConfigure(name: name, visibility: visibility, discovery: discovery) ?? false
    }

    func poll() throws -> LanPoll { try bridge?.lanPoll() ?? LanPoll() }

    func send(peer: LanPeer, senderName: String, paths: [String]) throws -> String {
        guard let bridge else { throw P2PError.nullPointer }
        return try bridge.lanSend(peer: peer, senderName: senderName, paths: paths)
    }

    func respond(offerId: String, inbox: String?) throws {
        try bridge?.lanRespond(offerId: offerId, inbox: inbox)
    }

    /// While signed in the store drains transfer events and forwards ours.
    func takeTransferEvents() -> [P2PEvent] {
        guard let store, !store.p2pReady else { return [] }
        return (try? store.p2p.pollEvents()) ?? []
    }

    func advertisement() -> (nodeId: String, port: UInt16)? {
        guard let info = store?.lanNodeInfo else { return nil }
        let port = info.directAddrs.lazy
            .compactMap { $0.split(separator: ":").last.flatMap { UInt16($0) } }
            .first
        return port.map { (info.nodeId, $0) }
    }
}
