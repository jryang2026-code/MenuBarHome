import Foundation

/// The verdict of a bulk action that an external entry point can report on its own, instead of
/// reading whatever toast happens to be on screen (a stale expiry toast from an earlier tap must
/// not turn a completed LAN-only action into an error, and a refused batch must not report the
/// success title it captured before sending).
public enum BulkWriteOutcome: Equatable, Sendable {
    /// Every command was accepted.
    case completed
    /// At least one device refused a command for a reason other than the expired Mi session.
    /// The rows and the undo banner already show which.
    case partial
    /// The expired Mi session refused at least one device. Nothing that needed Mi was sent; the
    /// persistent expiry toast explains it.
    case refusedByMiSession
}

extension BulkWriteOutcome {
    /// The message and `isError` an external caller (`menumijia://`, Raycast) reports.
    public func externalResult(success: String, incomplete: String) -> (message: String, isError: Bool) {
        switch self {
        case .completed: return (success, false)
        case .partial: return (incomplete, true)
        case .refusedByMiSession: return (HomeStore.miSessionBlockedMessage, true)
        }
    }
}

/// A quick action or 全关 whose commands are still being sent, keyed by the undo banner it created.
///
/// `undoTurnAllOff` flips `isStopped` synchronously and then waits on `task`, so a batch command can
/// never land after the restore that took it back. `attemptedDeviceIds` records a device before its
/// command is sent, so the command in flight at undo time is included — it may already have reached
/// the device. Once `isStopped` is set the set is final: the loop checks the stop before it records.
@MainActor
final class RunningBatch {
    /// Predecessor batch in a queued chain (local light groups) whose hardware writes or
    /// optimistic state this batch superseded for `deviceIds`.
    struct PredecessorLink {
        let batch: RunningBatch
        let deviceIds: Set<String>
    }

    let task: Task<BulkWriteOutcome, Never>
    /// The action's optimistic write per device. Undo compares the row revision through `ownsRow`,
    /// so a device a newer write took keeps its own state instead of being restored to this
    /// action's snapshot.
    let writes: [String: OptimisticWrite]
    var isStopped = false
    var attemptedDeviceIds: Set<String> = []
    /// Night light writes brightness first; a rapid undo must not restore colour or effect
    /// until its second write actually started. Other batch types do not track per-field progress.
    var nightLightAttempts: [String: Int]?
    /// Devices this batch skipped because a newer write owns their row.
    var takenOverDeviceIds: Set<String> = []
    /// Devices skipped before send because eligibility/policy was revoked mid-batch (#661).
    var policyRevokedDeviceIds: Set<String> = []
    /// Optional local-light-group hook so revoking a switch's light mark drops pending writes immediately.
    var revokePendingDevice: ((String) -> Void)?
    /// Queued predecessor batches linked to this batch for superseded devices (#660).
    var predecessorLinks: [PredecessorLink] = []
    /// Direct local-light-group predecessor batches this batch waits behind, even on disjoint fields.
    var queuedBehindBatches: [RunningBatch] = []
    /// True once this batch's task has completed and unregistered itself from `runningBatches`.
    var isFinished = false
    /// Pre-chain device baselines per device ID, preserved across superseded queued writes (#660).
    var baselineDevices: [String: SmartDevice] = [:]
    /// Union of optimistic fields touched across this batch and any superseded predecessors, per device.
    var chainTouchedFields: [String: Set<OptimisticField>] = [:]
    /// Devices in this batch that a newer queued batch superseded.
    var supersededDeviceIds: Set<String> = []

    init(task: Task<BulkWriteOutcome, Never>, writes: [String: OptimisticWrite]) {
        self.task = task
        self.writes = writes
    }

    /// All devices attempted by this batch or any linked predecessor batch for the corresponding
    /// device subset (#660).
    func chainAttemptedDeviceIds(restrictedTo allowedDeviceIds: Set<String>? = nil) -> Set<String> {
        var result = allowedDeviceIds.map { attemptedDeviceIds.intersection($0) } ?? attemptedDeviceIds
        var worklist: [(batch: RunningBatch, allowed: Set<String>?)] = [(self, allowedDeviceIds)]
        var visitedByBatch: [ObjectIdentifier: Set<String>] = [:]
        while let current = worklist.popLast() {
            for link in current.batch.predecessorLinks {
                let scoped = current.allowed.map { link.deviceIds.intersection($0) } ?? link.deviceIds
                guard !scoped.isEmpty else { continue }
                let id = ObjectIdentifier(link.batch)
                let seen = visitedByBatch[id] ?? []
                let fresh = scoped.subtracting(seen)
                guard !fresh.isEmpty else { continue }
                visitedByBatch[id] = seen.union(fresh)
                result.formUnion(link.batch.attemptedDeviceIds.intersection(fresh))
                worklist.append((link.batch, fresh))
            }
        }
        return result
    }

    /// Stops this batch for undo, and also stops any linked predecessor whose writes were all
    /// superseded so a late failure on its in-flight command stays silent after undo (#660).
    func stopForUndo() {
        var worklist: [RunningBatch] = [self]
        var seen: Set<ObjectIdentifier> = [ObjectIdentifier(self)]
        while let current = worklist.popLast() {
            current.isStopped = true
            for link in current.predecessorLinks {
                let predecessor = link.batch
                let id = ObjectIdentifier(predecessor)
                guard !seen.contains(id) else { continue }
                if predecessor.writes.keys.allSatisfy({ predecessor.supersededDeviceIds.contains($0) }) {
                    seen.insert(id)
                    worklist.append(predecessor)
                }
            }
        }
    }
}

// Scenes, quick actions, 全关 and the unified undo banner (#48).
extension HomeStore {
    func invalidateUndoContext() {
        controlContextID = UUID()
        readBackTickets.reset()
        releaseReadBackEcho()
        undoTimerTask?.cancel()
        undoBanner = nil
        setAssistantState(.idle)
        pendingDiffPreview = nil
        assistantSuggestions = []
        clearOptimisticLocks()
        lastCoverPositions.removeAll()
        lastHistoryRecordAt = nil
        cancelFacetWrites(for: nil)
        for task in debounceTasks.values { task.cancel() }
        debounceTasks.removeAll()
        for flight in activeSliderWrites.values { flight.task.cancel() }
        activeSliderWrites.removeAll()
        activeLocalLightGroupMemberTasks.removeAll()
        debouncedWrites.removeAll()
        manualWriteSessions.removeAll()
        // The cover drag answer and reported facet/device baselines belong to the connection that recorded them (§13).
        confirmedCoverDragAnswers.removeAll()
        lastReportedDevices.removeAll()
        lastReportedFacets.removeAll()
        // A persistent toast carries an action for the connection that raised it (the expired Mi
        // session's Scan button). Reaching demo mode or another account leaves it a dead button,
        // so it must end with the context that created it (§13). A suspended prompt is dropped too,
        // so the end of whatever ordinary toast is on screen cannot bring it back.
        isSessionToastSuspended = false
        if toastNotice?.persistent == true { dismissToast() }
        // Safety alerts, doorbell presses, and cleared rows belong to the connection that recorded
        // them: an alert's 立即关闭 names an entity of that home, a doorbell press must not carry
        // across homes or suppress a matching key there, and a row cleared there would arrive
        // already hidden in the next one (§13).
        recentSafetyAlerts = []
        recentDoorbellRings = []
        dismissedActivityIds = []
        corruptRemovalDiscardFailure = nil
    }

    // MARK: - Scenes & Built-In QuickActions with 5-Second Undo

    @discardableResult
    public func triggerScene(_ scene: HomeScene) -> Task<Bool, Never> {
        guard !rejectControlWhileLocked() else { return Task { false } }
        if let msg = capabilitySceneControlRejectionMessage(forSceneIdOrName: scene.id) {
            showToast(msg, isError: true)
            return Task { false }
        }
        if homeBackend != .demo,
           (!scenes.isEmpty || !indexedScenesById.isEmpty || hasHASource || explicitlyDisabledConnections.contains(.homeAssistant)) {
            if let reason = evaluateSceneControlRejection(sceneId: scene.id) {
                showToast(reason.userMessage, isError: true)
                return Task { false }
            }
        }
        if let reason = haCommandWriteRejection(for: scene.entityId) {
            showToast(reason.userMessage, isError: true)
            return Task { false }
        }
        guard !rejectWritesBlockedByMiSession() else { return Task { false } }
        guard !rejectControlWhileLocked() else { return Task { false } }
        return Task {
            do {
                try await executeDeviceCommand(.activateScene(entityId: scene.entityId))
                if MiCloudScene.accountID(for: scene.entityId) == nil {
                    confirmManualControl(intents: [.init(targetId: scene.id, operation: .activateScene)])
                }
                showToast(L10n.tr("已触发场景：\(scene.name)", "Activated scene: \(scene.name)"))
                return true
            } catch let blocked as ConnectionControlBlockedError {
                showToast(blocked.reason.userMessage, isError: true)
                return false
            } catch is CancellationError {
                // Declining the confirmation (or a home/connection switch behind it) is not a failure.
                return false
            } catch {
                showToast(L10n.tr("场景「\(scene.name)」执行失败", "Scene \"\(scene.name)\" failed"), isError: true)
                return false
            }
        }
    }

    /// Undo only values the device actually reported. Brightness is sent first;
    /// only an accepted colour write can have replaced the active effect.
    nonisolated static func softNightLightRestore(
        _ light: LightSpec, acceptedCount: Int
    ) -> (commands: [DeviceCommand], incomplete: Bool) {
        guard acceptedCount > 0 else { return ([], false) }
        if !light.isOn {
            return ([.setLightPower(entityId: light.entityId, isOn: false)], false)
        }

        var commands: [DeviceCommand] = []
        var incomplete = false
        if let percent = light.brightnessPercent, (1...100).contains(percent) {
            commands.append(.setLightBrightness(entityId: light.entityId, percent: percent))
        } else {
            incomplete = true
        }
        if acceptedCount > 1 {
            if let kelvin = light.colorTempKelvin, kelvin > 0,
               kelvin >= light.minKelvin, kelvin <= light.maxKelvin {
                commands.append(.setLightColorTemp(entityId: light.entityId, kelvin: kelvin))
            } else {
                incomplete = true
            }
            if let effect = light.currentEffect {
                if let supported = light.availableEffects.first(where: { $0.caseInsensitiveCompare(effect) == .orderedSame }) {
                    commands.append(.setLightEffect(entityId: light.entityId, effect: supported))
                } else {
                    incomplete = true
                }
            }
        }
        return (commands, incomplete)
    }

    @discardableResult
    public func executeQuickAction(
        _ action: QuickAction,
        undoBannerDuration: TimeInterval? = nil,
        recordsHabits: Bool = true,
        respectScreenLock: Bool = true
    ) -> Task<BulkWriteOutcome, Never>? {
        if respectScreenLock, rejectControlWhileLocked() { return nil }
        // Every quick action targets Mi rows only, so a blocked session means no target can be
        // sent: refuse before building rows or a banner instead of flashing them and taking them back.
        if rejectWritesBlockedByMiSession() { return Task { .refusedByMiSession } }
        let previousSnapshot = devices
        var commands: [(deviceId: String, command: DeviceCommand)] = []
        var restoreCommands: [(deviceId: String, command: DeviceCommand)] = []
        var affectedDeviceIds: Set<String> = []
        var habitIntents: [DeviceIntent] = []
        var nightLightPrevious: [String: LightSpec] = [:]
        // One write per device: a device that sends two commands (softNightLight) is rolled back once.
        var writes: [String: OptimisticWrite] = [:]

        switch action {
        case .lightsOff:
            for idx in devices.indices where devices[idx].isOnline && capabilityWriteRejection(for: devices[idx]) == nil {
                let previous = devices[idx]
                guard case .light(var s) = previous.kind, s.isOn, s.powerWritable else { continue }
                let deviceId = previous.id
                affectedDeviceIds.insert(deviceId)
                habitIntents.append(.init(targetId: deviceId, operation: .power(false)))
                commands.append((deviceId, .setLightPower(entityId: s.entityId, isOn: false)))
                restoreCommands.append((deviceId, .setLightPower(entityId: s.entityId, isOn: true)))
                s.isOn = false
                var updated = previous
                updated.kind = .light(s)
                writes[deviceId] = beginOptimisticWrite(from: previous, to: updated, lock: .seconds(3.0))
            }

        case .softNightLight:
            var targetIndices = devices.indices.filter { idx in
                guard devices[idx].isOnline,
                      capabilityWriteRejection(for: devices[idx]) == nil,
                      case .light(let s) = devices[idx].kind else { return false }
                return s.isOn && s.brightnessWritable && s.colorWritable
            }
            if targetIndices.isEmpty {
                let isOnlineLight = { (dev: SmartDevice) -> Bool in
                    guard dev.isOnline, self.capabilityWriteRejection(for: dev) == nil else { return false }
                    if case .light(let spec) = dev.kind {
                        return spec.brightnessWritable && spec.colorWritable && spec.powerWritable
                    }
                    return false
                }
                // Prefer the light the user last switched on by hand; otherwise the first light (#36).
                let fallbackIdx = lastManuallyUsedLightId.flatMap { lastLightId in
                    devices.indices.first(where: { isOnlineLight(devices[$0]) && devices[$0].id == lastLightId })
                } ?? devices.indices.first(where: { isOnlineLight(devices[$0]) })
                if let fallbackIdx {
                    targetIndices = [fallbackIdx]
                    if lastManuallyUsedLightId == nil {
                        // No manual pick yet: remember the light this action chose so the next tap is stable.
                        recordManualLightUse(devices[fallbackIdx].id)
                    }
                }
            }
            for idx in targetIndices {
                let previous = devices[idx]
                guard case .light(var s) = previous.kind else { continue }
                let deviceId = previous.id
                affectedDeviceIds.insert(deviceId)
                let targetKelvin = s.maxKelvin >= s.minKelvin
                    ? min(s.maxKelvin, max(s.minKelvin, 2700)) : max(s.minKelvin, 2700)
                habitIntents.append(.init(targetId: deviceId, operation: .brightness(15)))
                habitIntents.append(.init(targetId: deviceId, operation: .colorTemperature(targetKelvin)))
                nightLightPrevious[deviceId] = s
                commands.append((deviceId, .setLightBrightness(entityId: s.entityId, percent: 15)))
                commands.append((deviceId, .setLightColorTemp(entityId: s.entityId, kelvin: targetKelvin)))
                restoreCommands += Self.softNightLightRestore(s, acceptedCount: 2).commands.map { (deviceId, $0) }
                s.isOn = true
                s.brightnessPercent = 15
                s.colorTempKelvin = targetKelvin
                s.currentEffect = nil
                var updated = previous
                updated.kind = .light(s)
                writes[deviceId] = beginOptimisticWrite(from: previous, to: updated, lock: .seconds(3.0))
            }

        case .climateSleepOff:
            for idx in devices.indices where devices[idx].isOnline && capabilityWriteRejection(for: devices[idx]) == nil {
                let previous = devices[idx]
                let deviceId = previous.id
                switch previous.kind {
                case .climate(var s) where s.isOn && s.hvacMode != "off" && s.powerWritable:
                    let prevMode = s.hvacMode
                    affectedDeviceIds.insert(deviceId)
                    habitIntents.append(.init(targetId: deviceId, operation: .power(false)))
                    commands.append((deviceId, .setClimatePower(entityId: s.entityId, isOn: false, fallbackMode: prevMode)))
                    restoreCommands.append((deviceId, .setClimatePower(entityId: s.entityId, isOn: true, fallbackMode: prevMode)))
                    s.isOn = false
                    s.hvacMode = "off"
                    var updated = previous
                    updated.kind = .climate(s)
                    writes[deviceId] = beginOptimisticWrite(from: previous, to: updated, lock: .seconds(3.0))
                case .fan(var s) where s.isOn && s.powerWritable:
                    affectedDeviceIds.insert(deviceId)
                    habitIntents.append(.init(targetId: deviceId, operation: .power(false)))
                    commands.append((deviceId, .setFanPower(entityId: s.entityId, isOn: false)))
                    restoreCommands.append((deviceId, .setFanPower(entityId: s.entityId, isOn: true)))
                    s.isOn = false
                    var updated = previous
                    updated.kind = .fan(s)
                    writes[deviceId] = beginOptimisticWrite(from: previous, to: updated, lock: .seconds(3.0))
                default:
                    break
                }
            }
        }

        guard !commands.isEmpty else {
            showToast(L10n.tr("当前无需执行「\(action.title)」", "No devices need \"\(action.title)\""))
            return nil
        }

        let bannerTitle = L10n.tr("已执行「\(action.title)」", "Executed \"\(action.title)\"")
        let bannerId: UUID
        if restoreCommands.isEmpty {
            // The action still runs when nothing can be safely undone. An older banner must not
            // stay up, where its 撤销 would read as undoing this action.
            undoTimerTask?.cancel()
            undoBanner = nil
            bannerId = UUID()
        } else {
            scheduleUndoBanner(
                title: bannerTitle,
                restoreCommands: restoreCommands.map(\.command),
                previousDevices: previousSnapshot,
                deviceCount: affectedDeviceIds.count,
                habitReceipt: nil,
                duration: undoBannerDuration
            )
            guard let scheduledId = undoBanner?.id else { return nil }
            bannerId = scheduledId
        }

        let context = controlContextID
        let deviceNames = Dictionary(devices.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        let task = Task { () -> BulkWriteOutcome in
            // Every exit drops the registration, so a later undo never waits on a finished batch.
            defer { runningBatches[bannerId] = nil }
            guard let outcome = await runBatchCommands(
                commands, context: context, batchId: bannerId, writes: writes, respectScreenLock: respectScreenLock
            ) else { return .partial }
            // Undo needs this report after this task ends: a device a newer write took before its
            // send keeps its own state and must not receive a restore command.
            if undoBanner?.id == bannerId { undoBanner?.attemptedDeviceIds = outcome.attemptedDeviceIds }
            let failedDeviceIds = outcome.failedDeviceIds
            let lockBlockedDeviceIds = outcome.screenLockBlockedDeviceIds
            let refusedDeviceIds = Set(
                failedDeviceIds.union(lockBlockedDeviceIds).filter { outcome.acceptedByDevice[$0] == nil }
            )
            let droppedDeviceIds = refusedDeviceIds.union(outcome.takenOverDeviceIds)
            var incompleteNightLightUndo = false
            if !droppedDeviceIds.isEmpty {
                // Devices that accepted no command get their optimistic row back.
                revertRefusedBatchWrites(refusedDeviceIds, writes: writes)
            }
            if action == .softNightLight {
                // A partly accepted action gets restores only for the fields that were accepted.
                let acceptedRestores = commands.compactMap { item -> String? in
                    if case .setLightBrightness = item.command { return item.deviceId }
                    return nil
                }.flatMap { deviceId -> [(deviceId: String, command: DeviceCommand)] in
                    guard !droppedDeviceIds.contains(deviceId), let previous = nightLightPrevious[deviceId] else { return [] }
                    let undo = Self.softNightLightRestore(previous, acceptedCount: outcome.acceptedByDevice[deviceId] ?? 0)
                    incompleteNightLightUndo = incompleteNightLightUndo || undo.incomplete
                    return undo.commands.map { (deviceId, $0) }
                }
                let undoableIds = Set(acceptedRestores.map(\.deviceId))
                let title = incompleteNightLightUndo
                    ? L10n.tr("已执行「\(action.title)」；仅可撤销部分设置", "Executed \"\(action.title)\"; only some settings can be undone")
                    : bannerTitle
                trimUndoBanner(
                    bannerId,
                    droppedDeviceIds: affectedDeviceIds.subtracting(undoableIds),
                    restoreCommands: acceptedRestores,
                    remainingDeviceCount: undoableIds.count,
                    title: title
                )
            } else if !droppedDeviceIds.isEmpty {
                trimUndoBanner(
                    bannerId,
                    droppedDeviceIds: droppedDeviceIds,
                    restoreCommands: restoreCommands,
                    remainingDeviceCount: affectedDeviceIds.subtracting(droppedDeviceIds).count,
                    title: bannerTitle
                )
            }
            // A session-refused device already has the persistent expiry toast; naming it in the
            // "did not respond" toast would blame the device and queue a second message. Devices
            // stopped by the screen lock get the lock message once instead.
            let reportedFailureIds = failedDeviceIds.subtracting(outcome.sessionRefusedDeviceIds)
            if !lockBlockedDeviceIds.isEmpty {
                if !rejectControlWhileLocked() {
                    showToast(screenLockBlockedMessage, isError: true)
                }
            } else if !reportedFailureIds.isEmpty {
                let names = Self.batchFailureNames(
                    commands: commands,
                    failedDeviceIds: reportedFailureIds,
                    acceptedByDevice: outcome.acceptedByDevice,
                    deviceNames: deviceNames
                )
                if !names.refused.isEmpty || !names.partlyApplied.isEmpty {
                    showBatchWriteFailure(
                        actionTitle: action.title,
                        refusedNames: names.refused,
                        partlyAppliedNames: names.partlyApplied
                    )
                }
            }
            if incompleteNightLightUndo, failedDeviceIds.isEmpty, lockBlockedDeviceIds.isEmpty {
                showToast(L10n.tr(
                    "有些夜灯设置的原值未知或不可恢复，无法撤销这些设置。",
                    "Some previous night light settings are unknown or cannot be restored."
                ))
            }
            // Habits train only on devices this action actually reached in full, without a newer
            // write taking the row, and only while the banner this action created is still the live
            // one (an undo or expiry cancels the learning) (#113).
            let succeededIntents = habitIntents.filter {
                outcome.attemptedDeviceIds.contains($0.targetId)
                    && !failedDeviceIds.contains($0.targetId)
                    && !lockBlockedDeviceIds.contains($0.targetId)
                    && !outcome.takenOverDeviceIds.contains($0.targetId)
            }
            if context == controlContextID, !succeededIntents.isEmpty, recordsHabits, undoBanner?.id == bannerId {
                undoBanner?.habitReceipt = confirmManualControl(intents: succeededIntents)
            }
            if !outcome.sessionRefusedDeviceIds.isEmpty { return .refusedByMiSession }
            if !failedDeviceIds.isEmpty || !lockBlockedDeviceIds.isEmpty || !outcome.takenOverDeviceIds.isEmpty {
                return .partial
            }
            return .completed
        }
        // A main-actor task only starts once this synchronous section yields, so the entry is in
        // place before `runBatchCommands` looks it up.
        let batch = RunningBatch(task: task, writes: writes)
        if action == .softNightLight { batch.nightLightAttempts = [:] }
        runningBatches[bannerId] = batch
        return task
    }

    // MARK: - Turn All Off with Undo

    /// Plugs often power a router, fridge or NAS, and 全关 should not send a cleaning vacuum home (#23).
    public nonisolated static func joinsAllOffByDefault(_ device: SmartDevice) -> Bool {
        switch device.kind {
        case .plug, .vacuum, .camera, .cover, .appliance, .generic, .valve: return false
        default: return true
        }
    }

    public func joinsAllOff(_ device: SmartDevice) -> Bool {
        if device.kind.isCover || device.kind.isCamera { return false }
        return allOffOverrides[device.id] ?? Self.joinsAllOffByDefault(device)
    }

    public func setJoinsAllOff(_ joins: Bool, deviceId: String) {
        guard let device = devices.first(where: { $0.id == deviceId }),
              !device.kind.isCover, !device.kind.isCamera else { return }
        allOffOverrides[deviceId] = joins == Self.joinsAllOffByDefault(device) ? nil : joins
    }

    /// Whether `device` can be configured to participate in 全关.
    ///
    /// Covers and cameras never participate; closed valves with `closeWritable` still qualify so their 全关
    /// membership can be configured while closed.
    public nonisolated static func canConfigureAllOff(_ device: SmartDevice) -> Bool {
        guard !device.kind.isCover, !device.kind.isCamera else { return false }
        if case .valve(var spec) = device.kind {
            spec.isOpen = true
            var probe = device
            probe.kind = .valve(spec)
            return allOffChange(for: probe) != nil
        }
        return allOffChange(for: device) != nil
    }

    /// Non-hidden devices whose participation in 全关 can be configured in Settings.
    public var allOffConfigurableDevices: [SmartDevice] {
        devices.filter { !hiddenDeviceIds.contains($0.id) && Self.canConfigureAllOff($0) }
    }

    /// Non-hidden configurable devices currently included in 全关.
    public var allOffIncludedDevices: [SmartDevice] {
        allOffConfigurableDevices.filter { joinsAllOff($0) }
    }

    /// What 全关 turns off: devices on screen right now (current room, not hidden) that are on,
    /// take part in 全关, and can actually be switched off from here.
    public var allOffTargets: [SmartDevice] {
        filteredDevices.filter {
            $0.isActiveOn
                && joinsAllOff($0)
                && Self.allOffChange(for: $0) != nil
                && capabilityWriteRejection(for: $0) == nil
        }
    }

    /// Header copy for 全关. The excluded count is the active devices in the current room or filter,
    /// and the plug phrase appears only when one of those leftovers is a plug.
    public func allOffHeaderCopy(scopeName: String?) -> AllOffHeaderCopy {
        let visibleActive = filteredDevices.filter(\.isActiveDevice)
        let targets = allOffTargets
        let targetIDs = Set(targets.map(\.id))
        let excluded = visibleActive.filter { !targetIDs.contains($0.id) }
        let includesPlug = excluded.contains { device in
            if case .plug = device.kind { return true }
            return false
        }
        return AllOffHeaderCopy.make(
            activeDeviceCount: visibleActive.count,
            targetNames: targets.map(\.name),
            scopeName: scopeName,
            excludedIncludesPlug: includesPlug
        )
    }

    public var allOffScopeName: String? {
        switch listCut {
        case .all, .active:
            return nil
        case .room(let id):
            return rooms.first { $0.id == id }?.name
        case .kind(let tag):
            return tag.chipTitle
        }
    }

    /// The command that switches `device` off, the one that brings it back, and the optimistic state.
    nonisolated static func allOffChange(for device: SmartDevice) -> (off: DeviceCommand, restore: DeviceCommand, kind: DeviceKind)? {
        guard device.kind.canTogglePower else { return nil }
        switch device.kind {
        case .light(var s):
            s.isOn = false
            return (.setLightPower(entityId: s.entityId, isOn: false), .setLightPower(entityId: s.entityId, isOn: true), .light(s))
        case .climate(var s):
            let prevMode = s.hvacMode
            s.isOn = false
            s.hvacMode = "off"
            return (
                .setClimatePower(entityId: s.entityId, isOn: false, fallbackMode: prevMode),
                .setClimatePower(entityId: s.entityId, isOn: true, fallbackMode: prevMode),
                .climate(s)
            )
        case .fan(var s):
            s.isOn = false
            return (.setFanPower(entityId: s.entityId, isOn: false), .setFanPower(entityId: s.entityId, isOn: true), .fan(s))
        case .plug(var s):
            s.isOn = false
            return (.setSwitch(entityId: s.switchEntityId, isOn: false), .setSwitch(entityId: s.switchEntityId, isOn: true), .plug(s))
        case .vacuum(var s):
            s.status = "returning"
            return (.vacuumAction(entityId: s.entityId, action: .returnToBase), .vacuumAction(entityId: s.entityId, action: .start), .vacuum(s))
        case .appliance(var s):
            guard s.powerWritable else { return nil }
            s.isOn = false
            return (
                .setSwitch(entityId: s.powerEntityId, isOn: false),
                .setSwitch(entityId: s.powerEntityId, isOn: true),
                .appliance(s)
            )
        case .humidifier(var s):
            guard s.powerWritable else { return nil }
            s.isOn = false
            return (.setSwitch(entityId: s.entityId, isOn: false), .setSwitch(entityId: s.entityId, isOn: true), .humidifier(s))
        case .valve(var s):
            guard s.closeWritable, s.isOpen else { return nil }
            s.isOpen = false
            return (.setSwitch(entityId: s.entityId, isOn: false), .setSwitch(entityId: s.entityId, isOn: true), .valve(s))
        case .speaker, .tv, .fridge, .sensor, .cover, .camera, .generic:
            return nil
        }
    }

    @discardableResult
    public func turnAllOff() -> Task<BulkWriteOutcome, Never>? {
        guard !rejectControlWhileLocked() else { return nil }
        let targets = allOffTargets
        let targetIds = Set(targets.map(\.id))
        guard !targetIds.isEmpty else {
            showToast(L10n.tr("当前没有开启的设备", "No active devices are currently on"))
            return nil
        }
        if rejectWritesBlockedByMiSession() {
            return Task { .refusedByMiSession }
        }

        let previousSnapshot = devices
        var offCommands: [(deviceId: String, command: DeviceCommand)] = []
        var restoreCommands: [(deviceId: String, command: DeviceCommand)] = []
        var habitIntents: [DeviceIntent] = []
        var writes: [String: OptimisticWrite] = [:]

        for idx in devices.indices where targetIds.contains(devices[idx].id) {
            let previous = devices[idx]
            guard let change = Self.allOffChange(for: previous) else { continue }
            let deviceId = previous.id
            // A vacuum returning home has no power op, so it executes but does not train a habit (#113).
            if UserHabitMemory.isPowerToggleable(previous) {
                habitIntents.append(.init(targetId: deviceId, operation: .power(false)))
            }
            offCommands.append((deviceId, change.off))
            restoreCommands.append((deviceId, change.restore))
            var updated = previous
            updated.kind = change.kind
            writes[deviceId] = beginOptimisticWrite(from: previous, to: updated, lock: .seconds(3.0))
        }

        scheduleUndoBanner(
            title: L10n.tr("已关闭 \(offCommands.count) 台设备", "Turned off \(offCommands.count) device(s)"),
            restoreCommands: restoreCommands.map(\.command),
            previousDevices: previousSnapshot,
            deviceCount: targetIds.count,
            habitReceipt: nil,
            isAllOff: true
        )
        guard let bannerId = undoBanner?.id else { return nil }

        let context = controlContextID
        let deviceNames = Dictionary(devices.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        let task = Task { () -> BulkWriteOutcome in
            // Every exit drops the registration, so a later undo never waits on a finished batch.
            defer { runningBatches[bannerId] = nil }
            guard let outcome = await runBatchCommands(
                offCommands, context: context, batchId: bannerId, writes: writes, coalesceSwitchChannels: true
            ) else { return .partial }
            // Undo needs this report after this task ends: a device a newer write took before its
            // send keeps its own state and must not receive a restore command.
            if undoBanner?.id == bannerId { undoBanner?.attemptedDeviceIds = outcome.attemptedDeviceIds }
            let failedDeviceIds = outcome.failedDeviceIds
            let lockBlockedDeviceIds = outcome.screenLockBlockedDeviceIds
            let refusedDeviceIds = failedDeviceIds.union(lockBlockedDeviceIds)
                .filter { outcome.acceptedByDevice[$0] == nil }
            let droppedDeviceIds = refusedDeviceIds.union(outcome.takenOverDeviceIds)
            if !droppedDeviceIds.isEmpty {
                revertRefusedBatchWrites(refusedDeviceIds, writes: writes)
                let remainingDeviceCount = offCommands.count - droppedDeviceIds.count
                trimUndoBanner(
                    bannerId,
                    droppedDeviceIds: droppedDeviceIds,
                    restoreCommands: restoreCommands,
                    remainingDeviceCount: remainingDeviceCount,
                    title: L10n.tr("已关闭 \(remainingDeviceCount) 台设备", "Turned off \(remainingDeviceCount) device(s)")
                )
            }
            let reportedFailureIds = failedDeviceIds.subtracting(outcome.sessionRefusedDeviceIds)
            if !lockBlockedDeviceIds.isEmpty {
                if !rejectControlWhileLocked() {
                    showToast(screenLockBlockedMessage, isError: true)
                }
            } else if !reportedFailureIds.isEmpty {
                let names = Self.batchFailureNames(
                    commands: offCommands,
                    failedDeviceIds: reportedFailureIds,
                    acceptedByDevice: outcome.acceptedByDevice,
                    deviceNames: deviceNames
                )
                if !names.refused.isEmpty || !names.partlyApplied.isEmpty {
                    showBatchWriteFailure(
                        actionTitle: L10n.tr("全关", "Turn all off"),
                        refusedNames: names.refused,
                        partlyAppliedNames: names.partlyApplied
                    )
                }
            }
            // Habits train only on devices this action actually reached in full, without a newer
            // write taking the row, while this action's banner is live (#113).
            let succeededIntents = habitIntents.filter {
                outcome.attemptedDeviceIds.contains($0.targetId)
                    && !failedDeviceIds.contains($0.targetId)
                    && !lockBlockedDeviceIds.contains($0.targetId)
                    && !outcome.takenOverDeviceIds.contains($0.targetId)
            }
            if context == controlContextID, !succeededIntents.isEmpty, undoBanner?.id == bannerId {
                undoBanner?.habitReceipt = confirmManualControl(intents: succeededIntents)
            }
            if !outcome.sessionRefusedDeviceIds.isEmpty { return .refusedByMiSession }
            if !failedDeviceIds.isEmpty || !lockBlockedDeviceIds.isEmpty || !outcome.takenOverDeviceIds.isEmpty {
                return .partial
            }
            return .completed
        }
        // A main-actor task only starts once this synchronous section yields, so the entry is in
        // place before `runBatchCommands` looks it up.
        runningBatches[bannerId] = RunningBatch(task: task, writes: writes)
        return task
    }

    /// How long the 撤销 banner stays after 全关 and similar bulk actions (#23): 10 s for one or two
    /// devices, 15 s from three on so the user can read which devices the AI touched (#53).
    nonisolated static func undoBannerSeconds(forDeviceCount count: Int) -> Double {
        count >= 3 ? 15 : 10
    }

    func resolvedUndoBannerSeconds(duration: TimeInterval?, deviceCount: Int) -> Double {
        duration ?? undoBannerSecondsOverride ?? Self.undoBannerSeconds(forDeviceCount: deviceCount)
    }

    /// How long the rows a waiting undo restored stay locked. A bulk action's command can be in
    /// flight for as long as the Home Assistant request timeout (120 s), so the normal 3 s lease
    /// would run out mid-wait and a snapshot could overwrite the restored card. The ceiling keeps a
    /// command that never returns from holding the row locked forever.
    static let undoWaitLockCeiling: Duration = .seconds(120)

    func scheduleUndoBanner(
        actionId: UUID = UUID(),
        title: String,
        restoreCommands: [DeviceCommand],
        previousDevices: [SmartDevice],
        deviceCount: Int,
        habitReceipt: UserHabitMemory.RecordingReceipt? = nil,
        duration: TimeInterval? = nil,
        attemptedDeviceIds: Set<String>? = nil,
        isAllOff: Bool = false
    ) {
        let banner = UndoBanner(
            actionId: actionId,
            title: title,
            restoreCommands: restoreCommands,
            previousDevices: previousDevices,
            deviceCount: deviceCount,
            habitReceipt: habitReceipt,
            duration: duration,
            attemptedDeviceIds: attemptedDeviceIds,
            isAllOff: isAllOff
        )
        self.undoBanner = banner
        undoTimerTask?.cancel()
        // `duration` overrides the panel's 10/15 s rule for automation, which usually fires while
        // the panel is closed (#59).
        let seconds = resolvedUndoBannerSeconds(duration: duration, deviceCount: deviceCount)
        undoTimerTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            if self?.undoBanner?.id == banner.id {
                self?.undoBanner = nil
            }
        }
    }

    /// Drops the devices a bulk action failed on from the banner it created, so 撤销 restores only
    /// what the devices accepted. Every device failing removes the banner instead. A banner that
    /// has already been replaced or dismissed is left alone.
    func trimUndoBanner(
        _ bannerId: UUID,
        droppedDeviceIds: Set<String>,
        restoreCommands: [(deviceId: String, command: DeviceCommand)],
        remainingDeviceCount: Int,
        title: String
    ) {
        guard let banner = undoBanner, banner.id == bannerId else { return }
        let keptCommands = restoreCommands
            .filter { !droppedDeviceIds.contains($0.deviceId) }
            .map(\.command)
        guard !keptCommands.isEmpty else {
            undoTimerTask?.cancel()
            undoBanner = nil
            return
        }
        undoBanner?.title = title
        undoBanner?.restoreCommands = keptCommands
        undoBanner?.previousDevices = banner.previousDevices.filter { !droppedDeviceIds.contains($0.id) }
        undoBanner?.deviceCount = remainingDeviceCount
    }

    /// `撤销未完成` wording for a bulk action some devices refused or only partly applied (#113).
    func showBatchWriteFailure(
        actionTitle: String,
        refusedNames: [String],
        partlyAppliedNames: [String]
    ) {
        let separator = L10n.isEnglish ? ", " : "、"
        var clauses: [String] = []
        if !refusedNames.isEmpty {
            let list = refusedNames.joined(separator: separator)
            clauses.append(L10n.tr("\(list) 未响应", "\(list) did not respond"))
        }
        if !partlyAppliedNames.isEmpty {
            let list = partlyAppliedNames.joined(separator: separator)
            clauses.append(L10n.tr("\(list) 只生效了一部分", "\(list) applied only partly"))
        }
        let detail = clauses.joined(separator: L10n.isEnglish ? "; " : "；")
        showToast(
            L10n.tr("「\(actionTitle)」未完成：\(detail)", "\"\(actionTitle)\" incomplete: \(detail)"),
            isError: true
        )
    }

    /// What a bulk action's commands did, split by device.
    struct BatchCommandOutcome {
        /// Commands each device accepted; a device missing here accepted none.
        var acceptedByDevice: [String: Int] = [:]
        /// Devices with at least one failed command.
        var failedDeviceIds: Set<String> = []
        /// Devices a `MiSessionWriteBlocked` refused. Their persistent toast is already up, so the
        /// failure toast must not name them a second time.
        var sessionRefusedDeviceIds: Set<String> = []
        /// Devices whose remaining commands were not sent because the Mac locked before they were
        /// dispatched (or while a coalesced channel write waited). Reported with the lock message
        /// once instead of as unresponsive devices.
        var screenLockBlockedDeviceIds: Set<String> = []
        /// Devices the batch sent to, including the one in flight at undo time.
        var attemptedDeviceIds: Set<String> = []
        /// Devices the batch skipped because a newer write owns their row.
        var takenOverDeviceIds: Set<String> = []
        /// Devices skipped before send because eligibility/policy was revoked mid-batch (#661).
        var policyRevokedDeviceIds: Set<String> = []
    }

    /// Puts the rows a bulk action showed back for the devices that refused every command, but only
    /// while the batch still owns them: applying a snapshot or an LG report to a row removes its
    /// lock entry, so an entry that is still there means no authoritative report has taken the row.
    /// An expired entry still counts, because an unreported failure leaves the fabricated row.
    func revertRefusedBatchWrites(
        _ refusedDeviceIds: Set<String>,
        writes: [String: OptimisticWrite]
    ) {
        for deviceId in refusedDeviceIds {
            guard let write = writes[deviceId] else { continue }
            let hasLock = if write.fields.isEmpty {
                optimisticFieldLocks.keys.contains { $0.deviceId == deviceId }
                    || optimisticFacetLocks.keys.contains { $0.hasPrefix("\(deviceId).facet.") }
            } else {
                write.fields.contains { optimisticFieldLocks[.field(deviceId, $0)] != nil }
            }
            guard hasLock else { continue }
            revert(write)
        }
    }

    /// Sends a bulk action's commands in order. Once a command on a device fails, that device's
    /// remaining commands are not sent, the same rule the undo executor follows. When the Mac locks
    /// mid-batch (and `respectScreenLock` is true), no further commands are marked attempted or
    /// sent; remaining devices are recorded in `screenLockBlockedDeviceIds` so callers can revert
    /// unsent rows and trim the banner. Returns nil when the control context moved on or the
    /// action's undo stopped this batch: a stopped batch reports nothing, so it cannot revert, trim
    /// or toast over the rows the undo put back.
    ///
    /// `batchId` names the entry the action registered for its banner; each device is recorded
    /// before its command is sent, so the command in flight at undo time counts as attempted.
    /// `writes` is the action's optimistic write per device; a device a newer write took since is
    /// skipped, because a queued command must not overwrite that newer state.
    func runBatchCommands(
        _ commands: [(deviceId: String, command: DeviceCommand)],
        context: UUID,
        batchId: UUID,
        writes: [String: OptimisticWrite],
        coalesceSwitchChannels: Bool = false,
        respectScreenLock: Bool = true,
        isDeviceStillAllowed: (@MainActor @Sendable (String) -> Bool)? = nil
    ) async -> BatchCommandOutcome? {
        typealias Item = (deviceId: String, command: DeviceCommand)
        let channelGroups: [String: [Item]] = coalesceSwitchChannels
            ? Dictionary(grouping: commands.filter {
                if case .setSwitch = $0.command { return MiotAddress.parse($0.command.targetEntityId) != nil }
                return false
            }, by: { MiotAddress.parse($0.command.targetEntityId)?.did ?? "" })
            : [:]
        var groupedDeviceIDs = Set<String>()
        var outcome = BatchCommandOutcome()
        var stoppedByScreenLock = false
        for item in commands {
            guard context == controlContextID,
                  let batch = runningBatches[batchId], !batch.isStopped else { return nil }

            let members: [Item]
            if case .setSwitch = item.command, let did = MiotAddress.parse(item.command.targetEntityId)?.did,
               let siblings = channelGroups[did], siblings.count > 1 {
                guard groupedDeviceIDs.insert(did).inserted else { continue }
                members = siblings
            } else {
                members = [item]
            }
            let candidates = members.filter {
                if outcome.failedDeviceIds.contains($0.deviceId) { return false }
                if batch.policyRevokedDeviceIds.contains($0.deviceId) { return false }
                if let write = writes[$0.deviceId], !ownsRow(write) {
                    batch.takenOverDeviceIds.insert($0.deviceId)
                    return false
                }
                if let isDeviceStillAllowed, !isDeviceStillAllowed($0.deviceId) {
                    batch.policyRevokedDeviceIds.insert($0.deviceId)
                    return false
                }
                return true
            }
            guard !candidates.isEmpty else { continue }
            if stoppedByScreenLock || (respectScreenLock && isControlBlockedByScreenLock) {
                stoppedByScreenLock = true
                for member in candidates {
                    outcome.screenLockBlockedDeviceIds.insert(member.deviceId)
                }
                continue
            }
            for member in candidates {
                batch.attemptedDeviceIds.insert(member.deviceId)
                if batch.nightLightAttempts != nil {
                    let attempts = batch.nightLightAttempts?[member.deviceId] ?? 0
                    batch.nightLightAttempts?[member.deviceId] = attempts + 1
                }
            }
            let results: [(String, Result<Void, any Error>)]
            if candidates.count > 1 {
                results = await withTaskGroup(of: (String, Result<Void, any Error>).self) { group in
                    for member in candidates {
                        let write = writes[member.deviceId]
                        let deviceId = member.deviceId
                        group.addTask { [self] in
                            do {
                                try await MiCloudProvider.$channelWriteStillAllowed.withValue({ [weak self] in
                                    await self?.batchChannelIsCurrent(
                                        batchId: batchId,
                                        write: write,
                                        deviceId: deviceId,
                                        isDeviceStillAllowed: isDeviceStillAllowed
                                    ) == true
                                }) {
                                    try await self.executeDeviceCommand(member.command)
                                }
                                return (deviceId, .success(()))
                            } catch {
                                return (deviceId, .failure(error))
                            }
                        }
                    }
                    var results: [(String, Result<Void, any Error>)] = []
                    for await result in group { results.append(result) }
                    return results
                }
            } else if let member = candidates.first {
                do {
                    try await executeDeviceCommand(member.command)
                    results = [(member.deviceId, .success(()))]
                } catch {
                    results = [(member.deviceId, .failure(error))]
                }
            } else {
                continue
            }
            guard context == controlContextID,
                  let liveBatch = runningBatches[batchId], !liveBatch.isStopped else { return nil }
            for (id, result) in results {
                switch result {
                case .success: outcome.acceptedByDevice[id, default: 0] += 1
                case .failure(let error):
                    if error is CancellationError,
                       liveBatch.policyRevokedDeviceIds.contains(id) || isDeviceStillAllowed?(id) == false {
                        liveBatch.policyRevokedDeviceIds.insert(id)
                        liveBatch.attemptedDeviceIds.remove(id)
                    } else if error is CancellationError,
                       respectScreenLock,
                       isControlBlockedByScreenLock,
                       writes[id].map(ownsRow) ?? true {
                        stoppedByScreenLock = true
                        outcome.screenLockBlockedDeviceIds.insert(id)
                    } else {
                        if error is MiSessionWriteBlocked { outcome.sessionRefusedDeviceIds.insert(id) }
                        outcome.failedDeviceIds.insert(id)
                    }
                }
            }
        }
        guard context == controlContextID,
              let batch = runningBatches[batchId], !batch.isStopped else { return nil }
        outcome.attemptedDeviceIds = batch.attemptedDeviceIds
        outcome.takenOverDeviceIds = batch.takenOverDeviceIds
        outcome.policyRevokedDeviceIds = batch.policyRevokedDeviceIds
        return outcome
    }

    private func batchChannelIsCurrent(
        batchId: UUID,
        write: OptimisticWrite?,
        deviceId: String,
        isDeviceStillAllowed: (@MainActor @Sendable (String) -> Bool)?
    ) -> Bool {
        guard let batch = runningBatches[batchId], !batch.isStopped else { return false }
        if batch.policyRevokedDeviceIds.contains(deviceId) { return false }
        if let isDeviceStillAllowed, !isDeviceStillAllowed(deviceId) {
            batch.policyRevokedDeviceIds.insert(deviceId)
            return false
        }
        return write.map(ownsRow) ?? true
    }

    /// Names for the failure toast, in the order the action sent the devices: those that refused
    /// every command, and those that accepted at least one before one failed.
    nonisolated static func batchFailureNames(
        commands: [(deviceId: String, command: DeviceCommand)],
        failedDeviceIds: Set<String>,
        acceptedByDevice: [String: Int],
        deviceNames: [String: String]
    ) -> (refused: [String], partlyApplied: [String]) {
        var refused: [String] = []
        var partlyApplied: [String] = []
        var seen: Set<String> = []
        for item in commands {
            guard seen.insert(item.deviceId).inserted else { continue }
            guard failedDeviceIds.contains(item.deviceId), let name = deviceNames[item.deviceId] else { continue }
            if acceptedByDevice[item.deviceId] == nil {
                refused.append(name)
            } else {
                partlyApplied.append(name)
            }
        }
        return (refused, partlyApplied)
    }

    func capabilityUndoRejectionReason(for command: DeviceCommand) -> ControlTargetRejectionReason? {
        if let ownerId = owningDeviceIdForCommand(command),
           let reason = capabilityWriteRejection(forDeviceId: ownerId) {
            return reason
        }
        if let reason = miotCommandWriteRejection(for: command.targetEntityId) {
            return reason
        }
        return haCommandWriteRejection(for: command.targetEntityId)
    }

    struct UndoCapabilityPartition {
        let eligibleCommands: [DeviceCommand]
        let blockedCommands: [DeviceCommand]
        let blockedDeviceIds: Set<String>
        let blockedReasons: [ControlTargetRejectionReason]
    }

    func partitionUndoCommandsByCapability(
        _ commands: [DeviceCommand],
        previousDevices: [SmartDevice],
        excludingDeviceIds: Set<String> = []
    ) -> UndoCapabilityPartition {
        var eligible: [DeviceCommand] = []
        var blocked: [DeviceCommand] = []
        var blockedDeviceIds: Set<String> = []
        var reasons: [ControlTargetRejectionReason] = []
        for command in commands {
            let ownerId = owningDeviceIdForCommand(command)
                ?? previousDevices.first(where: { $0.referencedEntityIds.contains(command.targetEntityId) })?.id
            if let ownerId, excludingDeviceIds.contains(ownerId) {
                continue
            }
            if let reason = capabilityUndoRejectionReason(for: command) {
                blocked.append(command)
                if let ownerId { blockedDeviceIds.insert(ownerId) }
                if !reasons.contains(reason) { reasons.append(reason) }
            } else {
                eligible.append(command)
            }
        }
        return UndoCapabilityPartition(
            eligibleCommands: eligible,
            blockedCommands: blocked,
            blockedDeviceIds: blockedDeviceIds,
            blockedReasons: reasons
        )
    }

    func remainingUndoTitle(count: Int) -> String {
        L10n.format("还有 %@ 项可撤销", "Undo items remaining: %@", String(count))
    }

    func capabilityUndoMessage(
        blockedCount: Int,
        reasons: [ControlTargetRejectionReason],
        canRetry: Bool = true
    ) -> String {
        let summary = L10n.format("有 %@ 项未能撤销。", "Undo could not restore %@ item(s).", String(blockedCount))
        let instructions = reasons.map { reason -> String in
            switch reason {
            case .connectionDisabled(.homeAssistant, _), .connectionScopeDisabled(.homeAssistant, _):
                L10n.tr("请在设置中重新启用 Home Assistant 连接。", "Re-enable the Home Assistant connection in Settings.")
            case .connectionDisabled(.xiaomiCloud, _):
                L10n.tr("请在设置中重新启用米家连接。", "Re-enable the Xiaomi Home connection in Settings.")
            case .connectionScopeDisabled(.xiaomiCloud, _):
                L10n.tr("请在设置中重新启用对应的米家账号。", "Re-enable the affected Xiaomi Home account in Settings.")
            case .connectionDisabled(nil, _), .connectionScopeDisabled(nil, _):
                L10n.tr("请在设置中重新启用受影响的连接。", "Re-enable the affected connection in Settings.")
            case .connectionUnavailable:
                L10n.format("%@，请等待连接恢复。", "%@. Wait for the connection to recover.", reason.userMessage)
            case .deviceNotFound, .sceneNotFound:
                L10n.format("撤销受阻：%@。", "Undo is blocked: %@.", reason.userMessage)
            }
        }
        let retry = L10n.tr("横幅仍在时，可再次点击「撤销」。", "Click Undo again while the banner is still visible.")
        var sentences = [summary]
        for instruction in instructions where !sentences.contains(instruction) {
            sentences.append(instruction)
        }
        if canRetry { sentences.append(retry) }
        return sentences.joined(separator: "\n")
    }

    @discardableResult
    public func undoTurnAllOff() -> Task<Void, Never>? {
        // Nothing to undo stays silent. A blocked Mi session is checked before any UI state or a
        // running batch is touched: undo cannot restore anything over the expired source, so the
        // banner stays and the batch keeps running. The batch stops itself at its next command,
        // puts its rows back and drops this banner through the blocked path, which is exactly the
        // cleanup an undo would otherwise do.
        guard let banner = undoBanner, undoConfirmationCountdown?.bannerID != banner.id else { return nil }
        // The undo of a control write is itself a user control: the same lock gate as
        // `turnAllOff` refuses it before the banner, the rows or a batch state move, and a
        // refused undo stays retryable after unlocking (#143).
        guard !rejectControlWhileLocked() else { return nil }
        let prePartition = partitionUndoCommandsByCapability(
            banner.restoreCommands,
            previousDevices: banner.previousDevices
        )
        if !banner.restoreCommands.isEmpty,
           prePartition.eligibleCommands.isEmpty,
           !prePartition.blockedReasons.isEmpty {
            showToast(capabilityUndoMessage(
                blockedCount: prePartition.blockedCommands.count, reasons: prePartition.blockedReasons
            ), isError: true)
            return nil
        }
        if !prePartition.eligibleCommands.isEmpty, rejectWritesBlockedByMiSession() {
            return nil
        }
        if banner.restoreCommands.isEmpty {
            undoTimerTask?.cancel()
            self.undoBanner = nil
            return nil
        }
        let batch = runningBatches[banner.id]
        let takenOverDeviceIds = batch.map { running in
            Set(running.writes.filter { !ownsRow($0.value) }.keys)
        } ?? []
        let contextBeforeModal = controlContextID
        undoConfirmationCountdown = (banner.id, undoTimerTask != nil)
        undoTimerTask?.cancel()
        undoTimerTask = nil
        defer {
            if let countdown = undoConfirmationCountdown, countdown.bannerID == banner.id {
                undoConfirmationCountdown = nil
                if countdown.shouldResume, undoBanner?.id == banner.id {
                    resumeUndoBannerCountdown()
                }
            }
        }
        let confirmation = confirmUndoTargets(
            prePartition.eligibleCommands,
            previousDevices: banner.previousDevices,
            excludingDeviceIds: takenOverDeviceIds
        )
        if confirmation.abortUndo {
            return nil
        }
        guard controlContextID == contextBeforeModal else { return nil }
        guard undoBanner?.id == banner.id else {
            showToast(L10n.tr("撤销条目已变化，本次撤销已取消", "The undo item changed. Undo was cancelled."), isError: true)
            return nil
        }
        guard !rejectControlWhileLocked() else { return nil }
        let postPartition = partitionUndoCommandsByCapability(
            banner.restoreCommands,
            previousDevices: banner.previousDevices,
            excludingDeviceIds: confirmation.excludedDeviceIds
        )
        if !banner.restoreCommands.isEmpty,
           postPartition.eligibleCommands.isEmpty,
           !postPartition.blockedReasons.isEmpty {
            showToast(capabilityUndoMessage(
                blockedCount: postPartition.blockedCommands.count, reasons: postPartition.blockedReasons
            ), isError: true)
            return nil
        }
        if !postPartition.eligibleCommands.isEmpty, rejectWritesBlockedByMiSession() {
            return nil
        }
        undoTimerTask?.cancel()
        self.undoBanner = nil
        batch?.stopForUndo()
        let batchTask = batch?.task
        let attemptedDeviceIds = batch?.chainAttemptedDeviceIds() ?? banner.attemptedDeviceIds
        let capturedBannerRevision = bannerUndoRevision
        let preUndoById = Dictionary(devices.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let preUndoFacetsById = deviceFacets
        let applicable = applyUndoCommands(
            postPartition.eligibleCommands,
            previousDevices: banner.previousDevices,
            excludingDeviceIds: confirmation.excludedDeviceIds
        )
        if applicable.isEmpty, !banner.restoreCommands.isEmpty {
            if !postPartition.blockedReasons.isEmpty {
                let blockedCount = max(postPartition.blockedDeviceIds.count, postPartition.blockedCommands.count)
                let remainingReceipt = banner.habitReceipt.flatMap {
                    Self.partitionHabitReceipt($0, failedDeviceIds: postPartition.blockedDeviceIds).remaining
                }
                scheduleUndoBanner(
                    actionId: banner.actionId,
                    title: remainingUndoTitle(count: blockedCount),
                    restoreCommands: postPartition.blockedCommands,
                    previousDevices: banner.previousDevices.filter { postPartition.blockedDeviceIds.contains($0.id) },
                    deviceCount: blockedCount,
                    habitReceipt: remainingReceipt,
                    duration: banner.duration,
                    isAllOff: banner.isAllOff
                )
                showToast(capabilityUndoMessage(
                    blockedCount: blockedCount, reasons: postPartition.blockedReasons
                ), isError: true)
                return nil
            }
            showToast(L10n.tr("设备状态已变化，无法撤销", "Device state changed; cannot undo"), isError: true)
            return nil
        }
        // The 3 s locks `applyUndoCommands` took are shorter than a stalled command can be. Hold
        // these fields/facets for as long as the wait can last, so no snapshot can overwrite the
        // restored state; the ceiling means a command that never returns still releases them.
        if batchTask != nil {
            let until = optimisticNow().addingTimeInterval(Self.undoWaitLockCeiling.optimisticTimeInterval)
            let untilInstant: ContinuousClock.Instant? = hasCustomOptimisticNow
                ? nil
                : ContinuousClock.now.advanced(by: Self.undoWaitLockCeiling)
            for item in applicable {
                for field in item.lockedFields {
                    optimisticFieldLocks[.field(item.deviceId, field)]?.until = until
                    optimisticFieldLocks[.field(item.deviceId, field)]?.untilInstant = untilInstant
                }
                for controlId in item.lockedFacetControlIds {
                    let key = Self.facetLockKey(item.deviceId, controlId)
                    optimisticFacetLocks[key]?.until = until
                    optimisticFacetLocks[key]?.untilInstant = untilInstant
                }
            }
        }

        let context = controlContextID
        return Task {
            var restorable = applicable
            if let batchTask {
                // The batch is sequential, so at most the one in-flight command is still running.
                undoInFlightWaiters += 1
                defer { undoInFlightWaiters -= 1 }
                _ = await batchTask.value
                // The wait can outlive the connection it started on; a home that is no longer on
                // screen writes nothing.
                guard context == controlContextID else { return }
                // A newer batch or write can take a row while this undo waits. The last revision per
                // device is the one this undo holds; a device with two restore commands retook its
                // row twice, the same way `rollbackFailedUndoDevices` reads it. A device taken over
                // during the wait gets neither its lock refreshed nor a restore command.
                var held: [String: UInt64] = [:]
                for item in applicable { held[item.deviceId] = item.lockRevision }
                let owned = Set(held.compactMap { deviceId, revision in
                    optimisticLockRevision[deviceId] == revision ? deviceId : nil
                })
                restorable = applicable.filter { owned.contains($0.deviceId) }
                if restorable.isEmpty {
                    // Every eligible row is the newer action's now; still preserve any
                    // capability-blocked restores so they are never silently dropped.
                    if !postPartition.blockedReasons.isEmpty {
                        let blockedCount = max(postPartition.blockedDeviceIds.count, postPartition.blockedCommands.count)
                        let remainingReceipt = banner.habitReceipt.flatMap {
                            Self.partitionHabitReceipt($0, failedDeviceIds: postPartition.blockedDeviceIds).remaining
                        }
                        if bannerUndoRevision == capturedBannerRevision {
                            scheduleUndoBanner(
                                actionId: banner.actionId,
                                title: remainingUndoTitle(count: blockedCount),
                                restoreCommands: postPartition.blockedCommands,
                                previousDevices: banner.previousDevices.filter { postPartition.blockedDeviceIds.contains($0.id) },
                                deviceCount: blockedCount,
                                habitReceipt: remainingReceipt,
                                duration: banner.duration,
                                isAllOff: banner.isAllOff
                            )
                        }
                        showToast(capabilityUndoMessage(
                            blockedCount: blockedCount, reasons: postPartition.blockedReasons,
                            canRetry: undoBanner?.actionId == banner.actionId
                        ), isError: true)
                    }
                    return
                }
                // Back to the normal lease.
                let normal = optimisticNow().addingTimeInterval(3.0)
                let normalInstant: ContinuousClock.Instant? = hasCustomOptimisticNow
                    ? nil
                    : ContinuousClock.now.advanced(by: .seconds(3.0))
                for item in restorable {
                    for field in item.lockedFields {
                        optimisticFieldLocks[.field(item.deviceId, field)]?.until = normal
                        optimisticFieldLocks[.field(item.deviceId, field)]?.untilInstant = normalInstant
                    }
                    for controlId in item.lockedFacetControlIds {
                        let key = Self.facetLockKey(item.deviceId, controlId)
                        optimisticFacetLocks[key]?.until = normal
                        optimisticFacetLocks[key]?.untilInstant = normalInstant
                    }
                }
            }
            // A device this batch never sent to is still where the action found it: its row is back
            // above, and a restore command would re-apply a change that never happened.
            var restoreTargets = attemptedDeviceIds.map { attempted in
                restorable.filter { attempted.contains($0.deviceId) }
            } ?? restorable
            if let nightLightAttempts = batch?.nightLightAttempts {
                // All planned baselines can replace provisional card values, but send restores
                // only for attempted writes, including the one that was in flight when undo began.
                restoreTargets = restoreTargets.filter { item in
                    let attempts = nightLightAttempts[item.deviceId] ?? 0
                    switch item.command {
                    case .setLightBrightness, .setLightPower: return attempts >= 1
                    case .setLightColorTemp, .setLightEffect: return attempts >= 2
                    default: return false
                    }
                }
            }
            guard let outcome = await runUndoCommands(
                restoreTargets,
                context: context,
                preUndoById: preUndoById,
                preUndoFacetsById: preUndoFacetsById,
                habitReceipt: banner.habitReceipt,
                preBlockedDeviceIds: postPartition.blockedDeviceIds
            ) else { return }
            let remainingCommands = outcome.failedCommands + postPartition.blockedCommands
            let remainingDeviceIds = outcome.failedDeviceIds.union(postPartition.blockedDeviceIds)
            if remainingCommands.isEmpty {
                showToast(banner.isAllOff
                    ? L10n.tr("已恢复关闭前的状态", "Restored previous device states")
                    : L10n.tr("已恢复可撤销的设置", "Restored the settings that could be undone"))
                return
            }
            let remainingCount = max(remainingDeviceIds.count, remainingCommands.count)
            let lockedBeforeAnySend = outcome.blockedByScreenLock && !outcome.didSendAnyCommand
            if bannerUndoRevision == capturedBannerRevision {
                if lockedBeforeAnySend, batchTask == nil {
                    scheduleUndoBanner(
                        actionId: banner.actionId,
                        title: banner.title,
                        restoreCommands: banner.restoreCommands,
                        previousDevices: banner.previousDevices,
                        deviceCount: banner.deviceCount,
                        habitReceipt: banner.habitReceipt,
                        duration: banner.duration,
                        attemptedDeviceIds: banner.attemptedDeviceIds,
                        isAllOff: banner.isAllOff
                    )
                } else {
                    scheduleUndoBanner(
                        actionId: banner.actionId,
                        title: remainingCommands.count < banner.restoreCommands.count
                            ? remainingUndoTitle(count: remainingCount) : banner.title,
                        restoreCommands: remainingCommands,
                        previousDevices: banner.previousDevices.filter { remainingDeviceIds.contains($0.id) },
                        deviceCount: remainingCount,
                        habitReceipt: outcome.habitReceipt,
                        duration: banner.duration,
                        isAllOff: banner.isAllOff
                    )
                }
            }
            // The refused Mi commands, screen-locked restores, or capability-disabled restores stay
            // in the banner; pick the specific explanation instead of dropping or overwriting it.
            let capabilityBlockedReasons = postPartition.blockedReasons + outcome.capabilityBlockedReasons
            if !capabilityBlockedReasons.isEmpty, outcome.nonCapabilityFailedNames.isEmpty {
                showToast(capabilityUndoMessage(
                    blockedCount: remainingCount, reasons: capabilityBlockedReasons,
                    canRetry: undoBanner?.actionId == banner.actionId
                ), isError: true)
            } else if !outcome.blockedByMiSession, !outcome.blockedByScreenLock {
                let sep = L10n.isEnglish ? ", " : "、"
                let list = outcome.failedNames.joined(separator: sep)
                showToast(
                    L10n.tr(
                        "撤销未完成：\(list) 未响应，可再次点击撤销重试",
                        "Undo incomplete: \(list) did not respond; tap Undo to retry"
                    ),
                    isError: true
                )
            }
        }
    }

    static func coverPositionEffect(position: Int, on device: SmartDevice, reportedStart: Int? = nil) -> AssistantEffect? {
        guard (0...100).contains(position), case .cover(var spec) = device.kind,
              spec.positionWritable else { return nil }
        let start = reportedStart ?? coverReportedPosition(device)
        let restore: [DeviceCommand] = start.map { [.setNumberValue(entityId: spec.entityId, value: Double($0))] } ?? []
        let direction = start.flatMap { coverDragDirection(from: $0, to: position) }
        spec.positionPercent = CoverSpec.snappedPosition(position)
        spec.motion = direction.map { $0 ? .opening : .closing } ?? .stopped
        spec.motionIsInferred = false
        var updated = device
        updated.kind = .cover(spec)
        return AssistantEffect(
            updated: updated,
            command: .setNumberValue(entityId: spec.entityId, value: Double(position)),
            restore: restore
        )
    }

    static func coverPositionRestore(
        _ command: DeviceCommand, on device: SmartDevice, reportedStart: Int? = nil
    ) -> AssistantEffect? {
        guard case .setNumberValue(let entityId, let value) = command,
              case .cover(let spec) = device.kind, spec.entityId == entityId,
              value.isFinite, (0...100).contains(value), value.rounded() == value else { return nil }
        return coverPositionEffect(position: Int(value), on: device, reportedStart: reportedStart)
    }

    struct UndoConfirmationFilterResult {
        let excludedDeviceIds: Set<String>
        let abortUndo: Bool
    }

    func confirmUndoTargets(
        _ commands: [DeviceCommand],
        previousDevices: [SmartDevice] = [],
        excludingDeviceIds: Set<String> = []
    ) -> UndoConfirmationFilterResult {
        var capturedContexts: [String: ModalDeviceContext] = [:]
        var promptedProfiles: [String: ManualControlHazardProfile] = [:]
        var approvedDeviceIds: Set<String> = []
        var declinedDeviceIds: Set<String> = []
        var contextInvalidatedDeviceIds: Set<String> = []

        /// One prompt per device: whichever restore requires confirmation first asks, and a refusal
        /// or context/category invalidation excludes all commands on that device. Re-running after a
        /// sibling modal catches marks removed or categories escalated while the modal was open.
        func settle(
            _ device: SmartDevice,
            requiresConfirmation: Bool,
            postModalValid: (SmartDevice, ModalDeviceContext) -> Bool,
            ask: () -> Bool
        ) -> Bool {
            if capturedContexts[device.id] == nil {
                capturedContexts[device.id] = captureModalDeviceContext(for: device)
            }
            guard let initialContext = capturedContexts[device.id],
                  matchesModalDeviceContext(initialContext) else {
                approvedDeviceIds.remove(device.id)
                contextInvalidatedDeviceIds.insert(device.id)
                return false
            }
            guard requiresConfirmation else {
                approvedDeviceIds.insert(device.id)
                return false
            }
            if let promptedProfile = promptedProfiles[device.id] {
                if ManualControlHazardProfile(device) != promptedProfile {
                    approvedDeviceIds.remove(device.id)
                    contextInvalidatedDeviceIds.insert(device.id)
                }
                return false
            }
            approvedDeviceIds.remove(device.id)
            let prePromptContext = captureModalDeviceContext(for: device)
            promptedProfiles[device.id] = prePromptContext.hazardProfile
            if ask() {
                if matchesModalDeviceContext(prePromptContext),
                   let live = devices.first(where: { $0.id == device.id }),
                   postModalValid(live, prePromptContext) {
                    approvedDeviceIds.insert(device.id)
                } else {
                    contextInvalidatedDeviceIds.insert(device.id)
                }
            } else {
                declinedDeviceIds.insert(device.id)
            }
            return true
        }

        var didPresentModalInPass = false
        repeat {
            didPresentModalInPass = false
            for command in commands {
                if capabilityUndoRejectionReason(for: command) != nil {
                    if let ownerId = owningDeviceIdForCommand(command) {
                        approvedDeviceIds.remove(ownerId)
                        contextInvalidatedDeviceIds.insert(ownerId)
                    }
                    continue
                }
                if let original = previousDevices.first(where: { Self.coverPositionRestore(command, on: $0) != nil }) {
                    guard let live = devices.first(where: { $0.id == original.id }), live.isOnline,
                          !excludingDeviceIds.contains(live.id), !declinedDeviceIds.contains(live.id),
                          !contextInvalidatedDeviceIds.contains(live.id),
                          Self.coverPositionRestore(command, on: live) != nil else {
                        contextInvalidatedDeviceIds.insert(original.id)
                        continue
                    }
                    let operation = IntentOperation.power(true)
                    if settle(
                        live,
                        requiresConfirmation: ManualControlPolicy.requiresConfirmation(operation, for: live),
                        postModalValid: { current, captured in
                            Self.coverPositionRestore(command, on: current) != nil
                                && postModalAllowsOperation(operation, on: current, captured: captured, didPresentModal: true)
                        },
                        ask: {
                            manualControlConfirmationHandler?(ManualControlConfirmation(
                                title: L10n.tr("确认恢复位置？", "Restore cover position?"),
                                message: live.name,
                                confirmTitle: L10n.tr("确认执行", "Confirm"),
                                cancelTitle: L10n.tr("取消", "Cancel")
                            )) == true
                        }
                    ) {
                        didPresentModalInPass = true
                    }
                    continue
                }
                if let target = Self.facetTarget(for: command),
                   let device = devices.first(where: {
                       deviceFacets[$0.id]?.contains { $0.target == target } == true && !excludingDeviceIds.contains($0.id)
                   }), device.isOnline,
                   let control = deviceFacets[device.id]?.first(where: { $0.target == target }),
                   !declinedDeviceIds.contains(device.id),
                   !contextInvalidatedDeviceIds.contains(device.id) {
                    if let value = Self.facetValue(for: command, control: control) {
                        let preKind = ManualControlPolicy.facetConfirmationKind(control, value: value, for: device)
                        if settle(
                            device,
                            requiresConfirmation: preKind != nil,
                            postModalValid: { live, preContext in
                                guard let liveControl = deviceFacets[live.id]?.first(where: { $0.target == target }),
                                      let liveVal = Self.facetValue(for: command, control: liveControl) else {
                                    return false
                                }
                                guard let postKind = ManualControlPolicy.facetConfirmationKind(
                                    liveControl, value: liveVal, for: live
                                ) else { return true }
                                return postKind == preKind
                                    && ManualControlHazardProfile(live) == preContext.hazardProfile
                                    && liveControl.serviceName == control.serviceName
                                    && liveControl.name == control.name
                            },
                            ask: { allowManualControl(facet: control, value: value, for: device) }
                        ) {
                            didPresentModalInPass = true
                        }
                    } else if settle(
                        device,
                        requiresConfirmation: ManualControlPolicy.requiresConfirmation(.power(true), for: device, markedLightIds: []),
                        postModalValid: { live, preContext in
                            postModalAllowsOperation(.power(true), on: live, captured: preContext, didPresentModal: true, ignoresSwitchLightMark: true)
                        },
                        ask: { allowManualControl(.power(true), for: device, ignoresSwitchLightMark: true) }
                    ) {
                        didPresentModalInPass = true
                    }
                    continue
                }
                if case .setMiotProperty(let entityId, _, _) = command {
                    let did = MiotAddress.parse(entityId)?.did
                    let owners = devices.filter { device in did.map { device.id == $0 || device.miotCommandDids.contains($0) } == true }
                    if let device = owners.count == 1 ? owners.first : nil, device.isOnline,
                       !excludingDeviceIds.contains(device.id),
                       !declinedDeviceIds.contains(device.id),
                       !contextInvalidatedDeviceIds.contains(device.id),
                       settle(
                           device,
                           requiresConfirmation: ManualControlPolicy.requiresConfirmation(.power(true), for: device, markedLightIds: []),
                           postModalValid: { live, preContext in
                               postModalAllowsOperation(.power(true), on: live, captured: preContext, didPresentModal: true, ignoresSwitchLightMark: true)
                           },
                           ask: { allowManualControl(.power(true), for: device, ignoresSwitchLightMark: true) }
                       ) {
                        didPresentModalInPass = true
                    }
                    continue
                }
                let resolved: (device: SmartDevice, restored: SmartDevice)?
                if let idx = devices.indices.first(where: { !excludingDeviceIds.contains(devices[$0].id) && Self.undoEffect(of: command, on: devices[$0]) != nil }),
                   let restored = Self.undoEffect(of: command, on: devices[idx]) {
                    resolved = (devices[idx], restored)
                } else if let prev = previousDevices.first(where: { !excludingDeviceIds.contains($0.id) && Self.undoEffect(of: command, on: $0) != nil }),
                          let idx = devices.indices.first(where: { devices[$0].id == prev.id && devices[$0].isOnline }),
                          let retargeted = Self.retargetedUndoEffect(of: command, on: devices[idx]) {
                    resolved = (devices[idx], retargeted.updated)
                } else {
                    resolved = nil
                }
                guard let (device, restored) = resolved,
                      !declinedDeviceIds.contains(device.id),
                      !contextInvalidatedDeviceIds.contains(device.id) else { continue }
                let restoreOperation: IntentOperation
                if case .setClimateTemperature(_, let temperature) = command {
                    restoreOperation = .targetTemperature(temperature)
                } else {
                    restoreOperation = .power(restored.isActiveOn)
                }
                let markedLightIds = SwitchLightMarks.load(defaults: userDefaults)
                if settle(
                    device,
                    requiresConfirmation: ManualControlPolicy.requiresConfirmation(restoreOperation, for: device, markedLightIds: markedLightIds),
                    postModalValid: { live, preContext in
                        postModalAllowsOperation(restoreOperation, on: live, captured: preContext, didPresentModal: true)
                    },
                    ask: { allowManualControl(restoreOperation, for: device) }
                ) {
                    didPresentModalInPass = true
                }
            }
        } while didPresentModalInPass

        for deviceId in approvedDeviceIds {
            if let captured = capturedContexts[deviceId], !matchesModalDeviceContext(captured) {
                contextInvalidatedDeviceIds.insert(deviceId)
            }
        }
        let validApproved = approvedDeviceIds
            .subtracting(declinedDeviceIds)
            .subtracting(contextInvalidatedDeviceIds)
        let abortUndo = (!declinedDeviceIds.isEmpty || !contextInvalidatedDeviceIds.isEmpty) && validApproved.isEmpty
        return UndoConfirmationFilterResult(
            excludedDeviceIds: excludingDeviceIds.union(declinedDeviceIds).union(contextInvalidatedDeviceIds),
            abortUndo: abortUndo
        )
    }

    struct UndoApplicableCommand: Sendable {
        let command: DeviceCommand
        let deviceId: String
        let deviceName: String
        let lockRevision: UInt64
        let lockedFields: Set<OptimisticField>
        let lockedFacetControlIds: Set<String>
    }

    /// What replaying an undo stack did: the devices that refused, and the habit records that still
    /// belong to the devices that accepted.
    struct UndoRunOutcome {
        let failedCommands: [DeviceCommand]
        let failedDeviceIds: Set<String>
        let failedNames: [String]
        let nonCapabilityFailedNames: [String]
        let habitReceipt: UserHabitMemory.RecordingReceipt?
        /// At least one restore was refused by the expired Mi session; its persistent toast is up.
        let blockedByMiSession: Bool
        /// At least one restore was refused because the Mac locked before or during the send loop.
        let blockedByScreenLock: Bool
        let capabilityBlockedReasons: [ControlTargetRejectionReason]
        /// Whether any restore command reached `executeDeviceCommand` before a lock or failure stopped the rest.
        let didSendAnyCommand: Bool

        var succeeded: Bool { failedCommands.isEmpty }
    }

    /// Sends `applicable` undo commands in order, rolls back the devices that refused, and takes back
    /// the habit entries that belonged to them. Returns nil when the control context moved on: a home
    /// that is no longer on screen reports nothing.
    func runUndoCommands(
        _ applicable: [UndoApplicableCommand],
        context: UUID,
        preUndoById: [String: SmartDevice],
        preUndoFacetsById: [String: [FacetControl]],
        habitReceipt: UserHabitMemory.RecordingReceipt?,
        preBlockedDeviceIds: Set<String> = []
    ) async -> UndoRunOutcome? {
        var failedCommands: [DeviceCommand] = []
        var failedDeviceIds: Set<String> = []
        var failedNames: [String] = []
        var nonCapabilityFailedNames: [String] = []
        var blockedByMiSession = false
        var blockedByScreenLock = false
        var capabilityBlockedReasons: [ControlTargetRejectionReason] = []
        var didSendAnyCommand = false
        for item in applicable {
            guard context == controlContextID else { return nil }
            if failedDeviceIds.contains(item.deviceId) {
                failedCommands.append(item.command)
                continue
            }
            // The undo entries already refused a locked screen before any state moved. Checking
            // before each send catches a lock that lands while waiting on an in-flight batch or
            // mid-restore, and treats remaining restores as retryable failures that roll back
            // their optimistic rows and preserve the undo entry (#143).
            if blockedByScreenLock || rejectControlWhileLocked() {
                blockedByScreenLock = true
                failedCommands.append(item.command)
                failedDeviceIds.insert(item.deviceId)
                if !failedNames.contains(item.deviceName) {
                    failedNames.append(item.deviceName)
                }
                if !nonCapabilityFailedNames.contains(item.deviceName) {
                    nonCapabilityFailedNames.append(item.deviceName)
                }
                continue
            }
            didSendAnyCommand = true
            do {
                try await executeDeviceCommand(item.command)
            } catch {
                if error is MiSessionWriteBlocked { blockedByMiSession = true }
                if let blocked = error as? ConnectionControlBlockedError {
                    if !capabilityBlockedReasons.contains(blocked.reason) { capabilityBlockedReasons.append(blocked.reason) }
                } else if !nonCapabilityFailedNames.contains(item.deviceName) {
                    nonCapabilityFailedNames.append(item.deviceName)
                }
                failedCommands.append(item.command)
                failedDeviceIds.insert(item.deviceId)
                if !failedNames.contains(item.deviceName) {
                    failedNames.append(item.deviceName)
                }
            }
        }
        guard context == controlContextID else { return nil }
        let allUnrestoredDeviceIds = failedDeviceIds.union(preBlockedDeviceIds)
        if failedCommands.isEmpty, preBlockedDeviceIds.isEmpty {
            if let habitReceipt {
                var memory = userHabitMemory
                memory.unrecord(habitReceipt)
                userHabitMemory = memory
            }
            return UndoRunOutcome(
                failedCommands: [],
                failedDeviceIds: [],
                failedNames: [],
                nonCapabilityFailedNames: [],
                habitReceipt: nil,
                blockedByMiSession: false,
                blockedByScreenLock: false,
                capabilityBlockedReasons: [],
                didSendAnyCommand: didSendAnyCommand
            )
        }
        if !failedDeviceIds.isEmpty {
            rollbackFailedUndoDevices(
                failedDeviceIds, applicable: applicable, preUndoById: preUndoById,
                preUndoFacetsById: preUndoFacetsById
            )
        }
        var remainingReceipt: UserHabitMemory.RecordingReceipt?
        if let habitReceipt {
            let (succeededPart, remainingPart) = Self.partitionHabitReceipt(
                habitReceipt,
                failedDeviceIds: allUnrestoredDeviceIds
            )
            if let succeededPart {
                var memory = userHabitMemory
                memory.unrecord(succeededPart)
                userHabitMemory = memory
            }
            remainingReceipt = remainingPart
        }
        return UndoRunOutcome(
            failedCommands: failedCommands,
            failedDeviceIds: failedDeviceIds,
            failedNames: failedNames,
            nonCapabilityFailedNames: nonCapabilityFailedNames,
            habitReceipt: remainingReceipt,
            blockedByMiSession: blockedByMiSession,
            blockedByScreenLock: blockedByScreenLock,
            capabilityBlockedReasons: capabilityBlockedReasons,
            didSendAnyCommand: didSendAnyCommand
        )
    }

    /// Puts the rows an undo restores back on screen and collects the commands to send. A device a
    /// newer write owns (`excludingDeviceIds`) is left alone entirely: neither its row nor its
    /// restore command belongs to this action any more.
    func applyUndoCommands(
        _ commands: [DeviceCommand],
        previousDevices: [SmartDevice] = [],
        excludingDeviceIds: Set<String> = []
    ) -> [UndoApplicableCommand] {
        var applicable: [UndoApplicableCommand] = []
        for command in commands {
            guard capabilityUndoRejectionReason(for: command) == nil else { continue }
            if let original = previousDevices.first(where: { Self.coverPositionRestore(command, on: $0) != nil }) {
                guard !excludingDeviceIds.contains(original.id),
                      let live = devices.first(where: { $0.id == original.id && $0.isOnline }),
                      let effect = Self.coverPositionRestore(command, on: live, reportedStart: lastCoverPositions[live.id]) else { continue }
                let write = beginOptimisticWrite(from: live, to: effect.updated, lock: .seconds(3))
                guard let revision = write.revision else { continue }
                applicable.append(UndoApplicableCommand(
                    command: command, deviceId: live.id, deviceName: live.name, lockRevision: revision,
                    lockedFields: Set(write.fieldRevisions.keys), lockedFacetControlIds: []
                ))
                continue
            }
            // A 更多设置 write has no card-state effect; undo restores the facet value it carries.
            if let target = Self.facetTarget(for: command),
               let device = devices.first(where: { device in
                   deviceFacets[device.id]?.contains { $0.target == target } == true
                       && !excludingDeviceIds.contains(device.id)
               }),
               device.isOnline {
                var lockedControlIds: Set<String> = []
                let rev: UInt64
                if var facets = deviceFacets[device.id],
                   let index = facets.firstIndex(where: { $0.target == target }) {
                    let controlId = facets[index].id
                    cancelFacetWrite(deviceId: device.id, controlId: controlId)
                    if let value = Self.facetValue(for: command, control: facets[index]) {
                        facets[index].value = value
                    }
                    deviceFacets[device.id] = facets
                    lockedControlIds.insert(controlId)
                    rev = lockOptimisticFacet(device.id, controlId: controlId, duration: .seconds(3.0), bumpDeviceRevision: true)
                } else {
                    rev = lockOptimistic(device.id, duration: .seconds(3.0))
                }
                applicable.append(
                    UndoApplicableCommand(
                        command: command,
                        deviceId: device.id,
                        deviceName: device.name,
                        lockRevision: rev,
                        lockedFields: [],
                        lockedFacetControlIds: lockedControlIds
                    )
                )
                continue
            }
            // Snapshots without the facet row still resolve a MIoT write by its owning did.
            if case .setMiotProperty(let entityId, let piid, let value) = command {
                let did = MiotAddress.parse(entityId)?.did
                let fallbackOwners = devices.filter { device in
                    did.map { device.id == $0 || device.miotCommandDids.contains($0) } == true
                }
                guard let device = fallbackOwners.count == 1 ? fallbackOwners.first : nil,
                      device.isOnline,
                      !excludingDeviceIds.contains(device.id) else {
                    continue
                }
                var lockedControlIds: Set<String> = []
                var lockedFields: Set<OptimisticField> = []
                let rev: UInt64
                if var facets = deviceFacets[device.id],
                   let index = facets.firstIndex(where: { $0.target == .property(entityId: entityId, piid: piid) }) {
                    let controlId = facets[index].id
                    cancelFacetWrite(deviceId: device.id, controlId: controlId)
                    facets[index].value = value
                    deviceFacets[device.id] = facets
                    lockedControlIds.insert(controlId)
                    rev = lockOptimisticFacet(device.id, controlId: controlId, duration: .seconds(3.0), bumpDeviceRevision: true)
                } else {
                    lockedFields = [.power]
                    rev = lockOptimistic(device.id, fields: lockedFields, duration: .seconds(3.0))
                }
                applicable.append(
                    UndoApplicableCommand(
                        command: command,
                        deviceId: device.id,
                        deviceName: device.name,
                        lockRevision: rev,
                        lockedFields: lockedFields,
                        lockedFacetControlIds: lockedControlIds
                    )
                )
                continue
            }
            if let idx = devices.indices.first(where: {
                   !excludingDeviceIds.contains(devices[$0].id)
                       && Self.undoEffect(of: command, on: devices[$0]) != nil
               }),
               let restored = Self.undoEffect(of: command, on: devices[idx]) {
                let previous = devices[idx]
                let name = previous.name
                devices[idx] = restored
                syncGenericPowerFacet(restored)
                var fields = OptimisticField.changedFields(from: previous, to: restored)
                if fields.isEmpty {
                    fields = OptimisticField.primaryPowerFields(for: restored.kind)
                }
                let rev = lockOptimistic(restored.id, fields: fields, duration: .seconds(3.0))
                applicable.append(
                    UndoApplicableCommand(
                        command: command,
                        deviceId: restored.id,
                        deviceName: name,
                        lockRevision: rev,
                        lockedFields: fields,
                        lockedFacetControlIds: []
                    )
                )
                continue
            }

            guard let prev = previousDevices.first(where: {
                      !excludingDeviceIds.contains($0.id)
                          && Self.undoEffect(of: command, on: $0) != nil
                  }),
                  let idx = devices.indices.first(where: { devices[$0].id == prev.id && devices[$0].isOnline }),
                  let retargeted = Self.retargetedUndoEffect(of: command, on: devices[idx]) else {
                continue
            }
            let previous = devices[idx]
            let name = previous.name
            devices[idx] = retargeted.updated
            syncGenericPowerFacet(retargeted.updated)
            var fields = OptimisticField.changedFields(from: previous, to: retargeted.updated)
            if fields.isEmpty {
                fields = OptimisticField.primaryPowerFields(for: retargeted.updated.kind)
            }
            let rev = lockOptimistic(retargeted.updated.id, fields: fields, duration: .seconds(3.0))
            applicable.append(
                UndoApplicableCommand(
                    command: retargeted.command,
                    deviceId: retargeted.updated.id,
                    deviceName: name,
                    lockRevision: rev,
                    lockedFields: fields,
                    lockedFacetControlIds: []
                )
            )
        }
        return applicable
    }

    func rollbackFailedUndoDevices(
        _ failedDeviceIds: Set<String>,
        applicable: [UndoApplicableCommand],
        preUndoById: [String: SmartDevice],
        preUndoFacetsById: [String: [FacetControl]]
    ) {
        var expectedRevisions: [String: UInt64] = [:]
        var fieldsByDevice: [String: Set<OptimisticField>] = [:]
        var fieldRevisionsByDevice: [String: [OptimisticField: UInt64]] = [:]
        var facetsByDevice: [String: Set<String>] = [:]
        var facetRevisionsByDevice: [String: [String: UInt64]] = [:]
        for item in applicable {
            expectedRevisions[item.deviceId] = item.lockRevision
            fieldsByDevice[item.deviceId, default: []].formUnion(item.lockedFields)
            for field in item.lockedFields {
                fieldRevisionsByDevice[item.deviceId, default: [:]][field] = item.lockRevision
            }
            facetsByDevice[item.deviceId, default: []].formUnion(item.lockedFacetControlIds)
            for controlId in item.lockedFacetControlIds {
                facetRevisionsByDevice[item.deviceId, default: [:]][controlId] = item.lockRevision
            }
        }
        for failedId in failedDeviceIds {
            guard let current = devices.first(where: { $0.id == failedId }) else { continue }
            let write = OptimisticWrite(
                deviceId: failedId,
                previous: preUndoById[failedId] ?? current,
                revision: expectedRevisions[failedId],
                fields: fieldsByDevice[failedId] ?? [],
                fieldRevisions: fieldRevisionsByDevice[failedId],
                facetControlIds: facetsByDevice[failedId] ?? [],
                facetRevisions: facetRevisionsByDevice[failedId],
                isShown: true
            )
            guard ownsRow(write) else {
                revert(write)
                continue
            }
            deviceFacets[failedId] = preUndoFacetsById[failedId]
            revert(write)
        }
    }

    nonisolated static func partitionHabitReceipt(
        _ receipt: UserHabitMemory.RecordingReceipt,
        failedDeviceIds: Set<String>
    ) -> (succeeded: UserHabitMemory.RecordingReceipt?, remaining: UserHabitMemory.RecordingReceipt?) {
        if failedDeviceIds.isEmpty {
            return (receipt, nil)
        }
        let succeededEntries = receipt.entries.filter { !failedDeviceIds.contains($0.targetId) }
        let remainingEntries = receipt.entries.filter { failedDeviceIds.contains($0.targetId) }
        let succeeded = succeededEntries.isEmpty ? nil : UserHabitMemory.RecordingReceipt(entries: succeededEntries)
        let remaining = remainingEntries.isEmpty ? nil : UserHabitMemory.RecordingReceipt(entries: remainingEntries)
        return (succeeded, remaining)
    }
}
