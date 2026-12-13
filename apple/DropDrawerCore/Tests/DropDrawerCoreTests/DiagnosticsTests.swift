import Foundation
import Testing
@testable import DropDrawerCore

@Suite("Diagnostics")
struct DiagnosticsTests {
    private func tempDir() -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("applog-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("The log masks the home folder and secrets and includes the P2P log in reports")
    func logRedactsAndReports() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = AppLog(directory: dir, home: "/Users/alice", clock: { Date(timeIntervalSince1970: 0) })
        log.info("saved /Users/alice/Documents/a.pdf")
        log.warn("GET https://x.example/api?token=abc123 failed: Bearer eyJ.x.y")
        try "PANIC [tokio] /Users/alice/x.rs\n".write(to: dir.appendingPathComponent("p2p.log"), atomically: true, encoding: .utf8)

        let text = log.read()
        #expect(text.contains("1970-01-01T00:00:00.000Z INFO saved ~/Documents/a.pdf"))
        #expect(text.contains("token=<redacted>"))
        #expect(text.contains("Bearer <redacted>"))
        #expect(!text.contains("alice"))

        let report = log.report(["App version": "1.0"])
        #expect(report.hasPrefix("DropDrawer diagnostics"))
        #expect(report.contains("App version: 1.0"))
        #expect(report.contains("---- p2p.log ----\nPANIC"))
        #expect(!report.contains("x.rs"))
        #expect(!report.contains("a.pdf"))
        #expect(!report.contains("x.example"))
    }

    @Test("The log keeps one previous file when it grows too large")
    func logRotates() {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = AppLog(directory: dir, maxBytes: 200)
        for i in 0..<20 { log.info("line \(i) \(String(repeating: "x", count: 20))") }
        let names = Set((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
        #expect(names == ["dropdrawer.log", "dropdrawer.log.1"])
        #expect(log.read().contains("line 19"))
    }

    @Test("Transfer reports measure from the first event and send in batches") @MainActor
    func transferReports() async {
        var now = Date(timeIntervalSince1970: 100)
        var sent: [[TransferReport]] = []
        let reporter = TransferReporter(clock: { now }) { sent.append($0) }
        reporter.begin("t1")
        now += 1.5
        reporter.begin("t1")
        reporter.finish(key: "t1", direction: .receive, path: .p2pRelay, outcome: .ok, bytes: 4096)
        reporter.finish(key: "x", direction: .send, path: .cloud, outcome: .failed, bytes: 0,
                        error: URLError(.timedOut))
        await reporter.flush()
        #expect(sent.count == 1)
        #expect(sent[0][0] == TransferReport(direction: "receive", path: "p2p_relay", outcome: "ok",
                                             bytes: 4096, durationMs: 1500, error: nil,
                                             version: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
                                             directBytes: nil, relayBytes: nil, sizeBucket: "lt_1m", platform: "ios"))
        #expect(sent[0][1].error == "timeout")
        #expect(sent[0][1].durationMs == 0)
        #expect(TransferReporter.errorCode(URLError(.notConnectedToInternet)) == "network")
        #expect(TransferReporter.errorCode(NSError(domain: "x", code: 1,
            userInfo: [NSLocalizedDescriptionKey: "/var/mobile/secret.pdf missing"])) == "other")
    }
}
