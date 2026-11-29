import Foundation

/// Closing the window stops the closing camera unless the user just reopened it.
public enum CameraCloseRelease {
    public static func shouldStop(deviceID: String, activeDeviceID: String?, generationMatches: Bool) -> Bool {
        if generationMatches { return true }
        return deviceID != activeDeviceID
    }
}

public struct CameraWindowFrame: Equatable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

public enum CameraWindowFrames {
    /// The rect written to defaults. A maximized window stores the small frame, not the screen.
    public static func frameToRemember(
        isMaximized: Bool,
        saved: CameraWindowFrame?,
        current: CameraWindowFrame
    ) -> CameraWindowFrame? {
        if isMaximized { return saved }
        return current
    }

    /// Double-click and the expand control resize from the pre-maximize frame.
    public static func anchorBeforeSizeToggle(
        isMaximized: Bool,
        saved: CameraWindowFrame?,
        current: CameraWindowFrame
    ) -> CameraWindowFrame {
        if isMaximized, let saved { return saved }
        return current
    }
}
