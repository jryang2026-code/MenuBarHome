import AppKit
import Foundation
import MijiaCore

/// Executes `menumijia://` and `menubarhome://` links (#57).
///
/// Web pages can navigate to a custom scheme without a verifiable user gesture, so each control
/// action is shown in an app-modal confirmation sheet unless the user turned on “允许外部链接直控”.
/// The sheet names the device and the exact action (turn on/off, run scene) so the user is never
/// asked to approve an opaque request. Retired companion `token=` links fail closed.
@MainActor
final class URLCommandHandler {
    static let shared = URLCommandHandler()

    private struct DeviceTarget {
        let id: String
        let name: String
        let roomName: String
        let isMomentaryButton: Bool
        let isActiveOn: Bool

        init(_ device: SmartDevice) {
            self.id = device.id
            self.name = device.name
            self.roomName = device.roomName
            self.isMomentaryButton = device.isMomentaryButton
            self.isActiveOn = device.isActiveOn
        }
    }

    private enum DeviceAction {
        case toggle
        case power(Bool)
        case brightness(Int)
        case colorTemp(Int)
        case temperature(Double)
        case fan(Int?, String?)
        case coverPosition(Int)
        case volume(Int)
        case mute(Bool)
        case mediaPlayPause
        case focus
    }

    private enum Resolved {
        case device(DeviceTarget, DeviceAction)
        case scene(HomeScene)
        case builtInScene(BuiltInURLScene)
        case focusRoom(RoomArea)

        /// Navigation-only commands run without the external-link confirmation sheet.
        var controlsDevice: Bool {
            switch self {
            case .device(_, .focus), .focusRoom: return false
            default: return true
            }
        }
    }

    private var pendingURLs: [URL] = []
    private var isDraining = false
    private var drainTask: Task<Void, Never>?

    /// Test seam replacing modal `NSAlert` confirmation in unit tests.
    var confirmationHandler: ((String) -> Bool)?
    /// Test seam replacing `HotkeyAndNotificationManager.shared.ensureMenuBarExtraWindowVisible()`.
    var windowVisibilityHandler: (() -> Void)?

    init() {}

    func enqueue(_ urls: [URL], in store: HomeStore = HomeStore.shared) {
        guard !urls.isEmpty else { return }
        pendingURLs.append(contentsOf: urls)
        guard !isDraining else { return }
        isDraining = true
        drainTask = Task { @MainActor [weak self] in
            await self?.drain(in: store)
        }
    }

    func waitForDrainForTesting() async {
        await drainTask?.value
    }

    private func drain(in store: HomeStore) async {
        while !pendingURLs.isEmpty {
            let url = pendingURLs.removeFirst()
            await handle(url, in: store)
        }
        isDraining = false
        drainTask = nil
    }

    func handle(_ url: URL, in store: HomeStore = HomeStore.shared) async {
        let command: AppURLCommand
        switch AppURLParser.parseResult(url) {
        case .command(let parsed):
            command = parsed
        case .retiredToken:
            store.showToast(URLDirectControl.retiredTokenMessage, isError: true)
            return
        case .invalid:
            let message = L10n.tr("无法识别的控制链接", "Unrecognized control link")
            store.showToast(message, isError: true)
            return
        }

        // A link can be the launch reason; wait briefly for the provider's first snapshot so the
        // confirmation sheet can name the device instead of failing.
        do {
            try await store.waitForInitialSnapshot()
        } catch {
            finish(error.localizedDescription, isError: true, store: store)
            return
        }

        guard let resolved = resolve(command, store: store) else {
            let message = disabledAccountRejectionMessage(for: command, store: store)
                ?? L10n.tr(
                    "链接里的设备或场景不存在，或尚未加载",
                    "The device or scene in the link is missing or not loaded yet"
                )
            store.showToast(message, isError: true)
            return
        }

        if let rejection = resolvedCapabilityRejectionMessage(for: resolved, store: store) {
            store.showToast(rejection, isError: true)
            return
        }

        if store.isControlBlockedByScreenLock {
            finish(store.screenLockBlockedMessage, isError: true, store: store)
            return
        }

        var didConfirm = false
        if resolved.controlsDevice,
           URLDirectControl.requiresConfirmation(in: store.userDefaults) {
            let preConfirmGeneration = store.connectionStateGeneration
            let prompt = description(for: resolved)
            let approved = confirmationHandler?(prompt) ?? confirm(prompt)
            guard approved else { return }
            if store.isControlBlockedByScreenLock {
                finish(store.screenLockBlockedMessage, isError: true, store: store)
                return
            }
            if let rejection = resolvedCapabilityRejectionMessage(for: resolved, store: store)
                ?? disabledAccountRejectionMessage(for: command, store: store) {
                finish(rejection, isError: true, store: store)
                return
            }
            if store.connectionStateGeneration != preConfirmGeneration {
                finish(
                    L10n.tr("功能或连接状态已变化，请重新操作", "Feature or connection state changed; please try again"),
                    isError: true,
                    store: store
                )
                return
            }
            didConfirm = true
        }

        // Open the menu-bar window upfront for device-controlling external links; `focus` opens it
        // itself after it has moved the panel to the device.
        if resolved.controlsDevice {
            openMenuBarWindowIfNeeded()
        }
        await execute(
            resolved,
            didConfirm: didConfirm,
            store: store
        )
    }

    private func openMenuBarWindowIfNeeded() {
        if let windowVisibilityHandler {
            windowVisibilityHandler()
        } else {
            HotkeyAndNotificationManager.shared.ensureMenuBarExtraWindowVisible()
        }
    }

    private func resolve(_ command: AppURLCommand, store: HomeStore) -> Resolved? {
        switch command {
        case .toggle(let deviceId):
            // Accept an id (documented) or an exact name for hand-written links. Only devices a
            // single click can control qualify: `togglePrimary` opens the detail drawer for
            // speakers/fridges, and a link must never expand UI instead of controlling something.
            guard let device = store.devices.first(where: {
                ($0.id == deviceId || $0.name == deviceId) && $0.isPrimaryToggleable
            }) else {
                return nil
            }
            return .device(DeviceTarget(device), .toggle)
        case .scene(let name):
            if name.lowercased().hasPrefix("quick:"),
               let builtIn = BuiltInURLScene.resolve(name) {
                return .builtInScene(builtIn)
            }
            let normalizedName = IntentValidator.normalizedSceneName(name)
            if let scene = store.visibleScenes.first(where: {
                IntentValidator.normalizedSceneName($0.name) == normalizedName || $0.id == name
            }) {
                return .scene(scene)
            }
            if let builtIn = BuiltInURLScene.resolve(name) {
                return .builtInScene(builtIn)
            }
            return nil
        case .power(let deviceId, let isOn):
            return Self.device(deviceId, in: store).map { .device(DeviceTarget($0), .power(isOn)) }
        case .brightness(let deviceId, let percent):
            return Self.device(deviceId, in: store).map { .device(DeviceTarget($0), .brightness(percent)) }
        case .colorTemp(let deviceId, let kelvin):
            return Self.device(deviceId, in: store).map { .device(DeviceTarget($0), .colorTemp(kelvin)) }
        case .temperature(let deviceId, let celsius):
            return Self.device(deviceId, in: store).map { .device(DeviceTarget($0), .temperature(celsius)) }
        case .fan(let deviceId, let percent, let preset):
            return Self.device(deviceId, in: store).map { .device(DeviceTarget($0), .fan(percent, preset)) }
        case .coverPosition(let id, let pct):
            return Self.device(id, in: store).map { .device(DeviceTarget($0), .coverPosition(pct)) }
        case .volume(let id, let pct):
            return Self.device(id, in: store).map { .device(DeviceTarget($0), .volume(pct)) }
        case .mute(let id, let muted):
            return Self.device(id, in: store).map { .device(DeviceTarget($0), .mute(muted)) }
        case .mediaPlayPause(let id):
            return Self.device(id, in: store).map { .device(DeviceTarget($0), .mediaPlayPause) }
        case .focus(let deviceId):
            return Self.device(deviceId, in: store).map { .device(DeviceTarget($0), .focus) }
        case .focusRoom(let roomId):
            guard let room = store.rooms.first(where: { $0.id == roomId }) else { return nil }
            return .focusRoom(room)
        }
    }

    /// Parameterized commands address a device by its snapshot id only: a slider must never land on
    /// a different device whose name happens to match.
    private static func device(_ deviceId: String, in store: HomeStore) -> SmartDevice? {
        store.devices.first(where: { $0.id == deviceId })
    }

    private func resolvedCapabilityRejectionMessage(for resolved: Resolved, store: HomeStore) -> String? {
        switch resolved {
        case .device(let target, _):
            return store.capabilityControlRejectionMessage(forDeviceId: target.id)
        case .focusRoom:
            // Navigating to a room writes nothing, so the capability gate has nothing to refuse.
            return nil
        case .scene(let scene):
            return store.capabilitySceneControlRejectionMessage(forSceneIdOrName: scene.id)
        case .builtInScene:
            return nil
        }
    }

    private func disabledAccountRejectionMessage(for command: AppURLCommand, store: HomeStore) -> String? {
        switch command {
        case .toggle(let id):
            return store.capabilityControlRejectionMessage(forDeviceId: id, allowNameMatch: true)
        case .power(let id, _), .brightness(let id, _),
             .colorTemp(let id, _), .temperature(let id, _), .fan(let id, _, _),
             .coverPosition(let id, _), .volume(let id, _), .mute(let id, _),
             .mediaPlayPause(let id), .focus(let id):
            return store.capabilityControlRejectionMessage(forDeviceId: id)
        case .focusRoom:
            return nil
        case .scene(let name):
            if name.lowercased().hasPrefix("quick:") || BuiltInURLScene.resolve(name) != nil {
                return nil
            }
            return store.capabilitySceneControlRejectionMessage(forSceneIdOrName: name)
        }
    }

    private func description(for resolved: Resolved) -> String {
        switch resolved {
        case .device(let target, let action):
            return description(for: target, action: action)
        case .scene(let scene):
            return L10n.format("触发场景「%@」", "Run scene \"%@\"", scene.name)
        case .builtInScene(let builtIn):
            return L10n.format("执行快捷动作「%@」", "Run quick action \"%@\"", builtIn.displayTitle)
        case .focusRoom(let room):
            return L10n.format("打开「%@」房间", "Open room \"%@\"", L10n.displayRoomName(room.name))
        }
    }

    private func description(for device: DeviceTarget, action: DeviceAction) -> String {
        switch action {
        case .toggle:
            let verb: String
            if device.isMomentaryButton {
                verb = L10n.tr("触发", "Trigger")
            } else {
                verb = device.isActiveOn
                    ? L10n.tr("关闭", "Turn off")
                    : L10n.tr("打开", "Turn on")
            }
            let room = L10n.displayRoomName(device.roomName)
            return L10n.format(
                "%@「%@」（%@）",
                "%@ \"%@\" (%@)",
                verb,
                device.name,
                room
            )
        case .power(let isOn):
            let room = L10n.displayRoomName(device.roomName)
            let verb = isOn ? L10n.tr("打开", "Turn on") : L10n.tr("关闭", "Turn off")
            return L10n.format("%@「%@」（%@）", "%@ \"%@\" (%@)", verb, device.name, room)
        case .brightness(let percent):
            let room = L10n.displayRoomName(device.roomName)
            if percent == 0 {
                return L10n.format("关闭「%@」（%@）", "Turn off \"%@\" (%@)", device.name, room)
            }
            return L10n.tr(
                "把\(device.name)亮度调到 \(percent)%（\(room)）",
                "Set \(device.name) brightness to \(percent)% (\(room))"
            )
        case .colorTemp(let kelvin):
            return L10n.tr(
                "把\(device.name)色温调到 \(kelvin)K",
                "Set \(device.name) colour temperature to \(kelvin)K"
            )
        case .temperature(let celsius):
            let text = IntentReply.formatTemperature(celsius)
            return L10n.tr("把\(device.name)温度调到 \(text)°C", "Set \(device.name) to \(text) °C")
        case .fan(let percent, let preset):
            if let percent {
                return L10n.tr(
                    "把\(device.name)风速调到 \(percent)%",
                    "Set \(device.name) fan speed to \(percent)%"
                )
            }
            return L10n.tr(
                "把\(device.name)风速切换到「\(preset ?? "")」",
                "Set \(device.name) fan mode to \"\(preset ?? "")\""
            )
        case .coverPosition(let percent):
            return L10n.tr("把\(device.name)位置调到 \(percent)%", "Set \(device.name) position to \(percent)%")
        case .volume(let percent):
            return L10n.tr("把\(device.name)音量调到 \(percent)%", "Set \(device.name) volume to \(percent)%")
        case .mute(let isMuted):
            return isMuted ? L10n.format("将「%@」静音", "Mute \"%@\"", device.name) : L10n.format("取消「%@」静音", "Unmute \"%@\"", device.name)
        case .mediaPlayPause:
            return L10n.format("切换「%@」播放/暂停", "Toggle play/pause on \"%@\"", device.name)
        case .focus:
            return L10n.format("打开「%@」详情", "Open \"%@\" details", device.name)
        }
    }

    /// Returns true when the user approved this one action.
    private func confirm(_ description: String) -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = L10n.tr(
            "允许外部链接控制设备？",
            "Allow an external link to control devices?"
        )
        alert.informativeText = description + "\n\n" + L10n.tr(
            "网页和其它 App 都可以打开这个链接。确认后只执行这一次。",
            "Web pages and other apps can open this link. It runs only once after you confirm."
        )
        alert.alertStyle = .warning
        // Cancel is the default (Return) button so a web-triggered sheet is not approved by a stray
        // keystroke; the user has to choose the second button explicitly.
        alert.addButton(withTitle: L10n.tr("取消", "Cancel"))
        alert.addButton(withTitle: L10n.tr("执行一次", "Run Once"))
        return alert.runModal() == .alertSecondButtonReturn
    }

    private func execute(
        _ resolved: Resolved,
        didConfirm: Bool,
        store: HomeStore
    ) async {
        switch resolved {
        case .device(let target, let action):
            await executeDeviceAction(action, target: target, didConfirm: didConfirm, store: store)
        case .scene(let snapshot):
            if let rejection = store.capabilitySceneControlRejectionMessage(forSceneIdOrName: snapshot.id) {
                finish(rejection, isError: true, store: store)
                return
            }
            guard let scene = store.visibleScenes.first(where: { $0.id == snapshot.id }) else {
                let message = L10n.tr("场景已不在列表中", "The scene is no longer available")
                finish(message, isError: true, store: store)
                return
            }
            let succeeded = await store.triggerScene(scene).value
            let message = succeeded
                ? L10n.format("已触发场景：%@", "Activated scene: %@", scene.name)
                : L10n.format("场景「%@」执行失败", "Scene \"%@\" failed", scene.name)
            // `triggerScene` already reports success/failure through the store toast; only mirror it
            // to the notification banner so an external trigger is visible.
            HotkeyAndNotificationManager.shared.deliverExternalActionNotification(
                title: L10n.tr("MenuBarHome 外部链接", "MenuBarHome external link"),
                body: message
            )
        case .builtInScene(let builtIn):
            let outcome = await store.executeBuiltInURLScene(builtIn)
            finish(outcome.message, isError: outcome.isError, store: store)
        case .focusRoom(let room):
            if store.isControlBlockedByScreenLock {
                finish(store.screenLockBlockedMessage, isError: true, store: store)
                return
            }
            _ = store.selectRoom(room.id)
            finish(
                L10n.format("已切换到「%@」", "Showing \"%@\"", L10n.displayRoomName(room.name)),
                store: store
            )
            openMenuBarWindowIfNeeded()
        }
    }

    private func executeDeviceAction(
        _ action: DeviceAction,
        target: DeviceTarget,
        didConfirm: Bool,
        store: HomeStore
    ) async {
        switch action {
        case .toggle:
            guard let device = store.devices.first(where: { $0.id == target.id }) else {
                let message = store.capabilityControlRejectionMessage(forDeviceId: target.id)
                    ?? L10n.tr("设备已不在面板中", "The device is no longer available")
                finish(message, isError: true, store: store)
                return
            }
            guard device.isOnline else {
                finish(
                    L10n.format("%@ 当前离线", "%@ is offline", device.name),
                    isError: true,
                    store: store
                )
                return
            }
            let isMomentary = device.isMomentaryButton
            // When the user explicitly approved "Turn off X" or "Turn on X" on the confirmation
            // sheet and a poll already flipped the device into that state while the sheet was open,
            // calling `togglePrimary` would reverse the action the user just confirmed.
            if didConfirm, !isMomentary, device.isActiveOn != target.isActiveOn {
                finish(
                    device.isActiveOn
                        ? L10n.format("%@ 已经开启", "%@ is already on", device.name)
                        : L10n.format("%@ 已经关闭", "%@ is already off", device.name),
                    store: store
                )
                return
            }
            let previousToastId = store.toastNotice?.id
            guard let task = store.togglePrimary(device, offersSwitchLightMark: false) else {
                let cancellationOrRejection = (store.toastNotice?.id != previousToastId)
                    ? store.toastNotice?.message
                    : nil
                finish(
                    store.primaryToggleFailureMessage(
                        cancellationOrRejection ?? (
                            isMomentary
                                ? L10n.format("%@ 触发失败", "Failed to trigger %@", device.name)
                                : L10n.format("%@ 响应失败", "%@ failed to respond", device.name)
                        ),
                        for: device
                    ),
                    isError: true,
                    store: store
                )
                return
            }
            guard await task.value == true else {
                finish(
                    store.primaryToggleFailureMessage(
                        isMomentary
                            ? L10n.format("%@ 触发失败", "Failed to trigger %@", device.name)
                            : L10n.format("%@ 响应失败", "%@ failed to respond", device.name),
                        for: device
                    ),
                    isError: true,
                    store: store
                )
                return
            }
            let isOnNow = store.devices.first(where: { $0.id == device.id })?.isActiveOn ?? false
            if isMomentary {
                finish(
                    L10n.format("已触发 %@", "Triggered %@", device.name),
                    store: store
                )
                return
            }
            finish(
                isOnNow
                    ? L10n.format("已打开 %@", "Turned on %@", device.name)
                    : L10n.format("已关闭 %@", "Turned off %@", device.name),
                store: store
            )
        case .power(let isOn):
            let outcome = await store.executeURLPower(deviceId: target.id, isOn: isOn)
            finish(outcome.message, isError: outcome.isError, store: store)
        case .brightness(let percent):
            let outcome = await store.executeURLBrightness(deviceId: target.id, percent: percent)
            finish(outcome.message, isError: outcome.isError, store: store)
        case .colorTemp(let kelvin):
            let outcome = await store.executeURLColorTemp(deviceId: target.id, kelvin: kelvin)
            finish(outcome.message, isError: outcome.isError, store: store)
        case .temperature(let celsius):
            let outcome = await store.executeURLTemperature(deviceId: target.id, celsius: celsius)
            finish(outcome.message, isError: outcome.isError, store: store)
        case .fan(let percent, let preset):
            let outcome = await store.executeURLFan(deviceId: target.id, percent: percent, preset: preset)
            finish(outcome.message, isError: outcome.isError, store: store)
        case .coverPosition(let percent):
            let outcome = await store.executeURLCoverPosition(deviceId: target.id, percent: percent)
            finish(outcome.message, isError: outcome.isError, store: store)
        case .volume(let percent):
            let outcome = await store.executeURLVolume(deviceId: target.id, percent: percent)
            finish(outcome.message, isError: outcome.isError, store: store)
        case .mute(let isMuted):
            let outcome = await store.executeURLMute(deviceId: target.id, isMuted: isMuted)
            finish(outcome.message, isError: outcome.isError, store: store)
        case .mediaPlayPause:
            let outcome = await store.executeURLMediaPlayPause(deviceId: target.id)
            finish(outcome.message, isError: outcome.isError, store: store)
        case .focus:
            let outcome = store.focusURLDevice(deviceId: target.id)
            finish(outcome.message, isError: outcome.isError, store: store)
            if !outcome.isError {
                openMenuBarWindowIfNeeded()
            }
        }
    }

    private func finish(
        _ message: String,
        isError: Bool = false,
        store: HomeStore
    ) {
        store.showToast(message, isError: isError)
        HotkeyAndNotificationManager.shared.deliverExternalActionNotification(
            title: L10n.tr("MenuBarHome 外部链接", "MenuBarHome external link"),
            body: message
        )
    }
}
