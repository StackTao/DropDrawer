import Foundation

/// End-to-end encryption (docs/E2EE.md): turning it on, getting the account
/// key onto this device (from another device, while pairing or with the
/// recovery code), and encrypting what goes to the server.
extension DropDrawerStore {
    private func saveE2eeKeys(_ keys: E2eeKeys) throws {
        guard let userId = user?.id else { return }
        try e2eeKeyStore.write(keys, server: serverUrl, user: userId)
        if keys.accountKey == nil { e2ee.teamKeys.removeAll() }
        e2ee.keys = keys
    }

    /// Preloads this device's saved encryption keys from Keychain so items
    /// can be opened immediately before `/api/e2ee/state` returns.
    func loadCachedE2eeKeysIfNeeded() {
        guard e2ee.keys == nil, let userId = user?.id else { return }
        if let saved = try? e2eeKeyStore.readResult(server: serverUrl, user: userId) {
            e2ee.keys = saved
            openLockedItems()
        }
    }

    /// Registers `publicKey` (and optionally `wrappedAccountKey`), splitting
    /// into two steps when the server still holds a different public key for
    /// this device so the server does not reject the upload with `409 KeyChanged`.
    private func syncDeviceKey(
        api: APIClient,
        deviceId: String,
        serverDevice: E2eeDeviceKey?,
        publicKey: String,
        wrappedAccountKey: String?,
        keyEpoch: Int?
    ) async throws -> E2eeState {
        if wrappedAccountKey != nil, let serverDevice, serverDevice.publicKey != publicKey {
            _ = try await api.putE2eeDeviceKey(
                deviceId: deviceId, publicKey: publicKey, wrappedAccountKey: nil)
        }
        return try await api.putE2eeDeviceKey(
            deviceId: deviceId, publicKey: publicKey,
            wrappedAccountKey: wrappedAccountKey, keyEpoch: keyEpoch)
    }

    /// Loads the account's state and this device's keys, registers this
    /// device's public key while the account uses encryption, and picks up
    /// an account key another device handed over.
    ///
    /// Serialized so concurrent refreshes (launch, foreground resume, WebSocket
    /// events, settings view) cannot race on key generation or Keychain writes.
    public func refreshE2ee() async {
        if let existing = e2eeRefreshTask {
            e2eeRefreshNeedsAnotherPass = true
            await existing.value
            return
        }
        let task = Task { @MainActor in
            repeat {
                e2eeRefreshNeedsAnotherPass = false
                await runRefreshE2ee()
            } while e2eeRefreshNeedsAnotherPass && !Task.isCancelled
        }
        e2eeRefreshTask = task
        await task.value
        if e2eeRefreshTask == task {
            e2eeRefreshTask = nil
        }
    }

    private func runRefreshE2ee() async {
        guard let api, let userId = user?.id, let deviceId else { return }
        var state: E2eeState
        do {
            state = try await api.e2eeState()
        } catch APIError.httpStatus(404, _) {
            guard self.api === api else { return }
            // An older server without `/api/e2ee`.
            e2ee.serverSupports = false
            e2eeRefreshError = nil
            return
        } catch {
            guard self.api === api else { return }
            e2eeRefreshError = error.localizedDescription
            appendDiagnosticLog(String(localized: "端到端加密状态刷新失败", bundle: Bundle.module))
            return
        }
        guard self.api === api else { return }

        // Publish the server's state immediately so a later key-sync or
        // Keychain error never leaves the UI falsely claiming encryption is off.
        let wasEnabled = e2ee.state.enabled
        let previousEpoch = e2ee.state.keyEpoch
        e2ee.state = state
        e2eeRefreshError = nil

        do {
            let storedKeys = try e2eeKeyStore.readResult(server: serverUrl, user: userId)
            var keys = e2ee.keys ?? storedKeys
            // Keys made for a pairing sign-in become this account's keys; the
            // approving device handed over the current key.
            if let paired = e2ee.pairingKeys, keys?.accountKey == nil {
                keys = paired.accountEpoch == state.keyEpoch ? paired : paired.with(accountKey: nil)
            }
            e2ee.pairingKeys = nil
            var own = try keys ?? E2eeCrypto.newDeviceKeys()
            if state.enabled {
                own = try followRotation(state, keys: own, deviceId: deviceId)
                if own.accountKey != nil && own.accountEpoch > state.keyEpoch {
                    own = own.with(accountKey: nil)
                }
                let mine = state.devices.first { $0.deviceId == deviceId }
                if mine == nil || mine?.publicKey != own.publicKey {
                    let wrapped = try own.accountKey.map { try E2eeCrypto.seal(publicKey: own.publicKey, accountKey: $0) }
                    state = try await syncDeviceKey(
                        api: api, deviceId: deviceId, serverDevice: mine,
                        publicKey: own.publicKey, wrappedAccountKey: wrapped, keyEpoch: own.accountEpoch)
                } else if own.accountKey == nil, let wrapped = mine?.wrappedAccountKey {
                    if let opened = try? E2eeCrypto.open(own, sealed: wrapped) {
                        own = own.with(accountKey: opened, epoch: state.keyEpoch)
                    } else {
                        // Server holds a wrapped key that does not open with this
                        // device's secret key: rotate our device key pair so
                        // another device can approve it cleanly.
                        own = try E2eeCrypto.newDeviceKeys()
                        state = try await api.putE2eeDeviceKey(
                            deviceId: deviceId, publicKey: own.publicKey, wrappedAccountKey: nil)
                    }
                } else if let accountKey = own.accountKey, mine?.wrappedAccountKey == nil,
                          own.accountEpoch == state.keyEpoch {
                    let wrapped = try E2eeCrypto.seal(publicKey: own.publicKey, accountKey: accountKey)
                    state = try await api.putE2eeDeviceKey(
                        deviceId: deviceId, publicKey: own.publicKey,
                        wrappedAccountKey: wrapped, keyEpoch: own.accountEpoch)
                }
            }
            guard self.api === api else { return }
            let rotated = wasEnabled && previousEpoch != state.keyEpoch
            let unlocked = e2ee.accountKey == nil && own.accountKey != nil
            if storedKeys != own {
                try saveE2eeKeys(own)
            } else {
                e2ee.keys = own
            }
            e2ee.state = state
            if unlocked { await syncTeamKeys() }
            openLockedItems()
            // Rotation re-wrapped every item's content key: fetch the new records.
            if rotated { await reloadE2eeItems() }
        } catch {
            guard self.api === api else { return }
            e2eeRefreshError = error.localizedDescription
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
        let previousKeys = e2ee.keys ?? (try? e2eeKeyStore.readResult(server: serverUrl, user: userId))
        let keys = try previousKeys ?? E2eeCrypto.newDeviceKeys()
        let account = try E2eeCrypto.newAccount(userId: userId)
        // Keep the key before the server knows encryption is on, so a crash in
        // between can't leave the account with a key no device has.
        try saveE2eeKeys(keys.with(accountKey: account.accountKey, epoch: 1))
        do {
            e2ee.state = try await api.enableE2ee(
                deviceId: deviceId,
                publicKey: keys.publicKey,
                wrappedAccountKey: try E2eeCrypto.seal(publicKey: keys.publicKey, accountKey: account.accountKey),
                recoveryWrappedKey: account.recoveryWrappedKey
            )
            e2eeRefreshError = nil
            return account.recoveryCode
        } catch let error as APIError {
            // If the server explicitly rejected the enable request (e.g. 409
            // already enabled), discard the unused account key so it cannot
            // poison future refreshes or item decryption.
            if case .httpStatus(let code, _) = error, (400..<500).contains(code) {
                if let previousKeys {
                    try? saveE2eeKeys(previousKeys)
                } else {
                    e2eeKeyStore.delete(server: serverUrl, user: userId)
                    e2ee.keys = nil
                }
                if code == 409 {
                    await refreshE2ee()
                }
            }
            throw error
        }
    }

    /// Gets the account key from the recovery code. Throws
    /// ``E2eeError/wrongRecoveryCode`` on a wrong code.
    public func recoverE2ee(code: String) async throws {
        guard let api, let userId = user?.id, let deviceId else { throw E2eeError.needsKey }
        if e2ee.state.recoveryWrappedKey == nil {
            await refreshE2ee()
        }
        guard let recovery = e2ee.state.recoveryWrappedKey else { throw E2eeError.needsKey }
        let keys = try e2ee.keys ?? E2eeCrypto.newDeviceKeys()
        let accountKey = try E2eeCrypto.recover(userId: userId, code: code, recoveryWrappedKey: recovery)
        let epoch = e2ee.state.keyEpoch
        let mine = e2ee.state.devices.first { $0.deviceId == deviceId }
        e2ee.state = try await syncDeviceKey(
            api: api, deviceId: deviceId, serverDevice: mine,
            publicKey: keys.publicKey,
            wrappedAccountKey: try E2eeCrypto.seal(publicKey: keys.publicKey, accountKey: accountKey),
            keyEpoch: epoch)
        try saveE2eeKeys(keys.with(accountKey: accountKey, epoch: epoch))
        await syncTeamKeys()
        e2eeRefreshError = nil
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
    func sealNewItem(plainSize: Int64, text: String?, thumbnail: String?, teamId: String?, name: String? = nil)
        throws -> (size: Int64, text: String?, thumbnail: String?, record: ItemEncryption?)
    {
        let team = teams.first { $0.id == teamId }
        if teamId != nil && (team == nil || team?.rotationPending == true) { throw E2eeError.keyChanged }
        if team?.keyEpoch == 0 || (teamId == nil && !e2ee.state.enabled && (e2ee.stateKnown || !e2ee.serverSupports)) {
            return (plainSize, text, thumbnail, nil)
        }
        guard e2ee.status == .ready else { throw E2eeError.needsKey }
        let accountKey = try e2ee.spaceKey(teamId, team?.keyEpoch)
        let content = try E2eeCrypto.newContent(
            accountKey: accountKey, keyEpoch: team?.keyEpoch ?? e2ee.keys?.accountEpoch ?? e2ee.state.keyEpoch, plainSize: plainSize, name: name)
        let sealedText = try text.map { try E2eeCrypto.sealBytes(contentKey: content.contentKey, Data($0.utf8)) }
        let sealedThumb = try thumbnail.flatMap { Data(base64Encoded: $0) }
            .map { try E2eeCrypto.sealBytes(contentKey: content.contentKey, $0) }
        return (try E2eeCrypto.storedSize(plainSize: plainSize), sealedText, sealedThumb, content.record)
    }

    /// For an encrypted item, an encrypted copy of `file` to upload (the
    /// caller deletes it); plain items upload `file` itself.
    func uploadCopy(itemId: String, file: URL) async throws -> URL {
        guard let item = items.first(where: { $0.id == itemId }) else { throw E2eeError.needsKey }
        guard let record = item.encryption else { return file }
        let teamId = item.teamId
        let accountKey = try e2ee.spaceKey(teamId, record.keyEpoch)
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
    func openDownload(_ record: ItemEncryption, teamId: String?, sealed: URL, dest: URL) async throws {
        let accountKey = try e2ee.spaceKey(teamId, record.keyEpoch)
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
        e2eeRefreshTask?.cancel()
        e2eeRefreshTask = nil
        e2eeRefreshNeedsAnotherPass = false
        e2eeRefreshError = nil
        if let userId = user?.id { e2eeKeyStore.delete(server: serverUrl, user: userId) }
        e2ee = E2eeSession()
    }
}
