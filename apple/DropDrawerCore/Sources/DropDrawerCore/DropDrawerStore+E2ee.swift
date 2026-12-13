import Foundation

/// End-to-end encryption (docs/E2EE.md): turning it on, getting the account
/// key onto this device (from another device, while pairing or with the
/// recovery code), and encrypting what goes to the server.
extension DropDrawerStore {
    private func saveE2eeKeys(_ keys: E2eeKeys) throws {
        guard let userId = user?.id else { return }
        try e2eeKeyStore.write(keys, server: serverUrl, user: userId)
        e2ee.keys = keys
    }

    /// Loads the account's state and this device's keys, registers this
    /// device's public key while the account uses encryption, and picks up
    /// an account key another device handed over.
    public func refreshE2ee() async {
        guard let api, let userId = user?.id, let deviceId else { return }
        do {
            var state = try await api.e2eeState()
            guard self.api === api else { return }
            var keys = e2ee.keys ?? e2eeKeyStore.read(server: serverUrl, user: userId)
            // Keys made for a pairing sign-in become this account's keys; the
            // approving device handed over the current key.
            if let paired = e2ee.pairingKeys, keys?.accountKey == nil {
                keys = paired.accountEpoch == state.keyEpoch ? paired : paired.with(accountKey: nil)
            }
            e2ee.pairingKeys = nil
            var own = try keys ?? E2eeCrypto.newDeviceKeys()
            if state.enabled {
                own = try followRotation(state, keys: own, deviceId: deviceId)
                let mine = state.devices.first { $0.deviceId == deviceId }
                if mine == nil || mine?.publicKey != own.publicKey {
                    let wrapped = try own.accountKey.map { try E2eeCrypto.seal(publicKey: own.publicKey, accountKey: $0) }
                    state = try await api.putE2eeDeviceKey(
                        deviceId: deviceId, publicKey: own.publicKey, wrappedAccountKey: wrapped, keyEpoch: own.accountEpoch)
                } else if own.accountKey == nil, let wrapped = mine?.wrappedAccountKey {
                    own = own.with(accountKey: try E2eeCrypto.open(own, sealed: wrapped), epoch: state.keyEpoch)
                }
            }
            guard self.api === api else { return }
            let rotated = e2ee.state.enabled && e2ee.state.keyEpoch != state.keyEpoch
            try saveE2eeKeys(own)
            e2ee.state = state
            openLockedItems()
            // Rotation re-wrapped every item's content key: fetch the new records.
            if rotated { await reloadE2eeItems() }
        } catch APIError.httpStatus(404, _) {
            // An older server without `/api/e2ee`.
            e2ee.serverSupports = false
        } catch {
            appendDiagnosticLog(String(localized: "端到端加密状态刷新失败", bundle: Bundle.module))
        }
    }

    func openLockedItems() {
        guard e2ee.accountKey != nil, items.contains(where: \.isLocked) else { return }
        items = items.map(e2ee.readable)
    }

    /// Turns encryption on for the account. Returns the recovery code to show
    /// once; the server never sees it.
    public func enableE2ee() async throws -> String {
        guard let api, let userId = user?.id, let deviceId else { throw E2eeError.needsKey }
        let keys = try e2ee.keys ?? E2eeCrypto.newDeviceKeys()
        let account = try E2eeCrypto.newAccount(userId: userId)
        // Keep the key before the server knows encryption is on, so a crash in
        // between can't leave the account with a key no device has.
        try saveE2eeKeys(keys.with(accountKey: account.accountKey, epoch: 1))
        e2ee.state = try await api.enableE2ee(
            deviceId: deviceId,
            publicKey: keys.publicKey,
            wrappedAccountKey: try E2eeCrypto.seal(publicKey: keys.publicKey, accountKey: account.accountKey),
            recoveryWrappedKey: account.recoveryWrappedKey
        )
        return account.recoveryCode
    }

    /// Gets the account key from the recovery code. Throws
    /// ``E2eeError/wrongRecoveryCode`` on a wrong code.
    public func recoverE2ee(code: String) async throws {
        guard let api, let userId = user?.id, let deviceId, let recovery = e2ee.state.recoveryWrappedKey
        else { throw E2eeError.needsKey }
        let keys = try e2ee.keys ?? E2eeCrypto.newDeviceKeys()
        let accountKey = try E2eeCrypto.recover(userId: userId, code: code, recoveryWrappedKey: recovery)
        let epoch = e2ee.state.keyEpoch
        e2ee.state = try await api.putE2eeDeviceKey(
            deviceId: deviceId, publicKey: keys.publicKey,
            wrappedAccountKey: try E2eeCrypto.seal(publicKey: keys.publicKey, accountKey: accountKey), keyEpoch: epoch)
        try saveE2eeKeys(keys.with(accountKey: accountKey, epoch: epoch))
        openLockedItems()
    }

    /// Hands the account key to a device waiting for it.
    public func approveE2eeDevice(_ device: E2eeDeviceKey) async throws {
        guard let api, let accountKey = e2ee.accountKey else { throw E2eeError.needsKey }
        e2ee.state = try await api.putE2eeDeviceKey(
            deviceId: device.deviceId, publicKey: device.publicKey,
            wrappedAccountKey: try E2eeCrypto.seal(publicKey: device.publicKey, accountKey: accountKey),
            keyEpoch: e2ee.keys?.accountEpoch)
    }

    /// What a new item sends: as is, or encrypted with its record. `size` is
    /// what the server stores; `text` and `thumbnail` are ciphertext when
    /// encrypted.
    /// A file's `name` is encrypted too.
    func sealNewItem(plainSize: Int64, text: String?, thumbnail: String?, forTeam: Bool, name: String? = nil)
        throws -> (size: Int64, text: String?, thumbnail: String?, record: ItemEncryption?)
    {
        if forTeam || (!e2ee.state.enabled && (e2ee.stateKnown || !e2ee.serverSupports)) {
            return (plainSize, text, thumbnail, nil)
        }
        guard e2ee.status == .ready, let accountKey = e2ee.accountKey else { throw E2eeError.needsKey }
        let content = try E2eeCrypto.newContent(
            accountKey: accountKey, keyEpoch: e2ee.keys?.accountEpoch ?? e2ee.state.keyEpoch, plainSize: plainSize, name: name)
        let sealedText = try text.map { try E2eeCrypto.sealBytes(contentKey: content.contentKey, Data($0.utf8)) }
        let sealedThumb = try thumbnail.flatMap { Data(base64Encoded: $0) }
            .map { try E2eeCrypto.sealBytes(contentKey: content.contentKey, $0) }
        return (try E2eeCrypto.storedSize(plainSize: plainSize), sealedText, sealedThumb, content.record)
    }

    /// For an encrypted item, an encrypted copy of `file` to upload (the
    /// caller deletes it); plain items upload `file` itself.
    func uploadCopy(itemId: String, file: URL) async throws -> URL {
        guard let record = items.first(where: { $0.id == itemId })?.encryption else { return file }
        guard let accountKey = e2ee.accountKey else { throw E2eeError.needsKey }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("e2ee_uploads", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let out = dir.appendingPathComponent("\(itemId).dde1")
        try? FileManager.default.removeItem(at: out)
        let ck = try E2eeCrypto.contentKey(accountKey: accountKey, record: record)
        try await Task.detached(priority: .userInitiated) {
            try E2eeCrypto.sealFile(contentKey: ck, input: file, output: out)
        }.value
        return out
    }

    /// Where an encrypted download lands before it is decrypted: beside the
    /// destination, hidden.
    func sealedDownloadURL(for dest: URL, itemId: String) -> URL {
        dest.deletingLastPathComponent().appendingPathComponent(".\(dest.lastPathComponent).\(itemId).dde1")
    }

    /// Decrypts a downloaded copy into `dest`: through a temporary file in the
    /// same folder, moved into place, so a failure never leaves a half file
    /// or touches what was there.
    func openDownload(_ record: ItemEncryption, sealed: URL, dest: URL) async throws {
        guard let accountKey = e2ee.accountKey else { throw E2eeError.needsKey }
        let ck = try E2eeCrypto.contentKey(accountKey: accountKey, record: record)
        let tmp = dest.deletingLastPathComponent().appendingPathComponent(".\(dest.lastPathComponent).dropdrawer-open")
        try? FileManager.default.removeItem(at: tmp)
        try await Task.detached(priority: .userInitiated) {
            try E2eeCrypto.openFile(contentKey: ck, input: sealed, output: tmp)
        }.value
        if FileManager.default.fileExists(atPath: dest.path) {
            _ = try FileManager.default.replaceItemAt(dest, withItemAt: tmp)
        } else {
            try FileManager.default.moveItem(at: tmp, to: dest)
        }
    }

    /// The account key sealed to a pairing device, when this device can.
    func pairingSealedKey(for publicKey: String?) -> String? {
        guard let publicKey, let accountKey = e2ee.accountKey else { return nil }
        return try? E2eeCrypto.seal(publicKey: publicKey, accountKey: accountKey)
    }

    /// Fingerprint of a pairing device's key, to compare with its screen.
    public func pairingFingerprint(_ publicKey: String?) -> String? {
        guard let publicKey, e2ee.accountKey != nil else { return nil }
        return try? E2eeCrypto.fingerprint(publicKey: publicKey)
    }

    /// This device's pairing key fingerprint, while it waits for approval.
    public var ownPairingFingerprint: String? {
        e2ee.pairingKeys.flatMap { try? E2eeCrypto.fingerprint(publicKey: $0.publicKey) }
    }

    public func fingerprint(of device: E2eeDeviceKey) -> String? {
        try? E2eeCrypto.fingerprint(publicKey: device.publicKey)
    }

    /// Forgets this device's keys for the account being signed out.
    func forgetE2eeKeys() {
        if let userId = user?.id { e2eeKeyStore.delete(server: serverUrl, user: userId) }
        e2ee = E2eeSession()
    }
}
