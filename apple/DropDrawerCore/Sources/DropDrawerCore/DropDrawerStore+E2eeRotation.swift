import Foundation

/// Replacing the account key, following another device's replacement, and
/// what depends on the key's epoch (docs/E2EE.md §3, §4.2).
extension DropDrawerStore {
    /// After another device rotated the account key, takes the new key only
    /// when the rotation's proof shows it came from a holder of the key this
    /// device has, so the server can't slip in a key of its own. A device left
    /// out keeps its key pair and waits for approval. A key it can't check (a
    /// bad proof, or more than one rotation missed) is never used: a fresh key
    /// pair makes the server drop that copy, and the device waits for
    /// approval (with the safety code) or the recovery code.
    func followRotation(_ state: E2eeState, keys: E2eeKeys, deviceId: String) throws -> E2eeKeys {
        guard let old = keys.accountKey, keys.accountEpoch < state.keyEpoch else { return keys }
        guard let mine = state.devices.first(where: { $0.deviceId == deviceId }),
              let sealed = mine.wrappedAccountKey, mine.publicKey == keys.publicKey
        else { return keys.with(accountKey: nil) }
        if let proof = state.rotationProof, state.keyEpoch == keys.accountEpoch + 1,
           let next = try? E2eeCrypto.open(keys, sealed: sealed),
           E2eeCrypto.rotationIsGenuine(accountKey: old, newAccountKey: next, epoch: state.keyEpoch, proof: proof) {
            return keys.with(accountKey: next, epoch: state.keyEpoch)
        }
        appendDiagnosticLog(String(localized: "拒绝了一个无法验证的新加密密钥", bundle: Bundle.module))
        return try E2eeCrypto.newDeviceKeys()
    }

    /// Replaces the account key: `removing` devices lose it, every other
    /// device holding it gets the new one, every item's content key is
    /// wrapped again (contents stay as they are). Returns the new recovery
    /// code to show once; the old one stops working.
    public func rotateE2ee(removing: Set<String>) async throws -> String {
        guard let api, let userId = user?.id, let deviceId, let keys = e2ee.keys, let oldKey = keys.accountKey
        else { throw E2eeError.needsKey }
        var attempt = 0
        while true {
            let state = try await api.e2eeState()
            guard state.keyEpoch == keys.accountEpoch else { throw E2eeError.keyChanged }
            let next = try E2eeCrypto.newAccount(userId: userId)
            let epoch = state.keyEpoch + 1
            var devices: [String: String] = [:]
            for device in state.devices where !device.waiting && !removing.contains(device.deviceId) {
                devices[device.deviceId] = try E2eeCrypto.seal(publicKey: device.publicKey, accountKey: next.accountKey)
            }
            devices[deviceId] = try E2eeCrypto.seal(publicKey: keys.publicKey, accountKey: next.accountKey)
            var items: [String: String] = [:]
            for key in try await api.e2eeItemKeys() {
                items[key.id] = try E2eeCrypto.rewrap(
                    accountKey: oldKey, newAccountKey: next.accountKey, keyId: key.keyId, wrappedKey: key.wrappedKey)
            }
            do {
                let rotated = try await api.rotateE2ee(
                    expectedEpoch: state.keyEpoch, recoveryWrappedKey: next.recoveryWrappedKey,
                    rotationProof: try E2eeCrypto.rotationProof(accountKey: oldKey, newAccountKey: next.accountKey, epoch: epoch),
                    devices: devices, items: items)
                // Kept only once the server switched; until then the old key
                // is the right one.
                try e2eeKeyStore.write(keys.with(accountKey: next.accountKey, epoch: epoch), server: serverUrl, user: userId)
                e2ee.keys = keys.with(accountKey: next.accountKey, epoch: epoch)
                e2ee.state = rotated
                await reloadCurrentItems()
                return next.recoveryCode
            } catch APIError.httpStatus(409, _) where attempt < 2 {
                // An item was added or removed meanwhile: start over.
                attempt += 1
            }
        }
    }

    /// Refresh the visible drawer after a key rotation or a team reconnect.
    func reloadCurrentItems(resumeUploads: Bool = false) async {
        guard let api else { return }
        let space = teamId
        guard let list = try? await api.listItems(deviceId: deviceId, teamId: space), self.api === api, space == teamId
        else { return }
        items = list.filter { $0.isForDevice(deviceId) }.map(e2ee.readable)
        if resumeUploads {
            reRegisterLocalFilesForP2P()
            resumePendingCloudUploads()
        }
    }

    /// The name to show for `link`. A name the server made from an encrypted
    /// file starts with a placeholder, so the local item's opened name is used.
    public func shareLinkName(_ link: ShareLinkInfo) -> String {
        guard !link.titled, link.e2eeKeyId != nil else { return link.itemName }
        let item = items.first { $0.id == link.itemId }
        let sealed = if let record = item?.encryption {
            record.sealedName != nil
        } else {
            link.itemName == DrawerItem.sealedFileName
                || (link.itemCount > 1 && link.itemName.hasPrefix(DrawerItem.sealedFileName + " "))
        }
        guard sealed else { return link.itemName }
        let name = item.flatMap { $0.isLocked ? nil : $0.name } ?? E2eeSession.lockedFileName
        guard link.itemCount > 1 else { return name }
        return String(localized: "\(name) 等 \(link.itemCount) 项", bundle: Bundle.module)
    }

    /// Clipboard text from another device: encrypted while the account uses
    /// encryption, opened with the account key; nil when it can't be.
    func receivedClipboardText(_ payload: [String: Any]) -> String? {
        guard let text = payload["text"] as? String else { return nil }
        guard payload["sealed"] as? Bool == true else { return text }
        guard let accountKey = e2ee.accountKey else { return nil }
        return E2eeCrypto.clipboardOpen(accountKey: accountKey, data: text)
    }
}
