//
//  Logger.swift
//  ThermalForge
//
//  Daily rotating app log to ~/Library/Logs/ThermalForge/
//  One file per day (thermalforge-2026-04-05.log).
//  Auto-deletes files older than 7 days on app launch.
//
//  Running as root (the daemon, or the CLI under sudo) it writes no files: its
//  messages go to the unified log instead (RootLog, public). A file log there
//  would land under root's home, where the user never looks and nothing prunes it.
//

import Darwin
import Foundation
import os

/// The unified-log channel for TFLogger in a process running as root, which in
/// practice is the CLI under sudo (the daemon's own lines go through DaemonLog).
/// Its own subsystem, so a log reader can tell a sudo command from the daemon.
/// Public, like the daemon's log: nothing here needs hiding from the Mac's admin.
enum RootLog {
    static let subsystem = "com.thermalforge.cli"
    static let category = "root"
    private static let logger = Logger(subsystem: subsystem, category: category)

    static func notice(_ message: String) {
        logger.notice("\(message, privacy: .public)")
    }

    static func error(_ message: String) {
        logger.error("\(message, privacy: .public)")
    }
}

public final class TFLogger {
    public static let shared = TFLogger()

    /// Where this process's messages go, decided once from its effective user.
    enum Destination: Equatable {
        /// Daily files in this folder (the app, and the CLI as the user).
        case files(URL)
        /// The unified log only (any process running as root).
        case unifiedLog
    }

    static func destination(euid: uid_t, home: URL) -> Destination {
        euid == 0 ? .unifiedLog : .files(home.appendingPathComponent("Library/Logs/ThermalForge"))
    }

    let destination: Destination
    /// Where root-mode lines go: the unified log. Tests swap it to capture lines
    /// without writing to the Mac's log.
    var unifiedLogSink: (_ line: String, _ isError: Bool) -> Void = { line, isError in
        if isError { RootLog.error(line) } else { RootLog.notice(line) }
    }
    private let logDir: URL
    private let lock = NSLock()
    /// Open file descriptor for the current day's log file (files destination only).
    /// Guarded by `lock`; closed on day rollover, clearAll(), and deinit.
    private var openFD: Int32 = -1
    private var openDayKey: String = ""

    /// How many days of logs to keep. Default 7.
    public var retentionDays: Int = 7

    /// Current day's log file (computed from today's date)
    private var currentLogFile: URL {
        logFile(forDayKey: FastTimestamp.localDayKey())
    }

    private func logFile(forDayKey dayKey: String) -> URL {
        logDir.appendingPathComponent("thermalforge-\(dayKey).log")
    }

    init(euid: uid_t = geteuid(), home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        destination = Self.destination(euid: euid, home: home)
        logDir = home.appendingPathComponent("Library/Logs/ThermalForge")

        // As root, nothing on disk: no folder, no cleanup.
        guard destination != .unifiedLog else { return }

        try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)

        // Clean old logs on startup
        cleanExpiredLogs()
    }

    deinit {
        closeOpenFDLocked()
    }

    // MARK: - Log Categories

    public func fan(_ message: String) {
        write("FAN", message)
    }

    public func profile(_ message: String) {
        write("PROFILE", message)
    }

    public func calibration(_ message: String) {
        write("CALIBRATION", message)
    }

    public func safety(_ message: String) {
        write("SAFETY", message)
    }

    public func daemon(_ message: String) {
        write("DAEMON", message)
    }

    public func error(_ message: String) {
        write("ERROR", message)
    }

    public func info(_ message: String) {
        write("INFO", message)
    }

    /// Write multiple INFO lines in a single lock acquisition and POSIX write().
    public func infoBatch(_ messages: [String]) {
        writeBatch("INFO", messages)
    }

    // MARK: - Writing

    private func write(_ category: String, _ message: String) {
        writeBatch(category, [message])
    }

    private func writeBatch(_ category: String, _ messages: [String], now: Date = Date()) {
        guard !messages.isEmpty else { return }

        guard destination != .unifiedLog else {
            let isError = category == "ERROR"
            for message in messages {
                unifiedLogSink("ThermalForge CLI (root) [\(category)]: \(message)", isError)
            }
            return
        }

        lock.lock()
        defer { lock.unlock() }

        let dayKey = FastTimestamp.localDayKey(now)
        let timestamp = FastTimestamp.iso8601UTC(now)

        var payload = ""
        payload.reserveCapacity(messages.count * 64)
        for message in messages {
            payload += "[\(timestamp)] [\(category)] \(message)\n"
        }

        guard let fd = ensureOpenFDLocked(forDayKey: dayKey, now: now) else { return }
        writeAll(fd: fd, string: payload)
    }

    /// Ensure `openFD` points to a live file for `dayKey`. Reopens on day rollover
    /// (also pruning expired logs) or if the underlying file was unlinked externally.
    private func ensureOpenFDLocked(forDayKey dayKey: String, now: Date) -> Int32? {
        if openFD >= 0 {
            if openDayKey == dayKey {
                var st = stat()
                if fstat(openFD, &st) == 0 && st.st_nlink > 0 {
                    return openFD
                }
            } else {
                // Day rolled over while process stayed alive: rotate and prune old logs.
                closeOpenFDLocked()
                cleanExpiredLogs(referenceDate: now)
            }
            closeOpenFDLocked()
        }

        let file = logFile(forDayKey: dayKey)
        var fd = open(file.path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o644)
        if fd < 0 && errno == ENOENT {
            try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
            fd = open(file.path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o644)
        }
        guard fd >= 0 else { return nil }

        openFD = fd
        openDayKey = dayKey
        return fd
    }

    private func closeOpenFDLocked() {
        if openFD >= 0 {
            close(openFD)
            openFD = -1
        }
        openDayKey = ""
    }

    private func writeAll(fd: Int32, string: String) {
        var utf8 = string
        utf8.withUTF8 { buffer in
            guard let base = buffer.baseAddress else { return }
            var offset = 0
            while offset < buffer.count {
                let n = Darwin.write(fd, base.advanced(by: offset), buffer.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    return
                }
                if n == 0 { return }
                offset += n
            }
        }
    }

    // MARK: - Cleanup

    /// Delete log files older than retentionDays
    func cleanExpiredLogs(referenceDate: Date = Date()) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: logDir, includingPropertiesForKeys: nil) else { return }

        guard let cutoffDate = Calendar.current.date(byAdding: .day, value: -retentionDays, to: referenceDate) else { return }
        let cutoffKey = FastTimestamp.localDayKey(cutoffDate)

        for file in files {
            let name = file.lastPathComponent
            // Match thermalforge-YYYY-MM-DD.log pattern
            guard name.hasPrefix("thermalforge-") && name.hasSuffix(".log") else { continue }
            let dateStr = String(name.dropFirst("thermalforge-".count).dropLast(".log".count))
            guard Self.isValidDayKey(dateStr) else { continue }

            // ISO YYYY-MM-DD lexicographical comparison matches chronological order.
            if dateStr < cutoffKey {
                try? fm.removeItem(at: file)
            }
        }

        // Also clean up the old single-file log if it exists
        let oldLog = logDir.appendingPathComponent("thermalforge.log")
        if fm.fileExists(atPath: oldLog.path) {
            try? fm.removeItem(at: oldLog)
        }
    }

    private static func isValidDayKey(_ s: String) -> Bool {
        let bytes = Array(s.utf8)
        guard bytes.count == 10, bytes[4] == 0x2D, bytes[7] == 0x2D else { return false }
        for i in [0, 1, 2, 3, 5, 6, 8, 9] {
            guard bytes[i] >= 0x30 && bytes[i] <= 0x39 else { return false }
        }
        return true
    }

    /// Delete all log files
    public func clearAll() {
        guard destination != .unifiedLog else { return }
        lock.lock()
        defer { lock.unlock() }
        closeOpenFDLocked()
        try? FileManager.default.removeItem(at: logDir)
        try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
    }

    /// Test seam for day rollover and batched writes at an injected timestamp.
    func writeBatchForTesting(_ category: String, _ messages: [String], now: Date) {
        writeBatch(category, messages, now: now)
    }

    /// Path to today's log file
    public var path: URL { currentLogFile }

    /// Path to log directory
    public var directory: URL { logDir }
}
