import Foundation

/// `HomeProvider` over several Xiaomi accounts: one `MiCloudProvider` per account, merged into one
/// panel listing whose devices and homes carry the account they came from.
public actor MiAccountsProvider: HomeProvider {
    public static let capabilities = MiCloudProvider.capabilities

    private enum ScopedSelection: Equatable, Sendable {
        case allHomes
        case home(String)

        var rawValue: String? {
            switch self {
            case .allHomes: return nil
            case .home(let id): return id
            }
        }
    }

    private final class AccountScopeBox: @unchecked Sendable {
        private let lock = NSLock()
        private var firstId: String?
        private var knownIds: Set<String>
        private var lastResolved: [String: ScopedSelection] = [:]

        init(accounts: [MiAccount]) {
            self.firstId = accounts.first?.id
            self.knownIds = Set(accounts.map(\.id))
        }

        func update(accounts: [MiAccount], removing removedIds: Set<String> = []) {
            lock.withLock {
                firstId = accounts.first?.id
                let nextIds = Set(accounts.map(\.id))
                knownIds = nextIds
                lastResolved = lastResolved.filter { nextIds.contains($0.key) && !removedIds.contains($0.key) }
            }
        }

        func resolve(for accountId: String, rawSelection: String?) -> String? {
            lock.withLock {
                let resolved = Self.compute(
                    rawSelection: rawSelection,
                    accountId: accountId,
                    firstId: firstId,
                    knownIds: knownIds
                )
                lastResolved[accountId] = resolved
                return resolved.rawValue
            }
        }

        func hasSelectionChanged(for accountId: String, rawSelection: String?) -> Bool {
            lock.withLock {
                guard let previous = lastResolved[accountId] else { return false }
                let current = Self.compute(
                    rawSelection: rawSelection,
                    accountId: accountId,
                    firstId: firstId,
                    knownIds: knownIds
                )
                return previous != current
            }
        }

        private static func compute(
            rawSelection: String?,
            accountId: String,
            firstId: String?,
            knownIds: Set<String>
        ) -> ScopedSelection {
            guard let selection = rawSelection, !selection.isEmpty else { return .allHomes }
            guard let ownerId = MiAccountScope.owner(of: selection) else {
                if firstId == accountId { return .home(selection) }
                return knownIds.count > 1 ? .home(MiCloudProvider.otherAccountHomeSentinel) : .allHomes
            }
            guard ownerId == accountId else {
                return knownIds.contains(ownerId) ? .home(MiCloudProvider.otherAccountHomeSentinel) : .allHomes
            }
            let raw = MiAccountScope.localId(of: selection)
            return raw.isEmpty ? .allHomes : .home(raw)
        }
    }

    private final class DisabledAccountsGate: @unchecked Sendable {
        private let lock = NSLock()
        private var disabled: Set<String> = []
        private var revocationEpochs: [String: UInt64] = [:]

        func markDisabled(_ accountId: String) {
            lock.withLock {
                _ = disabled.insert(accountId)
                revocationEpochs[accountId, default: 0] &+= 1
            }
        }

        func markDisabled(_ accountIds: Set<String>) {
            lock.withLock {
                for accountId in accountIds {
                    _ = disabled.insert(accountId)
                    revocationEpochs[accountId, default: 0] &+= 1
                }
            }
        }

        func markEnabled(_ accountId: String) {
            lock.withLock { _ = disabled.remove(accountId) }
        }

        func state(for accountId: String) -> (isDisabled: Bool, revocationEpoch: UInt64) {
            lock.withLock {
                (disabled.contains(accountId), revocationEpochs[accountId, default: 0])
            }
        }
    }

    private var accounts: [MiAccount]
    private let scopeBox: AccountScopeBox
    private let disabledAccountsGate = DisabledAccountsGate()
    private let apiFactory: MiCloudProvider.APIFactory
    private let specSource: any MiotSpecSource
    private let localClientFactory: @Sendable () -> LocalMiIOClient?
    private let topologyCache: MiTopologyCache?
    private let pollInterval: Duration
    private let closedPollInterval: Duration
    private let deviceRefreshEveryPolls: Int
    private let followUpDelay: Duration
    private let selectedHomeLoader: @Sendable () -> String?
    private let clearSelectedHome: @Sendable () -> Void

    private let eventStreamTokens = EventStreamTokenGenerator()
    private var activeEventStreamToken: UInt64 = 0
    private var continuation: AsyncStream<HomeProviderEvent>.Continuation?
    private var children: [(account: MiAccount, provider: MiCloudProvider)] = []
    private var forwardTasks: [String: Task<Void, Never>] = [:]
    private var snapshots: [String: SynthesizedHome] = [:]
    private struct AccountLayout {
        var home: SynthesizedHome
        let winners: [String: String]
        let positions: [String: Int]
        let readings: [String: Int]
    }
    private var layout: AccountLayout?
    private var cachedHomesByAccount: [String: [HomeOption]] = [:]
    private var statuses: [String: ConnectionStatus] = [:]
    private var disconnectedStatuses: [String: ConnectionStatus] = [:]
    /// Accounts that delivered a post-poll snapshot (`closesAwayGap == true`) in the current wake cycle.
    private var freshAccounts: Set<String> = []
    private var expiredAccounts: Set<String> = []
    /// did → owning accounts in account order; a did shared by two accounts keeps its first owner first.
    private var deviceOwners: [String: [String]] = [:]
    private var localNetworkBlocksByAccount: [String: Set<LocalNetworkBlockedFeature>] = [:]
    private var lastLocalNetworkBlocks: Set<LocalNetworkBlockedFeature> = []
    private var lastStatus: ConnectionStatus?
    private var pollingContext = PollingContext()
    private var configEpoch: Int = 0
    private var homeGeneration: UInt64
    private var isShutDown = false

    func setConfigEpoch(_ epoch: Int) {
        configEpoch = epoch
    }

    var isShutDownForTesting: Bool { isShutDown }

    func childProviderIdentityForTesting(accountId: String) -> ObjectIdentifier? {
        childProvider(for: accountId).map(ObjectIdentifier.init)
    }

    /// Whether the account is parked as ended: no child polls it until a new scan replaces the session.
    func isExpiredAccountForTesting(_ accountId: String) -> Bool {
        expiredAccounts.contains(accountId)
    }

    public init(
        accounts: [MiAccount],
        apiFactory: @escaping MiCloudProvider.APIFactory = { MiCloudClient(session: $0) },
        specSource: any MiotSpecSource = MiotSpecStore(),
        localClientFactory: @escaping @Sendable () -> LocalMiIOClient? = { LocalMiIOClient() },
        topologyCache: MiTopologyCache? = nil,
        pollInterval: Duration = PollingPolicy.panelOpenInterval,
        closedPollInterval: Duration = PollingPolicy.panelClosedInterval,
        deviceRefreshEveryPolls: Int = 20,
        followUpDelay: Duration = .milliseconds(800),
        selectedHomeLoader: @escaping @Sendable () -> String? = {
            UserDefaults.standard.string(forKey: MiCloudProvider.selectedHomeKey)
        },
        clearSelectedHome: @escaping @Sendable () -> Void = {
            UserDefaults.standard.removeObject(forKey: MiCloudProvider.selectedHomeKey)
        },
        initialHomeGeneration: UInt64 = 0
    ) {
        self.accounts = accounts
        self.scopeBox = AccountScopeBox(accounts: accounts)
        self.apiFactory = apiFactory
        self.specSource = specSource
        self.localClientFactory = localClientFactory
        self.topologyCache = topologyCache
        self.pollInterval = pollInterval
        self.closedPollInterval = closedPollInterval
        self.deviceRefreshEveryPolls = deviceRefreshEveryPolls
        self.followUpDelay = followUpDelay
        self.selectedHomeLoader = selectedHomeLoader
        self.clearSelectedHome = clearSelectedHome
        self.homeGeneration = initialHomeGeneration
    }

    public nonisolated func events() -> AsyncStream<HomeProviderEvent> {
        let token = eventStreamTokens.next()
        return AsyncStream { continuation in
            Task { await self.attach(continuation, token: token) }
        }
    }

    nonisolated func makeDeferredEventStreamForTesting() -> (
        stream: AsyncStream<HomeProviderEvent>,
        attach: @Sendable () async -> Void
    ) {
        let token = eventStreamTokens.next()
        let (stream, continuation) = AsyncStream<HomeProviderEvent>.makeStream()
        return (stream, { await self.attach(continuation, token: token) })
    }

    private func attach(_ cont: AsyncStream<HomeProviderEvent>.Continuation, token: UInt64) async {
        guard !isShutDown, token > activeEventStreamToken else {
            cont.finish()
            return
        }
        let hadStartedChildren = !children.isEmpty
        activeEventStreamToken = token
        let previous = continuation
        continuation = cont
        previous?.finish()
        if hadStartedChildren {
            replayStateToCurrentContinuation()
        }
        await start()
    }

    private func replayStateToCurrentContinuation() {
        if !lastLocalNetworkBlocks.isEmpty {
            continuation?.yield(.localNetworkPermissionChanged(lastLocalNetworkBlocks))
        }
        if !statuses.isEmpty || lastStatus != nil {
            publishStatus(force: true)
        }
        if !snapshots.isEmpty {
            publishSnapshot()
        }
    }

    public func start() async {
        guard !isShutDown else { return }
        guard !accounts.isEmpty else {
            let disconnected = ConnectionStatus.disconnected(MiCloudError.notLoggedIn.localizedDescription)
            lastStatus = disconnected
            continuation?.yield(.statusChanged(disconnected))
            return
        }
        for account in accounts where account.session.expiryState(at: Date()) == .expired {
            resetSelection(ownedBy: account.id)
        }
        if children.isEmpty { startChildren() }
        await applyPollingContext()
    }

    private func startChildren() {
        guard !isShutDown else { return }
        for account in accounts {
            _ = startChild(for: account)
        }
    }

    @discardableResult
    private func startChild(for account: MiAccount) -> MiCloudProvider {
        if account.session.expiryState(at: Date()) == .expired {
            let expiredStatus = ConnectionStatus.disconnected(MiCloudError.sessionExpired.localizedDescription)
            expiredAccounts.insert(account.id)
            disconnectedStatuses[account.id] = expiredStatus
            statuses[account.id] = expiredStatus
        }
        let provider = MiCloudProvider(
            account: account,
            apiFactory: apiFactory,
            specSource: specSource,
            localClient: localClientFactory(),
            topologyCache: topologyCache,
            pollInterval: pollInterval,
            closedPollInterval: closedPollInterval,
            deviceRefreshEveryPolls: deviceRefreshEveryPolls,
            followUpDelay: followUpDelay,
            selectedHomeLoader: scopedSelection(for: account),
            initialHomeGeneration: homeGeneration
        )
        children.append((account: account, provider: provider))
        let stream = provider.events()
        forwardTasks[account.id] = Task { [weak self] in
            for await event in stream {
                guard !Task.isCancelled else { break }
                await self?.handle(event, from: account.id)
            }
        }
        return provider
    }

    public func updateAccounts(_ nextAccounts: [MiAccount], configEpoch: Int? = nil) async {
        guard !isShutDown else { return }
        let epochChanged = configEpoch != nil && configEpoch != self.configEpoch
        if let configEpoch { self.configEpoch = configEpoch }
        let now = Date()
        let nextById = Dictionary(uniqueKeysWithValues: nextAccounts.map { ($0.id, $0) })
        let hasNewlyExpiredChild = children.contains { entry in
            !expiredAccounts.contains(entry.account.id)
                && nextById[entry.account.id]?.session.expiryState(at: now) == .expired
        }
        let unchanged = !hasNewlyExpiredChild
            && accounts.count == nextAccounts.count
            && zip(accounts, nextAccounts).allSatisfy { $0.id == $1.id && $0.session == $1.session }
        if unchanged {
            if epochChanged, continuation != nil, !snapshots.isEmpty { publishSnapshot() }
            return
        }
        for account in accounts where nextById[account.id] == nil {
            resetSelection(ownedBy: account.id)
        }
        var keptChildren: [(account: MiAccount, provider: MiCloudProvider)] = []
        var removedProviders: [MiCloudProvider] = []
        var removedChildIds = Set<String>()
        for entry in children {
            let newlyExpired = !expiredAccounts.contains(entry.account.id)
                && nextById[entry.account.id]?.session.expiryState(at: now) == .expired
            if let nextAccount = nextById[entry.account.id],
               nextAccount.session == entry.account.session,
               !newlyExpired {
                keptChildren.append((account: nextAccount, provider: entry.provider))
            } else {
                forwardTasks.removeValue(forKey: entry.account.id)?.cancel()
                snapshots.removeValue(forKey: entry.account.id)
                cachedHomesByAccount.removeValue(forKey: entry.account.id)
                statuses.removeValue(forKey: entry.account.id)
                disconnectedStatuses.removeValue(forKey: entry.account.id)
                localNetworkBlocksByAccount.removeValue(forKey: entry.account.id)
                freshAccounts.remove(entry.account.id)
                expiredAccounts.remove(entry.account.id)
                removedChildIds.insert(entry.account.id)
                removedProviders.append(entry.provider)
            }
        }
        layout = nil
        accounts = nextAccounts
        scopeBox.update(accounts: nextAccounts, removing: removedChildIds)
        children = keptChildren
        for account in accounts where account.session.expiryState(at: now) == .expired {
            resetSelection(ownedBy: account.id)
        }
        let rawSelection = selectedHomeLoader()
        var retainedIdsToRefresh = Set<String>()
        for entry in keptChildren where !expiredAccounts.contains(entry.account.id) {
            if scopeBox.hasSelectionChanged(for: entry.account.id, rawSelection: rawSelection) {
                snapshots.removeValue(forKey: entry.account.id)
                freshAccounts.remove(entry.account.id)
                retainedIdsToRefresh.insert(entry.account.id)
            }
        }
        for provider in removedProviders { await provider.shutdown() }
        guard continuation != nil, !isShutDown else { return }
        if accounts.isEmpty {
            rebuildDeviceOwners()
            localNetworkBlocksByAccount.removeAll()
            publishLocalNetworkPermission()
            let disconnected = ConnectionStatus.disconnected(MiCloudError.notLoggedIn.localizedDescription)
            if lastStatus != disconnected {
                lastStatus = disconnected
                continuation?.yield(.statusChanged(disconnected))
            }
            var empty = SynthesizedHome(rooms: [], devices: [], environmentReadings: [], scenes: [])
            empty.isInitialLoadComplete = true
            empty.miAccountsEpoch = self.configEpoch
            continuation?.yield(.snapshotUpdated(empty))
            return
        }
        var newlyStarted: [MiCloudProvider] = []
        for account in accounts where !children.contains(where: { $0.account.id == account.id }) {
            newlyStarted.append(startChild(for: account))
        }
        let childrenById = Dictionary(uniqueKeysWithValues: children.map { ($0.account.id, $0) })
        children = accounts.compactMap { childrenById[$0.id] }
        for provider in newlyStarted { await provider.setPollingContext(pollingContext) }
        guard !isShutDown else { return }
        rebuildDeviceOwners()
        publishLocalNetworkPermission()
        publishStatus()
        if !snapshots.isEmpty {
            publishSnapshot()
        }
        let providersToRefresh = children
            .filter { retainedIdsToRefresh.contains($0.account.id) }
            .map(\.provider)
        await broadcast(to: providersToRefresh) { await $0.refreshNow() }
    }

    /// The child provider only understands raw home ids, while the app stores `"<accountID>/<homeID>"`.
    /// A bare id from before multi-account belongs to the first account. When another signed-in account's
    /// home is selected, this child hides its devices/rooms while still reporting its home options.
    private func scopedSelection(for account: MiAccount) -> @Sendable () -> String? {
        let loader = selectedHomeLoader
        let accountId = account.id
        let scopeBox = self.scopeBox
        return {
            scopeBox.resolve(for: accountId, rawSelection: loader())
        }
    }

    @discardableResult
    private func resetSelection(ownedBy accountId: String) -> Bool {
        guard let selection = selectedHomeLoader(),
              MiAccountScope.isOwned(selection, by: accountId)
                || (MiAccountScope.owner(of: selection) == nil && accounts.first?.id == accountId) else { return false }
        clearSelectedHome()
        return true
    }

    public func shutdown() async {
        guard !isShutDown else { return }
        isShutDown = true
        for task in forwardTasks.values { task.cancel() }
        forwardTasks.removeAll()
        let currentChildren = children
        children = []
        for child in currentChildren { await child.provider.shutdown() }
        continuation?.finish()
        continuation = nil
    }

    private func broadcast(
        to providers: [MiCloudProvider],
        _ work: @escaping @Sendable (MiCloudProvider) async -> Void
    ) async {
        guard !providers.isEmpty else { return }
        await withTaskGroup(of: Void.self) { group in
            for provider in providers {
                group.addTask { await work(provider) }
            }
        }
    }

    public func switchMiHome(generation: UInt64) async {
        guard !isShutDown, generation >= homeGeneration else { return }
        layout = nil
        homeGeneration = generation
        for (accountId, snap) in snapshots where (snap.miHomeGeneration ?? 0) < generation {
            snapshots.removeValue(forKey: accountId)
            freshAccounts.remove(accountId)
        }
        rebuildDeviceOwners()
        await broadcast(to: children.map(\.provider)) { await $0.switchMiHome(generation: generation) }
    }

    public func refreshNow() async {
        guard !isShutDown else { return }
        await broadcast(to: children.map(\.provider)) { await $0.refreshNow() }
    }

    public func retryLAN(deviceId: String?) async {
        guard !isShutDown else { return }
        guard let deviceId else {
            await broadcast(to: children.map(\.provider)) { await $0.retryLAN(deviceId: nil) }
            return
        }
        if let scopedOwner = MiAccountScope.owner(of: deviceId),
           let child = childProvider(for: scopedOwner) {
            let localDid = MiAccountScope.localId(of: deviceId)
            await child.retryLAN(deviceId: localDid.isEmpty ? nil : localDid)
            return
        }
        let matchedProviders = preferredOwners(for: deviceId).compactMap { childProvider(for: $0) }
        let targets = matchedProviders.isEmpty ? children.map(\.provider) : matchedProviders
        await broadcast(to: targets) { await $0.retryLAN(deviceId: deviceId) }
    }

    public func setPollingContext(_ context: PollingContext) async {
        guard !isShutDown else { return }
        if context.systemActive && !pollingContext.systemActive {
            freshAccounts.removeAll()
        }
        pollingContext = context
        await applyPollingContext()
    }

    private func applyPollingContext() async {
        guard !isShutDown else { return }
        let context = pollingContext
        await broadcast(to: children.map(\.provider)) { await $0.setPollingContext(context) }
    }

    // MARK: Merging Child Events

    private func handle(_ event: HomeProviderEvent, from accountId: String) async {
        guard !isShutDown, accounts.contains(where: { $0.id == accountId }) else { return }
        switch event {
        case .statusChanged(let status):
            if expiredAccounts.contains(accountId) {
                guard case .disconnected = status else { break }
            }
            let previousStatus = statuses[accountId]
            let previousDisconnected = disconnectedStatuses[accountId]
            statuses[accountId] = status
            switch status {
            case .connected:
                disconnectedStatuses.removeValue(forKey: accountId)
            case .disconnected:
                disconnectedStatuses[accountId] = status
            case .connecting:
                break
            }
            publishStatus()
            if !snapshots.isEmpty,
               (previousStatus != statuses[accountId] || previousDisconnected != disconnectedStatuses[accountId]) {
                publishSnapshot()
            }
        case .sessionExpired(let session):
            let expiredStatus = ConnectionStatus.disconnected(MiCloudError.sessionExpired.localizedDescription)
            expiredAccounts.insert(accountId)
            disconnectedStatuses[accountId] = expiredStatus
            statuses[accountId] = expiredStatus
            publishLocalNetworkPermission()
            if !snapshots.isEmpty {
                publishSnapshot()
            }
            publishStatus()
            continuation?.yield(.sessionExpired(session))
            if resetSelection(ownedBy: accountId) {
                await refreshNow()
            }
        case .sourceStatusesChanged:
            break
        case .localNetworkPermissionChanged(let blocked):
            localNetworkBlocksByAccount[accountId] = blocked
            publishLocalNetworkPermission()
            if !snapshots.isEmpty {
                publishSnapshot()
            }
        case .doorbellRang(let ring):
            continuation?.yield(.doorbellRang(ring))
        case .snapshotUpdated(let home):
            if let snapGen = home.miHomeGeneration, snapGen < homeGeneration {
                return
            }
            let previous = snapshots[accountId]
            let wasLive = !isDisconnected(accountId)
            snapshots[accountId] = home
            if !home.homes.isEmpty || cachedHomesByAccount[accountId] == nil {
                cachedHomesByAccount[accountId] = home.homes
            }
            localNetworkBlocksByAccount[accountId] = home.localNetworkBlockedFeatures
            publishLocalNetworkPermission()
            if !expiredAccounts.contains(accountId), !home.devices.isEmpty {
                if home.closesAwayGap {
                    disconnectedStatuses.removeValue(forKey: accountId)
                    if case .connecting? = statuses[accountId] {
                        statuses[accountId] = .connected
                    }
                } else if disconnectedStatuses[accountId] == nil, case .connecting? = statuses[accountId] {
                    statuses[accountId] = .connected
                }
            }
            // An expired or disconnected account still emits a gap-closing snapshot, but its empty
            // device list proves nothing: treating it as fresh lets a re-enable move its paused timers
            // into "missed" and clear paused rules as if their targets were gone (H3).
            let accountIsLive = !expiredAccounts.contains(accountId) && !isDisconnected(accountId)
            if home.closesAwayGap, accountIsLive {
                freshAccounts.insert(accountId)
            } else {
                freshAccounts.remove(accountId)
            }
            if wasLive, accountIsLive, let previous, layout != nil,
               let changes = home.revision.changes(since: previous.revision),
               changes.devices.allSatisfy({ home.devices[$0].isOnline == previous.devices[$0].isOnline }) {
                refill(accountId: accountId, home: home, changes: changes)
            } else {
                rebuildDeviceOwners()
                publishSnapshot()
            }
        }
    }

    /// Connected wins so one expired account cannot hide a working one.
    private func publishStatus(force: Bool = false) {
        var connected = false
        var seenConnecting = false
        var firstDisconnected: ConnectionStatus?
        for account in accounts {
            guard let status = statuses[account.id] else { continue }
            switch status {
            case .connected: connected = true
            case .connecting: seenConnecting = true
            case .disconnected: if firstDisconnected == nil { firstDisconnected = status }
            }
        }
        let aggregate: ConnectionStatus = connected
            ? .connected
            : (seenConnecting ? .connecting : (firstDisconnected ?? .connecting))
        guard force || aggregate != lastStatus else { return }
        lastStatus = aggregate
        continuation?.yield(.statusChanged(aggregate))
    }

    private func publishLocalNetworkPermission() {
        let unioned = accounts.filter { !expiredAccounts.contains($0.id) }.reduce(into: Set<LocalNetworkBlockedFeature>()) {
            if let f = localNetworkBlocksByAccount[$1.id] { $0.formUnion(f) }
        }
        guard unioned != lastLocalNetworkBlocks else { return }
        lastLocalNetworkBlocks = unioned
        continuation?.yield(.localNetworkPermissionChanged(unioned))
    }

    private func rebuildDeviceOwners() {
        var owners: [String: [String]] = [:]
        for account in accounts {
            guard let home = snapshots[account.id] else { continue }
            for device in home.devices {
                for key in [device.id] + device.miotCommandDids {
                    if owners[key]?.contains(account.id) == true { continue }
                    owners[key, default: []].append(account.id)
                }
            }
        }
        deviceOwners = owners
    }

    private func isDisconnected(_ accountId: String) -> Bool {
        if expiredAccounts.contains(accountId) { return true }
        if disconnectedStatuses[accountId] != nil { return true }
        if case .disconnected? = statuses[accountId] { return true }
        return false
    }

    private func isDisconnectedWithNoDevices(_ accountId: String) -> Bool {
        guard isDisconnected(accountId),
              let home = snapshots[accountId],
              home.devices.isEmpty else {
            return false
        }
        return true
    }

    private static func deviceFreshnessRank(
        _ device: SmartDevice,
        accountDisconnected: Bool,
        accountExpired: Bool = false
    ) -> Int {
        if accountExpired { return 4 }
        if accountDisconnected { return 3 }
        if device.telemetryStale { return 2 }
        return device.isOnline ? 0 : 1
    }

    private func ownerFreshnessRank(accountId: String, key: String) -> Int {
        if expiredAccounts.contains(accountId) { return 4 }
        let accountDisconnected = isDisconnected(accountId)
        guard !accountDisconnected, let home = snapshots[accountId] else {
            return 3
        }
        var bestRank = 2
        for device in home.devices where device.id == key || device.miotCommandDids.contains(key) {
            let rank = Self.deviceFreshnessRank(device, accountDisconnected: false)
            if rank < bestRank {
                bestRank = rank
            }
        }
        return bestRank
    }

    /// The child's revision guarantees stable topology, command addresses and reading positions.
    /// An online transition can change which account wins a shared device and takes the full path.
    private func refill(accountId: String, home: SynthesizedHome, changes: SnapshotRevision.Changes) {
        guard var current = layout else { return }
        var merged = current.home
        var delta = SnapshotRevision.Changes()
        if accounts.count == 1 {
            merged.devices = home.devices
            merged.environmentReadings = home.environmentReadings
            merged.deviceFacets = home.deviceFacets
            merged.devicePollCapturedEpochs = home.devicePollCapturedEpochs
            merged.facetPollCapturedEpochs = home.facetPollCapturedEpochs
            merged.deviceTransportDiagnostics = home.deviceTransportDiagnostics
            delta = changes
        } else {
            for i in changes.devices {
                let device = home.devices[i]
                guard current.winners[device.id] == accountId, let position = current.positions[device.id] else { continue }
                merged.devices[position] = device
                delta.devices.append(position)
                if let j = current.readings[device.id], let reading = device.environmentReading {
                    merged.environmentReadings[j] = reading
                }
            }
            for i in changes.captures {
                let id = home.devices[i].id
                guard current.winners[id] == accountId, let position = current.positions[id] else { continue }
                merged.devicePollCapturedEpochs[id] = home.devicePollCapturedEpochs[id]
                merged.facetPollCapturedEpochs[id] = home.facetPollCapturedEpochs[id]
                if merged.deviceFacets[id] != home.deviceFacets[id] { merged.deviceFacets[id] = home.deviceFacets[id] }
                if merged.deviceTransportDiagnostics[id] != home.deviceTransportDiagnostics[id] {
                    merged.deviceTransportDiagnostics[id] = home.deviceTransportDiagnostics[id]
                }
                delta.captures.append(position)
            }
        }
        merged.revision = SnapshotRevision(after: current.home.revision, changes: delta)
        merged.freshAccountIds = freshAccounts
        merged.miAccountsEpoch = configEpoch
        merged.accountStatuses[accountId] = statuses[accountId]
        merged.localNetworkBlockedFeatures = lastLocalNetworkBlocks
        merged.closesAwayGap = snapshots.values.allSatisfy(\.closesAwayGap) && allFreshAfterWake
        current.home = merged
        layout = current
        continuation?.yield(.snapshotUpdated(merged))
    }

    private var allFreshAfterWake: Bool {
        accounts.allSatisfy { freshAccounts.contains($0.id) || isDisconnectedWithNoDevices($0.id) }
    }

    private func publishSnapshot() {
        layout = nil
        let orderedAccounts = accounts.filter { !isDisconnected($0.id) }
            + accounts.filter { isDisconnected($0.id) && !expiredAccounts.contains($0.id) }
            + accounts.filter { expiredAccounts.contains($0.id) }
        let reported = orderedAccounts.compactMap { account -> (account: MiAccount, home: SynthesizedHome)? in
            guard let home = snapshots[account.id] else { return nil }
            return (account, home)
        }
        guard !reported.isEmpty else { return }
        var rooms: [RoomArea] = []
        var devices: [SmartDevice] = []
        var readings: [EnvironmentReading] = []
        var scenes: [HomeScene] = []
        var homes: [HomeOption] = []
        var roomIds = Set<String>()
        var deviceIds = Set<String>()
        var deviceIndexById: [String: Int] = [:]
        var bestRankByDeviceId: [String: Int] = [:]
        var winningAccountByDeviceId: [String: String] = [:]
        var deviceAccountIDs: [String: [String]] = [:]
        var readingIds = Set<String>()
        var sceneIds = Set<String>()
        var homeIds = Set<String>()
        var identities: [String: DeviceSourceIdentity] = [:]
        var lightGroupOwners: [String: String] = [:]
        var facetsByDevice: [String: [FacetControl]] = [:]
        var deviceCaptures: [String: ContinuousClock.Instant] = [:]
        var facetCaptures: [String: ContinuousClock.Instant] = [:]
        var transportDiagnosticsByDevice: [String: DeviceTransportDiagnostics] = [:]
        var closesAwayGap = true
        for (account, home) in reported {
            let accountExpired = expiredAccounts.contains(account.id)
            let accountDisconnected = accountExpired || isDisconnected(account.id)
            closesAwayGap = closesAwayGap && home.closesAwayGap
            for rawDevice in home.devices {
                if deviceAccountIDs[rawDevice.id]?.contains(account.id) != true {
                    deviceAccountIDs[rawDevice.id, default: []].append(account.id)
                }
                var device = rawDevice
                if device.accountId == nil || device.accountId?.isEmpty == true {
                    device.accountId = account.id
                }
                if device.accountLabel == nil {
                    device.accountLabel = account.maskedUserId
                }
                if accountDisconnected {
                    device.isOnline = false
                    device.telemetryStale = true
                }
                let rank = Self.deviceFreshnessRank(
                    device,
                    accountDisconnected: accountDisconnected,
                    accountExpired: accountExpired
                )
                let existingIndex = deviceIndexById[device.id]
                let shouldWrite: Bool
                if let existingIndex, let existingRank = bestRankByDeviceId[device.id] {
                    shouldWrite = rank < existingRank
                    if shouldWrite { devices[existingIndex] = device }
                } else {
                    deviceIndexById[device.id] = devices.count
                    deviceIds.insert(device.id)
                    devices.append(device)
                    shouldWrite = true
                }
                if shouldWrite {
                    bestRankByDeviceId[device.id] = rank
                    winningAccountByDeviceId[device.id] = account.id
                    deviceCaptures[device.id] = home.devicePollCapturedEpochs[device.id]
                    facetCaptures[device.id] = home.facetPollCapturedEpochs[device.id]
                    identities[device.id] = home.deviceIdentities[device.id]
                    facetsByDevice[device.id] = home.deviceFacets[device.id]
                    transportDiagnosticsByDevice[device.id] = home.deviceTransportDiagnostics[device.id]
                }
            }
        }
        for (account, home) in reported {
            let accountDisconnected = isDisconnected(account.id)
            for (id, identity) in home.deviceIdentities where identities[id] == nil {
                identities[id] = identity
            }
            for (memberDid, groupDid) in home.lightGroupOwners {
                if winningAccountByDeviceId[memberDid] == account.id || lightGroupOwners[memberDid] == nil {
                    lightGroupOwners[memberDid] = groupDid
                }
            }
            if !accountDisconnected {
                for reading in home.environmentReadings {
                    if let winningAccount = winningAccountByDeviceId[reading.id], winningAccount != account.id {
                        continue
                    }
                    if readingIds.insert(reading.id).inserted {
                        readings.append(reading)
                    }
                }
            }
            for scene in home.scenes where sceneIds.insert(scene.id).inserted { scenes.append(scene) }
        }
        for account in accounts {
            if let home = snapshots[account.id] {
                for room in home.rooms where roomIds.insert(room.id).inserted { rooms.append(room) }
            }
            let accountHomes = snapshots[account.id]?.homes ?? cachedHomesByAccount[account.id] ?? []
            for option in accountHomes where homeIds.insert(option.id).inserted { homes.append(option) }
        }
        var merged = SynthesizedHome(rooms: rooms, devices: devices, environmentReadings: readings, scenes: scenes)
        merged.homes = homes
        merged.miHomeGeneration = homeGeneration
        var effectiveStatuses = statuses
        for (id, disconnectedStatus) in disconnectedStatuses {
            effectiveStatuses[id] = disconnectedStatus
        }
        for id in expiredAccounts where effectiveStatuses[id] == nil {
            effectiveStatuses[id] = .disconnected(MiCloudError.sessionExpired.localizedDescription)
        }
        merged.accountStatuses = effectiveStatuses
        merged.expiredAccountIDs = expiredAccounts
        merged.deviceAccountIDs = deviceAccountIDs
        merged.freshAccountIds = freshAccounts
        merged.miAccountsEpoch = configEpoch
        merged.deviceIdentities = identities
        var visibleDids = Set<String>()
        for (account, home) in reported where !expiredAccounts.contains(account.id) {
            for device in home.devices {
                let normalizedId = device.id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !normalizedId.isEmpty { visibleDids.insert(normalizedId) }
                for cmdDid in device.miotCommandDids {
                    let normalizedCmd = cmdDid.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if !normalizedCmd.isEmpty { visibleDids.insert(normalizedCmd) }
                }
                if let identity = home.deviceIdentities[device.id] {
                    visibleDids.formUnion(identity.dids)
                }
            }
        }
        var outOfScopeIdentities: [DeviceSourceIdentity] = []
        var seenWitnessDids = Set<String>()
        for (account, home) in reported where !expiredAccounts.contains(account.id) {
            for witness in home.outOfScopeIdentities {
                if !witness.dids.isEmpty {
                    guard witness.dids.allSatisfy({ !visibleDids.contains($0) }) else { continue }
                    guard witness.dids.allSatisfy({ !seenWitnessDids.contains($0) }) else { continue }
                    seenWitnessDids.formUnion(witness.dids)
                }
                outOfScopeIdentities.append(witness)
            }
        }
        merged.outOfScopeIdentities = outOfScopeIdentities
        merged.deviceFacets = facetsByDevice
        merged.devicePollCapturedEpochs = deviceCaptures
        merged.facetPollCapturedEpochs = facetCaptures
        merged.deviceTransportDiagnostics = transportDiagnosticsByDevice
        merged.localNetworkBlockedFeatures = lastLocalNetworkBlocks
        merged.lightGroupOwners = lightGroupOwners.filter {
            deviceIds.contains($0.key) && deviceIds.contains($0.value)
        }
        // A partially reported panel or a pre-sleep cached snapshot from another account must not
        // close an away gap: the missing account may hold the door sensor that changed while asleep.
        merged.closesAwayGap = closesAwayGap && allFreshAfterWake
        merged.isInitialLoadComplete = accounts.allSatisfy {
            snapshots[$0.id] != nil || isDisconnected($0.id)
        }
        merged.revision = SnapshotRevision(after: nil)
        layout = AccountLayout(
            home: merged, winners: winningAccountByDeviceId, positions: deviceIndexById,
            readings: Dictionary(uniqueKeysWithValues: readings.enumerated().map { ($0.element.id, $0.offset) })
        )
        continuation?.yield(.snapshotUpdated(merged))
    }

    private func childProvider(for accountId: String) -> MiCloudProvider? {
        children.first { $0.account.id == accountId }?.provider
    }

    private func preferredOwners(for key: String) -> [String] {
        let raw = deviceOwners[key] ?? []
        return raw.enumerated()
            .sorted { lhs, rhs in
                let lhsRank = ownerFreshnessRank(accountId: lhs.element, key: key)
                let rhsRank = ownerFreshnessRank(accountId: rhs.element, key: key)
                if lhsRank != rhsRank { return lhsRank < rhsRank }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
    }

    // MARK: Commands & Device Calls

    private static func isPreTransmitURLError(_ code: URLError.Code) -> Bool {
        switch code {
        case .notConnectedToInternet,
             .cannotFindHost,
             .dnsLookupFailed,
             .cannotConnectToHost,
             .dataNotAllowed,
             .internationalRoamingOff,
             .secureConnectionFailed,
             .serverCertificateUntrusted,
             .serverCertificateHasBadDate,
             .serverCertificateNotYetValid,
             .serverCertificateHasUnknownRoot,
             .clientCertificateRejected:
            return true
        default:
            return false
        }
    }

    public nonisolated func markAccountDisabled(_ accountId: String) {
        disabledAccountsGate.markDisabled(accountId)
    }

    public nonisolated func markAccountsDisabled(_ accountIds: Set<String>) {
        disabledAccountsGate.markDisabled(accountIds)
    }

    public nonisolated func markAccountEnabled(_ accountId: String) {
        disabledAccountsGate.markEnabled(accountId)
    }

    private func hasFreshOnlineDevice(accountId: String, did: String) -> Bool {
        guard let home = snapshots[accountId] else { return false }
        return home.devices.contains { device in
            (device.id == did || device.miotCommandDids.contains(did))
                && device.isOnline
                && !device.telemetryStale
        }
    }

    private struct WriteCandidate: Sendable {
        let ownerId: String
        let session: MiSession
        let child: MiCloudProvider
        let revocationEpoch: UInt64
    }

    private func captureWriteCandidate(for ownerId: String) -> WriteCandidate? {
        guard !isShutDown,
              !expiredAccounts.contains(ownerId),
              let account = accounts.first(where: { $0.id == ownerId }),
              let child = childProvider(for: ownerId) else {
            return nil
        }
        let gateState = disabledAccountsGate.state(for: ownerId)
        guard !gateState.isDisabled else { return nil }
        return WriteCandidate(
            ownerId: ownerId,
            session: account.session,
            child: child,
            revocationEpoch: gateState.revocationEpoch
        )
    }

    private func isWriteCandidateStillValid(_ candidate: WriteCandidate) -> Bool {
        guard !isShutDown,
              !expiredAccounts.contains(candidate.ownerId),
              let currentAccount = accounts.first(where: { $0.id == candidate.ownerId }),
              currentAccount.session == candidate.session,
              let currentChild = childProvider(for: candidate.ownerId),
              currentChild === candidate.child else {
            return false
        }
        let gateState = disabledAccountsGate.state(for: candidate.ownerId)
        return !gateState.isDisabled && gateState.revocationEpoch == candidate.revocationEpoch
    }

    public func execute(_ command: DeviceCommand) async throws {
        let entityId = command.targetEntityId
        if case .activateScene = command, let owner = MiCloudScene.accountID(for: entityId) {
            guard let candidate = captureWriteCandidate(for: owner), !isDisconnected(owner) else {
                throw MiotCommandError.noWritableSession(owner)
            }
            try await candidate.child.execute(command)
            return
        }
        guard let did = MiotAddress.parseAction(entityId)?.did ?? MiotAddress.parse(entityId)?.did else {
            throw MiotCommandError.invalidAddress(entityId)
        }
        let owners = preferredOwners(for: did)
        guard !owners.isEmpty else { throw MiotCommandError.unsupported(entityId) }
        let initialCandidates = owners.compactMap { captureWriteCandidate(for: $0) }
        if initialCandidates.isEmpty {
            if owners.allSatisfy({ expiredAccounts.contains($0) }) {
                throw MiCloudError.sessionExpired
            }
            throw MiotCommandError.noWritableSession(did)
        }

        var availableCandidates: [(candidate: WriteCandidate, confirmed: Bool)] = []
        var writableCandidates: [(candidate: WriteCandidate, confirmed: Bool)] = []
        for candidate in initialCandidates {
            guard isWriteCandidateStillValid(candidate) else { continue }
            let eligibility = await candidate.child.writeEligibility(for: command, did: did)
            guard isWriteCandidateStillValid(candidate) else { continue }
            let route = (candidate, eligibility.confirmed)
            availableCandidates.append(route)
            if eligibility.canExecute,
               !isDisconnected(candidate.ownerId),
               hasFreshOnlineDevice(accountId: candidate.ownerId, did: did) {
                writableCandidates.append(route)
            }
        }

        let candidatesToTry: [(candidate: WriteCandidate, confirmed: Bool)]
        if !writableCandidates.isEmpty {
            candidatesToTry = writableCandidates
        } else {
            if owners.allSatisfy({ expiredAccounts.contains($0) }) {
                throw MiCloudError.sessionExpired
            }
            let fallbackCandidates = availableCandidates.filter { isWriteCandidateStillValid($0.candidate) }
            guard !fallbackCandidates.isEmpty else {
                throw MiotCommandError.noWritableSession(did)
            }
            let hasGracedMultiAccountSplit = fallbackCandidates.count > 1
                && fallbackCandidates.contains(where: { isDisconnected($0.candidate.ownerId) })
                && fallbackCandidates.contains(where: { !isDisconnected($0.candidate.ownerId) })
            if hasGracedMultiAccountSplit {
                throw MiotCommandError.noWritableSession(did)
            }
            candidatesToTry = fallbackCandidates
        }

        var lastFallbackError: (any Error)?
        func recordFallbackError(_ err: any Error) {
            if (lastFallbackError as? MiCloudError) != .sessionExpired {
                lastFallbackError = err
            }
        }
        for (candidate, confirmed) in candidatesToTry.sorted(by: { $0.confirmed && !$1.confirmed }) {
            guard isWriteCandidateStillValid(candidate) else { continue }
            let nonIdempotent = !command.isIdempotentForAccountFallback
                ? true
                : await candidate.child.mapsToAction(command)
            guard isWriteCandidateStillValid(candidate) else { continue }
            do {
                let precedingGate = MiCloudProvider.channelWriteStillAllowed
                try await MiCloudProvider.$channelWriteStillAllowed.withValue({ [weak self] in
                    guard await precedingGate?() != false else { return false }
                    return await self?.isWriteCandidateStillValid(candidate) == true
                }) {
                    try await candidate.child.execute(command, reportCloudWriteDenial: !confirmed)
                }
                return
            } catch let denial as MiCloudProvider.CloudWriteDenied {
                recordFallbackError(denial.error)
            } catch MiCloudError.sessionExpired {
                lastFallbackError = MiCloudError.sessionExpired
            } catch MiCloudError.notLoggedIn {
                recordFallbackError(MiCloudError.notLoggedIn)
            } catch let cloudErr as MiCloudError {
                if case .http(let status) = cloudErr {
                    guard status != 426, !nonIdempotent || (400..<500).contains(status) else { throw cloudErr }
                    recordFallbackError(cloudErr)
                    continue
                }
                throw cloudErr
            } catch let urlErr as URLError {
                guard !nonIdempotent || Self.isPreTransmitURLError(urlErr.code) else { throw urlErr }
                recordFallbackError(urlErr)
            } catch {
                throw error
            }
        }
        throw lastFallbackError ?? MiotCommandError.noWritableSession(did)
    }

    public func readBack(deviceId: String) async -> ControlReadBack {
        guard let ownerId = preferredOwners(for: deviceId).first,
              let child = childProvider(for: ownerId) else { return .failed }
        return await child.readBack(deviceId: deviceId)
    }

    public func fetchSensorHistory(
        deviceId: String,
        window: SensorHistoryWindow,
        now: Date
    ) async -> [SensorHistorySample] {
        guard let ownerId = preferredOwners(for: deviceId).first,
              let child = childProvider(for: ownerId) else { return [] }
        return await child.fetchSensorHistory(deviceId: deviceId, window: window, now: now)
    }

    public func resolveCameraStream(for device: SmartDevice) async throws -> CameraStreamSource {
        let ownerId = preferredOwners(for: device.id).first ?? device.accountId
        guard let ownerId, let child = childProvider(for: ownerId) else {
            throw HomeProviderError.serviceCallFailed(
                501,
                L10n.tr("当前数据源暂未返回该摄像头的实时画面流", "Current backend did not return a live stream for this camera")
            )
        }
        return try await child.resolveCameraStream(for: device)
    }

    public func stopCameraStream(for device: SmartDevice) async {
        for ownerId in deviceOwners[device.id] ?? [] {
            guard let child = childProvider(for: ownerId) else { continue }
            await child.stopCameraStream(for: device)
        }
    }
}

/// How a multi-account home names what one Mi account owns: `<accountId>/<local id>`.
/// Home selections and room ids use it; the store reads ownership through here instead of
/// parsing the separator itself.
public enum MiAccountScope {
    public static func id(_ localId: String, account accountId: String) -> String {
        "\(accountId)/\(localId)"
    }

    /// The owning account, or nil for an unscoped id (a single-account selection).
    public static func owner(of scopedId: String) -> String? {
        guard let slash = scopedId.firstIndex(of: "/") else { return nil }
        return String(scopedId[..<slash])
    }

    /// The part after the account; the whole id when it is unscoped.
    public static func localId(of scopedId: String) -> String {
        guard let slash = scopedId.firstIndex(of: "/") else { return scopedId }
        return String(scopedId[scopedId.index(after: slash)...])
    }

    public static func isOwned(_ scopedId: String, by accountId: String) -> Bool {
        scopedId.hasPrefix(accountId + "/")
    }
}
