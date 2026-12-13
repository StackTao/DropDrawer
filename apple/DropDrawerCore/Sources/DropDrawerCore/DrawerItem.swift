import Foundation

public struct DrawerItem: Codable, Sendable, Equatable, Identifiable, Hashable {
    public let id: String
    public let userId: String
    public let ownerDeviceId: String
    public var ownerDeviceName: String?
    public var ownerOnline: Bool
    public var ownerIrohNodeId: String?
    public var ownerIrohRelayUrl: String?
    public var ownerDirectAddrs: [String]
    public let kind: String // "file" | "text"
    /// For an encrypted name, a placeholder until it's opened (``sealedName``).
    public private(set) var name: String
    /// Plaintext size: an encrypted item's ciphertext size is ``storedSize``.
    public let size: Int64
    /// Bytes stored on the server.
    public let storedSize: Int64
    public let mimeType: String?
    public let blake3Hash: String?
    public private(set) var textContent: String?
    public private(set) var thumbnailBase64: String?
    public let transferMode: String // "p2p_only" | "cloud_cached" | "hybrid"
    public let storageBackendId: String?
    public let storageBackendName: String?
    public let cloudReady: Bool
    public let expiresAt: Date?
    public let createdAt: Date
    /// Devices this item was sent to; empty means every device.
    public let targetDeviceIds: [String]
    /// The team drawer holding it; nil for the account's own drawer.
    public let teamId: String?
    /// For team items, the member who put it there.
    public let addedBy: String?
    /// Set for an end-to-end encrypted item (docs/E2EE.md).
    public let encryption: ItemEncryption?
    /// An encrypted item's text and thumbnail as stored: `DDE1` base64.
    public private(set) var sealedText: String?
    public private(set) var sealedThumbnail: String?
    /// An encrypted file name as stored: `DDE1` base64.
    public private(set) var sealedName: String?

    enum CodingKeys: String, CodingKey {
        case id
        case teamId = "team_id"
        case addedBy = "added_by"
        case targetDeviceIds = "target_device_ids"
        case userId = "user_id"
        case ownerDeviceId = "owner_device_id"
        case ownerDeviceName = "owner_device_name"
        case ownerOnline = "owner_online"
        case ownerIrohNodeId = "owner_iroh_node_id"
        case ownerIrohRelayUrl = "owner_iroh_relay_url"
        case ownerDirectAddrs = "owner_direct_addrs"
        case kind
        case name
        case size
        case mimeType = "mime_type"
        case blake3Hash = "blake3_hash"
        case textContent = "text_content"
        case thumbnailBase64 = "thumbnail_base64"
        case transferMode = "transfer_mode"
        case storageBackendId = "storage_backend_id"
        case storageBackendName = "storage_backend_name"
        case cloudReady = "cloud_ready"
        case expiresAt = "expires_at"
        case createdAt = "created_at"
        case encryption
    }

    public init(
        id: String,
        userId: String,
        ownerDeviceId: String,
        ownerDeviceName: String? = nil,
        ownerOnline: Bool = false,
        ownerIrohNodeId: String? = nil,
        ownerIrohRelayUrl: String? = nil,
        ownerDirectAddrs: [String] = [],
        kind: String = "file",
        name: String,
        size: Int64 = 0,
        mimeType: String? = nil,
        blake3Hash: String? = nil,
        textContent: String? = nil,
        thumbnailBase64: String? = nil,
        transferMode: String = "p2p_only",
        storageBackendId: String? = nil,
        storageBackendName: String? = nil,
        cloudReady: Bool = false,
        expiresAt: Date? = nil,
        createdAt: Date = Date(),
        targetDeviceIds: [String] = [],
        teamId: String? = nil,
        addedBy: String? = nil,
        encryption: ItemEncryption? = nil,
        storedSize: Int64? = nil
    ) {
        self.encryption = encryption
        self.storedSize = storedSize ?? size
        self.sealedText = nil
        self.sealedThumbnail = nil
        self.targetDeviceIds = targetDeviceIds
        self.teamId = teamId
        self.addedBy = addedBy
        self.id = id
        self.userId = userId
        self.ownerDeviceId = ownerDeviceId
        self.ownerDeviceName = ownerDeviceName
        self.ownerOnline = ownerOnline
        self.ownerIrohNodeId = ownerIrohNodeId
        self.ownerIrohRelayUrl = ownerIrohRelayUrl
        self.ownerDirectAddrs = ownerDirectAddrs
        self.kind = kind
        self.name = name
        self.size = size
        self.mimeType = mimeType
        self.blake3Hash = blake3Hash
        self.textContent = textContent
        self.thumbnailBase64 = thumbnailBase64
        self.transferMode = transferMode
        self.storageBackendId = storageBackendId
        self.storageBackendName = storageBackendName
        self.cloudReady = cloudReady
        self.expiresAt = expiresAt
        self.createdAt = createdAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        userId = try c.decode(String.self, forKey: .userId)
        ownerDeviceId = try c.decode(String.self, forKey: .ownerDeviceId)
        ownerDeviceName = try c.decodeIfPresent(String.self, forKey: .ownerDeviceName)
        ownerOnline = try c.decodeIfPresent(Bool.self, forKey: .ownerOnline) ?? false
        ownerIrohNodeId = try c.decodeIfPresent(String.self, forKey: .ownerIrohNodeId)
        ownerIrohRelayUrl = try c.decodeIfPresent(String.self, forKey: .ownerIrohRelayUrl)
        ownerDirectAddrs = try c.decodeIfPresent([String].self, forKey: .ownerDirectAddrs) ?? []
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "file"
        name = try c.decode(String.self, forKey: .name)
        let encryption = try? c.decodeIfPresent(ItemEncryption.self, forKey: .encryption)
        self.encryption = encryption
        storedSize = try c.decodeIfPresent(Int64.self, forKey: .size) ?? 0
        size = encryption?.plainSize ?? storedSize
        mimeType = try c.decodeIfPresent(String.self, forKey: .mimeType)
        blake3Hash = try c.decodeIfPresent(String.self, forKey: .blake3Hash)
        let text = try c.decodeIfPresent(String.self, forKey: .textContent)
        let thumb = try c.decodeIfPresent(String.self, forKey: .thumbnailBase64)
        // Ciphertext never shows as text or as an image.
        textContent = encryption == nil ? text : nil
        thumbnailBase64 = encryption == nil ? thumb : nil
        sealedText = encryption == nil ? nil : text
        sealedThumbnail = encryption == nil ? nil : thumb
        sealedName = encryption?.sealedName
        transferMode = try c.decodeIfPresent(String.self, forKey: .transferMode) ?? "p2p_only"
        storageBackendId = try c.decodeIfPresent(String.self, forKey: .storageBackendId)
        storageBackendName = try c.decodeIfPresent(String.self, forKey: .storageBackendName)
        cloudReady = try c.decodeIfPresent(Bool.self, forKey: .cloudReady) ?? false
        expiresAt = DateParsing.parse(try c.decodeIfPresent(String.self, forKey: .expiresAt))
        createdAt = DateParsing.parse(try c.decodeIfPresent(String.self, forKey: .createdAt)) ?? Date()
        targetDeviceIds = try c.decodeIfPresent([String].self, forKey: .targetDeviceIds) ?? []
        teamId = try c.decodeIfPresent(String.self, forKey: .teamId)
        addedBy = try c.decodeIfPresent(String.self, forKey: .addedBy)
    }

    /// Whether `deviceId` should show it: every device when untargeted,
    /// otherwise the sender and the chosen devices.
    public func isForDevice(_ deviceId: String?) -> Bool {
        guard let deviceId, !targetDeviceIds.isEmpty else { return true }
        return deviceId == ownerDeviceId || targetDeviceIds.contains(deviceId)
    }

    public var isText: Bool { kind == "text" }

    /// The stored name of a file whose real name is encrypted
    /// (`protocol::SEALED_FILE_NAME`).
    public static let sealedFileName = "encrypted"

    /// Encrypted and not opened on this device: no text, thumbnail or name to show.
    public var isLocked: Bool {
        encryption != nil && (sealedText != nil || sealedThumbnail != nil || sealedName != nil)
    }

    /// A copy with the decrypted text, thumbnail and name.
    public func opened(text: String?, thumbnail: String?, name: String? = nil) -> DrawerItem {
        var copy = self
        copy.textContent = text
        copy.thumbnailBase64 = thumbnail
        if let name { copy.name = name }
        copy.sealedText = nil
        copy.sealedThumbnail = nil
        copy.sealedName = nil
        return copy
    }

    /// Still locked, shown under `name` instead of the stored placeholder.
    public func lockedAs(name: String) -> DrawerItem {
        var copy = self
        copy.name = name
        return copy
    }

    public var isImage: Bool {
        guard kind == "file" else { return false }
        if let mime = mimeType?.lowercased(), mime.hasPrefix("image/") { return true }
        let ext = (name as NSString).pathExtension.lowercased()
        return ["png", "jpg", "jpeg", "webp", "heic", "gif"].contains(ext)
    }

    public var isVideo: Bool {
        guard kind == "file" else { return false }
        if let mime = mimeType?.lowercased(), mime.hasPrefix("video/") { return true }
        let ext = (name as NSString).pathExtension.lowercased()
        return ["mp4", "mov", "m4v", "mkv", "webm"].contains(ext)
    }

    public var canSaveToPhotos: Bool { isImage || isVideo }

    public var canP2P: Bool {
        transferMode != "cloud_cached"
            && ownerOnline
            && (ownerIrohNodeId?.isEmpty == false)
    }

    public var cleanOwnerDeviceName: String? {
        guard let raw = ownerDeviceName?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty
        else { return nil }
        if raw.lowercased().hasSuffix(".local") {
            return String(raw.dropLast(6)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return raw
    }
}
