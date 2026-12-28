//
//  PerformanceHardeningTests.swift
//  ThermalForge
//
//  Unit tests covering performance, memory-hygiene, process-sampling,
//  anomaly-detection, and log-rotation fixes.
//

import Darwin
import Foundation
import Testing

@testable import ThermalForgeCore

@Suite("Process CPU sampler and fast timestamps")
struct ProcessCPUSamplerTests {

    @Test("computeTop calculates CPU% from Mach time deltas, filters, sorts, and caps")
    func computeTopBasic() {
        // 1:1 timebase (1 tick == 1 ns) over a 2-second window (2_000_000_000 ns)
        let prev: [pid_t: UInt64] = [
            10: 1_000_000_000,
            20: 500_000_000,
            30: 2_000_000_000,
            40: 100_000_000,
            50: 0,
        ]
        let curr: [pid_t: UInt64] = [
            10: 1_000_000_000 + 2_400_000_000, // 120% (multi-core)
            20: 500_000_000 + 300_000_000,     // 15%
            30: 2_000_000_000 + 10_000_000,    // 0.5% (below 1% cutoff)
            40: 100_000_000 + 600_000_000,     // 30%, but kernel_task -> excluded
            50: 400_000_000,                   // 20%
            60: 9_999_999_999,                 // new PID with no baseline -> skipped
        ]
        let names: [pid_t: String] = [
            10: "clang",
            20: "swift",
            30: "tiny",
            40: "kernel_task",
            50: "docker",
            60: "newproc",
        ]

        let top = ProcessCPUSampler.computeTop(
            previous: prev,
            current: curr,
            elapsedNs: 2_000_000_000,
            timebaseNumer: 1,
            timebaseDenom: 1,
            minPercent: 1.0,
            limit: 2,
            nameForPID: { names[$0] ?? "" }
        )

        #expect(top.count == 2)
        #expect(top[0].pid == 10)
        #expect(top[0].name == "clang")
        #expect(abs(top[0].cpuPercent - 120.0) < 0.01)
        #expect(top[1].pid == 50)
        #expect(top[1].name == "docker")
        #expect(abs(top[1].cpuPercent - 20.0) < 0.01)
    }

    @Test("computeTop applies Apple Silicon 125/3 Mach timebase scaling")
    func computeTopTimebaseScaling() {
        // 125/3 ns per tick: 24_000_000 ticks == 1_000_000_000 ns == 50% over 2s
        let top = ProcessCPUSampler.computeTop(
            previous: [101: 1_000],
            current: [101: 1_000 + 24_000_000],
            elapsedNs: 2_000_000_000,
            timebaseNumer: 125,
            timebaseDenom: 3,
            minPercent: 1.0,
            limit: 5,
            nameForPID: { _ in "worker" }
        )

        #expect(top.count == 1)
        #expect(abs(top[0].cpuPercent - 50.0) < 0.01)
    }

    @Test("format produces idle on empty list and one-decimal list otherwise")
    func formatTopProcesses() {
        #expect(ProcessCPUSampler.format([]) == "idle")
        let formatted = ProcessCPUSampler.format([
            ProcessCPUUsage(pid: 1, name: "clang", cpuPercent: 123.44),
            ProcessCPUUsage(pid: 2, name: "swift", cpuPercent: 9.96),
        ])
        #expect(formatted == "clang(123.4%), swift(10.0%)")
    }

    @Test("FastTimestamp matches Foundation ISO8601 and local YYYY-MM-DD")
    func fastTimestampMatchesFoundation() {
        let dates = [
            Date(timeIntervalSince1970: 0),
            Date(timeIntervalSince1970: 1_798_462_507),
            Date(),
        ]
        let iso = ISO8601DateFormatter()
        let day = DateFormatter()
        day.dateFormat = "yyyy-MM-dd"

        for d in dates {
            #expect(FastTimestamp.iso8601UTC(d) == iso.string(from: d))
            #expect(FastTimestamp.localDayKey(d) == day.string(from: d))
        }
    }
}

@Suite("Thermal anomaly detector")
struct ThermalAnomalyDetectorTests {

    @Test("Normal 5-9C burst fluctuations do not spam logs")
    func ignoresSubThresholdSwings() {
        var detector = ThermalAnomalyDetector()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let temps: [Float] = [55, 62, 56, 64, 57, 65, 58, 66]

        for (i, temp) in temps.enumerated() {
            let lines = detector.record(
                temp: temp,
                timestamp: "t\(i)",
                processes: "idle",
                fanSummary: "Fan0: 2500 RPM (manual)",
                profileName: "Smart",
                now: t0.addingTimeInterval(Double(i * 2))
            )
            #expect(lines.isEmpty, "Unexpected log at step \(i): \(lines)")
        }
    }

    @Test("Upward instant spike logs once with compact history and respects cooldowns")
    func instantSpikeAndCooldown() {
        var detector = ThermalAnomalyDetector(
            instantThreshold: 10.0,
            sustainedThreshold: 12.0,
            windowSize: 15,
            anomalyCooldown: 30.0,
            historyDumpCooldown: 60.0
        )
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        // Baseline
        _ = detector.record(temp: 50, timestamp: "t0", processes: "idle", fanSummary: "Fan0: 0 RPM (auto)", profileName: "Smart", now: t0)
        _ = detector.record(temp: 51, timestamp: "t1", processes: "idle", fanSummary: "Fan0: 0 RPM (auto)", profileName: "Smart", now: t0.addingTimeInterval(2))

        // +15C instant spike -> logs anomaly + compact history
        let spike1 = detector.record(
            temp: 66,
            timestamp: "t2",
            processes: "clang(95.0%)",
            fanSummary: "Fan0: 3000 RPM (manual)",
            profileName: "Smart",
            now: t0.addingTimeInterval(4)
        )
        #expect(spike1.count == 4) // Instant spike + header + idle (x2) + clang
        #expect(spike1[0].contains("Instant spike: 51.0→66.0°C (+15.0°C in 2s)"))
        #expect(spike1[1].contains("Pre-spike process history (last 6s):"))
        #expect(spike1[2].contains("idle (x2)"))
        #expect(spike1[3].contains("clang(95.0%)"))

        // Second spike 10s later (inside 30s cooldown) -> suppressed
        _ = detector.record(temp: 60, timestamp: "t3", processes: "idle", fanSummary: "Fan0: 3000 RPM (manual)", profileName: "Smart", now: t0.addingTimeInterval(12))
        let suppressed = detector.record(temp: 75, timestamp: "t4", processes: "clang(80.0%)", fanSummary: "Fan0: 3500 RPM (manual)", profileName: "Smart", now: t0.addingTimeInterval(14))
        #expect(suppressed.isEmpty)

        // Third spike at +40s (past 30s anomaly cooldown, still inside 60s history dump cooldown)
        // Step down by 9C (below 10C drop threshold) before spiking +13C
        _ = detector.record(temp: 66, timestamp: "t5", processes: "idle", fanSummary: "Fan0: 3500 RPM (manual)", profileName: "Smart", now: t0.addingTimeInterval(42))
        let spike2 = detector.record(temp: 79, timestamp: "t6", processes: "swift(70.0%)", fanSummary: "Fan0: 4000 RPM (manual)", profileName: "Smart", now: t0.addingTimeInterval(44))
        #expect(spike2.count == 1) // no duplicate history dump yet
        #expect(spike2.first?.contains("suppressed 1 earlier") == true)
    }

    @Test("Cooling drops do not dump pre-spike process history")
    func coolingDropSkipsHistoryDump() {
        var detector = ThermalAnomalyDetector()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        _ = detector.record(temp: 85, timestamp: "t0", processes: "clang(100.0%)", fanSummary: "Fan0: 5000 RPM (manual)", profileName: "Smart", now: t0)
        let drop = detector.record(temp: 70, timestamp: "t1", processes: "idle", fanSummary: "Fan0: 5000 RPM (manual)", profileName: "Smart", now: t0.addingTimeInterval(2))

        #expect(drop.count == 1)
        #expect(drop[0].contains("Instant drop: 85.0→70.0°C (-15.0°C in 2s)"))
    }

    @Test("All-idle process history collapses to a single line")
    func allIdleCollapsesToOneLine() {
        let buffer = (0..<15).map { ThermalAnomalyDetector.Snapshot(timestamp: "t\($0)", processes: "idle") }
        let formatted = ThermalAnomalyDetector.formatProcessHistory(buffer)
        #expect(formatted == ["Pre-spike process history (last 30s): all idle"])
    }

    @Test("Rolling buffers remain strictly bounded over many ticks")
    func buffersStayBounded() {
        var detector = ThermalAnomalyDetector(windowSize: 15)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        for i in 0..<500 {
            _ = detector.record(
                temp: 50 + Float(i % 4),
                timestamp: "t\(i)",
                processes: "idle",
                fanSummary: "Fan0: 0 RPM (auto)",
                profileName: "Silent",
                now: t0.addingTimeInterval(Double(i * 2))
            )
        }
        #expect(detector.tempHistory.count == 15)
        #expect(detector.processBuffer.count == 15)
    }
}

@Suite("TFLogger rotation, batching, and recovery")
struct TFLoggerHardeningTests {

    private func tempHome() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("tf-log-harden-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test("infoBatch writes all lines and preserves format")
    func batchWrite() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }

        let logger = TFLogger(euid: 1000, home: home)
        logger.infoBatch(["line 1", "line 2", "line 3"])

        let contents = try String(contentsOf: logger.path, encoding: .utf8)
        let lines = contents.split(separator: "\n")
        #expect(lines.count == 3)
        #expect(lines[0].contains("[INFO] line 1"))
        #expect(lines[2].contains("[INFO] line 3"))
    }

    @Test("Day rollover rotates to a new file and prunes logs older than retentionDays")
    func rolloverPrunesOldLogs() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }

        let logger = TFLogger(euid: 1000, home: home)
        logger.retentionDays = 7

        // Plant a 10-day-old log file
        let day1 = Date(timeIntervalSince1970: 1_798_000_000) // Dec 2026
        let oldDay = Calendar.current.date(byAdding: .day, value: -10, to: day1)!
        let oldKey = FastTimestamp.localDayKey(oldDay)
        let oldFile = logger.directory.appendingPathComponent("thermalforge-\(oldKey).log")
        try Data("stale\n".utf8).write(to: oldFile)

        // Write on day1 (opens fd for day1)
        logger.writeBatchForTesting("INFO", ["day one"], now: day1)
        #expect(FileManager.default.fileExists(atPath: oldFile.path))

        // Write on day2 (rolls over -> prunes oldFile without process restart)
        let day2 = Calendar.current.date(byAdding: .day, value: 1, to: day1)!
        logger.writeBatchForTesting("INFO", ["day two"], now: day2)
        #expect(!FileManager.default.fileExists(atPath: oldFile.path))

        let day2File = logger.directory.appendingPathComponent("thermalforge-\(FastTimestamp.localDayKey(day2)).log")
        let text = try String(contentsOf: day2File, encoding: .utf8)
        #expect(text.contains("day two"))
    }

    @Test("Logger recovers transparently if its open log file is deleted externally")
    func recoversAfterExternalUnlink() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }

        let logger = TFLogger(euid: 1000, home: home)
        logger.info("before unlink")
        try FileManager.default.removeItem(at: logger.path)

        logger.info("after unlink")
        let text = try String(contentsOf: logger.path, encoding: .utf8)
        #expect(text.contains("after unlink"))
        #expect(!text.contains("before unlink"))
    }
}

@Suite("ThermalStatus peak temperature extraction")
struct ThermalStatusPeakTests {

    @Test("displayPeakTemp and safetyPeakTemp inspect only CPU/GPU keys")
    func peakTempFiltering() {
        let status = ThermalStatus(
            fans: [],
            temperatures: [
                "TH0A": 99.0, // SSD - ignored
                "Tm02": 98.0, // Memory - ignored
                "Tp01": 62.5,
                "Tg05": 68.3,
                "TC0P": 64.0,
            ]
        )
        #expect(status.displayPeakTemp == 68.3)
        #expect(status.safetyPeakTemp == 68.3)

        let empty = ThermalStatus(fans: [], temperatures: ["TH0A": 40.0])
        #expect(empty.displayPeakTemp == nil)
        #expect(empty.safetyPeakTemp == 0)
    }
}

@Suite("FanControl unlock-skip and full-pass retry")
struct FanWriteRetryTests {

    @Test("Skips unlock when fans are already unlocked and writes succeed")
    func skipsUnlockWhenReady() throws {
        var unlockCount = 0
        var written: [Int] = []

        try FanControl.writeTargetsWithUnlockRetry(
            targets: [(0, 3000), (1, 3000)],
            needsUnlock: { false },
            unlock: { unlockCount += 1 },
            writeTarget: { fan, _ in
                written.append(fan)
                return true
            }
        )

        #expect(unlockCount == 0)
        #expect(written == [0, 1])
    }

    @Test("Failure on second fan unlocks once and replays all fans from index 0")
    func midPassFailureReplaysFromZero() throws {
        var unlockCount = 0
        var written: [Int] = []
        var failSecondOnce = true

        try FanControl.writeTargetsWithUnlockRetry(
            targets: [(0, 4000), (1, 4000)],
            needsUnlock: { false },
            unlock: { unlockCount += 1 },
            writeTarget: { fan, _ in
                written.append(fan)
                if fan == 1 && failSecondOnce {
                    failSecondOnce = false
                    return false
                }
                return true
            }
        )

        #expect(unlockCount == 1)
        #expect(written == [0, 1, 0, 1])
    }

    @Test("Does not unlock twice when initial unlock was already performed")
    func noDoubleUnlockWhenInitiallyNeeded() {
        var unlockCount = 0

        #expect(throws: ThermalForgeError.self) {
            try FanControl.writeTargetsWithUnlockRetry(
                targets: [(0, 4000), (1, 4000)],
                needsUnlock: { true },
                unlock: { unlockCount += 1 },
                writeTarget: { fan, _ in fan == 0 }
            )
        }
        #expect(unlockCount == 1)
    }
}

@Suite("FanRampGovernor deadband and ramp integration")
struct FanRampGovernorTests {

    @Test("Integrates sub-deadband ramp ticks smoothly and emits once per deadband step")
    func subDeadbandRampDoesNotStall() {
        var gov = ThermalMonitor.FanRampGovernor()
        let minPct: Float = 0.20
        let rampUp: Float = 0.005 // Smart/Balanced: 5%/s at 100ms tick (half of 1% deadband)

        // First engage sends immediately at minPct
        let first = gov.step(
            targetPct: 0.50, minPct: minPct, maxPct: 1.0,
            rampUpPerTick: rampUp, rampDownPerTick: 0.0025,
            instantEngage: false, fansCurrentlyRunning: false
        )
        #expect(first != nil)
        #expect(abs((first ?? 0) - minPct) < 0.0001)

        // Next 20 ticks (2 seconds at 5%/s = +10%): should advance governedPercent to 0.30
        // and send 10 commands (every 2 ticks = 0.01) instead of stalling or sending all 20.
        var sent: [Float] = []
        for _ in 0..<20 {
            if let pct = gov.step(
                targetPct: 0.50, minPct: minPct, maxPct: 1.0,
                rampUpPerTick: rampUp, rampDownPerTick: 0.0025,
                instantEngage: false, fansCurrentlyRunning: true
            ) {
                sent.append(pct)
            }
        }
        #expect(abs(gov.governedPercent - 0.30) < 0.001)
        #expect(sent.count == 10)
    }

    @Test("Small temperature jitter below 1% deadband sends zero daemon commands")
    func suppressesJitterBelowDeadband() {
        var gov = ThermalMonitor.FanRampGovernor()
        _ = gov.step(
            targetPct: 0.50, minPct: 0.20, maxPct: 1.0,
            rampUpPerTick: 1.0, rampDownPerTick: 1.0,
            instantEngage: true, fansCurrentlyRunning: false
        )

        let jitterTargets: [Float] = [0.504, 0.496, 0.505, 0.495, 0.508, 0.492]
        var sends = 0
        for target in jitterTargets {
            if gov.step(
                targetPct: target, minPct: 0.20, maxPct: 1.0,
                rampUpPerTick: 0.005, rampDownPerTick: 0.0025,
                instantEngage: false, fansCurrentlyRunning: true
            ) != nil {
                sends += 1
            }
        }
        #expect(sends == 0)
    }

    @Test("Top and bottom boundaries always emit even when delta is below deadband")
    func emitsOnExactBoundaries() {
        var gov = ThermalMonitor.FanRampGovernor()
        _ = gov.step(
            targetPct: 0.996, minPct: 0.20, maxPct: 1.0,
            rampUpPerTick: 1.0, rampDownPerTick: 1.0,
            instantEngage: true, fansCurrentlyRunning: false
        )

        // +0.004 reaches exact maxPct=1.0 -> must emit
        let top = gov.step(
            targetPct: 1.0, minPct: 0.20, maxPct: 1.0,
            rampUpPerTick: 0.005, rampDownPerTick: 0.0025,
            instantEngage: false, fansCurrentlyRunning: true
        )
        #expect(top == 1.0)

        // Reset near minPct and step down by 0.004 to exact minPct -> must emit
        gov.reset()
        _ = gov.step(
            targetPct: 0.204, minPct: 0.20, maxPct: 1.0,
            rampUpPerTick: 1.0, rampDownPerTick: 1.0,
            instantEngage: true, fansCurrentlyRunning: false
        )
        let bottom = gov.step(
            targetPct: 0.20, minPct: 0.20, maxPct: 1.0,
            rampUpPerTick: 0.005, rampDownPerTick: 0.005,
            instantEngage: false, fansCurrentlyRunning: true
        )
        #expect(bottom == 0.20)
    }

    @Test("ThermalStatus JSON encoding excludes internal isDetailed flag")
    func thermalStatusJSONUnchanged() throws {
        let status = ThermalStatus(fans: [], temperatures: ["Tp01": 55.0], isDetailed: false)
        let data = try JSONEncoder().encode(status)
        let json = String(decoding: data, as: UTF8.self)
        #expect(!json.contains("isDetailed"))
        #expect(!json.contains("is_detailed"))
        #expect(json.contains("Tp01"))
    }

    @Test("MenuBarTempThrottle delays minor 1-2C jitter to 6s while allowing >=3C swings at 2s")
    func menuBarTempThrottlePolicy() {
        // Equal values never publish
        #expect(!MenuBarTempThrottle.shouldPublishTemperatureChange(from: 70, to: 70, elapsed: 100, useFahrenheit: false))
        // Initial appearance or nil transition publishes immediately
        #expect(MenuBarTempThrottle.shouldPublishTemperatureChange(from: nil, to: 70, elapsed: 0, useFahrenheit: false))
        #expect(MenuBarTempThrottle.shouldPublishTemperatureChange(from: 70, to: nil, elapsed: 0, useFahrenheit: false))

        // Minor 1-2C jitter suppressed below 6s, allowed at >=6s
        #expect(!MenuBarTempThrottle.shouldPublishTemperatureChange(from: 70, to: 71, elapsed: 2.0, useFahrenheit: false))
        #expect(!MenuBarTempThrottle.shouldPublishTemperatureChange(from: 70, to: 72, elapsed: 5.9, useFahrenheit: false))
        #expect(MenuBarTempThrottle.shouldPublishTemperatureChange(from: 70, to: 71, elapsed: 6.0, useFahrenheit: false))

        // Significant >=3C swing suppressed below 2s, allowed at >=2s
        #expect(!MenuBarTempThrottle.shouldPublishTemperatureChange(from: 70, to: 73, elapsed: 1.9, useFahrenheit: false))
        #expect(MenuBarTempThrottle.shouldPublishTemperatureChange(from: 70, to: 73, elapsed: 2.0, useFahrenheit: false))
        #expect(MenuBarTempThrottle.shouldPublishTemperatureChange(from: 70, to: 67, elapsed: 2.0, useFahrenheit: false))

        // Fahrenheit threshold uses 5F (~2.8C)
        #expect(!MenuBarTempThrottle.shouldPublishTemperatureChange(from: 150, to: 154, elapsed: 2.0, useFahrenheit: true))
        #expect(MenuBarTempThrottle.shouldPublishTemperatureChange(from: 150, to: 155, elapsed: 2.0, useFahrenheit: true))
    }
}
