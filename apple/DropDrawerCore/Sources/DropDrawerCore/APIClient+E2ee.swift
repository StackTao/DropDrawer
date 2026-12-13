import Foundation

/// `/api/e2ee/*` (docs/E2EE.md §4.2). Bodies carry public keys and wrapped
/// keys only.
extension APIClient {
    private func e2eeCall(_ path: String, method: String = "GET", body: [String: Any]? = nil) async throws -> E2eeState {
        let req = try makeRequest(path, method: method, jsonBody: body)
        return try JSONDecoder().decode(E2eeState.self, from: try await perform(req))
    }

    public func e2eeState() async throws -> E2eeState {
        try await e2eeCall("/api/e2ee/state")
    }

    public func enableE2ee(deviceId: String, publicKey: String, wrappedAccountKey: String, recoveryWrappedKey: String) async throws -> E2eeState {
        try await e2eeCall("/api/e2ee/enable", method: "POST", body: [
            "device_id": deviceId, "public_key": publicKey,
            "wrapped_account_key": wrappedAccountKey, "recovery_wrapped_key": recoveryWrappedKey,
        ])
    }

    /// Registers `deviceId`'s public key, and with `wrappedAccountKey` its
    /// copy of the account key.
    public func putE2eeDeviceKey(deviceId: String, publicKey: String, wrappedAccountKey: String?) async throws -> E2eeState {
        let id = deviceId.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? deviceId
        var body: [String: Any] = ["public_key": publicKey]
        if let wrappedAccountKey { body["wrapped_account_key"] = wrappedAccountKey }
        return try await e2eeCall("/api/e2ee/devices/\(id)", method: "PUT", body: body)
    }
}
