import Foundation

// Menu-bar metrics and the derived device lists the panel renders (#48).
extension HomeStore {
    // MARK: - Computed Views of State

    public var activeDeviceCount: Int {
        let hidden = hiddenDeviceIds
        return devices.count { !hidden.contains($0.id) && DeviceListCut.active.matches($0) }
    }

    public var onlineDeviceCount: Int {
        devices.count(where: \.isOnline)
    }

    public var homeSummary: HomeSummary {
        let _ = switchLightMarksRevision
        let candidates = devices.filter { !hiddenDeviceIds.contains($0.id) }
        let markedSwitches = SwitchLightMarks.load(defaults: userDefaults)
        let lightSwitches = markedSwitches.isEmpty
            ? Set<String>()
            : Set(candidates.compactMap { markedSwitches.contains($0.id) ? $0.id : nil })
        return HomeSummary.compute(
            devices: candidates,
            alerts: recentSafetyAlerts.map(\.alert),
            lightMarkedSwitchIds: lightSwitches
        )
    }

    public var totalPowerWatts: Double {
        devices.reduce(0.0) { acc, dev in
            guard dev.isOnline, case .plug(let s) = dev.kind, s.isOn, s.countsInTotalPower else { return acc }
            return acc + (s.powerWatts ?? 0)
        }
    }

    public var availableMenuBarOptions: [MenuBarMetricOption] {
        let _ = effectiveLanguage
        var opts: [MenuBarMetricOption] = [
            MenuBarMetricOption(id: "auto:primary", title: L10n.tr("自动（第一个温度传感器）", "Auto (First Temp Sensor)"))
        ]
        let readings = environmentReadings.filter { $0.temperature != nil }
        for env in sortedByRoom(readings, roomName: \.roomName) {
            let place = Self.roomQualifiedLabel(env.label, room: env.roomName)
            opts.append(MenuBarMetricOption(id: "temp:\(env.id)", title: L10n.tr("\(place) · 温度", "\(place) · Temp")))
            if env.humidity != nil {
                opts.append(MenuBarMetricOption(id: "temp_hum:\(env.id)", title: L10n.tr("\(place) · 温湿度", "\(place) · Temp & Humidity")))
            }
        }
        opts.append(MenuBarMetricOption(id: "power:total", title: L10n.tr("全屋实时总功率 (W)", "Total Home Power (W)")))
        // Every metered device on its own, mains breakers included: they stay out of the total
        // above, so this is the only way to show a whole-home meter's reading (#331).
        for dev in sortedByRoom(devices.filter { Self.livePowerWatts($0) != nil }, roomName: \.roomName) {
            let place = Self.roomQualifiedLabel(dev.name, room: dev.roomName)
            opts.append(MenuBarMetricOption(id: "power:\(dev.id)", title: L10n.tr("\(place) · 功率", "\(place) · Power")))
        }
        opts.append(MenuBarMetricOption(id: "active:count", title: L10n.tr("开启设备数量", "Active Device Count")))
        opts.append(MenuBarMetricOption(id: "icon:only", title: L10n.tr("仅显示图标", "Icon Only")))
        return opts
    }

    /// Sensor readings (temp / humidity) and switchable devices available to pin in the menu bar.
    public var availablePinnedMenuBarOptions: [MenuBarMetricOption] {
        let _ = effectiveLanguage
        var opts: [MenuBarMetricOption] = []
        for env in sortedByRoom(environmentReadings, roomName: \.roomName) {
            let place = Self.roomQualifiedLabel(env.label, room: env.roomName)
            if env.temperature != nil {
                opts.append(MenuBarMetricOption(id: "temp:\(env.id)", title: L10n.tr("\(place) · 温度", "\(place) · Temp")))
            }
            if env.humidity != nil {
                opts.append(MenuBarMetricOption(id: "hum:\(env.id)", title: L10n.tr("\(place) · 湿度", "\(place) · Humidity")))
            }
            if env.temperature != nil && env.humidity != nil {
                opts.append(MenuBarMetricOption(id: "temp_hum:\(env.id)", title: L10n.tr("\(place) · 温湿度", "\(place) · Temp & Humidity")))
            }
        }
        for dev in sortedByRoom(devices.filter(\.isPinnableMenuBarSwitch), roomName: \.roomName) {
            let place = Self.roomQualifiedLabel(dev.name, room: dev.roomName)
            opts.append(MenuBarMetricOption(id: "switch:\(dev.id)", title: L10n.tr("\(place) · 开关状态", "\(place) · On/Off")))
        }
        return opts
    }

    /// Updates one pinned readout slot (0 or 1). Passing an empty string clears that slot.
    public func setMenuBarPinnedReadout(_ targetId: String, at slot: Int) {
        guard slot >= 0, slot < MenuBarPinnedReadout.maxPinnedCount else { return }
        var next = menuBarPinnedReadouts
        let trimmed = targetId.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            if slot < next.count {
                next.remove(at: slot)
            }
        } else if slot < next.count {
            next[slot] = trimmed
        } else {
            next.append(trimmed)
        }
        menuBarPinnedReadouts = MenuBarPinnedReadout.normalize(next)
    }

    /// `房间 · 设备`, or just the room when the device carries no name of its own (a cleared
    /// sensor name already falls back to the room).
    static func roomQualifiedLabel(_ label: String, room: String) -> String {
        let label = label.trimmingCharacters(in: .whitespaces)
        let room = room.trimmingCharacters(in: .whitespaces)
        if room.isEmpty { return label }
        if label.isEmpty || label == room { return room }
        return "\(room) · \(label)"
    }

    /// The live reading of an online plug or meter; nil when it is offline or reports no power.
    /// A switched-off plug draws nothing, matching how `totalPowerWatts` ignores a stale reading.
    static func livePowerWatts(_ device: SmartDevice) -> Double? {
        guard device.isOnline, case .plug(let spec) = device.kind, let watts = spec.powerWatts else { return nil }
        return spec.isOn ? watts : 0
    }

    /// Stable sort in panel room order; rooms the store does not know go last.
    private func sortedByRoom<T>(_ items: [T], roomName: (T) -> String) -> [T] {
        let ordered = rooms.enumerated()
            .sorted { ($0.element.sortOrder, $0.offset) < ($1.element.sortOrder, $1.offset) }
        var rank: [String: Int] = [:]
        for (index, entry) in ordered.enumerated() where rank[entry.element.name] == nil {
            rank[entry.element.name] = index
        }
        return items.enumerated()
            .sorted { (rank[roomName($0.element)] ?? .max, $0.offset) < (rank[roomName($1.element)] ?? .max, $1.offset) }
            .map(\.element)
    }

    /// The environment reading selected for `menuBarTargetId` (`temp:<id>` / `temp_hum:<id>`),
    /// falling back to the first reading with a temperature, or the first reading overall (#103).
    public var preferredEnvironmentReading: EnvironmentReading? {
        for prefix in ["temp:", "temp_hum:"] where menuBarTargetId.hasPrefix(prefix) {
            let targetId = String(menuBarTargetId.dropFirst(prefix.count))
            if let match = environmentReadings.first(where: { $0.id == targetId && $0.temperature != nil }) {
                return match
            }
        }
        return environmentReadings.first(where: { $0.temperature != nil }) ?? environmentReadings.first
    }

    public var hiddenDevices: [SmartDevice] {
        devices.filter { hiddenDeviceIds.contains($0.id) }
    }

    private func passesVisibility(_ dev: SmartDevice) -> Bool {
        if hiddenDeviceIds.contains(dev.id) { return false }
        if hideOfflineDevices && !dev.isOnline { return false }
        return true
    }

    public var filteredDevices: [SmartDevice] {
        devices.filter { passesVisibility($0) && listCut.matches($0) }
    }

    /// Member device ids hidden because their own light-group card (Mi light group #189 or user-made
    /// local light group with `hideMembers` enabled) is currently on screen. `filteredDevices` keeps
    /// the full set so all-off, scenes, search and assistant targeting still see every member.
    public var foldedDeviceIds: Set<String> {
        foldedDeviceIds(in: filteredDevices, groups: visibleLocalLightGroupStates)
    }

    private func foldedDeviceIds(in filtered: [SmartDevice], groups: [LocalLightGroupState]) -> Set<String> {
        let needsMiFold = hideGroupedLights && !lightGroupOwners.isEmpty
        let needsLocalFold = groups.contains { $0.group.hideMembers && $0.isAvailable }
        guard needsMiFold || needsLocalFold else { return [] }
        var folded: Set<String> = []
        if needsMiFold {
            let listed = Dictionary(filtered.lazy.map { ($0.id, $0.isOnline) }, uniquingKeysWith: { first, _ in first })
            for device in filtered {
                // An offline group card cannot drive its members, so never fold them behind it.
                guard let groupDid = lightGroupOwners[device.id],
                      listed[groupDid] == true else { continue }
                folded.insert(device.id)
            }
        }
        if needsLocalFold {
            let filteredIds = Set(filtered.lazy.map(\.id))
            for state in groups where state.group.hideMembers && state.isAvailable {
                for member in state.members where filteredIds.contains(member.id) {
                    folded.insert(member.id)
                }
            }
        }
        return folded
    }

    /// The panel list: `filteredDevices` with member lights folded into their visible group card.
    public var visibleDevices: [SmartDevice] {
        panelDeviceSnapshot.devices
    }

    public var panelDeviceSnapshot: (devices: [SmartDevice], groups: [LocalLightGroupState]) {
        let filtered = filteredDevices
        let groups = visibleLocalLightGroupStates
        let folded = foldedDeviceIds(in: filtered, groups: groups)
        return (folded.isEmpty ? filtered : filtered.filter { !folded.contains($0.id) }, groups)
    }

    public var kindChips: [DeviceKindTag] {
        var tags = Set(devices.filter(passesVisibility).map { $0.kind.tag })
        if hasAnyVisibleLocalLightGroup { tags.insert(.light) }
        if case .kind(let selected) = listCut { tags.insert(selected) }
        return tags.sorted { $0.rank < $1.rank }
    }

    public var favoriteDevices: [SmartDevice] {
        orderedFavorites(from: visibleDevices)
    }

    public func orderedFavorites(from pool: [SmartDevice]) -> [SmartDevice] {
        let favs = pool.filter { favoriteDeviceIds.contains($0.id) }
        guard !favoriteOrder.isEmpty else { return favs }
        let orderIndex = Dictionary(favoriteOrder.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        return favs.sorted { a, b in
            let ia = orderIndex[a.id] ?? Int.max
            let ib = orderIndex[b.id] ?? Int.max
            if ia != ib { return ia < ib }
            return false
        }
    }

    public var nonFavoriteDevices: [SmartDevice] {
        visibleDevices.filter { !favoriteDeviceIds.contains($0.id) }
    }

    public var orderedVisibleDevices: [SmartDevice] {
        let visible = visibleDevices
        let base = selectedRoomId == nil && !favoriteDeviceIds.isEmpty
            ? orderedFavorites(from: visible) + visible.filter { !favoriteDeviceIds.contains($0.id) }
            : visible
        return base.filter(\.isOnline) + base.filter { !$0.isOnline }
    }

    public func menuBarIconState() -> MenuBarIconState {
        MenuBarIconState.resolve(menuBarIconInput)
    }

    package var menuBarIconInput: MenuBarIconStateInput {
        MenuBarIconStateInput(
            miSessionBlocksControl: miSessionBlocksControl,
            activeDeviceCount: activeDeviceCount,
            hasSafetyAlert: menuBarShowsHazard,
            panelHealth: panelHealth
        )
    }

    public var menuBarSymbolName: String {
        menuBarIconState().symbolName
    }

    public var menuBarText: String? {
        menuBarText(activeCount: nil)
    }

    package func menuBarText(activeCount: Int?) -> String? {
        if deviceValuesAreStale {
            return L10n.tr("可能过期", "Possibly stale")
        }
        if !menuBarPinnedReadouts.isEmpty {
            let _ = effectiveLanguage
            if let pinned = MenuBarPinnedReadout.format(
                pinnedIDs: menuBarPinnedReadouts,
                environmentReadings: environmentReadings,
                devices: devices
            ) {
                return pinned
            }
        }
        let sensorReading = { (prefix: String) -> EnvironmentReading? in
            guard self.menuBarTargetId.hasPrefix(prefix) else { return nil }
            let sensorId = String(self.menuBarTargetId.dropFirst(prefix.count))
            return self.environmentReadings.first(where: { $0.id == sensorId && $0.temperature != nil })
                ?? self.environmentReadings.first(where: { $0.temperature != nil })
                ?? self.environmentReadings.first
        }

        if let env = sensorReading("temp:"), let t = env.temperature {
            return L10n.temperature(t, fractionDigits: 1)
        }
        if let env = sensorReading("temp_hum:"), let t = env.temperature {
            if let h = env.humidity {
                return "\(L10n.temperature(t, fractionDigits: 1)) \(String(format: "%.0f%%", h))"
            }
            return L10n.temperature(t, fractionDigits: 1)
        }
        if menuBarTargetId == "power:total" {
            return String(format: "%.0fW", totalPowerWatts)
        }
        if menuBarTargetId.hasPrefix("power:") {
            // An offline or removed device falls through to the default display, never 0W (#331).
            let deviceId = String(menuBarTargetId.dropFirst("power:".count))
            if let watts = devices.first(where: { $0.id == deviceId }).flatMap(Self.livePowerWatts) {
                return String(format: "%.0fW", watts)
            }
        }
        func countLabel() -> String? {
            let _ = effectiveLanguage
            let count = activeCount ?? activeDeviceCount
            return count > 0 ? L10n.tr("\(count)开", "\(count) On") : nil
        }
        if menuBarTargetId == "active:count" { return countLabel() }
        if menuBarTargetId == "icon:only" {
            return nil
        }

        switch menuBarDisplayMode {
        case .iconOnly:
            return nil
        case .sensorTemperature:
            // No room names: the first reading that actually reports a temperature (#36).
            if let sensor = environmentReadings.first(where: { $0.temperature != nil }),
               let t = sensor.temperature {
                return L10n.temperature(t, fractionDigits: 1)
            }
            return nil
        case .activeCount:
            return countLabel()
        }
    }

    /// The menu-bar label is set to show a number that only a poll can refresh. Decided from the
    /// display preference rather than the current value, so it stays true while a reading is briefly
    /// missing (an offline target, an empty home) and `PollingPolicy` never stretches a label the user
    /// keeps on screen. Mirrors the branches of `menuBarText`, minus "icon only".
    public var menuBarShowsLiveReading: Bool {
        if !menuBarPinnedReadouts.isEmpty,
           MenuBarPinnedReadout.format(
               pinnedIDs: menuBarPinnedReadouts,
               environmentReadings: environmentReadings,
               devices: devices
           ) != nil {
            return true
        }
        if menuBarTargetId.hasPrefix("temp:") || menuBarTargetId.hasPrefix("temp_hum:") { return true }
        if menuBarTargetId.hasPrefix("power:") || menuBarTargetId == "active:count" { return true }
        if menuBarTargetId == "icon:only" { return false }
        return menuBarDisplayMode != .iconOnly
    }
}
