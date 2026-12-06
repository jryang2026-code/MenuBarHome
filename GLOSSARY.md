# MenuBarHome Glossary

双端智能家居控制中心统一领域词表；代码、Issue、PR 与测试按正名沟通，避免同义词混用。

## 核心领域实体

- **SmartDevice**：面板展示与操控的最小逻辑设备，由同一物理设备的 HA 实体或 MIoT 服务聚合而成。_Avoid_: Entity、Widget、Accessory
- **RawEntity**：数据源单点寻址接口（HA `light.*`/`sensor.*` 或 `miot:<did>:<siid>`），仅在同步/控制边界使用。_Avoid_: Device、Card
- **DeviceSynthesis**：将 HA 注册表/状态或米家设备/MIoT 属性纯函数折叠为 `SmartDevice` 与 `EnvironmentReading`。_Avoid_: Data mapping、Parsing
- **HomeBackend**：驱动 `HomeStore` 的底层数据源（双端支持 HA、米家单/多账号、双源合并、演示模式及局域网 miIO UDP 54321）。_Avoid_: Server type、Mode
- **HomeBackendDescriptor**：为 `HomeBackend` 枚举提供显示名、配置态与工厂的穷尽描述表（ADR-0020），非运行时插件。_Avoid_: Plugin、Registry
- **LocalNetworkEndpoint**：不离开本机/家庭网的地址（回环、私网/Tailscale、`.local`/`.lan`/`.home.arpa`/`.internal`、单段主机名，ccTLD/`xn--` 除外）；凭据仅发 HTTPS 或局域网，其余 HTTP HA 须逐一明文确认并双端 DNS 校验。_Avoid_: Intranet、Trusted host
- **DeviceDeduplication**：双源同时生效时按硬件标识或同房唯一同款/同名合并，按「在线→可控分→同分 HA 优先」选主源，身份/墓碑落盘 `CanonicalDeviceRegistry`。_Avoid_: Cloud sync、Entity bridge
- **deviceBackends**：合并后记录每张卡片当前驱动源的映射（演示模式为空）。_Avoid_: activeBackends、pinnedDeviceSources
- **MiSession**：扫码写入钥匙串/凭据管理器的 `userId`/`ssecurity`/`serviceToken`/区域凭据，用于签名与 RC4 传输加密（非端到端）。_Avoid_: Token、Cookie、End-to-end encryption
- **MiAccount**：单区域 + `userId` 标识的一组小米账号凭据，支持多账号聚合。_Avoid_: Session、Profile、Home
- **MiotSpec**：`miot-spec.org` 的 `siid/piid/aiid` 元数据，按 `released > omitted > preview > debug` 缓存，叠加翻译与 `Shared/specPatches.json`。_Avoid_: Schema、Profile
- **MiotFacet**：按格式与读写权限自动合成的辅助控件（带风险与高价值标记，规则在 `deviceProfiles.json`）。_Avoid_: Widget、Generic control
- **MoreSettings**：详情抽屉内的 `FacetControl` 辅助控件区（高价值在前、其余折叠、高风险写须授权）。_Avoid_: Advanced panel、Extra controls
- **RoomArea**：以 HA 区域或米家房间为准归一化的物理空间。_Avoid_: Zone、Group
- **CoverDevice**：开合类设备（窗帘、开窗器[开确认]、车库/大门[开关均确认]、晾衣架）；多轨按服务拆卡。_Avoid_: Window / Curtain（总称）
- **HumidifierSpec**：加湿器卡片规格（电源、模式、目标/当前湿度）。_Avoid_: Humidifier fan
- **ValveSpec**：水/气阀卡片规格，开启须确认，默认不入「全关」。_Avoid_: Switch card
- **ApplianceDevice**：热水器、洗烘/洗碗机、浴霸与油烟机共用的规格驱动家电卡（`ApplianceSpec`）。_Avoid_: Washer card、Kitchen appliance
- **GenericSpec / ClassicDeviceCardView**：通用兜底卡（至多 2 读数 + 低风险开关/只读 + 告警标红），不入「全关」。_Avoid_: Unsupported card、Fallback tile
- **DeviceProfiles.Override**：`deviceProfiles.json` `overrides` 中的通配符/家族级覆盖规则（主读数、高亮、投喂、告警词表）。_Avoid_: Model table、Hardcoded card
- **FeedAction**：鱼缸/喂食器 `pet-food-out` 按份投喂，确认后直接下发、不进撤销。_Avoid_: Snack button、Quick feed
- **HomeOption**：小米账号下由 `homeroom/gethome` 返回的独立家庭空间。_Avoid_: Workspace、Account
- **splitParentDid / trackID**：多键开关（`<parentDid>.s2`）与双轨窗帘拆出的独立子卡，隐藏父面板、以父 `did`+子 `siid` 寻址。_Avoid_: Sub-entity、Virtual plug
- **EnvironmentReading**：按「独立传感器→净化器→空调室温」提取的实时温湿度。_Avoid_: Weather、Telemetry

## 控制、状态与界面

- **Scene**：HA `scene.*`/`script.*` 或米家手动场景一键触发，面板只触发不编排。_Avoid_: Automation、Macro
- **QuickAction**：按类别聚合的一键批量控制，附撤销横幅（1–2 台 10s，3+ 台 15s）。_Avoid_: Local scene、Custom script
- **allOffTargets**：视图内开启且允许「全关」的设备集（插座/扫地机/家电/阀门默认不入并可单设覆盖；开合类/摄像机/通用卡永不入）。_Avoid_: All devices
- **DeviceListCut**：内存态筛选（全部/单房/单类型），不落盘且不改房间计数基准。_Avoid_: IntentDeviceCategory、Persistent filter
- **IntentPlan**：`LocalIntentParser` 解析自然语言生成的 `[DeviceIntent]` 与回复。_Avoid_: Prompt output、Action script
- **BareCategoryCommand**：仅含类别与动作的指令（按状态、当前房间与最近常用收敛；无界面歧义不执行）。_Avoid_: Ambiguous command、Whole-home command
- **SourceEpoch**：Windows `sourceEpoch.ts` 三级级联失效代际（`source`⊃`home`⊃`localWrite`）与 `SyncRunToken`，配合双端乐观写保护防旧快照回弹。_Avoid_: 裸 revision、`invalidateSourceControl`
- **ActiveDevice**：在线且运行中的受控设备（不含冰箱、待机电视、纯传感器与已开开合设备）。_Avoid_: Online device
- **CompactTile**：双列紧凑网格卡片，展开抽屉时瞬时扩为整行。_Avoid_: Mini card、Widget
- **ActivityStackView**：头部折叠通知中心（最多露 3 层：提醒、主动守护、门铃），切后端清空本机告警。_Avoid_: Reminder cycle、Toast
- **TransientStackView**：底部共用撤销与 Toast 浮层，悬停展开并暂停撤销倒计时。_Avoid_: Activity feed、Single banner
- **SafetyAlert**：双端主动守护原生风险通知（高功率/空调长开、低电量、星标离线、传感器边沿告警；危险期图标变红）。_Avoid_: Alarm、Push notification
- **RecentlyUsed**：基于纯频次与最近时间的 Top-4 常用操作（`UserHabitMemory`；Windows 内部沿用 `currentProactiveSuggestions` 函数名，新命名统一 `RecentlyUsed`）。_Avoid_: Static shortcut、ProactiveSuggestion
- **pendingSuggestions**：Windows 命令栏待点击计划/确认芯片（`bare:on`/`off`、`confirm:*`）。_Avoid_: RecentlyUsed、assistantSuggestions
- **LightGroupFold**：开启 `hideGroupedLights` 时隐藏归属米家云端 `group.*` 灯组的单灯（搜索/场景/全关仍计入）。_Avoid_: Room grouping
- **LocalLightGroup**：仅存本机偏好的虚拟灯组（`localgroup:`，2–12 盏 `.light` 或已标灯开关，可跨源/跨房混组），不回写远端、不注入 `HomeStore.devices`/`allOffTargets`/场景。_Avoid_: `LightGroupFold`
- **RoomOrderDraft**：房间/类型排序草稿，隐式退出落盘，`Esc`/取消回滚。_Avoid_: Room order、Layout edit
- **PanelEditMode**：唯一三态编辑态（`none`/`deviceLayout`/`roomOrder`）。_Avoid_: isEditingLayout / isEditingRooms
- **ClassicTileSurface**：经典面板扁平中性填充 + 细描边表面令牌。_Avoid_: Platter、Card background
- **Specular Rim**：控件内缘细描边（macOS `classicSpecularRim`/`specularRim`；Windows `.cc-rim`）。_Avoid_: Border、Hairline
- **ViewPreference**：仅存本机的置顶、排序、尺寸、隐藏与几何偏好，不回写远端。_Avoid_: Device config、Profile
- **NativeBackdrop**：Windows DWM Mica（设置窗）/ TransientAcrylic（主面板）原生背景（`data-native-backdrop`）。_Avoid_: 玻璃皮、壁纸透出
- **AssistantDiffPreview**：本地口令涉 ≥2 台设备或任一高风险设备时的内联「当前→目标」确认卡。_Avoid_: Toast
- **MediaPlaybackState**：HA `media_player.*`、小米电视/音箱共享四维播放态（含同源封面代理与 2s `MediaSeekGuard`），仅协议上报 `canSeek`+`duration`+`position` 时可拖拽进度。_Avoid_: Fake progress bar、Player widget
