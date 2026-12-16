import Foundation
import CryptoKit
import ImageIO
import Combine
import SwiftUI
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
import UserNotifications
#endif

/// One transfer's changing counters are observed only by its progress views.
@MainActor
public final class TransferProgressState: ObservableObject {
    @Published public internal(set) var progress: TransferProgress

    init(_ progress: TransferProgress) {
        self.progress = progress
    }
}

@MainActor
public final class DropDrawerStore: ObservableObject {
    // MARK: - Published state

    @Published public var serverUrl: String
    /// Bumped when a scanned server QR code changes `serverUrl`.
    @Published public internal(set) var serverLinkRevision = 0
    @Published var deviceRelayUrl: String?
    public var customP2pRelayUrl: String? {
        if let account = clientConfig?.accountP2pRelayUrl { return Self.validatedP2pRelayUrl(account) }
        return deviceRelayUrl
    }

    public static func validatedP2pRelayUrl(_ raw: String?) -> String? {
        guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              let url = URLComponents(string: value),
              url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil,
              (1...65535).contains(url.port ?? 443),
              url.path.isEmpty || url.path == "/",
              url.query == nil, url.fragment == nil
        else { return nil }
        return value
    }

    public var preferredP2pRelayUrl: String? {
        customP2pRelayUrl ?? Self.validatedP2pRelayUrl(clientConfig?.p2pRelayUrl)
    }

    /// Version accepted in this session, so the banner hides before the next config refresh.
    @Published var acceptedTermsVersion: String?

    /// New terms this account has not accepted yet; `nil` when up to date.
    public var termsToAccept: TermsInfo? {
        guard let cfg = clientConfig, cfg.termsOutdated, let terms = cfg.terms,
              terms.version != acceptedTermsVersion else { return nil }
        return terms
    }

    func markTermsAccepted(_ version: String) {
        acceptedTermsVersion = version
    }

    public func acceptCurrentTerms() async {
        guard let terms = termsToAccept, let api else { return }
        do {
            try await api.acceptTerms(version: terms.version)
            markTermsAccepted(terms.version)
        } catch {
            showToast(error.localizedDescription)
        }
    }

    public func setCustomP2pRelayUrl(_ raw: String) async {
        let value = Self.validatedP2pRelayUrl(raw)
        guard value != nil || raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if let api {
            do {
                let updated = try await api.saveAccountRelay(value ?? "")
                guard self.api === api else { return }
                if let updated {
                    clientConfig = updated
                    return
                }
            } catch {
                guard self.api === api else { return }
                showToast(error.localizedDescription)
                return
            }
        }
        storage.customP2pRelayUrl = value
        deviceRelayUrl = value
    }
    @Published public var user: UserProfile?
    @Published public var accountInfo: AccountInfo?
    @Published public var deviceId: String?
    @Published public var devices: [DeviceInfo] = []
    @Published public var items: [DrawerItem] = []
    /// The account's teams, and the team drawer on screen (nil: own drawer).
    /// Like send targets, the choice lasts only for this run.
    @Published public internal(set) var teams: [TeamInfo] = []
    @Published public internal(set) var teamId: String?
    /// An opened `dropdrawer://team` link waiting for the user to confirm.
    @Published public var pendingTeamInvite: TeamInviteLink?
    @Published public var pendingDrops: [PendingDrop] = []
    @Published public var shareLinks: [ShareLinkInfo] = []
    @Published public var storageBackends: [StorageBackendSummary] = []
    var storageRevision = 0

    @Published public var wsConnected: Bool = false
    @Published public var p2pReady: Bool = false
    @Published public var localNodeInfo: LocalNodeInfo?

    @Published public internal(set) var activeTransfers: [String: TransferProgressState] = [:]
    @Published public internal(set) var outgoingTransfers: [String: TransferProgressState] = [:]
    @Published public var localFilePaths: [String: String] = [:]

    @Published public var dropPolicy: DropPolicy
    @Published public internal(set) var clipboardSync: Bool
    /// Where received clipboard text goes; tests replace it.
    var clipboardWriter: @MainActor (String) -> Void = DropDrawerStore.writeSystemClipboard
    @Published public var autoCloudThresholdMb: Int
    @Published public var defaultTtlHours: Int

    @Published public var toastMessage: String?
    @Published public internal(set) var diagnosticLogs: [String] = []
    @Published public var authLoading: Bool = false
    @Published public var authError: String?

    public var isLoggedIn: Bool { user != nil && api?.token != nil }

    // MARK: - Server policy (admin console switches & announcement)

    /// Effective switches for this account; `nil` until loaded or on older servers.
    @Published public var clientConfig: ClientConfig?
    @Published public var dismissedAnnouncementId: String?

    public var browserShareEnabled: Bool { clientConfig?.features.browserShareEnabled ?? false }
    public var canCreateShares: Bool { clientConfig?.features.shareCreateEnabled ?? true }
    public var canUploadToCloud: Bool { clientConfig?.features.cloudUploadEnabled ?? true }
    public var shareRequiresPasscode: Bool { clientConfig?.features.shareRequiresPasscode ?? false }
    public var maxShareExpiresHours: Int? { clientConfig?.features.maxShareExpiresHours }
    public var maxShareDownloads: Int? { clientConfig?.features.maxShareDownloads }

    /// Whether a storage backend kind may be added (admin console storage policy).
    public func isStorageKindAllowed(_ kind: String) -> Bool {
        !(clientConfig?.features.disabledStorageKinds.contains(kind) ?? false)
    }

    /// Announcement to show, unless the user already closed this revision.
    public var activeAnnouncement: ClientAnnouncement? {
        guard let a = clientConfig?.announcement, a.id != dismissedAnnouncementId else { return nil }
        return a
    }

    public func dismissAnnouncement() {
        guard let a = clientConfig?.announcement else { return }
        dismissedAnnouncementId = a.id
        storage.dismissedAnnouncementId = a.id
    }

    public func refreshClientConfig(registerPush: Bool = true) async {
        guard let api else { return }
        do {
            let config = try await api.fetchClientConfig(deviceId: deviceId)
            guard self.api === api else { return }
            clientConfig = config
            if registerPush { await syncPushRegistration() }
        } catch APIError.httpStatus(401, _) {
            handleSessionRevoked(by: api)
        } catch {
            // Offline or transient: keep the last known switches.
        }
    }

    /// The server rejected this session (forced sign-out, password reset or a
    /// disabled account): return to the login screen with an explanation.
    func handleSessionRevoked(by client: APIClient) {
        guard api === client, isLoggedIn else { return }
        logout()
        authError = String(localized: "登录状态已失效（可能被管理员强制下线或账号已停用），请重新登录", bundle: Bundle.module)
    }

    public var maxItemTtlHours: Int? { clientConfig?.features.maxItemTtlHours }

    // MARK: - Push notifications

    /// This device's APNs token (hex), reported by the app delegate.
    @Published public internal(set) var pushToken: String?
    var pushSandbox = false
    /// "<device id>|<token>" last accepted by the server, to avoid re-sending it.
    var registeredPushKey: String?
    var pushRequest: Task<Void, Never>?
    var pushRequestSequence = 0

    /// The app should ask for notification permission and register with APNs:
    /// the server can notify this device while the app is in the background.
    public var wantsPushNotifications: Bool {
        isLoggedIn && clientConfig?.push?.apns == true
    }

    public func updatePushToken(_ token: String, sandbox: Bool) async {
        guard wantsPushNotifications else { return }
        pushToken = token
        pushSandbox = sandbox
        await syncPushRegistration()
    }

    func enqueuePushRequest(
        _ operation: @escaping @MainActor () async -> Void
    ) -> Task<Void, Never> {
        let previous = pushRequest
        pushRequestSequence += 1
        let sequence = pushRequestSequence
        let task = Task { [weak self] in
            await previous?.value
            await operation()
            if let self, pushRequestSequence == sequence {
                pushRequest = nil
            }
        }
        pushRequest = task
        return task
    }

    func syncPushRegistration() async {
        guard let api, wantsPushNotifications, let deviceId, let pushToken else { return }
        let sandbox = pushSandbox
        let key = "\(deviceId)|\(pushToken)|\(sandbox)"
        let request = enqueuePushRequest { [weak self] in
            guard let self, self.api === api, wantsPushNotifications,
                  self.deviceId == deviceId, self.pushToken == pushToken, pushSandbox == sandbox,
                  registeredPushKey != key else { return }
            do {
                try await api.registerPushToken(deviceId: deviceId, token: pushToken, sandbox: sandbox)
                if self.api === api {
                    registeredPushKey = key
                }
            } catch {
                // Retried on the next config refresh.
            }
        }
        await request.value
    }

    var appVersion: String? {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    }

    // MARK: - Internal state

    let documentsRoot: URL
    let shareQueues: [URL]
    var importingQueueEntries: Set<URL> = []
    var signInAttempt: UUID?
    let storage: SessionStorage
    let p2p: P2PBridge
    /// The node runs for nearby sharing only (nobody signed in).
    var lanOnlyNode: LocalNodeInfo?
    /// Sharing with nearby devices, signed in or not.
    public internal(set) lazy var lan = makeLanSession()
    @Published internal(set) var api: APIClient?
    /// Devices new items go to; empty means every device. Kept for this
    /// session only, so a forgotten choice can't hide items for long.
    @Published public var sendTargets: Set<String> = []
    /// A scanned sign-in QR code waiting for the user to approve it.
    @Published public var pendingPairing: PairTarget?
    /// End-to-end encryption keys and state (`DropDrawerStore+E2ee.swift`).
    @Published public internal(set) var e2ee = E2eeSession()
    @Published public internal(set) var e2eeRefreshError: String?
    var e2eeKeyStore: any E2eeKeyStore = KeychainE2eeKeyStore()
    var e2eeRefreshTask: Task<Void, Never>?
    var e2eeRefreshNeedsAnotherPass = false

    var wsTask: URLSessionWebSocketTask?
    var wsLoopTask: Task<Void, Never>?
    var wsPingTask: Task<Void, Never>?
    var nodeAddrTask: Task<Void, Never>?
    var p2pPollTask: Task<Void, Never>?
    var toastClearTask: Task<Void, Never>?

    var publishedFiles: [String: String] = [:]
    var downloadDestinations: [String: String] = [:]
    var p2pDownloadIds: [String: String] = [:]
    var replicaDownloads: Set<String> = []
    var cancellingSends: Set<String> = []
    var activeCancelTokens: [String: TransferCancelToken] = [:]
    var cloudTransferSpeedMeters: [String: TransferSpeedMeter] = [:]
    var pendingCloudUploads: [String: String] = [:]
    var thumbnailCache: [String: Data] = [:]
    var isSceneActive: Bool = true
    internal(set) var isPushForeground = true
    var wsReconnectAttempt: Int = 0
    #if os(iOS)
    var backgroundTaskId: UIBackgroundTaskIdentifier = .invalid
    #endif

    public convenience init(
        storage: SessionStorage = SessionStorage(),
        p2p: P2PBridge = P2PBridge()
    ) {
        self.init(storage: storage, p2p: p2p,
                  documentsRoot: FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0],
                  shareQueues: SessionStorage.allAppGroupContainers().map {
                      $0.url.appendingPathComponent("pending_shares", isDirectory: true)
                  })
    }

    init(storage: SessionStorage, p2p: P2PBridge = P2PBridge(), documentsRoot: URL, shareQueues: [URL], session: URLSession? = nil) {
        self.documentsRoot = documentsRoot
        self.shareQueues = shareQueues
        self.storage = storage
        self.p2p = p2p
        let savedToken = storage.token
        let savedUser = storage.user
        let savedDeviceId = storage.deviceId
        let savedServerUrl = storage.serverUrl
        // Replace the old loopback default only when no account has used it.
        if savedServerUrl == "http://127.0.0.1:8080",
           savedToken == nil, savedUser == nil, savedDeviceId == nil {
            self.serverUrl = SessionStorage.defaultServerUrl
        } else {
            self.serverUrl = savedServerUrl
        }
        self.deviceRelayUrl = Self.validatedP2pRelayUrl(storage.customP2pRelayUrl)
        self.user = savedUser
        self.deviceId = savedDeviceId
        self.dropPolicy = storage.dropPolicy
        self.clipboardSync = storage.clipboardSync
        self.autoCloudThresholdMb = storage.autoCloudThresholdMb
        self.defaultTtlHours = storage.defaultTtlHours
        self.dismissedAnnouncementId = storage.dismissedAnnouncementId
        let savedPaths = storage.localFilePaths
        self.pendingCloudUploads = storage.pendingCloudUploads
            .mapValues { Self.relocatedToCurrentContainer($0, documentsRoot: documentsRoot) }
            .filter { FileManager.default.fileExists(atPath: $0.value) }
        var relocatedPaths = savedPaths.mapValues { Self.relocatedToCurrentContainer($0, documentsRoot: documentsRoot) }
        // An interrupted upload can still identify a copy whose index was pruned by an older version.
        for (id, path) in pendingCloudUploads where !FileManager.default.fileExists(atPath: relocatedPaths[id] ?? "") {
            relocatedPaths[id] = path
        }
        self.localFilePaths = relocatedPaths
        if relocatedPaths != savedPaths {
            storage.localFilePaths = relocatedPaths
        }
        // Restore API client synchronously so `isLoggedIn` is true on frame 0
        // and the login screen never flashes on app relaunch.
        if let token = savedToken, !token.isEmpty, self.user != nil {
            self.api = APIClient(baseUrl: self.serverUrl, token: token, session: session)
        }
    }

    // MARK: - Computed helpers

    public var onlineDeviceCount: Int {
        max(devices.filter(\.online).count, wsConnected ? 1 : 0)
    }

    public var defaultStorageBackendName: String {
        storageBackends.first(where: \.isDefault)?.name
            ?? storageBackends.first?.name
            ?? String(localized: "云盘", bundle: Bundle.module)
    }

    public func canDownloadP2P(_ item: DrawerItem) -> Bool {
        if item.canP2P { return true }
        return devices.contains {
            $0.id != deviceId && $0.online && $0.replicaItems.contains(item.id)
        }
    }

    public func localFileURL(for itemId: String) -> URL? {
        guard let path = localFilePaths[itemId],
              FileManager.default.fileExists(atPath: path)
        else { return nil }
        return URL(fileURLWithPath: path)
    }

    public func buildFullShareURL(_ sharePath: String) -> String {
        let base = (api?.cleanBase ?? serverUrl)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/+$", with: "", options: .regularExpression)
        return "\(base)\(sharePath)"
    }

    /// The address to hand out for `link`; see `E2eeSession.shareAddress`.
    public func shareURL(for link: ShareLinkInfo, passcode: String? = nil) -> String {
        e2ee.shareAddress(buildFullShareURL(link.sharePath), link: link, passcode: passcode)
    }

    public func privacyNoticeURL() -> URL? {
        let base = serverUrl
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/+$", with: "", options: .regularExpression)
        return URL(string: "\(base)/privacy")
    }

    public func thumbnailData(for item: DrawerItem) -> Data? {
        if let cached = thumbnailCache[item.id] { return cached }
        guard let b64 = item.thumbnailBase64, !b64.isEmpty,
              let data = Data(base64Encoded: b64)
        else { return nil }
        thumbnailCache[item.id] = data
        return data
    }

    /// Sends transfer outcomes to this server's statistics.
    var transferReporter: TransferReporter?
    var transferReports: TransferReporter {
        if let transferReporter { return transferReporter }
        let reporter = TransferReporter { [weak self] batch in
            guard let api = self?.api else { return }
            try await api.reportTransfers(batch)
        }
        transferReporter = reporter
        return reporter
    }

    /// Writes the diagnostics report (device details and logs) for the share sheet.
    public func exportDiagnostics() throws -> URL {
        guard let log = AppLog.shared else { throw CocoaError(.fileNoSuchFile) }
        let info = Bundle.main.infoDictionary
        return try log.exportReport([
            "App version": "\(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?"))",
            "WebSocket": wsConnected ? "connected" : "offline",
            "Signed in": user == nil ? "no" : "yes",
            "P2P": p2pReady ? "ready" : "not ready",
            "Active transfers": "\(activeTransfers.count + outgoingTransfers.count)",
        ])
    }

    public func appendDiagnosticLog(_ message: String) {
        AppLog.shared?.info(message)
        let stamp = Date().formatted(date: .omitted, time: .standard)
        diagnosticLogs.append("[\(stamp)] \(message)")
        if diagnosticLogs.count > 200 {
            diagnosticLogs.removeFirst(diagnosticLogs.count - 200)
        }
    }

    public func clearDiagnosticLogs() {
        diagnosticLogs.removeAll()
    }

    public func showToast(_ message: String) {
        toastMessage = message
        toastClearTask?.cancel()
        toastClearTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.4))
            guard !Task.isCancelled else { return }
            self?.toastMessage = nil
        }
    }

    // MARK: - Settings

    public func setDropPolicy(_ policy: DropPolicy) {
        dropPolicy = policy
        storage.dropPolicy = policy
    }

    public func setAutoCloudThresholdMb(_ mb: Int) {
        autoCloudThresholdMb = mb
        storage.autoCloudThresholdMb = mb
    }

    public func setDefaultTtlHours(_ hours: Int) {
        defaultTtlHours = hours
        storage.defaultTtlHours = hours
    }

}
