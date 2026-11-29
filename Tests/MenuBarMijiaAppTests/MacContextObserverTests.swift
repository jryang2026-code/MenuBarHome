import Foundation
import Testing
import MijiaCore
@testable import MenuBarMijiaApp

/// #174 review: exercise the real IOKit power description path (owned vs borrowed CFDictionary)
/// and keep the battery reading range valid.
@MainActor
struct MacContextObserverTests {
    @Test("Power source read owns/releases IOKit values correctly and clamps the battery")
    func powerSourceRead() {
        let (source, percent) = MacContextObserver.readPowerState()
        #expect([MacPowerSource.ac, .battery, .unknown].contains(source))
        if let percent {
            #expect((0...100).contains(percent))
        }
    }

    @Test("Snapshot presence requires both an awake display and an unlocked on-console session")
    func snapshotPresenceRequiresUnlockedSession() {
        let unlockedSession: [String: Any] = [
            "kCGSSessionOnConsoleKey": 1,
            "kCGSessionLoginDoneKey": 1
        ]
        let lockedSession: [String: Any] = [
            "CGSSessionScreenIsLocked": 1,
            "kCGSSessionOnConsoleKey": 1,
            "kCGSessionLoginDoneKey": 1
        ]
        let offConsoleSession: [String: Any] = [
            "kCGSSessionOnConsoleKey": 0,
            "kCGSessionLoginDoneKey": 1
        ]

        #expect(MacContextObserver.isUserPresent(displayIsAsleep: false, session: unlockedSession))
        #expect(!MacContextObserver.isUserPresent(displayIsAsleep: true, session: unlockedSession))
        #expect(!MacContextObserver.isUserPresent(displayIsAsleep: false, session: lockedSession))
        #expect(!MacContextObserver.isUserPresent(displayIsAsleep: false, session: offConsoleSession))
        #expect(!MacContextObserver.isUserPresent(displayIsAsleep: false, session: nil))
    }

    @Test("Slow automation execution does not block subsequent observer snapshot captures")
    func slowHandlerDoesNotBlockSubsequentTicks() async throws {
        @MainActor
        final class Probe {
            var focusActive = true
            var firstStarted = false
            var firstEnteredContinuation: CheckedContinuation<Void, Never>?
            var firstRelease: CheckedContinuation<Void, Never>?
            var secondDoneContinuation: CheckedContinuation<Void, Never>?
            var seenFocusStates: [Bool?] = []
        }

        let probe = Probe()
        let observer = MacContextObserver(
            focusActiveProvider: { probe.focusActive }
        )
        defer {
            probe.firstEnteredContinuation?.resume()
            probe.firstEnteredContinuation = nil
            probe.firstRelease?.resume()
            probe.firstRelease = nil
            probe.secondDoneContinuation?.resume()
            probe.secondDoneContinuation = nil
            observer.stop()
        }

        observer.installHandler { snapshot, _ in
            probe.seenFocusStates.append(snapshot.isFocusActive)
            if !probe.firstStarted {
                probe.firstStarted = true
                probe.firstEnteredContinuation?.resume()
                probe.firstEnteredContinuation = nil
                await withCheckedContinuation { continuation in
                    probe.firstRelease = continuation
                }
            } else {
                probe.secondDoneContinuation?.resume()
                probe.secondDoneContinuation = nil
            }
        }

        await withCheckedContinuation { entered in
            probe.firstEnteredContinuation = entered
            _ = observer.dispatchTick()
        }
        #expect(probe.firstStarted)
        #expect(probe.seenFocusStates == [true])

        probe.focusActive = false
        await withCheckedContinuation { secondDone in
            probe.secondDoneContinuation = secondDone
            let secondTick = observer.dispatchTick()
            #expect(secondTick != nil)
        }
        #expect(probe.seenFocusStates == [true, false])
    }
}
