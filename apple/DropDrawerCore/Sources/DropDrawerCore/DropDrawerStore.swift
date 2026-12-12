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
    @Published public fileprivate(set) var progress: TransferProgress

    fileprivate init(_ progress: TransferProgress) {
        self.progress = progress
    }
}

@MainActor
public final class DropDrawerStore: ObservableObject {
    // MARK: - Published state

    @Published public var serverUrl: String
    /// Bumped when a scanned server QR code changes `serverUrl`.
    @Published public internal(set) var serverLinkRevision = 0
    @Published private var deviceRelayUrl: String?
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
    @Published private var acceptedTermsVersion: String?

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
    @Published public var pendingDrops: [PendingDrop] = []
    @Published public var shareLinks: [ShareLinkInfo] = []
    @Published public var storageBackends: [StorageBackendSummary] = []
    private var storageRevision = 0

    @Published public var wsConnected: Bool = false
    @Published public var p2pReady: Bool = false
    @Published public var localNodeInfo: LocalNodeInfo?

    @Published public private(set) var activeTransfers: [String: TransferProgressState] = [:]
    @Published public private(set) var outgoingTransfers: [String: TransferProgressState] = [:]
    @Published public var localFilePaths: [String: String] = [:]

    @Published public var dropPolicy: DropPolicy
    @Published public internal(set) var clipboardSync: Bool
    /// Where received clipboard text goes; tests replace it.
    var clipboardWriter: @MainActor (String) -> Void = DropDrawerStore.writeSystemClipboard
    @Published public var autoCloudThresholdMb: Int
    @Published public var defaultTtlHours: Int

    @Published public var toastMessage: String?
    @Published public private(set) var diagnosticLogs: [String] = []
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
    private func handleSessionRevoked(by client: APIClient) {
        guard api === client, isLoggedIn else { return }
        logout()
        authError = String(localized: "登录状态已失效（可能被管理员强制下线或账号已停用），请重新登录", bundle: Bundle.module)
    }

    public var maxItemTtlHours: Int? { clientConfig?.features.maxItemTtlHours }

    // MARK: - Push notifications

    /// This device's APNs token (hex), reported by the app delegate.
    @Published public private(set) var pushToken: String?
    private var pushSandbox = false
    /// "<device id>|<token>" last accepted by the server, to avoid re-sending it.
    private var registeredPushKey: String?
    private var pushRequest: Task<Void, Never>?
    private var pushRequestSequence = 0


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

    private func enqueuePushRequest(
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

    private func syncPushRegistration() async {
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

    private var appVersion: String? {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    }

    // MARK: - Internal state

    private let documentsRoot: URL
    private let shareQueues: [URL]
    private var importingQueueEntries: Set<URL> = []
    private var signInAttempt: UUID?
    let storage: SessionStorage
    let p2p: P2PBridge
    /// The node runs for nearby sharing only (nobody signed in).
    var lanOnlyNode: LocalNodeInfo?
    /// Sharing with nearby devices, signed in or not.
    public private(set) lazy var lan = makeLanSession()
    @Published private(set) var api: APIClient?
    /// Devices new items go to; empty means every device. Kept for this
    /// session only, so a forgotten choice can't hide items for long.
    @Published public var sendTargets: Set<String> = []
    /// A scanned sign-in QR code waiting for the user to approve it.
    @Published public var pendingPairing: PairTarget?

    private var wsTask: URLSessionWebSocketTask?
    private var wsLoopTask: Task<Void, Never>?
    private var wsPingTask: Task<Void, Never>?
    private var nodeAddrTask: Task<Void, Never>?
    private var p2pPollTask: Task<Void, Never>?
    private var toastClearTask: Task<Void, Never>?

    private var publishedFiles: [String: String] = [:]
    private var downloadDestinations: [String: String] = [:]
    private var p2pDownloadIds: [String: String] = [:]
    private var replicaDownloads: Set<String> = []
    private var cancellingSends: Set<String> = []
    private var activeCancelTokens: [String: TransferCancelToken] = [:]
    private var cloudTransferSpeedMeters: [String: TransferSpeedMeter] = [:]
    private var pendingCloudUploads: [String: String] = [:]
    private var thumbnailCache: [String: Data] = [:]
    private var isSceneActive: Bool = true
    private(set) var isPushForeground = true
    private var wsReconnectAttempt: Int = 0
    #if os(iOS)
    private var backgroundTaskId: UIBackgroundTaskIdentifier = .invalid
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
    private var transferReporter: TransferReporter?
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
            "Server": serverUrl,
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

    // MARK: - Lifecycle & Auth

    public func bootstrap() async {
        await lan.restore()
        if api == nil {
            guard let token = storage.token, !token.isEmpty, storage.user != nil else {
                return
            }
            api = APIClient(baseUrl: serverUrl, token: token)
        }
        await finishSignInSetup()
    }

    public func fetchAuthConfig(server: String) async -> AuthPublicConfig? {
        let cleaned = server.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: cleaned),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host != nil
        else { return nil }
        return await APIClient(baseUrl: cleaned).fetchAuthConfig()
    }

    public func sendEmailCode(server: String, email: String, purpose: String) async throws {
        let cleaned = server.trimmingCharacters(in: .whitespacesAndNewlines)
        try await APIClient(baseUrl: cleaned).sendEmailCode(email: email, purpose: purpose)
    }

    public func resetPassword(server: String, email: String, code: String, newPassword: String) async throws {
        let cleaned = server.trimmingCharacters(in: .whitespacesAndNewlines)
        try await APIClient(baseUrl: cleaned).resetPassword(
            email: email,
            code: code,
            newPassword: newPassword
        )
    }

    public func refreshAccountInfo() async {
        guard let api else { return }
        do {
            if let info = try await api.getAccountInfo() {
                guard self.api === api else { return }
                accountInfo = info
                let updatedUser = UserProfile(id: info.id, username: info.username, email: info.email)
                user = updatedUser
                storage.user = updatedUser
            }
        } catch APIError.httpStatus(401, _) {
            handleSessionRevoked(by: api)
        } catch {
            // Offline or transient error: keep existing account summary.
        }
    }

    public func changeOwnPassword(currentPassword: String?, newPassword: String) async throws {
        guard let api else { return }
        let auth = try await api.changePassword(
            currentPassword: currentPassword,
            newPassword: newPassword,
            deviceId: deviceId
        )
        guard self.api === api else { return }
        storage.token = auth.token
        storage.user = auth.user
        user = auth.user
        if let info = accountInfo {
            accountInfo = AccountInfo(
                id: info.id,
                username: auth.user.username,
                email: auth.user.email,
                emailVerified: info.emailVerified,
                hasPassword: true,
                googleLinked: info.googleLinked,
                emailBindingAvailable: info.emailBindingAvailable
            )
        }
        // Reconnect WebSocket using the new JWT token_version.
        wsTask?.cancel(with: .normalClosure, reason: nil)
        wsTask = nil
        wsConnected = false
        connectWebSocket()
    }

    public func sendBindEmailCode(email: String) async throws {
        guard let api else { return }
        try await api.sendBindEmailCode(email: email)
    }

    public func confirmBindEmail(email: String, code: String, currentPassword: String? = nil) async throws {
        guard let api else { return }
        let info = try await api.confirmBindEmail(email: email, code: code, currentPassword: currentPassword)
        guard self.api === api else { return }
        accountInfo = info
        let updatedUser = UserProfile(id: info.id, username: info.username, email: info.email)
        user = updatedUser
        storage.user = updatedUser
    }

    public func deleteOwnAccount(password: String?, confirmUsername: String?) async throws {
        guard let api else { return }
        try await api.deleteOwnAccount(password: password, confirmUsername: confirmUsername)
        guard self.api === api else { return }
        logout()
    }

    public func login(
        server: String,
        username: String,
        password: String,
        register: Bool,
        email: String? = nil,
        emailCode: String? = nil,
        inviteCode: String? = nil,
        acceptedTermsVersion: String? = nil
    ) async {
        let attempt = UUID()
        signInAttempt = attempt
        authLoading = true
        authError = nil
        defer {
            if signInAttempt == attempt {
                authLoading = false
                signInAttempt = nil
            }
        }
        let cleaned = server.trimmingCharacters(in: .whitespacesAndNewlines)
        serverUrl = cleaned
        storage.serverUrl = cleaned
        let client = APIClient(baseUrl: cleaned)
        do {
            let auth = register
                ? try await client.register(
                    username: username.trimmingCharacters(in: .whitespacesAndNewlines),
                    password: password,
                    email: email,
                    emailCode: emailCode,
                    inviteCode: inviteCode,
                    acceptedTermsVersion: acceptedTermsVersion
                )
                : try await client.login(username: username.trimmingCharacters(in: .whitespacesAndNewlines), password: password)
            guard signInAttempt == attempt else { return }
            applyAuth(client: client, auth: auth)
            await finishSignInSetup()
        } catch {
            guard signInAttempt == attempt else { return }
            authError = error.localizedDescription
        }
    }

    public func startGoogleSignIn(
        server: String,
        inviteCode: String? = nil,
        acceptedTermsVersion: String? = nil
    ) async throws -> GoogleSignInStart {
        let cleaned = server.trimmingCharacters(in: .whitespacesAndNewlines)
        serverUrl = cleaned
        storage.serverUrl = cleaned
        let client = APIClient(baseUrl: cleaned)
        return try await client.startGoogleSignIn(inviteCode: inviteCode, acceptedTermsVersion: acceptedTermsVersion)
    }

    public func completeGoogleSignIn(start: GoogleSignInStart) async {
        let attempt = UUID()
        signInAttempt = attempt
        authLoading = true
        authError = nil
        defer {
            if signInAttempt == attempt {
                authLoading = false
                signInAttempt = nil
            }
        }
        let client = APIClient(baseUrl: serverUrl)
        do {
            let auth = try await client.waitForGoogleSignIn(start: start)
            try Task.checkCancellation()
            guard signInAttempt == attempt else { return }
            applyAuth(client: client, auth: auth)
            await finishSignInSetup()
        } catch {
            if !Task.isCancelled && signInAttempt == attempt {
                authError = error.localizedDescription
            }
        }
    }

    func applyAuth(client: APIClient, auth: AuthResult) {
        api = client
        user = auth.user
        storage.token = auth.token
        storage.user = auth.user
    }

    func finishSignInSetup() async {
        guard let api else { return }
        await refreshClientConfig(registerPush: false)
        guard self.api === api else { return }
        startP2P()
        await registerCurrentDevice()
        guard self.api === api else { return }
        await refreshAll()
        guard self.api === api else { return }
        connectWebSocket()
        await consumeSharedAppGroupQueue()
    }

    public func logout() {
        #if canImport(UIKit)
        UIApplication.shared.unregisterForRemoteNotifications()
        UNUserNotificationCenter.current().removeAllDeliveredNotifications()
        #endif
        if let api, let deviceId {
            // Run after any in-flight PUT and before a subsequent login's PUT.
            _ = enqueuePushRequest { try? await api.deletePushToken(deviceId: deviceId) }
        }
        signInAttempt = nil
        authLoading = false
        registeredPushKey = nil
        pushToken = nil
        for token in activeCancelTokens.values { token.cancel() }
        stopBackgroundTasks()
        p2p.shutdown()
        let pendingReports = transferReports
        Task { await pendingReports.flush(); pendingReports.reset() }
        removeSessionFiles()
        p2pReady = false
        localNodeInfo = nil
        lanOnlyNode = nil
        // Nearby sharing keeps working signed out, on a node of its own.
        Task { await lan.nodeRestarted() }
        api = nil
        user = nil
        accountInfo = nil
        deviceId = nil
        devices = []
        items = []
        sendTargets = []
        toastClearTask?.cancel()
        toastMessage = nil
        clearDiagnosticLogs()
        pendingDrops = []
        shareLinks = []
        storageBackends = []
        clientConfig = nil
        activeTransfers = [:]
        outgoingTransfers = [:]
        downloadDestinations = [:]
        p2pDownloadIds = [:]
        replicaDownloads = []
        cancellingSends = []
        activeCancelTokens = [:]
        cloudTransferSpeedMeters = [:]
        pendingCloudUploads = [:]
        localFilePaths = [:]
        thumbnailCache = [:]
        publishedFiles = [:]
        wsReconnectAttempt = 0
        wsConnected = false
        syncBackgroundExecutionGuard()
        storage.clearSession()
    }

    /// Downloaded drawer files live in Documents, which the Files app shows, and
    /// shared items may still wait in the App Group queue. Neither may outlive
    /// the session: the next person to sign in on this device must not find them.
    private func removeSessionFiles() {
        let fm = FileManager.default
        let dir = downloadsDirectory()
        for entry in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [] {
            try? fm.removeItem(at: entry)
        }
        for path in pendingCloudUploads.values where fm.fileExists(atPath: path) {
            try? fm.removeItem(atPath: path)
        }
        for queue in shareQueues {
            try? fm.removeItem(at: queue)
        }
        // Files other apps hand over with "Copy to DropDrawer" land here first.
        try? fm.removeItem(at: documentsRoot.appendingPathComponent("Inbox", isDirectory: true))
    }

    /// `Documents/Inbox`, where iOS puts files other apps open in DropDrawer.
    nonisolated static func documentsInboxDirectory() -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("Inbox", isDirectory: true)
    }

    /// Whether `url` sits inside `Documents/Inbox`. iOS owns that folder, so
    /// a file there is a copy the app may delete once it has taken it in.
    nonisolated static func isInDocumentsInbox(_ url: URL, inboxDirectory: URL = documentsInboxDirectory()) -> Bool {
        let inbox = inboxDirectory.resolvingSymlinksInPath().standardizedFileURL.path
        let file = url.resolvingSymlinksInPath().standardizedFileURL.path
        return file.hasPrefix(inbox.hasSuffix("/") ? inbox : inbox + "/")
    }

    /// The app container's path changes when iOS updates or reinstalls the app,
    /// so a saved absolute path stops pointing at its file. Map it to the same
    /// place in the current container.
    nonisolated static func relocatedToCurrentContainer(_ path: String, documentsRoot: URL? = nil) -> String {
        let fm = FileManager.default
        if fm.fileExists(atPath: path) { return path }
        let anchors: [(String, FileManager.SearchPathDirectory)] = [
            ("/Documents/", .documentDirectory),
            ("/Library/Application Support/", .applicationSupportDirectory),
            ("/Library/Caches/", .cachesDirectory),
        ]
        for (anchor, directory) in anchors {
            guard let range = path.range(of: anchor),
                  let base = (directory == .documentDirectory ? documentsRoot : nil) ?? fm.urls(for: directory, in: .userDomainMask).first
            else { continue }
            let relative = String(path[range.upperBound...])
            let candidate = base.appendingPathComponent(relative).path
            if fm.fileExists(atPath: candidate) { return candidate }
        }
        if path.contains("/tmp/") {
            let relative = String(path[path.range(of: "/tmp/")!.upperBound...])
            let candidate = fm.temporaryDirectory.appendingPathComponent(relative).path
            if fm.fileExists(atPath: candidate) { return candidate }
        }
        return path
    }

    public func handleSceneActive() async {
        await handleScenePhaseChanged(.active)
    }

    public func handleScenePhaseChanged(active: Bool) async {
        await handleScenePhaseChanged(active ? .active : .background)
    }

    public func handleScenePhaseChanged(_ phase: ScenePhase) async {
        isSceneActive = phase == .active
        let wasForeground = isPushForeground
        if phase == .background {
            isPushForeground = false
        } else if phase == .active {
            isPushForeground = true
        }
        guard let api, isLoggedIn else { return }
        if isPushForeground != wasForeground, let wsTask {
            sendWSJSON(task: wsTask, type: "push_visibility", payload: ["foreground": isPushForeground])
        }
        if isSceneActive {
            wsReconnectAttempt = 0
            if !p2pReady {
                startP2P()
                if p2pReady { await registerCurrentDevice() }
                guard self.api === api else { return }
            }
            if p2pReady {
                startP2PPoller()
            }
            if !wsConnected {
                connectWebSocket()
            }
            await refreshAll()
            guard self.api === api else { return }
            await consumeSharedAppGroupQueue()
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

    // MARK: - Refresh & Device Registration

    func currentDeviceNameAndPlatform() -> (String, String) {
        #if os(iOS)
        return (UIDevice.current.name, "ios")
        #elseif os(macOS)
        return (Host.current().localizedName ?? "Mac", "macos")
        #else
        return ("Apple Device", "ios")
        #endif
    }

    private func registerCurrentDevice() async {
        guard let api else { return }
        let (name, platform) = currentDeviceNameAndPlatform()
        do {
            let info = try await api.registerDevice(
                deviceId: deviceId,
                name: name,
                platform: platform,
                irohNodeId: localNodeInfo?.nodeId,
                irohRelayUrl: localNodeInfo?.relayUrl,
                directAddrs: localNodeInfo?.directAddrs ?? [],
                appVersion: appVersion
            )
            guard self.api === api else { return }
            deviceId = info.id
            storage.deviceId = info.id
        } catch APIError.httpStatus(426, let body) {
            guard self.api === api else { return }
            // The administrator requires a newer app version.
            showToast(body.isEmpty ? String(localized: "当前版本过低，请更新 DropDrawer", bundle: Bundle.module) : body)
        } catch APIError.httpStatus(401, let body) {
            guard self.api === api else { return }
            // Session revoked or this device was removed by an administrator.
            logout()
            authError = body.isEmpty ? String(localized: "登录状态已失效，请重新登录", bundle: Bundle.module) : body
        } catch {
            guard self.api === api else { return }
            showToast(String(localized: "设备注册失败：\(error.localizedDescription)", bundle: Bundle.module))
        }
    }

    public func refreshAll() async {
        guard let api else { return }
        async let fetchedItems = api.listItems(deviceId: deviceId)
        async let fetchedDevices = api.listDevices()
        async let refreshedBackends: Void = refreshStorageBackends()
        async let fetchedShares = api.listShareLinks()
        async let refreshedConfig: Void = refreshClientConfig()

        if let list = try? await fetchedItems, self.api === api {
            items = list.filter { $0.isForDevice(deviceId) }
        }
        if let devs = try? await fetchedDevices, self.api === api { devices = devs }
        await refreshedBackends
        if let links = try? await fetchedShares, self.api === api { shareLinks = links }
        await refreshedConfig
        guard self.api === api else { return }
        reRegisterLocalFilesForP2P()
        resumePendingCloudUploads()
    }

    public func refreshShareLinks() async {
        guard let api else { return }
        if let links = try? await api.listShareLinks(), self.api === api {
            shareLinks = links
        }
    }

    public func refreshStorageBackends() async {
        guard let api else { return }
        storageRevision += 1
        let revision = storageRevision
        if let backends = try? await api.listStorageBackends(),
           self.api === api, storageRevision == revision {
            storageBackends = backends
        }
    }

    // MARK: - P2P Lifecycle

    func p2pDataDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("DropDrawerP2P", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    public func downloadsDirectory() -> URL {
        let dir = documentsRoot.appendingPathComponent("DropDrawer", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func startP2P() {
        guard !p2pReady else { return }
        do {
            let info = try p2p.start(
                dataDir: p2pDataDirectory().path,
                customRelayUrl: preferredP2pRelayUrl,
                logDir: AppLog.shared?.directory.path
            )
            localNodeInfo = info
            p2pReady = true
            // Starting replaced any LAN-only node; LAN settings go on this one.
            lanOnlyNode = nil
            Task { await lan.nodeRestarted() }
            startP2PPoller()
        } catch {
            p2pReady = false
        }
    }

    private func reRegisterLocalFilesForP2P(_ candidates: [DrawerItem]? = nil) {
        guard p2pReady else { return }
        // A failed refresh or a paged list cannot establish that an item was removed.
        for item in candidates ?? items {
            if let url = localFileURL(for: item.id) {
                _ = try? p2p.registerFile(itemId: item.id, path: url.path)
            }
        }
    }

    private func startP2PPoller() {
        p2pPollTask?.cancel()
        p2pPollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { break }
                let hasActiveTransfer = !self.p2pDownloadIds.isEmpty || !self.outgoingTransfers.isEmpty
                let interval: Duration = if hasActiveTransfer {
                    .milliseconds(180)
                } else if self.isSceneActive {
                    .milliseconds(1000)
                } else {
                    .seconds(5)
                }
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, self.p2pReady else { continue }
                if self.isSceneActive || !self.p2pDownloadIds.isEmpty || !self.outgoingTransfers.isEmpty {
                    self.pollP2PEvents()
                }
            }
        }
    }

    private func wakeP2PPoller() {
        guard p2pReady else { return }
        startP2PPoller()
    }

    private func reportP2PEvent(_ ev: P2PEvent) {
        let key = "p2p:\(ev.transferId)"
        guard ev.finished else {
            transferReports.begin(key)
            return
        }
        let outcome: TransferReporter.Outcome = ev.cancelled ? .cancelled : ev.error != nil ? .failed : .ok
        transferReports.finish(
            key: key,
            direction: ev.sendingTo == nil ? .receive : .send,
            path: ev.pathKind == "relay" ? .p2pRelay : .p2pDirect,
            outcome: outcome,
            bytes: ev.bytesTransferred,
            error: ev.error.map { NSError(domain: "p2p", code: 0, userInfo: [NSLocalizedDescriptionKey: $0]) }
        )
        if let err = ev.error { AppLog.shared?.warn("p2p \(ev.pathKind) transfer failed: \(err)") }
        if let recipient = ev.sendingTo, outcome == .ok, let task = wsTask {
            // Tell this account's other devices that the recipient saved it.
            sendWSJSON(task: task, type: "item_delivered",
                       payload: ["item_id": ev.itemId, "recipient_node_id": recipient])
        }
    }

    private func reportCloud(_ key: String, _ direction: TransferReporter.Direction,
                             _ outcome: TransferReporter.Outcome, bytes: Int64, error: Error? = nil) {
        transferReports.finish(key: key, direction: direction, path: .cloud, outcome: outcome,
                               bytes: bytes, error: error)
        if outcome == .failed, let error {
            AppLog.shared?.warn("cloud \(direction.rawValue) failed: \(error.localizedDescription)")
        }
    }

    func updateTransfer(_ progress: TransferProgress, outgoingId: String? = nil) {
        let current = if let outgoingId { outgoingTransfers[outgoingId] } else { activeTransfers[progress.itemId] }
        if let current, current.progress.finished == progress.finished {
            if current.progress != progress { current.progress = progress }
        } else if let outgoingId {
            outgoingTransfers[outgoingId] = TransferProgressState(progress)
        } else {
            activeTransfers[progress.itemId] = TransferProgressState(progress)
        }
    }

    private func pollP2PEvents() {
        guard p2pReady, let events = try? p2p.pollEvents(), !events.isEmpty else { return }
        for ev in events {
            if let session = ev.browserSession {
                // The visitor received every byte over the LAN, so the server
                // ends this session's free cloud fallback.
                if let wsTask {
                    sendWSJSON(task: wsTask, type: "browser_share_delivered", payload: ["session_id": session])
                }
                continue
            }
            if LanSession.ownsEvent(itemId: ev.itemId) {
                lan.handleTransferEvent(ev)
                continue
            }
            let channel: String = switch ev.pathKind {
            case "direct" where ev.sendingTo == nil && replicaDownloads.contains(ev.itemId):
                "p2p_replica"
            case "direct":
                "p2p_direct"
            case "relay":
                "p2p_relay"
            default:
                "p2p_connecting"
            }
            reportP2PEvent(ev)
            let progress = TransferProgress(
                itemId: ev.itemId,
                transferred: ev.bytesTransferred,
                total: ev.totalBytes,
                speedBps: ev.speedBps,
                channel: channel,
                finished: ev.finished,
                savedPath: ev.savedPath,
                sendingTo: ev.sendingTo,
                error: ev.error
            )

            if ev.sendingTo != nil {
                if ev.finished {
                    let wasCancelling = cancellingSends.remove(ev.transferId) != nil
                    outgoingTransfers.removeValue(forKey: ev.transferId)
                    if ev.cancelled {
                        showToast(String(localized: "已取消发送", bundle: Bundle.module))
                    } else if let err = ev.error {
                        showToast(String(localized: "P2P 发送失败：\(err)", bundle: Bundle.module))
                    } else if wasCancelling {
                        showToast(String(localized: "发送已完成", bundle: Bundle.module))
                    }
                } else {
                    updateTransfer(progress, outgoingId: ev.transferId)
                }
                continue
            }

            // Keep transfer IDs intact until native reports terminal event (`AGENTS.md` #6).
            guard p2pDownloadIds[ev.itemId] == ev.transferId else { continue }
            let token = activeCancelTokens[ev.itemId]
            let wasReplica = ev.finished && replicaDownloads.remove(ev.itemId) != nil
            if ev.finished {
                downloadDestinations.removeValue(forKey: ev.itemId)
                p2pDownloadIds.removeValue(forKey: ev.itemId)
                activeCancelTokens.removeValue(forKey: ev.itemId)
            }
            if ev.cancelled {
                activeTransfers.removeValue(forKey: ev.itemId)
                showToast(String(localized: "已取消下载", bundle: Bundle.module))
                continue
            }
            updateTransfer(progress)
            if let saved = ev.savedPath {
                localFilePaths[ev.itemId] = saved
                storage.localFilePaths = localFilePaths
                _ = try? p2p.registerFile(itemId: ev.itemId, path: saved)
            }
            if ev.finished, ev.error != nil {
                if let item = items.first(where: { $0.id == ev.itemId }), token?.isCancelled != true {
                    if let api, wasReplica || item.cloudReady {
                        Task {
                            guard self.api === api else { return }
                            await downloadItem(item, preferReplica: false, cloudOnly: !wasReplica)
                        }
                    } else {
                        showToast(String(localized: "下载失败：\(ev.error ?? "")", bundle: Bundle.module))
                    }
                }
            } else if ev.finished, ev.savedPath != nil {
                let transport = switch channel {
                case "p2p_replica": String(localized: "局域网副本", bundle: Bundle.module)
                case "p2p_direct": String(localized: "P2P 直连", bundle: Bundle.module)
                case "p2p_relay": String(localized: "P2P 加密中继", bundle: Bundle.module)
                default: "P2P"
                }
                showToast(String(localized: "已通过\(transport)下载完成", bundle: Bundle.module))
                activeTransfers.removeValue(forKey: ev.itemId)
            }
        }
    }

    // MARK: - WebSocket

    private func connectWebSocket() {
        guard let api, let deviceId, wsTask == nil else { return }
        guard let task = try? api.makeWebSocketTask(deviceId: deviceId) else { return }
        wsTask = task
        task.resume()
        sendWSJSON(task: task, type: "push_visibility", payload: ["foreground": isPushForeground])
        wsConnected = true

        wsPingTask?.cancel()
        wsPingTask = Task { [weak self, weak task] in
            while !Task.isCancelled, let task {
                try? await Task.sleep(for: .seconds(20))
                guard !Task.isCancelled else { break }
                task.sendPing { [weak self] err in
                    if err != nil {
                        Task { @MainActor in self?.handleWSDisconnect(task) }
                    }
                }
            }
        }

        nodeAddrTask?.cancel()
        nodeAddrTask = Task { [weak self, weak task] in
            if let self, let task { self.publishNodeAddress(task: task, force: true) }
            while !Task.isCancelled, let task {
                try? await Task.sleep(for: .seconds(3))
                guard let self else { break }
                self.publishNodeAddress(task: task, force: false)
            }
        }

        wsLoopTask?.cancel()
        wsLoopTask = Task { [weak self, weak task] in
            while !Task.isCancelled, let task {
                do {
                    let message = try await task.receive()
                    guard self?.wsTask === task else { return }
                    switch message {
                    case .string(let text):
                        self?.handleWSMessage(text)
                    case .data(let data):
                        if let text = String(data: data, encoding: .utf8) {
                            self?.handleWSMessage(text)
                        }
                    @unknown default:
                        break
                    }
                } catch {
                    self?.handleWSDisconnect(task)
                    return
                }
            }
        }
    }

    private func handleWSDisconnect(_ task: URLSessionWebSocketTask) {
        guard wsTask === task else { return }
        wsTask?.cancel(with: .goingAway, reason: nil)
        wsTask = nil
        wsPingTask?.cancel()
        nodeAddrTask?.cancel()
        wsConnected = false
        guard isLoggedIn else { return }
        // The server also closes the socket when it revokes this session.
        Task { await refreshClientConfig() }
        let delaySecs = min(30, 1 << min(wsReconnectAttempt, 5))
        wsReconnectAttempt += 1
        wsLoopTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delaySecs))
            guard !Task.isCancelled else { return }
            self?.connectWebSocket()
        }
    }

    private func stopBackgroundTasks() {
        wsLoopTask?.cancel()
        wsPingTask?.cancel()
        nodeAddrTask?.cancel()
        p2pPollTask?.cancel()
        wsTask?.cancel(with: .normalClosure, reason: nil)
        wsTask = nil
    }

    private func publishNodeAddress(task: URLSessionWebSocketTask, force: Bool) {
        guard p2pReady, wsTask === task, let info = try? p2p.nodeInfo() else { return }
        if force {
            sendWSJSON(task: task, type: "browser_share_ready", payload: [:])
        }
        let visibleIds = Set(items.map(\.id))
        let readyFiles = info.readyFiles.filter { visibleIds.contains($0.key) }
        if force || readyFiles != publishedFiles {
            sendWSJSON(task: task, type: "update_ready_files", payload: ["files": readyFiles])
            publishedFiles = readyFiles
        }
        let unchanged = localNodeInfo?.nodeId == info.nodeId
            && localNodeInfo?.relayUrl == info.relayUrl
            && localNodeInfo?.directAddrs == info.directAddrs
        if !force && unchanged { return }
        sendWSJSON(
            task: task,
            type: "update_node_addr",
            payload: [
                "iroh_node_id": info.nodeId,
                "iroh_relay_url": info.relayUrl ?? NSNull(),
                "direct_addrs": info.directAddrs,
            ]
        )
        localNodeInfo = info
    }

    private func sendWSJSON(task: URLSessionWebSocketTask, type: String, payload: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: ["type": type, "payload": payload]),
              let text = String(data: data, encoding: .utf8)
        else { return }
        task.send(.string(text)) { _ in }
    }

    /// Exposed internally for unit testing WebSocket state reduction.
    public func handleWSMessage(_ raw: String) {
        guard let data = raw.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = root["type"] as? String
        else { return }
        wsReconnectAttempt = 0
        let payload = root["payload"]

        switch type {
        case "config_changed":
            Task { await refreshClientConfig() }
        case "share_downloaded":
            guard let dict = payload as? [String: Any] else { return }
            handleShareDownloaded(dict)
        case "item_delivered":
            guard let dict = payload as? [String: Any] else { return }
            handleItemDelivered(dict)
        case "clipboard_changed":
            guard let dict = payload as? [String: Any] else { return }
            handleClipboardChanged(dict)
        case "snapshot":
            guard let dict = payload as? [String: Any] else { return }
            if let devsObj = dict["devices"],
               let devsData = try? JSONSerialization.data(withJSONObject: devsObj),
               let parsed = try? JSONDecoder().decode([DeviceInfo].self, from: devsData) {
                devices = parsed
            }
            if let itemsObj = dict["items"],
               let itemsData = try? JSONSerialization.data(withJSONObject: itemsObj),
               let parsed = try? JSONDecoder().decode([DrawerItem].self, from: itemsData) {
                let previousIDs = Set(items.map(\.id))
                items = parsed
                reRegisterLocalFilesForP2P(parsed.filter { !previousIDs.contains($0.id) })
                resumePendingCloudUploads()
            }
        case "device_updated":
            guard let payload,
                  let pData = try? JSONSerialization.data(withJSONObject: payload),
                  let dev = try? JSONDecoder().decode(DeviceInfo.self, from: pData)
            else { return }
            if let idx = devices.firstIndex(where: { $0.id == dev.id }) {
                devices[idx] = dev
            } else {
                devices.insert(dev, at: 0)
            }
            items = items.map { item in
                guard item.ownerDeviceId == dev.id else { return item }
                var copy = item
                copy.ownerDeviceName = dev.name
                copy.ownerOnline = dev.online
                copy.ownerIrohNodeId = dev.irohNodeId
                copy.ownerIrohRelayUrl = dev.irohRelayUrl
                copy.ownerDirectAddrs = dev.directAddrs
                return copy
            }
        case "item_added":
            guard let payload,
                  let pData = try? JSONSerialization.data(withJSONObject: payload),
                  let item = try? JSONDecoder().decode(DrawerItem.self, from: pData)
            else { return }
            items.removeAll { $0.id == item.id }
            items.insert(item, at: 0)
            // Only addFiles knows which local placeholder this request owns.
        case "item_updated":
            guard let payload,
                  let pData = try? JSONSerialization.data(withJSONObject: payload),
                  let item = try? JSONDecoder().decode(DrawerItem.self, from: pData)
            else { return }
            if let idx = items.firstIndex(where: { $0.id == item.id }) {
                items[idx] = item
            } else {
                items.insert(item, at: 0)
            }
        case "item_deleted":
            guard let dict = payload as? [String: Any],
                  let itemId = dict["item_id"] as? String
            else { return }
            items.removeAll { $0.id == itemId }
            cleanupLocalFile(for: itemId)
            if p2pReady { _ = try? p2p.unregisterFile(itemId: itemId) }
        case "browser_share_offer":
            guard p2pReady, let socket = wsTask,
                  let payload = payload as? [String: Any],
                  let data = try? JSONSerialization.data(withJSONObject: payload),
                  let offer = try? JSONDecoder().decode(P2PBridge.BrowserShareOffer.self, from: data)
            else { return }
            let bridge = p2p
            Task {
                let answer = await Task.detached {
                    try? bridge.prepareBrowserShare(offer)
                }.value
                guard wsTask === socket else { return }
                sendWSJSON(task: socket, type: "browser_share_answer", payload: [
                    "session_id": offer.session_id,
                    "sdp": answer.map { $0 as Any } ?? NSNull(),
                ])
            }
        case "authorize_p2p_token":
            if !p2pReady {
                startP2P()
                reRegisterLocalFilesForP2P()
                if let wsTask { publishNodeAddress(task: wsTask, force: true) }
            }
            guard p2pReady,
                  let dict = payload as? [String: Any],
                  let itemId = dict["item_id"] as? String,
                  let token = dict["token"] as? String,
                  let expiresAt = dict["expires_at"] as? String
            else { return }
            let requester = dict["requester_node_id"] as? String
            _ = try? p2p.authorizeToken(
                itemId: itemId,
                token: token,
                expiresAtIso: expiresAt,
                requesterNodeId: requester
            )
            wakeP2PPoller()
        default:
            break
        }
    }

    // MARK: - Adding Files & Text

    public func addText(_ text: String) async {
        _ = await importText(text)
    }

    private func importText(_ text: String, retryKey: String? = nil) async -> Bool {
        guard let api, let deviceId else { return false }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let firstLine = trimmed.split(whereSeparator: \.isNewline).first.map(String.init) ?? trimmed
        let title = firstLine.count > 48 ? String(firstLine.prefix(48)) + "…" : firstLine
        let size = Int64(trimmed.utf8.count)
        do {
            let created = try await api.createItem(
                deviceId: deviceId,
                kind: "text",
                name: title,
                size: size,
                mimeType: "text/plain",
                textContent: trimmed,
                transferMode: "cloud_cached",
                ttlHours: defaultTtlHours > 0 ? defaultTtlHours : nil,
                retryKey: retryKey,
                targetDeviceIds: activeSendTargets
            )
            guard self.api === api else { return false }
            items.removeAll { $0.id == created.id }
            items.insert(created, at: 0)
            showToast(String(localized: "已同步文本", bundle: Bundle.module))
            return true
        } catch {
            guard self.api === api else { return false }
            showToast(String(localized: "发送文本失败：\(error.localizedDescription)", bundle: Bundle.module))
            return false
        }
    }

    public func addFiles(_ urls: [URL]) async {
        guard let api, deviceId != nil else { return }
        appendDiagnosticLog(String(localized: "开始导入 \(urls.count) 个文件", bundle: Bundle.module))
        var staged: [(file: URL, pending: PendingDrop)] = []
        for source in urls {
            let name = source.lastPathComponent.isEmpty ? "file_\(Int(Date().timeIntervalSince1970))" : source.lastPathComponent
            let pending = PendingDrop(name: name)
            pendingDrops.insert(pending, at: 0)
            do {
                let copy = try await copyIntoManagedDocuments(sourceURL: source, preferredName: name, api: api)
                guard self.api === api else { return }
                if Self.isInDocumentsInbox(source, inboxDirectory: documentsRoot.appendingPathComponent("Inbox")) {
                    try? FileManager.default.removeItem(at: source)
                }
                staged.append((copy, pending))
            } catch {
                guard self.api === api else { return }
                pendingDrops.removeAll { $0.id == pending.id }
                appendDiagnosticLog(String(localized: "文件暂存失败", bundle: Bundle.module))
                showToast(String(localized: "添加失败：\(error.localizedDescription)", bundle: Bundle.module))
            }
        }
        for entry in staged {
            guard self.api === api else { return }
            _ = await addFile(entry.file, preferredName: entry.pending.name, stagedDrop: entry.pending)
        }
    }

    private func addFile(
        _ sourceURL: URL,
        preferredName: String? = nil,
        retryKey: String? = nil,
        stagedDrop: PendingDrop? = nil
    ) async -> Bool {
        guard let api, let deviceId else { return false }
        let name = preferredName ?? sourceURL.lastPathComponent
        let pending = stagedDrop ?? PendingDrop(name: name)
        if stagedDrop == nil { pendingDrops.insert(pending, at: 0) }
        defer { pendingDrops.removeAll { $0.id == pending.id } }

        do {
            let attrs = try FileManager.default.attributesOfItem(atPath: sourceURL.path)
            let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            appendDiagnosticLog(String(localized: "正在创建文件条目", bundle: Bundle.module))
            let mime = UTType(filenameExtension: sourceURL.pathExtension)?.preferredMIMEType
            let thumb = makeThumbnailBase64(for: sourceURL)

            let thresholdBytes = Int64(autoCloudThresholdMb) * 1024 * 1024
            let shouldUploadCloud: Bool
            let transferMode: String
            switch dropPolicy {
            case .p2pOnly:
                shouldUploadCloud = false
                transferMode = "p2p_only"
            case .cloudCached:
                shouldUploadCloud = true
                transferMode = "cloud_cached"
            case .smart:
                if size <= thresholdBytes {
                    shouldUploadCloud = true
                    transferMode = "hybrid"
                } else {
                    shouldUploadCloud = false
                    transferMode = "p2p_only"
                }
            }

            let created = try await api.createItem(
                deviceId: deviceId,
                kind: "file",
                name: name,
                size: size,
                mimeType: mime,
                thumbnailBase64: thumb,
                transferMode: canUploadToCloud ? transferMode : "p2p_only",
                ttlHours: defaultTtlHours > 0 ? defaultTtlHours : nil,
                retryKey: retryKey,
                targetDeviceIds: activeSendTargets
            )
            guard self.api === api else { return false }
            // A prior run may have saved the managed copy before the queue entry was removed.
            let localCopy: URL
            if retryKey != nil, let existing = localFileURL(for: created.id) {
                localCopy = existing
            } else if retryKey != nil {
                localCopy = try await copyIntoManagedDocuments(sourceURL: sourceURL, preferredName: name, api: api)
                guard self.api === api else { return false }
            } else {
                localCopy = sourceURL
            }
            items.removeAll { $0.id == created.id }
            items.insert(created, at: 0)
            // Remove the placeholder row before cloud upload starts so the
            // list never shows both "正在加入…" and the uploading item row.
            pendingDrops.removeAll { $0.id == pending.id }
            localFilePaths[created.id] = localCopy.path
            storage.localFilePaths = localFilePaths

            if p2pReady {
                _ = try? p2p.registerFile(itemId: created.id, path: localCopy.path)
            }

            if created.cloudReady { return true }
            if created.transferMode != "p2p_only" && canUploadToCloud {
                await cacheItemToCloud(itemId: created.id, fileURL: localCopy)
            } else if shouldUploadCloud && !canUploadToCloud {
                showToast(String(localized: "服务器已关闭云端上传，文件将只通过 P2P 传输", bundle: Bundle.module))
            } else {
                showToast(String(localized: "已加入列表（P2P 直连）", bundle: Bundle.module))
            }
            return true
        } catch {
            guard self.api === api else { return false }
            appendDiagnosticLog(String(localized: "文件导入失败", bundle: Bundle.module))
            showToast(String(localized: "添加失败：\(error.localizedDescription)", bundle: Bundle.module))
            return false
        }
    }

    private func syncBackgroundExecutionGuard() {
        #if os(iOS)
        let hasActive = activeTransfers.values.contains(where: { !$0.progress.finished })
            || outgoingTransfers.values.contains(where: { !$0.progress.finished })
        if hasActive && backgroundTaskId == .invalid {
            backgroundTaskId = UIApplication.shared.beginBackgroundTask(withName: "DropDrawerTransfer") { [weak self] in
                Task { @MainActor in
                    guard let self, self.backgroundTaskId != .invalid else { return }
                    let id = self.backgroundTaskId
                    self.backgroundTaskId = .invalid
                    UIApplication.shared.endBackgroundTask(id)
                }
            }
        } else if !hasActive && backgroundTaskId != .invalid {
            let id = backgroundTaskId
            backgroundTaskId = .invalid
            UIApplication.shared.endBackgroundTask(id)
        }
        #endif
    }

    private func resumePendingCloudUploads() {
        guard let api, !pendingCloudUploads.isEmpty else { return }
        let itemsById = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        var changed = false
        var toResume: [(String, URL)] = []
        for (itemId, path) in pendingCloudUploads {
            guard let item = itemsById[itemId] else { continue }
            guard !item.cloudReady,
                  FileManager.default.fileExists(atPath: path)
            else {
                pendingCloudUploads.removeValue(forKey: itemId)
                changed = true
                continue
            }
            if activeCancelTokens[itemId] == nil {
                toResume.append((itemId, URL(fileURLWithPath: path)))
            }
        }
        if changed {
            storage.pendingCloudUploads = pendingCloudUploads
        }
        for (itemId, fileURL) in toResume {
            Task {
                guard self.api === api else { return }
                await cacheItemToCloud(itemId: itemId, fileURL: fileURL)
            }
        }
    }

    public func cacheItemToCloud(itemId: String, fileURL: URL) async {
        guard let api, activeCancelTokens[itemId] == nil else { return }
        guard canUploadToCloud else {
            showToast(String(localized: "服务器已关闭云端上传，请使用设备间 P2P 传输", bundle: Bundle.module))
            return
        }
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            pendingCloudUploads.removeValue(forKey: itemId)
            storage.pendingCloudUploads = pendingCloudUploads
            return
        }
        let cancelToken = TransferCancelToken()
        activeCancelTokens[itemId] = cancelToken
        cloudTransferSpeedMeters[itemId] = TransferSpeedMeter()
        appendDiagnosticLog(String(localized: "开始云端上传", bundle: Bundle.module))
        transferReports.begin("upload:\(itemId)")
        pendingCloudUploads[itemId] = fileURL.path
        storage.pendingCloudUploads = pendingCloudUploads
        updateTransfer(TransferProgress(
            itemId: itemId,
            transferred: 0,
            total: 0,
            speedBps: 0,
            channel: "upload",
            finished: false
        ))
        syncBackgroundExecutionGuard()
        do {
            let updated = try await api.uploadItemFile(
                itemId: itemId,
                fileURL: fileURL,
                onProgress: { [weak self] sent, total in
                    Task { @MainActor in
                        guard let self, self.activeCancelTokens[itemId] === cancelToken,
                              !cancelToken.isCancelled, let current = self.activeTransfers[itemId]?.progress,
                              !current.awaitingUploadConfirmation, sent >= current.transferred else { return }
                        let speedBps = self.cloudTransferSpeedMeters[itemId]?.sample(bytes: sent) ?? 0
                        self.updateTransfer(TransferProgress(
                            itemId: itemId,
                            transferred: sent,
                            total: total,
                            speedBps: speedBps,
                            channel: "upload",
                            finished: false
                        ))
                    }
                },
                onAwaitingConfirmation: { [weak self] total in
                    Task { @MainActor in
                        guard let self, self.activeCancelTokens[itemId] === cancelToken,
                              !cancelToken.isCancelled, let current = self.activeTransfers[itemId]?.progress,
                              !current.awaitingUploadConfirmation else { return }
                        self.cloudTransferSpeedMeters.removeValue(forKey: itemId)
                        self.updateTransfer(TransferProgress(
                            itemId: itemId,
                            transferred: total,
                            total: total,
                            speedBps: 0,
                            channel: "upload",
                            finished: false,
                            awaitingUploadConfirmation: true
                        ))
                    }
                },
                cancelToken: cancelToken
            )
            guard self.api === api else { return }
            pendingCloudUploads.removeValue(forKey: itemId)
            storage.pendingCloudUploads = pendingCloudUploads
            if let idx = items.firstIndex(where: { $0.id == updated.id }) {
                items[idx] = updated
            }
            activeTransfers.removeValue(forKey: itemId)
            activeCancelTokens.removeValue(forKey: itemId)
            cloudTransferSpeedMeters.removeValue(forKey: itemId)
            syncBackgroundExecutionGuard()
            appendDiagnosticLog(String(localized: "已缓存到云盘", bundle: Bundle.module))
            reportCloud("upload:\(itemId)", .send, .ok, bytes: updated.size)
            showToast(String(localized: "已缓存到云盘", bundle: Bundle.module))
        } catch is TransferCancelledError {
            guard self.api === api else { return }
            pendingCloudUploads.removeValue(forKey: itemId)
            storage.pendingCloudUploads = pendingCloudUploads
            activeTransfers.removeValue(forKey: itemId)
            activeCancelTokens.removeValue(forKey: itemId)
            cloudTransferSpeedMeters.removeValue(forKey: itemId)
            syncBackgroundExecutionGuard()
            reportCloud("upload:\(itemId)", .send, .cancelled, bytes: 0)
            showToast(String(localized: "已取消上传", bundle: Bundle.module))
        } catch {
            guard self.api === api else { return }
            activeTransfers.removeValue(forKey: itemId)
            activeCancelTokens.removeValue(forKey: itemId)
            cloudTransferSpeedMeters.removeValue(forKey: itemId)
            syncBackgroundExecutionGuard()
            appendDiagnosticLog(String(localized: "云端上传失败", bundle: Bundle.module))
            reportCloud("upload:\(itemId)", .send, .failed, bytes: 0, error: error)
            showToast(String(localized: "云盘上传失败：\(error.localizedDescription)", bundle: Bundle.module))
        }
    }

    // MARK: - Download & Cancel

    public func downloadItem(
        _ item: DrawerItem,
        preferReplica: Bool = true,
        cloudOnly: Bool = false
    ) async {
        guard let api, let deviceId, activeCancelTokens[item.id] == nil else { return }
        if item.isText { return }
        let cancelToken = TransferCancelToken()
        activeCancelTokens[item.id] = cancelToken
        updateTransfer(TransferProgress(
            itemId: item.id,
            transferred: 0,
            total: item.size,
            speedBps: 0,
            channel: "preparing",
            finished: false
        ))

        do {
            if !cloudOnly, item.transferMode != "cloud_cached", !p2pReady {
                startP2P()
                if p2pReady {
                    await registerCurrentDevice()
                    guard self.api === api else { return }
                    if cancelToken.isCancelled { throw TransferCancelledError() }
                    reRegisterLocalFilesForP2P()
                    if let wsTask { publishNodeAddress(task: wsTask, force: true) }
                }
            }
            let plan = try await api.getDownloadPlan(
                itemId: item.id,
                requesterDeviceId: deviceId,
                preferReplica: preferReplica
            )
            guard self.api === api else { return }
            if cancelToken.isCancelled { throw TransferCancelledError() }
            let destURL = reserveDownloadDestination(for: item.name, itemId: item.id)
            defer {
                // A native download keeps its reservation until the terminal event.
                if self.api === api && p2pDownloadIds[item.id] == nil {
                    downloadDestinations.removeValue(forKey: item.id)
                }
            }

            if !cloudOnly, p2pReady, let p2pSrc = plan.p2p {
                let transferId = try p2p.downloadFile(
                    itemId: item.id,
                    remoteNodeId: p2pSrc.irohNodeId,
                    remoteRelayUrl: p2pSrc.irohRelayUrl,
                    remoteDirectAddrs: p2pSrc.directAddrs,
                    transferToken: p2pSrc.transferToken,
                    destPath: destURL.path,
                    replicaHash: p2pSrc.replicaHash
                )
                p2pDownloadIds[item.id] = transferId
                if p2pSrc.replicaHash != nil {
                    replicaDownloads.insert(item.id)
                }
                cancelToken.attach { [p2p] in
                    _ = try? p2p.cancelTransfer(transferId: transferId)
                }
                wakeP2PPoller()
                return
            }

            guard let cloud = plan.cloud else {
                activeTransfers.removeValue(forKey: item.id)
                activeCancelTokens.removeValue(forKey: item.id)
                showToast(!cloudOnly && !p2pReady && item.transferMode != "cloud_cached"
                    ? String(localized: "本机 P2P 节点未能启动，可再次点下载重试。", bundle: Bundle.module)
                    : String(localized: "暂时没有可用的 P2P 来源或已完成的云端副本。", bundle: Bundle.module))
                return
            }

            cloudTransferSpeedMeters[item.id] = TransferSpeedMeter()
            transferReports.begin("cloud:\(item.id)")
            let saved = try await api.downloadFromCloud(
                cloud: cloud,
                destURL: destURL,
                onProgress: { [weak self] received, total in
                    Task { @MainActor in
                        guard let self, self.activeCancelTokens[item.id] === cancelToken,
                              !cancelToken.isCancelled else { return }
                        let speedBps = self.cloudTransferSpeedMeters[item.id]?.sample(bytes: received) ?? 0
                        self.updateTransfer(TransferProgress(
                            itemId: item.id,
                            transferred: received,
                            total: total > 0 ? total : item.size,
                            speedBps: speedBps,
                            channel: "cloud",
                            finished: false
                        ))
                    }
                },
                cancelToken: cancelToken
            )
            guard self.api === api else { return }
            localFilePaths[item.id] = saved.path
            storage.localFilePaths = localFilePaths
            if p2pReady {
                _ = try? p2p.registerFile(itemId: item.id, path: saved.path)
            }
            activeTransfers.removeValue(forKey: item.id)
            activeCancelTokens.removeValue(forKey: item.id)
            cloudTransferSpeedMeters.removeValue(forKey: item.id)
            reportCloud("cloud:\(item.id)", .receive, .ok, bytes: item.size)
            showToast(String(localized: "已从云端下载完成", bundle: Bundle.module))
        } catch is TransferCancelledError {
            guard self.api === api else { return }
            activeTransfers.removeValue(forKey: item.id)
            activeCancelTokens.removeValue(forKey: item.id)
            cloudTransferSpeedMeters.removeValue(forKey: item.id)
            if transferReports.isStarted("cloud:\(item.id)") { reportCloud("cloud:\(item.id)", .receive, .cancelled, bytes: 0) }
            showToast(String(localized: "已取消下载", bundle: Bundle.module))
        } catch {
            guard self.api === api else { return }
            activeTransfers.removeValue(forKey: item.id)
            activeCancelTokens.removeValue(forKey: item.id)
            cloudTransferSpeedMeters.removeValue(forKey: item.id)
            if transferReports.isStarted("cloud:\(item.id)") { reportCloud("cloud:\(item.id)", .receive, .failed, bytes: 0, error: error) }
            showToast(String(localized: "下载失败：\(error.localizedDescription)", bundle: Bundle.module))
        }
    }

    public func cancelTransfer(for itemId: String) {
        if let cur = activeTransfers[itemId]?.progress {
            updateTransfer(TransferProgress(
                itemId: itemId,
                transferred: cur.transferred,
                total: cur.total,
                speedBps: 0,
                channel: "cancelling",
                finished: false,
                awaitingUploadConfirmation: cur.awaitingUploadConfirmation
            ))
        }
        // Keep p2pDownloadIds[itemId] until native reports terminal event (`AGENTS.md` #6).
        activeCancelTokens[itemId]?.cancel()
    }

    public func cancelOutgoingTransfer(transferId: String) {
        // Keep transferId in `cancellingSends` until native reports terminal event (`AGENTS.md` #6).
        cancellingSends.insert(transferId)
        if let cur = outgoingTransfers[transferId]?.progress {
            updateTransfer(TransferProgress(
                itemId: cur.itemId,
                transferred: cur.transferred,
                total: cur.total,
                speedBps: 0,
                channel: "cancelling",
                finished: false,
                sendingTo: cur.sendingTo
            ), outgoingId: transferId)
        }
        _ = try? p2p.cancelTransfer(transferId: transferId)
    }

    public func downloadAllPending() async {
        guard let api else { return }
        let targets = items.filter { !$0.isText && localFileURL(for: $0.id) == nil }
        for item in targets {
            guard self.api === api else { return }
            await downloadItem(item)
        }
    }

    // MARK: - Deletion & Local Cache

    public func deleteItem(_ itemId: String) async {
        guard let api else { return }
        do {
            try await api.deleteItem(itemId)
            guard self.api === api else { return }
            items.removeAll { $0.id == itemId }
            cleanupLocalFile(for: itemId)
            if p2pReady { _ = try? p2p.unregisterFile(itemId: itemId) }
        } catch {
            guard self.api === api else { return }
            showToast(String(localized: "移出失败：\(error.localizedDescription)", bundle: Bundle.module))
        }
    }

    public func batchDelete(itemIds: [String] = [], clearAll: Bool = false) async {
        guard let api else { return }
        do {
            let res = try await api.batchDeleteItems(itemIds: itemIds, clearAll: clearAll)
            guard self.api === api else { return }
            let removed = Set(res.deletedIds)
            items.removeAll { removed.contains($0.id) }
            for id in removed {
                cleanupLocalFile(for: id)
                if p2pReady { _ = try? p2p.unregisterFile(itemId: id) }
            }
            showToast(clearAll ? String(localized: "已清空 \(removed.count) 项", bundle: Bundle.module, locale: AppLanguage.locale) : String(localized: "已移出 \(removed.count) 项", bundle: Bundle.module, locale: AppLanguage.locale))
        } catch {
            guard self.api === api else { return }
            showToast(String(localized: "批量清理失败：\(error.localizedDescription)", bundle: Bundle.module))
        }
    }

    private func cleanupLocalFile(for itemId: String) {
        thumbnailCache.removeValue(forKey: itemId)
        if pendingCloudUploads.removeValue(forKey: itemId) != nil {
            storage.pendingCloudUploads = pendingCloudUploads
        }
        guard let path = localFilePaths.removeValue(forKey: itemId) else { return }
        storage.localFilePaths = localFilePaths
        let managedPrefix = downloadsDirectory().standardizedFileURL.path
        let fileURL = URL(fileURLWithPath: path).standardizedFileURL
        if fileURL.path.hasPrefix(managedPrefix + "/") {
            try? FileManager.default.removeItem(at: fileURL)
        }
    }

    private func removableDownloads() -> [(id: String, url: URL, size: Int64)] {
        guard let deviceId, let user else { return [] }
        let dir = downloadsDirectory().standardizedFileURL
        func pathKey(_ path: String) -> String {
            URL(fileURLWithPath: path).standardizedFileURL.path.lowercased()
        }
        let owners = Dictionary(grouping: localFilePaths.values, by: pathKey)
        let busy = Set(pendingCloudUploads.values.map(pathKey))
            .union(downloadDestinations.values.map(pathKey))
        let sending = Set(outgoingTransfers.values.map { $0.progress.itemId })
        return items.compactMap { item in
            guard item.userId == user.id, item.cloudReady, item.ownerDeviceId != deviceId,
                  activeCancelTokens[item.id] == nil, !sending.contains(item.id),
                  let path = localFilePaths[item.id],
                  owners[pathKey(path)]?.count == 1, !busy.contains(pathKey(path)) else { return nil }
            let url = URL(fileURLWithPath: path).standardizedFileURL
            guard url.deletingLastPathComponent().path == dir.path,
                  let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  info.isRegularFile == true, let size = info.fileSize else { return nil }
            return (item.id, url, Int64(size))
        }
    }

    public func localCacheSizeBytes() -> Int64 {
        removableDownloads().reduce(0) { $0 + $1.size }
    }

    @discardableResult
    public func clearLocalCache() -> Int {
        var removedCount = 0
        for file in removableDownloads() {
            guard (try? FileManager.default.removeItem(at: file.url)) != nil else { continue }
            removedCount += 1
            localFilePaths.removeValue(forKey: file.id)
            thumbnailCache.removeValue(forKey: file.id)
            if p2pReady { _ = try? p2p.unregisterFile(itemId: file.id) }
        }
        storage.localFilePaths = localFilePaths
        showToast(removedCount > 0 ? String(localized: "已清理 \(removedCount) 个本地缓存文件", bundle: Bundle.module, locale: AppLanguage.locale) : String(localized: "本地缓存已清空", bundle: Bundle.module))
        return removedCount
    }

    // MARK: - Share Links

    public func createShareLink(
        items targetItems: [DrawerItem],
        title: String? = nil,
        passcode: String? = nil,
        expiresHours: Int? = nil,
        maxDownloads: Int? = nil
    ) async throws -> ShareLinkInfo {
        guard let api else { throw APIError.message(String(localized: "未登录", bundle: Bundle.module)) }
        guard canCreateShares else { throw APIError.message(String(localized: "服务器已关闭外链分享", bundle: Bundle.module)) }
        if clientConfig?.features.shareRequiresPasscode == true,
           (passcode ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw APIError.message(String(localized: "服务器要求外链必须设置提取码", bundle: Bundle.module))
        }
        // Older servers require a cloud copy before creating a file share.
        for item in targetItems where !browserShareEnabled && !item.isText && !item.cloudReady {
            guard self.api === api else { throw CancellationError() }
            if let local = localFileURL(for: item.id) {
                await cacheItemToCloud(itemId: item.id, fileURL: local)
            }
        }
        guard self.api === api else { throw CancellationError() }
        let info: ShareLinkInfo
        if targetItems.count == 1, let only = targetItems.first {
            info = try await api.createShareLink(
                itemId: only.id,
                passcode: passcode,
                expiresHours: expiresHours,
                maxDownloads: maxDownloads
            )
        } else {
            info = try await api.createBatchShareLink(
                itemIds: targetItems.map(\.id),
                title: title,
                passcode: passcode,
                expiresHours: expiresHours,
                maxDownloads: maxDownloads
            )
        }
        guard self.api === api else { throw CancellationError() }
        await refreshShareLinks()
        guard self.api === api else { throw CancellationError() }
        return info
    }

    public func deleteShareLink(code: String) async {
        guard let api else { return }
        do {
            try await api.deleteShareLink(code: code)
            guard self.api === api else { return }
            shareLinks.removeAll { $0.code == code }
            showToast(String(localized: "已撤销外链", bundle: Bundle.module))
        } catch {
            guard self.api === api else { return }
            showToast(String(localized: "撤销失败：\(error.localizedDescription)", bundle: Bundle.module))
        }
    }

    // MARK: - Storage Backends

    public func addStorageBackend(
        name: String,
        config: [String: JSONValue],
        isDefault: Bool
    ) async throws {
        guard let api else { throw APIError.message(String(localized: "未登录", bundle: Bundle.module)) }
        _ = try await api.createStorageBackend(name: name, config: config, isDefault: isDefault)
        await refreshStorageBackends()
    }

    public func getStorageCapacity(id: String) async throws -> Int? {
        guard let api else { throw APIError.message(String(localized: "未登录", bundle: Bundle.module)) }
        return try await api.getStorageCapacity(id: id)
    }

    public func updateStorageBackend(
        id: String,
        name: String,
        config: [String: JSONValue]
    ) async throws {
        guard let api else { throw APIError.message(String(localized: "未登录", bundle: Bundle.module)) }
        let backends = try await api.updateStorageBackend(id: id, name: name, config: config)
        guard self.api === api else { return }
        storageRevision += 1
        storageBackends = backends
    }

    public func setDefaultStorageBackend(id: String) async throws {
        guard let api else { throw APIError.message(String(localized: "未登录", bundle: Bundle.module)) }
        let backends = try await api.setDefaultStorageBackend(id: id)
        guard self.api === api else { return }
        storageRevision += 1
        storageBackends = backends
    }

    public func removeStorageBackend(id: String) async {
        guard let api else { return }
        do {
            try await api.deleteStorageBackend(id: id)
            guard self.api === api else { return }
            storageBackends.removeAll { $0.id == id }
            showToast(String(localized: "已删除存储策略", bundle: Bundle.module))
        } catch {
            guard self.api === api else { return }
            showToast(String(localized: "删除失败：\(error.localizedDescription)", bundle: Bundle.module))
        }
    }

    public func testStorageBackend(id: String) async throws -> (Bool, String) {
        guard let api else { throw APIError.message(String(localized: "未登录", bundle: Bundle.module)) }
        return try await api.checkStorageHealth(id: id)
    }

    public func startGoogleDriveOAuth(
        name: String,
        clientId: String,
        clientSecret: String,
        folderId: String,
        isDefault: Bool
    ) async throws -> (url: URL, confirmation: String?) {
        guard let api else { throw APIError.message(String(localized: "未登录", bundle: Bundle.module)) }
        return try await api.startGoogleOAuth(
            name: name,
            clientId: clientId,
            clientSecret: clientSecret,
            folderId: folderId,
            isDefault: isDefault
        )
    }

    // MARK: - App Group Share Queue Consumption

    public func consumeSharedAppGroupQueue() async {
        guard let api, deviceId != nil else { return }
        let fm = FileManager.default
        for queue in shareQueues {
            guard let entries = try? fm.contentsOfDirectory(at: queue, includingPropertiesForKeys: nil,
                                                           options: [.skipsHiddenFiles]) else { continue }
            for url in entries {
                guard self.api === api else { return }
                guard importingQueueEntries.insert(url).inserted else { continue }
                defer { importingQueueEntries.remove(url) }
                // The extension gives each handoff a unique queue name. Keep that
                // identifier across retries without putting the filename in a header.
                let retryKey = SHA256.hash(data: Data(url.lastPathComponent.utf8))
                    .map { String(format: "%02x", $0) }.joined()
                let originalName = Self.queuedOriginalName(url.lastPathComponent)
                let imported: Bool
                if originalName == nil && url.pathExtension.lowercased() == "ddtext" {
                    guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
                    imported = await importText(text, retryKey: retryKey)
                } else {
                    imported = await addFile(url, preferredName: originalName, retryKey: retryKey)
                }
                if imported && self.api === api { try? fm.removeItem(at: url) }
            }
        }
    }

    /// `"<milliseconds>_<name>"` as written by the Share Extension → `<name>`.
    nonisolated static func queuedOriginalName(_ queued: String) -> String? {
        guard let separator = queued.firstIndex(of: "_") else { return nil }
        let stamp = queued[..<separator]
        let name = String(queued[queued.index(after: separator)...])
        guard stamp.count >= 12, stamp.allSatisfy(\.isASCII), stamp.allSatisfy(\.isNumber),
              !name.isEmpty
        else { return nil }
        return name
    }

    // MARK: - Local File & Thumbnail Helpers

    /// Copies a security-scoped or FileProvider URL (such as iCloud Drive) into
    /// a local sandbox path via `NSFileCoordinator`, rejecting folders/packages
    /// that cannot be streamed directly as a single file.
    public nonisolated static func copyCoordinatedItem(from sourceURL: URL, to destURL: URL) throws {
        var coordError: NSError?
        var innerError: Error?
        let coordinator = NSFileCoordinator()
        coordinator.coordinate(readingItemAt: sourceURL, options: [], error: &coordError) { coordinatedURL in
            do {
                let fm = FileManager.default
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: coordinatedURL.path, isDirectory: &isDir), isDir.boolValue {
                    throw NSError(
                        domain: "DropDrawer",
                        code: 1001,
                        userInfo: [
                            NSLocalizedDescriptionKey: String(
                                localized: "暂不支持直接上传文件夹或文档包，请先压缩为 ZIP 后再上传",
                                bundle: Bundle.module
                            )
                        ]
                    )
                }
                let parent = destURL.deletingLastPathComponent()
                if !fm.fileExists(atPath: parent.path) {
                    try fm.createDirectory(at: parent, withIntermediateDirectories: true)
                }
                try fm.copyItem(at: coordinatedURL, to: destURL)
            } catch {
                innerError = error
            }
        }
        if let innerError { throw innerError }
        if let coordError { throw coordError }
    }

    private func copyIntoManagedDocuments(sourceURL: URL, preferredName: String, api: APIClient) async throws -> URL {
        // A private temporary name keeps an unfinished copy out of Documents, including across logout.
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try await Task.detached(priority: .userInitiated) {
            let scoped = sourceURL.startAccessingSecurityScopedResource()
            defer { if scoped { sourceURL.stopAccessingSecurityScopedResource() } }
            try Self.copyCoordinatedItem(from: sourceURL, to: temporary)
        }.value
        guard self.api === api else { throw CancellationError() }
        // Select and publish the destination together on the main actor.
        let stamp = String(Int(Date().timeIntervalSince1970 * 1000))
        let dest = availableFileURL(for: preferredName, suffix: stamp)
        try FileManager.default.moveItem(at: temporary, to: dest)
        return dest
    }

    func reserveDownloadDestination(for fileName: String, itemId: String) -> URL {
        let otherPaths = Set(localFilePaths.filter { $0.key != itemId }.values.map { $0.lowercased() })
            .union(downloadDestinations.values.map { $0.lowercased() })
        let dest: URL
        if let current = localFilePaths[itemId], !otherPaths.contains(current.lowercased()) {
            dest = URL(fileURLWithPath: current)
        } else {
            // Names come from other devices: "." / ".." would point at a directory.
            let last = (fileName as NSString).lastPathComponent
            let safeName = ["", ".", "..", "/"].contains(last) ? itemId : last
            dest = availableFileURL(for: safeName, suffix: String(itemId.prefix(6)))
        }
        downloadDestinations[itemId] = dest.path
        return dest
    }

    private func availableFileURL(for name: String, suffix: String) -> URL {
        let occupied = Set(localFilePaths.values.map { $0.lowercased() })
            .union(downloadDestinations.values.map { $0.lowercased() })
        let dir = downloadsDirectory()
        var dest = dir.appendingPathComponent(name)
        let stem = dest.deletingPathExtension().lastPathComponent
        let ext = dest.pathExtension
        var attempt = 0
        while occupied.contains(dest.path.lowercased()) || FileManager.default.fileExists(atPath: dest.path) {
            attempt += 1
            let base = attempt == 1 ? "\(stem)_\(suffix)" : "\(stem)_\(suffix)_\(attempt)"
            dest = dir.appendingPathComponent(ext.isEmpty ? base : "\(base).\(ext)")
        }
        return dest
    }

    private func makeThumbnailBase64(for fileURL: URL) -> String? {
        guard let src = CGImageSourceCreateWithURL(fileURL as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 256,
        ]
        guard let cgImg = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary) else {
            return nil
        }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, cgImg, [kCGImageDestinationLossyCompressionQuality: 0.78] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return (out as Data).base64EncodedString()
    }
}
