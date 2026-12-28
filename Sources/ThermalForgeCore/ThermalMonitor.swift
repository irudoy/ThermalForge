//
//  ThermalMonitor.swift
//  ThermalForge
//
//  Polling engine that reads temperatures and applies fan profiles.
//
//  Dual-cadence design:
//  - Thermal tick (100ms): read temps, calculate curve, apply ramp governor, write fan speed
//  - Monitor tick (2s): process capture, anomaly detection, history logging
//

import Darwin
import Foundation

// MARK: - Fan Commands

public enum FanCommand: Equatable {
    case setMax
    case setRPM(Float)
    case setFan(index: Int, rpm: Float)
    case resetAuto

    /// A hold keeps fans at a manual setting (so an unsupervised one-shot could
    /// be reverted by the watchdog); resetAuto hands control back and isn't held.
    public var isHold: Bool {
        switch self {
        case .setMax, .setRPM, .setFan: return true
        case .resetAuto: return false
        }
    }

    /// Per-fan commands need the 0.1.5 `setfan` socket verb; older daemons
    /// reject them, so the router must version-gate and fall back to direct SMC.
    public var isPerFan: Bool {
        if case .setFan = self { return true }
        return false
    }
}

// MARK: - Monitor State

public enum MonitorState: Equatable {
    case idle
    case active(profileName: String)
    case safetyOverride
}

// MARK: - Anomaly Detection

/// Pure, bounded anomaly detector for the 2-second monitor cadence.
/// Keeps spike detection useful while avoiding log floods:
/// - higher thresholds calibrated for Apple Silicon per-core burst swings
/// - cooldowns on repeated anomaly lines and pre-spike process dumps
/// - pre-spike process history dumped ONLY on upward spikes (never cooling drops)
/// - compact RLE collapsing for consecutive "idle" snapshots
public struct ThermalAnomalyDetector {
    public struct Snapshot: Equatable {
        public let timestamp: String
        public let processes: String

        public init(timestamp: String, processes: String) {
            self.timestamp = timestamp
            self.processes = processes
        }
    }

    public let instantThreshold: Float
    public let sustainedThreshold: Float
    public let windowSize: Int
    public let anomalyCooldown: TimeInterval
    public let historyDumpCooldown: TimeInterval

    private(set) var tempHistory: [Float] = []
    private(set) var processBuffer: [Snapshot] = []
    private var lastInstantLogTime: Date?
    private var lastSustainedLogTime: Date?
    private var lastHistoryDumpTime: Date?
    private var suppressedInstantCount = 0
    private var suppressedSustainedCount = 0

    public init(
        instantThreshold: Float = 10.0,
        sustainedThreshold: Float = 12.0,
        windowSize: Int = 15,
        anomalyCooldown: TimeInterval = 30.0,
        historyDumpCooldown: TimeInterval = 60.0
    ) {
        self.instantThreshold = instantThreshold
        self.sustainedThreshold = sustainedThreshold
        self.windowSize = max(2, windowSize)
        self.anomalyCooldown = anomalyCooldown
        self.historyDumpCooldown = historyDumpCooldown
    }

    /// Record one monitor-cadence reading and return log lines to emit (empty if normal or cooled down).
    public mutating func record(
        temp: Float,
        timestamp: String,
        processes: String,
        fanSummary: String,
        profileName: String,
        now: Date,
        suppressLogging: Bool = false
    ) -> [String] {
        processBuffer.append(Snapshot(timestamp: timestamp, processes: processes))
        if processBuffer.count > windowSize {
            processBuffer.removeFirst(processBuffer.count - windowSize)
        }

        var lines: [String] = []
        var upwardSpikeLogged = false

        if !suppressLogging {
            // Tier 1: instant swing between consecutive 2s readings
            if let prevTemp = tempHistory.last {
                let instantDelta = temp - prevTemp
                if abs(instantDelta) >= instantThreshold {
                    if canEmit(last: lastInstantLogTime, now: now, cooldown: anomalyCooldown) {
                        let direction = instantDelta > 0 ? "spike" : "drop"
                        let suppressedNote = suppressedInstantCount > 0
                            ? " (suppressed \(suppressedInstantCount) earlier)"
                            : ""
                        lines.append(
                            "Instant \(direction): \(Self.fmt1(prevTemp))→\(Self.fmt1(temp))°C " +
                            "(\(Self.fmtSigned1(instantDelta))°C in 2s) | " +
                            "\(fanSummary) | Profile: \(profileName)\(suppressedNote)"
                        )
                        lastInstantLogTime = now
                        suppressedInstantCount = 0
                        if instantDelta > 0 { upwardSpikeLogged = true }
                    } else {
                        suppressedInstantCount += 1
                    }
                }
            }

            // Tier 2: sustained swing over the rolling window (30s)
            if tempHistory.count >= windowSize, let oldest = tempHistory.first {
                let sustainedDelta = temp - oldest
                if abs(sustainedDelta) >= sustainedThreshold {
                    if canEmit(last: lastSustainedLogTime, now: now, cooldown: anomalyCooldown) {
                        let direction = sustainedDelta > 0 ? "spike" : "drop"
                        let suppressedNote = suppressedSustainedCount > 0
                            ? " (suppressed \(suppressedSustainedCount) earlier)"
                            : ""
                        lines.append(
                            "Sustained \(direction): \(Self.fmt1(oldest))→\(Self.fmt1(temp))°C " +
                            "(\(Self.fmtSigned1(sustainedDelta))°C in \(windowSize * 2)s) | " +
                            "\(fanSummary) | Profile: \(profileName)\(suppressedNote)"
                        )
                        lastSustainedLogTime = now
                        suppressedSustainedCount = 0
                        if sustainedDelta > 0 { upwardSpikeLogged = true }
                    } else {
                        suppressedSustainedCount += 1
                    }
                    tempHistory.removeAll(keepingCapacity: true)
                }
            }

            // Dump pre-spike process history ONLY on upward spikes, rate-limited by historyDumpCooldown.
            if upwardSpikeLogged && canEmit(last: lastHistoryDumpTime, now: now, cooldown: historyDumpCooldown) {
                lines.append(contentsOf: Self.formatProcessHistory(processBuffer))
                lastHistoryDumpTime = now
            }
        }

        tempHistory.append(temp)
        if tempHistory.count > windowSize {
            tempHistory.removeFirst(tempHistory.count - windowSize)
        }

        return lines
    }

    /// Format the rolling process buffer compactly:
    /// - one line when all entries are "idle"
    /// - RLE-collapsed runs for consecutive "idle" entries when active entries exist
    static func formatProcessHistory(_ buffer: [Snapshot]) -> [String] {
        guard !buffer.isEmpty else { return [] }
        let spanSec = buffer.count * 2
        if buffer.allSatisfy({ $0.processes == "idle" }) {
            return ["Pre-spike process history (last \(spanSec)s): all idle"]
        }

        var out: [String] = ["Pre-spike process history (last \(spanSec)s):"]
        var i = 0
        while i < buffer.count {
            let entry = buffer[i]
            if entry.processes == "idle" {
                var j = i + 1
                while j < buffer.count && buffer[j].processes == "idle" { j += 1 }
                let runLength = j - i
                if runLength == 1 {
                    out.append("  \(entry.timestamp): idle")
                } else {
                    out.append("  \(entry.timestamp)..\(buffer[j - 1].timestamp): idle (x\(runLength))")
                }
                i = j
            } else {
                out.append("  \(entry.timestamp): \(entry.processes)")
                i += 1
            }
        }
        return out
    }

    private func canEmit(last: Date?, now: Date, cooldown: TimeInterval) -> Bool {
        guard let last else { return true }
        return now.timeIntervalSince(last) >= cooldown
    }

    private static func fmt1(_ value: Float) -> String {
        let tenths = Int((value * 10).rounded())
        let sign = tenths < 0 ? "-" : ""
        let mag = abs(tenths)
        return "\(sign)\(mag / 10).\(mag % 10)"
    }

    private static func fmtSigned1(_ value: Float) -> String {
        let tenths = Int((value * 10).rounded())
        let sign = tenths >= 0 ? "+" : "-"
        let mag = abs(tenths)
        return "\(sign)\(mag / 10).\(mag % 10)"
    }
}

// MARK: - Thermal Monitor

public final class ThermalMonitor {
    private let fanControl: FanControl
    private var timer: DispatchSourceTimer?
    private let queue = DispatchQueue(
        label: "com.thermalforge.monitor",
        autoreleaseFrequency: .workItem
    )
    /// Offloads 2-second process sampling and anomaly logging off the 100ms fan control queue
    /// so occasional proc_pidinfo tail latency never stalls fan ticks.
    private let monitorQueue = DispatchQueue(
        label: "com.thermalforge.monitor.anomaly",
        qos: .utility,
        autoreleaseFrequency: .workItem
    )
    private let monitorInFlightLock = NSLock()
    private var monitorInFlight = false

    public private(set) var activeProfile: FanProfile
    public private(set) var state: MonitorState = .idle
    public private(set) var latestStatus: ThermalStatus?

    // MARK: - Tick Timing

    /// Thermal tick interval in seconds. Fan control runs at this rate.
    private let tickInterval: Float

    /// Monitor cadence: process capture + anomaly detection every N thermal ticks.
    /// At 100ms thermal tick, 20 × 0.1s = 2 seconds.
    private static let monitorCadence = 20

    /// UI update cadence: onUpdate fires every N thermal ticks.
    /// At 100ms thermal tick, 5 × 0.1s = 500ms — smooth UI without excessive redraws.
    private static let uiUpdateCadence = 5

    private var tickCounter = 0

    // MARK: - Fan State

    /// Integrates ramp rates cleanly on every 100ms tick while gating daemon IPC writes
    /// behind a 1% (~55-60 RPM) deadband so minor temperature jitter doesn't spam sockets.
    struct FanRampGovernor {
        static let sendDeadband: Float = 0.01

        private(set) var governedPercent: Float = 0
        private(set) var lastSentPercent: Float = 0

        mutating func reset() {
            governedPercent = 0
            lastSentPercent = 0
        }

        mutating func forceMax() {
            governedPercent = 1.0
            lastSentPercent = 1.0
        }

        mutating func step(
            targetPct: Float,
            minPct: Float,
            maxPct: Float,
            rampUpPerTick: Float,
            rampDownPerTick: Float,
            instantEngage: Bool,
            fansCurrentlyRunning: Bool
        ) -> Float? {
            let effectiveMaxPct = max(maxPct, minPct)
            let clampedTarget = min(max(targetPct, minPct), effectiveMaxPct)
            if !fansCurrentlyRunning {
                // Fans physically jump from 0 to at least minRPM on engage; start ramp
                // integration from minPct (or immediately maxPct when instantEngage).
                governedPercent = instantEngage ? clampedTarget : min(clampedTarget, max(minPct, governedPercent))
            } else if clampedTarget > governedPercent {
                governedPercent = instantEngage
                    ? clampedTarget
                    : min(clampedTarget, governedPercent + rampUpPerTick)
            } else if clampedTarget < governedPercent {
                governedPercent = max(clampedTarget, governedPercent - rampDownPerTick)
            }

            let atTopBoundary = governedPercent >= effectiveMaxPct && lastSentPercent < effectiveMaxPct
            let atBottomBoundary = governedPercent <= minPct && lastSentPercent > minPct
            let shouldSend = !fansCurrentlyRunning
                || abs(governedPercent - lastSentPercent) >= Self.sendDeadband - 1e-5
                || atTopBoundary
                || atBottomBoundary

            guard shouldSend else { return nil }
            lastSentPercent = governedPercent
            return governedPercent
        }
    }

    private var rampGovernor = FanRampGovernor()
    private var fansCurrentlyRunning = false
    private var sustainedAboveCount = 0
    /// When false (menu bar popover closed), 100ms control ticks read only CPU/GPU
    /// sensors and skip auxiliary sensors and per-tick fan RPM reads (fans are still
    /// sampled every 2s for anomaly logs).
    private var detailedPolling = true

    /// Toggle full sensor/fan polling (enable while popover UI is visible).
    /// Enabling immediately emits a fresh full status snapshot so the UI never displays stale values.
    public func setDetailedPolling(_ enabled: Bool) {
        queue.async { [self] in
            let wasDetailed = detailedPolling
            detailedPolling = enabled
            if enabled && !wasDetailed, let full = try? fanControl.status() {
                latestStatus = full
                onUpdate?(full, activeProfile, state)
            }
        }
    }

    // MARK: - Smart Profile State

    private var tempHistory: [Float] = []

    // MARK: - Anomaly Detection & Process Sampler

    private var anomalyDetector = ThermalAnomalyDetector()
    private let processSampler = ProcessCPUSampler()
    private var isCalibrating = false

    /// Call this to suppress anomaly logging during calibration
    public func setCalibrating(_ value: Bool) {
        queue.async { self.isCalibrating = value }
    }
    private var calibration: CalibrationData? = {
        guard let data = CalibrationData.load() else { return nil }
        if let error = data.validationError {
            TFLogger.shared.error("Calibration data rejected: \(error)")
            return nil
        }
        return data
    }()

    /// Called on UI update cadence (every 500ms) with updated status
    public var onUpdate: ((ThermalStatus, FanProfile, MonitorState) -> Void)?
    /// Called when a fan command needs to be executed (may require privilege)
    public var onFanCommand: ((FanCommand) throws -> Void)?

    public init(fanControl: FanControl, profile: FanProfile = .silent) {
        self.fanControl = fanControl
        self.activeProfile = profile
        self.tickInterval = 0.1
    }

    // MARK: - Lifecycle

    public func start(interval: TimeInterval = 0.1) {
        stop()

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: interval)
        timer.setEventHandler { [weak self] in
            autoreleasepool {
                self?.tick()
            }
        }
        timer.resume()
        self.timer = timer
    }

    public func stop() {
        timer?.cancel()
        timer = nil
    }

    /// Update the active profile.
    public func switchProfile(_ profile: FanProfile) {
        queue.async { [self] in
            activeProfile = profile
            rampGovernor.reset()
            fansCurrentlyRunning = false
            sustainedAboveCount = 0
            tickCounter = 0

            if profile.id == "smart" {
                // Reset Smart state and reload calibration data
                tempHistory.removeAll()
                let loaded = CalibrationData.load()
                if let error = loaded?.validationError {
                    TFLogger.shared.error("Calibration data rejected on reload: \(error)")
                    calibration = nil
                } else {
                    calibration = loaded
                }
            }

            state = .idle
        }
    }

    // MARK: - Polling

    private func tick() {
        let isMonitorTick = (tickCounter % Self.monitorCadence == 0)
        let status: ThermalStatus?
        if detailedPolling {
            status = try? fanControl.status()
        } else {
            status = try? fanControl.controlStatus(
                includeFans: isMonitorTick,
                includeAuxiliaryTemps: false
            )
        }
        guard let status else { return }
        latestStatus = status

        // Peak CPU (TC/Tp) + GPU (TG/Tg) — the shared safety-floor sensor extraction,
        // so the client monitor and the daemon's floor read the identical value.
        let maxTemp = status.safetyPeakTemp

        // Monitor cadence: process capture + anomaly detection (every 2 seconds),
        // dispatched off the 100ms control queue so process sampling never stalls fan ticks.
        if isMonitorTick {
            scheduleMonitorTick(
                status: status,
                maxTemp: maxTemp,
                profileName: activeProfile.name,
                calibrating: isCalibrating
            )
        }

        // Safety override: any sensor > 95°C
        if maxTemp >= FanProfile.safetyTempThreshold {
            if state != .safetyOverride {
                applyCommand(.setMax)
                state = .safetyOverride
                fansCurrentlyRunning = true
                rampGovernor.forceMax()
                TFLogger.shared.safety("Override triggered: \(String(format: "%.1f", maxTemp))°C — fans maxed")
            }
            if tickCounter % Self.uiUpdateCadence == 0 {
                onUpdate?(status, activeProfile, state)
            }
            tickCounter += 1
            return
        }

        // Clear safety override with hysteresis
        if state == .safetyOverride
            && maxTemp < FanProfile.safetyTempThreshold - FanProfile.hysteresisDegrees
        {
            state = .idle
        }

        // Sustained trigger: track consecutive ticks above start threshold.
        // Per-profile duration — converted to tick count at runtime.
        let startThreshold = activeProfile.curve.startTemp
        if maxTemp >= startThreshold {
            sustainedAboveCount += 1
        } else {
            sustainedAboveCount = 0
        }

        // Profile-specific logic
        if activeProfile.id == "smart" {
            tickSmart(status: status, peakTemp: maxTemp)
        } else {
            tickCurve(status: status, peakTemp: maxTemp)
        }

        // UI update at slower cadence (every 500ms)
        if tickCounter % Self.uiUpdateCadence == 0 {
            onUpdate?(status, activeProfile, state)
        }

        tickCounter += 1
    }

    // MARK: - Monitor Cadence (every 2 seconds)

    /// Heavy operations: process capture + anomaly detection.
    /// Runs at 2-second intervals on monitorQueue so per-process syscalls never stall
    /// the 100ms fan-control loop. Overlapping ticks are dropped if a sample is still in flight.
    private func scheduleMonitorTick(
        status: ThermalStatus,
        maxTemp: Float,
        profileName: String,
        calibrating: Bool
    ) {
        monitorInFlightLock.lock()
        guard !monitorInFlight else {
            monitorInFlightLock.unlock()
            return
        }
        monitorInFlight = true
        monitorInFlightLock.unlock()

        let now = Date()
        let fan0 = status.fans.first
        let fanSummary = "Fan0: \(fan0?.actualRPM ?? 0) RPM (\(fan0?.mode ?? "?"))"

        monitorQueue.async { [weak self] in
            autoreleasepool {
                guard let self else { return }
                defer {
                    self.monitorInFlightLock.lock()
                    self.monitorInFlight = false
                    self.monitorInFlightLock.unlock()
                }

                let currentProcs: String
                if calibrating {
                    self.processSampler.reset()
                    currentProcs = "idle"
                } else {
                    let topProcs = self.processSampler.sample(limit: 5, minPercent: 1.0)
                    currentProcs = ProcessCPUSampler.format(topProcs)
                }

                let ts = FastTimestamp.iso8601UTC(now)
                let logLines = self.anomalyDetector.record(
                    temp: maxTemp,
                    timestamp: ts,
                    processes: currentProcs,
                    fanSummary: fanSummary,
                    profileName: profileName,
                    now: now,
                    suppressLogging: calibrating
                )
                if !logLines.isEmpty {
                    TFLogger.shared.infoBatch(logLines)
                }
            }
        }
    }

    // MARK: - Smart Profile

    /// Target temperature ceiling — keep below this to avoid any throttling
    private static let smartCeiling: Float = 85.0
    /// Smart starts earlier than other profiles to get ahead of rising temps
    private static let smartFloor: Float = 53.0

    /// All profiles share the same off threshold — 50°C matches Apple's observed stop range
    private static let smartStopTemp: Float = 50.0

    private func tickSmart(status: ThermalStatus, peakTemp: Float) {
        // Sample temperature history at monitor cadence (2s) for stable rate-of-change
        if tickCounter % Self.monitorCadence == 0 {
            tempHistory.append(peakTemp)
            if tempHistory.count > 4 { tempHistory.removeFirst() }
        }

        let maxRPM = status.fans.first.map { Float($0.maxRPM) } ?? 7826
        let minRPM = status.fans.first.map { Float($0.minRPM) } ?? 2317
        let minPct = minRPM / maxRPM

        // Below stop threshold and fans running: turn off (with hysteresis)
        if peakTemp < Self.smartStopTemp && fansCurrentlyRunning && rateOfChange() <= 0 {
            applyCommand(.resetAuto)
            rampGovernor.reset()
            fansCurrentlyRunning = false
            state = .idle
            TFLogger.shared.fan("Smart fans off: \(String(format: "%.1f", peakTemp))°C below \(Int(Self.smartStopTemp))°C")
            return
        }

        // Below floor and fans not running: stay off
        if peakTemp < Self.smartFloor && !fansCurrentlyRunning {
            return
        }

        // In hysteresis band (50-53°C): maintain current state
        if peakTemp >= Self.smartStopTemp && peakTemp < Self.smartFloor && !fansCurrentlyRunning {
            return
        }

        // Sustained trigger: per-profile duration
        let sustainedTicksNeeded = Int(activeProfile.curve.sustainedTriggerSec / tickInterval)
        if !fansCurrentlyRunning && sustainedAboveCount < sustainedTicksNeeded {
            if sustainedAboveCount == 1 {
                TFLogger.shared.fan("Sustained trigger: \(String(format: "%.1f", peakTemp))°C — waiting (\(sustainedAboveCount)/\(sustainedTicksNeeded)) [Smart]")
            }
            return
        }

        let rate = rateOfChange()
        var targetPct: Float

        if let cal = calibration, let calPct = cal.fanPercentForTemp(peakTemp) {
            // Calibrated: use machine-specific temp→fan lookup
            targetPct = calPct

            if rate > 0 {
                // Rising: boost proportionally to rate and proximity to ceiling
                let urgency = min(max((peakTemp - Self.smartFloor) / (Self.smartCeiling - Self.smartFloor), 0), 1)
                targetPct = min(targetPct + rate * 0.15 * (1 + urgency), 1.0)
            }
        } else {
            // Uncalibrated: S-curve (matches profile curveShape)
            let range = Self.smartCeiling - Self.smartFloor
            let position = min(max((peakTemp - Self.smartFloor) / range, 0), 1)
            targetPct = position * position * (3 - 2 * position)

            if rate > 0 {
                targetPct = min(targetPct + rate * 0.2, 1.0)
            }
        }

        if peakTemp > Self.smartCeiling {
            targetPct = 1.0
        }

        // Clamp to valid range, enforce minimum RPM
        targetPct = min(max(targetPct, 0), 1.0)
        if targetPct > 0 && targetPct < minPct {
            targetPct = minPct
        }

        // Ramp governors — per-profile rates, per-tick amounts with deadband gating
        let rampUp = activeProfile.curve.rampUpPerSec * tickInterval
        let rampDown = activeProfile.curve.rampDownPerSec * tickInterval

        if let nextPct = rampGovernor.step(
            targetPct: targetPct,
            minPct: minPct,
            maxPct: 1.0,
            rampUpPerTick: rampUp,
            rampDownPerTick: rampDown,
            instantEngage: false,
            fansCurrentlyRunning: fansCurrentlyRunning
        ) {
            let targetRPM = max(maxRPM * nextPct, minRPM)
            applyCommand(.setRPM(targetRPM))

            if !fansCurrentlyRunning {
                TFLogger.shared.fan("Smart fans on: \(Int(targetRPM)) RPM at \(String(format: "%.1f", peakTemp))°C")
            }

            fansCurrentlyRunning = true
            state = .active(profileName: "Smart")
        } else if fansCurrentlyRunning {
            state = .active(profileName: "Smart")
        }
    }

    /// Temperature rate of change in °C per second (smoothed over history).
    /// History is sampled at monitor cadence (2s), so this covers ~8 seconds.
    private func rateOfChange() -> Float {
        guard tempHistory.count >= 2 else { return 0 }
        let oldest = tempHistory.first!
        let newest = tempHistory.last!
        // tempHistory sampled at monitor cadence (2s intervals)
        let seconds = Float(tempHistory.count - 1) * Float(Self.monitorCadence) * tickInterval
        return (newest - oldest) / seconds
    }

    // MARK: - Curve-Based Profiles

    private func tickCurve(status: ThermalStatus, peakTemp: Float) {
        let curve = activeProfile.curve
        let maxRPM = status.fans.first.map { Float($0.maxRPM) } ?? 7826
        let minRPM = status.fans.first.map { Float($0.minRPM) } ?? 2317

        // Hands-off profiles (Silent): don't control fans, just monitor
        if curve.handsOff {
            if fansCurrentlyRunning {
                applyCommand(.resetAuto)
                fansCurrentlyRunning = false
                rampGovernor.reset()
                state = .idle
            }
            return
        }

        // Get target from curve (now applies curve shape: easeIn, linear, easeOut, sCurve)
        guard let rawTarget = curve.targetPercent(at: peakTemp, fansCurrentlyRunning: fansCurrentlyRunning) else {
            // Curve says fans should be off
            if fansCurrentlyRunning {
                applyCommand(.resetAuto)
                fansCurrentlyRunning = false
                rampGovernor.reset()
                state = .idle
                TFLogger.shared.fan("Fans off: \(String(format: "%.1f", peakTemp))°C below \(Int(curve.stopTemp))°C [\(activeProfile.name)]")
            }
            return
        }

        // Sustained trigger: per-profile duration.
        // Converted to tick count at runtime based on tick interval.
        let sustainedTicksNeeded = Int(curve.sustainedTriggerSec / tickInterval)
        if !fansCurrentlyRunning && sustainedAboveCount < sustainedTicksNeeded {
            if sustainedAboveCount == 1 {
                TFLogger.shared.fan("Sustained trigger: \(String(format: "%.1f", peakTemp))°C — waiting (\(sustainedAboveCount)/\(sustainedTicksNeeded)) [\(activeProfile.name)]")
            }
            return
        }

        // 0.001 signals "keep at minimum" (hysteresis band)
        let minPct = minRPM / maxRPM
        let rawClamped = rawTarget <= 0.001 ? minPct : rawTarget
        let targetPct = min(max(rawClamped, minPct), curve.maxRPMPercent)

        // Ramp governors — per-profile rates, per-tick amounts with deadband gating
        let rampUp = curve.rampUpPerSec * tickInterval
        let rampDown = curve.rampDownPerSec * tickInterval

        if let nextPct = rampGovernor.step(
            targetPct: targetPct,
            minPct: minPct,
            maxPct: curve.maxRPMPercent,
            rampUpPerTick: rampUp,
            rampDownPerTick: rampDown,
            instantEngage: curve.instantEngage,
            fansCurrentlyRunning: fansCurrentlyRunning
        ) {
            let targetRPM = max(maxRPM * nextPct, minRPM)
            applyCommand(.setRPM(targetRPM))

            if !fansCurrentlyRunning {
                TFLogger.shared.fan("Fans on: \(Int(targetRPM)) RPM at \(String(format: "%.1f", peakTemp))°C [\(activeProfile.name)]")
            }

            fansCurrentlyRunning = true
            state = .active(profileName: activeProfile.name)
        } else if fansCurrentlyRunning {
            state = .active(profileName: activeProfile.name)
        }
    }

    // MARK: - Helpers

    private func applyCommand(_ command: FanCommand) {
        do {
            try onFanCommand?(command)
        } catch {
            TFLogger.shared.error("Fan command failed: \(command) — \(error)")
        }
    }

}

/// Adaptive throttling policy for temperature-only updates to the menu bar status item.
/// On multi-display Macs, each `NSStatusItem` title update forces AppKit to re-render
/// replicant bitmaps and send them to `MenuBarAgent`. Small +-1-2C jitter updates at a
/// slower cadence while larger temperature swings still appear promptly.
public enum MenuBarTempThrottle {
    public static let minorChangeInterval: TimeInterval = 6.0
    public static let significantChangeInterval: TimeInterval = 2.0

    public static func shouldPublishTemperatureChange(
        from previous: Int?,
        to next: Int?,
        elapsed: TimeInterval,
        useFahrenheit: Bool
    ) -> Bool {
        guard previous != next else { return false }
        guard let previous, let next else { return true }
        let significantDelta = useFahrenheit ? 5 : 3
        let minInterval = abs(next - previous) >= significantDelta
            ? significantChangeInterval
            : minorChangeInterval
        return elapsed >= minInterval
    }
}
