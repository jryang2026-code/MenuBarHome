# 好测试（拦下过真错误）

2026-11-27 至 2026-12-27，在 PR 的 CI 或本机 agent 开发中真的变红、并对应产品代码错误的测试。
清理测试时不要删；改写时要保证“把当时的修复去掉，它仍会变红”。

以后有测试拦下真错误，请加一行；只因机器慢、截图重录或测试自己写错而变红的不算。

| 测试 | 文件 | 拦下了什么 |
|---|---|---|
| Night light undo keeps an effect name that is also an alias | `Tests/MijiaCoreTests/BulkWriteRollbackTests.swift` | 夜灯撤销写错灯效（#695） |
| Night light with nothing undoable removes an older undo banner | 同上 | 旧的撤销提示没有清掉（#695） |
| Issue #660: undo while queued group write waits on predecessor… | `Tests/MijiaCoreTests/LocalLightGroupTests.swift` | 灯组排队写入时撤销，界面和灯不一致（#660） |
| Switching back to a previously visited home restores cached snapshot… | `Tests/MijiaCoreTests/HomeSwitchLagTests.swift` | 切换家庭时的并发漏洞（#602） |
| Multi-account cross-account home switch clears old devices immediately… | 同上 | 同上（#602） |
| A humidifier card carries power, mode, target humidity… | `Tests/MijiaCoreTests/HADomainCardsTests.swift` | HA 加湿器映射错误（#712） |
| Humidifier mode and target humidity write to humidifier.set_mode… | 同上 | 同上（#712） |
| supported_features only gates humidifier modes, never target humidity | 同上 | 同上（#712） |
| A stream-only camera entity offers no sleep control | 同上 | 给不支持的摄像机显示休眠开关 |
| Water heater power needs the ON_OFF feature bit | 同上 | 给不支持的热水器显示电源开关 |
| A range-only thermostat offers no single target temperature | 同上 | 给只支持区间的温控器显示单一目标温度 |
| Opening the panel repeatedly during a slow read… | `Tests/MijiaCoreTests/LaunchAtLoginTests.swift` | 登录项状态重复读取、停在旧状态 |
| The Settings toggle answers for every open before it… | 同上 | 同上 |
| Opening the panel reads the login item without blocking… | 同上 | 同上 |
| Online ordering asks for each device's active state once… | `Tests/MenuBarMijiaAppTests/PanelSplitTilesTests.swift` | 设备排序重复计算 |
| Rapid open and close keeps one live unload… | `Tests/MenuBarMijiaAppTests/PanelLayersAndWarmUnloadTests.swift` | 面板快速开合时卸载错乱 |
| Sharing preference updates each registered window… | `Tests/MenuBarMijiaAppTests/MacOSPrivacyAndHUDTests.swift` | 防截屏设置没有应用到所有窗口 |
| A stream of state changes leaves the home that building it again from nothing gives | `Tests/MijiaCoreTests/HAIncrementalSynthesisTests.swift` | HA 注册表里没有登记的门磁、烟感，状态变了卡片不刷新 |
| A door sensor the entity registry does not list still updates its card | `Tests/MijiaCoreTests/HAHomeSnapshotTests.swift` | 同上 |
| The current merge retries a preference read invalidated before it can choose a card ID | `Tests/MijiaCoreTests/DualSourceIntegrationTests.swift` | 读取偏好期间发生写入时，本次合并仍拿旧偏好选择卡片编号（#739） |
| matches ha_domain_cards.json for humidifiers, water heaters… | `windows/tests/haDomainsAndLocks.test.ts` | HA 设备映射与 macOS 不一致（#712） |
| does not invent fan levels Home Assistant never reported | 同上 | 凭空多出风扇档位 |
| offers power and single-target controls only when Home Assistant supports it | 同上 | 给不支持的设备显示开关 |
| Per-device optimistic write locks & 800ms delayed read-back（整组） | 同上 | 媒体播放状态被旧缓存盖掉 |
| scales HA plug power/energy units… | 同上 | 同一次回归 |
| drops a queued brightness change when a power tap follows it | `windows/tests/localLightGroups.test.ts` | 灯组写入顺序错 |
| finishes waking every light before a later brightness change… | 同上 | 同上 |
| supports skip without forcing demo… | `windows/tests/firstRunOnboarding.test.ts` | 退出演示后没恢复原模式 |
| keeps the guide open after Xiaomi login… | 同上 | 登录米家后引导提前关闭 |
| degrades only the Xiaomi source in dual mode… (#697) | `windows/tests/w3AccountsDualDiag.test.ts` | 单账号被拒时整体状态显示错（#697） |
| degrades the footer right away… (#697) | 同上 | 同上（#697） |
| keeps each kind's own range, rounding, fallback, label and tone | `windows/tests/liquidSliderAndUpperStack.test.ts` | 合并滑杆时丢了标签 |
