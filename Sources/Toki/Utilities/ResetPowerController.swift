import Foundation
import IOKit.pwr_mgt

enum ResetWakeStatus: Equatable {
    case setupRequired
    case ready
    case scheduled(Date)
    case failed
}

@MainActor
final class ResetPowerController {
    private nonisolated static let wakeOwner = ResetWakeInstaller.owner
    private nonisolated static let helperPath = ResetWakeInstaller.helperPath
    private var assertion: IOPMAssertionID = 0
    private var assertionDeadline: Date?
    private var wakeTarget: Date?
    private var appliedWake: Date?
    private var didSyncWake = false
    private var isSchedulingEnabled = false
    private var attemptedDisabledCleanup = false
    private var stopping = false
    private var wakeTask: Task<Void, Never>?
    private var reportStatus: ((ResetWakeStatus) -> Void)?

    var needsWakeCleanup: Bool { wakeTask != nil || appliedWake != nil }

    nonisolated static func shouldSkipDisabledCleanup(
        schedulingEnabled: Bool,
        appliedWake: Date?,
        attemptedDisabledCleanup: Bool
    ) -> Bool {
        !schedulingEnabled && appliedWake == nil && attemptedDisabledCleanup
    }

    func holdIdleSleep(until deadline: Date?) {
        guard !stopping, deadline != assertionDeadline else { return }
        if assertion != 0 {
            IOPMAssertionRelease(assertion)
            assertion = 0
        }
        assertionDeadline = nil
        guard let deadline, deadline.timeIntervalSinceNow > 0 else { return }
        let result = IOPMAssertionCreateWithDescription(
            kIOPMAssertPreventUserIdleSystemSleep as CFString,
            "Toki expiring reset credit" as CFString,
            nil, nil, nil, max(1, deadline.timeIntervalSinceNow),
            kIOPMAssertionTimeoutActionRelease as CFString, &assertion
        )
        if result == kIOReturnSuccess { assertionDeadline = deadline }
    }

    func updateWake(to date: Date?, schedulingEnabled: Bool, report: @escaping (ResetWakeStatus) -> Void) {
        guard !stopping else { return }
        guard !Self.shouldSkipDisabledCleanup(
            schedulingEnabled: schedulingEnabled,
            appliedWake: appliedWake,
            attemptedDisabledCleanup: attemptedDisabledCleanup
        ) else { return }
        if schedulingEnabled && !isSchedulingEnabled { didSyncWake = false }
        isSchedulingEnabled = schedulingEnabled
        if schedulingEnabled { attemptedDisabledCleanup = false }
        wakeTarget = date
        reportStatus = report
        guard wakeTask == nil else { return }
        guard FileManager.default.isExecutableFile(atPath: Self.helperPath) else {
            didSyncWake = false
            if !schedulingEnabled { attemptedDisabledCleanup = true }
            report(.setupRequired)
            return
        }
        if didSyncWake, date == nil, appliedWake == nil {
            if !schedulingEnabled { attemptedDisabledCleanup = true }
            report(.ready)
            return
        }
        wakeTask = Task {
            await syncWake()
            wakeTask = nil
        }
    }

    private func syncWake() async {
        while true {
            let date = wakeTarget
            // Leave an imminent event in place. The local timer will replan once it is due.
            if let date, !Self.canScheduleWake(at: date, now: Date()) { return }
            let enabled = isSchedulingEnabled
            let success = await Self.applyWake(date, verifyExisting: didSyncWake && date == appliedWake, enabled: enabled)
            didSyncWake = success
            if success { appliedWake = date }
            guard date == wakeTarget, enabled == isSchedulingEnabled else { continue }
            if !isSchedulingEnabled, date == nil, success {
                attemptedDisabledCleanup = true
            }
            reportStatus?(success ? (date.map(ResetWakeStatus.scheduled) ?? .ready) : .failed)
            return
        }
    }

    nonisolated static func canScheduleWake(at date: Date, now: Date) -> Bool {
        date.timeIntervalSince(now) > 5
    }

    func stop() async {
        holdIdleSleep(until: nil)
        stopping = true
        wakeTarget = nil
        if let wakeTask {
            await wakeTask.value
        } else if appliedWake != nil {
            await syncWake()
        }
    }

    private nonisolated static func hasScheduledWake(matching expectedDate: Date? = nil) -> Bool {
        let events = IOPMCopyScheduledPowerEvents()?.takeRetainedValue() as? [[String: Any]] ?? []
        return events.contains { event in
            guard (event[kIOPMPowerEventAppNameKey] as? String) == wakeOwner,
                  (event[kIOPMPowerEventTypeKey] as? String) == kIOPMAutoWake else {
                return false
            }
            guard let expectedDate else { return true }
            return (event[kIOPMPowerEventTimeKey] as? Date) == expectedDate
        }
    }

    private nonisolated static func applyWake(_ date: Date?, verifyExisting: Bool, enabled: Bool) async -> Bool {
        return (try? await CLIJSONProcess.run { _ in
            let seconds = date.flatMap { Int64(exactly: $0.timeIntervalSince1970.rounded(.up)) }
            if date != nil, seconds == nil { return false }
            let command: String
            if let seconds {
                // The OS queue can change independently of Toki, including during a helper reinstall.
                if verifyExisting, hasScheduledWake(matching: Date(timeIntervalSince1970: TimeInterval(seconds))) {
                    return true
                }
                command = String(seconds)
            } else if hasScheduledWake() {
                command = "cancel"
            } else if enabled {
                // An executable can remain after its sudo permission has been removed.
                command = "check"
            } else {
                return true
            }
            let arguments = ["-n", "-k", "--", helperPath, command]
            return Shell.output("/usr/bin/sudo", arguments, timeout: 10) != nil
        }) ?? false
    }
}
