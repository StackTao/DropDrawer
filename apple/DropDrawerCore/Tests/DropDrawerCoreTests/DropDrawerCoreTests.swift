import Combine
import CryptoKit
import Foundation
import Testing
@testable import DropDrawerCore

private final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    private typealias Handler = (URLRequest) throws -> (HTTPURLResponse, Data)
    private static let handlerLock = NSLock()
    nonisolated(unsafe) private static var handlers: [String: Handler] = [:]

    static func setHandler(
        for host: String, _ handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?
    ) {
        handlerLock.withLock { handlers[host] = handler }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let handler = Self.handlerLock.withLock { request.url?.host.flatMap { Self.handlers[$0] } }
        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private final class StalledPlanProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {}
    override func stopLoading() {}
}

@Suite("DropDrawerCore Tests")
struct DropDrawerCoreTests {
    @Test @MainActor
    func transferCountersOnlyPublishToTheirOwnViews() throws {
        let suite = "test.\(UUID().uuidString)"
        let store = DropDrawerStore(storage: SessionStorage(suiteName: suite, keychainService: suite))
        func sample(_ bytes: Int64, finished: Bool = false) -> TransferProgress {
            TransferProgress(itemId: "file", transferred: bytes, total: 100, speedBps: 0,
                             channel: "cloud", finished: finished)
        }
        store.updateTransfer(sample(0))
        store.updateTransfer(sample(0), outgoingId: "send")
        let incoming = try #require(store.activeTransfers["file"])
        let outgoing = try #require(store.outgoingTransfers["send"])
        var storeChanges = 0
        var incomingChanges = 0
        var outgoingChanges = 0
        let observers = [
            store.objectWillChange.sink { storeChanges += 1 },
            incoming.objectWillChange.sink { incomingChanges += 1 },
            outgoing.objectWillChange.sink { outgoingChanges += 1 },
        ]
        withExtendedLifetime(observers) {
            for bytes in 1...99 { store.updateTransfer(sample(Int64(bytes))) }
            store.updateTransfer(sample(99))
            #expect(storeChanges == 0)
            #expect(incomingChanges == 99)
            #expect(outgoingChanges == 0)
            store.updateTransfer(sample(50), outgoingId: "send")
            #expect(outgoingChanges == 1)
            #expect(storeChanges == 0)
            store.updateTransfer(sample(100, finished: true))
            #expect(storeChanges == 1)
            #expect(store.activeTransfers["file"]?.progress.finished == true)
        }
    }

    @MainActor
    @Test("Login defaults to the official API and preserves a saved server")
    func defaultLoginServer() {
        let suite = "dd-test-default-server-\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let storage = SessionStorage(suiteName: suite, keychainService: suite)
        #expect(DropDrawerStore(storage: storage).serverUrl == "https://drop.stacktao.cn")

        storage.serverUrl = "http://127.0.0.1:8080"
        #expect(DropDrawerStore(storage: storage).serverUrl == "https://drop.stacktao.cn")

        storage.deviceId = "previously-registered-local-device"
        #expect(DropDrawerStore(storage: storage).serverUrl == "http://127.0.0.1:8080")

        storage.serverUrl = "https://self-host.example"
        #expect(DropDrawerStore(storage: storage).serverUrl == "https://self-host.example")
    }

    @MainActor
    @Test("Preferred relay is optional and must be an HTTPS origin")
    func clientRelayConfiguration() throws {
        let decoder = JSONDecoder()
        let legacy = try decoder.decode(ClientConfig.self, from: Data("{}".utf8))
        #expect(legacy.p2pRelayUrl == nil)
        let suite = "relay-test-\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let storage = SessionStorage(suiteName: suite, keychainService: suite)
        storage.customP2pRelayUrl = "https://old.example"
        let store = DropDrawerStore(storage: storage)
        store.clientConfig = legacy
        #expect(store.preferredP2pRelayUrl == "https://old.example")
        store.clientConfig = try decoder.decode(ClientConfig.self, from: Data(
            #"{"account_p2p_relay_url":"https://account.example","p2p_relay_url":"https://account.example"}"#.utf8))
        #expect(store.preferredP2pRelayUrl == "https://account.example")
        store.clientConfig = try decoder.decode(ClientConfig.self, from: Data(
            #"{"account_p2p_relay_url":"","p2p_relay_url":"https://default.example"}"#.utf8))
        #expect(store.customP2pRelayUrl == nil)
        #expect(store.preferredP2pRelayUrl == "https://default.example")

        let configured = try decoder.decode(
            ClientConfig.self,
            from: Data(#"{"p2p_relay_url":"https://relay.example.com:8443"}"#.utf8)
        )
        #expect(DropDrawerStore.validatedP2pRelayUrl(configured.p2pRelayUrl) == "https://relay.example.com:8443")
        #expect(DropDrawerStore.validatedP2pRelayUrl("http://relay.example.com") == nil)
        #expect(DropDrawerStore.validatedP2pRelayUrl("https://relay.example.com/healthz") == nil)
    }

    @Test("APNs routes by signed provisioning, including development-signed Release packages")
    func pushEnvironmentUsesProvisioning() throws {
        for environment in [APNsEnvironment.development, .production] {
            let plist = try PropertyListSerialization.data(
                fromPropertyList: ["Entitlements": ["aps-environment": environment.rawValue]],
                format: .xml,
                options: 0
            )
            let wrapped = Data([0x30, 0x80]) + plist + Data([0x00, 0x00])
            #expect(APNsEnvironment.fromProvisioningProfile(wrapped) == environment)
        }
        #expect(APNsEnvironment.fromProvisioningProfile(nil) == .production)
        #expect(APNsEnvironment.fromProvisioningProfile(Data([0xff])) == nil)
    }


    @Test("DrawerItem decodes server JSON and computes display helpers")
    func decodeDrawerItem() throws {
        let json = """
        {
          "id": "item-1",
          "user_id": "u1",
          "owner_device_id": "d1",
          "owner_device_name": "Studio MacBook Pro.local",
          "owner_online": true,
          "owner_iroh_node_id": "node123",
          "owner_direct_addrs": ["192.168.1.5:4000"],
          "kind": "file",
          "name": "vacation.heic",
          "size": 1572864,
          "mime_type": "image/heic",
          "transfer_mode": "hybrid",
          "storage_backend_name": "Cloudflare R2",
          "cloud_ready": true,
          "created_at": "2026-11-26T02:00:00.123Z"
        }
        """
        let item = try JSONDecoder().decode(DrawerItem.self, from: Data(json.utf8))
        #expect(item.id == "item-1")
        #expect(item.cleanOwnerDeviceName == "Studio MacBook Pro")
        #expect(item.isImage)
        #expect(item.canSaveToPhotos)
        #expect(item.canP2P)
        #expect(formatBytes(item.size) == "1.5 MB")
    }

    @Test("TransferCancelToken notifies all attached listeners once")
    func multiListenerCancelToken() {
        final class Collector: @unchecked Sendable {
            private let lock = NSLock()
            private var values: [Int] = []
            func append(_ v: Int) { lock.withLock { values.append(v) } }
            var snapshot: [Int] { lock.withLock { values } }
        }
        let token = TransferCancelToken()
        let fired = Collector()
        token.attach { fired.append(1) }
        token.attach { fired.append(2) }
        token.cancel()
        token.cancel()
        // Attaching after cancel fires immediately.
        token.attach { fired.append(3) }
        #expect(token.isCancelled)
        #expect(fired.snapshot == [1, 2, 3])
    }

    @Test("WebSocket reducer updates devices and refreshes owner online state")
    @MainActor
    func wsStateReduction() {
        let storage = SessionStorage(suiteName: "test.\(UUID().uuidString)", keychainService: "test.\(UUID().uuidString)")
        let store = DropDrawerStore(storage: storage)

        store.handleWSMessage("""
        {
          "type": "snapshot",
          "payload": {
            "devices": [
              {"id": "d1", "user_id": "u1", "name": "Mac.local", "platform": "macos", "online": false, "direct_addrs": []}
            ],
            "items": [
              {"id": "i1", "user_id": "u1", "owner_device_id": "d1", "owner_device_name": "Mac.local", "owner_online": false, "kind": "file", "name": "demo.pdf", "size": 2048, "transfer_mode": "p2p_only", "cloud_ready": false, "created_at": "2026-11-26T02:00:00Z"}
            ]
          }
        }
        """)
        #expect(store.devices.count == 1)
        #expect(store.items.count == 1)
        #expect(store.items[0].ownerOnline == false)

        store.handleWSMessage("""
        {
          "type": "device_updated",
          "payload": {
            "id": "d1",
            "user_id": "u1",
            "name": "Mac.local",
            "platform": "macos",
            "iroh_node_id": "abc",
            "online": true,
            "direct_addrs": ["10.0.0.2:1234"]
          }
        }
        """)
        #expect(store.devices[0].online == true)
        #expect(store.items[0].ownerOnline == true)
        #expect(store.items[0].canP2P == true)

        store.handleWSMessage("""
        {"type": "item_deleted", "payload": {"item_id": "i1"}}
        """)
        #expect(store.items.isEmpty)
    }

    @Test("Relative time labels are localized")
    func relativeDateLabels() {
        // The test process picks Chinese or English from the machine's languages.
        let now = Date(timeIntervalSince1970: 1_795_660_000)
        #expect(["刚刚", "Just now"].contains(DateParsing.formatRelative(now.addingTimeInterval(-15), now: now)))
        #expect(["1 分钟前", "1 minute ago"].contains(DateParsing.formatRelative(now.addingTimeInterval(-60), now: now)))
        #expect(["7 分钟前", "7 minutes ago"].contains(DateParsing.formatRelative(now.addingTimeInterval(-420), now: now)))
        #expect(["3 小时前", "3 hours ago"].contains(DateParsing.formatRelative(now.addingTimeInterval(-10800), now: now)))
        #expect(["1 小时前", "1 hour ago"].contains(DateParsing.formatRelative(now.addingTimeInterval(-3600), now: now)))
    }

    @Test("Server requests carry the UI language")
    func acceptLanguageMatchesTheUILanguage() {
        #expect(AppLanguage.acceptLanguage == (AppLanguage.isChinese ? "zh-CN" : "en"))
        #expect(AppLanguage.locale.identifier == (AppLanguage.isChinese ? "zh-Hans" : "en"))
    }

    @Test("An inactive scene keeps its last push visibility")
    @MainActor
    func pushVisibilityChangesOnlyOnBackgroundOrActive() async {
        let suite = "test.push-visibility.\(UUID().uuidString)"
        let storage = SessionStorage(suiteName: suite, keychainService: suite)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let store = DropDrawerStore(storage: storage)

        await store.handleScenePhaseChanged(.inactive)
        #expect(store.isPushForeground)
        await store.handleScenePhaseChanged(.active)
        #expect(store.isPushForeground)
        await store.handleScenePhaseChanged(.inactive)
        await store.handleScenePhaseChanged(.background)
        #expect(!store.isPushForeground)
        await store.handleScenePhaseChanged(.inactive)
        #expect(!store.isPushForeground)
        await store.handleScenePhaseChanged(.active)
        #expect(store.isPushForeground)
    }

    @Test("DropDrawerStore restores persisted session synchronously on init to avoid login flash")
    @MainActor
    func synchronousSessionRestore() throws {
        let suite = "test.restore.\(UUID().uuidString)"
        let service = "test.restore.\(UUID().uuidString)"
        let storage = SessionStorage(suiteName: suite, keychainService: service)
        storage.serverUrl = "https://drop.example.com"
        storage.user = UserProfile(id: "u-1", username: "alice")
        storage.token = "jwt-sample-token"

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = root.appendingPathComponent("group/pending_shares")
        let store = DropDrawerStore(storage: storage, documentsRoot: root, shareQueues: [queue])
        let cached = store.downloadsDirectory().appendingPathComponent("cached")
        let inbox = root.appendingPathComponent("Inbox")
        let unrelated = root.appendingPathComponent("unrelated")
        try FileManager.default.createDirectory(at: queue, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        try Data().write(to: cached)
        try Data().write(to: unrelated)
        #expect(store.isLoggedIn == true)
        #expect(store.user?.username == "alice")

        store.logout()
        #expect(store.isLoggedIn == false)
        for url in [cached, inbox, queue] { #expect(!FileManager.default.fileExists(atPath: url.path)) }
        #expect(FileManager.default.fileExists(atPath: unrelated.path))
        UserDefaults.standard.removePersistentDomain(forName: suite)
    }

    @Test("Cancelling a stalled plan releases the request and the download slot")
    @MainActor
    func cancelStalledPlan() async throws {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [StalledPlanProtocol.self]
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel() }
        let suite = "test.plan.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let store = DropDrawerStore(storage: SessionStorage(suiteName: suite, keychainService: suite))
        store.api = APIClient(baseUrl: "https://stall.example.test", session: session)
        store.deviceId = "phone"
        let item = DrawerItem(id: "file", userId: "user", ownerDeviceId: "desktop",
                              name: "file.bin", transferMode: "cloud_cached")
        let download = Task { await store.downloadItem(item) }
        defer { download.cancel() }
        for _ in 0..<100 {
            if !(await session.allTasks).isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let tasks = await session.allTasks
        try #require(tasks.count == 1)
        store.cancelTransfer(for: item.id)
        for _ in 0..<100 where store.activeCancelTokens[item.id] != nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(store.activeCancelTokens[item.id] == nil)
        #expect(store.activeTransfers[item.id] == nil)
        #expect((await session.allTasks).isEmpty)
    }

    @Test("A temporarily empty plan is retried once for a previously online source")
    @MainActor
    func planDuringReconnect() async throws {
        let host = "handoff.example.test"
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel(); StubURLProtocol.setHandler(for: host, nil) }
        let suite = "test.handoff.\(UUID().uuidString)"
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }
        let store = DropDrawerStore(storage: SessionStorage(suiteName: suite, keychainService: suite),
                                    documentsRoot: dir, shareQueues: [])
        store.api = APIClient(baseUrl: "https://\(host)", session: session)
        store.deviceId = "phone"
        store.p2pReady = true
        let item = DrawerItem(id: "file", userId: "user", ownerDeviceId: "desktop",
                              ownerOnline: true, name: "file.bin", size: 4, transferMode: "smart")
        await confirmation(expectedCount: 2) { requested in
            var first = true
            StubURLProtocol.setHandler(for: host) { req in
                let response = try #require(HTTPURLResponse(url: req.url!, statusCode: 200,
                                                           httpVersion: nil, headerFields: nil))
                if req.url?.path == "/copy" { return (response, Data("test".utf8)) }
                try #require(req.url?.path.hasSuffix("/download-plan") == true)
                requested()
                if first {
                    first = false
                    return (response, Data(#"{"item_id":"file"}"#.utf8))
                }
                return (response, Data(#"{"item_id":"file","cloud":{"url":"/copy"}}"#.utf8))
            }
            await store.downloadItem(item)
        }
        let saved = try #require(store.localFilePaths[item.id])
        #expect(try Data(contentsOf: URL(fileURLWithPath: saved)) == Data("test".utf8))
        #expect(store.activeCancelTokens.isEmpty)
    }

    @Test("A reconnect snapshot catches up the open team drawer") @MainActor
    func teamSnapshotCatchUp() async throws {
        let host = "team-snapshot.example.test"
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel(); StubURLProtocol.setHandler(for: host, nil) }
        StubURLProtocol.setHandler(for: host) { req in
            let url = try #require(req.url)
            #expect(url.path == "/api/drawer/items")
            #expect(url.query?.removingPercentEncoding == "space=team:t1")
            let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            return (response, Data(#"[{"id":"new","user_id":"u","owner_device_id":"mac","name":"test.pdf","team_id":"t1"}]"#.utf8))
        }
        let suite = "test.\(UUID().uuidString)"
        let store = DropDrawerStore(storage: SessionStorage(suiteName: suite, keychainService: suite))
        store.api = APIClient(baseUrl: "https://\(host)", session: session)
        store.teamId = "t1"
        store.handleWSMessage(#"{"type":"item_added","payload":{"id":"removed","user_id":"u","owner_device_id":"mac","name":"test.pdf","team_id":"t1"}}"#)
        #expect(store.items.map(\.id) == ["removed"])
        store.handleWSMessage(#"{"type":"snapshot","payload":{"devices":[],"items":[{"id":"personal"}]}}"#)
        for _ in 0..<100 where store.items.first?.id != "new" {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(store.items.map(\.id) == ["new"])
    }

    @Test("A partial cloud response never replaces the destination", arguments: [200, 206])
    func partialCloudDownload(status: Int) async throws {
        let host = "download-\(status).example.test"
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel(); StubURLProtocol.setHandler(for: host, nil) }
        StubURLProtocol.setHandler(for: host) { req in
            let headers = status == 206 ? ["Content-Range": "bytes 0-2/8"] : [:]
            let response = try #require(HTTPURLResponse(url: req.url!, statusCode: status, httpVersion: nil,
                                                       headerFields: headers))
            return (response, Data("abc".utf8))
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let dest = dir.appendingPathComponent("original")
        try Data("original".utf8).write(to: dest)
        let api = APIClient(baseUrl: "https://\(host)", session: session)
        let cloud = CloudDownloadInfo(url: "/file", isDirectUrl: false, backendName: "test")
        await #expect(throws: (any Error).self) {
            _ = try await api.downloadFromCloud(cloud: cloud, destURL: dest, expectedSize: 8)
        }
        #expect(try Data(contentsOf: dest) == Data("original".utf8))
        for body in [Data(), Data("complete".utf8)] {
            StubURLProtocol.setHandler(for: host) { req in
                let response = try #require(HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil))
                return (response, body)
            }
            _ = try await api.downloadFromCloud(cloud: cloud, destURL: dest, expectedSize: Int64(body.count))
            #expect(try Data(contentsOf: dest) == body)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["original"])
    }

    @Test("Cancelled cloud download preserves existing destination file")
    func cancelledDownloadPreservesDestination() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dd-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dest = tempDir.appendingPathComponent("existing.txt")
        try Data("original-content".utf8).write(to: dest)

        let api = APIClient(baseUrl: "http://127.0.0.1:9")
        let token = TransferCancelToken()
        token.cancel()

        do {
            _ = try await api.downloadFromCloud(
                cloud: CloudDownloadInfo(
                    url: "/api/drawer/items/1/download",
                    isDirectUrl: false,
                    backendName: "Local"
                ),
                destURL: dest,
                cancelToken: token
            )
            Issue.record("Expected TransferCancelledError")
        } catch is TransferCancelledError {
            // Expected
        }

        let preserved = try String(contentsOf: dest, encoding: .utf8)
        #expect(preserved == "original-content")
    }

    @Test("Pending cloud uploads persist across restarts and clear on item_deleted or logout")
    @MainActor
    func pendingCloudUploadsLifecycle() throws {
        let suite = "test.pending.\(UUID().uuidString)"
        let service = "test.pending.\(UUID().uuidString)"
        let storage = SessionStorage(suiteName: suite, keychainService: service)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let tempFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("dd-pending-\(UUID().uuidString).bin")
        try Data("hello".utf8).write(to: tempFile)
        defer { try? FileManager.default.removeItem(at: tempFile) }

        storage.pendingCloudUploads = ["item-1": tempFile.path, "item-2": tempFile.path]
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = root.appendingPathComponent("group/pending_shares")
        let store = DropDrawerStore(storage: storage, documentsRoot: root, shareQueues: [queue])
        #expect(store.localFileURL(for: "item-1")?.path == tempFile.path)

        store.handleWSMessage("""
        {"type": "item_deleted", "payload": {"item_id": "item-1"}}
        """)
        #expect(storage.pendingCloudUploads["item-1"] == nil)
        #expect(storage.pendingCloudUploads["item-2"] == tempFile.path)

        store.logout()
        #expect(storage.pendingCloudUploads.isEmpty)
    }

    @Test("uploadItemFile sends content_sha256 and short-circuits on already_cached")
    func uploadAlreadyCachedShortCircuits() async throws {
        let payload = Data("swift-dedup-content-12345".utf8)
        let expectedHash = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()

        let tempFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("dd-dedup-\(UUID().uuidString).bin")
        try payload.write(to: tempFile)
        defer { try? FileManager.default.removeItem(at: tempFile) }

        final class Capture: @unchecked Sendable {
            private let lock = NSLock()
            var planBody: [String: Any]?
            var requestCount = 0
            func record(body: [String: Any]?) {
                lock.withLock {
                    requestCount += 1
                    planBody = body
                }
            }
        }
        let capture = Capture()

        StubURLProtocol.setHandler(for: "drop.example.com") { req in
            let bodyData: Data? = {
                if let direct = req.httpBody { return direct }
                guard let stream = req.httpBodyStream else { return nil }
                stream.open()
                defer { stream.close() }
                var data = Data()
                var buf = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let read = stream.read(&buf, maxLength: buf.count)
                    if read <= 0 { break }
                    data.append(buf, count: read)
                }
                return data
            }()
            let jsonObj = bodyData.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            capture.record(body: jsonObj)

            let resp = HTTPURLResponse(
                url: req.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            let respJson = """
            {
              "strategy": "already_cached",
              "item": {
                "id": "item-dedup",
                "user_id": "u1",
                "owner_device_id": "d1",
                "owner_online": true,
                "owner_direct_addrs": [],
                "kind": "file",
                "name": "sample.bin",
                "size": \(payload.count),
                "transfer_mode": "cloud_cached",
                "storage_backend_id": "local-1",
                "storage_backend_name": "Local",
                "cloud_ready": true,
                "created_at": "2026-11-26T02:00:00Z"
              }
            }
            """
            return (resp, Data(respJson.utf8))
        }
        defer { StubURLProtocol.setHandler(for: "drop.example.com", nil) }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: cfg)
        let api = APIClient(baseUrl: "https://drop.example.com", token: "tok", session: session)

        let item = try await api.uploadItemFile(itemId: "item-dedup", fileURL: tempFile)
        #expect(item.id == "item-dedup")
        #expect(item.cloudReady == true)
        #expect(capture.requestCount == 1)
        #expect(capture.planBody?["content_sha256"] as? String == expectedHash)
        #expect(capture.planBody?["size"] as? Int == payload.count)
    }

    @Test("Google sign-in polling resumes after the network connection drops")
    func googlePollingRetriesConnectionLoss() async throws {
        final class Requests: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0

            func increment() -> Int {
                lock.withLock {
                    count += 1
                    return count
                }
            }
        }

        let requests = Requests()
        let host = "google-auth.example.com"
        StubURLProtocol.setHandler(for: host) { req in
            #expect(req.httpMethod == "POST")
            #expect(req.url?.path == "/api/auth/google/poll")
            let attempt = requests.increment()
            if attempt == 1 { throw URLError(.networkConnectionLost) }
            let response = try #require(HTTPURLResponse(
                url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil
            ))
            let body = #"{"token":"fixture-session","user":{"id":"u1","username":"test"}}"#
            return (response, Data(body.utf8))
        }
        defer { StubURLProtocol.setHandler(for: host, nil) }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel() }
        let api = APIClient(baseUrl: "https://\(host)", session: session)
        let start = GoogleSignInStart(
            url: URL(string: "https://accounts.google.com")!,
            state: "fixture-state",
            pollKey: "fixture-key",
            expiresIn: 300
        )
        let auth = try await api.waitForGoogleSignIn(start: start)
        #expect(auth.token == "fixture-session")
        #expect(auth.user.id == "u1")
        #expect(api.token == auth.token)
    }

    @Test("AuthPublicConfig decodes registration mode, email rules, and enabled providers")
    func decodeAuthPublicConfig() throws {
        let json = """
        {
          "registration_mode": "invite_only",
          "password_login_enabled": true,
          "email_verification_required": true,
          "email_password_reset_enabled": true,
          "providers": [
            {"id": "google", "name": "Google", "kind": "oauth2_oidc", "enabled": true}
          ]
        }
        """
        let cfg = try JSONDecoder().decode(AuthPublicConfig.self, from: Data(json.utf8))
        #expect(cfg.registrationAllowed == true)
        #expect(cfg.inviteCodeRequired == true)
        #expect(cfg.emailVerificationRequired == true)
        #expect(cfg.emailPasswordResetEnabled == true)
        #expect(cfg.googleEnabled == true)
    }

    @Test("AuthPublicConfig decodes optional terms and resolves their link")
    func decodeAuthTerms() throws {
        let json = """
        {"registration_mode": "open", "password_login_enabled": true, "email_verification_required": false,
         "email_password_reset_enabled": false, "providers": [], "terms": {"version": "2026-12", "url": "/terms"}}
        """
        let cfg = try JSONDecoder().decode(AuthPublicConfig.self, from: Data(json.utf8))
        #expect(cfg.terms?.version == "2026-12")
        #expect(cfg.terms?.resolved(server: "https://drawer.example/")?.absoluteString == "https://drawer.example/terms")
        let external = TermsInfo(version: "1", url: "https://legal.example/t")
        #expect(external.resolved(server: "https://drawer.example")?.absoluteString == "https://legal.example/t")
        #expect(TermsInfo(version: "1", url: "javascript:alert(1)").resolved(server: "https://drawer.example") == nil)
        let plain = try JSONDecoder().decode(AuthPublicConfig.self, from: Data("""
        {"registration_mode": "open", "password_login_enabled": true, "email_verification_required": false,
         "email_password_reset_enabled": false, "providers": []}
        """.utf8))
        #expect(plain.terms == nil)
    }

    @Test("ClientConfig reports new terms until this account accepts them") @MainActor
    func clientConfigTermsReacceptance() throws {
        let cfg = try JSONDecoder().decode(ClientConfig.self, from: Data("""
        {"terms": {"version": "v2", "url": "/terms"}, "terms_outdated": true}
        """.utf8))
        #expect(cfg.terms?.version == "v2")
        #expect(cfg.termsOutdated)
        #expect(try JSONDecoder().decode(ClientConfig.self, from: Data("{}".utf8)).termsOutdated == false)

        let suite = "test.\(UUID().uuidString)"
        let store = DropDrawerStore(storage: SessionStorage(suiteName: suite, keychainService: suite))
        store.clientConfig = cfg
        #expect(store.termsToAccept?.version == "v2")
        store.markTermsAccepted("v2")
        #expect(store.termsToAccept == nil)
    }

    @Test("ClientConfig decodes server switches and defaults missing fields to permissive values")
    func decodeClientConfig() throws {
        let json = """
        {
          "server_version": "0.1.6",
          "features": {"share_create_enabled": false, "cloud_upload_enabled": false, "share_requires_passcode": true, "max_share_expires_hours": 72, "disabled_storage_kinds": ["web_dav"]},
          "announcement": {"id": "1700", "level": "warning", "title": "维护", "message": "今晚升级"},
          "min_client_version": "0.1.5"
        }
        """
        let cfg = try JSONDecoder().decode(ClientConfig.self, from: Data(json.utf8))
        #expect(cfg.features.shareCreateEnabled == false)
        #expect(cfg.features.cloudUploadEnabled == false)
        #expect(cfg.features.shareRequiresPasscode == true)
        #expect(cfg.features.maxShareExpiresHours == 72)
        #expect(cfg.features.disabledStorageKinds == ["web_dav"])
        #expect(cfg.announcement?.level == "warning")
        #expect(cfg.minClientVersion == "0.1.5")

        let sparse = try JSONDecoder().decode(ClientConfig.self, from: Data(#"{"features": {}}"#.utf8))
        #expect(sparse.features.shareCreateEnabled == true)
        #expect(sparse.features.cloudUploadEnabled == true)
        #expect(sparse.announcement == nil)
        #expect(sparse.features.disabledStorageKinds.isEmpty)
    }

    @Test("Store gates sharing and remembers the dismissed announcement")
    @MainActor
    func storeAppliesServerPolicy() throws {
        let suite = "dd.tests.policy.\(UUID().uuidString)"
        let storage = SessionStorage(suiteName: suite, keychainService: "dd.tests.\(UUID().uuidString)")
        let store = DropDrawerStore(storage: storage)
        #expect(store.canCreateShares == true)
        #expect(store.canUploadToCloud == true)

        #expect(store.isStorageKindAllowed("web_dav") == true)
        store.clientConfig = ClientConfig(
            features: ClientFeatures(
                shareCreateEnabled: false,
                cloudUploadEnabled: false,
                shareRequiresPasscode: true,
                disabledStorageKinds: ["web_dav"]
            ),
            announcement: ClientAnnouncement(id: "a1", title: "通知")
        )
        #expect(store.canCreateShares == false)
        #expect(store.canUploadToCloud == false)
        #expect(store.shareRequiresPasscode == true)
        #expect(store.isStorageKindAllowed("web_dav") == false)
        #expect(store.isStorageKindAllowed("s3") == true)
        #expect(store.activeAnnouncement?.id == "a1")

        store.dismissAnnouncement()
        #expect(store.activeAnnouncement == nil)
        #expect(storage.dismissedAnnouncementId == "a1")

        store.clientConfig?.announcement = ClientAnnouncement(id: "a2", title: "新的通知")
        #expect(store.activeAnnouncement?.id == "a2")
        UserDefaults.standard.removePersistentDomain(forName: suite)
    }

    @Test("AccountInfo decodes self-service account metadata")
    func decodeAccountInfo() throws {
        let json = """
        {
          "id": "u-1",
          "username": "alice",
          "email": "alice@example.com",
          "email_verified": true,
          "has_password": false,
          "google_linked": true,
          "email_binding_available": true
        }
        """
        let info = try JSONDecoder().decode(AccountInfo.self, from: Data(json.utf8))
        #expect(info.id == "u-1")
        #expect(info.username == "alice")
        #expect(info.email == "alice@example.com")
        #expect(info.emailVerified == true)
        #expect(info.hasPassword == false)
        #expect(info.googleLinked == true)
        #expect(info.emailBindingAvailable == true)
    }

    @Test("Offline share imports remain queued and are removed only after a successful retry", arguments: [false, true])
    @MainActor
    func shareQueueRetries(teamOpen: Bool) async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let queue = root.appendingPathComponent("queue")
        try fm.createDirectory(at: queue, withIntermediateDirectories: true)
        let batch = queue.appendingPathComponent("batch-device-selection")
        try fm.createDirectory(at: batch, withIntermediateDirectories: true)
        let targets = batch.appendingPathComponent(".targets")
        try JSONEncoder().encode(["tablet"]).write(to: targets)
        let text = batch.appendingPathComponent("text_test.ddtext")
        let file = queue.appendingPathComponent("12345678901234_report.txt")
        try Data("note".utf8).write(to: text)
        try Data("file".utf8).write(to: file)
        let suite = UUID().uuidString
        let storage = SessionStorage(suiteName: suite, keychainService: suite)
        defer { storage.clearSession(); UserDefaults.standard.removePersistentDomain(forName: suite) }
        let host = "queue-\(UUID().uuidString.lowercased()).example.test"
        storage.serverUrl = "https://\(host)"
        storage.token = "fixture"
        storage.user = UserProfile(id: "u1", username: "test")
        storage.deviceId = "device"
        storage.dropPolicy = .cloudCached
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel(); StubURLProtocol.setHandler(for: host, nil) }
        let store = DropDrawerStore(storage: storage, documentsRoot: root, shareQueues: [queue], session: session)
        StubURLProtocol.setHandler(for: host) { _ in throw URLError(.notConnectedToInternet) }
        await store.consumeSharedAppGroupQueue()
        #expect(try fm.contentsOfDirectory(atPath: queue.path).count == 2)
        #expect(try fm.contentsOfDirectory(atPath: store.downloadsDirectory().path).isEmpty)
        StubURLProtocol.setHandler(for: host) { req in
            if req.url?.lastPathComponent == "upload-plan" { throw URLError(.notConnectedToInternet) }
            let key = try #require(req.value(forHTTPHeaderField: "Idempotency-Key"))
            #expect(key.count == 64)
            let raw: Any
            if let body = req.httpBody {
                raw = try JSONSerialization.jsonObject(with: body)
            } else {
                let stream = try #require(req.httpBodyStream)
                stream.open()
                defer { stream.close() }
                raw = try JSONSerialization.jsonObject(with: stream)
            }
            let fields = try #require(raw as? [String: Any])
            if fields["kind"] as? String == "text" {
                #expect(fields["target_device_ids"] as? [String] == ["tablet"])
            } else {
                #expect(fields["target_device_ids"] == nil)
            }
            let response = try #require(HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil))
            let data = try JSONSerialization.data(withJSONObject: [
                "id": key, "user_id": "u1", "owner_device_id": "device",
                "kind": "file", "name": "entry", "size": 4, "transfer_mode": "cloud_cached",
                "owner_online": false, "cloud_ready": false, "created_at": "2026-01-01T00:00:00Z",
            ])
            return (response, data)
        }
        store.e2ee.state = E2eeState(enabled: false)
        // A share-extension retry targets the personal drawer, even when a team is open.
        if teamOpen { store.teamId = "team" }
        await store.consumeSharedAppGroupQueue()
        #expect(try fm.contentsOfDirectory(atPath: queue.path).isEmpty)
        #expect(try fm.contentsOfDirectory(atPath: store.downloadsDirectory().path) == ["report.txt"])
        #expect(store.items.count == (teamOpen ? 0 : 2))
        #expect(store.localFilePaths.count == 1)
        store.teamId = nil

        // Never reinterpret unreadable routing metadata as "all devices".
        try fm.createDirectory(at: batch, withIntermediateDirectories: true)
        try Data("broken".utf8).write(to: targets)
        try Data("note".utf8).write(to: text)
        await store.consumeSharedAppGroupQueue()
        #expect(fm.fileExists(atPath: text.path))
        try fm.removeItem(at: batch)

        // Simulate termination after the local copy was indexed but before queue cleanup.
        try Data("file".utf8).write(to: file)
        storage.pendingCloudUploads = [:]
        let restarted = DropDrawerStore(storage: storage, documentsRoot: root, shareQueues: [queue], session: session)
        restarted.e2ee.state = E2eeState(enabled: false)
        await restarted.consumeSharedAppGroupQueue()
        let restored = try #require(restarted.items.first)
        #expect(restarted.items.count == 1)
        #expect(storage.pendingCloudUploads[restored.id] == restarted.localFileURL(for: restored.id)?.path)
        #expect(try fm.contentsOfDirectory(atPath: queue.path).isEmpty)
        #expect(try fm.contentsOfDirectory(atPath: restarted.downloadsDirectory().path) == ["report.txt"])

        // The pasteboard handoff removes its staging file as soon as addFiles returns.
        let handoff = root.appendingPathComponent("handoff.txt")
        let payload = Data("offline handoff".utf8)
        try payload.write(to: handoff)
        StubURLProtocol.setHandler(for: host) { _ in throw URLError(.notConnectedToInternet) }
        await restarted.addFiles([handoff])
        let log = restarted.diagnosticLogs.joined()
        #expect(!log.isEmpty)
        #expect(!log.contains(handoff.lastPathComponent))
        #expect(!log.contains(root.path))
        #expect(!log.contains("deviceId=device"))
        try fm.removeItem(at: handoff)
        let savedHandoff = restarted.downloadsDirectory().appendingPathComponent("handoff.txt")
        #expect(try Data(contentsOf: savedHandoff) == payload)
        #expect(restarted.clearLocalCache() == 0)
        #expect(try Data(contentsOf: savedHandoff) == payload)
        #expect(storage.pendingCloudUploads[restored.id] != nil)
    }

    @Test("A failed refresh and a partial item list preserve this phone's local file")
    @MainActor
    func ownFileSurvivesIncompleteRefresh() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("original.txt")
        try Data("original".utf8).write(to: file)
        let suite = UUID().uuidString
        let storage = SessionStorage(suiteName: suite, keychainService: suite)
        defer { storage.clearSession(); UserDefaults.standard.removePersistentDomain(forName: suite) }
        storage.user = UserProfile(id: "u", username: "tester")
        storage.deviceId = "phone"
        storage.token = "fixture"
        let host = "refresh.example.test"
        storage.serverUrl = "https://" + host
        storage.localFilePaths = ["own": file.path]
        storage.pendingCloudUploads = ["own": file.path]
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel(); StubURLProtocol.setHandler(for: host, nil) }
        let store = DropDrawerStore(storage: storage, documentsRoot: root, shareQueues: [], session: session)
        store.p2pReady = true
        StubURLProtocol.setHandler(for: host) { _ in throw URLError(.notConnectedToInternet) }
        await store.refreshAll()
        #expect(storage.localFilePaths["own"] == file.path)
        #expect(storage.pendingCloudUploads["own"] == file.path)
        store.handleWSMessage(#"{"type":"snapshot","payload":{"items":[]}}"#)
        #expect(storage.pendingCloudUploads["own"] == file.path)
        store.handleWSMessage(#"{"type":"snapshot","payload":{"items":[{"id":"own","user_id":"u","owner_device_id":"phone","kind":"file","name":"original.txt","size":8,"transfer_mode":"hybrid","owner_online":true,"cloud_ready":true,"created_at":"2026-01-01T00:00:00Z"}]}}"#)
        #expect(store.items.first?.ownerDeviceId == store.deviceId)
        #expect(store.localFileURL(for: "own") == file)
        #expect(storage.pendingCloudUploads["own"] == nil)
    }

    @Test("Cache cleanup removes downloaded cloud copies and preserves local originals")
    @MainActor
    func clearDownloadedCloudCopy() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = UUID().uuidString
        let storage = SessionStorage(suiteName: suite, keychainService: suite)
        defer { storage.clearSession(); UserDefaults.standard.removePersistentDomain(forName: suite) }
        storage.user = UserProfile(id: "alice", username: "Alice")
        storage.deviceId = "phone"
        let store = DropDrawerStore(storage: storage, documentsRoot: root, shareQueues: [])
        let dir = store.downloadsDirectory()
        for (name, owner) in [("copy", "desktop"), ("original", "phone")] {
            let file = dir.appendingPathComponent(name)
            try Data(name.utf8).write(to: file)
            store.localFilePaths[name] = file.path
            store.items.append(DrawerItem(id: name, userId: "alice", ownerDeviceId: owner, name: name, cloudReady: true))
        }
        #expect(store.localCacheSizeBytes() == 4)
        #expect(store.clearLocalCache() == 1)
        #expect(store.localCacheSizeBytes() == 0)
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("copy").path))
        #expect(try Data(contentsOf: dir.appendingPathComponent("original")) == Data("original".utf8))
        #expect(storage.localFilePaths == ["original": dir.appendingPathComponent("original").path])
    }

    @Test("Overlapping same-name downloads never select a reserved or existing file")
    @MainActor
    func sameNameDownloadDestinations() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let suite = UUID().uuidString
        let storage = SessionStorage(suiteName: suite, keychainService: suite)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let store = DropDrawerStore(storage: storage, documentsRoot: root, shareQueues: [])
        let dir = store.downloadsDirectory()
        let existing = dir.appendingPathComponent("report_abcdef.txt")
        try Data("keep".utf8).write(to: existing)
        let first = store.reserveDownloadDestination(for: "report.txt", itemId: "abcdef1")
        let second = store.reserveDownloadDestination(for: "report.txt", itemId: "abcdef2")
        #expect(first.lastPathComponent == "report.txt")
        #expect(second != first)
        #expect(second != existing)
        #expect(try Data(contentsOf: existing) == Data("keep".utf8))
    }

    @Test("A late text creation cannot restore an item after sign-out")
    @MainActor
    func lateTextAfterLogout() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = UUID().uuidString
        let storage = SessionStorage(suiteName: suite, keychainService: suite)
        defer { storage.clearSession(); UserDefaults.standard.removePersistentDomain(forName: suite) }
        let host = "late-text.example.test"
        storage.serverUrl = "https://\(host)"
        storage.user = UserProfile(id: "u1", username: "test")
        storage.deviceId = "device"
        storage.token = "fixture"
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel(); StubURLProtocol.setHandler(for: host, nil) }
        let store = DropDrawerStore(storage: storage, documentsRoot: root, shareQueues: [], session: session)
        let signedOut = DispatchSemaphore(value: 0)
        StubURLProtocol.setHandler(for: host) { req in
            let response = try #require(HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil))
            if req.httpMethod == "DELETE" { return (response, Data()) }
            Task { @MainActor in
                store.logout()
                signedOut.signal()
            }
            try #require(signedOut.wait(timeout: .now() + 5) == .success)
            let item = #"{"id":"previous","user_id":"u1","owner_device_id":"device","kind":"text","name":"old","size":3,"transfer_mode":"cloud_cached","owner_online":false,"cloud_ready":true,"created_at":"2026-01-01T00:00:00Z"}"#
            return (response, Data(item.utf8))
        }
        store.e2ee.state = E2eeState(enabled: false)
        store.appendDiagnosticLog("first session")
        store.showToast("private detail")
        #expect(!store.diagnosticLogs.joined().contains("private detail"))
        await store.addText("old")
        await store.pushRequest?.value
        #expect(store.diagnosticLogs.isEmpty)
        #expect(!store.isLoggedIn)
        #expect(store.items.isEmpty)
        #expect(store.toastMessage == nil)
    }

    @Test("Signing out while a file provider is busy keeps the import out of the next session")
    @MainActor
    func signOutDuringFileCoordination() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("report.txt")
        try Data("report".utf8).write(to: source)
        let suite = UUID().uuidString
        let storage = SessionStorage(suiteName: suite, keychainService: suite)
        defer { storage.clearSession(); UserDefaults.standard.removePersistentDomain(forName: suite) }
        storage.user = UserProfile(id: "u1", username: "test")
        storage.deviceId = "device"
        storage.token = "fixture"
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel() }
        let store = DropDrawerStore(storage: storage, documentsRoot: root, shareQueues: [], session: session)

        // An outstanding coordinated write models an iCloud provider that has not delivered its file yet.
        let releaseFile = DispatchSemaphore(value: 0)
        await withCheckedContinuation { (ready: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                NSFileCoordinator().coordinate(writingItemAt: source, options: [], error: nil) { _ in
                    ready.resume()
                    #expect(releaseFile.wait(timeout: .now() + 5) == .success)
                }
            }
        }
        let observer = store.$pendingDrops.first { !$0.isEmpty }.sink { _ in
            Task { @MainActor in
                store.logout()
                releaseFile.signal()
            }
        }
        defer { observer.cancel() }
        await store.addFiles([source])
        await store.pushRequest?.value
        #expect(!store.isLoggedIn)
        #expect(store.items.isEmpty && store.pendingDrops.isEmpty && store.diagnosticLogs.isEmpty)
        #expect(try fm.contentsOfDirectory(atPath: store.downloadsDirectory().path).isEmpty)
        #expect(try Data(contentsOf: source) == Data("report".utf8))
    }

    @Test("Share queue names lose the extension's timestamp prefix")
    func queuedNamesAreRestored() {
        #expect(DropDrawerStore.queuedOriginalName("17000000000001234_photo_1.jpg") == "photo_1.jpg")
        #expect(DropDrawerStore.queuedOriginalName("image_1700000000000.jpg") == nil)
        #expect(DropDrawerStore.queuedOriginalName("2024_report.pdf") == nil)
    }

    @Test("Saved paths from an old app container point into the current one")
    func pathsFollowTheContainer() throws {
        let fm = FileManager.default
        let docs = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let file = docs.appendingPathComponent("dd-relocate-\(UUID().uuidString).txt")
        try fm.createDirectory(at: docs, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: file)
        defer { try? fm.removeItem(at: docs) }
        let stale = "/var/mobile/Containers/Data/Application/OLD-UUID/Documents/\(file.lastPathComponent)"
        #expect(DropDrawerStore.relocatedToCurrentContainer(stale, documentsRoot: docs) == file.path)
        #expect(DropDrawerStore.relocatedToCurrentContainer("/nowhere/x") == "/nowhere/x")
    }

    @Test("Only files inside Documents/Inbox count as iOS hand-over copies")
    func documentsInboxDetection() {
        let inbox = DropDrawerStore.documentsInboxDirectory()
        let docs = inbox.deletingLastPathComponent()
        #expect(DropDrawerStore.isInDocumentsInbox(inbox.appendingPathComponent("report.pdf")))
        #expect(DropDrawerStore.isInDocumentsInbox(inbox.appendingPathComponent("sub/a.txt")))
        #expect(!DropDrawerStore.isInDocumentsInbox(docs.appendingPathComponent("report.pdf")))
        #expect(!DropDrawerStore.isInDocumentsInbox(docs.appendingPathComponent("Inbox-old/report.pdf")))
        #expect(!DropDrawerStore.isInDocumentsInbox(URL(fileURLWithPath: "/tmp/Inbox/report.pdf")))
    }

    @Test("App Group candidates prefer provisioning entitlements and sideload bundle IDs")
    func appGroupCandidatesFollowProvisioningProfile() {
        let profile = """
        CMS-HEADER
        <plist version="1.0"><dict><key>Entitlements</key><dict>
        <key>com.apple.security.application-groups</key>
        <array>
          <string>group.com.custom.resigned</string>
          <string>group.*</string>
        </array>
        </dict></dict></plist>
        CMS-FOOTER
        """
        let candidates = SessionStorage.candidateAppGroupIds(
            provisioningProfile: Data(profile.utf8),
            bundleIdentifier: "com.custom.dropdrawer.ShareExtension"
        )
        #expect(candidates == [
            "group.com.custom.resigned",
            "group.com.dropdrawer.shared",
            "group.com.custom.dropdrawer",
            "group.com.custom.dropdrawer.shared",
        ])
    }

    @Test("TransferSpeedMeter estimates throughput and TransferProgress formats summary")
    func transferSpeedMeterAndProgressSummary() {
        var meter = TransferSpeedMeter(now: 100.0)
        // Initial burst after 0.2s gives a non-zero estimate immediately.
        let initial = meter.sample(bytes: 512 * 1024, now: 100.2)
        #expect(initial > 0)

        // Windowed sample at +0.5s smooths toward 2 MB/s.
        let sustained = meter.sample(bytes: 1_536 * 1024, now: 100.7)
        #expect(sustained > 1_000_000)

        let dl = TransferProgress(
            itemId: "i1",
            transferred: 5 * 1024 * 1024,
            total: 10 * 1024 * 1024,
            speedBps: 2 * 1024 * 1024,
            channel: "cloud",
            finished: false
        )
        #expect(dl.speedLabel == "2.0 MB/s")
        #expect(dl.progressSummary == "50% · 2.0 MB/s")

        let waiting = TransferProgress(
            itemId: "i1",
            transferred: 10 * 1024 * 1024,
            total: 10 * 1024 * 1024,
            speedBps: 2 * 1024 * 1024,
            channel: "upload",
            finished: false,
            awaitingUploadConfirmation: true
        )
        #expect(waiting.speedLabel == nil)
        #expect(waiting.progressSummary == nil)
    }

    @Test("A delayed item_added leaves the next same-named import pending")
    @MainActor
    func wsItemAddedPreservesOtherPendingDrop() {
        let suite = "test.pending-dedup.\(UUID().uuidString)"
        let storage = SessionStorage(suiteName: suite, keychainService: suite)
        storage.deviceId = "dev-self"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let store = DropDrawerStore(storage: storage)
        let next = PendingDrop(name: "clip.mp4")
        store.pendingDrops = [next]

        store.handleWSMessage("""
        {"type": "item_added", "payload": {"id": "i-clip", "user_id": "u1", "owner_device_id": "dev-self", "owner_online": true, "kind": "file", "name": "clip.mp4", "size": 1024, "transfer_mode": "hybrid", "cloud_ready": false, "created_at": "2026-11-29T00:00:00Z"}}
        """)

        #expect(store.pendingDrops == [next])
        #expect(store.items.map(\.id) == ["i-clip"])
    }
}
