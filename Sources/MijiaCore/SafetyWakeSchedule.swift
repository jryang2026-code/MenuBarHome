import Foundation

public enum SafetyWakeEvent: Sendable, CaseIterable {
    case systemWake, screenUnlocked, clockChanged, timeZoneChanged
}

public func nextSafetyWake(
    now: Date, alertCheck: Date?, weeklyReport: Date?, updateCheck: Date?, event: SafetyWakeEvent? = nil
) -> Date? {
    if event != nil { return now }
    return [alertCheck, weeklyReport, updateCheck].compactMap { $0 }.min().map { max(now, $0) }
}
