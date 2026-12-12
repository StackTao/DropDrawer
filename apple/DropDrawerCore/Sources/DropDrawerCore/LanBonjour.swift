import dnssd
import Foundation
import Network

/// Bonjour discovery for nearby sharing on iOS, where the P2P core does not
/// run its own mDNS. Same service and TXT keys as p2p-core `lan_discovery.rs`:
/// `_dropdrawer._udp`, `id` (endpoint id), `n` (device name), `v` (version).
@MainActor
public final class LanBonjour: LanDiscovering {
    static let serviceType = "_dropdrawer._udp"

    public private(set) var peers: [LanPeer] = []

    private var browser: NWBrowser?
    private var resolving: [String: NWConnection] = [:]
    private var found: [String: LanPeer] = [:]
    private var registration: DNSServiceRef?
    private var identity: (name: String, nodeId: String, port: UInt16)?

    public init() {}

    public func start(name: String, nodeId: String, port: UInt16) {
        let changed = identity.map { $0.name != name || $0.nodeId != nodeId || $0.port != port } ?? true
        if changed, registration != nil {
            unregister()
        }
        identity = (name, nodeId, port)
        guard browser == nil else { return }
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: Self.serviceType, domain: nil), using: .udp)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            Task { @MainActor in self?.update(results) }
        }
        browser.start(queue: .main)
        self.browser = browser
    }

    public func advertise(_ visible: Bool) {
        if visible, registration == nil, let identity {
            register(identity)
        } else if !visible, registration != nil {
            unregister()
        }
    }

    public func stop() {
        browser?.cancel()
        browser = nil
        resolving.values.forEach { $0.cancel() }
        resolving = [:]
        found = [:]
        peers = []
        unregister()
    }

    private func update(_ results: Set<NWBrowser.Result>) {
        var live = Set<String>()
        for result in results {
            guard case let .bonjour(txt) = result.metadata, let nodeId = txt["id"], !nodeId.isEmpty,
                  nodeId != identity?.nodeId else { continue }
            live.insert(nodeId)
            if found[nodeId] == nil, resolving[nodeId] == nil {
                resolve(result.endpoint, nodeId: nodeId, name: txt["n"] ?? "")
            }
        }
        found = found.filter { live.contains($0.key) }
        peers = Array(found.values).sorted { $0.name < $1.name }
    }

    /// A UDP connection to the service resolves it to an address without sending anything.
    private func resolve(_ endpoint: NWEndpoint, nodeId: String, name: String) {
        let connection = NWConnection(to: endpoint, using: .udp)
        resolving[nodeId] = connection
        connection.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self else { return }
                switch state {
                case .ready:
                    if let addr = Self.address(connection.currentPath?.remoteEndpoint) {
                        self.found[nodeId] = LanPeer(nodeId: nodeId, name: name, addrs: [addr])
                        self.peers = Array(self.found.values).sorted { $0.name < $1.name }
                    }
                    connection.cancel()
                    self.resolving[nodeId] = nil
                case .failed, .cancelled:
                    self.resolving[nodeId] = nil
                default:
                    break
                }
            }
        }
        connection.start(queue: .main)
    }

    static func address(_ endpoint: NWEndpoint?) -> String? {
        guard case let .hostPort(host, port)? = endpoint else { return nil }
        switch host {
        case let .ipv4(ip):
            return "\(ip):\(port.rawValue)"
        case let .ipv6(ip):
            let text = "\(ip)".split(separator: "%").first.map(String.init) ?? "\(ip)"
            return "[\(text)]:\(port.rawValue)"
        default:
            return nil
        }
    }

    private func register(_ identity: (name: String, nodeId: String, port: UInt16)) {
        var txt = TXTRecordRef()
        TXTRecordCreate(&txt, 0, nil)
        defer { TXTRecordDeallocate(&txt) }
        for (key, value) in [("id", identity.nodeId), ("n", String(identity.name.prefix(63))), ("v", "1")] {
            let bytes = Array(value.utf8.prefix(255))
            TXTRecordSetValue(&txt, key, UInt8(bytes.count), bytes)
        }
        var ref: DNSServiceRef?
        let instance = String(identity.nodeId.prefix(16))
        let status = DNSServiceRegister(
            &ref, 0, 0, instance, Self.serviceType, nil, nil,
            identity.port.bigEndian,
            TXTRecordGetLength(&txt), TXTRecordGetBytesPtr(&txt),
            nil, nil
        )
        guard status == kDNSServiceErr_NoError, let ref else { return }
        DNSServiceSetDispatchQueue(ref, .main)
        registration = ref
    }

    private func unregister() {
        if let registration {
            DNSServiceRefDeallocate(registration)
        }
        registration = nil
    }
}
