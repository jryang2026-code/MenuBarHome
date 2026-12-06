import Foundation

/// A merged card's live control route: the backend that currently drives it plus the
/// source-native device the backend knows. `sourceDeviceID` is what history and camera calls need.
public struct DeviceMergeRoute: Equatable, Sendable {
    public let backend: HomeBackend
    public let sourceDeviceID: String
    public let sourceDevice: SmartDevice

    public init(backend: HomeBackend, sourceDeviceID: String, sourceDevice: SmartDevice) {
        self.backend = backend
        self.sourceDeviceID = sourceDeviceID
        self.sourceDevice = sourceDevice
    }
}

public struct DeviceMergeResult: Equatable, Sendable {
    public var home: SynthesizedHome
    public var routes: [String: DeviceMergeRoute]
    public var canonical: CanonicalDeviceRegistry
    public var rooms: RoomIdentityRegistry
    /// Home Assistant device id → the merged card id, whichever source won the card.
    public var haCanonicalIDs: [String: String]
    /// Mi cloud device did → the merged card id, whichever source won the card (#23).
    public var miCanonicalIDs: [String: String]

    public init(
        home: SynthesizedHome,
        routes: [String: DeviceMergeRoute],
        canonical: CanonicalDeviceRegistry,
        rooms: RoomIdentityRegistry,
        haCanonicalIDs: [String: String] = [:],
        miCanonicalIDs: [String: String] = [:]
    ) {
        self.home = home
        self.haCanonicalIDs = haCanonicalIDs
        self.miCanonicalIDs = miCanonicalIDs
        self.routes = routes
        self.canonical = canonical
        self.rooms = rooms
    }
}

/// Whole-card merge of the two macOS sources (ADR-0008): one card per physical device, one
/// winning source per card, and canonical ids that keep the user's prefs across source handoffs.
public enum DeviceDeduplicator {
    public static func merge(
        homeAssistant: SynthesizedHome?,
        xiaomiCloud: SynthesizedHome?,
        haConnected: Bool = true,
        miConnected: Bool = true,
        canonical: CanonicalDeviceRegistry = CanonicalDeviceRegistry(),
        rooms: RoomIdentityRegistry = RoomIdentityRegistry(),
        knownPreferenceIDs: Set<String> = [],
        pinnedBackends: [String: HomeBackend] = [:],
        registryNow: Date = Date()
    ) -> DeviceMergeResult {
        var canonical = canonical
        canonical.purgeExpired(at: registryNow)
        var haCandidates = candidates(
            in: homeAssistant,
            backend: .homeAssistant,
            isBackendConnected: haConnected
        )
        let miCandidates = candidates(
            in: xiaomiCloud,
            backend: .xiaomiCloud,
            isBackendConnected: miConnected
        )
        let miWitnesses = xiaomiCloud?.outOfScopeIdentities ?? []
        let haFallbackCounts = fallbackKeyCounts(in: haCandidates)
        let miFallbackCounts = fallbackKeyCounts(in: miCandidates)
        let miWitnessCounts = witnessKeyCounts(in: miWitnesses)

        var pairing = PairingState()

        pairByHardwareKeys(
            haCandidates: haCandidates,
            miCandidates: miCandidates,
            pairing: &pairing
        )
        let witnessMatch = matchWitnessesByHardwareKeys(
            haCandidates: haCandidates,
            pairing: pairing,
            miWitnesses: miWitnesses
        )
        pairByFallbackGroups(
            haCandidates: haCandidates,
            miCandidates: miCandidates,
            pairing: &pairing,
            blockedHA: witnessMatch.blockedHA,
            remainingWitnesses: witnessMatch.remainingWitnesses,
            key: modelFallbackKey,
            witnessKey: modelWitnessKey
        )
        pairByFallbackGroups(
            haCandidates: haCandidates,
            miCandidates: miCandidates,
            pairing: &pairing,
            blockedHA: witnessMatch.blockedHA,
            remainingWitnesses: witnessMatch.remainingWitnesses,
            key: nameFallbackKey,
            witnessKey: nameWitnessKey
        )
        reconcilePairedHALightGroups(
            haCandidates: &haCandidates,
            miCandidates: miCandidates,
            pairing: pairing,
            miLightGroupOwners: xiaomiCloud?.lightGroupOwners ?? [:]
        )

        let miTrackIndex = MiTrackIndex(miCandidates: miCandidates)
        var draftCards: [DraftCard] = []
        draftCards.reserveCapacity(haCandidates.count + miCandidates.count)
        for (haIndex, ha) in haCandidates.enumerated() {
            if let miIndex = pairing.miIndexForHA[haIndex] {
                let mi = miCandidates[miIndex]
                let winner = preferredCandidate(homeAssistant: ha, xiaomiCloud: mi)
                let other = winner.backend == .homeAssistant ? mi : ha
                let strongKeys = pairStrongCanonicalKeys(homeAssistant: ha, xiaomiCloud: mi)
                let fallbackKeys = uniqueFallbackKeys(
                    for: ha.identity,
                    haCounts: haFallbackCounts,
                    miCounts: miFallbackCounts,
                    miWitnessCounts: miWitnessCounts
                ) + uniqueFallbackKeys(
                    for: mi.identity,
                    haCounts: haFallbackCounts,
                    miCounts: miFallbackCounts,
                    miWitnessCounts: miWitnessCounts
                )
                draftCards.append(
                    DraftCard(
                        winner: winner,
                        other: other,
                        strongKeys: strongKeys,
                        fallbackKeys: deduplicatedPreservingOrder(fallbackKeys),
                        defaultPairedCanonical: preferredCanonicalID(
                            homeAssistant: ha.device.id,
                            xiaomiCloud: mi.device.id,
                            knownPreferenceIDs: knownPreferenceIDs
                        )
                    )
                )
            } else {
                // A Mi record split into several cards (a dual-track curtain) shares its did and
                // MAC with every track, so none of them pairs 1:1 with the HA copy. That copy is
                // still the same physical device and must not appear as an extra card beside them.
                if let haIdentity = ha.identity,
                   miTrackIndex.isAlreadyShown(
                       haIdentity,
                       requireFreshOnline: ha.device.isOnline && !ha.device.telemetryStale
                   ) {
                    continue
                }
                draftCards.append(
                    DraftCard(
                        winner: ha,
                        other: nil,
                        strongKeys: deviceStrongCanonicalKeys(for: ha),
                        fallbackKeys: uniqueFallbackKeys(
                            for: ha.identity,
                            haCounts: haFallbackCounts,
                            miCounts: miFallbackCounts,
                            miWitnessCounts: miWitnessCounts
                        ),
                        defaultPairedCanonical: nil
                    )
                )
            }
        }
        for (miIndex, mi) in miCandidates.enumerated() where !pairing.pairedMi.contains(miIndex) {
            draftCards.append(
                DraftCard(
                    winner: mi,
                    other: nil,
                    strongKeys: deviceStrongCanonicalKeys(for: mi),
                    fallbackKeys: uniqueFallbackKeys(
                        for: mi.identity,
                        haCounts: haFallbackCounts,
                        miCounts: miFallbackCounts,
                        miWitnessCounts: miWitnessCounts
                    ),
                    defaultPairedCanonical: nil
                )
            )
        }

        let haScope = homeAssistant?.homeAssistantScope
        let haIdentityKeys = draftCards.map { card -> [String] in
            guard let haScope,
                  let ha = [card.winner, card.other].compactMap({ $0 }).first(where: { $0.backend == .homeAssistant }),
                  let identity = ha.identity else { return [] }
            return identity.uniqueIds.map { "ha-unique:\(haScope.utf8.count):\(haScope):\(ha.device.kind.tag):\($0)" }
        }
        var haIdentityCounts: [String: Int] = [:]
        for keys in haIdentityKeys {
            for key in keys { haIdentityCounts[key, default: 0] += 1 }
        }

        let uniqueHAKeys = haIdentityKeys.map { keys in keys.filter { haIdentityCounts[$0] == 1 } }
        let existingMatches = draftCards.map { canonical.canonicalID(forKeys: $0.strongKeys) }
        let strongMatches = draftCards.enumerated().map { index, draft -> String? in
            if let current = existingMatches[index] { return current }
            let aliases = Set(uniqueHAKeys[index].compactMap { canonical.canonicalID(forKeys: [$0]) })
            guard aliases.count == 1, let alias = aliases.first,
                  alias != draft.winner.device.id, alias != draft.other?.device.id else { return nil }
            return alias
        }
        let strongClaimedCanonicals = Set(strongMatches.compactMap { $0 })
        var cardFallbackCounts: [String: Int] = [:]
        for draft in draftCards {
            for key in draft.fallbackKeys { cardFallbackCounts[key, default: 0] += 1 }
        }

        var memberCardIndicesByID: [String: Set<Int>] = [:]
        for (index, draft) in draftCards.enumerated() {
            memberCardIndicesByID[draft.winner.device.id, default: []].insert(index)
            if let other = draft.other {
                memberCardIndicesByID[other.device.id, default: []].insert(index)
            }
        }

        let cards: [Card] = draftCards.enumerated().map { index, draft in
            let validFallbackKeys = draft.fallbackKeys.filter { cardFallbackCounts[$0] == 1 }
            let isFreeOfForeignMember: (String) -> Bool = { candidate in
                (memberCardIndicesByID[candidate] ?? []).subtracting([index]).isEmpty
            }
            let rawStrongMatch = strongMatches[index]
            let strongMatch = rawStrongMatch.flatMap { isFreeOfForeignMember($0) ? $0 : nil }
            let rawFallbackMatch = rawStrongMatch == nil
                ? canonical.canonicalID(forKeys: validFallbackKeys, allowOrphans: false)
                : nil
            let fallbackMatch = rawFallbackMatch.flatMap {
                (strongClaimedCanonicals.contains($0) || !isFreeOfForeignMember($0)) ? nil : $0
            }
            let hadStaleCanonicalConflict = (rawStrongMatch != nil && strongMatch == nil)
                || (rawFallbackMatch != nil && fallbackMatch == nil)
            let defaultPaired = draft.defaultPairedCanonical.flatMap { isFreeOfForeignMember($0) ? $0 : nil }
            let chosen = strongMatch ?? fallbackMatch ?? defaultPaired
            // A single-source HA unique ID is instance-scoped. Do not broaden a recovered alias
            // into shared hardware or name keys without an actual cross-source pair.
            let recoveredFromScopedKey = draft.other == nil && existingMatches[index] == nil && rawStrongMatch != nil
            return Card(
                winner: draft.winner,
                other: draft.other,
                canonicalKeys: recoveredFromScopedKey ? [] : draft.strongKeys + validFallbackKeys,
                haIdentityKeys: uniqueHAKeys[index],
                chosenCanonical: chosen,
                hadStaleCanonicalConflict: hadStaleCanonicalConflict
            )
        }

        var pairedClaims: [String: Int] = [:]
        var unpairedClaims: [String: Int] = [:]
        for card in cards {
            guard let chosen = card.chosenCanonical else { continue }
            if card.other != nil {
                pairedClaims[chosen, default: 0] += 1
            } else {
                unpairedClaims[chosen, default: 0] += 1
            }
        }

        var updatedCanonical = canonical
        var updatedRooms = rooms
        var ambiguousRoomNames: Set<String> = []
        if let xiaomiCloud {
            var roomIDsByScope: [String: Set<String>] = [:]
            func recordMiRoom(name: String, id: String) {
                guard !id.isEmpty, !isRoomUnassigned(roomName: name) else { return }
                let key = DeviceIdentityNormalizer.normalizedRoomName(name)
                guard !key.isEmpty else { return }
                let owner = MiAccountScope.owner(of: id)
                let scopeKey = "\(owner.map { "acct:\($0)" } ?? "single")\0\(key)"
                roomIDsByScope[scopeKey, default: []].insert(id)
                if roomIDsByScope[scopeKey, default: []].count >= 2 {
                    ambiguousRoomNames.insert(key)
                }
            }
            for room in xiaomiCloud.rooms { recordMiRoom(name: room.name, id: room.id) }
            for device in xiaomiCloud.devices { recordMiRoom(name: device.roomName, id: device.roomId) }
        }
        for source in [homeAssistant, xiaomiCloud] {
            for room in roomIdentities(in: source) where !ambiguousRoomNames.contains(room.key) {
                if updatedRooms.idsByName[room.key] == nil {
                    updatedRooms.idsByName[room.key] = room.id
                }
                if updatedRooms.displayNames[room.key] == nil {
                    updatedRooms.displayNames[room.key] = room.displayName
                }
            }
        }

        var mergedDevices: [SmartDevice] = []
        mergedDevices.reserveCapacity(cards.count)
        var routes: [String: DeviceMergeRoute] = [:]
        var deviceBackends: [String: HomeBackend] = [:]
        var mergedIdentities: [String: DeviceSourceIdentity] = [:]
        var pairedDeviceIDs: Set<String> = []
        /// Canonical card id → the paired source id whose stored preferences lost the card (#24).
        var preferenceAdoptions: [String: String] = [:]
        /// Mi source did → the card id it merges into, so group ownership survives pairing with HA.
        var miCanonicalIDs: [String: String] = [:]
        var haCanonicalIDs: [String: String] = [:]

        var usedCanonicalIDs: Set<String> = []

        for card in cards {
            var card = card
            let canonicalID: String
            let canUseCanonical: Bool
            if card.other != nil {
                canUseCanonical = card.chosenCanonical.map {
                    pairedClaims[$0] == 1 && !usedCanonicalIDs.contains($0)
                } ?? false
            } else {
                canUseCanonical = card.chosenCanonical.map {
                    unpairedClaims[$0] == 1 && pairedClaims[$0] == nil && !usedCanonicalIDs.contains($0)
                } ?? false
            }
            if let chosen = card.chosenCanonical, canUseCanonical {
                updatedCanonical.assign(chosen, toKeys: card.canonicalKeys)
                canonicalID = chosen
            } else if !usedCanonicalIDs.contains(card.winner.device.id) {
                if (card.other != nil || card.chosenCanonical != nil || card.hadStaleCanonicalConflict),
                   !card.canonicalKeys.isEmpty {
                    updatedCanonical.assign(card.winner.device.id, toKeys: card.canonicalKeys)
                }
                canonicalID = card.winner.device.id
            } else if let otherID = card.other?.device.id, !usedCanonicalIDs.contains(otherID) {
                canonicalID = otherID
            } else {
                canonicalID = "\(card.winner.backend.rawValue):\(card.winner.device.id)"
            }
            updatedCanonical.assign(canonicalID, toKeys: card.haIdentityKeys)
            usedCanonicalIDs.insert(canonicalID)

            let wasPaired = card.other != nil
            if let pinned = pinnedBackends[canonicalID],
               let other = card.other,
               let pinnedCandidate = [card.winner, other].first(where: {
                   let winnerFresh = card.winner.device.isOnline && !card.winner.device.telemetryStale
                   let candidateFresh = $0.device.isOnline && !$0.device.telemetryStale
                   return $0.backend == pinned && (candidateFresh || (!winnerFresh && ($0.device.isOnline || !card.winner.device.isOnline)))
               }),
               pinnedCandidate.backend != card.winner.backend {
                card.other = card.winner
                card.winner = pinnedCandidate
            }
            if wasPaired { pairedDeviceIDs.insert(canonicalID) }
            if let other = card.other {
                // Both sides of a pair can carry history (an HA-only period and a Mi-only period).
                // Whichever native id lost the canonical choice keeps its stored preferences
                // orphaned; report them so the store merges them onto the card (#24). When the
                // canonical id is neither native id the sides are ambiguous, so nothing is merged.
                let pairIDs = [card.winner.device.id, other.device.id]
                if canonicalID == pairIDs[0] {
                    if knownPreferenceIDs.contains(pairIDs[1]) {
                        preferenceAdoptions[canonicalID] = pairIDs[1]
                    }
                } else if canonicalID == pairIDs[1] {
                    if knownPreferenceIDs.contains(pairIDs[0]) {
                        preferenceAdoptions[canonicalID] = pairIDs[0]
                    }
                }
            }
            for candidate in [card.winner, card.other].compactMap({ $0 }) {
                switch candidate.backend {
                case .xiaomiCloud: miCanonicalIDs[candidate.device.id] = canonicalID
                case .homeAssistant: haCanonicalIDs[candidate.device.id] = canonicalID
                default: break
                }
            }

            var merged = mergedDevice(for: card)
            let miDev = card.winner.backend == .xiaomiCloud ? card.winner.device : card.other?.device
            let miRoomKey = miDev.map { DeviceIdentityNormalizer.normalizedRoomName($0.roomName) } ?? ""
            if let miDev, !miRoomKey.isEmpty, ambiguousRoomNames.contains(miRoomKey) {
                merged.roomId = miDev.roomId
                merged.roomName = miDev.roomName
            }
            let roomKey = DeviceIdentityNormalizer.normalizedRoomName(merged.roomName)
            if !roomKey.isEmpty, ambiguousRoomNames.contains(roomKey) {
                merged.roomName = DeviceSynthesizer.normalizeRoomName(merged.roomName)
            } else if !roomKey.isEmpty {
                if updatedRooms.idsByName[roomKey] == nil {
                    updatedRooms.idsByName[roomKey] = merged.roomId
                }
                if updatedRooms.displayNames[roomKey] == nil {
                    updatedRooms.displayNames[roomKey] = DeviceSynthesizer.normalizeRoomName(merged.roomName)
                }
                if let id = updatedRooms.idsByName[roomKey],
                   !hasDistinctAccountScope(id, merged.roomId) {
                    merged.roomId = id
                }
                if let name = updatedRooms.displayNames[roomKey] {
                    merged.roomName = name
                }
            }

            let canonicalDevice = SmartDevice(
                id: canonicalID,
                name: merged.name,
                roomId: merged.roomId,
                roomName: merged.roomName,
                model: merged.model,
                isOnline: merged.isOnline,
                kind: merged.kind,
                isSharedHome: merged.isSharedHome,
                accountId: merged.accountId,
                accountLabel: merged.accountLabel,
                telemetryStale: merged.telemetryStale,
                auxiliarySafetyObservations: merged.auxiliarySafetyObservations
            )
            mergedDevices.append(canonicalDevice)
            routes[canonicalID] = DeviceMergeRoute(
                backend: card.winner.backend,
                sourceDeviceID: card.winner.device.id,
                sourceDevice: card.winner.device
            )
            deviceBackends[canonicalID] = card.winner.backend
            let sourceIdentities = [card.winner.identity, card.other?.identity].compactMap { $0 }
            if !sourceIdentities.isEmpty {
                mergedIdentities[canonicalID] = DeviceSourceIdentity(
                    dids: sourceIdentities.flatMap(\.dids), macAddresses: sourceIdentities.flatMap(\.macAddresses), uniqueIds: sourceIdentities.flatMap(\.uniqueIds),
                    model: canonicalDevice.model.isEmpty ? (card.winner.identity?.model ?? card.other?.identity?.model ?? "") : canonicalDevice.model,
                    name: canonicalDevice.name.isEmpty ? (card.winner.identity?.name ?? card.other?.identity?.name ?? "") : canonicalDevice.name,
                    roomName: canonicalDevice.roomName.isEmpty ? (card.winner.identity?.roomName ?? card.other?.identity?.roomName ?? "") : canonicalDevice.roomName,
                    kindTag: canonicalDevice.kind.tag
                )
            }
        }

        updatedCanonical.reconcile(presentIDs: usedCanonicalIDs, at: registryNow)

        var roomNameOrder: [String: Int] = [:]
        func registerRoom(_ rawName: String) {
            let key = DeviceIdentityNormalizer.normalizedRoomName(rawName)
            let display = ambiguousRoomNames.contains(key)
                ? DeviceSynthesizer.normalizeRoomName(rawName)
                : (updatedRooms.displayNames[key] ?? DeviceSynthesizer.normalizeRoomName(rawName))
            guard !display.isEmpty else { return }
            if roomNameOrder[display] == nil {
                roomNameOrder[display] = roomNameOrder.count
            }
        }
        for room in homeAssistant?.rooms ?? [] { registerRoom(room.name) }
        for room in xiaomiCloud?.rooms ?? [] { registerRoom(room.name) }
        for device in mergedDevices { registerRoom(device.roomName) }

        var home = DeviceSynthesizer.assembleHome(
            devices: mergedDevices,
            readings: mergedDevices.compactMap(\.environmentReading),
            scenes: (homeAssistant?.scenes ?? []) + (xiaomiCloud?.scenes ?? []),
            roomNameOrder: roomNameOrder
        )
        home.homes = xiaomiCloud?.homes ?? []
        home.accountStatuses = xiaomiCloud?.accountStatuses ?? [:]
        home.freshAccountIds = xiaomiCloud?.freshAccountIds ?? []
        home.miAccountsEpoch = xiaomiCloud?.miAccountsEpoch
        home.closesAwayGap = (homeAssistant?.closesAwayGap ?? true) && (xiaomiCloud?.closesAwayGap ?? true)
        home.isInitialLoadComplete = (homeAssistant?.isInitialLoadComplete ?? true) && (xiaomiCloud?.isInitialLoadComplete ?? true)
        var activeBackends: Set<HomeBackend> = []
        if homeAssistant != nil && haConnected {
            activeBackends.insert(.homeAssistant)
            home.homeAssistantScope = homeAssistant?.homeAssistantScope
        }
        if xiaomiCloud != nil && miConnected { activeBackends.insert(.xiaomiCloud) }
        home.activeBackends = activeBackends
        home.deviceBackends = deviceBackends
        home.deviceIdentities = mergedIdentities
        home.pairedDeviceIDs = pairedDeviceIDs
        home.preferenceAdoptions = preferenceAdoptions
        let mergedIDs = Set(mergedDevices.map(\.id))
        // Facets arrive keyed by each source's own device id. Translate both sides to the merged
        // card id, then keep the winning source's rows. The other source is a fallback because a
        // facet write is routed by `FacetTarget` (MIoT property vs HA entity), not by card source.
        var haFacets: [String: [FacetControl]] = [:]
        for (sourceID, controls) in homeAssistant?.deviceFacets ?? [:] {
            let cardID = haCanonicalIDs[sourceID] ?? sourceID
            guard mergedIDs.contains(cardID) else { continue }
            haFacets[cardID] = controls
        }
        var miFacets: [String: [FacetControl]] = [:]
        var miFacetCaptures: [String: ContinuousClock.Instant] = [:]
        for (sourceID, controls) in xiaomiCloud?.deviceFacets ?? [:] {
            let cardID = miCanonicalIDs[sourceID] ?? sourceID
            guard mergedIDs.contains(cardID) else { continue }
            miFacets[cardID] = controls
            miFacetCaptures[cardID] = xiaomiCloud?.facetPollCapturedEpochs[sourceID]
        }
        var mergedFacets: [String: [FacetControl]] = [:]
        for cardID in mergedIDs {
            let preferred: [FacetControl]?
            switch routes[cardID]?.backend {
            case .homeAssistant:
                preferred = haFacets[cardID] ?? miFacets[cardID]
            case .xiaomiCloud:
                preferred = miFacets[cardID] ?? haFacets[cardID]
            case .demo, .none:
                preferred = miFacets[cardID] ?? haFacets[cardID]
            }
            if let preferred, !preferred.isEmpty { mergedFacets[cardID] = preferred }
        }
        home.deviceFacets = mergedFacets
        for (id, route) in routes {
            let source = route.backend == .homeAssistant ? homeAssistant : xiaomiCloud
            home.devicePollCapturedEpochs[id] = source?.devicePollCapturedEpochs[route.sourceDeviceID]
            if route.backend == .xiaomiCloud || haFacets[id] == nil {
                home.facetPollCapturedEpochs[id] = miFacetCaptures[id]
            }
        }
        for (sourceID, diag) in xiaomiCloud?.deviceTransportDiagnostics ?? [:] {
            let cardID = miCanonicalIDs[sourceID] ?? sourceID
            if mergedIDs.contains(cardID), routes[cardID]?.backend == .xiaomiCloud { home.deviceTransportDiagnostics[cardID] = diag }
        }
        home.localNetworkBlockedFeatures = (homeAssistant?.localNetworkBlockedFeatures ?? []).union(xiaomiCloud?.localNetworkBlockedFeatures ?? [])
        // Ownership arrives keyed by Mi source dids. A member or group paired with an HA card is
        // shown under the canonical id, so translate both endpoints before keeping the pair (#189).
        home.lightGroupOwners = (xiaomiCloud?.lightGroupOwners ?? [:]).reduce(into: [:]) { owners, entry in
            guard let memberID = miCanonicalIDs[entry.key],
                  let groupID = miCanonicalIDs[entry.value],
                  mergedIDs.contains(memberID),
                  mergedIDs.contains(groupID) else { return }
            owners[memberID] = groupID
        }
        DeviceSynthesizer.reconcileLightGroups(&home)

        return DeviceMergeResult(
            home: home,
            routes: routes,
            canonical: updatedCanonical,
            rooms: updatedRooms,
            haCanonicalIDs: haCanonicalIDs,
            miCanonicalIDs: miCanonicalIDs
        )
    }

    /// Counts the control and reading features a whole card would keep, so a richer side wins a tie
    /// on online state. Field-level merging is out of scope (ADR-0008), so the score stays card-level.
    public static func capabilityScore(_ device: SmartDevice) -> Int {
        switch device.kind {
        case .light(let spec):
            var score = 0
            if spec.powerWritable { score += 1 }
            if spec.brightnessWritable && spec.brightnessPercent != nil { score += 1 }
            if spec.colorWritable && spec.colorTempKelvin != nil { score += 1 }
            if !spec.availableEffects.isEmpty { score += 2 }
            return score
        case .climate(let spec):
            var score = 0
            if spec.powerWritable { score += 1 }
            if spec.temperatureWritable { score += 1 }
            if !spec.availableModes.isEmpty { score += 1 }
            if !spec.availableFanModes.isEmpty { score += 1 }
            if !spec.availableSwingModes.isEmpty { score += 1 }
            if spec.currentTemperature != nil { score += 1 }
            return score
        case .fan(let spec):
            var score = 0
            if spec.powerWritable { score += 1 }
            if spec.speedWritable && spec.percentage != nil { score += 1 }
            if !spec.availablePresetModes.isEmpty { score += 1 }
            if spec.isOscillating != nil { score += 1 }
            if spec.pm25Density != nil { score += 1 }
            if spec.airQuality != nil { score += 1 }
            if spec.temperature != nil { score += 1 }
            if spec.humidity != nil { score += 1 }
            if spec.filterLifePercent != nil { score += 1 }
            return score
        case .plug(let spec):
            var score = 0
            if spec.powerWritable { score += 1 }
            if spec.powerWatts != nil { score += 1 }
            if spec.energyKwh != nil { score += 1 }
            if spec.childLockEntityId != nil { score += 1 }
            return score
        case .vacuum(let spec):
            var score = 0
            if spec.actionsWritable { score += 2 }
            if spec.modeEntityId != nil { score += 1 }
            if !spec.availableModes.isEmpty { score += 1 }
            if spec.battery != nil { score += 1 }
            return score
        case .speaker(let spec):
            var score = 0
            if !spec.mediaEntityId.isEmpty { score += 1 }
            if spec.ttsNotifyEntityId != nil { score += 2 }
            if spec.directiveNotifyEntityId != nil { score += 2 }
            if spec.playMusicButtonId != nil { score += 1 }
            if spec.stopAlarmButtonId != nil { score += 1 }
            if spec.muteSwitchEntityId != nil { score += 1 }
            if spec.sleepModeEntityId != nil { score += 1 }
            return score
        case .tv(let spec):
            var score = 0
            if spec.turnOnButtonId != nil || spec.powerOnActionId != nil { score += 1 }
            if !spec.availableSources.isEmpty { score += 1 }
            return score
        case .camera(let spec):
            var score = 0
            if spec.powerWritable { score += 1 }
            if !spec.availableNightShots.isEmpty { score += 1 }
            if spec.motionDetectionEntityId != nil { score += 1 }
            if spec.streamEntityId != nil { score += 1 }
            if spec.snapshotPath != nil { score += 1 }
            return score
        case .fridge(let spec):
            var score = 0
            if spec.modeEntityId != nil { score += 1 }
            if spec.fridgeTargetEntityId != nil { score += 1 }
            if spec.freezerTargetEntityId != nil { score += 1 }
            if spec.fridgeCurrentTemp != nil || spec.freezerCurrentTemp != nil { score += 1 }
            return score
        case .sensor:
            return 0
        case .appliance(let spec):
            var score = 0
            if spec.powerWritable { score += 1 }
            if spec.temperatureWritable { score += 1 }
            if !spec.availableModes.isEmpty { score += 1 }
            if spec.currentTemperature != nil { score += 1 }
            if spec.statusText != nil { score += 1 }
            if spec.startAction != nil || spec.pauseAction != nil || spec.stopAction != nil { score += 1 }
            if spec.fanLevel != nil { score += 1 }
            if spec.light != nil { score += 1 }
            return score
        case .generic(let spec):
            var score = spec.isReadOnly ? 0 : 1
            score += spec.readouts.count
            if spec.powerControl != nil { score += 2 }
            return score
        case .cover(let spec):
            var score = 0
            if spec.canMove { score += 2 }
            if spec.positionWritable { score += 1 }
            if spec.batteryPercent != nil { score += 1 }
            return score
        case .humidifier(let spec):
            var score = 0
            if spec.powerWritable { score += 1 }
            if spec.humidityWritable && spec.targetHumidity != nil { score += 1 }
            if !spec.availableModes.isEmpty { score += 1 }
            if spec.currentHumidity != nil { score += 1 }
            return score
        case .valve(let spec):
            var score = 0
            if spec.canMove { score += 1 }
            if spec.deviceClass != nil { score += 1 }
            return score
        }
    }

    // MARK: - Candidates, Cards & Winners

    private struct Candidate {
        let backend: HomeBackend
        var device: SmartDevice
        let identity: DeviceSourceIdentity?
    }

    /// HA's `xiaomi_home` virtual light groups (`cn_group_*`, paired to Mi `group.*`) often remain
    /// `isOnline: true` / `on` after members turn off outside HA or lose wall-switch mains power.
    /// Clamp paired HA group candidates from their paired HA members and Mi group/member truth
    /// before automatic winner selection runs.
    private static func reconcilePairedHALightGroups(
        haCandidates: inout [Candidate],
        miCandidates: [Candidate],
        pairing: PairingState,
        miLightGroupOwners: [String: String]
    ) {
        guard !miLightGroupOwners.isEmpty, !pairing.miIndexForHA.isEmpty else { return }
        var memberMiIDsByGroup: [String: [String]] = [:]
        for (memberID, groupID) in miLightGroupOwners {
            memberMiIDsByGroup[groupID, default: []].append(memberID)
        }
        let miIndexByID = Dictionary(
            miCandidates.enumerated().map { ($0.element.device.id, $0.offset) },
            uniquingKeysWith: { first, _ in first }
        )
        let haIndexForMi = Dictionary(
            pairing.miIndexForHA.map { ($0.value, $0.key) },
            uniquingKeysWith: { first, _ in first }
        )

        for (haIndex, miIndex) in pairing.miIndexForHA {
            let groupMiDevice = miCandidates[miIndex].device
            guard !groupMiDevice.telemetryStale,
                  groupMiDevice.id.hasPrefix("group."),
                  let memberMiIDs = memberMiIDsByGroup[groupMiDevice.id],
                  !memberMiIDs.isEmpty else { continue }

            var haLightMembers: [(isOnline: Bool, isOn: Bool)] = []
            var miLightMembers: [(isOnline: Bool, isOn: Bool)] = []
            for memberMiID in memberMiIDs {
                guard let miMemberIdx = miIndexByID[memberMiID] else { continue }
                let miMember = miCandidates[miMemberIdx].device
                if !miMember.telemetryStale, case .light(let spec) = miMember.kind {
                    miLightMembers.append((miMember.isOnline, spec.isOn))
                }
                if let haMemberIdx = haIndexForMi[miMemberIdx],
                   case .light(let haSpec) = haCandidates[haMemberIdx].device.kind {
                    haLightMembers.append((haCandidates[haMemberIdx].device.isOnline, haSpec.isOn))
                }
            }

            if !haLightMembers.isEmpty {
                DeviceSynthesizer.reconcileLightGroupDevice(
                    &haCandidates[haIndex].device,
                    memberStates: haLightMembers
                )
            }
            if !groupMiDevice.isOnline,
               !miLightMembers.isEmpty,
               miLightMembers.allSatisfy({ !$0.isOnline }) {
                DeviceSynthesizer.reconcileLightGroupDevice(
                    &haCandidates[haIndex].device,
                    memberStates: [],
                    forceOfflineAndOff: true
                )
            } else if haLightMembers.isEmpty,
                      case .light(let miGroupSpec) = groupMiDevice.kind,
                      !miGroupSpec.isOn,
                      !miLightMembers.isEmpty,
                      miLightMembers.filter(\.isOnline).allSatisfy({ !$0.isOn }) {
                DeviceSynthesizer.reconcileLightGroupDevice(
                    &haCandidates[haIndex].device,
                    memberStates: miLightMembers
                )
            }
        }
    }

    private struct PairingState {
        var pairedHA: Set<Int> = []
        var pairedMi: Set<Int> = []
        var miIndexForHA: [Int: Int] = [:]

        mutating func pair(ha haIndex: Int, mi miIndex: Int) {
            pairedHA.insert(haIndex)
            pairedMi.insert(miIndex)
            miIndexForHA[haIndex] = miIndex
        }
    }

    private struct DraftCard {
        let winner: Candidate
        let other: Candidate?
        let strongKeys: [String]
        let fallbackKeys: [String]
        let defaultPairedCanonical: String?
    }

    private struct Card {
        var winner: Candidate
        var other: Candidate?
        let canonicalKeys: [String]
        let haIdentityKeys: [String]
        let chosenCanonical: String?
        let hadStaleCanonicalConflict: Bool
    }

    private static func candidates(
        in home: SynthesizedHome?,
        backend: HomeBackend,
        isBackendConnected: Bool
    ) -> [Candidate] {
        guard let home else { return [] }
        return home.devices.map { rawDevice in
            var device = rawDevice
            let accountDisconnected: Bool
            if backend == .xiaomiCloud,
               let accId = device.accountId,
               let accStatus = home.accountStatuses[accId],
               !accStatus.isConnected {
                accountDisconnected = true
            } else {
                accountDisconnected = false
            }
            if !isBackendConnected || accountDisconnected {
                device.isOnline = false
                device.telemetryStale = true
            }
            return Candidate(backend: backend, device: device, identity: home.deviceIdentities[device.id])
        }
    }

    private static func preferredCandidate(homeAssistant: Candidate, xiaomiCloud: Candidate) -> Candidate {
        let ha = homeAssistant.device
        let mi = xiaomiCloud.device
        let haFreshOnline = ha.isOnline && !ha.telemetryStale
        let miFreshOnline = mi.isOnline && !mi.telemetryStale
        if haFreshOnline != miFreshOnline { return haFreshOnline ? homeAssistant : xiaomiCloud }
        if ha.isOnline != mi.isOnline { return ha.isOnline ? homeAssistant : xiaomiCloud }
        // The appliance shape carries the water heater's mode, fault and remaining time. When the
        // other source only knows it as a generic climate card, keep the appliance card.
        if case .appliance = mi.kind, case .climate = ha.kind { return xiaomiCloud }
        if case .appliance = ha.kind, case .climate = mi.kind { return homeAssistant }
        // A camera card with live view (Home Assistant stream/snapshot) wins over a power-only
        // Mi cloud copy so the Mi source never displaces the HA live card.
        let haLive = hasLiveView(ha, backend: .homeAssistant)
        let miLive = hasLiveView(mi, backend: .xiaomiCloud)
        if haLive != miLive { return haLive ? homeAssistant : xiaomiCloud }
        let haScore = capabilityScore(ha)
        let miScore = capabilityScore(mi)
        if haScore != miScore { return haScore > miScore ? homeAssistant : xiaomiCloud }
        return homeAssistant
    }

    /// True for a camera this source can open a live view for; false for anything else.
    /// Mi cloud cameras never provide live video; Home Assistant requires a stream or snapshot.
    static func hasLiveView(_ device: SmartDevice, backend: HomeBackend) -> Bool {
        guard backend != .xiaomiCloud, case .camera(let spec) = device.kind else { return false }
        return spec.supportsLiveView
    }

    private static func mergedDevice(for card: Card) -> SmartDevice {
        var winner = card.winner.device
        if let other = card.other?.device {
            if isRoomUnassigned(roomName: winner.roomName), !isRoomUnassigned(roomName: other.roomName) {
                winner.roomId = other.roomId
                winner.roomName = other.roomName
            }
            if isBlank(winner.name) { winner.name = other.name }
            if isBlank(winner.model) { winner.model = other.model }
            winner.accountId = winner.accountId ?? other.accountId
            winner.accountLabel = winner.accountLabel ?? other.accountLabel
        }
        return winner
    }

    /// Two Xiaomi account room IDs (`"<accountA>/<room>"` vs `"<accountB>/<room>"`) stay separate
    /// when no HA room unified them, so removing one account only removes its own room pills.
    private static func hasDistinctAccountScope(_ lhs: String, _ rhs: String) -> Bool {
        guard let lhsSlash = lhs.firstIndex(of: "/"),
              let rhsSlash = rhs.firstIndex(of: "/") else {
            return false
        }
        return lhs[..<lhsSlash] != rhs[..<rhsSlash]
    }

    private static func isBlank(_ value: String) -> Bool {
        value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func isRoomUnassigned(roomName: String) -> Bool {
        let name = roomName.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty || name == "全屋" || name == "默认房间" || name == "未分配"
    }

    // MARK: - Pairing

    /// Pass 1 pairs by `did`, pass 2 by `macAddress`, so a shared gateway MAC never blocks a
    /// sub-device's exact `did` match from pairing first.
    private static func pairByHardwareKeys(
        haCandidates: [Candidate],
        miCandidates: [Candidate],
        pairing: inout PairingState
    ) {
        pairByHardwarePass(
            haCandidates: haCandidates,
            miCandidates: miCandidates,
            pairing: &pairing,
            keys: \.dids
        )
        pairByHardwarePass(
            haCandidates: haCandidates,
            miCandidates: miCandidates,
            pairing: &pairing,
            keys: \.macAddresses
        )
    }

    private static func pairByHardwarePass(
        haCandidates: [Candidate],
        miCandidates: [Candidate],
        pairing: inout PairingState,
        keys: (DeviceSourceIdentity) -> [String]
    ) {
        var miByKey: [String: [Int]] = [:]
        miByKey.reserveCapacity(miCandidates.count)
        for (miIndex, candidate) in miCandidates.enumerated() where !pairing.pairedMi.contains(miIndex) {
            guard let identity = candidate.identity else { continue }
            for key in keys(identity) {
                miByKey[key, default: []].append(miIndex)
            }
        }
        guard !miByKey.isEmpty else { return }

        for (haIndex, candidate) in haCandidates.enumerated() where !pairing.pairedHA.contains(haIndex) {
            guard let haIdentity = candidate.identity else { continue }
            var uniqueMatch: Int?
            var ambiguous = false
            for key in keys(haIdentity) {
                guard let indices = miByKey[key] else { continue }
                for miIndex in indices where !pairing.pairedMi.contains(miIndex) {
                    if let existing = uniqueMatch {
                        if existing != miIndex {
                            ambiguous = true
                            break
                        }
                    } else {
                        uniqueMatch = miIndex
                    }
                }
                if ambiguous { break }
            }
            if !ambiguous, let match = uniqueMatch {
                pairing.pair(ha: haIndex, mi: match)
            }
        }
    }

    /// Pre-indexed Mi candidates for O(1) dual-track curtain detection (replaces O(H*M) scans).
    private struct MiTrackIndex {
        private let miCandidates: [Candidate]
        private let allByDID: [String: [Int]]
        private let freshByDID: [String: [Int]]
        private let allCurtainsByMAC: [String: [Int]]
        private let freshCurtainsByMAC: [String: [Int]]

        init(miCandidates: [Candidate]) {
            self.miCandidates = miCandidates
            var allByDID: [String: [Int]] = [:]
            var freshByDID: [String: [Int]] = [:]
            var allCurtainsByMAC: [String: [Int]] = [:]
            var freshCurtainsByMAC: [String: [Int]] = [:]
            allByDID.reserveCapacity(miCandidates.count)
            freshByDID.reserveCapacity(miCandidates.count)
            for (idx, candidate) in miCandidates.enumerated() {
                guard let identity = candidate.identity else { continue }
                let isFresh = candidate.device.isOnline && !candidate.device.telemetryStale
                for did in identity.dids {
                    allByDID[did, default: []].append(idx)
                    if isFresh { freshByDID[did, default: []].append(idx) }
                }
                if case .cover(let spec) = candidate.device.kind, spec.subtype == .curtain {
                    for mac in identity.macAddresses {
                        allCurtainsByMAC[mac, default: []].append(idx)
                        if isFresh { freshCurtainsByMAC[mac, default: []].append(idx) }
                    }
                }
            }
            self.allByDID = allByDID
            self.freshByDID = freshByDID
            self.allCurtainsByMAC = allCurtainsByMAC
            self.freshCurtainsByMAC = freshCurtainsByMAC
        }

        /// True when one physical Mi device already shows as several cards (a dual-track curtain's
        /// tracks), which is why the 1:1 pairing passes above never matched the HA copy. A gateway
        /// MAC is also shared by unrelated sub-devices, so the MAC rule additionally requires curtain
        /// tracks that share one did.
        func isAlreadyShown(_ haIdentity: DeviceSourceIdentity, requireFreshOnline: Bool) -> Bool {
            let didIndex = requireFreshOnline ? freshByDID : allByDID
            var firstMatch: Int?
            for did in haIdentity.dids {
                guard let indices = didIndex[did] else { continue }
                for idx in indices {
                    if let first = firstMatch {
                        if first != idx { return true }
                    } else {
                        firstMatch = idx
                    }
                }
            }

            let curtainIndex = requireFreshOnline ? freshCurtainsByMAC : allCurtainsByMAC
            guard !curtainIndex.isEmpty, !haIdentity.macAddresses.isEmpty else { return false }
            var trackIndices: [Int] = []
            for mac in haIdentity.macAddresses {
                guard let indices = curtainIndex[mac] else { continue }
                for idx in indices where !trackIndices.contains(idx) {
                    trackIndices.append(idx)
                }
            }
            guard trackIndices.count >= 2, let firstDIDs = miCandidates[trackIndices[0]].identity?.dids else {
                return false
            }
            var sharedDIDs = Set(firstDIDs)
            for idx in trackIndices.dropFirst() {
                sharedDIDs.formIntersection(miCandidates[idx].identity?.dids ?? [])
                if sharedDIDs.isEmpty { return false }
            }
            return !sharedDIDs.isEmpty
        }
    }

    private static func matchWitnessesByHardwareKeys(
        haCandidates: [Candidate],
        pairing: PairingState,
        miWitnesses: [DeviceSourceIdentity]
    ) -> (blockedHA: Set<Int>, remainingWitnesses: [DeviceSourceIdentity]) {
        guard !miWitnesses.isEmpty else { return ([], []) }
        var witnessesByDID: [String: [Int]] = [:]
        var witnessesByMAC: [String: [Int]] = [:]
        witnessesByDID.reserveCapacity(miWitnesses.count)
        witnessesByMAC.reserveCapacity(miWitnesses.count)
        for (idx, witness) in miWitnesses.enumerated() {
            for did in witness.dids { witnessesByDID[did, default: []].append(idx) }
            for mac in witness.macAddresses { witnessesByMAC[mac, default: []].append(idx) }
        }

        var blockedHA: Set<Int> = []
        var accountedWitnesses: Set<Int> = []
        for (haIndex, candidate) in haCandidates.enumerated() where !pairing.pairedHA.contains(haIndex) {
            guard let haIdentity = candidate.identity else { continue }
            var matchedDID = false
            for did in haIdentity.dids {
                if let indices = witnessesByDID[did] {
                    matchedDID = true
                    accountedWitnesses.formUnion(indices)
                }
            }
            if matchedDID {
                blockedHA.insert(haIndex)
                continue
            }
            var firstMACMatch: Int?
            var multipleMACMatches = false
            for mac in haIdentity.macAddresses {
                guard let indices = witnessesByMAC[mac] else { continue }
                for idx in indices {
                    if let first = firstMACMatch {
                        if first != idx { multipleMACMatches = true }
                    } else {
                        firstMACMatch = idx
                    }
                }
            }
            if let first = firstMACMatch {
                blockedHA.insert(haIndex)
                if !multipleMACMatches {
                    accountedWitnesses.insert(first)
                }
            }
        }
        let remaining = miWitnesses.indices
            .filter { !accountedWitnesses.contains($0) }
            .map { miWitnesses[$0] }
        return (blockedHA, remaining)
    }

    private static func pairByFallbackGroups(
        haCandidates: [Candidate],
        miCandidates: [Candidate],
        pairing: inout PairingState,
        blockedHA: Set<Int>,
        remainingWitnesses: [DeviceSourceIdentity],
        key: (DeviceSourceIdentity) -> String?,
        witnessKey: (DeviceSourceIdentity) -> String?
    ) {
        struct Group {
            var homeAssistant: [Int] = []
            var xiaomiCloud: [Int] = []
        }

        let blockedWitnessKeys = Set(remainingWitnesses.compactMap(witnessKey))
        var groups: [String: Group] = [:]
        for (index, candidate) in haCandidates.enumerated()
        where !pairing.pairedHA.contains(index) && !blockedHA.contains(index) {
            guard let identity = candidate.identity, let groupKey = key(identity) else { continue }
            groups[groupKey, default: Group()].homeAssistant.append(index)
        }
        for (index, candidate) in miCandidates.enumerated() where !pairing.pairedMi.contains(index) {
            guard let identity = candidate.identity, let groupKey = key(identity) else { continue }
            groups[groupKey, default: Group()].xiaomiCloud.append(index)
        }
        for groupKey in groups.keys.sorted() {
            guard let group = groups[groupKey],
                  group.homeAssistant.count == 1,
                  group.xiaomiCloud.count == 1 else { continue }
            let haIndex = group.homeAssistant[0]
            let miIndex = group.xiaomiCloud[0]
            guard !pairing.pairedHA.contains(haIndex), !pairing.pairedMi.contains(miIndex) else { continue }
            if let miIdentity = miCandidates[miIndex].identity,
               let wKey = witnessKey(miIdentity),
               blockedWitnessKeys.contains(wKey) {
                continue
            }
            pairing.pair(ha: haIndex, mi: miIndex)
        }
    }

    // MARK: - Canonical Keys

    private static func preferredCanonicalID(
        homeAssistant haID: String,
        xiaomiCloud miID: String,
        knownPreferenceIDs: Set<String>
    ) -> String {
        if knownPreferenceIDs.contains(miID) && !knownPreferenceIDs.contains(haID) {
            return miID
        }
        return haID
    }

    private static func pairStrongCanonicalKeys(homeAssistant: Candidate, xiaomiCloud: Candidate) -> [String] {
        var keys = [
            "pair:\(homeAssistant.device.id)|\(xiaomiCloud.device.id)",
            "ha:\(homeAssistant.device.id)",
            "mi:\(xiaomiCloud.device.id)",
        ]
        guard let haIdentity = homeAssistant.identity, let miIdentity = xiaomiCloud.identity else {
            return keys
        }
        let sharedDIDs = Set(haIdentity.dids).intersection(Set(miIdentity.dids))
        for did in sharedDIDs.sorted() {
            keys.append("did:\(did)")
        }
        let sharedMACs = Set(haIdentity.macAddresses).intersection(Set(miIdentity.macAddresses))
        for mac in sharedMACs.sorted() {
            keys.append("mac:\(mac)")
        }
        return keys
    }

    private static func deviceStrongCanonicalKeys(for candidate: Candidate) -> [String] {
        var keys: [String] = []
        switch candidate.backend {
        case .homeAssistant:
            keys.append("ha:\(candidate.device.id)")
        case .xiaomiCloud:
            keys.append("mi:\(candidate.device.id)")
        case .demo:
            break
        }
        guard let identity = candidate.identity else { return keys }
        for did in identity.dids { keys.append("did:\(did)") }
        for mac in identity.macAddresses { keys.append("mac:\(mac)") }
        return keys
    }

    private struct WitnessKeyCounts {
        var model: [String: Int] = [:]
        var name: [String: Int] = [:]
    }

    private static func witnessKeyCounts(in witnesses: [DeviceSourceIdentity]) -> WitnessKeyCounts {
        var counts = WitnessKeyCounts()
        for witness in witnesses {
            if let modelKey = modelWitnessKey(witness) {
                counts.model[modelKey, default: 0] += 1
            }
            if let nameKey = nameWitnessKey(witness) {
                counts.name[nameKey, default: 0] += 1
            }
        }
        return counts
    }

    private static func fallbackKeyCounts(in candidates: [Candidate]) -> [String: Int] {
        var counts: [String: Int] = [:]
        for candidate in candidates {
            guard let identity = candidate.identity else { continue }
            if let modelKey = modelFallbackKey(identity) {
                counts[modelKey, default: 0] += 1
            }
            if let nameKey = nameFallbackKey(identity) {
                counts[nameKey, default: 0] += 1
            }
        }
        return counts
    }

    private static func uniqueFallbackKeys(
        for identity: DeviceSourceIdentity?,
        haCounts: [String: Int],
        miCounts: [String: Int],
        miWitnessCounts: WitnessKeyCounts
    ) -> [String] {
        guard let identity else { return [] }
        var keys: [String] = []
        if let key = modelFallbackKey(identity),
           haCounts[key, default: 0] <= 1,
           miCounts[key, default: 0] + (modelWitnessKey(identity).flatMap { miWitnessCounts.model[$0] } ?? 0) <= 1 {
            keys.append(key)
        }
        if let key = nameFallbackKey(identity),
           haCounts[key, default: 0] <= 1,
           miCounts[key, default: 0] + (nameWitnessKey(identity).flatMap { miWitnessCounts.name[$0] } ?? 0) <= 1 {
            keys.append(key)
        }
        return keys
    }

    private static func deduplicatedPreservingOrder(_ keys: [String]) -> [String] {
        var seen: Set<String> = []
        return keys.filter { seen.insert($0).inserted }
    }

    private static func modelWitnessKey(_ identity: DeviceSourceIdentity) -> String? {
        let value = DeviceIdentityNormalizer.normalizedToken(identity.model)
        guard !value.isEmpty else { return nil }
        let room = DeviceIdentityNormalizer.normalizedRoomName(identity.roomName)
        return "\(room)|\(value)"
    }

    private static func nameWitnessKey(_ identity: DeviceSourceIdentity) -> String? {
        let value = DeviceIdentityNormalizer.normalizedToken(identity.name)
        guard !value.isEmpty else { return nil }
        let room = DeviceIdentityNormalizer.normalizedRoomName(identity.roomName)
        return "\(room)|\(value)"
    }

    private static func modelFallbackKey(_ identity: DeviceSourceIdentity) -> String? {
        fallbackKey(
            prefix: "fallback-model",
            value: DeviceIdentityNormalizer.normalizedToken(identity.model),
            identity: identity
        )
    }

    private static func nameFallbackKey(_ identity: DeviceSourceIdentity) -> String? {
        fallbackKey(
            prefix: "fallback-name",
            value: DeviceIdentityNormalizer.normalizedToken(identity.name),
            identity: identity
        )
    }

    private static func fallbackKey(prefix: String, value: String, identity: DeviceSourceIdentity) -> String? {
        guard !value.isEmpty else { return nil }
        let room = DeviceIdentityNormalizer.normalizedRoomName(identity.roomName)
        return "\(prefix):\(room)|\(value)|\(identity.kindTag.rawValue)"
    }

    // MARK: - Room Registry

    private static func roomIdentities(in home: SynthesizedHome?) -> [(key: String, id: String, displayName: String)] {
        guard let home else { return [] }
        var seen: Set<String> = []
        var identities: [(key: String, id: String, displayName: String)] = []
        func record(_ name: String, id: String) {
            let key = DeviceIdentityNormalizer.normalizedRoomName(name)
            guard !key.isEmpty, seen.insert(key).inserted else { return }
            identities.append((key: key, id: id, displayName: DeviceSynthesizer.normalizeRoomName(name)))
        }
        for room in home.rooms { record(room.name, id: room.id) }
        for device in home.devices { record(device.roomName, id: device.roomId) }
        return identities
    }
}
