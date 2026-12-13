import Foundation
import os

func log(_ category: String, _ message: String) {
    Log.shared.write(category: category, message: message)
}

/// Thread-safe ring-buffered logger writing to `~/Library/Application Support/CastLight/castlight.log` and os_log.
final class Log: ObservableObject, @unchecked Sendable {
    static let shared = Log()

    let logFileURL: URL
    private let lock = NSLock()
    private let osLogger = Logger(subsystem: "app.castlight.CastLight", category: "CastLight")
    private var ring: [String] = []
    private static let maxRing = 400
    private var fileHandle: FileHandle?
    private let formatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss.SSS"
        return df
    }()

    private init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CastLight", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        logFileURL = dir.appendingPathComponent("castlight.log")
        FileManager.default.createFile(atPath: logFileURL.path, contents: nil)
        fileHandle = try? FileHandle(forWritingTo: logFileURL)
        try? fileHandle?.truncate(atOffset: 0)
    }

    deinit {
        try? fileHandle?.close()
    }

    func write(category: String, message: String) {
        let ts = formatter.string(from: Date())
        let line = "\(ts) [\(category)] \(message)"
        osLogger.log("\(line, privacy: .public)")

        lock.lock()
        ring.append(line)
        if ring.count > Self.maxRing { ring.removeFirst(ring.count - Self.maxRing) }
        if let data = (line + "\n").data(using: .utf8) {
            fileHandle?.write(data)
        }
        lock.unlock()
    }

    var recentLines: [String] {
        lock.lock()
        defer { lock.unlock() }
        return ring
    }
}
