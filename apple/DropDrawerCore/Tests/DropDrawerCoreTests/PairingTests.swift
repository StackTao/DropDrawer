import Foundation
import Testing
@testable import DropDrawerCore

@Suite("Pairing")
struct PairingTests {
    private let start = PairStart(id: "abc", pollKey: "p", approveKey: "k+/=", code: "123456", expiresIn: 120)

    @Test("A sign-in link names the server and round-trips")
    func linkRoundTrip() throws {
        let link = start.link(server: "https://drawer.example/")
        #expect(link.hasPrefix("dropdrawer://pair?"))
        let target = try #require(PairTarget(link: URL(string: link)!))
        #expect(target.server == "https://drawer.example")
        #expect(target.body == ["id": "abc", "approve_key": "k+/="])
        #expect(target.matches(server: "https://Drawer.example/"))
        #expect(!target.matches(server: "https://other.example"))
    }

    @Test("Other links and malformed codes are rejected")
    func rejectsOtherLinks() {
        #expect(PairTarget(link: URL(string: "https://evil.example/pair?id=a&s=b")!) == nil)
        #expect(PairTarget(link: URL(string: "dropdrawer://share?id=a&s=b")!) == nil)
        #expect(PairTarget(link: URL(string: "dropdrawer://pair?id=a")!) == nil)
        #expect(PairTarget(code: " 12 34 56 ")?.body == ["code": "123456"])
        #expect(PairTarget(code: "12345") == nil)
    }

    @Test("The code is shown in two groups of three")
    func spacedCode() {
        #expect(start.spacedCode == "123 456")
    }

    @Test("Responses decode from the server's JSON")
    func decodes() throws {
        let json = #"{"id":"i","poll_key":"p","approve_key":"a","code":"000111","expires_in":120}"#
        let decoded = try JSONDecoder().decode(PairStart.self, from: Data(json.utf8))
        #expect(decoded.pollKey == "p" && decoded.code == "000111")
        let info = try JSONDecoder().decode(PairInfo.self, from: Data(#"{"device_name":"Office Mac","platform":"macos","expires_in":90}"#.utf8))
        #expect(info.deviceName == "Office Mac")
    }
}

@Suite("Send targets")
struct SendTargetTests {
    @Test("Targeted items show only on the sender and the chosen devices")
    func targetedItems() throws {
        let json = #"{"id":"i","user_id":"u","owner_device_id":"mac","name":"a","created_at":"2026-01-01T00:00:00Z","target_device_ids":["phone"]}"#
        let item = try JSONDecoder().decode(DrawerItem.self, from: Data(json.utf8))
        #expect(item.targetDeviceIds == ["phone"])
        #expect(item.isForDevice("phone") && item.isForDevice("mac") && !item.isForDevice("pc"))
        let everywhere = DrawerItem(id: "j", userId: "u", ownerDeviceId: "mac", name: "b")
        #expect(everywhere.isForDevice("pc"))
    }
}

@Suite("Pickup codes")
struct PickupCodeTests {
    @Test("Typed codes are reduced to six digits and shown in two groups")
    func normalizes() throws {
        #expect(PickupCode.normalized(" 042 917 ") == "042917")
        #expect(PickupCode.normalized("04291") == nil)
        #expect(PickupCode.normalized("０４２９１７") == nil)
        let decoded = try JSONDecoder().decode(PickupCode.self, from: Data(#"{"pickup_code":"042917","expires_in":600}"#.utf8))
        #expect(decoded.spacedCode == "042 917" && decoded.expiresIn == 600)
    }
}

@Suite("Account alerts")
struct AlertTests {
    @Test("Share downloads and deliveries become toasts without shared text") @MainActor
    func alerts() {
        let suite = "test.\(UUID().uuidString)"
        let store = DropDrawerStore(storage: SessionStorage(suiteName: suite, keychainService: suite))
        store.handleWSMessage(#"{"type":"share_downloaded","payload":{"code":"c","name":"a.pdf","download_count":2}}"#)
        #expect(store.toastMessage?.contains("a.pdf") == true)

        store.items = [DrawerItem(id: "t", userId: "u", ownerDeviceId: "mac", kind: "text", name: "secret plan")]
        store.handleWSMessage(#"{"type":"item_delivered","payload":{"item_id":"t","from_device_id":"mac"}}"#)
        #expect(store.toastMessage?.contains("secret") == false)
        store.toastMessage = nil
        store.handleWSMessage(#"{"type":"item_delivered","payload":{"item_id":"gone","from_device_id":"mac"}}"#)
        #expect(store.toastMessage == nil)
    }
}

@Suite("Clipboard sync")
struct ClipboardSyncTests {
    @Test("Text from another device lands on the clipboard only when sync is on") @MainActor
    func receive() {
        let suite = "test.\(UUID().uuidString)"
        let store = DropDrawerStore(storage: SessionStorage(suiteName: suite, keychainService: suite))
        var written: [String] = []
        store.clipboardWriter = { written.append($0) }
        let event = #"{"type":"clipboard_changed","payload":{"text":"hello","from_device_id":"mac"}}"#
        store.handleWSMessage(event)
        #expect(written.isEmpty)
        store.setClipboardSync(true)
        store.handleWSMessage(event)
        #expect(written == ["hello"])
        store.setClipboardSync(false)
    }
}

@Suite("Default server")
struct DefaultServerTests {
    @Test func customServerDetection() {
        #expect(!SessionStorage.isCustomServer(SessionStorage.defaultServerUrl))
        #expect(!SessionStorage.isCustomServer(SessionStorage.defaultServerUrl + "/"))
        #expect(!SessionStorage.isCustomServer("  "))
        #expect(SessionStorage.isCustomServer("https://drawer.example"))
    }
}

@Suite("Server links")
struct ServerLinkTests {
    @Test func parse() {
        #expect(PairTarget.server(fromServerLink: URL(string: "dropdrawer://server?url=https%3A%2F%2Fdrawer.example%3A8443%2Fx")!)
            == "https://drawer.example:8443")
        #expect(PairTarget.server(fromServerLink: URL(string: "dropdrawer://server?url=javascript%3Aalert(1)")!) == nil)
        #expect(PairTarget.server(fromServerLink: URL(string: "dropdrawer://pair?server=https://x")!) == nil)
    }

    @Test @MainActor func signedOutStoreTakesTheServer() {
        let suite = "test.\(UUID().uuidString)"
        let store = DropDrawerStore(storage: SessionStorage(suiteName: suite, keychainService: suite))
        store.receiveServerLink(URL(string: "dropdrawer://server?url=https%3A%2F%2Fdrawer.example")!)
        #expect(store.serverUrl == "https://drawer.example")
        #expect(store.serverLinkRevision == 1)
    }
}
