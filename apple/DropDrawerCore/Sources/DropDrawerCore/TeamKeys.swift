import Foundation

public struct TeamKeyDevice: Decodable, Sendable, Identifiable {
    public let id, username, name, publicKey: String
    public let approved: Bool
    let sealed: String?

    enum CodingKeys: String, CodingKey {
        case id = "device_id", publicKey = "public_key", username, name, approved, sealed
    }

    public var fingerprint: String? { try? E2eeCrypto.fingerprint(publicKey: publicKey) }
}

public struct TeamKeyState: Decodable, Sendable {
    struct Item: Decodable, Sendable {
        let id, key_id, wrapped_key: String
    }
    let epoch: Int
    let pending: Bool
    let proof, backup_id, backup: String?
    let items: [Item]
    public let devices: [TeamKeyDevice]
}

struct TeamSecret: Equatable, Sendable {
    let key: String
    let epoch: Int
}

extension E2eeSession {
    public func hasTeamKey(_ team: TeamInfo) -> Bool {
        accountKey != nil && teamKeys[team.id]?.epoch == team.keyEpoch
    }

    func spaceKey(_ team: String?, _ epoch: Int? = nil) throws -> String {
        guard let accountKey else { throw E2eeError.needsKey }
        guard let team else { return accountKey }
        guard let secret = teamKeys[team], epoch == nil || epoch == secret.epoch else { throw E2eeError.needsKey }
        return secret.key
    }

    mutating func acceptTeamKey(_ id: String, device: String, state: TeamKeyState) throws {
        guard let keys, let accountKey, state.epoch > 0 else { return }
        let prior = teamKeys[id]
        if let prior, prior.epoch > state.epoch { return }
        let mine = state.devices.first { $0.id == device && $0.publicKey == keys.publicKey }
        let next: String
        if let sealed = mine?.sealed {
            next = try E2eeCrypto.open(keys, sealed: sealed)
        } else if mine != nil, let backup = state.backup, let backupId = state.backup_id {
            next = try E2eeCrypto.contentKey(accountKey: accountKey, record: ItemEncryption(
                chunkSize: 1048576, keyEpoch: keys.accountEpoch, wrappedKey: backup, keyId: backupId, plainSize: 0))
        } else {
            teamKeys[id] = nil
            return
        }
        if let prior {
            let valid = prior.epoch == state.epoch ? prior.key == next :
                prior.epoch + 1 == state.epoch && E2eeCrypto.rotationIsGenuine(
                    accountKey: prior.key, newAccountKey: next, epoch: state.epoch, proof: state.proof ?? "")
            guard valid else { throw E2eeError.keyChanged }
        }
        teamKeys[id] = TeamSecret(key: next, epoch: state.epoch)
    }

    func teamChange(_ id: String, device: String, state: TeamKeyState, approve: TeamKeyDevice? = nil) throws -> [String: Any] {
        guard let accountKey, state.devices.contains(where: { $0.id == device && $0.publicKey == keys?.publicKey })
        else { throw E2eeError.needsKey }
        var change: [String: Any] = ["expected_epoch": state.epoch]
        let targets: [TeamKeyDevice]
        let key: String
        if let approve {
            guard !state.pending, state.epoch > 0 else { throw E2eeError.keyChanged }
            key = try spaceKey(id, state.epoch)
            targets = [approve]
        } else {
            guard state.pending || state.epoch == 0 else { throw E2eeError.keyChanged }
            let fresh = try E2eeCrypto.newContent(accountKey: accountKey, keyEpoch: self.state.keyEpoch, plainSize: 0)
            key = fresh.contentKey
            change["backup_id"] = fresh.record.keyId
            change["backup"] = fresh.record.wrappedKey
            targets = state.devices.filter { $0.approved || $0.id == device }
            if state.pending {
                let old = try spaceKey(id, state.epoch)
                change["proof"] = try E2eeCrypto.rotationProof(accountKey: old, newAccountKey: key, epoch: state.epoch + 1)
                var items: [String: String] = [:]
                for item in state.items {
                    items[item.id] = try E2eeCrypto.rewrap(accountKey: old, newAccountKey: key,
                        keyId: item.key_id, wrappedKey: item.wrapped_key)
                }
                change["items"] = items
            }
        }
        var grants: [String: [String: String]] = [:]
        for d in targets {
            grants[d.id] = ["public_key": d.publicKey, "sealed": try E2eeCrypto.seal(publicKey: d.publicKey, accountKey: key)]
        }
        change["devices"] = grants
        return change
    }
}
