import Foundation

struct KnownSourceRecord: Codable, Equatable, Sendable {
    let id: String
    let name: String
    let connection: ConnectionSourceKind?
    let sourceScope: String
}

extension HomeStore {
    static let capabilityDeviceIndexKey = "capability_device_index_v1"
    static let capabilitySceneIndexKey = "capability_scene_index_v1"
    static let capabilityMiotDidScopesKey = "capability_miot_did_scopes_v1"

    // MARK: - Connection & Account Enablement Queries

    public func isMiAccountEnabled(_ accountId: String) -> Bool {
        guard !isMiAccountPendingRemoval(accountId) else { return false }
        return !explicitlyDisabledConnections.contains(.xiaomiCloud)
            && !explicitlyDisabledScopes.contains(accountId)
    }

    public var enabledMiAccounts: [MiAccount] {
        miAccounts.filter { isMiAccountEnabled($0.id) }
    }

    public var hasEnabledMiSource: Bool {
        if !miAccounts.isEmpty { return !enabledMiAccounts.isEmpty }
        if let scope = miSessionScopeIdentifier { return isMiAccountEnabled(scope) }
        return hasMiSource && !explicitlyDisabledConnections.contains(.xiaomiCloud)
    }

    public var isAnyMiAccountEnabled: Bool {
        hasEnabledMiSource
    }

    public var isHAConnectionEnabled: Bool {
        if hasPendingHARemoval { return false }
        return !explicitlyDisabledConnections.contains(.homeAssistant)
            && !explicitlyDisabledScopes.contains(homeAssistantScopeIdentifier)
    }

    public var hasEnabledHASource: Bool {
        hasHASource && isHAConnectionEnabled
    }

    public var hasEnabledConfiguredSource: Bool {
        hasEnabledMiSource || hasEnabledHASource
    }

    public var allConfiguredSourcesTurnedOff: Bool {
        homeBackend != .demo
            && (hasHASource || hasMiSource || !miAccounts.isEmpty)
            && !hasEnabledConfiguredSource
    }

    func isPairedCardServedByEnabledHA(_ deviceId: String) -> Bool {
        hasEnabledHASource
            && pairedDeviceIDs.contains(deviceId)
            && pinnedSource(for: deviceId) != .xiaomiCloud
    }

    func enabledMiFailoverScope(for deviceId: String, accountHint: String?) -> String? {
        guard hasEnabledMiSource,
              pairedDeviceIDs.contains(deviceId),
              pinnedSource(for: deviceId) != .homeAssistant else {
            return nil
        }
        if let accountHint, !accountHint.isEmpty, isMiAccountEnabled(accountHint) {
            return accountHint
        }
        return enabledMiAccounts.first?.id ?? miSessionScopeIdentifier
    }

    var isMiOnboardingBackendEnabled: Bool {
        !explicitlyDisabledConnections.contains(.xiaomiCloud)
    }

    @discardableResult
    func updateDisabledConnections(
        recoverFromCorrupt: (disabledConnections: Set<ConnectionSourceKind>, disabledScopes: Set<String>)? = nil,
        _ mutate: (inout Set<ConnectionSourceKind>, inout Set<String>) -> Void
    ) -> Bool {
        let result = ConnectionDisableStore.update(defaults: userDefaults, recoverFromCorrupt: recoverFromCorrupt, mutate)
        if result.succeeded {
            if explicitlyDisabledConnections != result.disabledConnections
                || explicitlyDisabledScopes != result.disabledScopes {
                explicitlyDisabledConnections = result.disabledConnections
                explicitlyDisabledScopes = result.disabledScopes
            }
            connectionStateGeneration &+= 1
        }
        return result.succeeded
    }

    func canPersistDisabledConnections() -> Bool {
        ConnectionDisableStore.canPersist(defaults: userDefaults)
    }

    public var isCorruptDisabledConnectionsDiagnostic: Bool {
        identityMigrationDiagnostic == "corrupt_disabled_connections" || identityMigrationDiagnostic == "corrupt_capability_selection"
    }

    private func corruptRecoveryBaseline(
        enablingMiAccountId: String? = nil, enablingHA: Bool = false
    ) -> (disabledConnections: Set<ConnectionSourceKind>, disabledScopes: Set<String>)? {
        guard isCorruptDisabledConnectionsDiagnostic else { return nil }
        let removalState = ConnectionRemovalStore.readState(defaults: userDefaults)
        guard !removalState.readError, !hasCorruptConnectionRemovalState else { return nil }
        let pendingMi = Set(removalState.records.filter { $0.kind == .mi }.map(\.scope))
        let pendingHA = removalState.records.contains { $0.kind == .ha }
        let activeVault = credentialVault ?? ((!isTestEnvironment && userDefaults === UserDefaults.standard) ? .shared : nil)
        if let activeVault {
            guard activeVault.reloadForIdentityRecovery(interactive: true) else { return nil }
            if case .value(let data) = activeVault.lookup(KeychainHelper.tokenAccount), String(data: data, encoding: .utf8) == nil { return nil }
            if userDefaults === UserDefaults.standard,
               (userDefaults.object(forKey: KeychainHelper.legacyPlaintextTokenKey) != nil && activeVault.lookup(KeychainHelper.tokenAccount) == .missing)
               || (userDefaults.object(forKey: MiSessionStore.fallbackDefaultsKey) != nil && activeVault.lookup(MiSessionStore.keychainAccount) == .missing) { return nil }
        }
        guard activeVault != nil || userDefaults !== UserDefaults.standard,
              case .loaded(let liveAccounts) = MiSessionStore.loadAccountsResult(
                  defaults: userDefaults, vault: credentialVault, retryingUnavailable: false, migrateLegacyEnvelope: false
              ) else { return nil }
        let liveHasHA = !KeychainHelper.loadToken(defaults: userDefaults, vault: credentialVault).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if let id = enablingMiAccountId, pendingMi.contains(ConnectionRemovalStore.miScope(accountId: id)) || !liveAccounts.contains(where: { $0.id == id }) { return nil }
        if enablingHA {
            if let rawURL = userDefaults.object(forKey: "ha_server_url") {
                guard let urlStr = rawURL as? String, AssistantEndpoint(urlStr) != nil else { return nil }
            }
            if pendingHA || !liveHasHA { return nil }
        }
        return ((liveHasHA || pendingHA) ? [.homeAssistant] : [], Set(liveAccounts.map(\.id)))
    }

    private func commitEnableDisabledConnection(
        enablingMiAccountId: String? = nil, enablingHA: Bool = false,
        _ mutate: (inout Set<ConnectionSourceKind>, inout Set<String>) -> Void
    ) -> Bool? {
        let isCorruptDisable = isCorruptDisabledConnectionsDiagnostic
        let baseline = isCorruptDisable ? corruptRecoveryBaseline(enablingMiAccountId: enablingMiAccountId, enablingHA: enablingHA) : nil
        guard updateDisabledConnections(recoverFromCorrupt: baseline, mutate) else {
            showToast(isCorruptDisable && baseline == nil
                ? L10n.tr("无法确认已保存凭据或配置，请先检查钥匙串授权后重试", "Could not verify saved credentials or settings; check Keychain access and try again")
                : L10n.tr("无法保存连接状态，请重试", "Could not save connection state; try again"), isError: true)
            return nil
        }
        return baseline != nil
    }

    // MARK: - Xiaomi Account & Home Assistant Connection Enablement

    @discardableResult
    public func setMiAccountEnabled(_ enabled: Bool, id: String) -> Bool {
        if enabled {
            guard !isMiAccountPendingRemoval(id) else { return false }
            let wasDisabled = explicitlyDisabledConnections.contains(.xiaomiCloud)
                || explicitlyDisabledScopes.contains(id)
            guard wasDisabled || isCorruptDisabledConnectionsDiagnostic else { return true }
            guard let recovered = commitEnableDisabledConnection(enablingMiAccountId: id, { conns, scopes in
                conns.remove(.xiaomiCloud)
                scopes.remove(id)
            }) else { return false }
            revokedMiAccountScopes.remove(id)
            (activeDualProvider ?? (provider as? DualSourceHomeProvider))?.markXiaomiAccountEnabled(id)
            activeMiAccountsProvider?.markAccountEnabled(id)
            if recovered {
                guard retryIdentityMigration() else { return false }
                if provider is DualSourceHomeProvider || provider is MiAccountsProvider { pendingRevalidationScopes.insert(id) }
                return true
            }
            miSessionExpiresAt = enabledMiAccounts.compactMap(\.session.expiresAt).min()
            miSessionScopeIdentifier = enabledMiAccounts.first?.session.historyScopeIdentifier
            if provider is DualSourceHomeProvider || provider is MiAccountsProvider {
                pendingRevalidationScopes.insert(id)
                rebuildLiveProvider()
            } else {
                syncHistoryConnectionScopes()
            }
            return true
        }

        guard !isIdentityUncertain, canPersistDisabledConnections() else {
            showToast(L10n.tr("无法停用该连接：本地配置无法读取或保存", "Could not turn off this connection: settings could not be read or saved"), isError: true)
            return false
        }
        guard isMiAccountEnabled(id) else { return true }
        if !devices.isEmpty { syncIndexedDevices(from: devices) }
        if !scenes.isEmpty { syncIndexedScenes(from: scenes) }
        guard updateDisabledConnections({ _, scopes in scopes.insert(id) }) else {
            showToast(L10n.tr("无法停用该连接：本地配置无法保存", "Could not turn off this connection: settings could not be saved"), isError: true)
            return false
        }
        pendingRevalidationScopes.remove(id)
        applyMiAccountDisabledRuntimeState(id: id)
        return true
    }

    var hasManagedHAProvider: Bool {
        activeDualProvider != nil
            || provider.haWebSocketProvider != nil
            || haProviderFactory != nil
            || provider is DualSourceHomeProvider
    }

    @discardableResult
    public func setHAConnectionEnabled(_ enabled: Bool) -> Bool {
        let haScope = homeAssistantScopeIdentifier
        if enabled {
            guard !hasPendingHARemoval else { return false }
            let wasDisabled = explicitlyDisabledConnections.contains(.homeAssistant)
                || explicitlyDisabledScopes.contains(haScope)
            guard wasDisabled || isCorruptDisabledConnectionsDiagnostic else { return true }
            guard let recovered = commitEnableDisabledConnection(enablingHA: true, { conns, scopes in
                conns.remove(.homeAssistant)
                scopes.remove(haScope)
            }) else { return false }
            clearHATeardownState()
            if recovered {
                guard retryIdentityMigration() else { return false }
                if homeBackend != .demo, hasManagedHAProvider { pendingRevalidationScopes.insert(haScope) }
                return true
            }
            if homeBackend != .demo, hasManagedHAProvider {
                pendingRevalidationScopes.insert(haScope)
                if activeDualProvider != nil || provider.haWebSocketProvider != nil || haProviderFactory != nil {
                    rebuildLiveProvider()
                } else {
                    syncHistoryConnectionScopes()
                }
            } else {
                syncHistoryConnectionScopes()
            }
            return true
        }

        guard !isIdentityUncertain, canPersistDisabledConnections() else {
            showToast(L10n.tr("无法停用该连接：本地配置无法读取或保存", "Could not turn off this connection: settings could not be read or saved"), isError: true)
            return false
        }
        guard isHAConnectionEnabled else { return true }
        if !devices.isEmpty { syncIndexedDevices(from: devices) }
        if !scenes.isEmpty { syncIndexedScenes(from: scenes) }
        guard updateDisabledConnections({ conns, scopes in
            conns.insert(.homeAssistant)
            scopes.remove(haScope)
        }) else {
            showToast(L10n.tr("无法停用该连接：本地配置无法保存", "Could not turn off this connection: settings could not be saved"), isError: true)
            return false
        }
        pendingRevalidationScopes.remove(haScope)
        applyHADisabledRuntimeState()
        return true
    }

    func registerNewlyConfiguredScope(_ scope: String, connection: ConnectionSourceKind) {
        guard updateDisabledConnections({ conns, scopes in
            conns.remove(connection)
            scopes.remove(scope)
        }) else { return }
        if connection == .xiaomiCloud {
            revokedMiAccountScopes.remove(scope)
            (activeDualProvider ?? (provider as? DualSourceHomeProvider))?.markXiaomiAccountEnabled(scope)
            activeMiAccountsProvider?.markAccountEnabled(scope)
        }
        pendingRevalidationScopes.insert(scope)
    }

    func migrateHomeAssistantScope(from oldServerURL: String) {
        let oldScope = "ha:\(HAWebSocketProvider.canonicalHistoryScopeURL(oldServerURL))"
        let newScope = homeAssistantScopeIdentifier
        guard oldScope != newScope else { return }
        let removedOld = explicitlyDisabledScopes.remove(oldScope) != nil
        let removedNew = explicitlyDisabledScopes.remove(newScope) != nil
        if removedOld || removedNew {
            _ = updateDisabledConnections { _, scopes in
                scopes.remove(oldScope)
                scopes.remove(newScope)
            }
        }
    }

    func purgeRemovedAccountCapabilities(scopes: Set<String>) {
        guard !scopes.isEmpty else { return }
        pendingRevalidationScopes.subtract(scopes)
        explicitlyDisabledScopes.subtract(scopes)
        _ = updateDisabledConnections { _, disabledScopes in
            disabledScopes.subtract(scopes)
        }
        let beforeCount = indexedDevicesById.count
        indexedDevicesById = indexedDevicesById.filter { !scopes.contains($0.value.sourceScope) }
        if indexedDevicesById.count != beforeCount { persistIndexedDevices() }
        let beforeSceneCount = indexedScenesById.count
        indexedScenesById = indexedScenesById.filter { !scopes.contains($0.value.sourceScope) }
        if indexedScenesById.count != beforeSceneCount { persistIndexedScenes() }
        var didScopesChanged = false
        var updatedDidScopes: [String: Set<String>] = [:]
        for (did, ownerScopes) in miotDidToAccountScopes {
            let kept = ownerScopes.subtracting(scopes)
            if kept != ownerScopes { didScopesChanged = true }
            if !kept.isEmpty { updatedDidScopes[did] = kept }
        }
        if didScopesChanged {
            miotDidToAccountScopes = updatedDidScopes
            persistMiotDidScopes()
        }
    }

    /// A paired card copies the Xiaomi `accountId` even when Home Assistant drives it or can take over
    /// seamlessly (ADR-0008). Only rows exclusively controlled by the disabled Mi account are torn down.
    private func isMiOwnedRow(_ device: SmartDevice, accountId: String) -> Bool {
        guard deviceBackends[device.id] != .homeAssistant,
              !isPairedCardServedByEnabledHA(device.id) else {
            return false
        }
        return device.accountId == accountId
    }

    private func isHAExclusivelyOwnedRow(_ device: SmartDevice) -> Bool {
        if homeBackend == .demo { return false }
        if hasEnabledMiSource && pairedDeviceIDs.contains(device.id) { return false }
        if deviceBackends[device.id] == .homeAssistant { return true }
        if deviceBackends[device.id] == .xiaomiCloud { return false }
        if device.accountId != nil { return false }
        return homeBackend == .homeAssistant || indexedDevicesById[device.id]?.connection == .homeAssistant
    }

    func clearHATeardownState() {
        haTeardownToken &+= 1
        isDisablingHAConnection = false
        capabilityTeardownTask = nil
    }

    func collectHADisabledDeviceIds() -> (disabledDeviceIds: Set<String>, cameraTeardownIds: Set<String>) {
        let haCameraIds = Set(devices.compactMap { device -> String? in
            guard case .camera = device.kind else { return nil }
            if deviceBackends[device.id] == .homeAssistant
                || pinnedSource(for: device.id) == .homeAssistant
                || isHAExclusivelyOwnedRow(device) {
                return device.id
            }
            return nil
        })

        var disabledDeviceIds = Set(devices.filter { isHAExclusivelyOwnedRow($0) }.map(\.id))
        for (devId, indexed) in indexedDevicesById where indexed.connection == .homeAssistant {
            if !(hasEnabledMiSource && pairedDeviceIDs.contains(devId)) {
                disabledDeviceIds.insert(devId)
            }
        }
        return (disabledDeviceIds, disabledDeviceIds.union(haCameraIds))
    }

    func tearDownHACameras(_ cameraTeardownIds: Set<String>) {
        if let activeCam = activeLiveCameraDeviceId, cameraTeardownIds.contains(activeCam) {
            activeLiveCameraDeviceId = nil
        }
        onHAConnectionDisabled?(cameraTeardownIds)
    }

    private func trackHATeardownIfNeeded(before previousShutdownTask: Task<Void, Never>?) {
        guard let shutdownTask = providerShutdownTask, shutdownTask != previousShutdownTask else {
            clearHATeardownState()
            return
        }
        haTeardownToken &+= 1
        let token = haTeardownToken
        isDisablingHAConnection = true
        capabilityTeardownTask = Task { @MainActor [weak self] in
            await shutdownTask.value
            guard let self, self.haTeardownToken == token else { return }
            self.isDisablingHAConnection = false
            self.capabilityTeardownTask = nil
        }
    }

    private func applyHADisabledRuntimeState() {
        // Synchronously seal off reads, writes, and events on the active dual provider before any
        // async shutdown task runs so no refresh or history fetch can slip through the window.
        (activeDualProvider ?? (provider as? DualSourceHomeProvider))?.markBackendDisabled(.homeAssistant)

        guard homeBackend != .demo else {
            clearHATeardownState()
            return
        }

        _ = recordMiotDidAccountScopes(from: devices, facetsByDeviceId: deviceFacets)
        let survivingBanner: UndoBanner? = if hasEnabledMiSource, let banner = undoBanner,
            !partitionUndoCommandsByCapability(
                banner.restoreCommands,
                previousDevices: banner.previousDevices
            ).eligibleCommands.isEmpty {
            banner
        } else {
            nil
        }
        invalidateUndoContext()
        if let survivingBanner {
            scheduleUndoBanner(
                actionId: survivingBanner.actionId,
                title: survivingBanner.title,
                restoreCommands: survivingBanner.restoreCommands,
                previousDevices: survivingBanner.previousDevices,
                deviceCount: survivingBanner.deviceCount,
                habitReceipt: survivingBanner.habitReceipt,
                duration: survivingBanner.duration,
                attemptedDeviceIds: survivingBanner.attemptedDeviceIds,
                isAllOff: survivingBanner.isAllOff
            )
        }

        let (disabledDeviceIds, cameraTeardownIds) = collectHADisabledDeviceIds()

        pendingHAAddressSuggestion = nil
        haPlaintextPrompt = nil
        localNetworkBlocks.remove(.homeAssistant)
        sourceStatuses.removeValue(forKey: .homeAssistant)
        connectedBackends.remove(.homeAssistant)
        scenes = []

        for removedId in disabledDeviceIds {
            releaseReadBackEcho(for: removedId)
            cancelFacetWrites(for: removedId)
            cancelDebouncedWrites(for: removedId, recomputeRow: false)
            clearOptimisticLockEntries(for: removedId)
            clearOptimisticRevisions(for: removedId)
            manualWriteSessions.removeValue(forKey: removedId)
            deviceFacets.removeValue(forKey: removedId)
            deviceTransportDiagnostics.removeValue(forKey: removedId)
            deviceBackends.removeValue(forKey: removedId)
            lastReportedDevices.removeValue(forKey: removedId)
            lastReportedFacets.removeValue(forKey: removedId)
        }

        let retainedPairedIds = pairedDeviceIDs.subtracting(disabledDeviceIds)
        for pairedId in retainedPairedIds {
            let canFailOverToMi = hasEnabledMiSource && pinnedSource(for: pairedId) != .homeAssistant
            if deviceBackends[pairedId] == .homeAssistant || pinnedSource(for: pairedId) == .homeAssistant {
                releaseReadBackEcho(for: pairedId)
                cancelFacetWrites(for: pairedId)
                cancelDebouncedWrites(for: pairedId, recomputeRow: false)
                clearOptimisticLockEntries(for: pairedId)
                clearOptimisticRevisions(for: pairedId)
                manualWriteSessions.removeValue(forKey: pairedId)
                if canFailOverToMi {
                    deviceBackends[pairedId] = .xiaomiCloud
                }
            }
            if let existingFacets = deviceFacets[pairedId] {
                let keptFacets = existingFacets.filter { !shouldSuppressHAFacet($0) }
                if keptFacets.count != existingFacets.count {
                    cancelFacetWrites(for: pairedId)
                    if keptFacets.isEmpty {
                        deviceFacets.removeValue(forKey: pairedId)
                    } else {
                        deviceFacets[pairedId] = keptFacets
                    }
                }
            }
        }

        devices.removeAll { disabledDeviceIds.contains($0.id) || isHAExclusivelyOwnedRow($0) }
        if !devices.isEmpty { syncIndexedDevices(from: devices) }
        environmentReadings.removeAll { disabledDeviceIds.contains($0.id) }
        if !hasEnabledMiSource {
            rooms = []
            selectRoom(nil)
        } else if let selectedRoomId,
                  !rooms.contains(where: { $0.id == selectedRoomId })
                      || (!devices.contains(where: { $0.roomId == selectedRoomId }) && MiAccountScope.owner(of: selectedRoomId) == nil) {
            if MiAccountScope.owner(of: selectedRoomId) == nil,
               !devices.contains(where: { $0.roomId == selectedRoomId }) {
                rooms.removeAll { $0.id == selectedRoomId }
                selectRoom(nil)
            }
        }

        tearDownHACameras(cameraTeardownIds)

        let shutdownBefore = providerShutdownTask
        if activeDualProvider != nil || provider.haWebSocketProvider != nil || haProviderFactory != nil {
            rebuildLiveProvider()
            if activeBackends.isEmpty {
                connectionStatus = .disconnected(L10n.tr("连接已停用", "Connection turned off"))
                connectedBackends = []
                sourceStatuses = [:]
            }
        } else if let dual = provider as? DualSourceHomeProvider {
            syncHistoryConnectionScopes()
            let previousShutdown = providerShutdownTask
            providerShutdownTask = Task {
                await previousShutdown?.value
                await dual.setSourceProvider(nil, for: .homeAssistant)
            }
            if activeBackends.isEmpty {
                connectionStatus = .disconnected(L10n.tr("连接已停用", "Connection turned off"))
                connectedBackends = []
                sourceStatuses = [:]
            }
        } else {
            syncHistoryConnectionScopes()
            if activeBackends.isEmpty {
                eventTask?.cancel()
                shutdownCurrentProvider()
                connectionStatus = .disconnected(L10n.tr("连接已停用", "Connection turned off"))
                connectedBackends = []
                sourceStatuses = [:]
            }
        }
        trackHATeardownIfNeeded(before: shutdownBefore)
    }

    private func applyMiAccountDisabledRuntimeState(id: String) {
        let dual = activeDualProvider ?? (provider as? DualSourceHomeProvider)
        let revocations = dual?.markXiaomiAccountDisabled(id) ?? [:]
        if !hasEnabledMiSource {
            dual?.markBackendDisabled(.xiaomiCloud)
        }
        activeMiAccountsProvider?.markAccountDisabled(id)
        // Record any live MIoT DIDs before tearing down rows or facets so late writes stay fail-closed.
        _ = recordMiotDidAccountScopes(from: devices, facetsByDeviceId: deviceFacets)
        invalidateUndoContext()
        var disabledDeviceIds = Set(devices.filter { isMiOwnedRow($0, accountId: id) }.map(\.id))
        for (devId, indexed) in indexedDevicesById where indexed.sourceScope == id {
            if deviceBackends[devId] != .homeAssistant && !isPairedCardServedByEnabledHA(devId) {
                disabledDeviceIds.insert(devId)
            }
        }
        miAccountStatuses.removeValue(forKey: id)
        miSessionExpiresAt = enabledMiAccounts.compactMap(\.session.expiresAt).min()
        miSessionScopeIdentifier = enabledMiAccounts.first?.session.historyScopeIdentifier
        scheduleMiSessionExpiryTransition()
        if !hasEnabledMiSource {
            isShowingMiReauth = false
            localNetworkBlocks.remove(.xiaomiLAN)
        } else if !miSessionShowsExpired {
            isShowingMiReauth = false
        }
        if !miSessionBlocksControl, toastNotice?.action?.kind == .presentMiReauth {
            dismissToast()
        }
        if let home = selectedMiHomeId, MiAccountScope.isOwned(home, by: id) { selectedMiHomeId = nil }

        for removedId in disabledDeviceIds {
            releaseReadBackEcho(for: removedId)
            cancelFacetWrites(for: removedId)
            cancelDebouncedWrites(for: removedId, recomputeRow: false)
            clearOptimisticLockEntries(for: removedId)
            clearOptimisticRevisions(for: removedId)
            manualWriteSessions.removeValue(forKey: removedId)
            deviceFacets.removeValue(forKey: removedId)
            deviceTransportDiagnostics.removeValue(forKey: removedId)
            lastReportedDevices.removeValue(forKey: removedId)
            lastReportedFacets.removeValue(forKey: removedId)
        }

        // Surviving dual-source paired cards fail over to Home Assistant; cancel in-flight MIoT writes
        // and strip any Xiaomi-contributed drawer facets belonging to the disabled account.
        let retainedPairedIds = pairedDeviceIDs.subtracting(disabledDeviceIds)
        for pairedId in retainedPairedIds {
            if deviceBackends[pairedId] == .xiaomiCloud, isPairedCardServedByEnabledHA(pairedId) {
                releaseReadBackEcho(for: pairedId)
                cancelFacetWrites(for: pairedId)
                cancelDebouncedWrites(for: pairedId, recomputeRow: false)
                clearOptimisticLockEntries(for: pairedId)
                clearOptimisticRevisions(for: pairedId)
                manualWriteSessions.removeValue(forKey: pairedId)
                deviceBackends[pairedId] = .homeAssistant
            }
            if let existingFacets = deviceFacets[pairedId] {
                let keptFacets = existingFacets.filter { !shouldSuppressMiotFacet($0) }
                if keptFacets.count != existingFacets.count {
                    cancelFacetWrites(for: pairedId)
                    if keptFacets.isEmpty {
                        deviceFacets.removeValue(forKey: pairedId)
                    } else {
                        deviceFacets[pairedId] = keptFacets
                    }
                }
            }
        }

        devices.removeAll { disabledDeviceIds.contains($0.id) || isMiOwnedRow($0, accountId: id) }
        for index in devices.indices where devices[index].accountId == id && deviceBackends[devices[index].id] == .homeAssistant {
            devices[index].accountId = nil
            devices[index].accountLabel = nil
        }
        if !devices.isEmpty { syncIndexedDevices(from: devices) }
        environmentReadings.removeAll { disabledDeviceIds.contains($0.id) }
        rooms.removeAll { MiAccountScope.isOwned($0.id, by: id) }
        homes.removeAll { $0.accountId == id }
        if let roomId = selectedRoomId, MiAccountScope.isOwned(roomId, by: id) { selectRoom(nil) }

        onMiAccountDisabled?(id, disabledDeviceIds)

        if activeDualProvider != nil || provider is MiAccountsProvider {
            rebuildLiveProvider()
            if activeBackends.isEmpty {
                connectionStatus = .disconnected(L10n.tr("连接已停用", "Connection turned off"))
                connectedBackends = []
                sourceStatuses = [:]
            }
        } else if let dual = provider as? DualSourceHomeProvider {
            syncHistoryConnectionScopes()
            let shouldRemoveMiSource = !hasEnabledMiSource
            let previousShutdown = providerShutdownTask
            providerShutdownTask = Task {
                await previousShutdown?.value
                await dual.revokeXiaomiAccountsGrace(revocations)
                if shouldRemoveMiSource {
                    await dual.setSourceProvider(nil, for: .xiaomiCloud)
                }
            }
            if activeBackends.isEmpty {
                connectionStatus = .disconnected(L10n.tr("连接已停用", "Connection turned off"))
                connectedBackends = []
                sourceStatuses = [:]
            }
        } else {
            syncHistoryConnectionScopes()
            if activeBackends.isEmpty {
                connectionStatus = .disconnected(L10n.tr("连接已停用", "Connection turned off"))
                connectedBackends = []
                sourceStatuses = [:]
            }
        }
    }

    // MARK: - Host Control Write Gate

    func isConnectionEnabled(_ connection: ConnectionSourceKind) -> Bool {
        switch connection {
        case .xiaomiCloud: !explicitlyDisabledConnections.contains(.xiaomiCloud)
        case .homeAssistant: !hasPendingHARemoval && !explicitlyDisabledConnections.contains(.homeAssistant)
        }
    }

    func isSourceEnabled(connection: ConnectionSourceKind?, scope: String) -> Bool {
        guard let resolved = connection ?? ConnectionSourceKind.forScope(scope) else { return true }
        switch resolved {
        case .xiaomiCloud: return isMiAccountEnabled(scope)
        case .homeAssistant: return !hasPendingHARemoval && !explicitlyDisabledConnections.contains(.homeAssistant) && !explicitlyDisabledScopes.contains(scope)
        }
    }

    private func sourceRejection(connection: ConnectionSourceKind?, scope: String) -> ControlTargetRejectionReason? {
        let conn = connection ?? ConnectionSourceKind.forScope(scope)
        if let conn, !isConnectionEnabled(conn) { return .connectionDisabled(conn, scope: scope) }
        if !isSourceEnabled(connection: conn, scope: scope) { return .connectionScopeDisabled(conn, scope: scope) }
        return isScopeConfiguredAndAvailable(connection: conn, scope: scope) ? nil : .connectionUnavailable(conn, scope: scope)
    }

    private func deviceControlRejection(for indexed: KnownSourceRecord?) -> ControlTargetRejectionReason? {
        guard let indexed else { return .deviceNotFound }
        return sourceRejection(connection: indexed.connection, scope: indexed.sourceScope)
    }

    public func evaluateSceneControlRejection(sceneId: String) -> ControlTargetRejectionReason? {
        guard let scene = resolvedSceneReference(for: sceneId) else { return .sceneNotFound }
        return sourceRejection(connection: scene.connection, scope: scene.sourceScope)
    }

    public func capabilityControlRejectionMessage(forDeviceId deviceId: String, allowNameMatch: Bool = false) -> String? {
        if let reason = deviceControlRejection(for: resolvedIndexedDevice(for: deviceId)), reason != .deviceNotFound {
            return reason.userMessage
        }
        guard allowNameMatch else { return nil }
        let trimmed = deviceId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let matched = currentIndexedDevicesList().filter { $0.name == trimmed }
        guard matched.count == 1, let single = matched.first,
              let reason = deviceControlRejection(for: single), reason != .deviceNotFound else { return nil }
        return reason.userMessage
    }

    public func capabilitySceneControlRejectionMessage(forSceneIdOrName sceneIdOrName: String) -> String? {
        guard homeBackend != .demo else { return nil }
        let needle = sceneIdOrName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return nil }
        let normalizedNeedle = IntentValidator.normalizedSceneName(needle)
        let refs = currentSceneReferences()
        if let matched = refs.first(where: {
            $0.id.caseInsensitiveCompare(needle) == .orderedSame
                || IntentValidator.normalizedSceneName($0.name).caseInsensitiveCompare(normalizedNeedle) == .orderedSame
                || "scene.\($0.name)".caseInsensitiveCompare(needle) == .orderedSame
        }) {
            guard let reason = evaluateSceneControlRejection(sceneId: matched.id), reason != .sceneNotFound else { return nil }
            return reason.userMessage
        }
        return nil
    }

    func firstPlanCapabilityRejectionMessage(for intents: [DeviceIntent]) -> String? {
        for intent in intents {
            if intent.operation == .activateScene {
                if let msg = capabilitySceneControlRejectionMessage(forSceneIdOrName: intent.targetId) {
                    return msg
                }
            } else if let reason = capabilityWriteRejection(forDeviceId: intent.targetId) {
                return reason.userMessage
            }
        }
        return nil
    }

    /// O(1) single-device write gate for hot list loops (`allOffTargets`, `controllableDevices`).
    func capabilityWriteRejection(for device: SmartDevice) -> ControlTargetRejectionReason? {
        deviceControlRejection(for: makeIndexedDevice(from: device))
    }

    /// Fail-closed write gate for a command target, resolved from live rows as well as the persisted index.
    func capabilityWriteRejection(forDeviceId deviceId: String) -> ControlTargetRejectionReason? {
        guard let indexed = resolvedIndexedDevice(for: deviceId) else { return nil }
        return deviceControlRejection(for: indexed)
    }

    /// Fail-closed write gate for Home Assistant domain entities (`light.*`, `switch.*`, `scene.*`,
    /// `script.*`, `button.*`, etc.) when Home Assistant is disabled.
    func haCommandWriteRejection(for entityId: String) -> ControlTargetRejectionReason? {
        guard homeBackend != .demo,
              (hasHASource || explicitlyDisabledConnections.contains(.homeAssistant)),
              !isHAConnectionEnabled else {
            return nil
        }
        if MiotAddress.parse(entityId) != nil {
            return nil
        }
        guard let dot = entityId.firstIndex(of: ".") else { return nil }
        let domain = entityId[..<dot]
        guard !domain.isEmpty, domain.allSatisfy({ $0.isLetter || $0 == "_" }) else { return nil }
        return .connectionDisabled(.homeAssistant, scope: homeAssistantScopeIdentifier)
    }

    func shouldSuppressHAFacet(_ control: FacetControl) -> Bool {
        guard homeBackend != .demo,
              (hasHASource || explicitlyDisabledConnections.contains(.homeAssistant)),
              !isHAConnectionEnabled else {
            return false
        }
        switch control.target {
        case .haProperty, .haAction:
            return true
        case .property, .action:
            return false
        case nil:
            if MiotAddress.parse(control.id) != nil {
                return false
            }
            guard let dot = control.id.firstIndex(of: ".") else { return false }
            let prefix = control.id[..<dot]
            return !prefix.isEmpty && prefix.allSatisfy { $0.isLetter || $0 == "_" }
        }
    }

    /// Fail-closed write gate for any MIoT property or action entity (`miot:<did>:...` / `miot-action:<did>:...`),
    /// including drawer facets on split-channel rows and Xiaomi-contributed facets merged onto HA paired cards.
    func miotCommandWriteRejection(for entityId: String) -> ControlTargetRejectionReason? {
        guard let parsed = MiotAddress.parse(entityId) else { return nil }
        let isXiaomiManaged = !miAccounts.isEmpty
            || miSessionScopeIdentifier != nil
            || explicitlyDisabledConnections.contains(.xiaomiCloud)
        guard isXiaomiManaged else { return nil }

        if explicitlyDisabledConnections.contains(.xiaomiCloud) {
            let fallbackScope = miAccounts.first?.id ?? miSessionScopeIdentifier ?? "xiaomi"
            return .connectionDisabled(.xiaomiCloud, scope: fallbackScope)
        }

        var candidateScopes = miotDidToAccountScopes[parsed.did] ?? []
        if let scopedOwner = MiAccountScope.owner(of: parsed.did),
           isCapabilityScopeConfigured(.xiaomiCloud, scope: scopedOwner) {
            candidateScopes.insert(scopedOwner)
        }
        for dev in devices where dev.id == parsed.did || dev.id.hasPrefix("\(parsed.did).s") || dev.miotCommandDids.contains(parsed.did) {
            if let acc = dev.accountId, isCapabilityScopeConfigured(.xiaomiCloud, scope: acc) {
                candidateScopes.insert(acc)
            }
        }
        for (devId, facets) in deviceFacets where facets.contains(where: {
            $0.referencedEntityIds.contains(entityId)
                || $0.referencedEntityIds.contains { MiotAddress.parse($0)?.did == parsed.did }
        }) {
            if let dev = devices.first(where: { $0.id == devId }),
               let acc = dev.accountId, isCapabilityScopeConfigured(.xiaomiCloud, scope: acc) {
                candidateScopes.insert(acc)
            }
        }
        for (devId, indexed) in indexedDevicesById
        where (devId == parsed.did || devId.hasPrefix("\(parsed.did).s")) && indexed.connection == .xiaomiCloud {
            if isCapabilityScopeConfigured(.xiaomiCloud, scope: indexed.sourceScope) {
                candidateScopes.insert(indexed.sourceScope)
            }
        }
        candidateScopes = candidateScopes.filter { isCapabilityScopeConfigured(.xiaomiCloud, scope: $0) }

        if !hasEnabledMiSource {
            if let scope = candidateScopes.sorted().first ?? miAccounts.first?.id ?? miSessionScopeIdentifier {
                return .connectionScopeDisabled(.xiaomiCloud, scope: scope)
            }
            return .connectionDisabled(.xiaomiCloud, scope: "xiaomi")
        }

        if !candidateScopes.isEmpty {
            if candidateScopes.contains(where: { isMiAccountEnabled($0) }) {
                return nil
            }
            return .connectionScopeDisabled(.xiaomiCloud, scope: candidateScopes.sorted().first!)
        }

        // Fail-closed when `parsed.did` has no recorded owner while at least one configured Xiaomi
        // account is disabled (cannot prove the target belongs to an enabled account).
        if let firstDisabled = miAccounts.first(where: { !isMiAccountEnabled($0.id) }) {
            return .connectionScopeDisabled(.xiaomiCloud, scope: firstDisabled.id)
        }
        if miAccounts.isEmpty, let singleScope = miSessionScopeIdentifier, !isMiAccountEnabled(singleScope) {
            return .connectionScopeDisabled(.xiaomiCloud, scope: singleScope)
        }
        return nil
    }

    func shouldSuppressMiotFacet(_ control: FacetControl, snapshotEpoch: Int? = nil) -> Bool {
        let miotDids = control.referencedEntityIds.compactMap { MiotAddress.parse($0)?.did }
        guard !miotDids.isEmpty else { return false }
        let isXiaomiManaged = !miAccounts.isEmpty
            || miSessionScopeIdentifier != nil
            || explicitlyDisabledConnections.contains(.xiaomiCloud)
        guard isXiaomiManaged else { return false }
        if !hasEnabledMiSource { return true }
        for did in miotDids {
            var scopes = miotDidToAccountScopes[did] ?? []
            if let owner = MiAccountScope.owner(of: did), isCapabilityScopeConfigured(.xiaomiCloud, scope: owner) {
                scopes.insert(owner)
            }
            scopes = scopes.filter { isCapabilityScopeConfigured(.xiaomiCloud, scope: $0) }
            if !scopes.isEmpty {
                let anyActive = scopes.contains { scope in
                    if let snapshotEpoch {
                        return !shouldSuppressMiAccountInSnapshot(scope, snapshotEpoch: snapshotEpoch)
                    }
                    return isMiAccountEnabled(scope)
                }
                if !anyActive { return true }
            } else if miAccounts.contains(where: { shouldSuppressMiAccountInSnapshot($0.id, snapshotEpoch: snapshotEpoch) }) {
                return true
            }
        }
        return false
    }

    @discardableResult
    func rejectDeviceWriteIfCapabilityDisabled(deviceId: String) -> ControlTargetRejectionReason? {
        guard let indexed = resolvedIndexedDevice(for: deviceId), indexed.connection != nil,
              let reason = deviceControlRejection(for: indexed) else { return nil }
        showToast(reason.userMessage, isError: true)
        return reason
    }

    func owningDeviceIdForCommand(_ command: DeviceCommand) -> String? {
        let entityId = command.targetEntityId
        if let live = devices.first(where: { $0.referencedEntityIds.contains(entityId) }) { return live.id }
        if let facetOwner = deviceFacets.first(where: { $0.value.contains { $0.referencedEntityIds.contains(entityId) } })?.key {
            return facetOwner
        }
        if let parsed = MiotAddress.parse(entityId) {
            if let liveByDid = devices.first(where: {
                $0.id == parsed.did || $0.id.hasPrefix("\(parsed.did).s") || $0.miotCommandDids.contains(parsed.did)
            }) {
                return liveByDid.id
            }
            if indexedDevicesById[parsed.did] != nil { return parsed.did }
            let splitId = "\(parsed.did).s\(parsed.siid)"
            if indexedDevicesById[splitId] != nil { return splitId }
            if let anySplit = indexedDevicesById.keys.sorted().first(where: { $0.hasPrefix("\(parsed.did).s") }) {
                return anySplit
            }
            if let dual = activeDualProvider ?? (provider as? DualSourceHomeProvider) {
                if let canonical = dual.canonicalID(forSourceID: splitId, backend: .xiaomiCloud),
                   indexedDevicesById[canonical] != nil {
                    return canonical
                }
                if let canonical = dual.canonicalID(forSourceID: parsed.did, backend: .xiaomiCloud),
                   indexedDevicesById[canonical] != nil {
                    return canonical
                }
            }
            return parsed.did
        }
        return indexedDevicesById[entityId] != nil ? entityId : nil
    }

    // MARK: - Persisted Source Index for Disabled-Connection Write Gates

    func loadPersistedCapabilityState() {
        if let data = userDefaults.data(forKey: Self.capabilityDeviceIndexKey),
           let decoded = try? JSONDecoder().decode([String: KnownSourceRecord].self, from: data) {
            indexedDevicesById = decoded
        }
        if let data = userDefaults.data(forKey: Self.capabilitySceneIndexKey),
           let decoded = try? JSONDecoder().decode([String: KnownSourceRecord].self, from: data) {
            indexedScenesById = decoded
        }
        if let data = userDefaults.data(forKey: Self.capabilityMiotDidScopesKey),
           let decoded = try? JSONDecoder().decode([String: [String]].self, from: data) {
            miotDidToAccountScopes = decoded.mapValues(Set.init)
        }
    }

    func syncIndexedDevices(from currentDevices: [SmartDevice]) {
        guard !currentDevices.isEmpty else { return }
        var changed = false
        for device in currentDevices {
            let entry = makeIndexedDevice(from: device)
            if indexedDevicesById[device.id] != entry {
                indexedDevicesById[device.id] = entry
                changed = true
            }
        }
        if changed { persistIndexedDevices() }
        _ = recordMiotDidAccountScopes(from: currentDevices, facetsByDeviceId: deviceFacets)
    }

    func syncIndexedScenes(from currentScenes: [HomeScene]) {
        guard !currentScenes.isEmpty else { return }
        var changed = false
        for scene in currentScenes {
            let entry = makeSceneReference(from: scene)
            if indexedScenesById[scene.id] != entry {
                indexedScenesById[scene.id] = entry
                changed = true
            }
        }
        if changed { persistIndexedScenes() }
    }

    @discardableResult
    func recordMiotDidAccountScopes(
        from candidateDevices: [SmartDevice],
        facetsByDeviceId: [String: [FacetControl]]
    ) -> Bool {
        var didScopesChanged = false
        for device in candidateDevices {
            let miScope: String? = {
                if let acc = device.accountId, !acc.isEmpty, isCapabilityScopeConfigured(.xiaomiCloud, scope: acc) {
                    return acc
                }
                let (conn, scope) = inferSource(for: device)
                if conn == .xiaomiCloud, isCapabilityScopeConfigured(.xiaomiCloud, scope: scope) {
                    return scope
                }
                if let existing = indexedDevicesById[device.id],
                   existing.connection == .xiaomiCloud,
                   isCapabilityScopeConfigured(.xiaomiCloud, scope: existing.sourceScope) {
                    return existing.sourceScope
                }
                if miAccounts.count == 1, isCapabilityScopeConfigured(.xiaomiCloud, scope: miAccounts[0].id) {
                    let hasMiotFacet = (facetsByDeviceId[device.id] ?? []).contains {
                        $0.referencedEntityIds.contains { MiotAddress.parse($0) != nil }
                    }
                    if hasMiotFacet { return miAccounts[0].id }
                }
                return nil
            }()
            guard let miScope else { continue }

            var dids = Set(device.miotCommandDids)
            if let splitRange = device.id.range(of: ".s", options: .backwards),
               device.id[splitRange.upperBound...].allSatisfy(\.isNumber) {
                dids.insert(String(device.id[..<splitRange.lowerBound]))
            } else if device.accountId != nil || deviceBackends[device.id] == .xiaomiCloud,
                      !device.id.contains(".") {
                dids.insert(device.id)
            }
            for facet in facetsByDeviceId[device.id] ?? [] {
                for entityId in facet.referencedEntityIds {
                    if let parsed = MiotAddress.parse(entityId) {
                        dids.insert(parsed.did)
                    }
                }
            }
            for did in dids where !did.isEmpty {
                var set = miotDidToAccountScopes[did] ?? []
                if set.insert(miScope).inserted {
                    miotDidToAccountScopes[did] = set
                    didScopesChanged = true
                }
            }
        }
        if didScopesChanged { persistMiotDidScopes() }
        return didScopesChanged
    }

    func shouldSuppressMiAccountInSnapshot(_ accountId: String, snapshotEpoch: Int?) -> Bool {
        if revokedMiAccountScopes.contains(accountId) { return true }
        if !isMiAccountEnabled(accountId) { return true }
        if pendingRevalidationScopes.contains(accountId),
           let snapshotEpoch,
           snapshotEpoch != miAccountsConfigEpoch {
            return true
        }
        return false
    }

    func reconcileReenabledScopesAfterSnapshot(_ snapshot: SynthesizedHome) {
        guard !pendingRevalidationScopes.isEmpty else { return }
        let presentIds = Set(snapshot.devices.map(\.id))
        let presentSceneIds = Set(snapshot.scenes.map(\.id))
        var completedScopes: Set<String> = []
        for scope in pendingRevalidationScopes {
            if !isSourceEnabled(connection: nil, scope: scope) {
                completedScopes.insert(scope)
                continue
            }
            let accountReady: Bool
            if ConnectionSourceKind.forScope(scope) != .xiaomiCloud {
                let haConnected: Bool
                if let status = snapshot.sourceStatuses[.homeAssistant] ?? sourceStatuses[.homeAssistant] {
                    haConnected = status.isConnected
                } else if case .disconnected = connectionStatus {
                    haConnected = false
                } else {
                    haConnected = true
                }
                let includesHA = snapshot.sourceStatuses[.homeAssistant] == nil
                    || snapshot.activeBackends.contains(.homeAssistant)
                let matchesHAScope = snapshot.homeAssistantScope == nil || snapshot.homeAssistantScope == scope
                accountReady = snapshot.isInitialLoadComplete
                    && snapshot.closesAwayGap
                    && haConnected
                    && includesHA
                    && matchesHAScope
            } else if selectedHomeHidesScope(scope) {
                accountReady = false
            } else if activeMiAccountsProvider != nil || snapshot.miAccountsEpoch != nil {
                accountReady = snapshot.miAccountsEpoch == miAccountsConfigEpoch
                    && snapshot.freshAccountIds.contains(scope)
                    && (snapshot.accountStatuses[scope]?.isConnected ?? true)
            } else {
                accountReady = snapshot.isInitialLoadComplete && snapshot.closesAwayGap
            }
            guard accountReady else { continue }
            let beforeCount = indexedDevicesById.count
            indexedDevicesById = indexedDevicesById.filter { $0.value.sourceScope != scope || presentIds.contains($0.key) }
            if indexedDevicesById.count != beforeCount { persistIndexedDevices() }
            if ConnectionSourceKind.forScope(scope) == .homeAssistant {
                let beforeSceneCount = indexedScenesById.count
                indexedScenesById = indexedScenesById.filter { $0.value.sourceScope != scope || presentSceneIds.contains($0.key) }
                if indexedScenesById.count != beforeSceneCount { persistIndexedScenes() }
            }
            completedScopes.insert(scope)
        }
        if !completedScopes.isEmpty {
            pendingRevalidationScopes.subtract(completedScopes)
        }
    }

    private func selectedHomeHidesScope(_ scope: String) -> Bool {
        ConnectionSourceKind.forScope(scope) == .xiaomiCloud && selectedMiHomeId != nil
    }

    /// The scope still exists in the user's configuration, whether or not it is turned on.
    private func isCapabilityScopeConfigured(_ connection: ConnectionSourceKind, scope: String) -> Bool {
        switch connection {
        case .xiaomiCloud:
            return miAccounts.isEmpty ? miSessionScopeIdentifier == scope : miAccounts.contains { $0.id == scope }
        case .homeAssistant:
            return (hasHASource || explicitlyDisabledConnections.contains(.homeAssistant))
                && homeAssistantScopeIdentifier == scope
        }
    }

    private func persistIndexedDevices() {
        if let data = try? JSONEncoder().encode(indexedDevicesById) {
            userDefaults.set(data, forKey: Self.capabilityDeviceIndexKey)
        }
    }

    func persistIndexedScenes() {
        if indexedScenesById.isEmpty {
            userDefaults.removeObject(forKey: Self.capabilitySceneIndexKey)
            return
        }
        if let data = try? JSONEncoder().encode(indexedScenesById) {
            userDefaults.set(data, forKey: Self.capabilitySceneIndexKey)
        }
    }

    private func persistMiotDidScopes() {
        if miotDidToAccountScopes.isEmpty {
            userDefaults.removeObject(forKey: Self.capabilityMiotDidScopesKey)
            return
        }
        let serializable = miotDidToAccountScopes.mapValues { $0.sorted() }
        if let data = try? JSONEncoder().encode(serializable) {
            userDefaults.set(data, forKey: Self.capabilityMiotDidScopesKey)
        }
    }

    private func resolvedIndexedDevice(for deviceId: String) -> KnownSourceRecord? {
        if let live = devices.first(where: { $0.id == deviceId }) { return makeIndexedDevice(from: live) }
        return indexedDevicesById[deviceId]
    }

    func currentIndexedDevicesList() -> [KnownSourceRecord] {
        var map = indexedDevicesById
        for live in devices { map[live.id] = makeIndexedDevice(from: live) }
        return map.values.sorted { $0.id < $1.id }
    }

    private func makeIndexedDevice(from device: SmartDevice) -> KnownSourceRecord {
        let (connection, scope) = inferSource(for: device)
        return KnownSourceRecord(id: device.id, name: device.name, connection: connection, sourceScope: scope)
    }

    func inferSource(for device: SmartDevice) -> (ConnectionSourceKind?, String) {
        let haManaged = hasHASource || explicitlyDisabledConnections.contains(.homeAssistant)
        let miManaged = !miAccounts.isEmpty || hasMiSource || explicitlyDisabledConnections.contains(.xiaomiCloud)
        if homeBackend != .demo {
            // Preserve explicit user source pins across child provider teardown: when HA or Xiaomi
            // is turned off, DualSourceHomeProvider merges only the surviving child, which would
            // otherwise re-attribute a pinned paired card to the unpinned side.
            if pinnedSource(for: device.id) == .homeAssistant, haManaged, !isHAConnectionEnabled {
                return (.homeAssistant, homeAssistantScopeIdentifier)
            }
            if pinnedSource(for: device.id) == .xiaomiCloud, miManaged, !hasEnabledMiSource {
                if let accountId = device.accountId, !accountId.isEmpty,
                   isCapabilityScopeConfigured(.xiaomiCloud, scope: accountId) {
                    return (.xiaomiCloud, accountId)
                }
                if let scope = miAccounts.first?.id ?? miSessionScopeIdentifier {
                    return (.xiaomiCloud, scope)
                }
            }
        }
        switch deviceBackends[device.id] {
        case .homeAssistant where haManaged:
            if !isHAConnectionEnabled,
               let miScope = enabledMiFailoverScope(for: device.id, accountHint: device.accountId) {
                return (.xiaomiCloud, miScope)
            }
            return (.homeAssistant, homeAssistantScopeIdentifier)
        case .xiaomiCloud where miManaged:
            if let accountId = device.accountId, !accountId.isEmpty,
               isCapabilityScopeConfigured(.xiaomiCloud, scope: accountId) {
                if !isMiAccountEnabled(accountId), isPairedCardServedByEnabledHA(device.id) {
                    return (.homeAssistant, homeAssistantScopeIdentifier)
                }
                return (.xiaomiCloud, accountId)
            }
            if !hasEnabledMiSource, isPairedCardServedByEnabledHA(device.id) {
                return (.homeAssistant, homeAssistantScopeIdentifier)
            }
            if let scope = enabledMiAccounts.first?.id ?? miAccounts.first?.id ?? miSessionScopeIdentifier {
                return (.xiaomiCloud, scope)
            }
        case .demo:
            return (nil, "demo")
        default:
            break
        }
        if homeBackend == .demo { return (nil, "demo") }
        if let accountId = device.accountId, !accountId.isEmpty,
           isCapabilityScopeConfigured(.xiaomiCloud, scope: accountId) {
            if !isMiAccountEnabled(accountId), isPairedCardServedByEnabledHA(device.id) {
                return (.homeAssistant, homeAssistantScopeIdentifier)
            }
            return (.xiaomiCloud, accountId)
        }
        if haManaged && (
            homeBackend == .homeAssistant
                || activeHAProvider != nil
                || isPairedCardServedByEnabledHA(device.id)
                || indexedDevicesById[device.id]?.connection == .homeAssistant
        ) {
            return (.homeAssistant, homeAssistantScopeIdentifier)
        }
        return (nil, "local")
    }

    private func isScopeConfiguredAndAvailable(connection: ConnectionSourceKind?, scope: String) -> Bool {
        switch connection ?? ConnectionSourceKind.forScope(scope) {
        case .xiaomiCloud:
            return !miAccounts.isEmpty ? miAccounts.contains { $0.id == scope } : (miSessionScopeIdentifier == scope)
        case .homeAssistant:
            return (hasHASource || explicitlyDisabledConnections.contains(.homeAssistant))
                && homeAssistantScopeIdentifier == scope
        case nil:
            return true
        }
    }

    private func makeSceneReference(from scene: HomeScene) -> KnownSourceRecord {
        if let scope = MiCloudScene.accountID(for: scene.entityId) {
            return KnownSourceRecord(id: scene.id, name: scene.name, connection: .xiaomiCloud, sourceScope: scope)
        }
        let haManaged = hasHASource || explicitlyDisabledConnections.contains(.homeAssistant)
        let conn: ConnectionSourceKind? = (homeBackend != .demo && haManaged) ? .homeAssistant : nil
        let scope = (homeBackend != .demo && haManaged)
            ? homeAssistantScopeIdentifier
            : (homeBackend == .demo ? "demo" : "local")
        return KnownSourceRecord(id: scene.id, name: scene.name, connection: conn, sourceScope: scope)
    }

    private func resolvedSceneReference(for sceneId: String) -> KnownSourceRecord? {
        if let live = scenes.first(where: { $0.id == sceneId }) { return makeSceneReference(from: live) }
        return indexedScenesById[sceneId]
    }

    private func currentSceneReferences() -> [KnownSourceRecord] {
        var map = indexedScenesById
        for scene in scenes { map[scene.id] = makeSceneReference(from: scene) }
        return map.values.sorted { $0.id < $1.id }
    }
}
