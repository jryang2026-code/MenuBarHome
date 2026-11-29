import Testing
@testable import MijiaCore

struct CameraLiveHandoffTests {
    @Test("Reopening the camera skips stopping the newly active one")
    func closeSkipsOnlyTheCameraThatWasReopened() {
        #expect(CameraCloseRelease.shouldStop(deviceID: "cam-a", activeDeviceID: "cam-a", generationMatches: true))
        #expect(!CameraCloseRelease.shouldStop(deviceID: "cam-a", activeDeviceID: "cam-a", generationMatches: false))
        #expect(CameraCloseRelease.shouldStop(deviceID: "cam-b", activeDeviceID: "cam-a", generationMatches: false))
    }

    @Test("Maximize remembers the small frame, and a later resize starts from that frame")
    func maximizedFrameDoesNotBecomeTheStoredFrame() {
        let small = CameraWindowFrame(x: 100, y: 200, width: 360, height: 244)
        let screen = CameraWindowFrame(x: 0, y: 0, width: 1440, height: 900)
        #expect(CameraWindowFrames.frameToRemember(isMaximized: true, saved: small, current: screen) == small)
        #expect(CameraWindowFrames.frameToRemember(isMaximized: false, saved: nil, current: small) == small)
        #expect(CameraWindowFrames.anchorBeforeSizeToggle(isMaximized: true, saved: small, current: screen) == small)
        #expect(CameraWindowFrames.anchorBeforeSizeToggle(isMaximized: false, saved: nil, current: small) == small)
    }
}
