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

extension DropDrawerStore {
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
        loadCachedE2eeKeysIfNeeded()
        await refreshClientConfig(registerPush: false)
        guard self.api === api else { return }
        startP2P()
        await registerCurrentDevice()
        guard self.api === api else { return }
        await refreshE2ee()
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
        forgetE2eeKeys()
        api = nil
        user = nil
        accountInfo = nil
        deviceId = nil
        devices = []
        items = []
        teams = []
        teamId = nil
        pendingTeamInvite = nil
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
    func removeSessionFiles() {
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
            loadCachedE2eeKeysIfNeeded()
            if !p2pReady {
                startP2P()
                if p2pReady { await registerCurrentDevice() }
                guard self.api === api else { return }
            } else if deviceId == nil {
                await registerCurrentDevice()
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
}
