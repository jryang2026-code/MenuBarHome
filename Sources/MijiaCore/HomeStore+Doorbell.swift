import Foundation

extension HomeStore {
    static let recentDoorbellRingLimit = 20

    /// A press posts a system notification once the user turned on doorbell alerts (#10).
    /// Defaults off so a home that never enabled doorbell reminders is not notified.
    public var wantsDoorbellNotification: Bool {
        doorbellChime
    }

    /// Records every press once and delivers the chime/notification when enabled (#10, #308).
    func handleDoorbellRing(_ ring: DoorbellRing) {
        guard !recentDoorbellRings.contains(where: { $0.key == ring.key }) else { return }
        recentDoorbellRings.insert(ring, at: 0)
        if recentDoorbellRings.count > Self.recentDoorbellRingLimit {
            recentDoorbellRings.removeLast(recentDoorbellRings.count - Self.recentDoorbellRingLimit)
        }
        if wantsDoorbellNotification {
            // Offline cameras and a locked screen still get the banner: it is not a control, and
            // the visitor is at the door either way.
            onDoorbellNotification?(DoorbellNotification(
                ring: ring,
                deviceName: devices.first(where: { $0.id == ring.deviceId })?.name
            ))
        }
        guard doorbellChime else { return }
        onDoorbellRing?(DoorbellResponse(playsChime: true))
    }
}
