import DropDrawerP2P
import Foundation

/// Who may send files to this device over the LAN (see p2p-core `lan.rs`).
public enum LanVisibility: String, CaseIterable, Sendable {
    case off
    case tenMinutes
    case everyone

    var wire: [String: AnyHashable] {
        switch self {
        case .off: ["mode": "off"]
        case .tenMinutes: ["mode": "everyone_for", "minutes": 10]
        case .everyone: ["mode": "everyone"]
        }
    }
}

public struct LanPeer: Codable, Sendable, Equatable, Identifiable {
    public let nodeId: String
    public let name: String
    public let addrs: [String]
    public var id: String { nodeId }

    public init(nodeId: String, name: String, addrs: [String]) {
        self.nodeId = nodeId
        self.name = name
        self.addrs = addrs
    }

    enum CodingKeys: String, CodingKey {
        case nodeId = "node_id"
        case name, addrs
    }
}

public struct LanFileOffer: Codable, Sendable, Equatable {
    public let itemId: String
    public let name: String
    public let size: Int64

    public init(itemId: String, name: String, size: Int64) {
        self.itemId = itemId
        self.name = name
        self.size = size
    }

    enum CodingKeys: String, CodingKey {
        case itemId = "item_id"
        case name, size
    }
}

public struct LanOffer: Codable, Sendable, Equatable, Identifiable {
    public let offerId: String
    public let fromNodeId: String
    public let senderName: String
    public let files: [LanFileOffer]
    public var id: String { offerId }
    public var totalSize: Int64 { files.reduce(0) { $0 + $1.size } }

    public init(offerId: String, fromNodeId: String, senderName: String, files: [LanFileOffer]) {
        self.offerId = offerId
        self.fromNodeId = fromNodeId
        self.senderName = senderName
        self.files = files
    }

    enum CodingKeys: String, CodingKey {
        case offerId = "offer_id"
        case fromNodeId = "from_node_id"
        case senderName = "sender_name"
        case files
    }
}

public struct LanSendResult: Codable, Sendable, Equatable {
    public let sendId: String
    /// "accepted" or "declined"; nil when the send failed.
    public let outcome: String?
    public let error: String?

    public init(sendId: String, outcome: String?, error: String? = nil) {
        self.sendId = sendId
        self.outcome = outcome
        self.error = error
    }

    enum CodingKeys: String, CodingKey {
        case sendId = "send_id"
        case outcome, error
    }
}

public struct LanPoll: Codable, Sendable, Equatable {
    public var visible: Bool
    public var peers: [LanPeer]
    public var offers: [LanOffer]
    public var sends: [LanSendResult]

    public init(visible: Bool = false, peers: [LanPeer] = [], offers: [LanOffer] = [], sends: [LanSendResult] = []) {
        self.visible = visible
        self.peers = peers
        self.offers = offers
        self.sends = sends
    }
}

extension P2PBridge {
    /// Sets who may send here. iOS discovery runs in Swift (`LanBonjour`),
    /// so `discovery` only matters on other platforms.
    public func lanConfigure(name: String, visibility: LanVisibility, discovery: Bool) throws -> Bool {
        let body: [String: Any] = ["name": name, "visibility": visibility.wire, "discovery": discovery]
        return try callRaw(dropdrawer_p2p_lan_configure, body)
    }

    public func lanPoll() throws -> LanPoll {
        try decodeEnvelope(dropdrawer_p2p_lan_poll())
    }

    public func lanSend(peer: LanPeer, senderName: String, paths: [String]) throws -> String {
        struct Req: Encodable {
            let peer: LanPeer
            let sender_name: String
            let paths: [String]
        }
        return try callJSON(dropdrawer_p2p_lan_send, payload: Req(peer: peer, sender_name: senderName, paths: paths))
    }

    /// A nil `inbox` declines.
    public func lanRespond(offerId: String, inbox: String?) throws {
        struct Req: Encodable {
            let offer_id: String
            let inbox: String?
            func encode(to encoder: Encoder) throws {
                var c = encoder.container(keyedBy: CodingKeys.self)
                try c.encode(offer_id, forKey: .offer_id)
                try c.encode(inbox, forKey: .inbox)
            }
            enum CodingKeys: String, CodingKey { case offer_id, inbox }
        }
        let _: Bool = try callJSON(dropdrawer_p2p_lan_respond, payload: Req(offer_id: offerId, inbox: inbox))
    }

    private func callRaw<Res: Decodable>(
        _ fn: (UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>?,
        _ body: [String: Any]
    ) throws -> Res {
        let data = try JSONSerialization.data(withJSONObject: body)
        guard let json = String(data: data, encoding: .utf8) else { throw P2PError.invalidUTF8 }
        return try json.withCString { try decodeEnvelope(fn($0)) }
    }
}
