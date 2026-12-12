import Foundation

/// A one-time 6-digit code that leads to a share link.
public struct PickupCode: Decodable, Equatable, Sendable {
    public let code: String
    public let expiresIn: Int

    enum CodingKeys: String, CodingKey {
        case code = "pickup_code"
        case expiresIn = "expires_in"
    }

    public init(code: String, expiresIn: Int) {
        self.code = code
        self.expiresIn = expiresIn
    }

    public var spacedCode: String {
        code.count == 6 ? "\(code.prefix(3)) \(code.suffix(3))" : code
    }

    /// Digits only, when there are exactly six of them.
    public static func normalized(_ typed: String) -> String? {
        let digits = typed.filter { $0.isASCII && $0.isNumber }
        return digits.count == 6 ? digits : nil
    }
}

extension APIClient {
    public func createPickupCode(shareCode: String) async throws -> PickupCode {
        let escaped = shareCode.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? shareCode
        let req = try makeRequest("/api/shares/\(escaped)/pickup-code", method: "POST")
        return try JSONDecoder().decode(PickupCode.self, from: try await perform(req))
    }

    /// The share path behind a code; `nil` when unknown, expired or used.
    public func redeemPickupCode(_ code: String) async throws -> String? {
        let req = try makeRequest("/api/pickup", method: "POST", jsonBody: ["code": code])
        do {
            let data = try await perform(req)
            let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            return (object?["share_path"] as? String).flatMap { $0.hasPrefix("/s/") ? $0 : nil }
        } catch APIError.httpStatus(404, _) {
            return nil
        } catch APIError.httpStatus(429, _) {
            throw PairingError.tooManyAttempts
        }
    }
}

extension DropDrawerStore {
    public func createPickupCode(shareCode: String) async throws -> PickupCode {
        guard let api else { throw PairingError.notFound }
        return try await api.createPickupCode(shareCode: shareCode)
    }

    /// The share page a typed pickup code opens.
    public func pickupURL(for typed: String) async throws -> URL {
        guard let api, let code = PickupCode.normalized(typed),
              let path = try await api.redeemPickupCode(code),
              let url = URL(string: buildFullShareURL(path))
        else {
            throw APIError.message(String(localized: "取件码不存在、已过期或已被使用", bundle: Bundle.module))
        }
        return url
    }

    /// Where recipients without the app type a pickup code.
    public var pickupPageURL: String { buildFullShareURL("/p") }
}
