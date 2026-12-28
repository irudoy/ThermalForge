//
//  ProcessCPUSampler.swift
//  ThermalForge
//
//  Measures real per-process CPU usage on macOS via proc_listpids +
//  proc_pidinfo(PROC_PIDTASKINFO) deltas, replacing the broken kinfo_proc
//  p_pctcpu path (which XNU always reports as 0).
//
//  Also provides allocation-light, ObjC-free POSIX timestamp helpers for
//  hot-path logging (no DateFormatter / ISO8601DateFormatter autorelease churn).
//

import Darwin
import Foundation

// MARK: - Fast POSIX Timestamps

enum FastTimestamp {
    /// Format a Date as UTC ISO-8601 ("2026-12-28T12:55:07Z") without Foundation formatters.
    static func iso8601UTC(_ date: Date = Date()) -> String {
        var raw = time_t(date.timeIntervalSince1970)
        var tm = Darwin.tm()
        gmtime_r(&raw, &tm)
        return formatISO8601(year: Int(tm.tm_year) + 1900,
                             month: Int(tm.tm_mon) + 1,
                             day: Int(tm.tm_mday),
                             hour: Int(tm.tm_hour),
                             minute: Int(tm.tm_min),
                             second: Int(tm.tm_sec))
    }

    /// Format a Date as local calendar day ("2026-12-28") without DateFormatter.
    static func localDayKey(_ date: Date = Date()) -> String {
        var raw = time_t(date.timeIntervalSince1970)
        var tm = Darwin.tm()
        localtime_r(&raw, &tm)
        return formatDay(year: Int(tm.tm_year) + 1900,
                         month: Int(tm.tm_mon) + 1,
                         day: Int(tm.tm_mday))
    }

    private static func formatISO8601(year: Int, month: Int, day: Int,
                                      hour: Int, minute: Int, second: Int) -> String {
        var buf = [UInt8](repeating: 0, count: 20)
        write4(&buf, 0, year)
        buf[4] = 0x2D // '-'
        write2(&buf, 5, month)
        buf[7] = 0x2D // '-'
        write2(&buf, 8, day)
        buf[10] = 0x54 // 'T'
        write2(&buf, 11, hour)
        buf[13] = 0x3A // ':'
        write2(&buf, 14, minute)
        buf[16] = 0x3A // ':'
        write2(&buf, 17, second)
        buf[19] = 0x5A // 'Z'
        return String(decoding: buf, as: UTF8.self)
    }

    private static func formatDay(year: Int, month: Int, day: Int) -> String {
        var buf = [UInt8](repeating: 0, count: 10)
        write4(&buf, 0, year)
        buf[4] = 0x2D // '-'
        write2(&buf, 5, month)
        buf[7] = 0x2D // '-'
        write2(&buf, 8, day)
        return String(decoding: buf, as: UTF8.self)
    }

    @inline(__always)
    private static func write2(_ buf: inout [UInt8], _ offset: Int, _ value: Int) {
        let clamped = max(0, min(99, value))
        buf[offset] = UInt8(0x30 + clamped / 10)
        buf[offset + 1] = UInt8(0x30 + clamped % 10)
    }

    @inline(__always)
    private static func write4(_ buf: inout [UInt8], _ offset: Int, _ value: Int) {
        let clamped = max(0, min(9999, value))
        buf[offset] = UInt8(0x30 + (clamped / 1000) % 10)
        buf[offset + 1] = UInt8(0x30 + (clamped / 100) % 10)
        buf[offset + 2] = UInt8(0x30 + (clamped / 10) % 10)
        buf[offset + 3] = UInt8(0x30 + clamped % 10)
    }
}

// MARK: - Process CPU Sampler

public struct ProcessCPUUsage: Equatable, Sendable {
    public let pid: Int32
    public let name: String
    public let cpuPercent: Double

    public init(pid: Int32, name: String, cpuPercent: Double) {
        self.pid = pid
        self.name = name
        self.cpuPercent = cpuPercent
    }
}

/// Computes per-process CPU% from consecutive Mach task CPU time snapshots.
/// The internal PID map is rebuilt from currently-live PIDs on every sample,
/// so memory stays strictly bounded by the live process count.
public final class ProcessCPUSampler {
    private var previousTotals: [pid_t: UInt64] = [:]
    private var currentTotals: [pid_t: UInt64] = [:]
    private var lastSampleUptimeNs: UInt64 = 0
    private var pidBuffer: [pid_t] = []
    private let timebaseNumer: UInt32
    private let timebaseDenom: UInt32

    public init() {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        self.timebaseNumer = info.numer > 0 ? info.numer : 1
        self.timebaseDenom = info.denom > 0 ? info.denom : 1
    }

    /// Clear baseline snapshots so the next sample establishes a fresh baseline.
    public func reset() {
        previousTotals.removeAll(keepingCapacity: true)
        currentTotals.removeAll(keepingCapacity: true)
        lastSampleUptimeNs = 0
    }

    /// Sample top CPU-consuming processes since the previous call.
    /// The very first call establishes the baseline and returns an empty array.
    public func sample(limit: Int = 5, minPercent: Double = 1.0) -> [ProcessCPUUsage] {
        let nowNs = DispatchTime.now().uptimeNanoseconds
        readProcessTotals(into: &currentTotals)
        defer {
            swap(&previousTotals, &currentTotals)
            lastSampleUptimeNs = nowNs
        }

        guard lastSampleUptimeNs > 0, nowNs > lastSampleUptimeNs else {
            return []
        }

        return Self.computeTop(
            previous: previousTotals,
            current: currentTotals,
            elapsedNs: nowNs - lastSampleUptimeNs,
            timebaseNumer: timebaseNumer,
            timebaseDenom: timebaseDenom,
            minPercent: minPercent,
            limit: limit,
            nameForPID: Self.processName(for:)
        )
    }

    /// Format top processes for anomaly logging ("procA(42.1%), procB(12.3%)" or "idle").
    public static func format(_ usages: [ProcessCPUUsage]) -> String {
        guard !usages.isEmpty else { return "idle" }
        var parts: [String] = []
        parts.reserveCapacity(usages.count)
        for u in usages {
            let tenths = Int((u.cpuPercent * 10.0).rounded())
            parts.append("\(u.name)(\(tenths / 10).\(abs(tenths % 10))%)")
        }
        return parts.joined(separator: ", ")
    }

    /// Pure delta calculation, factored out for deterministic unit testing.
    static func computeTop(
        previous: [pid_t: UInt64],
        current: [pid_t: UInt64],
        elapsedNs: UInt64,
        timebaseNumer: UInt32,
        timebaseDenom: UInt32,
        minPercent: Double,
        limit: Int,
        nameForPID: (pid_t) -> String
    ) -> [ProcessCPUUsage] {
        guard elapsedNs > 0, limit > 0, timebaseDenom > 0 else { return [] }

        let scale = Double(timebaseNumer) / Double(timebaseDenom)
        let elapsed = Double(elapsedNs)
        var candidates: [(pid: pid_t, pct: Double)] = []
        candidates.reserveCapacity(16)

        for (pid, total) in current {
            guard pid > 0, let prev = previous[pid], total > prev else { continue }
            let deltaNs = Double(total - prev) * scale
            let pct = (deltaNs / elapsed) * 100.0
            if pct >= minPercent {
                candidates.append((pid, pct))
            }
        }

        guard !candidates.isEmpty else { return [] }
        candidates.sort { $0.pct > $1.pct }

        var result: [ProcessCPUUsage] = []
        result.reserveCapacity(min(limit, candidates.count))
        for item in candidates {
            let name = nameForPID(item.pid)
            guard !name.isEmpty, name != "kernel_task" else { continue }
            result.append(ProcessCPUUsage(pid: item.pid, name: name, cpuPercent: item.pct))
            if result.count == limit { break }
        }
        return result
    }

    private func readProcessTotals(into totals: inout [pid_t: UInt64]) {
        // Unprivileged callers cannot inspect other users' tasks (proc_pidinfo returns EPERM),
        // so filter to the caller's UID to avoid wasted syscalls and kernel-lock tail latency.
        let euid = geteuid()
        let listType: UInt32 = euid == 0 ? UInt32(PROC_ALL_PIDS) : UInt32(PROC_UID_ONLY)
        let typeInfo: UInt32 = euid == 0 ? 0 : euid

        let bytesNeeded = proc_listpids(listType, typeInfo, nil, 0)
        guard bytesNeeded > 0 else {
            totals.removeAll(keepingCapacity: true)
            return
        }

        let targetCount = Int(bytesNeeded) / MemoryLayout<pid_t>.stride + 64
        if pidBuffer.count < targetCount {
            pidBuffer = [pid_t](repeating: 0, count: targetCount)
        }

        let actualBytes = proc_listpids(
            listType,
            typeInfo,
            &pidBuffer,
            Int32(pidBuffer.count * MemoryLayout<pid_t>.stride)
        )
        guard actualBytes > 0 else {
            totals.removeAll(keepingCapacity: true)
            return
        }

        let count = Int(actualBytes) / MemoryLayout<pid_t>.stride
        let keepCapacity = totals.capacity <= max(count * 4, 2048)
        totals.removeAll(keepingCapacity: keepCapacity)
        if totals.capacity < count {
            totals.reserveCapacity(count)
        }

        let infoSize = Int32(MemoryLayout<proc_taskinfo>.stride)
        var info = proc_taskinfo()
        for i in 0..<count {
            let pid = pidBuffer[i]
            guard pid > 0 else { continue }
            let ret = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, infoSize)
            if ret == infoSize {
                totals[pid] = info.pti_total_user &+ info.pti_total_system
            }
        }
    }

    private static func processName(for pid: pid_t) -> String {
        var nameBuf = [CChar](repeating: 0, count: 256)
        let len = proc_name(pid, &nameBuf, UInt32(nameBuf.count))
        if len > 0 {
            return String(cString: nameBuf)
        }
        return ""
    }
}
