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
    /// `keyEpoch` is the epoch of the wrapped key: the server refuses a key
    /// from before a rotation.
    public func putE2eeDeviceKey(deviceId: String, publicKey: String, wrappedAccountKey: String?, keyEpoch: Int? = nil)
        async throws -> E2eeState
    {
        let id = deviceId.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? deviceId
        var body: [String: Any] = ["public_key": publicKey]
        if let wrappedAccountKey {
            body["wrapped_account_key"] = wrappedAccountKey
            if let keyEpoch { body["key_epoch"] = keyEpoch }
        }
        return try await e2eeCall("/api/e2ee/devices/\(id)", method: "PUT", body: body)
    }

    public struct WrappedItemKey: Decodable, Sendable {
        public let id: String
        public let keyId: String
        public let wrappedKey: String

        enum CodingKeys: String, CodingKey {
            case id, keyId = "key_id", wrappedKey = "wrapped_key"
        }
    }

    /// Every encrypted item's wrapped content key, to rotate the account key.
    public func e2eeItemKeys() async throws -> [WrappedItemKey] {
        let req = try makeRequest("/api/e2ee/items", method: "GET", jsonBody: nil)
        return try JSONDecoder().decode([WrappedItemKey].self, from: try await perform(req))
    }

    /// Replaces the account key in one step (docs/E2EE.md §3).
    public func rotateE2ee(
        expectedEpoch: Int, recoveryWrappedKey: String, rotationProof: String,
        devices: [String: String], items: [String: String]
    ) async throws -> E2eeState {
        try await e2eeCall("/api/e2ee/rotate", method: "POST", body: [
            "expected_epoch": expectedEpoch, "recovery_wrapped_key": recoveryWrappedKey,
            "rotation_proof": rotationProof, "devices": devices, "items": items,
        ])
    }
}
