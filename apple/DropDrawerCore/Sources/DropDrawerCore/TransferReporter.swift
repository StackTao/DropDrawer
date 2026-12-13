import Foundation

/// One finished transfer for the server's statistics: no names or paths.
public struct TransferReport: Codable, Sendable, Equatable {
    public let direction: String
    public let path: String
    public let outcome: String
    public let bytes: Int64
    public let durationMs: Int64
    public let error: String?
    public let version: String?
    public let directBytes: Int64?
    public let relayBytes: Int64?
    public let sizeBucket: String
    public let platform: String

    enum CodingKeys: String, CodingKey {
        case direction, path, outcome, bytes, error, platform
        case version
        case directBytes = "direct_bytes"
        case relayBytes = "relay_bytes"
        case sizeBucket = "size_bucket"
        case durationMs = "duration_ms"
    }
}

/// Collects transfer outcomes and sends them in batches to the user's own
/// server. Errors become coarse codes so no file name or message leaves.
@MainActor
public final class TransferReporter {
    public enum Direction: String { case send, receive }
    public enum Path: String { case p2pDirect = "p2p_direct", p2pRelay = "p2p_relay", cloud }
    public enum Outcome: String { case ok, failed, cancelled }

    public static let batchSize = 50
    public static let maxQueued = 200

    private let send: @MainActor ([TransferReport]) async throws -> Void
    private let clock: () -> Date
    private let flushDelay: Duration
    private var started: [String: Date] = [:]
    private var queue: [TransferReport] = []
    private var timer: Task<Void, Never>?
    private var flushing = false

    public init(clock: @escaping () -> Date = Date.init, flushDelay: Duration = .seconds(30),
                send: @escaping @MainActor ([TransferReport]) async throws -> Void) {
        self.clock = clock
        self.flushDelay = flushDelay
        self.send = send
    }

    /// Marks a transfer as started; later calls for the same key are ignored.
    public func begin(_ key: String) {
        if started[key] == nil { started[key] = clock() }
    }

    public func isStarted(_ key: String) -> Bool { started[key] != nil }

    public func finish(key: String, direction: Direction, path: Path, outcome: Outcome, bytes: Int64,
                       directBytes: Int64? = nil, relayBytes: Int64? = nil, error: Error? = nil) {
        let start = started.removeValue(forKey: key)
        let ms = start.map { max(0, Int64(clock().timeIntervalSince($0) * 1000)) } ?? 0
        queue.append(TransferReport(
            direction: direction.rawValue, path: path.rawValue, outcome: outcome.rawValue,
            bytes: max(0, bytes), durationMs: ms,
            error: outcome == .failed ? error.map(Self.errorCode) : nil,
            version: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
            directBytes: directBytes, relayBytes: relayBytes,
            sizeBucket: bytes < 1048576 ? "lt_1m" : bytes < 104857600 ? "lt_100m" : "ge_100m",
            platform: "ios"))
        if queue.count > Self.maxQueued { queue.removeFirst(queue.count - Self.maxQueued) }
        if queue.count >= Self.batchSize {
            Task { await flush() }
        } else if timer == nil {
            let delay = flushDelay
            timer = Task { [weak self] in
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
                await self?.flush()
            }
        }
    }

    /// Sends what is queued; failed batches are dropped (they are statistics).
    public func flush() async {
        timer?.cancel()
        timer = nil
        guard !flushing else { return }
        flushing = true
        defer { flushing = false }
        while !queue.isEmpty {
            let batch = Array(queue.prefix(Self.batchSize))
            queue.removeFirst(batch.count)
            do {
                try await send(batch)
            } catch {
                AppLog.shared?.warn("transfer report not sent: \(Self.errorCode(error))")
            }
        }
    }

    /// Forgets transfers in flight, e.g. after signing out.
    public func reset() {
        started.removeAll()
        queue.removeAll()
        timer?.cancel()
        timer = nil
    }

    /// A short snake_case code for an error, safe to send to the server.
    public nonisolated static func errorCode(_ error: Error) -> String {
        if let url = error as? URLError {
            return url.code == .timedOut ? "timeout" : "network"
        }
        if (error as NSError).domain == NSCocoaErrorDomain { return "file_system" }
        let text = error.localizedDescription.lowercased()
        if text.contains("timed out") || text.contains("timeout") { return "timeout" }
        if text.contains("relay") { return "relay" }
        if text.contains("connection") || text.contains("network") || text.contains("unreachable") {
            return "network"
        }
        if text.contains("hash") || text.contains("mismatch") { return "integrity" }
        if text.contains("401") || text.contains("403") { return "unauthorized" }
        return "other"
    }

    /// Same mapping for error text from the P2P core.
    public nonisolated static func errorCode(message: String) -> String {
        errorCode(NSError(domain: "p2p", code: 0, userInfo: [NSLocalizedDescriptionKey: message]))
    }
}
