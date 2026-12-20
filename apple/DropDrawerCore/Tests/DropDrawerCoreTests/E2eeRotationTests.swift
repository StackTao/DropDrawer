import Foundation
import Testing
@testable import DropDrawerCore

/// Answers requests to `rotation.example.com` from a handler, recording bodies.
private final class RotationStub: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (String, Data) -> (Int, Data)
    private static let lock = NSLock()
    nonisolated(unsafe) private static var handler: Handler?

    static func set(_ handler: Handler?) { lock.withLock { Self.handler = handler } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.lock.withLock({ Self.handler }), let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let (status, data) = handler(url.path, Self.body(of: request))
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func body(of request: URLRequest) -> Data {
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buf = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let read = stream.read(&buf, maxLength: buf.count)
                if read <= 0 { break }
                data.append(buf, count: read)
            }
        }
        return data
    }
}

/// Encrypted file names, clipboard texts and account key rotation
/// (docs/E2EE.md, phase 4).
@Suite("End-to-end encryption: names, clipboard, rotation", .serialized) @MainActor
struct E2eeRotationTests {
    private func signedInStore() throws -> DropDrawerStore {
        let suite = "test.\(UUID().uuidString)"
        let store = DropDrawerStore(storage: SessionStorage(suiteName: suite, keychainService: suite))
        store.e2eeKeyStore = MemoryE2eeKeyStore()
        store.user = UserProfile(id: "u1", username: "a")
        store.deviceId = "local"
        store.serverUrl = "https://rotation.example.com"
        let account = try E2eeCrypto.newAccount(userId: "u1")
        store.e2ee.state = E2eeState(enabled: true, keyEpoch: 1)
        store.e2ee.keys = try E2eeCrypto.newDeviceKeys().with(accountKey: account.accountKey, epoch: 1)
        return store
    }

    private func item(_ record: ItemEncryption, name: String) throws -> DrawerItem {
        let obj: [String: Any] = [
            "id": "f1", "user_id": "u1", "owner_device_id": "local", "kind": "file", "name": name, "size": 40,
            "created_at": "2026-12-13T00:00:00Z", "transfer_mode": "cloud_cached", "encryption": record.json,
        ]
        return try JSONDecoder().decode(DrawerItem.self, from: JSONSerialization.data(withJSONObject: obj))
    }

    private func link(_ name: String, titled: Bool = false, count: Int = 1) throws -> ShareLinkInfo {
        let obj: [String: Any] = [
            "code": "c", "item_id": "f1", "item_name": name, "item_count": count, "titled": titled,
            "created_at": "2026-12-13T00:00:00Z", "share_path": "/s/c", "e2ee_key_id": "k",
        ]
        return try JSONDecoder().decode(ShareLinkInfo.self, from: JSONSerialization.data(withJSONObject: obj))
    }

    @Test("Encrypted downloads keep the final file and discard only the staging copy")
    func encryptedCloudDownload() async throws {
        let store = try signedInStore()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let dest = dir.appendingPathComponent("报告.pdf")
        let sealed = store.sealedDownloadURL(for: dest, itemId: "f1")
        let bytes = Data("download".utf8)
        let key = try #require(store.e2ee.accountKey)
        let content = try E2eeCrypto.newContent(accountKey: key, keyEpoch: 1, plainSize: Int64(bytes.count))
        try bytes.write(to: dest)
        try E2eeCrypto.sealFile(contentKey: content.contentKey, input: dest, output: sealed)
        try FileManager.default.removeItem(at: dest)
        try await store.openDownload(content.record, teamId: nil, sealed: sealed, dest: dest)
        #expect(try Data(contentsOf: dest) == bytes)
        #expect(!FileManager.default.fileExists(atPath: sealed.path))

        try Data().write(to: sealed)
        await #expect(throws: (any Error).self) {
            try await store.openDownload(content.record, teamId: nil, sealed: sealed, dest: dest)
        }
        #expect(try Data(contentsOf: dest) == bytes)
        #expect(!FileManager.default.fileExists(atPath: sealed.path))
    }

    @Test("File names are sealed under the item's key and opened on arrival")
    func sealedNames() throws {
        let store = try signedInStore()
        let sealed = try store.sealNewItem(plainSize: 10, text: nil, thumbnail: nil, teamId: nil, name: "报告.pdf")
        let record = try #require(sealed.record)
        let ck = try E2eeCrypto.contentKey(accountKey: store.e2ee.accountKey!, record: record)
        #expect(String(decoding: try E2eeCrypto.openBytes(contentKey: ck, record.sealedName!), as: UTF8.self) == "报告.pdf")
        store.teams = [TeamInfo(id: "t", name: "Team", role: .owner, memberCount: 1)]
        #expect(try store.sealNewItem(plainSize: 10, text: nil, thumbnail: nil, teamId: "t", name: "a").record == nil)

        let stored = try item(record, name: DrawerItem.sealedFileName)
        #expect(stored.isLocked && stored.sealedName == record.sealedName)
        let opened = store.e2ee.readable(stored)
        #expect(opened.name == "报告.pdf" && !opened.isLocked)

        var locked = E2eeSession()
        locked.state = E2eeState(enabled: true, keyEpoch: 1)
        locked.keys = try E2eeCrypto.newDeviceKeys()
        let shown = locked.readable(stored)
        #expect(shown.name == E2eeSession.lockedFileName && shown.isLocked)
        #expect(store.e2ee.readable(shown).name == "报告.pdf")

        store.items = [opened]
        #expect(store.shareLinkName(try link("encrypted")) == "报告.pdf")
        #expect(store.shareLinkName(try link("encrypted 等 2 项", count: 2)).hasPrefix("报告.pdf"))
        #expect(store.shareLinkName(try link("encrypted", titled: true)) == "encrypted")
        store.items = [shown]
        #expect(store.shareLinkName(try link("encrypted")) == E2eeSession.lockedFileName)
    }

    @Test("Encrypted clipboard texts open only with the account key")
    func clipboard() throws {
        let store = try signedInStore()
        let data = try E2eeCrypto.clipboardSeal(accountKey: store.e2ee.accountKey!, text: "一段密码")
        #expect(!data.contains("一段密码"))
        #expect(store.receivedClipboardText(["text": data, "sealed": true]) == "一段密码")
        #expect(store.receivedClipboardText(["text": "plain"]) == "plain")
        store.e2ee.keys = store.e2ee.keys?.with(accountKey: try E2eeCrypto.newAccount(userId: "u1").accountKey)
        #expect(store.receivedClipboardText(["text": data, "sealed": true]) == nil)
        store.e2ee.keys = store.e2ee.keys?.with(accountKey: nil)
        #expect(store.receivedClipboardText(["text": data, "sealed": true]) == nil)
    }

    @Test("Rotation hands kept devices the new key and re-wraps every item at once")
    func rotation() async throws {
        let store = try signedInStore()
        let keys = try #require(store.e2ee.keys)
        let oldKey = try #require(keys.accountKey)
        let content = try E2eeCrypto.newContent(accountKey: oldKey, keyEpoch: 1, plainSize: 10)
        let kept = try E2eeCrypto.newDeviceKeys()
        func device(_ id: String, _ key: E2eeKeys, sealed: Bool = true) throws -> [String: Any] {
            var out: [String: Any] = ["device_id": id, "device_name": id, "public_key": key.publicKey]
            if sealed { out["wrapped_account_key"] = try E2eeCrypto.seal(publicKey: key.publicKey, accountKey: oldKey) }
            return out
        }
        let state: [String: Any] = [
            "enabled": true, "key_epoch": 1, "recovery_wrapped_key": "r",
            "devices": [try device("local", keys), try device("kept", kept), try device("gone", E2eeCrypto.newDeviceKeys()),
                        try device("waiting", E2eeCrypto.newDeviceKeys(), sealed: false)],
        ]
        final class Box: @unchecked Sendable {
            let lock = NSLock()
            var rotated = Data()
            var conflicts = 1
        }
        let box = Box()
        let stateReply = try JSONSerialization.data(withJSONObject: state)
        let rotatedReply = try JSONSerialization.data(withJSONObject: state.merging(["key_epoch": 2]) { $1 })
        let itemsReply = try JSONSerialization.data(withJSONObject: [
            ["id": "f1", "key_id": content.record.keyId, "wrapped_key": content.record.wrappedKey],
        ])
        RotationStub.set { @Sendable path, body in
            switch path {
            case "/api/e2ee/state": return (200, stateReply)
            case "/api/e2ee/items": return (200, itemsReply)
            case "/api/e2ee/rotate":
                return box.lock.withLock {
                    if box.conflicts > 0 { box.conflicts -= 1; return (409, Data("{}".utf8)) }
                    box.rotated = body
                    return (200, rotatedReply)
                }
            case "/api/drawer/items": return (200, Data("[]".utf8))
            default: return (404, Data("{}".utf8))
            }
        }
        defer { RotationStub.set(nil) }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [RotationStub.self]
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel() }
        store.api = APIClient(baseUrl: "https://rotation.example.com", token: "t", session: session)

        let code = try await store.rotateE2ee(removing: ["gone"])
        let body = try #require(try JSONSerialization.jsonObject(with: box.lock.withLock { box.rotated }) as? [String: Any])
        let devices = try #require(body["devices"] as? [String: String])
        #expect(Set(devices.keys) == ["local", "kept"])
        let newKey = try #require(store.e2ee.accountKey)
        #expect(newKey != oldKey && store.e2ee.keys?.accountEpoch == 2)
        #expect(store.e2eeKeyStore.read(server: store.serverUrl, user: "u1")?.accountKey == newKey)
        let recovery = try #require(body["recovery_wrapped_key"] as? String)
        #expect(try E2eeCrypto.recover(userId: "u1", code: code, recoveryWrappedKey: recovery) == newKey)
        let items = try #require(body["items"] as? [String: String])
        var rewrapped = content.record
        rewrapped.wrappedKey = try #require(items["f1"])
        #expect(try E2eeCrypto.contentKey(accountKey: newKey, record: rewrapped) == content.contentKey)

        // The kept device checks the new key came from the old one.
        let next = try E2eeCrypto.open(kept, sealed: try #require(devices["kept"]))
        let proof = try #require(body["rotation_proof"] as? String)
        #expect(next == newKey)
        #expect(E2eeCrypto.rotationIsGenuine(accountKey: oldKey, newAccountKey: next, epoch: 2, proof: proof))
        #expect(!E2eeCrypto.rotationIsGenuine(accountKey: oldKey, newAccountKey: next, epoch: 3, proof: proof))
    }

    @Test("A device follows a rotation only with a proof from its own key")
    func followsRotation() throws {
        let store = try signedInStore()
        let keys = try #require(store.e2ee.keys)
        let oldKey = try #require(keys.accountKey)
        let newKey = try E2eeCrypto.newAccount(userId: "u1").accountKey
        let forged = try E2eeCrypto.newAccount(userId: "u1").accountKey
        let genuine = try E2eeCrypto.rotationProof(accountKey: oldKey, newAccountKey: newKey, epoch: 2)
        let wrongEpoch = try E2eeCrypto.rotationProof(accountKey: oldKey, newAccountKey: newKey, epoch: 3)
        func state(_ key: String, proof: String, epoch: Int = 2, publicKey: String? = nil) throws -> E2eeState {
            let device = E2eeDeviceKey(
                deviceId: "local", deviceName: "l", publicKey: publicKey ?? keys.publicKey,
                wrappedAccountKey: try E2eeCrypto.seal(publicKey: keys.publicKey, accountKey: key))
            return E2eeState(enabled: true, keyEpoch: epoch, devices: [device], rotationProof: proof)
        }

        let followed = try store.followRotation(try state(newKey, proof: genuine), keys: keys, deviceId: "local")
        #expect(followed.accountKey == newKey && followed.accountEpoch == 2 && followed.publicKey == keys.publicKey)
        for bad in [try state(forged, proof: genuine), try state(newKey, proof: wrongEpoch),
                    try state(newKey, proof: genuine, epoch: 3)] {
            let refused = try store.followRotation(bad, keys: keys, deviceId: "local")
            // A fresh key pair: the server's copy is dropped and the device waits for approval.
            #expect(refused.accountKey == nil && refused.publicKey != keys.publicKey)
        }
        // Left out of the rotation: same key pair, no key.
        let left = try store.followRotation(E2eeState(enabled: true, keyEpoch: 2), keys: keys, deviceId: "local")
        #expect(left.accountKey == nil && left.publicKey == keys.publicKey)
        #expect(try store.followRotation(try state(newKey, proof: genuine, epoch: 1), keys: keys, deviceId: "local") == keys)
    }

    @Test("enableE2ee 409 rolls back the unused key and refreshes to locked so recovery works")
    func enableConflictRecoversCleanly() async throws {
        let suite = "test.\(UUID().uuidString)"
        let store = DropDrawerStore(storage: SessionStorage(suiteName: suite, keychainService: suite))
        store.e2eeKeyStore = MemoryE2eeKeyStore()
        store.user = UserProfile(id: "u1", username: "a")
        store.deviceId = "iphone"
        store.serverUrl = "https://rotation.example.com"

        let existingAccount = try E2eeCrypto.newAccount(userId: "u1")
        let oldDeviceKey = try E2eeCrypto.newDeviceKeys()
        final class ServerBox: @unchecked Sendable {
            let lock = NSLock()
            let recoveryWrappedKey: String
            var devicePublicKey: String
            var deviceWrappedKey: String?
            var putBodies: [[String: Any]] = []
            init(publicKey: String, recoveryWrappedKey: String) {
                self.devicePublicKey = publicKey
                self.recoveryWrappedKey = recoveryWrappedKey
            }
            func stateJSON() -> Data {
                let (pk, wk) = lock.withLock { (devicePublicKey, deviceWrappedKey) }
                var dev: [String: Any] = ["device_id": "iphone", "device_name": "iPhone", "public_key": pk]
                if let wk { dev["wrapped_account_key"] = wk }
                let obj: [String: Any] = [
                    "enabled": true,
                    "key_epoch": 1,
                    "recovery_wrapped_key": recoveryWrappedKey,
                    "devices": [dev],
                ]
                return try! JSONSerialization.data(withJSONObject: obj)
            }
        }
        let server = ServerBox(publicKey: oldDeviceKey.publicKey, recoveryWrappedKey: existingAccount.recoveryWrappedKey)

        RotationStub.set { @Sendable path, body in
            switch path {
            case "/api/e2ee/enable":
                return (409, Data("这个账号已经开启了端到端加密".utf8))
            case "/api/e2ee/state":
                return (200, server.stateJSON())
            case "/api/e2ee/devices/iphone":
                let json = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
                let pk = json["public_key"] as? String ?? ""
                let wk = json["wrapped_account_key"] as? String
                return server.lock.withLock {
                    server.putBodies.append(json)
                    // Mirror server's KeyChanged check: wrapped key with mismatched public_key -> 409.
                    if wk != nil && server.devicePublicKey != pk {
                        return (409, Data("这台设备的密钥已更换，请刷新后重试".utf8))
                    }
                    server.devicePublicKey = pk
                    server.deviceWrappedKey = wk
                    var dev: [String: Any] = ["device_id": "iphone", "device_name": "iPhone", "public_key": pk]
                    if let wk { dev["wrapped_account_key"] = wk }
                    let obj: [String: Any] = [
                        "enabled": true,
                        "key_epoch": 1,
                        "recovery_wrapped_key": existingAccount.recoveryWrappedKey,
                        "devices": [dev],
                    ]
                    return (200, try! JSONSerialization.data(withJSONObject: obj))
                }
            default:
                return (404, Data("{}".utf8))
            }
        }
        defer { RotationStub.set(nil) }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [RotationStub.self]
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel() }
        store.api = APIClient(baseUrl: "https://rotation.example.com", token: "t", session: session)

        // User taps "Turn on" while local state was still off: server returns 409.
        await #expect(throws: APIError.self) {
            _ = try await store.enableE2ee()
        }
        // State is immediately known as locked (not stuck at .off), and no fake accountKey was kept.
        #expect(store.e2ee.stateKnown == true)
        #expect(store.e2ee.status == .locked)
        #expect(store.e2ee.accountKey == nil)
        #expect(store.e2eeKeyStore.read(server: store.serverUrl, user: "u1")?.accountKey == nil)

        // Now user enters the recovery code and it succeeds without logging out.
        try await store.recoverE2ee(code: existingAccount.recoveryCode)
        #expect(store.e2ee.status == .ready)
        #expect(store.e2ee.accountKey == existingAccount.accountKey)
    }

    @Test("Keychain read error preserves server state and never overwrites the server device key")
    func keychainReadErrorDoesNotResetDeviceKey() async throws {
        final class FailingReadKeyStore: E2eeKeyStore, @unchecked Sendable {
            func read(server: String, user: String) -> E2eeKeys? { nil }
            func readResult(server: String, user: String) throws -> E2eeKeys? {
                throw E2eeError.native("keychain read -25308")
            }
            func write(_ keys: E2eeKeys, server: String, user: String) throws {}
            func delete(server: String, user: String) {}
        }

        let suite = "test.\(UUID().uuidString)"
        let store = DropDrawerStore(storage: SessionStorage(suiteName: suite, keychainService: suite))
        store.e2eeKeyStore = FailingReadKeyStore()
        store.user = UserProfile(id: "u1", username: "a")
        store.deviceId = "iphone"
        store.serverUrl = "https://rotation.example.com"

        final class Flag: @unchecked Sendable {
            let lock = NSLock()
            var putCalled = false
        }
        let flag = Flag()
        let stateReply = try JSONSerialization.data(withJSONObject: [
            "enabled": true,
            "key_epoch": 1,
            "recovery_wrapped_key": "r",
            "devices": [["device_id": "iphone", "device_name": "iPhone", "public_key": "pk", "wrapped_account_key": "wk"]],
        ])
        RotationStub.set { @Sendable path, _ in
            switch path {
            case "/api/e2ee/state": return (200, stateReply)
            case "/api/e2ee/devices/iphone":
                flag.lock.withLock { flag.putCalled = true }
                return (200, stateReply)
            default: return (404, Data("{}".utf8))
            }
        }
        defer { RotationStub.set(nil) }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [RotationStub.self]
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel() }
        store.api = APIClient(baseUrl: "https://rotation.example.com", token: "t", session: session)

        await store.refreshE2ee()
        // Server state is still published as enabled (locked), never stuck at .off.
        #expect(store.e2ee.stateKnown == true)
        #expect(store.e2ee.status == .locked)
        #expect(store.e2eeRefreshError != nil)
        // Crucially, the server's approved device key was NOT overwritten!
        #expect(flag.lock.withLock { flag.putCalled } == false)
    }

    @Test("refreshE2ee splits device key upload when server holds a stale public key")
    func refreshE2eeSplitsMismatchedPublicKey() async throws {
        let store = try signedInStore()
        let keys = try #require(store.e2ee.keys)
        let stale = try E2eeCrypto.newDeviceKeys()

        final class PutRecorder: @unchecked Sendable {
            let lock = NSLock()
            var serverPublicKey: String
            var wrappedCount = 0
            var unwrappedCount = 0
            init(_ pk: String) { self.serverPublicKey = pk }
        }
        let rec = PutRecorder(stale.publicKey)
        RotationStub.set { @Sendable path, body in
            switch path {
            case "/api/e2ee/state":
                let pk = rec.lock.withLock { rec.serverPublicKey }
                let obj: [String: Any] = [
                    "enabled": true, "key_epoch": 1, "recovery_wrapped_key": "r",
                    "devices": [["device_id": "local", "device_name": "l", "public_key": pk]],
                ]
                return (200, try! JSONSerialization.data(withJSONObject: obj))
            case "/api/e2ee/devices/local":
                let json = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
                let pk = json["public_key"] as? String ?? ""
                let wk = json["wrapped_account_key"] as? String
                return rec.lock.withLock {
                    if wk != nil && rec.serverPublicKey != pk {
                        return (409, Data("KeyChanged".utf8))
                    }
                    rec.serverPublicKey = pk
                    if wk != nil { rec.wrappedCount += 1 } else { rec.unwrappedCount += 1 }
                    var dev: [String: Any] = ["device_id": "local", "device_name": "l", "public_key": pk]
                    if let wk { dev["wrapped_account_key"] = wk }
                    let obj: [String: Any] = [
                        "enabled": true, "key_epoch": 1, "recovery_wrapped_key": "r",
                        "devices": [dev],
                    ]
                    return (200, try! JSONSerialization.data(withJSONObject: obj))
                }
            default:
                return (404, Data("{}".utf8))
            }
        }
        defer { RotationStub.set(nil) }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [RotationStub.self]
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel() }
        store.api = APIClient(baseUrl: "https://rotation.example.com", token: "t", session: session)

        await store.refreshE2ee()
        #expect(store.e2ee.status == .ready)
        #expect(store.e2eeRefreshError == nil)
        #expect(rec.lock.withLock { rec.serverPublicKey } == keys.publicKey)
        #expect(rec.lock.withLock { rec.unwrappedCount } == 1)
        #expect(rec.lock.withLock { rec.wrappedCount } == 1)
    }
}
