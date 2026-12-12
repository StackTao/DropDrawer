import Foundation
import Testing
@testable import DropDrawerCore

@MainActor
final class FakeLan: LanBackend {
    var configured: [(LanVisibility, Bool)] = []
    var sent: [(LanPeer, String, [String])] = []
    var responses: [(String, String?)] = []
    var events: [P2PEvent] = []
    var next = LanPoll()
    var visible = false

    func ensureNode() async -> Bool { true }
    func configure(name: String, visibility: LanVisibility, discovery: Bool) throws -> Bool {
        configured.append((visibility, discovery))
        visible = visibility != .off
        return visible
    }
    func poll() throws -> LanPoll {
        var poll = next
        poll.visible = visible
        next.sends = []
        return poll
    }
    func send(peer: LanPeer, senderName: String, paths: [String]) throws -> String {
        sent.append((peer, senderName, paths))
        return "send-\(sent.count)"
    }
    func respond(offerId: String, inbox: String?) throws { responses.append((offerId, inbox)) }
    func takeTransferEvents() -> [P2PEvent] {
        defer { events = [] }
        return events
    }
    func advertisement() -> (nodeId: String, port: UInt16)? { ("self", 4000) }
}

@MainActor
final class FakeBonjour: LanDiscovering {
    var peers: [LanPeer] = []
    var advertised: Bool?
    var started = false
    func start(name: String, nodeId: String, port: UInt16) { started = true }
    func advertise(_ visible: Bool) { advertised = visible }
    func stop() { started = false }
}

private let peer = LanPeer(nodeId: "node-b", name: "Phone", addrs: ["192.168.1.2:4000"])
private let offer = LanOffer(
    offerId: "o1",
    fromNodeId: "node-a",
    senderName: "Mac",
    files: [LanFileOffer(itemId: "lan-1", name: "a.pdf", size: 10)]
)

private func event(_ json: String) throws -> P2PEvent {
    try JSONDecoder().decode(P2PEvent.self, from: Data(json.utf8))
}

@MainActor
@Suite("Nearby sharing")
struct LanSessionTests {
    let backend = FakeLan()
    let bonjour = FakeBonjour()
    let defaults = UserDefaults(suiteName: "lan-tests-\(UUID().uuidString)")!
    var messages: [String] = []

    func session(_ sink: @escaping (String) -> Void = { _ in }) -> LanSession {
        LanSession(
            backend: backend,
            discovery: bonjour,
            defaults: defaults,
            deviceName: { "My iPhone" },
            inbox: { "/inbox" },
            onMessage: sink
        )
    }

    @Test("Visibility is applied, remembered, announced by Bonjour, and a timed one expires")
    func visibility() async {
        let lan = session()
        await lan.open()
        #expect(bonjour.started)
        #expect(bonjour.advertised == false)
        await lan.setVisibility(.tenMinutes)
        #expect(backend.configured.last?.0 == .tenMinutes)
        #expect(defaults.string(forKey: LanSession.visibilityKey) == "tenMinutes")
        #expect(bonjour.advertised == true)

        backend.visible = false // the ten minutes ran out in the core
        lan.refresh()
        #expect(lan.visibility == .off)
        #expect(bonjour.advertised == false)
    }

    @Test("Bonjour peers are listed without this device or duplicates")
    func peersMerge() async {
        bonjour.peers = [peer, peer, LanPeer(nodeId: "self", name: "Me", addrs: [])]
        let lan = session()
        await lan.open()
        #expect(lan.peers == [peer])
    }

    @Test("Offers are announced once and accepted into the inbox or declined")
    func offers() async {
        backend.next = LanPoll(offers: [offer])
        var said: [String] = []
        let lan = session { said.append($0) }
        await lan.open()
        lan.refresh()
        #expect(lan.offers == [offer])
        #expect(said.count == 1)
        lan.accept(offer)
        #expect(backend.responses.last! == ("o1", "/inbox"))
        #expect(lan.offers.isEmpty)
        lan.decline(offer)
        #expect(backend.responses.last! == ("o1", nil))
    }

    @Test("Sends report the answer and received files are listed")
    func sendAndReceive() async throws {
        backend.next = LanPoll(offers: [offer])
        let lan = session()
        await lan.open()
        lan.send(to: peer, paths: ["/tmp/a.pdf"])
        #expect(lan.waitingFor == ["Phone"])
        backend.next.sends = [LanSendResult(sendId: "send-1", outcome: "declined")]
        lan.refresh()
        #expect(lan.waitingFor.isEmpty)

        lan.accept(offer)
        lan.handleTransferEvent(try event(
            #"{"transfer_id":"t","item_id":"lan-1","bytes_transferred":5,"total_bytes":10}"#
        ))
        #expect(lan.progress["lan-1"] == 0.5)
        backend.events = [try event(
            #"{"transfer_id":"t","item_id":"lan-1","bytes_transferred":10,"total_bytes":10,"finished":true,"saved_path":"/inbox/a.pdf"}"#
        )]
        lan.refresh()
        #expect(lan.received == [LanReceivedFile(name: "a.pdf", path: "/inbox/a.pdf")])
        #expect(lan.progress.isEmpty)
        #expect(LanSession.ownsEvent(itemId: "lan-1"))
        #expect(!LanSession.ownsEvent(itemId: "item-1"))
    }
}
