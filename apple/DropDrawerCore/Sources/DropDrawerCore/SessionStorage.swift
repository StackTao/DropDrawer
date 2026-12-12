import Foundation
import Security

/// Persists session credentials in Keychain and preferences in UserDefaults
/// (optionally backed by an App Group suite so a Share Extension can read them).
public final class SessionStorage: @unchecked Sendable {
    public static let defaultAppGroupId = "group.com.dropdrawer.shared"

    /// Resolves the active App Group ID for this build. Signed/sideloaded builds
    /// often rewrite the App Group entitlement (e.g. `group.<bundleId>`), so we
    /// inspect `embedded.mobileprovision` and bundle-derived candidates first.
    public static var appGroupId: String {
        resolvedAppGroupContainer()?.id ?? defaultAppGroupId
    }

    public static func resolvedAppGroupContainer() -> (id: String, url: URL)? {
        allAppGroupContainers().first
    }

    /// Every candidate App Group this build can open, in preference order.
    /// The Share Extension picks its group on its own; when a re-signing tool
    /// gives the app and the extension different group lists, the two may
    /// settle on different groups, so the share queue is read from all of them.
    public static func allAppGroupContainers() -> [(id: String, url: URL)] {
        let profile = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision")
            .flatMap { try? Data(contentsOf: $0) }
        let candidates = candidateAppGroupIds(
            provisioningProfile: profile,
            bundleIdentifier: Bundle.main.bundleIdentifier
        )
        let fm = FileManager.default
        var result: [(id: String, url: URL)] = []
        for id in candidates {
            guard let url = fm.containerURL(forSecurityApplicationGroupIdentifier: id),
                  !result.contains(where: { $0.url.standardizedFileURL == url.standardizedFileURL })
            else { continue }
            result.append((id, url))
        }
        return result
    }

    /// Ordered candidate App Group IDs from provisioning entitlements and bundle ID.
    public static func candidateAppGroupIds(
        provisioningProfile: Data?,
        bundleIdentifier: String?
    ) -> [String] {
        var result: [String] = []
        func appendUnique(_ id: String) {
            let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.contains("*"), !result.contains(trimmed) else { return }
            result.append(trimmed)
        }

        if let profile = provisioningProfile {
            let plist: Data
            if let start = profile.range(of: Data("<plist".utf8)),
               let end = profile.range(of: Data("</plist>".utf8), in: start.upperBound..<profile.endIndex)
            {
                plist = profile.subdata(in: start.lowerBound..<end.upperBound)
            } else {
                plist = profile
            }
            if let contents = (try? PropertyListSerialization.propertyList(
                from: plist, options: [], format: nil
            )) as? [String: Any],
               let entitlements = contents["Entitlements"] as? [String: Any],
               let groups = entitlements["com.apple.security.application-groups"] as? [String]
            {
                for group in groups {
                    appendUnique(group)
                }
            }
        }

        appendUnique(defaultAppGroupId)
        if let bundleId = bundleIdentifier, !bundleId.isEmpty {
            let hostId: String
            if let dot = bundleId.lastIndex(of: "."),
               bundleId[bundleId.index(after: dot)...].lowercased().contains("extension")
            {
                hostId = String(bundleId[..<dot])
            } else {
                hostId = bundleId
            }
            appendUnique("group.\(hostId)")
            appendUnique("group.\(hostId).shared")
        }
        return result
    }

    private let defaults: UserDefaults
    private let keychainService: String

    private enum Keys {
        static let clipboardSync = "dd.clipboard_sync"
        static let serverUrl = "dd.server_url"
        static let customP2pRelayUrl = "dd.custom_p2p_relay_url"
        static let userId = "dd.user_id"
        static let username = "dd.username"
        static let deviceId = "dd.device_id"
        static let dropPolicy = "dd.drop_policy"
        static let autoCloudThresholdMb = "dd.auto_cloud_threshold_mb"
        static let defaultTtlHours = "dd.default_ttl_hours"
        static let localFilePaths = "dd.local_file_paths"
        static let pendingCloudUploads = "dd.pending_cloud_uploads"
        static let dismissedAnnouncement = "dd.dismissed_announcement"
        static let tokenAccount = "auth_jwt_token"
        static let unsignedSimTokenFallback = "dd.unsigned_sim_token"
    }

    public init(
        suiteName: String? = nil,
        keychainService: String = "com.dropdrawer.ios.session"
    ) {
        if let suiteName, let suite = UserDefaults(suiteName: suiteName) {
            self.defaults = suite
            Self.migrateStandardDefaultsIfNeeded(into: suite)
        } else {
            self.defaults = .standard
        }
        self.keychainService = keychainService
    }

    /// Preserves existing login/settings when migrating from `.standard` to an App Group suite.
    private static func migrateStandardDefaultsIfNeeded(into suite: UserDefaults) {
        let standard = UserDefaults.standard
        guard suite.string(forKey: Keys.userId) == nil,
              standard.string(forKey: Keys.userId) != nil
        else { return }
        let keysToMigrate = [
            Keys.serverUrl,
            Keys.customP2pRelayUrl,
            Keys.userId,
            Keys.username,
            Keys.deviceId,
            Keys.dropPolicy,
            Keys.autoCloudThresholdMb,
            Keys.defaultTtlHours,
            Keys.localFilePaths,
            Keys.pendingCloudUploads,
            Keys.unsignedSimTokenFallback,
        ]
        for key in keysToMigrate {
            if let value = standard.object(forKey: key), suite.object(forKey: key) == nil {
                suite.set(value, forKey: key)
            }
        }
    }

    public static let defaultServerUrl = "https://drop.stacktao.cn"

    /// True for any address other than the default service (trailing slashes ignored).
    public static func isCustomServer(_ url: String) -> Bool {
        func trim(_ s: String) -> String {
            var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            while t.hasSuffix("/") { t.removeLast() }
            return t
        }
        return !trim(url).isEmpty && trim(url) != trim(defaultServerUrl)
    }

    public var serverUrl: String {
        get { defaults.string(forKey: Keys.serverUrl) ?? Self.defaultServerUrl }
        set { defaults.set(newValue, forKey: Keys.serverUrl) }
    }

    public var customP2pRelayUrl: String? {
        get { defaults.string(forKey: Keys.customP2pRelayUrl) }
        set { defaults.set(newValue, forKey: Keys.customP2pRelayUrl) }
    }

    public var user: UserProfile? {
        get {
            guard let id = defaults.string(forKey: Keys.userId),
                  let username = defaults.string(forKey: Keys.username)
            else { return nil }
            return UserProfile(id: id, username: username)
        }
        set {
            if let newValue {
                defaults.set(newValue.id, forKey: Keys.userId)
                defaults.set(newValue.username, forKey: Keys.username)
            } else {
                defaults.removeObject(forKey: Keys.userId)
                defaults.removeObject(forKey: Keys.username)
            }
        }
    }

    public var deviceId: String? {
        get { defaults.string(forKey: Keys.deviceId) }
        set {
            if let newValue {
                defaults.set(newValue, forKey: Keys.deviceId)
            } else {
                defaults.removeObject(forKey: Keys.deviceId)
            }
        }
    }

    /// Id of the server announcement the user closed most recently.
    public var dismissedAnnouncementId: String? {
        get { defaults.string(forKey: Keys.dismissedAnnouncement) }
        set { defaults.set(newValue, forKey: Keys.dismissedAnnouncement) }
    }

    /// Writes text copied on the account's other devices to this clipboard.
    public var clipboardSync: Bool {
        get { defaults.bool(forKey: Keys.clipboardSync) }
        set { defaults.set(newValue, forKey: Keys.clipboardSync) }
    }

    public var dropPolicy: DropPolicy {
        get {
            DropPolicy(rawValue: defaults.string(forKey: Keys.dropPolicy) ?? "") ?? .smart
        }
        set { defaults.set(newValue.rawValue, forKey: Keys.dropPolicy) }
    }

    public var autoCloudThresholdMb: Int {
        get {
            let v = defaults.integer(forKey: Keys.autoCloudThresholdMb)
            return v > 0 ? v : 20
        }
        set { defaults.set(newValue, forKey: Keys.autoCloudThresholdMb) }
    }

    public var defaultTtlHours: Int {
        get { defaults.integer(forKey: Keys.defaultTtlHours) }
        set { defaults.set(newValue, forKey: Keys.defaultTtlHours) }
    }

    public var localFilePaths: [String: String] {
        get { defaults.dictionary(forKey: Keys.localFilePaths) as? [String: String] ?? [:] }
        set { defaults.set(newValue, forKey: Keys.localFilePaths) }
    }

    public var pendingCloudUploads: [String: String] {
        get { defaults.dictionary(forKey: Keys.pendingCloudUploads) as? [String: String] ?? [:] }
        set {
            if newValue.isEmpty {
                defaults.removeObject(forKey: Keys.pendingCloudUploads)
            } else {
                defaults.set(newValue, forKey: Keys.pendingCloudUploads)
            }
        }
    }

    public var token: String? {
        get { readKeychain(account: Keys.tokenAccount) }
        set {
            if let newValue, !newValue.isEmpty {
                saveKeychain(value: newValue, account: Keys.tokenAccount)
            } else {
                deleteKeychain(account: Keys.tokenAccount)
            }
        }
    }

    public func clearSession() {
        token = nil
        user = nil
        deviceId = nil
        localFilePaths = [:]
        pendingCloudUploads = [:]
    }

    private func saveKeychain(value: String, account: String) {
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        var attrs = query
        attrs[kSecValueData as String] = data
        attrs[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(attrs as CFDictionary, nil)
        if status == errSecSuccess {
            defaults.removeObject(forKey: Keys.unsignedSimTokenFallback)
        }
        #if targetEnvironment(simulator) || os(macOS)
        if status == errSecMissingEntitlement {
            // Unsigned iOS Simulator / macOS unit-test builds lack keychain entitlements (-34018).
            defaults.set(value, forKey: Keys.unsignedSimTokenFallback)
        }
        #endif
    }

    private func readKeychain(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecSuccess, let data = item as? Data {
            return String(data: data, encoding: .utf8)
        }
        #if targetEnvironment(simulator) || os(macOS)
        if status == errSecMissingEntitlement || status == errSecItemNotFound {
            return defaults.string(forKey: Keys.unsignedSimTokenFallback)
        }
        #endif
        return nil
    }

    private func deleteKeychain(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        defaults.removeObject(forKey: Keys.unsignedSimTokenFallback)
    }
}
