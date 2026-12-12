import Foundation

/// What `LanSession` needs from the P2P node; tests replace it.
@MainActor
public protocol LanBackend: AnyObject {
    /// Starts the node if it isn't running (signed in or not).
    func ensureNode() async -> Bool
    func configure(name: String, visibility: LanVisibility, discovery: Bool) throws -> Bool
    func poll() throws -> LanPoll
    func send(peer: LanPeer, senderName: String, paths: [String]) throws -> String
    func respond(offerId: String, inbox: String?) throws
    /// Transfer events, when nothing else drains them (signed out).
    func takeTransferEvents() -> [P2PEvent]
    /// This node's id and UDP port, for announcing it on the LAN.
    func advertisement() -> (nodeId: String, port: UInt16)?
}

/// Finds nearby devices and announces this one (Bonjour on iOS).
@MainActor
public protocol LanDiscovering: AnyObject {
    var peers: [LanPeer] { get }
    func start(name: String, nodeId: String, port: UInt16)
    func advertise(_ visible: Bool)
    func stop()
}

public struct LanReceivedFile: Equatable, Sendable, Identifiable {
    public let name: String
    public let path: String
    public var id: String { path }
}

/// No-account sharing with nearby devices: who can see this device, the
/// devices nearby, offers waiting for an answer, and files received.
@MainActor
public final class LanSession: ObservableObject {
    static let visibilityKey = "dd.lan_visibility"

    @Published public internal(set) var visibility: LanVisibility = .off
    @Published public internal(set) var available = false
    @Published public internal(set) var peers: [LanPeer] = []
    @Published public internal(set) var offers: [LanOffer] = []
    @Published public internal(set) var progress: [String: Double] = [:]
    @Published public internal(set) var received: [LanReceivedFile] = []
    @Published public internal(set) var waiting: [String: String] = [:]

    private let backend: LanBackend
    private let discovery: LanDiscovering?
    private let defaults: UserDefaults
    private let deviceName: () -> String
    private let inbox: () -> String
    private let onMessage: (String) -> Void
    private var isOpen = false
    private var announced: Set<String> = []
    private var incomingNames: [String: String] = [:]
    private var pollTask: Task<Void, Never>?

    public init(
        backend: LanBackend,
        discovery: LanDiscovering? = nil,
        defaults: UserDefaults = .standard,
        deviceName: @escaping () -> String,
        inbox: @escaping () -> String,
        onMessage: @escaping (String) -> Void
    ) {
        self.backend = backend
        self.discovery = discovery
        self.defaults = defaults
        self.deviceName = deviceName
        self.inbox = inbox
        self.onMessage = onMessage
    }

    public var waitingFor: [String] { Array(waiting.values) }

    public static func ownsEvent(itemId: String) -> Bool { itemId.hasPrefix("lan-") }

    /// Restores the saved visibility at launch; a timed window never survives a restart.
    public func restore() async {
        let saved = LanVisibility(rawValue: defaults.string(forKey: Self.visibilityKey) ?? "") ?? .off
        visibility = saved == .tenMinutes ? .off : saved
        if visibility != .off { await apply() }
    }

    /// The nearby page is showing: look for devices.
    public func open() async {
        isOpen = true
        await apply()
    }

    public func close() async {
        isOpen = false
        await apply()
    }

    public func setVisibility(_ value: LanVisibility) async {
        visibility = value
        defaults.set(value.rawValue, forKey: Self.visibilityKey)
        await apply()
    }

    /// The node restarted (sign-in or sign-out); apply the settings again.
    public func nodeRestarted() async {
        if isOpen || visibility != .off { await apply() }
    }

    private func apply() async {
        guard isOpen || visibility != .off else {
            pollTask?.cancel()
            pollTask = nil
            discovery?.stop()
            if available { _ = try? backend.configure(name: deviceName(), visibility: .off, discovery: false) }
            peers = []
            return
        }
        available = await backend.ensureNode()
        guard available else { return }
        do {
            _ = try backend.configure(name: deviceName(), visibility: visibility, discovery: true)
        } catch {
            available = false
            return
        }
        if let discovery, let advert = backend.advertisement() {
            discovery.start(name: deviceName(), nodeId: advert.nodeId, port: advert.port)
            discovery.advertise(visibility != .off)
        }
        if pollTask == nil {
            pollTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(700))
                    self?.refresh()
                }
            }
        }
        refresh()
    }

    /// Reads the latest state from the node.
    public func refresh() {
        guard available, let poll = try? backend.poll() else { return }
        if !poll.visible, visibility == .tenMinutes {
            visibility = .off
            defaults.set(LanVisibility.off.rawValue, forKey: Self.visibilityKey)
        }
        discovery?.advertise(poll.visible)
        let own = backend.advertisement()?.nodeId
        let found = (poll.peers + (discovery?.peers ?? [])).filter { $0.nodeId != own }
        var seen = Set<String>()
        peers = found.filter { seen.insert($0.nodeId).inserted }
        offers = poll.offers
        for offer in offers where announced.insert(offer.offerId).inserted {
            onMessage(String(
                localized: "\(offer.senderName) 想发给你 \(offer.files.count) 个文件",
                bundle: .module
            ))
        }
        for result in poll.sends {
            let peer = waiting.removeValue(forKey: result.sendId) ?? ""
            switch result.outcome {
            case "accepted": onMessage(String(localized: "\(peer) 已接收，正在传输", bundle: .module))
            case "declined": onMessage(String(localized: "\(peer) 没有接收", bundle: .module))
            default: onMessage(Self.failure(result.error ?? ""))
            }
        }
        for event in backend.takeTransferEvents() where Self.ownsEvent(itemId: event.itemId) {
            handleTransferEvent(event)
        }
    }

    public func send(to peer: LanPeer, paths: [String]) {
        guard available, !paths.isEmpty else { return }
        do {
            let id = try backend.send(peer: peer, senderName: deviceName(), paths: paths)
            waiting[id] = peer.name
            onMessage(String(localized: "等待 \(peer.name) 确认…", bundle: .module))
        } catch {
            onMessage(Self.failure(error.localizedDescription))
        }
    }

    public func accept(_ offer: LanOffer) { answer(offer, accept: true) }
    public func decline(_ offer: LanOffer) { answer(offer, accept: false) }

    private func answer(_ offer: LanOffer, accept: Bool) {
        do {
            try backend.respond(offerId: offer.offerId, inbox: accept ? inbox() : nil)
            if accept {
                for file in offer.files {
                    incomingNames[file.itemId] = file.name
                    progress[file.itemId] = 0
                }
            }
        } catch {
            onMessage(Self.failure(error.localizedDescription))
        }
        offers.removeAll { $0.offerId == offer.offerId }
    }

    /// A transfer event for a LAN item (`lan-…`), received or sent.
    public func handleTransferEvent(_ event: P2PEvent) {
        let id = event.itemId
        guard event.finished else {
            if incomingNames[id] != nil {
                progress[id] = event.totalBytes > 0 ? Double(event.bytesTransferred) / Double(event.totalBytes) : 0
            }
            return
        }
        progress.removeValue(forKey: id)
        guard let name = incomingNames.removeValue(forKey: id) else { return }
        if let saved = event.savedPath, event.error == nil {
            received.insert(LanReceivedFile(name: name, path: saved), at: 0)
            onMessage(String(localized: "已收到「\(name)」", bundle: .module))
        } else if !event.cancelled {
            onMessage(Self.failure(event.error ?? ""))
        }
    }

    private static func failure(_ error: String) -> String {
        String(localized: "附近传输失败：\(error)", bundle: .module)
    }

    deinit {
        pollTask?.cancel()
    }
}
