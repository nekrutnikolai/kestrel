import Darwin
import Dispatch
import Foundation
import os

/// Process-level Apple Silicon Unified Memory watchdog polling `task_vm_info_data_t.phys_footprint`
/// (`< 2 µs` Mach trap) so Kestrel proactively trims transient GPU, PhotoKit, and ML caches well
/// below 2.2 GiB instead of waiting for system-wide macOS kernel swap exhaustion.
///
/// Aligns with Apple Human Interface Guidelines for responsive, resource-respectful macOS apps:
/// https://developer.apple.com/design/human-interface-guidelines
public final class UnifiedMemoryWatchdog: @unchecked Sendable {
    /// Discrete process memory pressure tiers derived from `task_vm_info_data_t.phys_footprint`.
    public enum PressureLevel: Int, Comparable, Sendable {
        case normal = 0
        case elevated = 1
        case critical = 2

        public static func < (lhs: PressureLevel, rhs: PressureLevel) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    private static let logger = Logger(subsystem: "com.nekrutnikolai.kestrel", category: "MemoryWatchdog")

    /// Soft physical-footprint threshold (default `1.60 GiB`) triggering background cache trimming.
    public let softCeilingBytes: UInt64
    /// Hard physical-footprint threshold (default `2.20 GiB`) triggering aggressive purge and background-loop backpressure.
    public let hardCeilingBytes: UInt64

    private struct WatchdogState: Sendable {
        var level: PressureLevel = .normal
        var lastPurgeTime: TimeInterval = 0
        var lastPurgeBytes: UInt64 = 0
        var lastLogTime: TimeInterval = 0
        var timer: DispatchSourceTimer?
    }

    private let onPressure: @Sendable (PressureLevel, UInt64) -> Void
    private let timerQueue = DispatchQueue(label: "com.nekrutnikolai.kestrel.mem-watchdog", qos: .utility)
    private let stateLock = OSAllocatedUnfairLock(initialState: WatchdogState())

    /// Creates and starts a process-level Unified Memory watchdog.
    ///
    /// Args:
    ///   softCeilingBytes: Byte footprint at which `.elevated` cache trimming fires.
    ///   hardCeilingBytes: Byte footprint at which `.critical` aggressive purge and backpressure fire.
    ///   intervalSeconds: Polling cadence in seconds (`0` disables the background timer for unit tests).
    ///   onPressure: Callback invoked off the main thread whenever footprint is `.elevated` or `.critical`.
    public init(
        softCeilingBytes: UInt64 = 1_600 * 1_048_576,
        hardCeilingBytes: UInt64 = 2_200 * 1_048_576,
        intervalSeconds: TimeInterval = 1.5,
        onPressure: @escaping @Sendable (PressureLevel, UInt64) -> Void
    ) {
        self.softCeilingBytes = softCeilingBytes
        self.hardCeilingBytes = max(softCeilingBytes, hardCeilingBytes)
        self.onPressure = onPressure

        if intervalSeconds > 0 {
            let source = DispatchSource.makeTimerSource(queue: timerQueue)
            source.schedule(
                deadline: .now() + intervalSeconds,
                repeating: intervalSeconds,
                leeway: .milliseconds(250)
            )
            source.setEventHandler { [weak self] in
                self?.checkNow()
            }
            stateLock.withLock { $0.timer = source }
            source.resume()
        }
    }

    deinit {
        let activeTimer = stateLock.withLock { state -> DispatchSourceTimer? in
            let current = state.timer
            state.timer = nil
            return current
        }
        activeTimer?.cancel()
    }

    /// Stops background polling cleanly during teardown.
    public func stop() {
        let activeTimer = stateLock.withLock { state -> DispatchSourceTimer? in
            let current = state.timer
            state.timer = nil
            return current
        }
        activeTimer?.cancel()
    }

    /// Reads the process's exact `phys_footprint` in bytes (identical to Activity Monitor / Force Quit).
    ///
    /// Returns:
    ///   Current dirty + compressed + wired IOKit/IOSurface/Metal footprint in bytes, or `0` on failure.
    public static func currentPhysicalFootprintBytes() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size
        )
        let kr = withUnsafeMutablePointer(to: &info) { infoPtr in
            infoPtr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        return kr == KERN_SUCCESS ? UInt64(info.phys_footprint) : 0
    }

    /// Latest observed pressure level (`O(1)` lock-protected read).
    public var currentLevel: PressureLevel {
        stateLock.withLock { $0.level }
    }

    /// Returns `true` when background indexing/refinement loops should pause briefly to let footprint drain.
    public var isBackpressureActive: Bool {
        currentLevel >= .critical
    }

    /// Evaluates current `phys_footprint` immediately and invokes `onPressure` + `malloc_zone_pressure_relief`
    /// on upward level transitions, `>= 128 MiB` growth, or after a 15-second cooldown (preventing 2-second cache thrashing).
    ///
    /// Returns:
    ///   Resolved `PressureLevel` for the current process footprint.
    @discardableResult
    public func checkNow() -> PressureLevel {
        let bytes = Self.currentPhysicalFootprintBytes()
        let now = ProcessInfo.processInfo.systemUptime
        let level: PressureLevel
        if bytes >= hardCeilingBytes {
            level = .critical
        } else if bytes >= softCeilingBytes {
            level = .elevated
        } else {
            level = .normal
        }

        let decision = stateLock.withLock { state -> (shouldPurge: Bool, shouldLog: Bool) in
            let oldLevel = state.level
            state.level = level
            guard level >= .elevated else {
                return (false, false)
            }

            let escalated = level > oldLevel
            let grewSignificantly = bytes > state.lastPurgeBytes + (128 * 1_048_576)
            let purgeCooldownElapsed = (now - state.lastPurgeTime) >= 15.0
            let shouldPurge = escalated || grewSignificantly || purgeCooldownElapsed
            if shouldPurge {
                state.lastPurgeTime = now
                state.lastPurgeBytes = bytes
            }

            let logCooldownElapsed = (now - state.lastLogTime) >= 30.0
            let shouldLog = (level != oldLevel) || (shouldPurge && logCooldownElapsed)
            if shouldLog {
                state.lastLogTime = now
            }
            return (shouldPurge, shouldLog)
        }

        if decision.shouldLog {
            let mb = Int(bytes / 1_048_576)
            Self.logger.warning(
                "Unified Memory Watchdog (\(String(describing: level), privacy: .public): \(mb) MiB)"
            )
        }
        if decision.shouldPurge {
            onPressure(level, bytes)
            malloc_zone_pressure_relief(nil, 0)
        }
        return level
    }
}
