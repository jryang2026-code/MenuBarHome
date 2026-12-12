import Foundation

// Keyboard navigation, favorites, and visibility state (#48).
extension HomeStore {
    // MARK: - Keyboard Navigation & Quick Number Shortcuts

    public func selectQuickIndex(_ oneBasedIndex: Int) {
        guard oneBasedIndex > 0 else { return }
        let list = orderedVisibleDevices
        guard oneBasedIndex <= list.count else { return }
        togglePrimary(list[oneBasedIndex - 1])
    }

    public func moveFocus(delta: Int, in orderedIds: [String]? = nil) {
        let list = resolvedNavigationDevices(orderedIds)
        guard !list.isEmpty else {
            focusedDeviceId = nil
            return
        }
        guard let currentId = focusedDeviceId,
              let curIdx = list.firstIndex(where: { $0.id == currentId }) else {
            focusedDeviceId = delta >= 0 ? list.first?.id : list.last?.id
            return
        }
        let nextIdx = (curIdx + delta % list.count + list.count) % list.count
        focusedDeviceId = list[nextIdx].id
    }

    public func toggleFocusedDevice(in orderedIds: [String]? = nil) {
        let list = resolvedNavigationDevices(orderedIds)
        guard !list.isEmpty else { return }
        let target: SmartDevice
        if let fid = focusedDeviceId, let dev = list.first(where: { $0.id == fid }) {
            target = dev
        } else if let first = list.first {
            focusedDeviceId = first.id
            target = first
        } else {
            return
        }
        if target.isLocalLightGroup {
            _ = toggleLocalLightGroupPower(target.id)
        } else {
            _ = togglePrimary(target)
        }
    }

    private func resolvedNavigationDevices(_ orderedIds: [String]?) -> [SmartDevice] {
        guard let orderedIds else { return orderedVisibleDevices }
        let byId = Dictionary(visibleDevices.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var seen = Set<String>()
        return orderedIds.compactMap { id in
            guard seen.insert(id).inserted else { return nil }
            if let dev = byId[id] { return dev }
            if let group = localLightGroup(id: id) {
                return localLightGroupCardDevice(for: group)
            }
            return nil
        }
    }

    public func adjustFocusedDevice(delta: Int) {
        guard let fid = focusedDeviceId else { return }
        if let group = localLightGroup(id: fid) {
            let state = localLightGroupState(for: group)
            if expandedDeviceId != group.id {
                if delta > 0 && state.isAvailable {
                    expandedDeviceId = group.id
                }
                return
            }
            if state.supportsBrightness {
                let current = state.brightnessPercent ?? (state.isOn ? 80 : 0)
                let next = max(1, min(100, current + delta * 10))
                setLocalLightGroupBrightness(group.id, percent: next)
            } else if delta < 0 {
                expandedDeviceId = nil
            }
            return
        }
        guard let dev = devices.first(where: { $0.id == fid }) else { return }

        if expandedDeviceId != dev.id {
            let isSensor: Bool
            if case .sensor = dev.kind { isSensor = true } else { isSensor = false }
            let canExpand = isSensor || hasDetailDrawer(for: dev)
            if delta > 0 && canExpand {
                expandedDeviceId = dev.id
            }
            return
        }

        switch dev.kind {
        case .light(let s) where s.brightnessWritable:
            let current = s.brightnessPercent ?? (s.isOn ? 80 : 0)
            let next = max(1, min(100, current + delta * 10))
            setLightBrightness(dev.id, percent: next)
        case .climate(let s) where s.temperatureWritable:
            stepClimateTemperature(dev.id, delta: Double(delta) * 1.0)
        case .speaker(let s):
            setSpeakerVolume(dev.id, percent: max(0, min(100, s.volumePercent + delta * 10)))
        case .tv(let s) where s.volumeWritable:
            setSpeakerVolume(dev.id, percent: max(0, min(100, s.volumePercent + delta * 10)))
        case .cover(let s) where s.positionWritable:
            guard let current = s.positionPercent else { return }
            setCoverPosition(dev.id, percent: max(0, min(100, current + delta * 10)))
        default:
            if delta < 0 {
                expandedDeviceId = nil
            }
        }
    }

    public var selectedRoomId: String? {
        if case .room(let id) = listCut { return id }
        return nil
    }

    /// The room whose devices the panel is showing, if any. Bare-category commands target it (#273).
    public var panelRoomName: String? {
        guard let id = selectedRoomId else { return nil }
        return rooms.first { $0.id == id }?.name ?? devices.first { $0.roomId == id }?.roomName
    }

    /// The panel's room with its identity, so a bare-category command cannot cross into another
    /// account's room that shares the display name (#273, ADR-0010).
    public var panelRoom: BareCategoryCommand.Room? {
        guard let id = selectedRoomId, let name = panelRoomName else { return nil }
        return BareCategoryCommand.Room(id: id, name: name)
    }

    @discardableResult
    public func selectRoom(_ roomId: String?) -> Bool {
        let next: DeviceListCut = roomId.map(DeviceListCut.room) ?? .all
        guard listCut != next else { return false }
        listCut = next
        return true
    }

    public func selectKind(_ tag: DeviceKindTag) {
        guard listCut != .kind(tag) else { return }
        listCut = .kind(tag)
    }

    public func toggleActiveFilter() {
        listCut = listCut == .active ? .all : .active
    }

    /// Cycles the room filter (nil = All, then each room). `order` is the display order the panel
    /// shows; ids that no longer match a room are ignored, and without `order` the provider order
    /// is used. Keeping one implementation means Tab follows the visible pills.
    public func cycleRoom(delta: Int = 1, order: [String]? = nil) {
        let known = Set(rooms.map(\.id))
        var seen = Set<String>()
        let ids = (order ?? rooms.map(\.id)).filter { known.contains($0) && seen.insert($0).inserted }
        let options: [String?] = [nil] + ids
        guard options.count > 1 else { return }
        let curIdx = options.firstIndex(where: { $0 == selectedRoomId }) ?? 0
        let nextIdx = (curIdx + delta + options.count) % options.count
        selectRoom(options[nextIdx])
    }

    // MARK: - User Actions & Optimistic State Mutations

    public func toggleFavorite(_ deviceId: String) {
        if favoriteDeviceIds.contains(deviceId) {
            favoriteDeviceIds.remove(deviceId)
            favoriteOrder.removeAll { $0 == deviceId }
        } else {
            favoriteDeviceIds.insert(deviceId)
            if !favoriteOrder.contains(deviceId) {
                favoriteOrder.append(deviceId)
            }
        }
    }

    public func moveFavorite(deviceId: String, direction: Int) {
        let visibleGroupFavs = visibleLocalLightGroups
            .filter { favoriteDeviceIds.contains($0.id) }
            .map { localLightGroupCardDevice(for: $0) }
        let combinedFavs = favoriteDevices + visibleGroupFavs
        let orderIndex = Dictionary(favoriteOrder.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let visibleIds = combinedFavs.enumerated().sorted { lhs, rhs in
            let ia = orderIndex[lhs.element.id] ?? Int.max
            let ib = orderIndex[rhs.element.id] ?? Int.max
            if ia != ib { return ia < ib }
            return lhs.offset < rhs.offset
        }.map(\.element.id)
        guard let visibleIdx = visibleIds.firstIndex(of: deviceId) else { return }
        let targetVisibleIdx = visibleIdx + direction
        guard visibleIds.indices.contains(targetVisibleIdx) else { return }
        let neighborId = visibleIds[targetVisibleIdx]

        var allIds: [String] = []
        var seen = Set<String>()
        for id in favoriteOrder where favoriteDeviceIds.contains(id) && seen.insert(id).inserted {
            allIds.append(id)
        }
        for id in (devices.map(\.id) + localLightGroups.map(\.id)) where favoriteDeviceIds.contains(id) && seen.insert(id).inserted {
            allIds.append(id)
        }
        guard allIds.contains(deviceId), allIds.contains(neighborId) else { return }
        allIds.removeAll { $0 == deviceId }
        guard let neighborIdx = allIds.firstIndex(of: neighborId) else { return }
        allIds.insert(deviceId, at: direction > 0 ? neighborIdx + 1 : neighborIdx)
        favoriteOrder = allIds
    }

    public func hideDevice(_ deviceId: String) {
        hiddenDeviceIds.insert(deviceId)
        if expandedDeviceId == deviceId {
            expandedDeviceId = nil
        }
        if focusedDeviceId == deviceId {
            focusedDeviceId = nil
        }
    }

    public func unhideDevice(_ deviceId: String) {
        hiddenDeviceIds.remove(deviceId)
    }

    public func toggleExpanded(_ deviceId: String) {
        if expandedDeviceId == deviceId {
            expandedDeviceId = nil
            return
        }
        if let group = localLightGroup(id: deviceId) {
            expandedDeviceId = localLightGroupState(for: group).isAvailable ? deviceId : nil
            return
        }
        if let device = devices.first(where: { $0.id == deviceId }), !device.isOnline {
            expandedDeviceId = nil
            return
        }
        expandedDeviceId = deviceId
    }
}
