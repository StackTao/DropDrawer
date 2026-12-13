import Foundation

/// A sign-in request opened by a new device, shown as a QR code and a 6-digit
/// code until a signed-in device approves it.
public struct PairStart: Decodable, Equatable, Sendable {
    public let id: String
    public let pollKey: String
    public let approveKey: String
    public let code: String
    public let expiresIn: Int

    enum CodingKeys: String, CodingKey {
        case id, code
        case pollKey = "poll_key"
        case approveKey = "approve_key"
        case expiresIn = "expires_in"
    }

    public init(id: String, pollKey: String, approveKey: String, code: String, expiresIn: Int) {
        self.id = id
        self.pollKey = pollKey
        self.approveKey = approveKey
        self.code = code
        self.expiresIn = expiresIn
    }

    /// What the QR code holds; the server too, so the scanner knows where to approve.
    public func link(server: String) -> String {
        var parts = URLComponents()
        parts.scheme = "dropdrawer"
        parts.host = "pair"
        parts.queryItems = [
            URLQueryItem(name: "server", value: PairTarget.normalized(server)),
            URLQueryItem(name: "id", value: id),
            URLQueryItem(name: "s", value: approveKey),
        ]
        // URLComponents leaves `+` and `/` alone in queries; encode them so the
        // key survives every scanner and decoder.
        parts.percentEncodedQuery = parts.percentEncodedQuery?
            .replacingOccurrences(of: "+", with: "%2B")
            .replacingOccurrences(of: "/", with: "%2F")
        return parts.string ?? ""
    }

    public var spacedCode: String {
        code.count == 6 ? "\(code.prefix(3)) \(code.suffix(3))" : code
    }
}

/// The device asking to sign in, shown before approving it.
public struct PairInfo: Decodable, Equatable, Sendable {
    public let deviceName: String
    public let platform: String
    public let expiresIn: Int
    /// The new device's encryption public key, if it sent one.
    public let e2eePublicKey: String?

    enum CodingKeys: String, CodingKey {
        case platform
        case deviceName = "device_name"
        case expiresIn = "expires_in"
        case e2eePublicKey = "e2ee_public_key"
    }
}

/// A finished pairing sign-in: the session, and the encryption account key
/// sealed to this device when the approver handed it over.
public struct PairedSession: Sendable {
    public let auth: AuthResult
    public let e2eeSealedKey: String?
    public let keyEpoch: Int
}

/// Which request to approve: from a scanned link or a typed code.
public struct PairTarget: Equatable, Sendable {
    public let body: [String: String]
    /// Server named in a scanned link.
    public let server: String?

    public init?(code: String) {
        let digits = code.filter(\.isASCII).filter(\.isNumber)
        guard digits.count == 6 else { return nil }
        body = ["code": digits]
        server = nil
    }

    public init?(link: URL) {
        guard link.scheme?.lowercased() == "dropdrawer", link.host?.lowercased() == "pair",
              let items = URLComponents(url: link, resolvingAgainstBaseURL: false)?.queryItems
        else { return nil }
        func value(_ name: String) -> String? {
            items.first { $0.name == name }?.value.flatMap { $0.isEmpty ? nil : $0 }
        }
        guard let id = value("id"), let key = value("s") else { return nil }
        body = ["id": id, "approve_key": key]
        server = value("server").map(Self.normalized)
    }

    public func matches(server other: String) -> Bool {
        guard let server else { return true }
        return server.lowercased() == Self.normalized(other).lowercased()
    }

    static func normalized(_ server: String) -> String {
        server.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/+$", with: "", options: .regularExpression)
    }
}

public enum PairingError: LocalizedError, Sendable {
    /// Unknown, expired or already used.
    case notFound
    case tooManyAttempts

    public var errorDescription: String? {
        switch self {
        case .notFound: String(localized: "配对码不存在或已过期", bundle: Bundle.module)
        case .tooManyAttempts: String(localized: "尝试次数过多，请稍后再试", bundle: Bundle.module)
        }
    }
}

extension APIClient {
    private func pairingCall(_ path: String, _ body: [String: Any], authenticated: Bool) async throws -> Data {
        var req = try makeRequest(path, method: "POST", jsonBody: body, authenticated: authenticated)
        req.timeoutInterval = 10
        do {
            return try await perform(req)
        } catch APIError.httpStatus(let code, _) where code == 404 || code == 410 {
            throw PairingError.notFound
        } catch APIError.httpStatus(429, _) {
            throw PairingError.tooManyAttempts
        }
    }

    public func startPairing(deviceName: String, platform: String, e2eePublicKey: String? = nil) async throws -> PairStart {
        var body = ["device_name": deviceName, "platform": platform]
        if let e2eePublicKey { body["e2ee_public_key"] = e2eePublicKey }
        let data = try await pairingCall("/api/auth/pair/start", body, authenticated: false)
        return try JSONDecoder().decode(PairStart.self, from: data)
    }

    /// `nil` while waiting; throws ``PairingError/notFound`` once the request is gone.
    public func pollPairing(_ start: PairStart) async throws -> PairedSession? {
        let data = try await pairingCall(
            "/api/auth/pair/poll", ["id": start.id, "poll_key": start.pollKey], authenticated: false)
        let trimmed = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty || trimmed == "null" { return nil }
        let result = try JSONDecoder().decode(AuthResult.self, from: data)
        struct Sealed: Decodable {
            let e2ee_sealed_key: String?
            let e2ee_key_epoch: Int?
        }
        token = result.token
        let sealed = try JSONDecoder().decode(Sealed.self, from: data)
        return PairedSession(auth: result, e2eeSealedKey: sealed.e2ee_sealed_key, keyEpoch: sealed.e2ee_key_epoch ?? 1)
    }

    public func inspectPairing(_ target: PairTarget) async throws -> PairInfo {
        let data = try await pairingCall("/api/auth/pair/inspect", target.body, authenticated: true)
        return try JSONDecoder().decode(PairInfo.self, from: data)
    }

    public func approvePairing(_ target: PairTarget, e2eeSealedKey: String? = nil, keyEpoch: Int? = nil) async throws {
        var body: [String: Any] = target.body
        if let e2eeSealedKey {
            body["e2ee_sealed_key"] = e2eeSealedKey
            body["e2ee_key_epoch"] = keyEpoch ?? 1
        }
        _ = try await pairingCall("/api/auth/pair/approve", body, authenticated: true)
    }
}

extension DropDrawerStore {
    /// Opens a sign-in request this device shows as a QR code.
    public func startPairingSignIn(server: String) async throws -> PairStart {
        let cleaned = PairTarget.normalized(server)
        serverUrl = cleaned
        storage.serverUrl = cleaned
        let (name, platform) = currentDeviceNameAndPlatform()
        // A key pair the approving device can hand the encryption key to.
        e2ee.pairingKeys = try? E2eeCrypto.newDeviceKeys()
        return try await APIClient(baseUrl: cleaned).startPairing(
            deviceName: name, platform: platform, e2eePublicKey: e2ee.pairingKeys?.publicKey)
    }

    /// Checks once whether another device approved `start`; signs in if so.
    public func pollPairingSignIn(_ start: PairStart) async throws -> Bool {
        let client = APIClient(baseUrl: serverUrl)
        guard let paired = try await client.pollPairing(start), !isLoggedIn else { return false }
        if let keys = e2ee.pairingKeys, let sealed = paired.e2eeSealedKey,
           let accountKey = try? E2eeCrypto.open(keys, sealed: sealed) {
            e2ee.pairingKeys = keys.with(accountKey: accountKey, epoch: paired.keyEpoch)
        }
        applyAuth(client: client, auth: paired.auth)
        await finishSignInSetup()
        return true
    }

    /// A `dropdrawer://pair` link opened from the camera.
    /// `dropdrawer://server?url=…` from a self-hosted server's admin dashboard
    /// fills in the sign-in server; a signed-in account is never switched.
    public func receiveServerLink(_ url: URL) {
        guard let server = PairTarget.server(fromServerLink: url) else { return }
        if isLoggedIn {
            showToast(String(localized: "已经登录了。要换服务器，请先退出登录再扫码。", bundle: Bundle.module))
        } else {
            serverUrl = server
            serverLinkRevision += 1
        }
    }

    public func receivePairLink(_ url: URL) {
        guard let target = PairTarget(link: url) else { return }
        if !isLoggedIn {
            showToast(String(localized: "请先登录，再扫描新设备的登录二维码", bundle: Bundle.module))
        } else if !target.matches(server: serverUrl) {
            showToast(String(localized: "这个二维码属于另一台服务器，无法在这里批准", bundle: Bundle.module))
        } else {
            pendingPairing = target
        }
    }

    public func inspectPairing(_ target: PairTarget) async throws -> PairInfo {
        guard let api else { throw PairingError.notFound }
        return try await api.inspectPairing(target)
    }

    /// Approves a sign-in; hands over the encryption key when the new device
    /// sent a public key and this device has the key.
    public func approvePairing(_ target: PairTarget, e2eePublicKey: String? = nil) async throws {
        guard let api else { throw PairingError.notFound }
        try await api.approvePairing(target, e2eeSealedKey: pairingSealedKey(for: e2eePublicKey), keyEpoch: e2ee.keys?.accountEpoch)
        showToast(String(localized: "已允许新设备登录", bundle: Bundle.module))
    }
}

extension PairTarget {
    /// The http(s) origin in a `dropdrawer://server?url=…` link, or nil.
    public static func server(fromServerLink url: URL) -> String? {
        guard url.scheme?.lowercased() == "dropdrawer", url.host?.lowercased() == "server",
              let value = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                  .queryItems?.first(where: { $0.name == "url" })?.value,
              let server = URLComponents(string: value),
              let scheme = server.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = server.host, !host.isEmpty
        else { return nil }
        var origin = URLComponents()
        origin.scheme = scheme
        origin.host = host
        origin.port = server.port
        return origin.string
    }
}
