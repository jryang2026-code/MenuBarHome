import Foundation

// MARK: - URL Command Execution (#20, #57, #176)

/// Runs the commands a `menumijia://` (or `menubarhome://`) link asks for. Every path shares one
/// lock-screen check, one hazard confirmation, and one optimistic write, so an external link
/// cannot reach a device by a route the panel would refuse.
extension HomeStore {
    public typealias URLControlResult = (handled: Bool, message: String, isError: Bool)

    /// All visible devices across all rooms (ignoring the panel's temporary `listCut` filter),
    /// respecting hidden devices, offline hiding, and light-group folding.
    public var panelVisibleDevices: [SmartDevice] {
        let baseVisible = devices.filter { dev in
            if hiddenDeviceIds.contains(dev.id) { return false }
            if hideOfflineDevices && !dev.isOnline { return false }
            return showsDeviceCategory(dev)
        }
        guard hideGroupedLights, !lightGroupOwners.isEmpty else { return baseVisible }
        let listed = Dictionary(baseVisible.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var folded: Set<String> = []
        for device in baseVisible {
            guard let groupDid = lightGroupOwners[device.id],
                  let group = listed[groupDid],
                  group.isOnline else { continue }
            folded.insert(device.id)
        }
        return baseVisible.filter { !folded.contains($0.id) }
    }

    /// Scenes an external entry point may list and trigger: empty when Home Assistant is turned off
    /// outside demo mode.
    public var visibleScenes: [HomeScene] {
        scenes.filter { homeBackend == .demo || evaluateSceneControlGate(sceneId: $0.id).allowed }
    }

    /// Executes a built-in quick action or undo scene requested via `menumijia://scene?name=...`.
    public func executeBuiltInURLScene(_ builtIn: BuiltInURLScene) async -> (message: String, isError: Bool) {
        switch builtIn {
        case .lightsOff, .softNightLight, .climateSleepOff:
            guard let action = builtIn.quickAction else {
                return (L10n.tr("不支持的快捷动作", "Unsupported quick action"), true)
            }
            guard let task = executeQuickAction(
                action, undoBannerDuration: nil, recordsHabits: true, respectScreenLock: true
            ) else {
                return (
                    L10n.tr("当前无需执行「\(action.title)」", "No devices need \"\(action.title)\""),
                    false
                )
            }
            let outcome = await task.value
            return outcome.externalResult(
                success: L10n.tr("已执行「\(action.title)」", "Executed \"\(action.title)\""),
                incomplete: L10n.tr("「\(action.title)」未完成", "\"\(action.title)\" incomplete")
            )

        case .allOff:
            let targetCount = allOffTargets.count
            guard let task = turnAllOff() else {
                return (L10n.tr("当前没有开启的设备", "No active devices are currently on"), false)
            }
            let outcome = await task.value
            return outcome.externalResult(
                success: L10n.tr("已关闭 \(targetCount) 台设备", "Turned off \(targetCount) device(s)"),
                incomplete: L10n.tr("全关未完成", "Turn all off incomplete")
            )

        case .undo:
            if undoBanner != nil {
                guard let task = undoTurnAllOff() else {
                    let msg = toastNotice?.message ?? L10n.tr("设备状态已变化，无法撤销", "Device state changed; cannot undo")
                    return (msg, true)
                }
                await task.value
                let msg = toastNotice?.message ?? L10n.tr("已恢复关闭前的状态", "Restored previous device states")
                let isErr = toastNotice?.isError ?? false
                return (msg, isErr)
            }
            _ = await runAssistantCommand("撤销")
            switch assistantState {
            case .done(let reply), .awaitingChoice(let reply):
                return (reply, false)
            case .failed(let reason):
                return (reason, true)
            case .thinking, .idle:
                return (L10n.tr("没有可以撤销的操作", "Nothing to undo"), true)
            }
        }
    }

    private func urlControllable(_ device: SmartDevice) -> (device: SmartDevice?, refusal: URLControlResult?) {
        if let reason = capabilityWriteRejection(for: device) {
            let msg = reason.userMessage
            showToast(msg, isError: true)
            return (nil, (true, msg, true))
        }
        let previousToastId = toastNotice?.id
        guard !rejectControlWhileLocked() else {
            let msg = (toastNotice?.id != previousToastId ? toastNotice?.message : nil)
                ?? L10n.tr("屏幕已锁定，已拒绝控制", "Screen is locked; control rejected")
            return (nil, (true, msg, true))
        }
        guard device.isOnline else {
            return (nil, (true, L10n.format("%@ 当前离线", "%@ is offline", device.name), true))
        }
        return (device, nil)
    }

    /// Resolves a parameterized URL command's device id, then applies the same lock and
    /// online checks as a card control.
    private func urlControllable(deviceId: String) -> (device: SmartDevice?, refusal: URLControlResult?) {
        guard let device = devices.first(where: { $0.id == deviceId }) else {
            let gate = evaluateDeviceControlGate(deviceId: deviceId)
            let msg = gate.rejectionReason?.userMessage ?? ControlTargetRejectionReason.deviceNotFound.userMessage
            showToast(msg, isError: true)
            return (nil, (true, msg, true))
        }
        return urlControllable(device)
    }

    /// The hazard confirmation, returning the verified post-modal live device so callers never
    /// overwrite cloud updates from the modal spin.
    private func urlConfirm(
        _ operation: IntentOperation,
        for device: SmartDevice,
        forceConfirmation: Bool = false
    ) -> (device: SmartDevice?, context: ModalDeviceContext?, refusal: URLControlResult?) {
        let preConfirmToastId = toastNotice?.id
        guard let resolved = confirmAndResolveManualControl(
            operation,
            for: device,
            requireOnline: true,
            showOfflineToast: true,
            forceConfirmation: forceConfirmation
        ) else {
            let msg = (toastNotice?.id != preConfirmToastId ? toastNotice?.message : nil)
                ?? L10n.format("已取消「%@」的操作", "Cancelled the action for \"%@\"", device.name)
            return (nil, nil, (true, msg, true))
        }
        return (resolved.device, resolved.context, nil)
    }

    /// Shows `updated`, sends `commands`, and reports the outcome as a toast and URL reply.
    /// A failure or mid-flight source change rolls the row back through the control-write module.
    private func urlWrite(
        from device: SmartDevice,
        to updated: SmartDevice?,
        commands: [DeviceCommand],
        lock: Duration?,
        modalContext: ModalDeviceContext? = nil,
        habitIntents: [DeviceIntent] = [],
        success: String
    ) async -> URLControlResult {
        let expectedContext = modalContext ?? captureModalDeviceContext(for: device)
        let context = expectedContext.controlContextID
        if let reason = rejectDeviceWriteIfCapabilityDisabled(deviceId: device.id) {
            return (true, reason.userMessage, true)
        }
        guard matchesModalDeviceContext(expectedContext) else {
            let msg = L10n.tr("设备已不在面板中", "The device is no longer available")
            return (true, msg, true)
        }
        let write = beginOptimisticWrite(from: device, to: updated, lock: lock)
        do {
            for command in commands {
                if let reason = rejectDeviceWriteIfCapabilityDisabled(deviceId: device.id) {
                    if controlContextID == context {
                        revert(write, restoring: reportedDevice(for: device.id))
                    }
                    return (true, reason.userMessage, true)
                }
                guard matchesModalDeviceContext(expectedContext) else {
                    if controlContextID == context {
                        revert(write, restoring: reportedDevice(for: device.id))
                    }
                    let msg = L10n.format("已取消「%@」的操作", "Cancelled the action for \"%@\"", device.name)
                    return (true, msg, true)
                }
                try await executeDeviceCommand(command)
            }
            guard matchesModalDeviceContext(expectedContext) else {
                if controlContextID == context {
                    revert(write, restoring: reportedDevice(for: device.id))
                }
                let msg = L10n.format("已取消「%@」的操作", "Cancelled the action for \"%@\"", device.name)
                return (true, msg, true)
            }
            if !habitIntents.isEmpty { confirmManualControl(intents: habitIntents) }
            showToast(success, isError: false)
            return (true, success, false)
        } catch let blocked as CapabilityControlBlockedError {
            if controlContextID == context {
                revert(
                    write,
                    restoring: matchesModalDeviceContext(expectedContext) ? nil : reportedDevice(for: device.id)
                )
            }
            let msg = blocked.reason.userMessage
            showToast(msg, isError: true)
            return (true, msg, true)
        } catch {
            if controlContextID == context {
                revert(
                    write,
                    restoring: matchesModalDeviceContext(expectedContext) ? nil : reportedDevice(for: device.id)
                )
            }
            let msg = error is MiSessionWriteBlocked
                ? Self.miSessionBlockedMessage
                : L10n.format("%@ 响应失败", "%@ failed to respond", device.name)
            if matchesModalDeviceContext(expectedContext) {
                showToast(msg, isError: true)
            }
            return (true, msg, true)
        }
    }

    /// Drives a cover to `percent` with the command its spec supports: a position write when it has
    /// one, otherwise the open/close action word. An explicit power link therefore reaches the
    /// motor as open/close even while it is travelling; `urlConfirm` keeps the hazard gate.
    private func executeCoverPosition(
        _ device: SmartDevice,
        percent: Int,
        alwaysConfirmWindowOpener: Bool = false
    ) async -> URLControlResult {
        guard case .cover(let initialSpec) = device.kind else {
            return (false, "", false)
        }
        let clamped = max(0, min(100, percent))
        let forceWindowOpenerConfirmation = alwaysConfirmWindowOpener && initialSpec.subtype == .windowOpener
        let confirmed = urlConfirm(
            .coverPosition(clamped),
            for: device,
            forceConfirmation: forceWindowOpenerConfirmation
        )
        if let refusal = confirmed.refusal { return refusal }
        guard let current = confirmed.device,
              case .cover(var spec) = current.kind,
              spec.entityId == initialSpec.entityId else {
            return (true, L10n.tr("设备已不在面板中", "The device is no longer available"), true)
        }
        let command: DeviceCommand?
        if clamped == 100 {
            if !spec.positionWritable, let open = spec.openDescription {
                command = .setSelectOption(entityId: spec.entityId, option: open)
            } else if spec.positionWritable {
                command = .setNumberValue(entityId: spec.entityId, value: 100)
            } else if let open = spec.openDescription {
                command = .setSelectOption(entityId: spec.entityId, option: open)
            } else {
                command = nil
            }
        } else if clamped == 0 {
            if !spec.positionWritable, let close = spec.closeDescription {
                command = .setSelectOption(entityId: spec.entityId, option: close)
            } else if spec.positionWritable {
                command = .setNumberValue(entityId: spec.entityId, value: 0)
            } else if let close = spec.closeDescription {
                command = .setSelectOption(entityId: spec.entityId, option: close)
            } else {
                command = nil
            }
        } else if spec.positionWritable {
            command = .setNumberValue(entityId: spec.entityId, value: Double(clamped))
        } else {
            command = nil
        }
        guard let cmd = command else {
            return (true, L10n.format("%@ 不支持该位置调节", "%@ does not support that position", current.name), true)
        }
        let latestPos = lastCoverPositions[current.id] ?? spec.reportedPositionPercent ?? spec.positionPercent
        let origin = activeCoverOrigin(for: current.id, fallback: latestPos)
        if let previous = latestPos, clamped != previous {
            spec.motion = clamped > previous ? .opening : .closing
            spec.motionIsInferred = false
            coverCommandOrigins[current.id] = origin
        }
        spec.positionPercent = clamped
        var updated = current
        updated.kind = .cover(spec)
        let success: String
        if clamped == 100 {
            success = L10n.tr("已打开\(current.name)", "Opened \(current.name)")
        } else if clamped == 0 {
            success = L10n.tr("已关闭\(current.name)", "Closed \(current.name)")
        } else {
            success = L10n.tr("已将\(current.name)开到 \(clamped)%", "Set \(current.name) to \(clamped)%")
        }
        return await urlWrite(
            from: current, to: updated, commands: [cmd], lock: coverOptimisticLockDuration,
            modalContext: confirmed.context, success: success
        )
    }

    // MARK: - Parameterized URL Controls

    /// `menumijia://power?device=<id>&on=true|false`. An explicit state never double-flips a device
    /// whose current state the client already read. A cover is driven to the requested end instead
    /// of going through `togglePrimary`'s three-way tap, which pauses a travelling cover: `off` on
    /// an opening curtain must close it, not stop it half-way (#20). Hazard confirmation, valves
    /// and momentary buttons stay in `togglePrimary`, so one policy owns every power path.
    public func executeURLPower(deviceId: String, isOn: Bool) async -> URLControlResult {
        let check = urlControllable(deviceId: deviceId)
        guard let device = check.device else { return check.refusal ?? (false, "", false) }
        guard device.isPrimaryToggleable else {
            return (true, L10n.format("%@ 没有可直接开关的功能", "%@ has no direct power switch", device.name), true)
        }
        if device.isMomentaryButton, !isOn {
            return (true, L10n.format("%@ 是按钮类设备，只能触发", "%@ is a button device and can only be triggered", device.name), true)
        }
        if case .cover(let spec) = device.kind {
            if (isOn && spec.motion == .opening) || (!isOn && spec.motion == .closing) {
                let already = isOn
                    ? L10n.format("%@ 正在打开", "%@ is already opening", device.name)
                    : L10n.format("%@ 正在关闭", "%@ is already closing", device.name)
                return (true, already, false)
            }
            if !spec.isMoving, let position = spec.positionPercent,
               (isOn && position >= 100) || (!isOn && position <= 0) {
                let already = isOn
                    ? L10n.format("%@ 已经是打开状态", "%@ is already open", device.name)
                    : L10n.format("%@ 已经是关闭状态", "%@ is already closed", device.name)
                return (true, already, false)
            }
            return await executeCoverPosition(device, percent: isOn ? 100 : 0)
        }
        if !device.isMomentaryButton, device.isActiveOn == isOn {
            let already = isOn
                ? L10n.format("%@ 已经是打开状态", "%@ is already on", device.name)
                : L10n.format("%@ 已经是关闭状态", "%@ is already off", device.name)
            return (true, already, false)
        }
        let previousToastId = toastNotice?.id
        guard let task = togglePrimary(device, offersSwitchLightMark: false) else {
            let refusal = (toastNotice?.id != previousToastId ? toastNotice?.message : nil)
                ?? L10n.format("%@ 响应失败", "%@ failed to respond", device.name)
            return (true, primaryToggleFailureMessage(refusal, for: device), true)
        }
        guard await task.value else {
            return (
                true,
                primaryToggleFailureMessage(
                    L10n.format("%@ 响应失败", "%@ failed to respond", device.name),
                    for: device
                ),
                true
            )
        }
        if device.isMomentaryButton {
            return (true, L10n.format("已触发 %@", "Triggered %@", device.name), false)
        }
        let isOnNow = devices.first(where: { $0.id == device.id })?.isActiveOn ?? isOn
        let message = isOnNow
            ? L10n.format("已打开 %@", "Turned on %@", device.name)
            : L10n.format("已关闭 %@", "Turned off %@", device.name)
        return (true, message, false)
    }

    /// `menumijia://brightness?device=<id>&percent=...`. Zero turns the light off: Home Assistant
    /// clamps `brightness_pct` to 1, so a brightness write of zero would turn the light on instead.
    public func executeURLBrightness(deviceId: String, percent: Int) async -> URLControlResult {
        let check = urlControllable(deviceId: deviceId)
        guard let device = check.device else { return check.refusal ?? (false, "", false) }
        guard case .light(let initialSpec) = device.kind else {
            return (true, L10n.format("%@ 不是灯具", "%@ is not a light", device.name), true)
        }
        let clamped = max(0, min(100, percent))
        if clamped > 0, !initialSpec.brightnessWritable {
            return (true, L10n.format("%@ 不支持调光", "%@ does not support dimming", device.name), true)
        }
        if clamped == 0, !initialSpec.powerWritable {
            return (true, L10n.format("%@ 不支持关闭", "%@ cannot be turned off", device.name), true)
        }
        let confirmed = urlConfirm(clamped > 0 ? .brightness(clamped) : .power(false), for: device)
        if let refusal = confirmed.refusal { return refusal }
        guard let current = confirmed.device,
              case .light(var spec) = current.kind,
              spec.entityId == initialSpec.entityId else {
            return (true, L10n.tr("设备已不在面板中", "The device is no longer available"), true)
        }
        spec.isOn = clamped > 0
        spec.brightnessPercent = clamped
        var updated = current
        updated.kind = .light(spec)
        if clamped > 0 { recordManualLightUse(current.id) }
        let commands: [DeviceCommand] = clamped > 0
            ? [.setLightBrightness(entityId: spec.entityId, percent: clamped)]
            : [.setLightPower(entityId: spec.entityId, isOn: false)]
        let habitIntents: [DeviceIntent] = clamped > 0
            ? [.init(targetId: current.id, operation: .brightness(clamped))]
            : []
        let success = clamped > 0
            ? L10n.tr("已将\(current.name)亮度调到 \(clamped)%", "Set \(current.name) brightness to \(clamped)%")
            : L10n.tr("已关闭\(current.name)", "Turned off \(current.name)")
        return await urlWrite(
            from: current, to: updated, commands: commands, lock: .seconds(2.5),
            modalContext: confirmed.context, habitIntents: habitIntents, success: success
        )
    }

    /// `menumijia://color-temp?device=<id>&kelvin=...`, clamped to the light's own range.
    public func executeURLColorTemp(deviceId: String, kelvin: Int) async -> URLControlResult {
        let check = urlControllable(deviceId: deviceId)
        guard let device = check.device else { return check.refusal ?? (false, "", false) }
        guard case .light(let initialSpec) = device.kind else {
            return (true, L10n.format("%@ 不是灯具", "%@ is not a light", device.name), true)
        }
        guard initialSpec.colorWritable else {
            return (true, L10n.format("%@ 不支持调节色温", "%@ does not support colour temperature", device.name), true)
        }
        let clamped = max(initialSpec.minKelvin, min(initialSpec.maxKelvin, kelvin))
        let confirmed = urlConfirm(.colorTemperature(clamped), for: device)
        if let refusal = confirmed.refusal { return refusal }
        guard let current = confirmed.device,
              case .light(var spec) = current.kind,
              spec.entityId == initialSpec.entityId else {
            return (true, L10n.tr("设备已不在面板中", "The device is no longer available"), true)
        }
        spec.isOn = true
        spec.colorTempKelvin = clamped
        spec.currentEffect = nil
        var updated = current
        updated.kind = .light(spec)
        recordManualLightUse(current.id)
        return await urlWrite(
            from: current, to: updated,
            commands: [.setLightColorTemp(entityId: spec.entityId, kelvin: clamped)],
            lock: .seconds(2.5),
            modalContext: confirmed.context,
            habitIntents: [.init(targetId: current.id, operation: .colorTemperature(clamped))],
            success: L10n.tr("已将\(current.name)色温调到 \(clamped)K", "Set \(current.name) colour temperature to \(clamped)K")
        )
    }

    /// `menumijia://temperature?device=<id>&celsius=...`, clamped to the spec's range and snapped to
    /// its step, so a 0.5 °C thermostat never receives 25.3 °C.
    public func executeURLTemperature(deviceId: String, celsius: Double) async -> URLControlResult {
        let check = urlControllable(deviceId: deviceId)
        guard let device = check.device else { return check.refusal ?? (false, "", false) }
        guard case .climate(let initialSpec) = device.kind else {
            return (true, L10n.format("%@ 不是温控设备", "%@ is not a climate device", device.name), true)
        }
        guard initialSpec.temperatureWritable else {
            return (true, L10n.format("%@ 不支持设定温度", "%@ does not accept a target temperature", device.name), true)
        }
        let target = Self.snappedTemperature(celsius, lowerBound: initialSpec.minTemp, upperBound: initialSpec.maxTemp, step: initialSpec.step)
        let targetText = IntentReply.formatTemperature(target)
        if target == initialSpec.targetTemperature {
            return (true, L10n.tr("\(device.name) 的目标温度已经是 \(targetText)°C", "\(device.name) is already set to \(targetText) °C"), false)
        }
        let confirmed = urlConfirm(.targetTemperature(target), for: device)
        if let refusal = confirmed.refusal { return refusal }
        guard let current = confirmed.device,
              case .climate(var spec) = current.kind,
              spec.entityId == initialSpec.entityId,
              spec.temperatureWritable else {
            return (true, L10n.tr("设备已不在面板中", "The device is no longer available"), true)
        }
        spec.targetTemperature = target
        var updated = current
        updated.kind = .climate(spec)
        return await urlWrite(
            from: current, to: updated,
            commands: [.setClimateTemperature(entityId: spec.entityId, temperature: target)],
            lock: .seconds(2.5),
            modalContext: confirmed.context,
            habitIntents: [.init(targetId: current.id, operation: .targetTemperature(target))],
            success: L10n.tr("已将\(current.name)设定为 \(targetText)°C", "Set \(current.name) to \(targetText) °C")
        )
    }

    /// `menumijia://fan?device=<id>&percent=...` or `&preset=...`. A preset must be one the device
    /// publishes; guessing a mode the firmware lacks would make the fixture and the device disagree.
    public func executeURLFan(deviceId: String, percent: Int?, preset: String?) async -> URLControlResult {
        let check = urlControllable(deviceId: deviceId)
        guard let device = check.device else { return check.refusal ?? (false, "", false) }
        guard case .fan(var spec) = device.kind else {
            return (true, L10n.format("%@ 不是风扇或空气净化器", "%@ is not a fan or purifier", device.name), true)
        }
        if let percent {
            guard spec.speedWritable,
                  Self.fanPercentageChange(device, percent: percent) != nil else {
                return (true, L10n.format("%@ 不支持调节风速", "%@ does not support fan speed", device.name), true)
            }
            let initialEntityId = spec.entityId
            let confirmed = urlConfirm(.power(true), for: device)
            if let refusal = confirmed.refusal { return refusal }
            guard let current = confirmed.device,
                  case .fan(let currentSpec) = current.kind,
                  currentSpec.entityId == initialEntityId,
                  currentSpec.speedWritable,
                  let change = Self.fanPercentageChange(current, percent: percent) else {
                return (true, L10n.tr("设备已不在面板中", "The device is no longer available"), true)
            }
            let clamped = max(1, min(100, percent))
            let habitIntents = change.favoritePreset.map {
                [DeviceIntent(targetId: current.id, operation: .fanSpeed($0))]
            } ?? []
            return await urlWrite(
                from: current, to: change.updated, commands: [change.command], lock: .seconds(2.5),
                modalContext: confirmed.context, habitIntents: habitIntents,
                success: L10n.tr("已将\(current.name)风速调到 \(clamped)%", "Set \(current.name) fan speed to \(clamped)%")
            )
        }
        guard let wanted = preset else {
            return (true, L10n.tr("缺少风速百分比或档位", "A fan speed or preset is required"), true)
        }
        let matched = FanSpeedMatcher.match(wanted, in: spec.availablePresetModes)
            ?? spec.availablePresetModes.first {
                $0.caseInsensitiveCompare(wanted) == .orderedSame
                    || $0.localizedCaseInsensitiveContains(wanted)
            }
        guard let matched else {
            if spec.availablePresetModes.isEmpty {
                return (
                    true,
                    L10n.tr(
                        "\(device.name) 没有可用的风速档位",
                        "\(device.name) has no preset modes available"
                    ),
                    true
                )
            }
            let options = spec.availablePresetModes.prefix(6).joined(separator: ", ")
            let message = L10n.tr(
                "\(device.name) 没有「\(wanted)」档位，可选：\(options)",
                "\(device.name) has no \"\(wanted)\" mode; available: \(options)"
            )
            return (true, message, true)
        }
        spec.isOn = true
        spec.presetMode = matched
        var updated = device
        updated.kind = .fan(spec)
        return await urlWrite(
            from: device, to: updated,
            commands: [.setFanPresetMode(entityId: spec.entityId, presetMode: matched)],
            lock: .seconds(2.2),
            habitIntents: [.init(targetId: device.id, operation: .fanSpeed(matched))],
            success: L10n.tr("已将\(device.name)设为\(matched)档", "Set \(device.name) to \(matched)")
        )
    }

    /// `menumijia://cover-position?device=<id>&percent=0…100` (garage door / window opener always confirm).
    public func executeURLCoverPosition(deviceId: String, percent: Int) async -> URLControlResult {
        let check = urlControllable(deviceId: deviceId); guard let device = check.device else { return check.refusal ?? (false, "", false) }
        guard case .cover = device.kind else { return (true, L10n.format("%@ 不是窗帘或门窗设备", "%@ is not a cover device", device.name), true) }
        return await executeCoverPosition(device, percent: percent, alwaysConfirmWindowOpener: true)
    }

    /// `menumijia://volume?device=<id>&percent=0…100`.
    public func executeURLVolume(deviceId: String, percent: Int) async -> URLControlResult {
        let check = urlControllable(deviceId: deviceId); guard let device = check.device else { return check.refusal ?? (false, "", false) }
        let clamped = max(0, min(100, percent)); var updated = device; let mediaEid: String
        switch device.kind {
        case .speaker(var s): guard s.volumeWritable else { return (true, L10n.format("%@ 不支持调节音量", "%@ does not support volume control", device.name), true) }; s.volumePercent = clamped; s.volumePresent = true; updated.kind = .speaker(s); mediaEid = s.mediaEntityId
        case .tv(var s): guard s.volumeWritable else { return (true, L10n.format("%@ 不支持调节音量", "%@ does not support volume control", device.name), true) }; s.volumePercent = clamped; s.volumePresent = true; updated.kind = .tv(s); mediaEid = s.mediaEntityId
        default: return (true, L10n.format("%@ 不是电视或音箱", "%@ is not a TV or speaker", device.name), true)
        }
        return await urlWrite(from: device, to: updated, commands: [.mediaSetVolume(entityId: mediaEid, volumeLevel: Double(clamped) / 100.0)], lock: .seconds(2.5), success: L10n.tr("已将\(device.name)音量调到 \(clamped)%", "Set \(device.name) volume to \(clamped)%"))
    }

    /// `menumijia://mute?device=<id>&muted=true|false`.
    public func executeURLMute(deviceId: String, isMuted: Bool) async -> URLControlResult {
        let check = urlControllable(deviceId: deviceId); guard let device = check.device else { return check.refusal ?? (false, "", false) }
        var updated = device; let entityId: String; let wasMuted: Bool
        switch device.kind {
        case .speaker(var s): guard let eid = s.muteSwitchEntityId else { return (true, L10n.format("%@ 不支持静音控制", "%@ does not support mute", device.name), true) }; wasMuted = s.isMuted; s.isMuted = isMuted; updated.kind = .speaker(s); entityId = eid
        case .tv(var s): guard let eid = s.muteSwitchEntityId else { return (true, L10n.format("%@ 不支持静音控制", "%@ does not support mute", device.name), true) }; wasMuted = s.isMuted; s.isMuted = isMuted; updated.kind = .tv(s); entityId = eid
        default: return (true, L10n.format("%@ 不是电视或音箱", "%@ is not a TV or speaker", device.name), true)
        }
        if wasMuted == isMuted { return (true, isMuted ? L10n.format("%@ 已经是静音状态", "%@ is already muted", device.name) : L10n.format("%@ 已经取消静音", "%@ is already unmuted", device.name), false) }
        return await urlWrite(from: device, to: updated, commands: [.setSwitch(entityId: entityId, isOn: isMuted)], lock: .seconds(2.0), success: isMuted ? L10n.format("已将 %@ 静音", "Muted %@", device.name) : L10n.format("已取消 %@ 静音", "Unmuted %@", device.name))
    }

    /// `menumijia://media-play-pause?device=<id>`.
    public func executeURLMediaPlayPause(deviceId: String) async -> URLControlResult {
        let check = urlControllable(deviceId: deviceId); guard let device = check.device else { return check.refusal ?? (false, "", false) }
        let target: (String, Bool)? = switch device.kind { case .speaker(let s): (s.mediaEntityId, s.playback?.canPlayPause == true); case .tv(let s): (s.mediaEntityId, s.playback?.canPlayPause == true); default: nil }
        guard let (eid, ok) = target else { return (true, L10n.format("%@ 不是电视或音箱", "%@ is not a TV or speaker", device.name), true) }
        guard ok else { return (true, L10n.format("%@ 不支持播放/暂停控制", "%@ does not support play/pause", device.name), true) }
        return await urlWrite(from: device, to: nil, commands: [.mediaPlayPause(entityId: eid)], lock: nil, success: L10n.format("已切换 %@ 播放状态", "Toggled playback on %@", device.name))
    }

    /// `menumijia://focus?device=<id>`: shows that device's drawer. Navigation only, so it runs
    /// without the confirmation sheet; the list cut is replaced so the card is actually on screen.
    public func focusURLDevice(deviceId: String) -> URLControlResult {
        guard let device = devices.first(where: { $0.id == deviceId }) else {
            return (true, L10n.tr("设备已不在面板中", "The device is no longer available"), true)
        }
        guard !rejectControlWhileLocked() else {
            let message = toastNotice?.message ?? screenLockBlockedMessage
            return (true, message, true)
        }
        guard panelVisibleDevices.contains(where: { $0.id == device.id }) else {
            return (true, L10n.tr("\(device.name) 在面板里被隐藏了", "\(device.name) is hidden in the panel"), true)
        }
        let roomId = device.roomId.trimmingCharacters(in: .whitespacesAndNewlines)
        selectRoom(roomId.isEmpty ? nil : roomId)
        focusedDeviceId = device.id
        expandedDeviceId = hasDetailDrawer(for: device) ? device.id : nil
        return (true, L10n.tr("已定位到 \(device.name)", "Focused \(device.name)"), false)
    }

    nonisolated static func snappedTemperature(
        _ value: Double,
        lowerBound: Double,
        upperBound: Double,
        step: Double
    ) -> Double {
        let clamped = Swift.min(Swift.max(value, lowerBound), upperBound)
        guard step > 0 else { return clamped }
        let snapped = ((clamped - lowerBound) / step).rounded() * step + lowerBound
        return Swift.min(Swift.max(snapped, lowerBound), upperBound)
    }
}
