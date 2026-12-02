import Foundation
import Observation

// Assistant side of HomeStore: local command bar, recent-action ranking,
// and applying intents to devices.
// Stored state lives in HomeStore.swift (extensions cannot hold stored properties).

/// Test seam for how long a finished assistant reply stays on screen. Production always uses
/// `.production`; suites whose assertions run after a command pin `.never` so a loaded runner
/// cannot turn the reply into `.idle` before the assert reads it.
enum AssistantAutoResetTiming: Sendable {
    /// 3.2 s after a reply, 8 s while a risky action waits for a tap.
    case production
    /// Replaces both production delays.
    case fixed(Duration)
    /// Lets a test release the sleep for the requested delay.
    case controlledSleep(@Sendable (Duration) async -> Void)
    /// Keeps the reply (and its receipt) until something else changes the state.
    case never
}

extension HomeStore {
    public var userHabitMemory: UserHabitMemory {
        get { UserHabitMemory.load(from: userDefaults) }
        set { newValue.save(to: userDefaults) }
    }

    public func presentAssistantBar() {
        isShowingAssistantBar = true
        refreshRecentSuggestions()
        assistantFocusRequest &+= 1
    }

    /// Recomputes the "最近常用" quick actions (≤ 4) from recorded frequency + recency.
    public func refreshRecentSuggestions() {
        guard !assistantState.isUserActive else { return }
        let next = recentSuggestions()
        if assistantSuggestions != next {
            assistantSuggestions = next
        }
    }

    func recentSuggestions() -> [AssistantSuggestion] {
        userHabitMemory.topSuggestions(
            devices: devices,
            scenes: scenes
        )
    }

    public func setPreviewState(
        assistantState: AssistantState,
        suggestions: [AssistantSuggestion],
        undoBanner: UndoBanner? = nil,
        homeBackend: HomeBackend? = nil,
        miSessionMaskedUserId: String? = nil
    ) {
        self.assistantState = assistantState
        self.assistantSuggestions = suggestions
        self.undoBanner = undoBanner
        if let homeBackend {
            self.homeBackend = homeBackend
        }
        if let miSessionMaskedUserId {
            self.miSessionMaskedUserId = miSessionMaskedUserId
        }
    }

    public func dismissAssistantBar() {
        isShowingAssistantBar = false
        pendingDiffPreview = nil
        if assistantState != .thinking {
            setAssistantState(.idle)
        }
    }

    /// The manual hazard rule for a command the user issued. A local plan has no confirmation chips
    /// of its own, so a high-risk device asks here before it changes (#143, #274 review). Low-risk
    /// devices pass through untouched, and any modal run re-checks sibling intents against the
    /// latest marks, device categories, and source contexts.
    private func hazardApprovedIntents(_ intents: [DeviceIntent]) -> [DeviceIntent] {
        let contextBeforeModal = controlContextID
        let generationBeforeModal = connectionStateGeneration
        var capturedContexts: [String: ModalDeviceContext] = [:]
        var capturedSceneEntities: [String: String] = [:]
        var promptedProfiles: [Int: ManualControlHazardProfile] = [:]
        var approvedIndices: Set<Int> = []
        var rejectedIndices: Set<Int> = []
        var didPresentAnyModal = false

        var didPresentModalInPass = false
        repeat {
            didPresentModalInPass = false
            guard controlContextID == contextBeforeModal,
                  connectionStateGeneration == generationBeforeModal else { return [] }
            if didPresentAnyModal, rejectControlWhileLocked() { return [] }
            for idx in intents.indices where !rejectedIndices.contains(idx) {
                let intent = intents[idx]
                if case .activateScene = intent.operation {
                    guard capabilitySceneControlRejectionMessage(forSceneIdOrName: intent.targetId) == nil,
                          let liveScene = scenes.first(where: { $0.id == intent.targetId }),
                          haCommandWriteRejection(for: liveScene.entityId) == nil else {
                        approvedIndices.remove(idx)
                        rejectedIndices.insert(idx)
                        continue
                    }
                    if capturedSceneEntities[liveScene.id] == nil {
                        capturedSceneEntities[liveScene.id] = liveScene.entityId
                    }
                    if capturedSceneEntities[liveScene.id] == liveScene.entityId {
                        approvedIndices.insert(idx)
                    } else {
                        approvedIndices.remove(idx)
                        rejectedIndices.insert(idx)
                    }
                    continue
                }
                guard capabilityWriteRejection(forDeviceId: intent.targetId) == nil,
                      let liveDevice = devices.first(where: { $0.id == intent.targetId }) else {
                    approvedIndices.remove(idx)
                    rejectedIndices.insert(idx)
                    continue
                }
                if capturedContexts[liveDevice.id] == nil {
                    capturedContexts[liveDevice.id] = captureModalDeviceContext(for: liveDevice)
                }
                guard let captured = capturedContexts[liveDevice.id],
                      matchesModalDeviceContext(captured) else {
                    approvedIndices.remove(idx)
                    rejectedIndices.insert(idx)
                    continue
                }
                let marks = SwitchLightMarks.load(defaults: userDefaults)
                let needsConfirm = ManualControlPolicy.requiresConfirmation(
                    intent.operation,
                    for: liveDevice,
                    markedLightIds: marks
                )
                if !needsConfirm {
                    approvedIndices.insert(idx)
                } else if let promptedProfile = promptedProfiles[idx] {
                    if ManualControlHazardProfile(liveDevice) != promptedProfile {
                        approvedIndices.remove(idx)
                        rejectedIndices.insert(idx)
                    }
                } else {
                    approvedIndices.remove(idx)
                    if rejectControlWhileLocked() { return [] }
                    let prePromptContext = captureModalDeviceContext(for: liveDevice)
                    promptedProfiles[idx] = prePromptContext.hazardProfile
                    didPresentModalInPass = true
                    didPresentAnyModal = true
                    if allowManualControl(intent.operation, for: liveDevice),
                       let postDevice = resolvePostModalDevice(prePromptContext),
                       !rejectChangedPostModalHazard(
                           intent.operation,
                           on: postDevice,
                           captured: prePromptContext,
                           didPresentModal: true
                       ) {
                        approvedIndices.insert(idx)
                    } else {
                        rejectedIndices.insert(idx)
                    }
                }
            }
        } while didPresentModalInPass

        guard controlContextID == contextBeforeModal,
              connectionStateGeneration == generationBeforeModal else { return [] }
        if didPresentAnyModal, rejectControlWhileLocked() { return [] }
        return intents.enumerated().compactMap { idx, intent in
            guard approvedIndices.contains(idx), !rejectedIndices.contains(idx) else {
                return nil
            }
            if case .activateScene = intent.operation {
                guard capabilitySceneControlRejectionMessage(forSceneIdOrName: intent.targetId) == nil,
                      let liveScene = scenes.first(where: { $0.id == intent.targetId }),
                      haCommandWriteRejection(for: liveScene.entityId) == nil,
                      capturedSceneEntities[liveScene.id] == liveScene.entityId else {
                    return nil
                }
                return intent
            }
            guard let captured = capturedContexts[intent.targetId],
                  matchesModalDeviceContext(captured) else {
                return nil
            }
            return intent
        }
    }

    public func applyAssistantSuggestion(_ suggestion: AssistantSuggestion, offersUndoBanner: Bool = true) async {
        let contextBeforeModal = controlContextID
        assistantSuggestions.removeAll { $0.id == suggestion.id }
        if let capabilityMsg = firstPlanCapabilityRejectionMessage(for: suggestion.intents) {
            showToast(capabilityMsg, isError: true)
            setAssistantState(.failed(capabilityMsg))
            return
        }
        let intents = hazardApprovedIntents(suggestion.intents)
        if let capabilityMsg = firstPlanCapabilityRejectionMessage(for: suggestion.intents) {
            showToast(capabilityMsg, isError: true)
            setAssistantState(.failed(capabilityMsg))
            return
        }
        guard controlContextID == contextBeforeModal, !intents.isEmpty else {
            if isControlBlockedByScreenLock {
                setAssistantState(.failed(screenLockBlockedMessage))
            }
            return
        }
        let reply = IntentReply.describe(intents, devices: devices, scenes: scenes)
        let plan = IntentPlan(intents: intents, reply: reply, source: .model)
        _ = await executeIntentPlan(plan, recordedUtterance: nil, origin: .userInitiated, offersUndoBanner: offersUndoBanner)
    }

    /// Resolves a local one-line command and applies it.
    @discardableResult
    public func runAssistantCommand(_ text: String, preferDiffPreview: Bool = false) async -> IntentPlan? {
        let controlContext = controlContextID
        let spoken = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !spoken.isEmpty else { return nil }
        pendingDiffPreview = nil
        let startedAt = Date()
        let utterance = spoken
        if let query = LocalIntentParser.stateQuery(in: utterance) {
            assistantSuggestions = []
            let plan = query.answer(devices: devices)
            if let plan {
                setAssistantState(.done(plan.reply))
            } else {
                setAssistantState(.failed(L10n.tr("当前快照没有可回答的状态", "No matching state in the current snapshot")))
            }
            return plan
        }
        setAssistantState(.thinking)

        let catalogDevices = devices
        var plan: IntentPlan
        let localOutcome = LocalIntentParser.parseWithDiagnostic(
            utterance,
            devices: catalogDevices,
            scenes: scenes,
            panelRoom: panelRoom,
            usageOrder: userHabitMemory.usageOrder()
        )
        if case .matched(let local) = localOutcome {
            plan = local
        } else if case .missed(let missReason) = localOutcome, missReason != .unrecognizedPhrasing {
            let message = missReason == .unsupportedAction
                ? L10n.tr("该设备不支持此操作", "This device does not support that action")
                : L10n.tr("未找到匹配的设备，请检查房间或设备名称", "No matching device found; check the room or device name")
            setAssistantState(.failed(message))
            return nil
        } else {
            setAssistantState(.failed(L10n.tr(
                "未识别到可执行的指令。试试「打开客厅灯」「空调调到 26 度」这类说法",
                "Command not recognized. Try phrases like \"Turn on the living room light\" or \"Set the AC to 26\""
            )))
            return nil
        }
        guard controlContext == controlContextID else { return nil }
        if !plan.intents.isEmpty {
            let originalIntents = plan.intents
            if let capabilityMsg = firstPlanCapabilityRejectionMessage(for: originalIntents) {
                let blocked = IntentPlan(
                    intents: [],
                    reply: capabilityMsg,
                    source: plan.source
                )
                showToast(capabilityMsg, isError: true)
                setAssistantState(.failed(capabilityMsg))
                return blocked
            }
            if preferDiffPreview {
                let marks = SwitchLightMarks.load(defaults: userDefaults)
                if AssistantDiffPreview.requiresPreview(
                    intents: originalIntents,
                    devices: devices,
                    scenes: scenes,
                    markedLightIds: marks
                ) {
                    let preview = AssistantDiffPreview.build(
                        plan: plan,
                        devices: devices,
                        scenes: scenes,
                        markedLightIds: marks,
                        utterance: utterance,
                        startedAt: startedAt,
                        controlContextID: controlContext,
                        connectionStateGeneration: connectionStateGeneration
                    )
                    pendingDiffPreview = preview
                    isShowingAssistantBar = true
                    setAssistantState(.awaitingChoice(preview.title))
                    return plan
                }
            }
            let approved = hazardApprovedIntents(originalIntents)
            guard controlContext == controlContextID else { return nil }
            if let capabilityMsg = firstPlanCapabilityRejectionMessage(for: originalIntents) {
                let blocked = IntentPlan(
                    intents: [],
                    reply: capabilityMsg,
                    source: plan.source
                )
                showToast(capabilityMsg, isError: true)
                setAssistantState(.failed(capabilityMsg))
                return blocked
            }
            guard !approved.isEmpty else {
                if isControlBlockedByScreenLock {
                    let blocked = IntentPlan(
                        intents: [],
                        reply: screenLockBlockedMessage,
                        source: plan.source
                    )
                    setAssistantState(.failed(blocked.reply))
                    return blocked
                }
                let cancelled = IntentPlan(
                    intents: [],
                    reply: L10n.tr("已取消", "Cancelled"),
                    source: plan.source
                )
                setAssistantState(.done(cancelled.reply))
                return cancelled
            }
            if approved.count != plan.intents.count {
                plan = IntentPlan(
                    intents: approved,
                    reply: IntentReply.describe(approved, devices: devices, scenes: scenes),
                    source: plan.source,
                    suggestions: plan.suggestions
                )
            }
        }
        guard !plan.intents.isEmpty else {
            if !plan.suggestions.isEmpty {
                assistantSuggestions = plan.suggestions
                setAssistantState(.awaitingChoice(plan.reply.isEmpty
                    ? ModelActionPolicy.confirmationReply(ranReply: nil)
                    : plan.reply))
                return plan
            }
            if plan.source == .local, !plan.reply.isEmpty {
                assistantSuggestions = recentSuggestions()
                setAssistantState(.done(plan.reply))
                return plan
            }
            setAssistantState(.failed(plan.reply.isEmpty ? noMatchingActionReply : plan.reply))
            return plan
        }

        return await executeIntentPlan(
            plan,
            recordedUtterance: utterance,
            origin: .userInitiated,
            receiptStartedAt: startedAt
        )
    }

    /// Executes the pending inline diff preview after the user explicitly confirms it.
    @discardableResult
    public func confirmPendingDiffPreview() async -> IntentPlan? {
        guard let preview = pendingDiffPreview else { return nil }
        pendingDiffPreview = nil
        guard controlContextID == preview.controlContextID,
              connectionStateGeneration == preview.connectionStateGeneration else {
            setAssistantState(.done(L10n.tr("已取消", "Cancelled")))
            return nil
        }
        if rejectControlWhileLocked() {
            setAssistantState(.failed(screenLockBlockedMessage))
            return nil
        }
        if let capabilityMsg = firstPlanCapabilityRejectionMessage(for: preview.plan.intents) {
            showToast(capabilityMsg, isError: true)
            setAssistantState(.failed(capabilityMsg))
            return nil
        }
        for (deviceId, expectedProfile) in preview.hazardProfiles {
            guard let live = devices.first(where: { $0.id == deviceId }),
                  ManualControlHazardProfile(live) == expectedProfile else {
                setAssistantState(.done(L10n.tr("设备状态已变化，已取消执行", "Device state changed; cancelled")))
                return nil
            }
        }
        return await executeIntentPlan(
            preview.plan,
            recordedUtterance: preview.utterance,
            origin: .userInitiated,
            receiptStartedAt: preview.startedAt
        )
    }

    /// Dismisses the pending inline diff preview without sending any commands.
    public func cancelPendingDiffPreview() {
        guard pendingDiffPreview != nil else { return }
        pendingDiffPreview = nil
        setAssistantState(.done(L10n.tr("已取消", "Cancelled")))
    }

    /// Where an executed plan came from; only explicit user actions train recents (#34).
    enum AssistantExecutionOrigin: Equatable, Sendable {
        /// Local plan from a typed command, or a suggestion the user tapped.
        case userInitiated

        var recordsHabits: Bool { true }
        var blocksWhileScreenLocked: Bool { true }
    }

    func executeIntentPlan(
        _ plan: IntentPlan,
        recordedUtterance: String?,
        origin: AssistantExecutionOrigin,
        offersUndoBanner: Bool = true,
        receiptStartedAt: Date? = nil
    ) async -> IntentPlan {
        if origin.blocksWhileScreenLocked, isControlBlockedByScreenLock {
            showToast(screenLockBlockedMessage, isError: true)
            setAssistantState(.failed(screenLockBlockedMessage))
            return IntentPlan(
                intents: [],
                reply: screenLockBlockedMessage,
                source: plan.source
            )
        }
        if let capabilityMessage = firstPlanCapabilityRejectionMessage(for: plan.intents) {
            showToast(capabilityMessage, isError: true)
            setAssistantState(.failed(capabilityMessage))
            return IntentPlan(
                intents: [],
                reply: capabilityMessage,
                source: plan.source
            )
        }
        let context = controlContextID
        let previousSnapshot = devices
        var groupOrder: [String] = []
        var intentsByTarget: [String: [DeviceIntent]] = [:]
        for intent in plan.intents {
            if intentsByTarget[intent.targetId] == nil { groupOrder.append(intent.targetId) }
            intentsByTarget[intent.targetId, default: []].append(intent)
        }

        var outcomes: [AssistantApplyOutcome] = []
        // Run devices concurrently while preserving each device's intent order.
        let deviceTasks = groupOrder.map { targetId in
            let intents = intentsByTarget[targetId] ?? []
            return Task { () -> [AssistantApplyOutcome] in
                var out: [AssistantApplyOutcome] = []
                for intent in intents {
                    guard context == self.controlContextID else { break }
                    out.append(await self.apply(intent, context: context))
                }
                return out
            }
        }
        for task in deviceTasks {
            outcomes.append(contentsOf: await task.value)
        }
        var restoreCommands: [DeviceCommand] = []
        var failedNames: [String] = []
        var offlineNames: [String] = []
        var appliedDeviceIds: Set<String> = []
        var appliedSceneIds: Set<String> = []
        var succeededIntents: [DeviceIntent] = []
        var cancelledCount = 0
        for outcome in outcomes {
            switch outcome {
            case .applied(let intent, let deviceId, let restore):
                succeededIntents.append(intent)
                restoreCommands.append(contentsOf: restore)
                if let deviceId { appliedDeviceIds.insert(deviceId) }
            case .appliedScene(let intent, let sceneId):
                succeededIntents.append(intent)
                appliedSceneIds.insert(sceneId)
            case .cancelled:
                cancelledCount += 1
            case .failed(let name):
                if !failedNames.contains(name) { failedNames.append(name) }
            case .offline(let name):
                if !offlineNames.contains(name) { offlineNames.append(name) }
            case .skipped:
                break
            }
        }

        guard context == controlContextID else { return plan }

        // Only explicit user actions record into recents, and only for intents that actually succeeded (#34/#113).
        var habitReceipt: UserHabitMemory.RecordingReceipt?
        if origin.recordsHabits, isHabitLearningEnabled, !succeededIntents.isEmpty {
            var memory = userHabitMemory
            habitReceipt = memory.record(intents: succeededIntents, now: assistantNow())
            userHabitMemory = memory
        }

        if offersUndoBanner, !appliedDeviceIds.isEmpty, !restoreCommands.isEmpty {
            scheduleUndoBanner(
                title: plan.reply.isEmpty ? L10n.tr("已执行指令", "Executed command") : plan.reply,
                restoreCommands: restoreCommands.reversed(),
                previousDevices: previousSnapshot,
                deviceCount: appliedDeviceIds.count,
                habitReceipt: habitReceipt
            )
        }

        if !failedNames.isEmpty {
            let sep = L10n.isEnglish ? ", " : "、"
            setAssistantState(.failed(L10n.tr("\(failedNames.joined(separator: sep)) 未响应", "\(failedNames.joined(separator: sep)) did not respond")))
        } else if outcomes.allSatisfy({ outcome in
            if case .applied = outcome { return false }
            if case .appliedScene = outcome { return false }
            return true
        }) {
            if cancelledCount > 0, offlineNames.isEmpty {
                setAssistantState(.done(L10n.tr("已取消", "Cancelled")))
            } else {
                let sep = L10n.isEnglish ? ", " : "、"
                let reason = offlineNames.isEmpty
                    ? L10n.tr("没有可执行的设备操作", "No matching device actions")
                    : L10n.tr("\(offlineNames.joined(separator: sep)) 当前离线", "\(offlineNames.joined(separator: sep)) offline")
                setAssistantState(.failed(reason))
            }
        } else {
            assistantSuggestions = plan.suggestions.isEmpty ? recentSuggestions() : plan.suggestions
            let receipt = receiptStartedAt.map { start in
                AssistantExecutionReceipt(
                    route: .localRule,
                    elapsedMilliseconds: elapsedMilliseconds(since: start)
                )
            }
            let momentaryIds = Set(devices.filter(\.isMomentaryButton).map(\.id))
            let resolvedReply: String
            if plan.intents.contains(where: { momentaryIds.contains($0.targetId) }) {
                resolvedReply = IntentReply.describe(plan.intents, devices: devices, scenes: scenes)
            } else {
                resolvedReply = plan.reply
            }
            setAssistantState(.done(resolvedReply), receipt: receipt)
        }
        return plan
    }

    private enum AssistantApplyOutcome: Sendable {
        case applied(intent: DeviceIntent, deviceId: String?, restore: [DeviceCommand])
        /// A scene ran: it counts toward habit learning but offers no device undo (#113).
        case appliedScene(intent: DeviceIntent, sceneId: String)
        /// The user declined the confirmation (or the context changed behind it); not a failure.
        case cancelled
        case failed(String)
        case offline(String)
        case skipped
    }

    nonisolated struct AssistantEffect {
        let updated: SmartDevice
        let command: DeviceCommand
        let restore: [DeviceCommand]
    }

    /// The single execution path for assistant intents: optimistic update, lock, dispatch, rollback on failure.
    private func apply(_ intent: DeviceIntent, context: UUID) async -> AssistantApplyOutcome {
        guard context == controlContextID else { return .skipped }
        if intent.operation == .activateScene {
            if let capabilityMessage = capabilitySceneControlRejectionMessage(forSceneIdOrName: intent.targetId) {
                return .failed(capabilityMessage)
            }
            if let reason = evaluateSceneControlRejection(sceneId: intent.targetId) {
                return .failed(reason.userMessage)
            }
            guard let scene = scenes.first(where: { $0.id == intent.targetId }) else { return .skipped }
            do {
                try await executeDeviceCommand(.activateScene(entityId: scene.entityId))
                guard context == controlContextID else { return .skipped }
                return .appliedScene(intent: intent, sceneId: intent.targetId)
            } catch is CancellationError {
                // Declining the confirmation is a user choice, not a device failure.
                return .cancelled
            } catch {
                return .failed(scene.name)
            }
        }

        if let reason = capabilityWriteRejection(forDeviceId: intent.targetId) {
            return .failed(reason.userMessage)
        }
        guard let previous = devices.first(where: { $0.id == intent.targetId }) else { return .skipped }
        guard previous.isOnline else { return .offline(previous.name) }
        // Appliance cards are not assistant-controllable in this cut. Their `.power` effect exists
        // only so All Off undo can restore them; direct assistant plans still skip them (#300).
        guard IntentDeviceCategory(previous).isAssistantControllable else { return .skipped }
        guard let effect = Self.assistantEffect(of: intent.operation, on: previous) else { return .skipped }

        let write = beginOptimisticWrite(
            from: previous,
            to: previous.isMomentaryButton ? nil : effect.updated,
            lock: .seconds(3.0)
        )
        do {
            try await send(effect.command, for: write, context: context)
            guard context == controlContextID else { return .skipped }
            return .applied(intent: intent, deviceId: previous.isMomentaryButton ? nil : previous.id, restore: effect.restore)
        } catch {
            guard context == controlContextID else { return .skipped }
            return .failed(previous.name)
        }
    }

    static func undoOperation(for command: DeviceCommand) -> IntentOperation? {
        switch command {
        case .setLightPower(_, let on), .setFanPower(_, let on), .setSwitch(_, let on): return .power(on)
        case .setLightBrightness(_, let percent): return .brightness(percent)
        case .setLightColorTemp(_, let kelvin): return .colorTemperature(kelvin)
        case .setLightEffect(_, let effect): return .lightEffect(effect)
        case .setClimatePower(_, let on, let mode): return .hvacMode(on ? mode : "off")
        case .setClimateMode(_, let mode): return .hvacMode(mode)
        case .setClimateTemperature(_, let temperature): return .targetTemperature(temperature)
        case .setClimateFanMode(_, let mode), .setFanPresetMode(_, let mode): return .fanSpeed(mode)
        case .setFanPercentage(_, let percent): return .fanPercentage(percent)
        case .setFanOscillating(_, let on): return .oscillation(on)
        case .vacuumAction(_, .start): return .power(true)
        case .vacuumAction(_, .returnToBase): return .power(false)
        default: return nil
        }
    }

    private static func tvPowerUndoOperation(for command: DeviceCommand, on device: SmartDevice) -> IntentOperation? {
        guard case .pressButton(let entityId) = command,
              case .tv(let spec) = device.kind else { return nil }
        if entityId == spec.turnOnButtonId || entityId == spec.powerOnActionId {
            return .power(true)
        }
        if entityId == spec.powerOffActionId {
            return .power(false)
        }
        return nil
    }

    static func undoEffect(of command: DeviceCommand, on device: SmartDevice) -> SmartDevice? {
        guard let operation = undoOperation(for: command) ?? tvPowerUndoOperation(for: command, on: device),
              let effect = assistantEffect(of: operation, on: device),
              effect.command.targetEntityId == command.targetEntityId else { return nil }
        if case .setClimatePower = command { return effect.updated }
        guard effect.command == command else { return nil }
        return effect.updated
    }

    static func retargetedUndoEffect(
        of command: DeviceCommand,
        on device: SmartDevice
    ) -> (updated: SmartDevice, command: DeviceCommand)? {
        guard let operation = undoOperation(for: command) ?? tvPowerUndoOperation(for: command, on: device),
              let effect = assistantEffect(of: operation, on: device) else { return nil }
        if case .setClimatePower(_, let on, let mode) = command,
           case .climate(let spec) = device.kind {
            return (
                effect.updated,
                .setClimatePower(entityId: spec.entityId, isOn: on, fallbackMode: mode)
            )
        }
        return (effect.updated, effect.command)
    }

    /// Verify the same intermediate states and reverse command order used by real execution.
    static func isAssistantSuggestionReversible(_ suggestion: AssistantSuggestion, devices: [SmartDevice]) -> Bool {
        var snapshots: [String: (before: SmartDevice, after: SmartDevice)] = [:]
        var restore: [(targetId: String, command: DeviceCommand)] = []
        for intent in suggestion.intents {
            guard let original = devices.first(where: { $0.id == intent.targetId }),
                  !original.isMomentaryButton else { return false }
            let current = snapshots[intent.targetId]?.after ?? original
            guard let effect = assistantEffect(of: intent.operation, on: current),
                  !effect.restore.isEmpty else { return false }
            snapshots[intent.targetId] = (original, effect.updated)
            for command in effect.restore { restore.append((intent.targetId, command)) }
        }
        guard !restore.isEmpty else { return false }
        for step in restore.reversed() {
            guard let snapshot = snapshots[step.targetId],
                  let restored = undoEffect(of: step.command, on: snapshot.after) else { return false }
            snapshots[step.targetId] = (snapshot.before, restored)
        }
        return snapshots.values.allSatisfy { $0.before.kind == $0.after.kind }
    }

    nonisolated static func assistantEffect(of operation: IntentOperation, on device: SmartDevice) -> AssistantEffect? {
        guard let op = IntentValidator.normalize(operation, for: device) else { return nil }
        var updated = device

        switch (op, device.kind) {
        case (.power(let on), .light(var s)):
            let restore = DeviceCommand.setLightPower(entityId: s.entityId, isOn: s.isOn)
            s.isOn = on
            updated.kind = .light(s)
            return AssistantEffect(updated: updated, command: .setLightPower(entityId: s.entityId, isOn: on), restore: [restore])

        case (.brightness(let percent), .light(var s)):
            var restore: [DeviceCommand] = []
            if !s.isOn { restore.append(.setLightPower(entityId: s.entityId, isOn: false)) }
            if let previous = s.brightnessPercent {
                restore.append(.setLightBrightness(entityId: s.entityId, percent: previous))
            } else if s.isOn {
                restore.append(.setLightBrightness(entityId: s.entityId, percent: 100))
            }
            s.isOn = true
            s.brightnessPercent = percent
            updated.kind = .light(s)
            return AssistantEffect(updated: updated, command: .setLightBrightness(entityId: s.entityId, percent: percent), restore: restore)

        case (.colorTemperature(let kelvin), .light(var s)):
            var restore: [DeviceCommand] = []
            if !s.isOn { restore.append(.setLightPower(entityId: s.entityId, isOn: false)) }
            if let prevKelvin = s.colorTempKelvin {
                if let effect = s.currentEffect { restore.append(.setLightEffect(entityId: s.entityId, effect: effect)) }
                restore.append(.setLightColorTemp(entityId: s.entityId, kelvin: prevKelvin))
            } else if s.isOn {
                restore.append(.setLightPower(entityId: s.entityId, isOn: true))
            }
            s.isOn = true
            s.colorTempKelvin = kelvin
            s.currentEffect = nil
            updated.kind = .light(s)
            return AssistantEffect(updated: updated, command: .setLightColorTemp(entityId: s.entityId, kelvin: kelvin), restore: restore)

        case (.lightEffect(let effect), .light(var s)):
            var restore: [DeviceCommand] = []
            if !s.isOn { restore.append(.setLightPower(entityId: s.entityId, isOn: false)) }
            if let prevEffect = s.currentEffect {
                restore.append(.setLightEffect(entityId: s.entityId, effect: prevEffect))
            } else if let prevKelvin = s.colorTempKelvin {
                restore.append(.setLightColorTemp(entityId: s.entityId, kelvin: prevKelvin))
            } else if s.isOn {
                restore.append(.setLightPower(entityId: s.entityId, isOn: true))
            }
            s.isOn = true
            s.currentEffect = effect
            updated.kind = .light(s)
            return AssistantEffect(
                updated: updated,
                command: .setLightEffect(entityId: s.entityId, effect: effect),
                restore: restore
            )

        case (.power(let on), .climate(var s)):
            let wasOn = s.isOn && s.hvacMode != "off"
            let resumeMode = s.hvacMode == "off" ? (s.availableModes.first(where: { $0 != "off" }) ?? "heat") : s.hvacMode
            let restore = DeviceCommand.setClimatePower(entityId: s.entityId, isOn: wasOn, fallbackMode: resumeMode)
            s.isOn = on
            s.hvacMode = on ? resumeMode : "off"
            updated.kind = .climate(s)
            return AssistantEffect(
                updated: updated,
                command: .setClimatePower(entityId: s.entityId, isOn: on, fallbackMode: resumeMode),
                restore: [restore]
            )

        case (.hvacMode(let mode), .climate(var s)):
            let restore = DeviceCommand.setClimateMode(entityId: s.entityId, hvacMode: s.isOn ? s.hvacMode : "off")
            s.hvacMode = mode
            s.isOn = (mode != "off")
            updated.kind = .climate(s)
            return AssistantEffect(updated: updated, command: .setClimateMode(entityId: s.entityId, hvacMode: mode), restore: [restore])

        case (.targetTemperature(let temperature), .climate(var s)):
            let restore = DeviceCommand.setClimateTemperature(entityId: s.entityId, temperature: s.targetTemperature)
            s.targetTemperature = temperature
            updated.kind = .climate(s)
            return AssistantEffect(
                updated: updated,
                command: .setClimateTemperature(entityId: s.entityId, temperature: temperature),
                restore: [restore]
            )

        case (.power(let on), .fan(var s)):
            let restore = DeviceCommand.setFanPower(entityId: s.entityId, isOn: s.isOn)
            s.isOn = on
            updated.kind = .fan(s)
            return AssistantEffect(updated: updated, command: .setFanPower(entityId: s.entityId, isOn: on), restore: [restore])

        case (.power(let on), .plug(var s)):
            if s.switchEntityId.hasPrefix("button.") {
                guard on else { return nil }
                return AssistantEffect(updated: updated, command: .pressButton(entityId: s.switchEntityId), restore: [])
            }
            let restore = DeviceCommand.setSwitch(entityId: s.switchEntityId, isOn: s.isOn)
            s.isOn = on
            updated.kind = .plug(s)
            return AssistantEffect(updated: updated, command: .setSwitch(entityId: s.switchEntityId, isOn: on), restore: [restore])

        case (.power(let on), .vacuum(var s)):
            let restore = DeviceCommand.vacuumAction(entityId: s.entityId, action: s.isCleaning ? .start : .returnToBase)
            s.status = on ? "cleaning" : "returning"
            updated.kind = .vacuum(s)
            return AssistantEffect(
                updated: updated,
                command: .vacuumAction(entityId: s.entityId, action: on ? .start : .returnToBase),
                restore: [restore]
            )

        case (.power(let on), .tv(var s)):
            guard s.powerWritable else { return nil }
            let wasOn = s.state != "off" && s.state != "standby"
            let powerCommand: DeviceCommand = if on, let btnId = s.turnOnButtonId {
                .pressButton(entityId: btnId)
            } else if on, let actionId = s.powerOnActionId {
                .pressButton(entityId: actionId)
            } else if !on, let actionId = s.powerOffActionId {
                .pressButton(entityId: actionId)
            } else {
                .setSwitch(entityId: s.mediaEntityId, isOn: on)
            }
            let restoreCommand: DeviceCommand = if wasOn, let btnId = s.turnOnButtonId {
                .pressButton(entityId: btnId)
            } else if wasOn, let actionId = s.powerOnActionId {
                .pressButton(entityId: actionId)
            } else if !wasOn, let actionId = s.powerOffActionId {
                .pressButton(entityId: actionId)
            } else {
                .setSwitch(entityId: s.mediaEntityId, isOn: wasOn)
            }
            s.state = on ? "on" : "standby"
            updated.kind = .tv(s)
            return AssistantEffect(
                updated: updated,
                command: powerCommand,
                restore: [restoreCommand]
            )


        case (.power(let on), .camera(var s)):
            let restore = DeviceCommand.setSwitch(entityId: s.entityId, isOn: s.isOn)
            s.isOn = on
            updated.kind = .camera(s)
            return AssistantEffect(
                updated: updated,
                command: .setSwitch(entityId: s.entityId, isOn: on),
                restore: [restore]
            )
        case (.power(let on), .appliance(var s)):
            let restore = DeviceCommand.setSwitch(entityId: s.powerEntityId, isOn: s.isOn)
            s.isOn = on
            updated.kind = .appliance(s)
            return AssistantEffect(
                updated: updated,
                command: .setSwitch(entityId: s.powerEntityId, isOn: on),
                restore: [restore]
            )
        case (.power(let on), .humidifier(var s)):
            let restore = DeviceCommand.setSwitch(entityId: s.entityId, isOn: s.isOn)
            s.isOn = on
            updated.kind = .humidifier(s)
            return AssistantEffect(
                updated: updated,
                command: .setSwitch(entityId: s.entityId, isOn: on),
                restore: [restore]
            )
        case (.power(let on), .valve(var s)):
            let restore = DeviceCommand.setSwitch(entityId: s.entityId, isOn: s.isOpen)
            s.isOpen = on
            updated.kind = .valve(s)
            return AssistantEffect(
                updated: updated,
                command: .setSwitch(entityId: s.entityId, isOn: on),
                restore: [restore]
            )

        case (.power(let on), .cover(var s)):
            let cmd: DeviceCommand? = if let opt = (on ? s.openDescription : s.closeDescription) { DeviceCommand.setSelectOption(entityId: s.entityId, option: opt) }
                else if s.positionWritable { DeviceCommand.setNumberValue(entityId: s.entityId, value: on ? 100 : 0) }
                else { nil }
            guard let command = cmd else { return nil }
            let restore: [DeviceCommand] = if s.positionWritable, let prev = s.positionPercent { [DeviceCommand.setNumberValue(entityId: s.entityId, value: Double(prev))] }
                else if let prev = s.positionPercent, let opt = (prev == 0 ? s.closeDescription : s.openDescription) { [DeviceCommand.setSelectOption(entityId: s.entityId, option: opt)] }
                else { [] }
            s.positionPercent = on ? 100 : 0; s.motion = on ? .opening : .closing
            updated.kind = .cover(s)
            return AssistantEffect(updated: updated, command: command, restore: restore)

        case (.coverPosition(let percent), .cover(var s)):
            let clamped = max(0, min(100, percent))
            let cmd: DeviceCommand? = if s.positionWritable { DeviceCommand.setNumberValue(entityId: s.entityId, value: Double(clamped)) }
                else if clamped == 100, let open = s.openDescription { DeviceCommand.setSelectOption(entityId: s.entityId, option: open) }
                else if clamped == 0, let close = s.closeDescription { DeviceCommand.setSelectOption(entityId: s.entityId, option: close) }
                else { nil }
            guard let command = cmd else { return nil }
            let prev = s.positionPercent
            let restore: [DeviceCommand] = (s.positionWritable && prev != nil) ? [DeviceCommand.setNumberValue(entityId: s.entityId, value: Double(prev!))] : []
            s.positionPercent = CoverSpec.snappedPosition(clamped)
            if let prev, clamped != prev { s.motion = clamped > prev ? .opening : .closing }
            updated.kind = .cover(s)
            return AssistantEffect(updated: updated, command: command, restore: restore)

        case (.fanPercentage(let percent), .fan(let s)):
            guard s.speedWritable, let previousPercent = s.percentage,
                  let change = fanPercentageChange(device, percent: percent) else { return nil }
            // The plan runs restore commands in reverse order.
            var restore: [DeviceCommand] = [.setFanPower(entityId: s.entityId, isOn: s.isOn)]
            if let preset = s.presetMode, preset != change.favoritePreset {
                restore.append(.setFanPresetMode(entityId: s.entityId, presetMode: preset))
            }
            if previousPercent > 0 {
                restore.append(.setFanPercentage(entityId: s.entityId, percent: previousPercent))
            }
            return AssistantEffect(updated: change.updated, command: change.command, restore: restore)

        case (.fanSpeed(let preset), .fan(var s)):
            var restore: [DeviceCommand] = []
            if !s.isOn { restore.append(.setFanPower(entityId: s.entityId, isOn: false)) }
            if let previous = s.presetMode {
                restore.append(.setFanPresetMode(entityId: s.entityId, presetMode: previous))
            } else if s.isOn {
                restore.append(.setFanPower(entityId: s.entityId, isOn: true))
            }
            s.isOn = true
            s.presetMode = preset
            updated.kind = .fan(s)
            return AssistantEffect(updated: updated, command: .setFanPresetMode(entityId: s.entityId, presetMode: preset), restore: restore)

        case (.fanSpeed(let fanMode), .climate(var s)):
            let restore = s.fanMode.map { [DeviceCommand.setClimateFanMode(entityId: s.entityId, fanMode: $0)] } ?? []
            s.fanMode = fanMode
            updated.kind = .climate(s)
            return AssistantEffect(updated: updated, command: .setClimateFanMode(entityId: s.entityId, fanMode: fanMode), restore: restore)

        case (.oscillation(let on), .fan(var s)):
            let restore = DeviceCommand.setFanOscillating(entityId: s.entityId, oscillating: s.isOscillating ?? !on)
            s.isOscillating = on
            updated.kind = .fan(s)
            return AssistantEffect(updated: updated, command: .setFanOscillating(entityId: s.entityId, oscillating: on), restore: [restore])

        default:
            return nil
        }
    }

    private func elapsedMilliseconds(since start: Date) -> Int {
        max(0, Int((Date().timeIntervalSince(start) * 1000).rounded()))
    }

    func setAssistantState(_ state: AssistantState, receipt: AssistantExecutionReceipt? = nil) {
        assistantState = state
        lastAssistantReceipt = receipt
        assistantResetTask?.cancel()
        assistantResetTask = nil
        switch state {
        case .done, .failed, .awaitingChoice:
            let timing = assistantAutoResetTiming
            if case .never = timing { return }
            let productionDelay: Duration = if case .awaitingChoice = state { .seconds(8) } else { .seconds(3.2) }
            let delay: Duration
            switch timing {
            case .production, .controlledSleep:
                delay = productionDelay
            case .fixed(let fixedDelay):
                delay = fixedDelay
            case .never:
                return
            }
            assistantResetTask = Task { [weak self] in
                if case .controlledSleep(let sleep) = timing {
                    await sleep(delay)
                } else {
                    try? await Task.sleep(for: delay)
                }
                guard !Task.isCancelled, let self, self.assistantState == state else { return }
                self.assistantState = .idle
                self.lastAssistantReceipt = nil
            }
        case .idle, .thinking:
            break
        }
    }
}

extension HomeStore {
    /// The parser found nothing to run. Name a sentence shape that works in this home.
    var noMatchingActionReply: String {
        let example = PanelSearch.commandExample(devices: devices)
        return L10n.tr(
            "没有找到可执行的设备操作，可以这样说：「\(example)」",
            "No matching device actions found. Try “\(example)”"
        )
    }
}
