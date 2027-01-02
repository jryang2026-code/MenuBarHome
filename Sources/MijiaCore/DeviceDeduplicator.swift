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
///
/// A merge has two steps. `layout` decides which cards exist, which source wins each and what each
/// is called, and is given only the `Shape` of every source device. `Memo` then fills each card with
/// what its winning device shows. While the shapes stay the same, the next merge keeps the layout
/// and refills only the cards whose device changed.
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
        var memo: Memo?
        return merge(
            homeAssistant: homeAssistant, xiaomiCloud: xiaomiCloud, haConnected: haConnected, miConnected: miConnected,
            canonical: canonical, rooms: rooms, knownPreferenceIDs: knownPreferenceIDs, pinnedBackends: pinnedBackends,
            registryNow: registryNow, reusing: &memo
        )
    }

    /// The same merge, starting from what the last one left in `memo` and leaving its own there.
    static func merge(
        homeAssistant: SynthesizedHome?,
        xiaomiCloud: SynthesizedHome?,
        haConnected: Bool = true,
        miConnected: Bool = true,
        canonical: CanonicalDeviceRegistry = CanonicalDeviceRegistry(),
        rooms: RoomIdentityRegistry = RoomIdentityRegistry(),
        knownPreferenceIDs: Set<String> = [],
        pinnedBackends: [String: HomeBackend] = [:],
        registryNow: Date = Date(),
        reusing memo: inout Memo?
    ) -> DeviceMergeResult {
        var canonical = canonical
        canonical.purgeExpired(at: registryNow)
        let lightGroupOwners = xiaomiCloud?.lightGroupOwners ?? [:]
        let tracksLightPower = !lightGroupOwners.isEmpty
        let sources = Sources(
            homeAssistant: homeAssistant, xiaomiCloud: xiaomiCloud, haConnected: haConnected, miConnected: miConnected
        )
        let changes = memo?.changes(to: sources) ?? Changes()
        let inputs = LayoutInputs(
            witnesses: xiaomiCloud?.outOfScopeIdentities ?? [],
            lightGroupOwners: lightGroupOwners,
            haScope: homeAssistant?.homeAssistantScope,
            haRooms: homeAssistant?.rooms ?? [],
            miRooms: xiaomiCloud?.rooms ?? [],
            canonical: canonical,
            rooms: rooms,
            knownPreferenceIDs: knownPreferenceIDs,
            pinnedBackends: pinnedBackends
        )
        if let result = memo?.refill(inputs: inputs, sources: sources, changes: changes) { return result }
        let sourceShapes = SourceShapes(
            homeAssistant: shapes(in: sources, backend: .homeAssistant, tracksLightPower: tracksLightPower),
            xiaomiCloud: shapes(in: sources, backend: .xiaomiCloud, tracksLightPower: tracksLightPower)
        )
        let next = Memo(
            inputs: inputs, shapes: sourceShapes,
            layout: layout(inputs, sourceShapes, registryNow: registryNow), sources: sources
        )
        let result = next.result()
        memo = next
        return result
    }

    // MARK: - Layout

    /// What deciding the cards reads of one source device. Two devices of one shape pair, win and are
    /// named alike; whatever else differs between them shows only on their own card.
    struct Shape: Equatable, Sendable {
        let id: String
        var name: String
        var model: String
        var roomId: String
        var roomName: String
        var accountId: String?
        var accountLabel: String?
        var isOnline: Bool
        var telemetryStale: Bool
        let kindTag: DeviceKindTag
        /// A light's power, read only while Mi light groups let one light decide another card.
        var lightIsOn: Bool?
        let isCurtain: Bool
        let hasLiveView: Bool
        let capabilityScore: Int
        let identity: DeviceSourceIdentity?
    }

    struct SourceShapes: Sendable {
        let homeAssistant: [Shape]
        let xiaomiCloud: [Shape]
    }

    /// Global layout decisions. Source shapes are checked separately at changed positions.
    struct LayoutInputs: Equatable, Sendable {
        let witnesses: [DeviceSourceIdentity]
        let lightGroupOwners: [String: String]
        let haScope: String?
        let haRooms: [RoomArea]
        let miRooms: [RoomArea]
        let canonical: CanonicalDeviceRegistry
        let rooms: RoomIdentityRegistry
        let knownPreferenceIDs: Set<String>
        let pinnedBackends: [String: HomeBackend]
    }

    /// The cards of the merged home, each without what its winning device shows.
    struct Layout: Sendable {
        struct Card: Sendable {
            fileprivate let winner: Candidate
            let id: String
            let name: String
            let model: String
            let roomId: String
            let roomName: String
            let accountId: String?
            let accountLabel: String?
        }

        var cards: [Card] = []
        var canonical: CanonicalDeviceRegistry
        var rooms: RoomIdentityRegistry
        var roomNameOrder: [String: Int] = [:]
        var deviceBackends: [String: HomeBackend] = [:]
        var identities: [String: DeviceSourceIdentity] = [:]
        var pairedDeviceIDs: Set<String> = []
        /// Canonical card id → the paired source id whose stored preferences lost the card (#24).
        var preferenceAdoptions: [String: String] = [:]
        /// Home Assistant device id → the merged card id, whichever source won the card.
        var haCanonicalIDs: [String: String] = [:]
        /// Mi source did → the card id it merges into, so group ownership survives pairing with HA.
        var miCanonicalIDs: [String: String] = [:]
        var lightGroupOwners: [String: String] = [:]
        /// True when the layout left the registry of canonical ids as it was given.
        var keepsRegistry = false
    }

    private static func shapes(in sources: Sources, backend: HomeBackend, tracksLightPower: Bool) -> [Shape] {
        guard let home = sources.home(backend) else { return [] }
        let isConnected = sources.isConnected(backend)
        return home.devices.map {
            shape(of: $0, in: home, backend: backend, isBackendConnected: isConnected, tracksLightPower: tracksLightPower)
        }
    }

    private static func shape(
        of device: SmartDevice,
        in home: SynthesizedHome,
        backend: HomeBackend,
        isBackendConnected: Bool,
        tracksLightPower: Bool
    ) -> Shape {
        let accountDisconnected: Bool
        if backend == .xiaomiCloud,
           let accId = device.accountId,
           let accStatus = home.accountStatuses[accId],
           !accStatus.isConnected {
            accountDisconnected = true
        } else {
            accountDisconnected = false
        }
        let dropped = !isBackendConnected || accountDisconnected
        var lightIsOn: Bool?
        var isCurtain = false
        switch device.kind {
        case .light(let spec): if tracksLightPower { lightIsOn = spec.isOn }
        case .cover(let spec): isCurtain = spec.subtype == .curtain
        default: break
        }
        return Shape(
            id: device.id,
            name: device.name,
            model: device.model,
            roomId: device.roomId,
            roomName: device.roomName,
            accountId: device.accountId,
            accountLabel: device.accountLabel,
            isOnline: device.isOnline && !dropped,
            telemetryStale: device.telemetryStale || dropped,
            kindTag: device.kind.tag,
            lightIsOn: lightIsOn,
            isCurtain: isCurtain,
            hasLiveView: hasLiveView(device, backend: backend),
            capabilityScore: capabilityScore(device),
            identity: home.deviceIdentities[device.id]
        )
    }

    private static func candidates(_ shapes: [Shape], backend: HomeBackend) -> [Candidate] {
        shapes.indices.map { Candidate(backend: backend, index: $0, shape: shapes[$0]) }
    }

    private static func layout(_ inputs: LayoutInputs, _ shapes: SourceShapes, registryNow: Date) -> Layout {
        let canonical = inputs.canonical
        let rooms = inputs.rooms
        let knownPreferenceIDs = inputs.knownPreferenceIDs
        let pinnedBackends = inputs.pinnedBackends
        var haCandidates = candidates(shapes.homeAssistant, backend: .homeAssistant)
        let miCandidates = candidates(shapes.xiaomiCloud, backend: .xiaomiCloud)
        let miWitnesses = inputs.witnesses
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
            miLightGroupOwners: inputs.lightGroupOwners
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
                            homeAssistant: ha.shape.id,
                            xiaomiCloud: mi.shape.id,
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
                       requireFreshOnline: ha.shape.isOnline && !ha.shape.telemetryStale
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

        let haScope = inputs.haScope
        let haIdentityKeys = draftCards.map { card -> [String] in
            guard let haScope,
                  let ha = [card.winner, card.other].compactMap({ $0 }).first(where: { $0.backend == .homeAssistant }),
                  let identity = ha.identity else { return [] }
            return identity.uniqueIds.map { "ha-unique:\(haScope.utf8.count):\(haScope):\(ha.shape.kindTag):\($0)" }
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
                  alias != draft.winner.shape.id, alias != draft.other?.shape.id else { return nil }
            return alias
        }
        let strongClaimedCanonicals = Set(strongMatches.compactMap { $0 })
        var cardFallbackCounts: [String: Int] = [:]
        for draft in draftCards {
            for key in draft.fallbackKeys { cardFallbackCounts[key, default: 0] += 1 }
        }

        var memberCardIndicesByID: [String: Set<Int>] = [:]
        for (index, draft) in draftCards.enumerated() {
            memberCardIndicesByID[draft.winner.shape.id, default: []].insert(index)
            if let other = draft.other {
                memberCardIndicesByID[other.shape.id, default: []].insert(index)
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

        var layout = Layout(canonical: canonical, rooms: rooms)
        var ambiguousRoomNames: Set<String> = []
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
        for room in inputs.miRooms { recordMiRoom(name: room.name, id: room.id) }
        for device in shapes.xiaomiCloud { recordMiRoom(name: device.roomName, id: device.roomId) }
        for (sourceRooms, shapes) in [(inputs.haRooms, shapes.homeAssistant), (inputs.miRooms, shapes.xiaomiCloud)] {
            for room in roomIdentities(rooms: sourceRooms, shapes: shapes) where !ambiguousRoomNames.contains(room.key) {
                if layout.rooms.idsByName[room.key] == nil {
                    layout.rooms.idsByName[room.key] = room.id
                }
                if layout.rooms.displayNames[room.key] == nil {
                    layout.rooms.displayNames[room.key] = room.displayName
                }
            }
        }

        layout.cards.reserveCapacity(cards.count)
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
                layout.canonical.assign(chosen, toKeys: card.canonicalKeys)
                canonicalID = chosen
            } else if !usedCanonicalIDs.contains(card.winner.shape.id) {
                if (card.other != nil || card.chosenCanonical != nil || card.hadStaleCanonicalConflict),
                   !card.canonicalKeys.isEmpty {
                    layout.canonical.assign(card.winner.shape.id, toKeys: card.canonicalKeys)
                }
                canonicalID = card.winner.shape.id
            } else if let otherID = card.other?.shape.id, !usedCanonicalIDs.contains(otherID) {
                canonicalID = otherID
            } else {
                canonicalID = "\(card.winner.backend.rawValue):\(card.winner.shape.id)"
            }
            layout.canonical.assign(canonicalID, toKeys: card.haIdentityKeys)
            usedCanonicalIDs.insert(canonicalID)

            let wasPaired = card.other != nil
            if let pinned = pinnedBackends[canonicalID],
               let other = card.other,
               let pinnedCandidate = [card.winner, other].first(where: {
                   let winnerFresh = card.winner.shape.isOnline && !card.winner.shape.telemetryStale
                   let candidateFresh = $0.shape.isOnline && !$0.shape.telemetryStale
                   return $0.backend == pinned && (candidateFresh || (!winnerFresh && ($0.shape.isOnline || !card.winner.shape.isOnline)))
               }),
               pinnedCandidate.backend != card.winner.backend {
                card.other = card.winner
                card.winner = pinnedCandidate
            }
            if wasPaired { layout.pairedDeviceIDs.insert(canonicalID) }
            if let other = card.other {
                // Both sides of a pair can carry history (an HA-only period and a Mi-only period).
                // Whichever native id lost the canonical choice keeps its stored preferences
                // orphaned; report them so the store merges them onto the card (#24). When the
                // canonical id is neither native id the sides are ambiguous, so nothing is merged.
                let pairIDs = [card.winner.shape.id, other.shape.id]
                if canonicalID == pairIDs[0] {
                    if knownPreferenceIDs.contains(pairIDs[1]) {
                        layout.preferenceAdoptions[canonicalID] = pairIDs[1]
                    }
                } else if canonicalID == pairIDs[1] {
                    if knownPreferenceIDs.contains(pairIDs[0]) {
                        layout.preferenceAdoptions[canonicalID] = pairIDs[0]
                    }
                }
            }
            for candidate in [card.winner, card.other].compactMap({ $0 }) {
                switch candidate.backend {
                case .xiaomiCloud: layout.miCanonicalIDs[candidate.shape.id] = canonicalID
                case .homeAssistant: layout.haCanonicalIDs[candidate.shape.id] = canonicalID
                default: break
                }
            }

            var merged = mergedShape(for: card)
            let miDev = card.winner.backend == .xiaomiCloud ? card.winner.shape : card.other?.shape
            let miRoomKey = miDev.map { DeviceIdentityNormalizer.normalizedRoomName($0.roomName) } ?? ""
            if let miDev, !miRoomKey.isEmpty, ambiguousRoomNames.contains(miRoomKey) {
                merged.roomId = miDev.roomId
                merged.roomName = miDev.roomName
            }
            let roomKey = DeviceIdentityNormalizer.normalizedRoomName(merged.roomName)
            if !roomKey.isEmpty, ambiguousRoomNames.contains(roomKey) {
                merged.roomName = DeviceSynthesizer.normalizeRoomName(merged.roomName)
            } else if !roomKey.isEmpty {
                if layout.rooms.idsByName[roomKey] == nil {
                    layout.rooms.idsByName[roomKey] = merged.roomId
                }
                if layout.rooms.displayNames[roomKey] == nil {
                    layout.rooms.displayNames[roomKey] = DeviceSynthesizer.normalizeRoomName(merged.roomName)
                }
                if let id = layout.rooms.idsByName[roomKey],
                   !hasDistinctAccountScope(id, merged.roomId) {
                    merged.roomId = id
                }
                if let name = layout.rooms.displayNames[roomKey] {
                    merged.roomName = name
                }
            }

            layout.cards.append(Layout.Card(
                winner: card.winner,
                id: canonicalID,
                name: merged.name,
                model: merged.model,
                roomId: merged.roomId,
                roomName: merged.roomName,
                accountId: merged.accountId,
                accountLabel: merged.accountLabel
            ))
            layout.deviceBackends[canonicalID] = card.winner.backend
            let sourceIdentities = [card.winner.identity, card.other?.identity].compactMap { $0 }
            if !sourceIdentities.isEmpty {
                layout.identities[canonicalID] = DeviceSourceIdentity(
                    dids: sourceIdentities.flatMap(\.dids), macAddresses: sourceIdentities.flatMap(\.macAddresses), uniqueIds: sourceIdentities.flatMap(\.uniqueIds),
                    model: merged.model.isEmpty ? (card.winner.identity?.model ?? card.other?.identity?.model ?? "") : merged.model,
                    name: merged.name.isEmpty ? (card.winner.identity?.name ?? card.other?.identity?.name ?? "") : merged.name,
                    roomName: merged.roomName.isEmpty ? (card.winner.identity?.roomName ?? card.other?.identity?.roomName ?? "") : merged.roomName,
                    kindTag: card.winner.shape.kindTag
                )
            }
        }

        layout.canonical.reconcile(presentIDs: usedCanonicalIDs, at: registryNow)

        func registerRoom(_ rawName: String) {
            let key = DeviceIdentityNormalizer.normalizedRoomName(rawName)
            let display = ambiguousRoomNames.contains(key)
                ? DeviceSynthesizer.normalizeRoomName(rawName)
                : (layout.rooms.displayNames[key] ?? DeviceSynthesizer.normalizeRoomName(rawName))
            guard !display.isEmpty else { return }
            if layout.roomNameOrder[display] == nil {
                layout.roomNameOrder[display] = layout.roomNameOrder.count
            }
        }
        for room in inputs.haRooms { registerRoom(room.name) }
        for room in inputs.miRooms { registerRoom(room.name) }
        for card in layout.cards { registerRoom(card.roomName) }

        // Ownership arrives keyed by Mi source dids. A member or group paired with an HA card is
        // shown under the canonical id, so translate both endpoints before keeping the pair (#189).
        layout.lightGroupOwners = inputs.lightGroupOwners.reduce(into: [:]) { owners, entry in
            guard let memberID = layout.miCanonicalIDs[entry.key],
                  let groupID = layout.miCanonicalIDs[entry.value],
                  usedCanonicalIDs.contains(memberID),
                  usedCanonicalIDs.contains(groupID) else { return }
            owners[memberID] = groupID
        }
        // A registry that comes out as it went in is handed back in the copy that was given, so
        // that whoever keeps it sees at a glance that it has not changed.
        layout.keepsRegistry = layout.canonical == inputs.canonical
        if layout.keepsRegistry { layout.canonical = inputs.canonical }
        return layout
    }

    // MARK: - Filling the cards

    /// The two source homes of one merge.
    struct Sources: Sendable {
        let homeAssistant: SynthesizedHome?
        let xiaomiCloud: SynthesizedHome?
        let haConnected: Bool
        let miConnected: Bool

        fileprivate func home(_ backend: HomeBackend) -> SynthesizedHome? {
            backend == .homeAssistant ? homeAssistant : xiaomiCloud
        }

        fileprivate func isConnected(_ backend: HomeBackend) -> Bool {
            backend == .homeAssistant ? haConnected : miConnected
        }

        /// `candidate`'s device as its source sent it, with what the layout decided about it.
        fileprivate func device(_ candidate: Candidate) -> SmartDevice {
            // A candidate exists only for a device of its own source's home.
            var device = home(candidate.backend)!.devices[candidate.index]
            device.isOnline = candidate.shape.isOnline
            device.telemetryStale = candidate.shape.telemetryStale
            if let isOn = candidate.shape.lightIsOn, case .light(var spec) = device.kind, spec.isOn != isOn {
                spec.isOn = isOn
                device.kind = .light(spec)
            }
            return device
        }
    }

    /// The places in each source's home of the devices that are not what they were in the last
    /// merge. Nil for a source whose devices cannot be matched to the last ones one by one.
    fileprivate struct Changes {
        var homeAssistant: [Int]?
        var xiaomiCloud: [Int]?
        var homeAssistantCaptureIndices: [Int]?
        var xiaomiCaptureIndices: [Int]?
    }

    /// What one merge decided and built, for the next merge to start from.
    struct Memo: Sendable {
        private var inputs: LayoutInputs
        private let shapes: SourceShapes
        private let layout: Layout
        private var sources: Sources
        private var home: SynthesizedHome
        private var groups: DeviceSynthesizer.LightGroups
        private var routes: [String: DeviceMergeRoute] = [:]
        /// The source device that fills each card, which is all of a route the layout decides.
        private var winners: [String: (backend: HomeBackend, sourceID: String)] = [:]
        /// Where each card and each reading sits; nil when two cards share an id.
        private let positions: [String: Int]?
        private let readingPositions: [String: Int]
        /// The card each source's device fills, by the device's place in its source's home.
        private var haCards: [Int: Int] = [:]
        private var miCards: [Int: Int] = [:]
        /// How many merges have kept this layout.
        private(set) var refills = 0

        fileprivate init(inputs: LayoutInputs, shapes: SourceShapes, layout: Layout, sources: Sources) {
            self.inputs = inputs
            self.shapes = shapes
            self.layout = layout
            self.sources = sources
            var devices: [SmartDevice] = []
            devices.reserveCapacity(layout.cards.count)
            for (index, card) in layout.cards.enumerated() {
                let content = Self.content(of: card, in: sources)
                devices.append(content.device)
                routes[card.id] = content.route
                winners[card.id] = (card.winner.backend, card.winner.shape.id)
                if card.winner.backend == .homeAssistant { haCards[card.winner.index] = index } else { miCards[card.winner.index] = index }
            }
            home = DeviceSynthesizer.assembleHome(
                devices: devices,
                readings: devices.compactMap(\.environmentReading),
                scenes: [],
                roomNameOrder: layout.roomNameOrder
            )
            var positions: [String: Int] = [:]
            for (position, device) in home.devices.enumerated() { positions[device.id] = position }
            self.positions = positions.count == home.devices.count ? positions : nil
            var readingPositions: [String: Int] = [:]
            for (position, reading) in home.environmentReadings.enumerated() { readingPositions[reading.id] = position }
            self.readingPositions = readingPositions
            home.deviceBackends = layout.deviceBackends
            home.deviceIdentities = layout.identities
            home.pairedDeviceIDs = layout.pairedDeviceIDs
            home.preferenceAdoptions = layout.preferenceAdoptions
            home.lightGroupOwners = layout.lightGroupOwners
            groups = DeviceSynthesizer.LightGroups(home)
            groups.reconcile(&home)
            fillTables(after: nil)
        }

        fileprivate func changes(to next: Sources) -> Changes {
            var result = Changes()
            func changed(_ backend: HomeBackend, captures: inout [Int]?) -> [Int]? {
                if let home = next.home(backend), let last = sources.home(backend),
                   let changes = home.revision.changes(since: last.revision) {
                    captures = changes.captures
                    return changes.devices
                }
                let devices = next.home(backend)?.devices ?? [], last = sources.home(backend)?.devices ?? []
                guard devices.count == last.count else { return nil }
                // A source that has nothing new sends the devices it sent before, in one piece.
                if devices.withUnsafeBufferPointer({ new in last.withUnsafeBufferPointer { new.baseAddress == $0.baseAddress } }) {
                    return []
                }
                return devices.indices.filter { devices[$0] != last[$0] }
            }
            result.homeAssistant = changed(.homeAssistant, captures: &result.homeAssistantCaptureIndices)
            result.xiaomiCloud = changed(.xiaomiCloud, captures: &result.xiaomiCaptureIndices)
            return result
        }

        private func keepsShapes(_ backend: HomeBackend, in next: Sources, changed: [Int]) -> Bool {
            guard let home = next.home(backend), let last = sources.home(backend) else {
                return next.home(backend) == nil && sources.home(backend) == nil
            }
            guard next.isConnected(backend) == sources.isConnected(backend),
                  home.deviceIdentities == last.deviceIdentities,
                  home.accountStatuses == last.accountStatuses else { return false }
            let previous = backend == .homeAssistant ? shapes.homeAssistant : shapes.xiaomiCloud
            return changed.allSatisfy { index in
                previous[index] == DeviceDeduplicator.shape(
                    of: home.devices[index], in: home, backend: backend,
                    isBackendConnected: next.isConnected(backend), tracksLightPower: !inputs.lightGroupOwners.isEmpty
                )
            }
        }

        /// The merge of `sources` when `inputs` lay out the same cards as last time: the same home
        /// with the cards whose device changed filled again. Nil when the cards have to be laid out
        /// again.
        fileprivate mutating func refill(inputs: LayoutInputs, sources: Sources, changes: Changes) -> DeviceMergeResult? {
            // A registry the last layout changed is not the one it would be given again.
            guard let positions, layout.keepsRegistry,
                  let changedHA = changes.homeAssistant, let changedMi = changes.xiaomiCloud,
                  inputs == self.inputs,
                  keepsShapes(.homeAssistant, in: sources, changed: changedHA),
                  keepsShapes(.xiaomiCloud, in: sources, changed: changedMi) else { return nil }
            var changedPositions: [Int] = []
            for (changed, cards) in [(changedHA, haCards), (changedMi, miCards)] {
                // A device that lost its card, or shows none, fills nothing.
                for card in changed.compactMap({ cards[$0] }).map({ layout.cards[$0] }) {
                    let content = Self.content(of: card, in: sources)
                    guard let position = positions[card.id],
                          content.device.hasSamePlacement(as: home.devices[position]) else { return nil }
                    changedPositions.append(position)
                    home.devices[position] = content.device
                    routes[card.id] = content.route
                    if let reading = content.device.environmentReading {
                        guard let readingPosition = readingPositions[card.id] else { return nil }
                        home.environmentReadings[readingPosition] = reading
                    }
                }
            }
            groups.reconcile(&home, changed: changedPositions)
            let last = self.sources
            // The same inputs, in the copy the next merge is likely to be given again.
            self.inputs = inputs
            self.sources = sources
            refills += 1
            fillTables(after: last, captureChanges: changes)
            return result()
        }

        fileprivate func result() -> DeviceMergeResult {
            DeviceMergeResult(
                home: home,
                routes: routes,
                canonical: layout.canonical,
                rooms: layout.rooms,
                haCanonicalIDs: layout.haCanonicalIDs,
                miCanonicalIDs: layout.miCanonicalIDs
            )
        }

        private static func content(of card: Layout.Card, in sources: Sources) -> (device: SmartDevice, route: DeviceMergeRoute) {
            let source = sources.device(card.winner)
            let device = SmartDevice(
                id: card.id,
                name: card.name,
                roomId: card.roomId,
                roomName: card.roomName,
                model: card.model,
                isOnline: source.isOnline,
                kind: source.kind,
                isSharedHome: source.isSharedHome,
                accountId: card.accountId,
                accountLabel: card.accountLabel,
                telemetryStale: source.telemetryStale,
                auxiliarySafetyObservations: source.auxiliarySafetyObservations
            )
            return (device, DeviceMergeRoute(backend: card.winner.backend, sourceDeviceID: source.id, sourceDevice: source))
        }

        /// Everything in the home that is neither a card nor decided by the layout: what the sources
        /// say about themselves, and the tables they keep by their own device ids. `last` is what
        /// the tables were filled from before; a table is filled again only when what it is made
        /// from is not the same.
        private mutating func fillTables(after last: Sources?, captureChanges: Changes? = nil) {
            let homeAssistant = sources.homeAssistant
            let xiaomiCloud = sources.xiaomiCloud
            home.scenes = (homeAssistant?.scenes ?? []) + (xiaomiCloud?.scenes ?? [])
            home.homes = xiaomiCloud?.homes ?? []
            home.accountStatuses = xiaomiCloud?.accountStatuses ?? [:]
            home.freshAccountIds = xiaomiCloud?.freshAccountIds ?? []
            home.miAccountsEpoch = xiaomiCloud?.miAccountsEpoch
            home.closesAwayGap = (homeAssistant?.closesAwayGap ?? true) && (xiaomiCloud?.closesAwayGap ?? true)
            home.isInitialLoadComplete = (homeAssistant?.isInitialLoadComplete ?? true) && (xiaomiCloud?.isInitialLoadComplete ?? true)
            var activeBackends: Set<HomeBackend> = []
            home.homeAssistantScope = nil
            if homeAssistant != nil && sources.haConnected {
                activeBackends.insert(.homeAssistant)
                home.homeAssistantScope = homeAssistant?.homeAssistantScope
            }
            if xiaomiCloud != nil && sources.miConnected { activeBackends.insert(.xiaomiCloud) }
            home.activeBackends = activeBackends
            home.localNetworkBlockedFeatures = (homeAssistant?.localNetworkBlockedFeatures ?? []).union(xiaomiCloud?.localNetworkBlockedFeatures ?? [])

            let lastHA = last?.homeAssistant, lastMi = last?.xiaomiCloud
            if last == nil || homeAssistant?.deviceFacets != lastHA?.deviceFacets || xiaomiCloud?.deviceFacets != lastMi?.deviceFacets
                || (captureChanges?.xiaomiCaptureIndices == nil
                    && xiaomiCloud?.facetPollCapturedEpochs != lastMi?.facetPollCapturedEpochs) {
                fillFacets()
            }
            func updateCaptures(_ backend: HomeBackend, indices: [Int], source: SynthesizedHome?) -> Bool {
                guard let source else { return false }
                let devices = source.devices
                for index in indices {
                    guard devices.indices.contains(index) else { return false }
                    let sourceID = devices[index].id
                    let cardID: String
                    switch backend {
                    case .homeAssistant:
                        cardID = layout.haCanonicalIDs[sourceID] ?? sourceID
                    case .xiaomiCloud:
                        cardID = layout.miCanonicalIDs[sourceID] ?? sourceID
                    default:
                        cardID = sourceID
                    }
                    guard let winner = winners[cardID] else { continue }
                    if backend == .xiaomiCloud, source.deviceFacets[sourceID] != nil,
                       winner.backend == .xiaomiCloud || homeAssistant?.deviceFacets[winner.sourceID] == nil {
                        home.facetPollCapturedEpochs[cardID] = source.facetPollCapturedEpochs[sourceID]
                    }
                    if winner.backend == backend, winner.sourceID == sourceID {
                        home.devicePollCapturedEpochs[cardID] = source.devicePollCapturedEpochs[sourceID]
                    }
                }
                return true
            }

            let canUpdateHACaptures = captureChanges?.homeAssistantCaptureIndices.map {
                updateCaptures(.homeAssistant, indices: $0, source: homeAssistant)
            } ?? false
            let canUpdateMiCaptures = captureChanges?.xiaomiCaptureIndices.map {
                updateCaptures(.xiaomiCloud, indices: $0, source: xiaomiCloud)
            } ?? false
            let needsFullCaptureUpdate = last == nil
                || (!canUpdateHACaptures && homeAssistant?.devicePollCapturedEpochs != lastHA?.devicePollCapturedEpochs)
                || (!canUpdateMiCaptures && xiaomiCloud?.devicePollCapturedEpochs != lastMi?.devicePollCapturedEpochs)
            if needsFullCaptureUpdate {
                let haCaptures = homeAssistant?.devicePollCapturedEpochs, miCaptures = xiaomiCloud?.devicePollCapturedEpochs
                var captures: [String: ContinuousClock.Instant] = [:]
                captures.reserveCapacity(winners.count)
                for (id, winner) in winners {
                    captures[id] = (winner.backend == .homeAssistant ? haCaptures : miCaptures)?[winner.sourceID]
                }
                home.devicePollCapturedEpochs = captures
            }
            if last == nil || xiaomiCloud?.deviceTransportDiagnostics != lastMi?.deviceTransportDiagnostics {
                var diagnostics: [String: DeviceTransportDiagnostics] = [:]
                for (sourceID, diag) in xiaomiCloud?.deviceTransportDiagnostics ?? [:] {
                    let cardID = layout.miCanonicalIDs[sourceID] ?? sourceID
                    if layout.deviceBackends[cardID] == .xiaomiCloud { diagnostics[cardID] = diag }
                }
                home.deviceTransportDiagnostics = diagnostics
            }
        }

        /// Facets arrive keyed by each source's own device id. Translate both sides to the merged
        /// card id, then keep the winning source's rows. The other source is a fallback because a
        /// facet write is routed by `FacetTarget` (MIoT property vs HA entity), not by card source.
        private mutating func fillFacets() {
            let xiaomiCloud = sources.xiaomiCloud
            var haFacets: [String: [FacetControl]] = [:]
            haFacets.reserveCapacity(sources.homeAssistant?.deviceFacets.count ?? 0)
            for (sourceID, controls) in sources.homeAssistant?.deviceFacets ?? [:] {
                let cardID = layout.haCanonicalIDs[sourceID] ?? sourceID
                guard layout.deviceBackends[cardID] != nil else { continue }
                haFacets[cardID] = controls
            }
            var miFacets: [String: [FacetControl]] = [:]
            var miFacetCaptures: [String: ContinuousClock.Instant] = [:]
            miFacets.reserveCapacity(xiaomiCloud?.deviceFacets.count ?? 0)
            for (sourceID, controls) in xiaomiCloud?.deviceFacets ?? [:] {
                let cardID = layout.miCanonicalIDs[sourceID] ?? sourceID
                guard layout.deviceBackends[cardID] != nil else { continue }
                miFacets[cardID] = controls
                miFacetCaptures[cardID] = xiaomiCloud?.facetPollCapturedEpochs[sourceID]
            }
            var mergedFacets: [String: [FacetControl]] = [:]
            var facetCaptures: [String: ContinuousClock.Instant] = [:]
            mergedFacets.reserveCapacity(haFacets.count + miFacets.count)
            for (id, winner) in winners {
                let isHA = winner.backend == .homeAssistant
                if let preferred = isHA ? haFacets[id] ?? miFacets[id] : miFacets[id] ?? haFacets[id], !preferred.isEmpty {
                    mergedFacets[id] = preferred
                }
                if !isHA || haFacets[id] == nil { facetCaptures[id] = miFacetCaptures[id] }
            }
            home.deviceFacets = mergedFacets
            home.facetPollCapturedEpochs = facetCaptures
        }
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

    /// One source device as `layout` sees it: where it is in its source's home, and its shape.
    fileprivate struct Candidate: Sendable {
        let backend: HomeBackend
        let index: Int
        var shape: Shape
        var identity: DeviceSourceIdentity? { shape.identity }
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
            miCandidates.enumerated().map { ($0.element.shape.id, $0.offset) },
            uniquingKeysWith: { first, _ in first }
        )
        let haIndexForMi = Dictionary(
            pairing.miIndexForHA.map { ($0.value, $0.key) },
            uniquingKeysWith: { first, _ in first }
        )

        for (haIndex, miIndex) in pairing.miIndexForHA {
            let groupMiDevice = miCandidates[miIndex].shape
            guard !groupMiDevice.telemetryStale,
                  groupMiDevice.id.hasPrefix("group."),
                  let memberMiIDs = memberMiIDsByGroup[groupMiDevice.id],
                  !memberMiIDs.isEmpty else { continue }

            var haLightMembers: [(isOnline: Bool, isOn: Bool)] = []
            var miLightMembers: [(isOnline: Bool, isOn: Bool)] = []
            for memberMiID in memberMiIDs {
                guard let miMemberIdx = miIndexByID[memberMiID] else { continue }
                let miMember = miCandidates[miMemberIdx].shape
                if !miMember.telemetryStale, let isOn = miMember.lightIsOn {
                    miLightMembers.append((miMember.isOnline, isOn))
                }
                if let haMemberIdx = haIndexForMi[miMemberIdx],
                   let isOn = haCandidates[haMemberIdx].shape.lightIsOn {
                    haLightMembers.append((haCandidates[haMemberIdx].shape.isOnline, isOn))
                }
            }

            if !haLightMembers.isEmpty {
                haCandidates[haIndex].shape.apply(
                    DeviceSynthesizer.lightGroupVerdict(memberStates: haLightMembers)
                )
            }
            if !groupMiDevice.isOnline,
               !miLightMembers.isEmpty,
               miLightMembers.allSatisfy({ !$0.isOnline }) {
                haCandidates[haIndex].shape.apply(.offlineAndOff)
            } else if haLightMembers.isEmpty,
                      groupMiDevice.lightIsOn == false,
                      !miLightMembers.isEmpty,
                      miLightMembers.filter(\.isOnline).allSatisfy({ !$0.isOn }) {
                haCandidates[haIndex].shape.apply(
                    DeviceSynthesizer.lightGroupVerdict(memberStates: miLightMembers)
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

    private static func preferredCandidate(homeAssistant: Candidate, xiaomiCloud: Candidate) -> Candidate {
        let ha = homeAssistant.shape
        let mi = xiaomiCloud.shape
        let haFreshOnline = ha.isOnline && !ha.telemetryStale
        let miFreshOnline = mi.isOnline && !mi.telemetryStale
        if haFreshOnline != miFreshOnline { return haFreshOnline ? homeAssistant : xiaomiCloud }
        if ha.isOnline != mi.isOnline { return ha.isOnline ? homeAssistant : xiaomiCloud }
        // The appliance shape carries the water heater's mode, fault and remaining time. When the
        // other source only knows it as a generic climate card, keep the appliance card.
        if mi.kindTag == .appliance, ha.kindTag == .climate { return xiaomiCloud }
        if ha.kindTag == .appliance, mi.kindTag == .climate { return homeAssistant }
        // A camera card with live view (Home Assistant stream/snapshot) wins over a power-only
        // Mi cloud copy so the Mi source never displaces the HA live card.
        if ha.hasLiveView != mi.hasLiveView { return ha.hasLiveView ? homeAssistant : xiaomiCloud }
        if ha.capabilityScore != mi.capabilityScore {
            return ha.capabilityScore > mi.capabilityScore ? homeAssistant : xiaomiCloud
        }
        return homeAssistant
    }

    /// True for a camera this source can open a live view for; false for anything else.
    /// Mi cloud cameras never provide live video; Home Assistant requires a stream or snapshot.
    static func hasLiveView(_ device: SmartDevice, backend: HomeBackend) -> Bool {
        guard backend != .xiaomiCloud, case .camera(let spec) = device.kind else { return false }
        return spec.supportsLiveView
    }

    /// The winner's name, model, room and account, with the other side's where the winner has none.
    private static func mergedShape(for card: Card) -> Shape {
        var winner = card.winner.shape
        if let other = card.other?.shape {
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
                let isFresh = candidate.shape.isOnline && !candidate.shape.telemetryStale
                for did in identity.dids {
                    allByDID[did, default: []].append(idx)
                    if isFresh { freshByDID[did, default: []].append(idx) }
                }
                if candidate.shape.isCurtain {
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
            "pair:\(homeAssistant.shape.id)|\(xiaomiCloud.shape.id)",
            "ha:\(homeAssistant.shape.id)",
            "mi:\(xiaomiCloud.shape.id)",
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
            keys.append("ha:\(candidate.shape.id)")
        case .xiaomiCloud:
            keys.append("mi:\(candidate.shape.id)")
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

    private static func roomIdentities(
        rooms: [RoomArea],
        shapes: [Shape]
    ) -> [(key: String, id: String, displayName: String)] {
        var seen: Set<String> = []
        var identities: [(key: String, id: String, displayName: String)] = []
        func record(_ name: String, id: String) {
            let key = DeviceIdentityNormalizer.normalizedRoomName(name)
            guard !key.isEmpty, seen.insert(key).inserted else { return }
            identities.append((key: key, id: id, displayName: DeviceSynthesizer.normalizeRoomName(name)))
        }
        for room in rooms { record(room.name, id: room.id) }
        for device in shapes { record(device.roomName, id: device.roomId) }
        return identities
    }
}

extension DeviceDeduplicator.Shape {
    /// What a light group's members say about the group card, as `reconcileLightGroupDevice` applies
    /// it to the card itself.
    fileprivate mutating func apply(_ verdict: DeviceSynthesizer.LightGroupVerdict) {
        switch verdict {
        case .keep: break
        case .off: if lightIsOn == true { lightIsOn = false }
        case .offlineAndOff:
            isOnline = false
            if lightIsOn != nil { lightIsOn = false }
        }
    }
}
