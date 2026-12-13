import DropDrawerCore
import SwiftUI
import Sentry
import UIKit
import UserNotifications

final class DropDrawerIOSAppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    /// Set by the app once the store exists, so APNs tokens can be forwarded.
    weak var store: DropDrawerStore?

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        AppLog.installExceptionHandler()
        AppLog.shared?.info("started on iOS")
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    func application(
        _ application: UIApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        let token = deviceToken.map { String(format: "%02x", $0) }.joined()
        #if targetEnvironment(simulator)
        let sandbox = true
        #else
        let profile: Data?
        if let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision") {
            guard let data = try? Data(contentsOf: url) else { return }
            profile = data
        } else {
            profile = nil
        }
        guard let environment = APNsEnvironment.fromProvisioningProfile(profile) else { return }
        let sandbox = environment == .development
        #endif
        Task { await store?.updatePushToken(token, sandbox: sandbox) }
    }

    func application(
        _ application: UIApplication,
        didFailToRegisterForRemoteNotificationsWithError error: Error
    ) {
        // Simulators without push support and unsigned builds end up here; the
        // app keeps working through its WebSocket.
    }

    /// A push sent while the app was in the background can arrive after it resumes.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        BackgroundUploadCoordinator.shared.handleBackgroundEvents(
            identifier: identifier,
            completionHandler: completionHandler
        )
    }
}

@main
struct DropDrawerIOSApp: App {
    @AppStorage("anonymousCrashes") private var anonymousCrashes = false

    private var crashDsn: String? {
        anonymousCrashes && store.isLoggedIn ? store.clientConfig?.sentryDsn : nil
    }

    @UIApplicationDelegateAdaptor(DropDrawerIOSAppDelegate.self) private var appDelegate
    @StateObject private var store = DropDrawerStore(
        storage: SessionStorage(suiteName: SessionStorage.appGroupId)
    )
    @StateObject private var handoff = PasteboardHandoff()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView(store: store)
                .modifier(DrawerWidgetsModifier(store: store))
                .task(id: crashDsn) {
                    if SentrySDK.isEnabled { SentrySDK.close() }
                    guard let dsn = crashDsn, let url = URLComponents(string: dsn),
                          url.scheme == "https", url.host != nil, url.user != nil,
                          url.password == nil, url.query == nil, url.fragment == nil else { return }
                    SentrySDK.start { options in
                        options.dsn = dsn
                        options.sendDefaultPii = false
                        options.enableAutoSessionTracking = false
                        options.enableAutoPerformanceTracing = false
                        options.enableAutoBreadcrumbTracking = false
                        options.enableNetworkTracking = false
                        options.enableAppHangTracking = false
                        options.sendClientReports = false
                        // Build a fresh event. Native stack frames, contexts, tags,
                        // messages and breadcrumbs can contain arbitrary user data.
                        options.beforeSend = { event in
                            guard event.level == .fatal else { return nil }
                            let clean = Event(level: .fatal)
                            clean.message = SentryMessage(formatted: "ios_native_crash")
                            clean.releaseName = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
                            return clean
                        }
                    }
                }
                .alert(
                    String(localized: "加入抽屉？"),
                    isPresented: $handoff.isPresenting,
                    presenting: handoff.pending
                ) { pending in
                    Button(String(localized: "加入")) {
                        Task { await acceptPasteboardHandoff(pending) }
                    }
                    Button(String(localized: "取消"), role: .cancel) {}
                } message: { pending in
                    Text(pending.prompt)
                }
                .task {
                    appDelegate.store = store
                    await store.bootstrap()
                }
                .task(id: store.wantsPushNotifications) {
                    if store.wantsPushNotifications { await registerForPushNotifications() }
                }
                .onChange(of: scenePhase) { newPhase in
                    Task {
                        await store.handleScenePhaseChanged(newPhase)
                        if newPhase == .active {
                            await consumePasteboardShareHandoff()
                        }
                    }
                }
                .onOpenURL { url in
                    Task { await handleIncomingURL(url) }
                }
                .sheet(isPresented: Binding(
                    get: { store.pendingPairing != nil },
                    set: { if !$0 { store.pendingPairing = nil } }
                )) {
                    if let target = store.pendingPairing {
                        ApprovePairingSheet(store: store, scanned: target)
                    }
                }
        }
    }

    private static let pasteboardMetaType = "com.dropdrawer.share.meta"
    private static let pasteboardDataType = "com.dropdrawer.share.data"

    /// Asks once for permission (iOS remembers the answer) and registers with
    /// APNs; the token arrives in the app delegate.
    private func registerForPushNotifications() async {
        let center = UNUserNotificationCenter.current()
        let granted = (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
        guard granted, store.wantsPushNotifications else { return }
        UIApplication.shared.registerForRemoteNotifications()
    }

    private func handleIncomingURL(_ url: URL) async {
        if url.isFileURL {
            guard store.isLoggedIn else {
                store.showToast(String(localized: "请先登录以同步分享的文件"))
                return
            }
            await store.addFiles([url])
        } else if url.scheme?.lowercased() == "dropdrawer", url.host?.lowercased() == "quick-send" {
            UserDefaults.standard.set(true, forKey: "quickSend")
        } else if url.scheme?.lowercased() == "dropdrawer", url.host?.lowercased() == "pair" {
            store.receivePairLink(url)
        } else if url.scheme?.lowercased() == "dropdrawer", url.host?.lowercased() == "team" {
            store.receiveTeamLink(url)
        } else if url.scheme?.lowercased() == "dropdrawer", url.host?.lowercased() == "server" {
            store.receiveServerLink(url)
        } else if url.scheme?.lowercased() == "dropdrawer" {
            await store.consumeSharedAppGroupQueue()
            await consumePasteboardShareHandoff()
        }
    }

    /// Fallback handoff for sideloaded builds whose signing lacks an App Group:
    /// the Share Extension leaves the item on the pasteboard under our own
    /// types. Any app can write those types, so the item is only taken when
    /// it was stamped in the last two minutes, and only after the user says
    /// yes. Checking `contains(pasteboardTypes:)` reads nothing, so it does
    /// not trigger iOS's paste prompt.
    @MainActor
    private func consumePasteboardShareHandoff() async {
        guard store.isLoggedIn, handoff.pending == nil else { return }
        let pb = UIPasteboard.general
        guard pb.contains(pasteboardTypes: [Self.pasteboardMetaType]) else { return }
        let metaData = pb.data(forPasteboardType: Self.pasteboardMetaType)
        let meta = metaData.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: String] }
        let fileData = meta?["kind"] == "file" ? pb.data(forPasteboardType: Self.pasteboardDataType) : nil
        // Used up either way: clear it so it neither stays on the user's
        // pasteboard nor asks again the next time the app comes forward.
        pb.items = []
        guard let meta, let pending = PasteboardHandoff.makePending(meta: meta, fileData: fileData, now: Date())
        else { return }
        handoff.pending = pending
    }

    @MainActor
    private func acceptPasteboardHandoff(_ pending: PasteboardHandoff.Pending) async {
        guard store.isLoggedIn else { return }
        switch pending.content {
        case .text(let text):
            await store.addText(text)
        case .file(let name, let data):
            let staging = FileManager.default.temporaryDirectory
                .appendingPathComponent("dd_pb_\(UUID().uuidString)", isDirectory: true)
            let dest = staging.appendingPathComponent(name)
            do {
                try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
                try data.write(to: dest, options: .atomic)
                await store.addFiles([dest])
            } catch {
                store.showToast(String(localized: "读取分享文件失败"))
            }
            try? FileManager.default.removeItem(at: staging)
        }
    }
}

/// A Share Extension item handed over through the pasteboard, waiting for the
/// user to confirm it.
@MainActor
final class PasteboardHandoff: ObservableObject {
    enum Content {
        case text(String)
        case file(name: String, data: Data)
    }

    struct Pending {
        let content: Content
        let prompt: String
    }

    @Published var pending: Pending?

    var isPresenting: Bool {
        get { pending != nil }
        set { if !newValue { pending = nil } }
    }

    /// Builds the confirmation for a handoff, or nil when it is stale, carries
    /// no timestamp, or holds nothing usable.
    nonisolated static func makePending(meta: [String: String], fileData: Data?, now: Date) -> Pending? {
        // Two minutes, the same as the pasteboard expiry the extension sets.
        let maxAge: TimeInterval = 120
        guard let stamp = meta["ts"].flatMap(TimeInterval.init) else { return nil }
        let age = now.timeIntervalSince1970 - stamp
        guard age >= -10, age <= maxAge else { return nil }

        switch meta["kind"] {
        case "text":
            guard let text = meta["text"],
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { return nil }
            let preview = text.count > 120 ? String(text.prefix(120)) + "…" : text
            return Pending(
                content: .text(text),
                prompt: String(localized: "剪贴板里有一段待加入的文字：\n\(preview)\n\n只有你刚从分享菜单发给 DropDrawer 时才应加入。加入后会同步到你的其他设备。")
            )
        case "file":
            guard let fileData, !fileData.isEmpty else { return nil }
            let rawName = (meta["name"] ?? "")
                .replacingOccurrences(of: "/", with: "_")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let name = (rawName.isEmpty || rawName == "." || rawName == "..")
                ? "shared_\(Int(now.timeIntervalSince1970))"
                : rawName
            return Pending(
                content: .file(name: name, data: fileData),
                prompt: String(localized: "剪贴板里有一个待加入的文件「\(name)」。\n\n只有你刚从分享菜单发给 DropDrawer 时才应加入。加入后会同步到你的其他设备。")
            )
        default:
            return nil
        }
    }
}

private struct RootView: View {
    @ObservedObject var store: DropDrawerStore

    var body: some View {
        Group {
            if store.isLoggedIn {
                MainTabView(store: store)
            } else {
                LoginView(store: store)
            }
        }
        .overlay(alignment: .top) {
            if let message = store.toastMessage {
                ToastBanner(message: message)
                    .padding(.top, 8)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.28), value: store.toastMessage)
    }
}

private struct ToastBanner: View {
    let message: String

    var body: some View {
        Text(message)
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.primary)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.regularMaterial, in: Capsule())
            .shadow(color: .black.opacity(0.12), radius: 12, y: 4)
            .padding(.horizontal, 20)
    }
}
