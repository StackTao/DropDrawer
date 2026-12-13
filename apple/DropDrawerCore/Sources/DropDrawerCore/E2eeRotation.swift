import Foundation

/// Account key rotation and clipboard texts (docs/E2EE.md §4.2, §4.5), done by
/// the native library like the rest of ``E2eeCrypto``.
extension E2eeCrypto {
    /// `wrappedKey` (an item's content key under `accountKey`) wrapped by
    /// `newAccountKey` instead; the content stays as it is.
    public static func rewrap(accountKey: String, newAccountKey: String, keyId: String, wrappedKey: String) throws -> String {
        try field(call([
            "op": "rewrap_content_key", "account_key": accountKey, "new_account_key": newAccountKey,
            "key_id": keyId, "wrapped_key": wrappedKey,
        ]).wrapped_key)
    }

    /// Proof, made with the current account key, of a rotation to
    /// `newAccountKey` at `epoch`.
    public static func rotationProof(accountKey: String, newAccountKey: String, epoch: Int) throws -> String {
        try field(call([
            "op": "rotation_proof", "account_key": accountKey, "new_account_key": newAccountKey, "key_epoch": epoch,
        ]).proof)
    }

    /// Whether `proof` shows `newAccountKey` came from a holder of `accountKey`.
    public static func rotationIsGenuine(accountKey: String, newAccountKey: String, epoch: Int, proof: String) -> Bool {
        let out = try? call([
            "op": "verify_rotation", "account_key": accountKey, "new_account_key": newAccountKey,
            "key_epoch": epoch, "proof": proof,
        ])
        return out?.valid == true
    }

    /// Clipboard text for the account's other devices.
    public static func clipboardSeal(accountKey: String, text: String) throws -> String {
        try field(call(["op": "clipboard_seal", "account_key": accountKey, "text": text]).data)
    }

    /// Clipboard text from another device, or nil when it can't be opened.
    public static func clipboardOpen(accountKey: String, data: String) -> String? {
        (try? call(["op": "clipboard_open", "account_key": accountKey, "data": data]))?.text
    }
}
