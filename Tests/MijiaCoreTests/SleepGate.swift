import Foundation
import Observation

/// Parks an async test sleep until released. Cancellation still wakes it, so cancellation tests
/// never depend on a wall-clock countdown.
@MainActor
@Observable
final class SleepGate {
    private var sleepers: [(id: UUID, continuation: CheckedContinuation<Void, Never>)] = []
    private var cancelledBeforeParking: Set<UUID> = []
    var waiting: Int { sleepers.count }
    private(set) var parkCount = 0

    func sleep() async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if cancelledBeforeParking.remove(id) != nil {
                    continuation.resume()
                } else {
                    sleepers.append((id, continuation))
                    parkCount += 1
                }
            }
        } onCancel: {
            Task { @MainActor in self.wake(id) }
        }
    }

    func release() {
        guard !sleepers.isEmpty else { return }
        sleepers.removeLast().continuation.resume()
    }

    private func wake(_ id: UUID) {
        if let index = sleepers.firstIndex(where: { $0.id == id }) {
            sleepers.remove(at: index).continuation.resume()
        } else {
            cancelledBeforeParking.insert(id)
        }
    }
}
