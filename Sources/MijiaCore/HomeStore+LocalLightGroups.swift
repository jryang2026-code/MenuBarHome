import Foundation

// User-made local virtual light groups: storage CRUD, aggregated state, and control fan-out.
extension HomeStore {
    var switchLightMarkedIds: Set<String> {
        let _ = switchLightMarksRevision
        return SwitchLightMarks.load(defaults: userDefaults)
    }

    public func localLightGroup(id: String) -> LocalLightGroup? {
        localLightGroups.first { $0.id == id }
    }

    public func localLightGroupState(for group: LocalLightGroup) -> LocalLightGroupState {
        LocalLightGroupState.resolve(group: group, devices: devices, markedLightIds: switchLightMarkedIds)
    }

    public func localLightGroupCardDevice(for group: LocalLightGroup) -> SmartDevice {
        localLightGroupState(for: group).makeCardDevice()
    }

    /// Groups visible in the current panel cut (`listCut`) and offline-visibility setting.
    public var visibleLocalLightGroups: [LocalLightGroup] {
        visibleLocalLightGroupStates.map(\.group)
    }

    public var visibleLocalLightGroupStates: [LocalLightGroupState] {
        guard !localLightGroups.isEmpty else { return [] }
        let resolver = LocalLightGroupState.Resolver(devices: devices, markedLightIds: switchLightMarkedIds)
        return localLightGroups.lazy.map(resolver.resolve).filter { state in
            guard passesLocalLightGroupVisibility(state) else { return false }
            switch listCut {
            case .all, .kind(.light): return true
            case .kind: return false
            case .room(let roomId): return state.sharedRoomId == roomId
            case .active: return state.isAvailable && state.isOn
            }
        }
    }

    var hasAnyVisibleLocalLightGroup: Bool {
        guard !localLightGroups.isEmpty else { return false }
        let resolver = LocalLightGroupState.Resolver(devices: devices, markedLightIds: switchLightMarkedIds)
        return localLightGroups.contains { passesLocalLightGroupVisibility(resolver.resolve($0)) }
    }

    private func passesLocalLightGroupVisibility(_ state: LocalLightGroupState) -> Bool {
        if hideOfflineDevices && !state.isAvailable { return false }
        if state.totalPresentCount == 0 {
            return homeBackend != .demo && homes.count <= 1 && hasReceivedInitialSnapshot
        }
        return true
    }

    func isExpandableTargetOnline(_ id: String) -> Bool {
        if let group = localLightGroup(id: id) {
            return localLightGroupState(for: group).isAvailable
        }
        return devices.first(where: { $0.id == id })?.isOnline == true
    }

    /// Eligible devices for creating/editing a local light group, sorted in panel room order.
    public func eligibleLocalLightGroupMembers() -> [SmartDevice] {
        let marks = switchLightMarkedIds
        let eligible = devices.filter { LocalLightGroup.isEligibleMember($0, markedLightIds: marks) }
        let orderedRooms = rooms.enumerated()
            .sorted { ($0.element.sortOrder, $0.offset) < ($1.element.sortOrder, $1.offset) }
        var roomRank: [String: Int] = [:]
        for (index, entry) in orderedRooms.enumerated() where roomRank[entry.element.id] == nil {
            roomRank[entry.element.id] = index
        }
        return eligible.enumerated()
            .sorted { (roomRank[$0.element.roomId] ?? .max, $0.offset) < (roomRank[$1.element.roomId] ?? .max, $1.offset) }
            .map(\.element)
    }

    // MARK: - Local Light Group CRUD

    @discardableResult
    public func createLocalLightGroup(
        name: String,
        memberIds: [String],
        hideMembers: Bool = true
    ) -> Result<LocalLightGroup, LocalLightGroupValidationError> {
        switch validateLocalLightGroupInput(name: name, memberIds: memberIds, preservedMissingIds: []) {
        case .failure(let error):
            return .failure(error)
        case .success(let validated):
            let group = LocalLightGroup(name: name, memberIds: validated, hideMembers: hideMembers)
            localLightGroups.append(group)
            LocalLightGroupStorage.save(localLightGroups, defaults: userDefaults)
            return .success(group)
        }
    }

    @discardableResult
    public func updateLocalLightGroup(
        id: String,
        name: String,
        memberIds: [String],
        hideMembers: Bool
    ) -> Result<LocalLightGroup, LocalLightGroupValidationError> {
        guard let idx = localLightGroups.firstIndex(where: { $0.id == id }) else {
            return .failure(.groupNotFound(id: id))
        }
        let preserved = Set(localLightGroups[idx].memberIds)
        switch validateLocalLightGroupInput(name: name, memberIds: memberIds, preservedMissingIds: preserved) {
        case .failure(let error):
            return .failure(error)
        case .success(let validated):
            let updated = LocalLightGroup(id: id, name: name, memberIds: validated, hideMembers: hideMembers)
            localLightGroups[idx] = updated
            LocalLightGroupStorage.save(localLightGroups, defaults: userDefaults)
            return .success(updated)
        }
    }

    public func setLocalLightGroupHideMembers(_ id: String, hideMembers: Bool) {
        guard let idx = localLightGroups.firstIndex(where: { $0.id == id }),
              localLightGroups[idx].hideMembers != hideMembers else { return }
        localLightGroups[idx].hideMembers = hideMembers
        LocalLightGroupStorage.save(localLightGroups, defaults: userDefaults)
    }

    public func deleteLocalLightGroup(_ id: String) {
        guard let idx = localLightGroups.firstIndex(where: { $0.id == id }) else { return }
        localLightGroups.remove(at: idx)
        LocalLightGroupStorage.save(localLightGroups, defaults: userDefaults)
        if expandedDeviceId == id { expandedDeviceId = nil }
        if focusedDeviceId == id { focusedDeviceId = nil }
        if favoriteDeviceIds.contains(id) {
            favoriteDeviceIds.remove(id)
            favoriteOrder.removeAll { $0 == id }
        }
    }

    private func validateLocalLightGroupInput(
        name: String,
        memberIds: [String],
        preservedMissingIds: Set<String>
    ) -> Result<[String], LocalLightGroupValidationError> {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failure(.emptyName)
        }
        let deduped = LocalLightGroup.deduplicatedMemberIds(memberIds)
        if deduped.count < LocalLightGroup.minMembers { return .failure(.tooFewMembers(min: LocalLightGroup.minMembers)) }
        if deduped.count > LocalLightGroup.maxMembers { return .failure(.tooManyMembers(max: LocalLightGroup.maxMembers)) }
        let byId = Dictionary(devices.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let marks = switchLightMarkedIds
        for memberId in deduped {
            if LocalLightGroup.isGroupId(memberId) { return .failure(.ineligibleMember(deviceId: memberId)) }
            if let device = byId[memberId] {
                guard LocalLightGroup.isEligibleMember(device, markedLightIds: marks) else {
                    return .failure(.ineligibleMember(deviceId: memberId))
                }
            } else if !preservedMissingIds.contains(memberId) {
                return .failure(.unknownMember(deviceId: memberId))
            }
        }
        return .success(deduped)
    }

    // MARK: - Group Control Fan-Out

    private enum LocalLightGroupPrep {
        case ready(LocalLightGroup, LocalLightGroupState)
        case blockedByMiSession
        case stop
    }

    private func prepareLocalLightGroupControl(_ groupId: String) -> LocalLightGroupPrep {
        guard let group = localLightGroup(id: groupId), !rejectControlWhileLocked() else { return .stop }
        let state = localLightGroupState(for: group)
        guard state.isAvailable else {
            showToast(
                L10n.tr("\(group.name) 当前不可用（全部成员离线）", "\(group.name) is unavailable (all members offline)"),
                isError: true
            )
            return .stop
        }
        return rejectWritesBlockedByMiSession() ? .blockedByMiSession : .ready(group, state)
    }

    private struct LocalLightGroupBatchAccumulator {
        var previousSnapshot: [SmartDevice]
        var commands: [(deviceId: String, command: DeviceCommand)] = []
        var restoreCommands: [(deviceId: String, command: DeviceCommand)] = []
        var affectedDeviceIds: Set<String> = []
        var habitIntents: [DeviceIntent] = []
        var writes: [String: OptimisticWrite] = [:]
        var baselineDevices: [String: SmartDevice] = [:]
        var chainTouchedFields: [String: Set<OptimisticField>] = [:]
        var predecessorDevices: [ObjectIdentifier: (batch: RunningBatch, deviceIds: Set<String>)] = [:]
        var supersededPredecessors: [(batch: RunningBatch, deviceId: String)] = []
    }

    private static func localLightGroupRestoreCommands(
        to baseline: SmartDevice,
        touchedFields: Set<OptimisticField>
    ) -> [DeviceCommand] {
        switch baseline.kind {
        case .light(let spec):
            if !spec.isOn {
                if spec.powerWritable {
                    return [.setLightPower(entityId: spec.entityId, isOn: false)]
                }
                if touchedFields.contains(.brightness), spec.brightnessWritable,
                   let prevBri = spec.brightnessPercent, prevBri > 0 {
                    return [.setLightBrightness(entityId: spec.entityId, percent: max(1, min(100, prevBri)))]
                }
                return []
            }
            var commands: [DeviceCommand] = []
            if touchedFields.contains(.brightness), spec.brightnessWritable {
                let prevBri = spec.brightnessPercent.map { max(1, min(100, $0)) } ?? 100
                commands.append(.setLightBrightness(entityId: spec.entityId, percent: prevBri))
            }
            if touchedFields.contains(.colorTemperature) || touchedFields.contains(.effect) {
                let matchedEffect = spec.currentEffect.flatMap { prev in
                    spec.availableEffects.first { $0.caseInsensitiveCompare(prev) == .orderedSame }
                }
                if spec.colorWritable, spec.minKelvin < spec.maxKelvin, let prevKelvin = spec.colorTempKelvin {
                    let restoredKelvin = max(spec.minKelvin, min(spec.maxKelvin, prevKelvin))
                    commands.append(.setLightColorTemp(entityId: spec.entityId, kelvin: restoredKelvin))
                    if let matchedEffect {
                        commands.append(.setLightEffect(entityId: spec.entityId, effect: matchedEffect))
                    }
                } else if let matchedEffect {
                    commands.append(.setLightEffect(entityId: spec.entityId, effect: matchedEffect))
                }
            }
            if commands.isEmpty, spec.powerWritable {
                commands.append(.setLightPower(entityId: spec.entityId, isOn: true))
            }
            return commands
        case .plug(let spec) where spec.powerWritable && !spec.switchEntityId.hasPrefix("button."):
            return [.setSwitch(entityId: spec.switchEntityId, isOn: spec.isOn)]
        default:
            return []
        }
    }

    private func queuedLocalLightGroupPredecessors(for deviceId: String) -> [RunningBatch] {
        guard let headEntry = activeLocalLightGroupMemberTasks[deviceId],
              let head = runningBatches[headEntry.batchId] else { return [] }
        var ordered: [RunningBatch] = []
        var visited: Set<ObjectIdentifier> = [ObjectIdentifier(head)]
        var queue: [RunningBatch] = [head]
        var cursor = 0
        while cursor < queue.count {
            let current = queue[cursor]
            cursor += 1
            if !current.isFinished {
                ordered.append(current)
            }
            for prior in current.queuedBehindBatches {
                let id = ObjectIdentifier(prior)
                if visited.insert(id).inserted {
                    queue.append(prior)
                }
            }
        }
        return ordered
    }

    private func recordLocalLightGroupMemberWrite(
        member: SmartDevice,
        updated: SmartDevice,
        command: DeviceCommand,
        defaultRestoreCommands: [DeviceCommand],
        intent: DeviceIntent,
        into batch: inout LocalLightGroupBatchAccumulator
    ) {
        var intendedFields = OptimisticField.changedFields(from: member, to: updated)
        if intendedFields.isEmpty {
            let defaults = OptimisticField.primaryPowerFields(for: updated.kind)
            intendedFields = defaults.isEmpty ? [.power] : defaults
        }

        let candidates = queuedLocalLightGroupPredecessors(for: member.id)
        var baseline = member
        var touchedFields = intendedFields
        var supersededAny = false
        var anySupersededAttempted = false

        for predecessor in candidates {
            guard let priorWrite = predecessor.writes[member.id] else { continue }
            let priorTouched = predecessor.chainTouchedFields[member.id] ?? priorWrite.fields
            let overlaps = priorWrite.fieldRevisions.isEmpty
                || !intendedFields.isDisjoint(with: priorWrite.fieldRevisions.keys)
                || !intendedFields.isDisjoint(with: priorTouched)
            guard overlaps else { continue }

            let predecessorAttempted = predecessor.chainAttemptedDeviceIds(restrictedTo: [member.id]).contains(member.id)
            if !predecessor.isStopped, ownsRow(priorWrite) {
                let priorBaseline = predecessor.baselineDevices[member.id] ?? priorWrite.previous
                baseline = baseline.mergingOptimisticFields(from: priorBaseline, lockedFields: priorTouched)
                touchedFields.formUnion(priorTouched)
                supersededAny = true
                if predecessorAttempted { anySupersededAttempted = true }
                batch.predecessorDevices[ObjectIdentifier(predecessor), default: (predecessor, [])].deviceIds.insert(member.id)
                batch.supersededPredecessors.append((predecessor, member.id))
            } else if predecessor.isStopped, predecessorAttempted {
                // An earlier undo stopped `predecessor` and is waiting on its in-flight command.
                // This new write bumps `member`'s lock revision, causing that waiting undo to skip
                // `member`; carry `predecessor`'s attempt so undoing this new batch still restores it.
                batch.predecessorDevices[ObjectIdentifier(predecessor), default: (predecessor, [])].deviceIds.insert(member.id)
            }
        }

        let writePrevious = (supersededAny && !anySupersededAttempted) ? baseline : member
        let restoreCommands = supersededAny
            ? Self.localLightGroupRestoreCommands(to: baseline, touchedFields: touchedFields)
            : defaultRestoreCommands

        batch.commands.append((member.id, command))
        for restore in restoreCommands {
            batch.restoreCommands.append((member.id, restore))
        }
        batch.affectedDeviceIds.insert(member.id)
        batch.habitIntents.append(intent)
        batch.baselineDevices[member.id] = baseline
        batch.chainTouchedFields[member.id] = touchedFields
        if baseline != member, let idx = batch.previousSnapshot.firstIndex(where: { $0.id == member.id }) {
            batch.previousSnapshot[idx] = baseline
        }
        batch.writes[member.id] = beginOptimisticWrite(
            from: writePrevious,
            to: updated,
            lock: .seconds(3.0),
            additionalFields: touchedFields
        )
    }

    /// Power tap: if any online member is on, turn off only the members that are on;
    /// otherwise turn on all online members.
    @discardableResult
    public func toggleLocalLightGroupPower(
        _ groupId: String,
        recordsHabits: Bool = true
    ) -> Task<BulkWriteOutcome, Never>? {
        let group: LocalLightGroup
        let state: LocalLightGroupState
        switch prepareLocalLightGroupControl(groupId) {
        case .stop: return nil
        case .blockedByMiSession: return Task { .refusedByMiSession }
        case .ready(let g, let s): (group, state) = (g, s)
        }

        let turningOn = !state.isOn
        let powerCapable = (turningOn ? state.onlineMembers : state.onMembers).filter { device in
            switch device.kind {
            case .light(let spec): return spec.powerWritable
            case .plug(let spec): return spec.powerWritable && !spec.switchEntityId.hasPrefix("button.")
            default: return false
            }
        }
        guard let allowed = filterLocalLightGroupCapabilities(powerCapable),
              let confirmed = confirmLocalLightGroupTargets(allowed.map { ($0, .power(turningOn)) }),
              !confirmed.isEmpty else { return nil }

        var batch = LocalLightGroupBatchAccumulator(previousSnapshot: devices)
        for member in confirmed {
            var updated = member
            let command: DeviceCommand
            let restore: DeviceCommand
            switch member.kind {
            case .light(var spec) where spec.powerWritable:
                command = .setLightPower(entityId: spec.entityId, isOn: turningOn)
                restore = .setLightPower(entityId: spec.entityId, isOn: spec.isOn)
                spec.isOn = turningOn
                updated.kind = .light(spec)
            case .plug(var spec) where spec.powerWritable && !spec.switchEntityId.hasPrefix("button."):
                command = .setSwitch(entityId: spec.switchEntityId, isOn: turningOn)
                restore = .setSwitch(entityId: spec.switchEntityId, isOn: spec.isOn)
                spec.isOn = turningOn
                updated.kind = .plug(spec)
            default:
                continue
            }
            recordLocalLightGroupMemberWrite(
                member: member,
                updated: updated,
                command: command,
                defaultRestoreCommands: [restore],
                intent: .init(targetId: member.id, operation: .power(turningOn)),
                into: &batch
            )
        }

        let groupName = group.name
        return executeLocalLightGroupBatch(
            actionTitle: groupName,
            bannerTitle: { count in
                turningOn
                    ? L10n.tr("已开启「\(groupName)」（\(count) 盏）", "Turned on \"\(groupName)\" (\(count))")
                    : L10n.tr("已关闭「\(groupName)」（\(count) 盏）", "Turned off \"\(groupName)\" (\(count))")
            },
            batch: batch,
            recordsHabits: recordsHabits
        )
    }

    /// Brightness in the drawer: writes ONLY to currently-on brightness-supporting members;
    /// if all members are off and `percent > 0`, turns on all online members and sets brightness.
    @discardableResult
    public func setLocalLightGroupBrightness(
        _ groupId: String,
        percent: Int,
        recordsHabits: Bool = true
    ) -> Task<BulkWriteOutcome, Never>? {
        let clamped = max(0, min(100, percent))
        let group: LocalLightGroup
        let state: LocalLightGroupState
        switch prepareLocalLightGroupControl(groupId) {
        case .stop: return nil
        case .blockedByMiSession: return Task { .refusedByMiSession }
        case .ready(let g, let s): (group, state) = (g, s)
        }
        guard state.supportsBrightness else { return nil }

        let allOff = state.onMembers.isEmpty
        if allOff && clamped == 0 { return nil }

        let rawCandidates: [(device: SmartDevice, operation: IntentOperation)] = if allOff {
            state.onlineMembers.compactMap { member in
                switch member.kind {
                case .light(let spec) where spec.brightnessWritable || spec.powerWritable:
                    return (member, .power(true))
                case .plug(let spec) where spec.powerWritable && !spec.switchEntityId.hasPrefix("button."):
                    return (member, .power(true))
                default: return nil
                }
            }
        } else {
            state.onMembers.compactMap { member in
                guard case .light(let spec) = member.kind, spec.brightnessWritable else { return nil }
                if clamped == 0 { return spec.powerWritable ? (member, .power(false)) : nil }
                return (member, .brightness(clamped))
            }
        }
        guard !rawCandidates.isEmpty,
              let allowedDevices = filterLocalLightGroupCapabilities(rawCandidates.map(\.device)) else { return nil }
        let allowedIds = Set(allowedDevices.map(\.id))
        guard let confirmed = confirmLocalLightGroupTargets(rawCandidates.filter { allowedIds.contains($0.device.id) }),
              !confirmed.isEmpty else { return nil }

        var batch = LocalLightGroupBatchAccumulator(previousSnapshot: devices)
        for member in confirmed {
            var updated = member
            let command: DeviceCommand
            var restores: [DeviceCommand] = []
            let intent: DeviceIntent
            switch member.kind {
            case .light(var spec):
                if allOff {
                    let prevOn = spec.isOn
                    if spec.brightnessWritable {
                        command = .setLightBrightness(entityId: spec.entityId, percent: clamped)
                        if prevOn {
                            let prevBri = spec.brightnessPercent.map { max(1, min(100, $0)) } ?? 100
                            restores.append(.setLightBrightness(entityId: spec.entityId, percent: prevBri))
                        } else if spec.powerWritable {
                            restores.append(.setLightPower(entityId: spec.entityId, isOn: false))
                        } else if let prevBri = spec.brightnessPercent, prevBri > 0 {
                            restores.append(.setLightBrightness(entityId: spec.entityId, percent: max(1, min(100, prevBri))))
                        }
                        spec.isOn = true
                        spec.brightnessPercent = clamped
                        intent = .init(targetId: member.id, operation: .brightness(clamped))
                    } else if spec.powerWritable {
                        command = .setLightPower(entityId: spec.entityId, isOn: true)
                        restores.append(.setLightPower(entityId: spec.entityId, isOn: prevOn))
                        spec.isOn = true
                        intent = .init(targetId: member.id, operation: .power(true))
                    } else {
                        continue
                    }
                } else if clamped == 0 {
                    guard spec.powerWritable else { continue }
                    command = .setLightPower(entityId: spec.entityId, isOn: false)
                    restores.append(.setLightPower(entityId: spec.entityId, isOn: true))
                    spec.isOn = false
                    intent = .init(targetId: member.id, operation: .power(false))
                } else {
                    guard spec.brightnessWritable else { continue }
                    let prevBri = spec.brightnessPercent.map { max(1, min(100, $0)) } ?? 100
                    command = .setLightBrightness(entityId: spec.entityId, percent: clamped)
                    restores.append(.setLightBrightness(entityId: spec.entityId, percent: prevBri))
                    spec.isOn = true
                    spec.brightnessPercent = clamped
                    intent = .init(targetId: member.id, operation: .brightness(clamped))
                }
                updated.kind = .light(spec)
            case .plug(var spec) where allOff && spec.powerWritable && !spec.switchEntityId.hasPrefix("button."):
                command = .setSwitch(entityId: spec.switchEntityId, isOn: true)
                restores.append(.setSwitch(entityId: spec.switchEntityId, isOn: spec.isOn))
                spec.isOn = true
                updated.kind = .plug(spec)
                intent = .init(targetId: member.id, operation: .power(true))
            default:
                continue
            }
            recordLocalLightGroupMemberWrite(
                member: member,
                updated: updated,
                command: command,
                defaultRestoreCommands: restores,
                intent: intent,
                into: &batch
            )
        }

        let groupName = group.name
        return executeLocalLightGroupBatch(
            actionTitle: groupName,
            bannerTitle: { count in
                clamped == 0
                    ? L10n.tr("已关闭「\(groupName)」（\(count) 盏）", "Turned off \"\(groupName)\" (\(count))")
                    : L10n.tr("已调整「\(groupName)」亮度至 \(clamped)%（\(count) 盏）", "Set \"\(groupName)\" brightness to \(clamped)% (\(count))")
            },
            batch: batch,
            recordsHabits: recordsHabits
        )
    }

    /// Color temperature in the drawer: writes ONLY to currently-on CT-supporting members,
    /// clamped to the intersection range of supporting online members.
    @discardableResult
    public func setLocalLightGroupColorTemp(
        _ groupId: String,
        kelvin: Int,
        recordsHabits: Bool = true
    ) -> Task<BulkWriteOutcome, Never>? {
        let group: LocalLightGroup
        let state: LocalLightGroupState
        switch prepareLocalLightGroupControl(groupId) {
        case .stop: return nil
        case .blockedByMiSession: return Task { .refusedByMiSession }
        case .ready(let g, let s): (group, state) = (g, s)
        }
        guard let range = state.colorTempRange, !state.onMembers.isEmpty else { return nil }

        let clamped = max(range.lowerBound, min(range.upperBound, kelvin))
        let ctOnMembers = state.onMembers.filter {
            if case .light(let spec) = $0.kind { return spec.colorWritable && spec.minKelvin < spec.maxKelvin }
            return false
        }
        guard let allowed = filterLocalLightGroupCapabilities(ctOnMembers),
              let confirmed = confirmLocalLightGroupTargets(allowed.map { ($0, .colorTemperature(clamped)) }),
              !confirmed.isEmpty else { return nil }

        var batch = LocalLightGroupBatchAccumulator(previousSnapshot: devices)
        for member in confirmed {
            guard case .light(var spec) = member.kind, spec.colorWritable, spec.minKelvin < spec.maxKelvin else { continue }
            let targetKelvin = max(spec.minKelvin, min(spec.maxKelvin, clamped))
            let matchedEffect = spec.currentEffect.flatMap { prev in
                spec.availableEffects.first { $0.caseInsensitiveCompare(prev) == .orderedSame }
            }
            let command = DeviceCommand.setLightColorTemp(entityId: spec.entityId, kelvin: targetKelvin)
            var restores: [DeviceCommand] = []
            if let prevKelvin = spec.colorTempKelvin {
                let restoredKelvin = max(spec.minKelvin, min(spec.maxKelvin, prevKelvin))
                restores.append(.setLightColorTemp(entityId: spec.entityId, kelvin: restoredKelvin))
                if let matchedEffect {
                    restores.append(.setLightEffect(entityId: spec.entityId, effect: matchedEffect))
                }
            } else if let matchedEffect {
                restores.append(.setLightEffect(entityId: spec.entityId, effect: matchedEffect))
            } else if spec.powerWritable {
                restores.append(.setLightPower(entityId: spec.entityId, isOn: true))
            }
            spec.isOn = true
            spec.colorTempKelvin = targetKelvin
            spec.currentEffect = nil
            var updated = member
            updated.kind = .light(spec)
            recordLocalLightGroupMemberWrite(
                member: member,
                updated: updated,
                command: command,
                defaultRestoreCommands: restores,
                intent: .init(targetId: member.id, operation: .colorTemperature(targetKelvin)),
                into: &batch
            )
        }

        let groupName = group.name
        return executeLocalLightGroupBatch(
            actionTitle: groupName,
            bannerTitle: { count in
                L10n.tr("已调整「\(groupName)」色温至 \(clamped)K（\(count) 盏）", "Set \"\(groupName)\" color temp to \(clamped)K (\(count))")
            },
            batch: batch,
            recordsHabits: recordsHabits
        )
    }

    // MARK: - Batch & Policy Helpers

    private func filterLocalLightGroupCapabilities(_ candidates: [SmartDevice]) -> [SmartDevice]? {
        guard !candidates.isEmpty else { return nil }
        var allowed: [SmartDevice] = []
        var firstRejection: ControlTargetRejectionReason?
        for device in candidates {
            if let reason = capabilityWriteRejection(for: device) {
                if firstRejection == nil { firstRejection = reason }
            } else {
                allowed.append(device)
            }
        }
        if allowed.isEmpty {
            if let firstRejection { showToast(firstRejection.userMessage, isError: true) }
            return nil
        }
        return allowed
    }

    /// Runs `ManualControlPolicy` confirmation across target members, re-validating sibling
    /// targets if any modal spun the run loop.
    func confirmLocalLightGroupTargets(
        _ candidates: [(device: SmartDevice, operation: IntentOperation)]
    ) -> [SmartDevice]? {
        guard !candidates.isEmpty else { return nil }
        let initialContext = controlContextID
        let initialConnectionGen = connectionStateGeneration
        let capturedContexts = Dictionary(
            uniqueKeysWithValues: candidates.map { ($0.device.id, captureModalDeviceContext(for: $0.device)) }
        )

        var didPresentAnyModal = false
        var promptedIds: Set<String> = []
        var excludedIds: Set<String> = []

        for item in candidates {
            let live = devices.first(where: { $0.id == item.device.id }) ?? item.device
            guard live.isOnline, capabilityWriteRejection(for: live) == nil else {
                excludedIds.insert(item.device.id)
                continue
            }
            let marks = SwitchLightMarks.load(defaults: userDefaults)
            guard ManualControlPolicy.requiresConfirmation(item.operation, for: live, markedLightIds: marks) else { continue }
            didPresentAnyModal = true
            if confirmAndResolveManualControl(
                item.operation, for: live, offersMarkAsLight: false, requireOnline: true, showOfflineToast: false
            ) != nil {
                promptedIds.insert(live.id)
            } else {
                excludedIds.insert(live.id)
            }
        }

        if !didPresentAnyModal {
            return candidates.map(\.device).filter { !excludedIds.contains($0.id) }
        }
        guard controlContextID == initialContext,
              connectionStateGeneration == initialConnectionGen,
              !rejectControlWhileLocked(),
              !rejectWritesBlockedByMiSession() else { return nil }

        return candidates.compactMap { item in
            guard !excludedIds.contains(item.device.id),
                  let captured = capturedContexts[item.device.id],
                  let live = resolvePostModalDevice(captured, requireOnline: true),
                  postModalAllowsOperation(
                      item.operation, on: live, captured: captured, didPresentModal: promptedIds.contains(item.device.id)
                  ) else { return nil }
            return live
        }
    }

    func revokePendingLocalLightGroupWrites(for deviceId: String) {
        for batch in Array(runningBatches.values) {
            batch.revokePendingDevice?(deviceId)
        }
    }

    private func executeLocalLightGroupBatch(
        actionTitle: String,
        bannerTitle: @escaping @Sendable (Int) -> String,
        batch: LocalLightGroupBatchAccumulator,
        recordsHabits: Bool
    ) -> Task<BulkWriteOutcome, Never>? {
        guard !batch.commands.isEmpty, !batch.affectedDeviceIds.isEmpty else { return nil }
        scheduleUndoBanner(
            title: bannerTitle(batch.affectedDeviceIds.count),
            restoreCommands: batch.restoreCommands.map(\.command),
            previousDevices: batch.previousSnapshot,
            deviceCount: batch.affectedDeviceIds.count,
            habitReceipt: nil
        )
        guard let bannerId = undoBanner?.id else { return nil }

        let context = controlContextID
        let deviceNames = Dictionary(devices.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        var seenPreceding: Set<UUID> = []
        var precedingBatches: [RunningBatch] = []
        let precedingTasks: [Task<BulkWriteOutcome, Never>] = batch.affectedDeviceIds.compactMap { memberId in
            guard let entry = activeLocalLightGroupMemberTasks[memberId],
                  seenPreceding.insert(entry.batchId).inserted else { return nil }
            if let running = runningBatches[entry.batchId] {
                precedingBatches.append(running)
            }
            return entry.task
        }
        let isDeviceStillAllowed: @MainActor @Sendable (String) -> Bool = { [weak self] deviceId in
            guard let self,
                  let live = self.devices.first(where: { $0.id == deviceId }) else { return false }
            return LocalLightGroup.isEligibleMember(live, markedLightIds: self.switchLightMarkedIds)
        }
        let task = Task { () -> BulkWriteOutcome in
            defer {
                runningBatches[bannerId]?.isFinished = true
                runningBatches[bannerId] = nil
                for memberId in batch.affectedDeviceIds
                where activeLocalLightGroupMemberTasks[memberId]?.batchId == bannerId {
                    activeLocalLightGroupMemberTasks.removeValue(forKey: memberId)
                }
            }
            for preceding in precedingTasks {
                _ = await preceding.value
            }
            guard context == controlContextID,
                  runningBatches[bannerId]?.isStopped == false else { return .partial }
            guard let outcome = await runBatchCommands(
                batch.commands, context: context, batchId: bannerId, writes: batch.writes,
                coalesceSwitchChannels: true, respectScreenLock: true,
                isDeviceStillAllowed: isDeviceStillAllowed
            ) else { return .partial }

            if undoBanner?.id == bannerId {
                undoBanner?.attemptedDeviceIds = runningBatches[bannerId]?.chainAttemptedDeviceIds()
                    ?? outcome.attemptedDeviceIds
            }
            let failed = outcome.failedDeviceIds
            let lockBlocked = outcome.screenLockBlockedDeviceIds
            let policyRevoked = outcome.policyRevokedDeviceIds
            let refused = Set(failed.union(lockBlocked).union(policyRevoked).filter { outcome.acceptedByDevice[$0] == nil })
            let dropped = refused.union(outcome.takenOverDeviceIds)
            if !dropped.isEmpty {
                revertRefusedBatchWrites(refused, writes: batch.writes)
                let remaining = batch.affectedDeviceIds.subtracting(dropped).count
                trimUndoBanner(
                    bannerId, droppedDeviceIds: dropped, restoreCommands: batch.restoreCommands,
                    remainingDeviceCount: remaining, title: bannerTitle(remaining)
                )
            }

            let reportedFailureIds = failed.subtracting(outcome.sessionRefusedDeviceIds)
            if !lockBlocked.isEmpty {
                if !rejectControlWhileLocked() { showToast(screenLockBlockedMessage, isError: true) }
            } else if !reportedFailureIds.isEmpty {
                let names = Self.batchFailureNames(
                    commands: batch.commands, failedDeviceIds: reportedFailureIds,
                    acceptedByDevice: outcome.acceptedByDevice, deviceNames: deviceNames
                )
                if !names.refused.isEmpty || !names.partlyApplied.isEmpty {
                    showBatchWriteFailure(
                        actionTitle: actionTitle, refusedNames: names.refused, partlyAppliedNames: names.partlyApplied
                    )
                }
            }

            let succeededIntents = batch.habitIntents.filter {
                outcome.attemptedDeviceIds.contains($0.targetId)
                    && !failed.contains($0.targetId)
                    && !lockBlocked.contains($0.targetId)
                    && !policyRevoked.contains($0.targetId)
                    && !outcome.takenOverDeviceIds.contains($0.targetId)
            }
            if context == controlContextID, !succeededIntents.isEmpty, recordsHabits, undoBanner?.id == bannerId {
                undoBanner?.habitReceipt = confirmManualControl(intents: succeededIntents)
            }
            if !outcome.sessionRefusedDeviceIds.isEmpty { return .refusedByMiSession }
            if !failed.isEmpty || !lockBlocked.isEmpty || !policyRevoked.isEmpty || !outcome.takenOverDeviceIds.isEmpty {
                return .partial
            }
            return .completed
        }
        let runningBatch = RunningBatch(task: task, writes: batch.writes)
        runningBatch.baselineDevices = batch.baselineDevices
        runningBatch.chainTouchedFields = batch.chainTouchedFields
        runningBatch.queuedBehindBatches = precedingBatches
        runningBatch.predecessorLinks = batch.predecessorDevices.values.map {
            RunningBatch.PredecessorLink(batch: $0.batch, deviceIds: $0.deviceIds)
        }
        for (predecessor, deviceId) in batch.supersededPredecessors {
            predecessor.supersededDeviceIds.insert(deviceId)
        }
        runningBatch.revokePendingDevice = { [weak self] revokedId in
            guard let self,
                  let running = self.runningBatches[bannerId],
                  !running.isStopped,
                  batch.affectedDeviceIds.contains(revokedId),
                  !running.attemptedDeviceIds.contains(revokedId),
                  running.policyRevokedDeviceIds.insert(revokedId).inserted else { return }
            self.revertRefusedBatchWrites([revokedId], writes: batch.writes)
            let dropped = running.policyRevokedDeviceIds.union(running.takenOverDeviceIds)
            let remaining = batch.affectedDeviceIds.subtracting(dropped).count
            self.trimUndoBanner(
                bannerId, droppedDeviceIds: dropped, restoreCommands: batch.restoreCommands,
                remainingDeviceCount: remaining, title: bannerTitle(remaining)
            )
        }
        runningBatches[bannerId] = runningBatch
        for memberId in batch.affectedDeviceIds {
            activeLocalLightGroupMemberTasks[memberId] = (bannerId, task)
        }
        return task
    }
}
