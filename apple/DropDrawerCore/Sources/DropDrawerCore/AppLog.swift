import Foundation

/// An on-device log for errors and notable events. It never leaves the phone
/// by itself: the user exports it from Preferences. Home folders, tokens and
/// passwords are masked when written.
public final class AppLog: @unchecked Sendable {
    /// The app-wide log in Application Support/logs.
    public static let shared: AppLog? = {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return AppLog(directory: support.appendingPathComponent("logs", isDirectory: true))
    }()

    /// Native logs kept next to this one (the P2P core writes `p2p.log`).
    public static let nativeLogs = ["p2p.log"]

    public let directory: URL
    private let file: URL
    private let home: String?
    private let maxBytes: Int
    private let clock: () -> Date
    private let lock = NSLock()

    public init(directory: URL, home: String? = NSHomeDirectory(), maxBytes: Int = 512 * 1024,
                clock: @escaping () -> Date = Date.init) {
        self.directory = directory
        file = directory.appendingPathComponent("dropdrawer.log")
        self.home = home
        self.maxBytes = maxBytes
        self.clock = clock
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    public func info(_ message: String) { write("INFO", message) }
    public func warn(_ message: String) { write("WARN", message) }
    public func error(_ message: String) { write("ERROR", message) }

    /// Both files, oldest first.
    public func read() -> String {
        lock.withLock { Self.readPair(file) }
    }

    /// A plain-text report: device details, `details` from the app, then the logs.
    public func report(_ details: [String: String]) -> String {
        var out = "DropDrawer diagnostics\n"
        out += "Created: \(Self.timestamp(clock()))\n"
        let os = ProcessInfo.processInfo.operatingSystemVersion
        out += "OS: ios \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)\n"
        out += "Locale: \(Locale.current.identifier)\n"
        for key in details.keys.sorted() { out += "\(key): \(redact(details[key] ?? ""))\n" }
        out += "\n---- log ----\n" + Self.summary(read())
        for name in Self.nativeLogs {
            let text = Self.readPair(directory.appendingPathComponent(name))
            if !text.isEmpty { out += "\n---- \(name) ----\n" + Self.summary(text) }
        }
        return out
    }

    /// Writes the report to a temporary file for the share sheet.
    public func exportReport(_ details: [String: String]) throws -> URL {
        let stamp = Self.timestamp(clock()).prefix(19).replacingOccurrences(of: ":", with: "-")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("DropDrawer-diagnostics-\(stamp).txt")
        try report(details).write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    // Historical exception and native log messages may include arbitrary
    // paths and secrets. Keep only timestamps, severity and known categories.
    private static func summary(_ text: String) -> String {
        let pattern = #"(?m)^(?:\d{4}-\d{2}-\d{2}T[\d:.]+Z\s+)?(?:INFO|WARN|ERROR|PANIC)\b(?: (?:started|flutter|uncaught|p2p|transfer|websocket|relay|download|upload)\b)?"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return "" }
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
            .map { ns.substring(with: $0.range) + "\n" }.joined()
    }

    /// Masks the home folder, bearer tokens and secret-looking query values.
    public func redact(_ text: String) -> String {
        var out = text
        if let home, home.count > 1 { out = out.replacingOccurrences(of: home, with: "~") }
        out = out.replacingOccurrences(of: #"(?i)(Bearer\s+)[A-Za-z0-9._~+/=-]+"#, with: "$1<redacted>",
                                       options: .regularExpression)
        out = out.replacingOccurrences(of: #"(?i)((?:token|password|passcode|secret|code|key)=)[^&\s"]+"#,
                                       with: "$1<redacted>", options: .regularExpression)
        return out
    }

    private func write(_ level: String, _ message: String) {
        let line = "\(Self.timestamp(clock())) \(level) \(redact(message))\n"
        lock.withLock {
            let fm = FileManager.default
            let size = (try? fm.attributesOfItem(atPath: file.path)[.size] as? Int) ?? 0
            if size > 0, size + line.utf8.count > maxBytes {
                let previous = URL(fileURLWithPath: file.path + ".1")
                try? fm.removeItem(at: previous)
                try? fm.moveItem(at: file, to: previous)
            }
            guard let data = line.data(using: .utf8) else { return }
            if let handle = try? FileHandle(forWritingTo: file) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                try? data.write(to: file)
            }
        }
    }

    private static func readPair(_ file: URL) -> String {
        let previous = URL(fileURLWithPath: file.path + ".1")
        return [previous, file].compactMap { try? String(contentsOf: $0, encoding: .utf8) }.joined()
    }

    private static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    /// Records uncaught Objective-C exceptions before the app terminates.
    /// Swift runtime traps cannot be caught in process.
    public static func installExceptionHandler() {
        NSSetUncaughtExceptionHandler { exception in
            let stack = exception.callStackSymbols.prefix(30).joined(separator: "\n")
            AppLog.shared?.error("uncaught \(exception.name.rawValue): \(exception.reason ?? "")\n\(stack)")
        }
    }
}
