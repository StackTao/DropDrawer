import Foundation
import Testing
@testable import DropDrawerCore

@Suite("End-to-end encryption")
struct E2eeTests {
    private func itemJSON(encryption: ItemEncryption?, text: String? = nil, thumb: String? = nil, size: Int64) throws -> Data {
        var obj: [String: Any] = [
            "id": "i1", "user_id": "u1", "owner_device_id": "d1", "kind": text == nil ? "file" : "text",
            "name": "n", "size": size, "created_at": "2026-12-13T00:00:00Z", "transfer_mode": "cloud_cached",
        ]
        if let encryption { obj["encryption"] = encryption.json }
        if let text { obj["text_content"] = text }
        if let thumb { obj["thumbnail_base64"] = thumb }
        return try JSONSerialization.data(withJSONObject: obj)
    }

    @Test("Team devices need approval and verify rewrapped history after rotation")
    func teamKeys() throws {
        var admin = E2eeSession(), member = E2eeSession()
        admin.keys = try E2eeCrypto.newDeviceKeys().with(accountKey: E2eeCrypto.newAccount(userId: "a").accountKey)
        member.keys = try E2eeCrypto.newDeviceKeys().with(accountKey: E2eeCrypto.newAccount(userId: "b").accountKey)
        let a = try #require(admin.keys), b = try #require(member.keys)
        var grants: [String: [String: String]] = [:]
        func snapshot(_ epoch: Int, pending: Bool = false, items: [TeamKeyState.Item] = [], proof: String? = nil) -> TeamKeyState {
            let devices = [("a", a), ("b", b)].map { id, keys in
                TeamKeyDevice(id: id, username: id, name: id, publicKey: keys.publicKey,
                    approved: grants[id] != nil, sealed: grants[id]?["sealed"])
            }
            return TeamKeyState(epoch: epoch, pending: pending, proof: proof, backup_id: nil, backup: nil, items: items, devices: devices)
        }
        let enable = try admin.teamChange("t", device: "a", state: snapshot(0))
        grants = try #require(enable["devices"] as? [String: [String: String]])
        try admin.acceptTeamKey("t", device: "a", state: snapshot(1))
        try member.acceptTeamKey("t", device: "b", state: snapshot(1))
        #expect(throws: E2eeError.self) { try member.spaceKey("t") }
        let grant = try admin.teamChange("t", device: "a", state: snapshot(1), approve: snapshot(1).devices[1])
        grants.merge(try #require(grant["devices"] as? [String: [String: String]])) { _, v in v }
        try member.acceptTeamKey("t", device: "b", state: snapshot(1))
        let file = try E2eeCrypto.newContent(accountKey: member.spaceKey("t"), keyEpoch: 1, plainSize: 5, name: "photo")
        var record = file.record
        let items = [TeamKeyState.Item(id: "f", key_id: record.keyId, wrapped_key: record.wrappedKey)]
        let rotate = try admin.teamChange("t", device: "a", state: snapshot(1, pending: true, items: items))
        grants = try #require(rotate["devices"] as? [String: [String: String]])
        #expect(throws: E2eeError.self) { try member.acceptTeamKey("t", device: "b", state: snapshot(2, proof: "bad")) }
        try member.acceptTeamKey("t", device: "b", state: snapshot(2, proof: rotate["proof"] as? String))
        record.wrappedKey = try #require((rotate["items"] as? [String: String])?["f"])
        record.keyEpoch = 2
        #expect(try E2eeCrypto.contentKey(accountKey: member.spaceKey("t", 2), record: record) == file.contentKey)
    }

    @Test("Encrypted P2P uses the same challenge response as Flutter")
    func pullToken() throws {
        var session = E2eeSession()
        #expect(throws: E2eeError.self) { try session.pullToken(itemId: "item", challenge: "ak1:challenge") }
        session.keys = E2eeKeys(secretKey: "", publicKey: "", accountKey: Data(repeating: 0, count: 32).base64EncodedString())
        #expect(try session.pullToken(itemId: "item", challenge: "ak1:challenge") == "P/zSrCrynhjgRsOUityE8rKENxjHMkcGo0gcaCKfuZQ=")
    }

    @Test("Encrypted items show the plaintext size and never ciphertext as text")
    func decodesEncryptedItems() throws {
        let record = ItemEncryption(chunkSize: 1_048_576, keyEpoch: 1, wrappedKey: "w", keyId: "k", plainSize: 5)
        let item = try JSONDecoder().decode(DrawerItem.self, from: itemJSON(encryption: record, text: "REREMQ==", size: 38))
        #expect(item.size == 5 && item.storedSize == 38)
        #expect(item.textContent == nil && item.sealedText == "REREMQ==")
        #expect(item.isLocked && item.encryption == record)

        let plain = try JSONDecoder().decode(DrawerItem.self, from: itemJSON(encryption: nil, text: "hello", size: 5))
        #expect(plain.textContent == "hello" && plain.storedSize == 5 && !plain.isLocked)
        let state = try JSONDecoder().decode(E2eeState.self, from: Data(#"{"enabled":true,"key_epoch":2,"devices":[{"device_id":"d","device_name":"Mac","public_key":"p"}]}"#.utf8))
        #expect(state.enabled && state.keyEpoch == 2 && state.devices.first?.waiting == true)
    }

    @Test("A device given the account key opens what another device sealed")
    func roundTrip() throws {
        let account = try E2eeCrypto.newAccount(userId: "u1")
        let content = try E2eeCrypto.newContent(accountKey: account.accountKey, keyEpoch: 1, plainSize: 5)
        let sealedText = try E2eeCrypto.sealBytes(contentKey: content.contentKey, Data("hello".utf8))
        let sealedThumb = try E2eeCrypto.sealBytes(contentKey: content.contentKey, Data([1, 2, 3]))
        let stored = try E2eeCrypto.storedSize(plainSize: 5)
        #expect(Int64(Data(base64Encoded: sealedText)!.count) == stored)
        let item = try JSONDecoder().decode(
            DrawerItem.self,
            from: itemJSON(encryption: content.record, text: sealedText, thumb: sealedThumb, size: stored))

        let deviceKeys = try E2eeCrypto.newDeviceKeys()
        var session = E2eeSession()
        session.state = E2eeState(enabled: true, keyEpoch: 1)
        session.keys = deviceKeys
        #expect(session.status == .locked)
        #expect(session.readable(item).isLocked)

        let handedOver = try E2eeCrypto.seal(publicKey: deviceKeys.publicKey, accountKey: account.accountKey)
        session.keys = deviceKeys.with(accountKey: try E2eeCrypto.open(deviceKeys, sealed: handedOver))
        #expect(session.status == .ready)
        let opened = session.readable(item)
        #expect(!opened.isLocked && opened.textContent == "hello")
        #expect(opened.thumbnailBase64 == Data([1, 2, 3]).base64EncodedString())

        #expect(try E2eeCrypto.recover(userId: "u1", code: account.recoveryCode, recoveryWrappedKey: account.recoveryWrappedKey) == account.accountKey)
        #expect(throws: E2eeError.wrongRecoveryCode) {
            try E2eeCrypto.recover(userId: "u2", code: account.recoveryCode, recoveryWrappedKey: account.recoveryWrappedKey)
        }
        // A key from another account leaves the item locked.
        session.keys = deviceKeys.with(accountKey: try E2eeCrypto.newAccount(userId: "u1").accountKey)
        #expect(session.readable(item).isLocked)
    }

    @Test("Files encrypt to the advertised size and decrypt back")
    func files() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let plain = Data((0..<3000).map { UInt8($0 % 251) })
        let input = dir.appendingPathComponent("a.bin"), sealed = dir.appendingPathComponent("a.dde1"), out = dir.appendingPathComponent("b.bin")
        try plain.write(to: input)
        let account = try E2eeCrypto.newAccount(userId: "u1")
        let content = try E2eeCrypto.newContent(accountKey: account.accountKey, keyEpoch: 1, plainSize: Int64(plain.count))
        try E2eeCrypto.sealFile(contentKey: content.contentKey, input: input, output: sealed)
        let size = try FileManager.default.attributesOfItem(atPath: sealed.path)[.size] as? Int
        #expect(Int64(size ?? 0) == (try E2eeCrypto.storedSize(plainSize: Int64(plain.count))))
        let ck = try E2eeCrypto.contentKey(accountKey: account.accountKey, record: content.record)
        try E2eeCrypto.openFile(contentKey: ck, input: sealed, output: out)
        #expect(try Data(contentsOf: out) == plain)
    }

    @Test("Socket items open once the account key is on the device") @MainActor
    func storeOpensItems() throws {
        let suite = "test.\(UUID().uuidString)"
        let store = DropDrawerStore(storage: SessionStorage(suiteName: suite, keychainService: suite))
        store.e2eeKeyStore = MemoryE2eeKeyStore()
        let account = try E2eeCrypto.newAccount(userId: "u1")
        let keys = try E2eeCrypto.newDeviceKeys()
        store.e2ee.state = E2eeState(enabled: true, keyEpoch: 1)
        store.e2ee.keys = keys
        #expect(throws: E2eeError.self) {
            try store.sealNewItem(plainSize: 2, text: "hi", thumbnail: nil, teamId: nil)
        }
        let content = try E2eeCrypto.newContent(accountKey: account.accountKey, keyEpoch: 1, plainSize: 2)
        let data = try itemJSON(
            encryption: content.record,
            text: E2eeCrypto.sealBytes(contentKey: content.contentKey, Data("hi".utf8)),
            size: E2eeCrypto.storedSize(plainSize: 2))
        let payload = String(decoding: data, as: UTF8.self)
        store.handleWSMessage(#"{"type":"item_added","payload":\#(payload)}"#)
        #expect(store.items.first?.isLocked == true)

        store.e2ee.keys = keys.with(accountKey: account.accountKey)
        store.openLockedItems()
        #expect(store.items.first?.textContent == "hi")

        // New personal text is sealed; team items stay plain.
        let sealed = try store.sealNewItem(plainSize: 2, text: "hi", thumbnail: nil, teamId: nil)
        #expect(sealed.record != nil && sealed.text != "hi" && sealed.size > 2)
        store.teams = [TeamInfo(id: "t", name: "Team", role: .owner, memberCount: 1)]
        let team = try store.sealNewItem(plainSize: 2, text: "hi", thumbnail: nil, teamId: "t")
        #expect(team.record == nil && team.text == "hi" && team.size == 2)
    }

    @Test("Links to encrypted items carry wrapped keys, and the key only in the fragment")
    func shareLinks() throws {
        let account = try E2eeCrypto.newAccount(userId: "u1")
        var session = E2eeSession()
        session.state = E2eeState(enabled: true, keyEpoch: 1)
        session.keys = try E2eeCrypto.newDeviceKeys().with(accountKey: account.accountKey)
        let content = try E2eeCrypto.newContent(accountKey: account.accountKey, keyEpoch: 1, plainSize: 10)
        let sealed = try JSONDecoder().decode(DrawerItem.self, from: itemJSON(
            encryption: content.record, size: E2eeCrypto.storedSize(plainSize: 10)))
        let plain = try JSONDecoder().decode(DrawerItem.self, from: itemJSON(encryption: nil, size: 3))

        #expect(try session.shareKeys(for: [plain]) == nil)
        let keys = try #require(try session.shareKeys(for: [sealed]))
        let keyId = try #require(keys["key_id"] as? String)
        let wrapped = try #require(keys["items"] as? [String: String])
        #expect(Array(wrapped.keys) == [sealed.id])
        #expect(Data(base64Encoded: wrapped[sealed.id]!)?.count == 60)

        let json = #"{"code":"c1","item_id":"i","item_name":"n","created_at":"2026-12-13T00:00:00Z","share_path":"/s/c1","e2ee_key_id":"\#(keyId)"}"#
        let link = try JSONDecoder().decode(ShareLinkInfo.self, from: Data(json.utf8))
        #expect(link.e2eeKeyId == keyId)
        let url = session.shareAddress("https://drop.example.com/s/c1", link: link, passcode: "a b")
        #expect(url.hasPrefix("https://drop.example.com/s/c1?p=a%20b#k="))
        var fragment = String(url.split(separator: "#k=").last!)
            .replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while fragment.count % 4 != 0 { fragment += "=" }
        let shareKey = try E2eeCrypto.shareKey(accountKey: account.accountKey, keyId: keyId)
        #expect(Data(base64Encoded: fragment) == Data(base64Encoded: shareKey))

        // Without the account key: no link key, and no new keyed link.
        session.keys = try E2eeCrypto.newDeviceKeys()
        #expect(session.shareAddress("https://x/s/c1", link: link) == "https://x/s/c1")
        #expect(throws: E2eeError.needsKey) { try session.shareKeys(for: [sealed]) }
    }

    @Test("Pairing carries the new device's key and the sealed account key")
    func pairingFields() throws {
        let info = try JSONDecoder().decode(PairInfo.self, from: Data(#"{"device_name":"Mac","platform":"macos","expires_in":90,"e2ee_public_key":"pk"}"#.utf8))
        #expect(info.e2eePublicKey == "pk")
        let store = MemoryE2eeKeyStore()
        let keys = E2eeKeys(secretKey: "s", publicKey: "p", accountKey: "a")
        try store.write(keys, server: "https://a", user: "u1")
        #expect(store.read(server: "https://A", user: "u1") == keys)
        #expect(store.read(server: "https://b", user: "u1") == nil)
        store.delete(server: "https://a", user: "u1")
        #expect(store.read(server: "https://a", user: "u1") == nil)
    }
}
