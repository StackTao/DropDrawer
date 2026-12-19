import CryptoKit
import DropDrawerP2P
import Foundation
import Security

/// An encrypted item's record (docs/E2EE.md §4.3). The item's `size` on the
/// server is the ciphertext size; ``plainSize`` is what the user sees.
public struct ItemEncryption: Codable, Sendable, Equatable, Hashable {
    public var scheme: String
    public var chunkSize: Int
    public var keyEpoch: Int
    public var wrappedKey: String
    public var keyId: String
    public var plainSize: Int64
    /// base64 `DDE1` of the file name; the server keeps only a placeholder.
    public var sealedName: String?

    enum CodingKeys: String, CodingKey {
        case scheme
        case chunkSize = "chunk_size"
        case keyEpoch = "key_epoch"
        case wrappedKey = "wrapped_key"
        case keyId = "key_id"
        case plainSize = "plain_size"
        case sealedName = "sealed_name"
    }

    public init(
        scheme: String = "dde1", chunkSize: Int, keyEpoch: Int, wrappedKey: String, keyId: String, plainSize: Int64,
        sealedName: String? = nil
    ) {
        self.sealedName = sealedName
        self.scheme = scheme
        self.chunkSize = chunkSize
        self.keyEpoch = keyEpoch
        self.wrappedKey = wrappedKey
        self.keyId = keyId
        self.plainSize = plainSize
    }

    var json: [String: Any] {
        var out: [String: Any] = ["scheme": scheme, "chunk_size": chunkSize, "key_epoch": keyEpoch,
                                  "wrapped_key": wrappedKey, "key_id": keyId, "plain_size": plainSize]
        if let sealedName { out["sealed_name"] = sealedName }
        return out
    }
}

/// A device's public key and, once approved, its copy of the account key.
public struct E2eeDeviceKey: Decodable, Sendable, Equatable, Identifiable {
    public let deviceId: String
    public let deviceName: String
    public let publicKey: String
    public let wrappedAccountKey: String?

    public var id: String { deviceId }
    /// Registered, but no device has handed it the account key yet.
    public var waiting: Bool { wrappedAccountKey == nil }

    enum CodingKeys: String, CodingKey {
        case deviceId = "device_id", deviceName = "device_name", publicKey = "public_key"
        case wrappedAccountKey = "wrapped_account_key"
    }

    public init(deviceId: String, deviceName: String, publicKey: String, wrappedAccountKey: String?) {
        self.deviceId = deviceId
        self.deviceName = deviceName
        self.publicKey = publicKey
        self.wrappedAccountKey = wrappedAccountKey
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        deviceId = try c.decode(String.self, forKey: .deviceId)
        deviceName = try c.decodeIfPresent(String.self, forKey: .deviceName) ?? ""
        publicKey = try c.decode(String.self, forKey: .publicKey)
        wrappedAccountKey = try c.decodeIfPresent(String.self, forKey: .wrappedAccountKey)
    }
}

/// The account's encryption state from `/api/e2ee/state`.
public struct E2eeState: Decodable, Sendable, Equatable {
    public var enabled = false
    public var keyEpoch = 0
    public var recoveryWrappedKey: String?
    public var devices: [E2eeDeviceKey] = []
    /// From the last rotation, made with the previous account key; devices
    /// holding it check this before taking the new key.
    public var rotationProof: String?

    enum CodingKeys: String, CodingKey {
        case enabled, devices
        case keyEpoch = "key_epoch"
        case recoveryWrappedKey = "recovery_wrapped_key"
        case rotationProof = "rotation_proof"
    }

    public init(
        enabled: Bool = false, keyEpoch: Int = 0, recoveryWrappedKey: String? = nil, devices: [E2eeDeviceKey] = [],
        rotationProof: String? = nil
    ) {
        self.rotationProof = rotationProof
        self.enabled = enabled
        self.keyEpoch = keyEpoch
        self.recoveryWrappedKey = recoveryWrappedKey
        self.devices = devices
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        keyEpoch = try c.decodeIfPresent(Int.self, forKey: .keyEpoch) ?? 0
        recoveryWrappedKey = try c.decodeIfPresent(String.self, forKey: .recoveryWrappedKey)
        devices = try c.decodeIfPresent([E2eeDeviceKey].self, forKey: .devices) ?? []
        rotationProof = try c.decodeIfPresent(String.self, forKey: .rotationProof)
    }
}

/// This device's key pair and, once it has it, the account key (all base64).
public struct E2eeKeys: Codable, Sendable, Equatable {
    public let secretKey: String
    public let publicKey: String
    public var accountKey: String?
    /// The epoch of ``accountKey``; keys saved before rotation existed are 1.
    public var accountEpoch: Int

    enum CodingKeys: String, CodingKey {
        case secretKey = "secret_key", publicKey = "public_key", accountKey = "account_key"
        case accountEpoch = "account_epoch"
    }

    public init(secretKey: String, publicKey: String, accountKey: String? = nil, accountEpoch: Int = 1) {
        self.secretKey = secretKey
        self.publicKey = publicKey
        self.accountKey = accountKey
        self.accountEpoch = accountEpoch
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        secretKey = try c.decode(String.self, forKey: .secretKey)
        publicKey = try c.decode(String.self, forKey: .publicKey)
        accountKey = try c.decodeIfPresent(String.self, forKey: .accountKey)
        accountEpoch = try c.decodeIfPresent(Int.self, forKey: .accountEpoch) ?? 1
    }

    public func with(accountKey: String?, epoch: Int? = nil) -> E2eeKeys {
        E2eeKeys(secretKey: secretKey, publicKey: publicKey, accountKey: accountKey, accountEpoch: epoch ?? accountEpoch)
    }
}

public enum E2eeStatus: Sendable, Equatable {
    /// The native library or the server lacks encryption.
    case unavailable
    case off
    /// On for the account, but this device has no account key yet.
    case locked
    case ready
}

public enum E2eeError: LocalizedError, Sendable, Equatable {
    case native(String)
    case wrongRecoveryCode
    case needsKey
    case keyChanged

    public var errorDescription: String? {
        switch self {
        case .native(let message): message
        case .wrongRecoveryCode: String(localized: "恢复码不正确", bundle: Bundle.module)
        case .needsKey: String(localized: "这台设备还没有端到端加密密钥，请先在「端到端加密」里批准或输入恢复码", bundle: Bundle.module)
        case .keyChanged: String(localized: "加密密钥刚被另一台设备更换，请稍后再试", bundle: Bundle.module)
        }
    }
}

/// Every crypto operation, done by the native library's single entry point
/// `dropdrawer_p2p_e2ee` (`crates/p2p-core/src/ffi/e2ee.rs`): keys and small
/// data are base64. Stateless, so file work can run off the main actor.
public enum E2eeCrypto {
    /// Chunk size new items use (`DEFAULT_CHUNK` in `e2ee.rs`).
    public static let chunkSize = 1024 * 1024

    struct Output: Decodable {
        var account_key: String?
        var recovery_code: String?
        var recovery_wrapped_key: String?
        var secret_key: String?
        var public_key: String?
        var sealed: String?
        var content_key: String?
        var wrapped_key: String?
        var key_id: String?
        var data: String?
        var stored_size: Int64?
        var fingerprint: String?
        var share_key_id: String?
        var share_key: String?
        var proof: String?
        var valid: Bool?
        var text: String?
    }

    private struct Envelope: Decodable {
        let ok: Bool
        let data: Output?
        let error: String?
    }

    static func call(_ request: [String: Any]) throws -> Output {
        let body = try JSONSerialization.data(withJSONObject: request)
        guard let json = String(data: body, encoding: .utf8) else { throw E2eeError.native("utf8") }
        let raw: Data = try json.withCString { cStr in
            guard let ptr = dropdrawer_p2p_e2ee(cStr) else { throw E2eeError.native("null") }
            defer { dropdrawer_p2p_free_string(ptr) }
            return Data(String(cString: ptr).utf8)
        }
        let env = try JSONDecoder().decode(Envelope.self, from: raw)
        guard env.ok, let out = env.data else { throw E2eeError.native(env.error ?? "e2ee failed") }
        return out
    }

    static func field(_ value: String?) throws -> String {
        guard let value else { throw E2eeError.native("missing field") }
        return value
    }

    public static func newDeviceKeys() throws -> E2eeKeys {
        let k = try call(["op": "device_keypair"])
        return E2eeKeys(secretKey: try field(k.secret_key), publicKey: try field(k.public_key))
    }

    /// A new account key, the recovery code to show once, and the recovery
    /// copy for the server.
    public static func newAccount(userId: String) throws -> (accountKey: String, recoveryCode: String, recoveryWrappedKey: String) {
        let a = try call(["op": "new_account", "user_id": userId])
        return (try field(a.account_key), try field(a.recovery_code), try field(a.recovery_wrapped_key))
    }

    public static func recover(userId: String, code: String, recoveryWrappedKey: String) throws -> String {
        do {
            return try field(call([
                "op": "recover", "user_id": userId, "recovery_code": code,
                "recovery_wrapped_key": recoveryWrappedKey,
            ]).account_key)
        } catch {
            throw E2eeError.wrongRecoveryCode
        }
    }

    public static func seal(publicKey: String, accountKey: String) throws -> String {
        try field(call(["op": "seal", "public_key": publicKey, "account_key": accountKey]).sealed)
    }

    public static func open(_ keys: E2eeKeys, sealed: String) throws -> String {
        try field(call(["op": "open", "secret_key": keys.secretKey, "sealed": sealed]).account_key)
    }

    /// Eight digits both devices show while one hands the key to the other.
    public static func fingerprint(publicKey: String) throws -> String {
        try field(call(["op": "fingerprint", "public_key": publicKey]).fingerprint)
    }

    /// A content key for a new item and its record (needs the account key),
    /// with a file's `name` sealed under it.
    public static func newContent(accountKey: String, keyEpoch: Int, plainSize: Int64, name: String? = nil)
        throws -> (contentKey: String, record: ItemEncryption)
    {
        let ck = try call(["op": "new_content_key", "account_key": accountKey])
        let contentKey = try field(ck.content_key)
        let record = ItemEncryption(
            chunkSize: chunkSize, keyEpoch: keyEpoch,
            wrappedKey: try field(ck.wrapped_key), keyId: try field(ck.key_id), plainSize: plainSize,
            sealedName: try name.map { try sealBytes(contentKey: contentKey, Data($0.utf8)) })
        return (contentKey, record)
    }

    public static func storedSize(plainSize: Int64) throws -> Int64 {
        guard let size = try call(["op": "encrypted_len", "plain_size": plainSize, "chunk_size": chunkSize]).stored_size
        else { throw E2eeError.native("missing field") }
        return size
    }

    public static func contentKey(accountKey: String, record: ItemEncryption) throws -> String {
        try field(call([
            "op": "unwrap_content_key", "account_key": accountKey,
            "key_id": record.keyId, "wrapped_key": record.wrappedKey,
        ]).content_key)
    }

    /// A new share link's key, derived from the account key and a fresh id,
    /// so any device with the account key rebuilds it (docs/E2EE.md §4.4).
    public static func newShareKey(accountKey: String) throws -> (keyId: String, key: String) {
        let k = try call(["op": "new_share_key", "account_key": accountKey])
        return (try field(k.share_key_id), try field(k.share_key))
    }

    public static func shareKey(accountKey: String, keyId: String) throws -> String {
        try field(call(["op": "share_key", "account_key": accountKey, "share_key_id": keyId]).share_key)
    }

    /// A content key wrapped for a share link, bound to its key id and the item.
    public static func wrapForShare(shareKey: String, keyId: String, itemId: String, contentKey: String) throws -> String {
        try field(call([
            "op": "wrap_for_share", "share_key": shareKey, "share_key_id": keyId,
            "item_id": itemId, "content_key": contentKey,
        ]).wrapped_key)
    }

    /// base64 `DDE1` ciphertext of `plain`.
    public static func sealBytes(contentKey: String, _ plain: Data) throws -> String {
        try field(call(["op": "encrypt_bytes", "content_key": contentKey, "data": plain.base64EncodedString()]).data)
    }

    public static func openBytes(contentKey: String, _ sealed: String) throws -> Data {
        let out = try field(call(["op": "decrypt_bytes", "content_key": contentKey, "data": sealed]).data)
        guard let data = Data(base64Encoded: out) else { throw E2eeError.native("base64") }
        return data
    }

    /// Encrypts a file into `output`, which must not exist.
    public static func sealFile(contentKey: String, input: URL, output: URL) throws {
        _ = try call([
            "op": "encrypt_file", "content_key": contentKey,
            "input": input.path, "output": output.path, "chunk_size": chunkSize,
        ])
    }

    public static func openFile(contentKey: String, input: URL, output: URL) throws {
        _ = try call(["op": "decrypt_file", "content_key": contentKey, "input": input.path, "output": output.path])
    }
}

/// Where this device keeps its keys, per server and account.
public protocol E2eeKeyStore: Sendable {
    func read(server: String, user: String) -> E2eeKeys?
    func readResult(server: String, user: String) throws -> E2eeKeys?
    func write(_ keys: E2eeKeys, server: String, user: String) throws
    func delete(server: String, user: String)
}

extension E2eeKeyStore {
    public func readResult(server: String, user: String) throws -> E2eeKeys? {
        read(server: server, user: user)
    }

    func account(server: String, user: String) -> String {
        let digest = "\(server.lowercased())\u{0}\(user)".utf8.reduce(into: UInt64(14_695_981_039_346_656_037)) {
            $0 = ($0 ^ UInt64($1)) &* 1_099_511_628_211
        }
        return "e2ee-\(String(digest, radix: 16))"
    }
}

/// Keychain, this device only, readable after first unlock. Never falls back
/// to UserDefaults: without a keychain the device can't hold the key.
public struct KeychainE2eeKeyStore: E2eeKeyStore {
    private static let lock = NSLock()
    let service: String

    public init(service: String = "com.dropdrawer.ios.e2ee") {
        self.service = service
    }

    private func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    public func read(server: String, user: String) -> E2eeKeys? {
        try? readResult(server: server, user: user)
    }

    public func readResult(server: String, user: String) throws -> E2eeKeys? {
        try Self.lock.withLock {
            try readLocked(server: server, user: user)
        }
    }

    private func readLocked(server: String, user: String) throws -> E2eeKeys? {
        var q = query(account(server: server, user: user))
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else {
            throw E2eeError.native("keychain read \(status)")
        }
        guard let data = item as? Data else { return nil }
        return try? JSONDecoder().decode(E2eeKeys.self, from: data)
    }

    public func write(_ keys: E2eeKeys, server: String, user: String) throws {
        try Self.lock.withLock {
            let encoded = try JSONEncoder().encode(keys)
            let q = query(account(server: server, user: user))
            let update: [String: Any] = [
                kSecValueData as String: encoded,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            ]
            // Update in place first so a transient failure never wipes an existing key.
            var status = SecItemUpdate(q as CFDictionary, update as CFDictionary)
            if status == errSecItemNotFound {
                var attrs = q
                attrs[kSecValueData as String] = encoded
                attrs[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
                status = SecItemAdd(attrs as CFDictionary, nil)
            }
            // Read it back: a key the device can't find later would be lost.
            guard status == errSecSuccess, (try? readLocked(server: server, user: user)) == keys else {
                throw E2eeError.native("keychain \(status)")
            }
        }
    }

    public func delete(server: String, user: String) {
        Self.lock.withLock {
            _ = SecItemDelete(query(account(server: server, user: user)) as CFDictionary)
        }
    }
}

/// For tests.
public final class MemoryE2eeKeyStore: E2eeKeyStore, @unchecked Sendable {
    private let lock = NSLock()
    private var keys: [String: E2eeKeys] = [:]

    public init() {}

    public func read(server: String, user: String) -> E2eeKeys? {
        lock.withLock { keys[account(server: server, user: user)] }
    }

    public func write(_ value: E2eeKeys, server: String, user: String) throws {
        lock.withLock { keys[account(server: server, user: user)] = value }
    }

    public func delete(server: String, user: String) {
        _ = lock.withLock { keys.removeValue(forKey: account(server: server, user: user)) }
    }
}

/// This device's encryption keys and the account's state.
public struct E2eeSession: Sendable, Equatable {
    var teamKeys: [String: TeamSecret] = [:]
    public var state = E2eeState() { didSet { stateKnown = true } }
    public private(set) var stateKnown = false
    public var keys: E2eeKeys?
    /// False against a server without `/api/e2ee`.
    public var serverSupports = true
    /// Keys made for a pairing sign-in, before the account is known.
    public var pairingKeys: E2eeKeys?

    public init() {}

    public var accountKey: String? { keys?.accountKey }

    func pullToken(itemId: String, challenge: String) throws -> String {
        guard challenge.hasPrefix("ak1:") else { return challenge }
        let team = challenge.hasPrefix("ak1:team:") ? String(challenge.components(separatedBy: ":")[2]) : nil
        let key = try spaceKey(team)
        guard let bytes = Data(base64Encoded: key) else { throw E2eeError.needsKey }
        let message = Data("dd-pull-v1:\(itemId):\(challenge)".utf8)
        let mac = HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: bytes))
        return Data(mac).base64EncodedString()
    }

    public var status: E2eeStatus {
        guard serverSupports else { return .unavailable }
        guard state.enabled else { return .off }
        return accountKey == nil ? .locked : .ready
    }

    /// Devices waiting for the account key, other than `thisDevice`.
    public func waitingDevices(except thisDevice: String?) -> [E2eeDeviceKey] {
        state.devices.filter { $0.waiting && $0.deviceId != thisDevice }
    }

    /// Wrapped content keys for a new link to `items` (the request's `e2ee`
    /// field), or nil when none is encrypted.
    public func shareKeys(for items: [DrawerItem]) throws -> [String: Any]? {
        let sealed = items.filter { $0.encryption != nil }
        guard !sealed.isEmpty else { return nil }
        guard let accountKey else { throw E2eeError.needsKey }
        let share = try E2eeCrypto.newShareKey(accountKey: accountKey)
        var wrapped: [String: String] = [:]
        for item in sealed {
            let ck = try E2eeCrypto.contentKey(accountKey: spaceKey(item.teamId, item.encryption?.keyEpoch), record: item.encryption!)
            wrapped[item.id] = try E2eeCrypto.wrapForShare(shareKey: share.key, keyId: share.keyId, itemId: item.id, contentKey: ck)
        }
        return ["key_id": share.keyId, "items": wrapped]
    }

    /// `base` (the link's address) with its passcode, and for a link to
    /// encrypted items the key in the `#k=` fragment, which browsers never
    /// send to the server. Without the account key, no fragment.
    public func shareAddress(_ base: String, link: ShareLinkInfo, passcode: String? = nil) -> String {
        var url = base
        if let passcode, !passcode.isEmpty,
           let encoded = passcode.addingPercentEncoding(withAllowedCharacters: .alphanumerics) {
            url += "?p=\(encoded)"
        }
        // After a rotation the old key id leads to a different key.
        guard let keyId = link.e2eeKeyId, (link.e2eeKeyEpoch ?? 1) == keys?.accountEpoch, let accountKey,
              let key = try? E2eeCrypto.shareKey(accountKey: accountKey, keyId: keyId),
              let raw = Data(base64Encoded: key) else { return url }
        let fragment = raw.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return url + "#k=" + fragment
    }

    /// `item` with its text, thumbnail and name decrypted when this device
    /// can. Otherwise still locked, an encrypted name shown as "encrypted
    /// file" rather than the server's placeholder.
    public func readable(_ item: DrawerItem) -> DrawerItem {
        guard let record = item.encryption, item.isLocked else { return item }
        let locked = item.sealedName == nil ? item : item.lockedAs(name: E2eeSession.lockedFileName)
        guard let accountKey = try? spaceKey(item.teamId, record.keyEpoch) else { return locked }
        do {
            let ck = try E2eeCrypto.contentKey(accountKey: accountKey, record: record)
            let text = try item.sealedText.map { String(decoding: try E2eeCrypto.openBytes(contentKey: ck, $0), as: UTF8.self) }
            let thumb = try item.sealedThumbnail.map { try E2eeCrypto.openBytes(contentKey: ck, $0).base64EncodedString() }
            let name = try item.sealedName.map { String(decoding: try E2eeCrypto.openBytes(contentKey: ck, $0), as: UTF8.self) }
            return item.opened(text: text, thumbnail: thumb, name: name)
        } catch {
            return locked
        }
    }

    public static var lockedFileName: String { String(localized: "加密文件", bundle: Bundle.module) }
}
