# 米家用户高频痛点与桌面端需求调研（对照 MenuBarHome 1.5.1）

> **调研日期**：2026-12-02  
> **对照代码基线**：`origin/main` `f60b8a99`（1.5.1 待发版）及 1.5.0 瘦身定稿（`docs/research/2026-11-29-slim-down/`）  
> **口径声明**：严格区分**【事实】**（本会话实际读取的代码、GitHub Issues、API 返回或公开网页原文）与**【推断】**（基于证据的频次判断、成本估算与产品建议）。对于存在反爬、登录墙或 JS 渲染壳导致本机无法直接打开全文的渠道（如小米社区 SPA 页、Reddit 429 限流页、知乎/酷安/App Store Mac 页动态评论），文中均明确标明「仅经检索摘要核对 / 原页未能直读」，**不编造任何链接、日期或用户原话**。

---

## 1. 一句话结论 + Top 5 推荐

### 一句话结论

**【事实 + 推断】** 在 1.5.0/1.5.1 瘦身并稳固「扫码直连米家 + HA 双源 + 局域网 miIO + 键盘流盲搜 + 安全确认/撤销」底座后，MenuBarHome 已经解决了米家用户「无官方 PC/Mac 端、不想频繁掏手机、App 广告卡顿、明文凭据不安全」的头号刚需；当前真正高频、适合桌面菜单栏/托盘解决且尚未覆盖的核心缺口，集中在**「活跃设备一键过滤」「用户自建轻量虚拟灯组/跨源同步调光」「单设备/场景精简全局快捷键（建议从 1.5.0 精简项中有条件带回）」「双端顶栏/托盘常用状态与一键钉选补齐」**以及**「轻量一次性延时关（建议有限度带回）」**。

### Top 5 推荐（按「需求强度 × 桌面端适配度 ÷ 实现成本」排序）

| 排名 | 推荐方向 | 需求强度 | 桌面端适配度 | 粗估成本 | 核心理由与 1.5.0 瘦身关系 |
| :---: | :--- | :---: | :---: | :---: | :--- |
| **1** | **点击顶部「开启中」胶囊一键过滤活跃设备** | 中高 | 极高 | **S** | **【事实】** 顶部「我家现在 · N 台开启」摘要行已存在（`HomeStore+Metrics.swift:15-23`），但 `DeviceListCut` 只有全部/房间/类型三态；设备多时用户只想看「现在亮着/开着哪几台」并点关其中几台，比盲按「全关」再撤销更精准（对标 `Itsyhome #24`）。零新协议、零持久化、性价比最高。 |
| **2** | **轻量「用户自建虚拟灯组 + 可选房间灯光一键聚合」MVP** | 极高 | 极高 | **M** | **【事实】** 跨品牌/跨协议（米家 Mesh + Wi-Fi 挂灯 + HA）灯组在米家原生无法混建或不同步；HA 原生 `light.group` 调亮度会误点亮原本关闭的灯。桌面面板空间寸土寸金，1 张灯组卡顶 4–10 个筒射灯。**与 `#617` 关系**：不恢复纯视觉文件夹 `DeviceGroup`，而是以极简控制卡形态重塑 `#617` 砍掉的 `RoomAutoGroup` 核心价值（详见第 3 节）。 |
| **3** | **单设备 / 场景极简全局快捷键（有限度带回 `#617` 删减项）** | 中高 | 极高 | **S–M** | **【事实】** `MiHome-Windows #28 / #39` 连续多位用户求单设备快捷键，也是 `Itsyhome`、`HomePanel`、`Deskmate` 的核心差异化卖点。**显式建议从 1.5.0 `#617` 精简中带回极简子集**：仅保留 ≤4 个全局热键槽位（切换指定低风险灯/开关/场景），不恢复习语 HUD 与复杂规则，严格走 `ManualControlPolicy` 与锁屏拦截。 |
| **4** | **顶栏/托盘「一瞥即得 + 一键直切」补齐与扩展** | 高 | 极高 | **S–M** | **【事实】** macOS 已有 `menuBarPinnedReadouts`（`HomeStore+Metrics.swift:58-95`，最多 2 项文本读数），但缺 PM2.5/CO2/门窗门锁状态，且不能作为独立按钮直接点击开关；Windows 端仅在鼠标悬停 Tooltip 显示摘要（`speechGuard.ts:667`），托盘无法直接展示实时功率/温度或右键常用设备快捷切换（对比 `HassTray`、`MiHome-Windows #20`、`HA Taskbar Menu`）。 |
| **5** | **快捷一次性「延时关闭」（有限度带回 `#607` 定时子集）** | 中高 | 极高 | **M** | **【事实】** `hass-xiaomi-miot #3048`（2026-11-13）与桌面用户普遍吐槽「只想让台灯/风扇/插座 15 或 30 分钟后关掉，却要进 App 建自动化」。**显式建议有限度带回 `#607` 删除的定时能力中的单一高频子集**：仅提供内存态一次性快捷倒计时（`15/30/60 分钟后关闭`），不恢复周期规则库与跨休眠补执行，到期前锁屏或休眠唤醒超时即作废提醒。 |

---

## 2. 痛点全景对照表（每个痛点一行）

> 风险面标注严格对照 [`AGENTS.md` / `CLAUDE.md`](../../../AGENTS.md#L14-L19) 定义的 5 类高风险面：
> **① 凭据/钥匙串/传输边界**｜**② 设备控制写入/二次确认/`allOffTargets`/锁屏拦截**｜**③ 数据迁移/跨源去重/黄金语料语义**｜**④ 自动更新/代码签名/发版**｜**⑤ 跨平台契约/构建打包链**。

| 痛点 / 场景 | 证据（链接 + 日期 + 原话摘录 / 现象） | 出现频次判断 | 我们是否已覆盖（附代码 / 文档依据） | 桌面菜单栏是否适合解决 | 粗估实现成本 | 风险（参考 5 类高风险面） |
| :--- | :--- | :---: | :--- | :---: | :---: | :--- |
| **1. 跨品牌/跨协议自建灯组与同步调光（不误亮关着的灯）** | • `XiaoMi/ha_xiaomi_home#1581`（2025-12-30）：`"yeelink.light.color1在灯组里,通过ha控制灯组开关,亮度,色温,yeelink.light.color1均没反应"`（[GitHub](https://github.com/XiaoMi/ha_xiaomi_home/issues/1581)）<br>• `XiaoMi/ha_xiaomi_home#1385`（2025-08-24）：非中枢网关虚拟灯组状态不同步（[GitHub](https://github.com/XiaoMi/ha_xiaomi_home/issues/1385)）<br>• `al-one/hass-xiaomi-miot#2724`（2025-12-18）：`mijia.light.group3` `"运行一周左右之后，灯组会发生断联的情况"`（[GitHub](https://github.com/al-one/hass-xiaomi-miot/issues/2724)）<br>• SMZDM `a2q9g9rd`（2026-01-21）：用户不得不用米家极客版建 5 个变量才实现两灯跨品牌亮度/色温双向同步（[SMZDM](https://post.smzdm.com/p/a2q9g9rd/)）<br>• B 站 `BV1bw1KBLEHa` 评论 `sylviazcm`（2026-10-11）：`"通过一个按键建一个分组的控制，其中一个灯其他按键打开，另一个关闭，当我按分组控制按键，会怎么样？"`（[B站](https://www.bilibili.com/video/BV1bw1KBLEHa)）<br>• Reddit `r/homeassistant` 检索摘要（[1p2172s](https://www.reddit.com/r/homeassistant/comments/1p2172s/i_built_a_home_assistant_integration_to_sync_rgb/)，原页受 429 限制未直读）：HA 原生灯组调亮度/色温会误点亮关闭成员，催生 `Light Sync Master`；`Itsyhome` 已用 `brightnessSliderChanged` 仅写已亮灯（[GroupMenuItem+Actions.swift](https://github.com/nickustinov/itsyhome-macos/blob/main/macOSBridge/MenuItems/GroupMenuItem+Actions.swift)） | **极高**<br>【推断】 | **部分覆盖**：仅识别米家云端 `group.*`（`MiCloudClient.swift:574-615`、`HomeStore+Metrics.swift:156-175` `hideGroupedLights`）；纯 HA `light` 组不折叠成员；**不支持在应用内自建灯组/跨源合控**（`DeviceGroup` 与 `RoomAutoGroup` 已于 `#617` 删除） | **极适合**（折叠面板密集射灯卡 + 一键同步调光） | **M** | **②**（并发写入/撤销/确认/锁屏拦截）；若加跨端黄金配置则涉 **③** |
| **2. 面板「只看当前开启中设备」一键过滤** | • `Itsyhome#24`（2026-02-06）：`"One of the main things a lot of Home Assistant users like to see is whats on in the home - lights, AC's, Fans, etc' Would be nice that the first submenu at the top would be an 'active' menu..."`（[GitHub](https://github.com/nickustinov/itsyhome-macos/issues/24)）<br>• 米家与 HA 社区普遍反馈：设备 >30 台时逐房间排查哪盏灯忘关很繁琐（【推断】） | **中高**<br>【推断】 | **部分覆盖**：顶部已有「我家现在」活跃设备数统计（`HomeStore+Metrics.swift:15-23`），口令支持 `"现在哪些灯开着"`（`LocalIntentParser.swift`），但**无一键筛选胶囊只看开启中卡片**（`DeviceListCut` 仅全/房/类） | **极适合**（点顶部胶囊即滤出活跃设备，精准点关） | **S** | **无**（纯只读内存筛选视图） |
| **3. 单设备 / 单场景全局快捷键（不打开面板盲操）** | • `MiHome-Windows#28`（2026-10-28）：`"能否为某个设备的某个功能，或者某个场景设置快捷键。最好能给小爱音箱也设置一个语音输入的快捷键"`（[GitHub](https://github.com/huanyuejue/MiHome-Windows/issues/28)）<br>• `MiHome-Windows#39`（2026-11-15）：`"建议：希望增加各个设备开关的快捷键"`（[GitHub](https://github.com/huanyuejue/MiHome-Windows/issues/39)）<br>• `Itsyhome` README（2026）与 `HomePanel`（`1x96xi4`）均以单设备快捷键为高赞卖点 | **中高**<br>【事实+推断】 | **未覆盖（1.5.0 `#617` 刻意移除）**：现仅保留面板呼出热键 `⌥M` / `Alt+M`（`HotkeyShortcut.swift`）与需外挂工具触发的 URL Scheme（`AppURLCommand.swift`） | **极适合**（比呼出面板再搜回车快两跳，桌面独有优势） | **S–M** | **②**（必须严格走 `ManualControlPolicy`、锁屏拦截，高风险设备禁盲写） |
| **4. 菜单栏 / 托盘常驻读数扩展与 Windows 补齐 + 独立一键开关** | • `MiHome-Windows#20`（2026-10-24）：`"对于插座来讲还是功率更实用一些，官方的那么大一片面板就显示个开关，给官方提了多次显示功率也没有回应"`（[GitHub](https://github.com/huanyuejue/MiHome-Windows/issues/20)）<br>• `Itsyhome#125`（2026-05-29）：`"pin specific temperature sensors to the menu bar"`（[GitHub](https://github.com/nickustinov/itsyhome-macos/issues/125)）与 `#105`（CO2 读数）<br>• `HA Forum t/1034785`（2026-11-15 `HassTray`）：`"Is the pergola open, how much is the solar making, turn the living room light off..."`（[HA Forum](https://community.home-assistant.io/t/1034785)） | **高**<br>【事实+推断】 | **macOS 部分覆盖 / Windows 缺失**：macOS 已有 `menuBarTargetId` + 最多 2 项 `menuBarPinnedReadouts`（`HomeStore+Metrics.swift:32-95`），但**缺 PM2.5/CO2/门窗门锁读数、不能作独立按钮直接点击切换**；Windows 仅在托盘 Tooltip 展示文本（`speechGuard.ts:667`），无常驻读数或右键直控菜单 | **极适合**（Zero-click 一瞥即得是菜单栏灵魂） | **S**（macOS） / **M**（Windows） | 低风险；若增加点击菜单栏直接写开关则涉 **②** |
| **5. 单个设备「快捷延时关闭 / 倒计时」（15/30/60 分钟后关）** | • `hass-xiaomi-miot#3048`（2026-11-13）：请求 `yeelink.light.lamp22` 的 `delay-off action`（[GitHub](https://github.com/al-one/hass-xiaomi-miot/issues/3048)）<br>• `Reddit r/homeassistant` 检索摘要（[1xdhecr](https://www.reddit.com/r/homeassistant/comments/1xdhecr/a_home_assistant_restart_silently_cancels_any/)、[1ux1qiv](https://www.reddit.com/r/homeassistant/comments/1ux1qiv/smart_timer_timers_autooff_and_schedules_for_any/)，原页受 429 限制未直读）：HA 重启会丢失延时、社区专门造 `Smart Timer` 卡片<br>• 社区检索摘要（知乎/小米社区，无登录未直读原帖）：用户抱怨米家单品缺少直观快捷倒计时入口，常需进自动化或插件二级菜单配置 | **中高**<br>【推断】 | **未覆盖（1.5.0 `#607` 刻意移除）**：`ScheduledCommand` 与口令延时短语（`delayCases`）在 `#607` 随事件自动化一并删除 | **适合**（右键/抽屉快捷倒计时 15m/30m 关挂灯/风扇，比写自动化快） | **M** | **②**（合盖休眠唤醒后不能盲目补写高风险设备，见 `ADR-0019`） |
| **6. 米家摄像头实时画面（及多路监控网格 / 门铃自动弹窗）** | • SMZDM `a826r0g6`（2026-11-07）：`"看摄像头，是评论区被问得最狠的功能，也是最大的分水岭：‘可以看监控吗’‘有没有摄像头客户端’被反复追问"`（[SMZDM](https://post.smzdm.com/p/a826r0g6/)）<br>• `MiHome-Windows#17/#30/#32`（2026-10/11）、`MijiaDeck#1–#5`（2026-10/11，含 `#4` `"多个摄像头能不能都布置在一页展示，向监控室那样"` [GitHub](https://github.com/Songmanual/MijiaDeck/issues/4)）<br>• `V2EX t/1249821` `@putaozhenhaochi`（2026-10-19）：`"哎 还是没法看小米摄像头实时画面"`（[V2EX](https://www.v2ex.com/t/1249821)）<br>• B 站 `BV1BaHg6mEEF` 评论（2026-10-26）：`"能看到摄像头就好了"` | **极高**<br>【事实】 | **仅 HA 源覆盖 / 米家直连已主动退出**：1.5.0 `#605/#608` 彻底移除米家 P2P/`go2rtc`/`ffmpeg`/云台/画中画自动弹出；现仅 HA 摄像机支持实时画面（macOS 置顶小窗 / Windows 模态框），米家摄像机仅剩电源/夜视/侦测 | **需求强但米家直连侧工程性价比极差**（仅 HA 侧多路网格可考虑） | **L+**（重启米家 P2P） / **M–L**（HA 2×2 网格） | **①、②、⑤**（私有 P2P/回环代理、二进制打包体积与公证地狱） |
| **7. 本地只读查询 / Webhook / SSE 事件流（极客自动化、Stream Deck、AI Agent 闭环）** | • 少数派 `post/113794`（2026-08-25）：介绍 `mi-home-cli` 解决 `"传统米家/MIoT 工具最劝退的一点是：控制设备要记一串 did... mi -o json get 台灯 brightness ... mi watch 门锁"`（[少数派](https://sspai.com/post/113794)）<br>• `V2EX t/1210247`（2026-05-04 `mijia-control`）：用 REST+MCP+CLI 让 AI 管米家（[V2EX](https://www.v2ex.com/t/1210247)）<br>• `MiHome-Windows#27/#29/#41`（2026-10/11）：求 CLI / MCP / 设备事件推送（[GitHub](https://github.com/huanyuejue/MiHome-Windows/issues/29)）<br>• `HN 46967898`（2026-02-11 `Itsyhome`）：极客盛赞 webhook + SSE 事件流 + Stream Deck（[HN](https://news.ycombinator.com/item?id=46967898)）<br>• SMZDM `anvxw50p`（2026-08-21）：超级小爱 2.0 PC 版卡 3 款新小米本+内测资格+积分收费（[SMZDM](https://post.smzdm.com/p/anvxw50p/)） | **中**<br>【事实】 | **部分覆盖（仅单向写入）**：1.5.0 `#600` 移除 Raycast/CLI/MCP/App Intents；仅保留 `menumijia://` / `menubarhome://` URL Scheme（`AppURLCommand.swift`），**无状态读取返回、无 SSE 事件流** | **适合极客子集**（无需重启伴生打包，仅轻量本机只读端点即可补全闭环） | **M** | **①、②**（若加局部 HTTP 端口须严格 `127.0.0.1` 鉴权与防 CSRF） |
| **8. 扫地机器人「指定房间 / 选区清扫」与模式快切** | • `hass-xiaomi-miot#2381`（2025-02-20）& `#2532`（2025-06-03）：`Xiaomi X20 Max Won’t Clean Specific Rooms`（[GitHub](https://github.com/al-one/hass-xiaomi-miot/issues/2532)）<br>• `MijiaLAN#1`（2026-11-04）：扫地机缺开始清扫/回充动作（[GitHub](https://github.com/iPocket-APP/MijiaLAN/issues/1)）<br>• `Itsyhome#174`（2026-10-23）：请求支持扫地机（[GitHub](https://github.com/nickustinov/itsyhome-macos/issues/174)）<br>• Reddit `r/RobotVacuums` 检索摘要（[1lnaocq](https://www.reddit.com/r/RobotVacuums/comments/1lnaocq/cleaning_automation_for_xiaomi_s10/)，原页受 429 限制未直读）：用户不得不建 Scene 才能只扫指定房间 | **高**<br>【推断】 | **部分覆盖**：`VacuumSpec` 仅提供全屋「开始清扫 / 暂停 / 回充」（`ClassicDeviceCardView.swift:936-960`）及次要 `mode` 控件；**不支持按房间/选区清扫**（仅当米家 App 预先建好对应手动场景时可从「快捷」触发） | **中**（桌面吃完外卖点扫厨房很自然，但各品牌扫地机选区 `aiid` 协议极度碎片化） | **L**（原生协议适配） / **S**（在扫地机抽屉聚合关联场景） | **②**（启动扫地机属高风险确认操作） |
| **9. 无线开关事件可视化 & 强电开关断电离线提示** | • `XiaoMi/ha_xiaomi_home#1582`（2025-12-30）：双键无线开关 `XMWXKG01YL` `"号称7种按法只有3种生效"`（[GitHub](https://github.com/XiaoMi/ha_xiaomi_home/issues/1582)）<br>• `XiaoMi/ha_xiaomi_home#1878`（2026-11-28）：中枢网关虚拟事件全部只显示「虚拟事件发生」（[GitHub](https://github.com/XiaoMi/ha_xiaomi_home/issues/1878)）<br>• `MiHome-Windows#2`（2026-08-29 双键开关）& `mijia-control#2`（2026-06-30 多控开关）<br>• SMZDM `aggq6m57`（2026-09-14）& `aqrx2pe2`（2026-09-05）：家人误按物理开关致灯离线、开关转无线逻辑复杂 | **高**<br>【事实+推断】 | **部分覆盖**：支持多键强电开关分键（`splitParentDid`）及「这是灯」标灯免确认（`SwitchLightMarks`）；但**无纯无线开关事件提示/虚拟按压入口**，也未对离线灯提示「可能物理开关断电」 | **中低**（物理开关本身在墙上，桌面主要是看状态/排查离线与触发对应场景） | **S–M** | **低**（若仅展示状态与排查文案，无写入风险） |
| **10. 电脑上下文自动触发家居（开会/游戏/锁屏关灯、Wi-Fi 自动切家）** | • `MiHome-Windows#24/#25/#26/#34`（2026-10/11）：求 Wi-Fi 切家庭、开机执行场景、全屏游戏执行场景（[GitHub #26](https://github.com/huanyuejue/MiHome-Windows/issues/26)）<br>• `Reddit r/homeassistant` 检索摘要（`Deskmate` `1wonbk8`、`HASS Connect` `1wjrx9m`）：将 PC 锁屏/麦克风/全屏占用回传 HA<br>• `Itsyhome`（2026）：支持按 Wi-Fi SSID 自动切换家/办公室；`MenuBarHome PR #209`（2026-11-17）外部贡献者反映规则与定时打架 | **中高**<br>【事实+推断】 | **未覆盖（1.5.0 `#607` 刻意移除）**：事件自动化引擎及定位/日历/专注/麦克风等权限已在 `#607` 全删 | **两极分化**：自动发写指令易冲突且权限敏感；**仅按 Wi-Fi 自动切换当前显示家庭**很轻量 | **S**（Wi-Fi 切视图）/ **L**（完整自动化引擎） | 完整引擎涉 **② + 系统敏感权限**；仅切展示家庭无写入风险 |
| **11. 搜索框直接 `@小爱` 播报或静默执行（不用先找音箱卡片点抽屉）** | • `MiHome-Windows#6`（2026-08-30）：多台小爱音箱指定回复音箱（[GitHub](https://github.com/huanyuejue/MiHome-Windows/issues/6)）<br>• `V2EX t/1249821` `@Thorc`（2026-10-18）：点赞托盘直接控制小爱音箱（[V2EX](https://www.v2ex.com/t/1249821)） | **中**<br>【事实+推断】 | **部分覆盖**：音箱抽屉已支持 per-speaker「播报 / 指令」文本控制及「放歌 / 停闹钟」（`SpeakerSpec`、`#646`）；缺搜索框一键 `@小爱` 直达语法 | **高**（配合 `⌥M` 盲打喊家人吃饭/静音发指令） | **S** | **②**（静默指令可能控高风险设备，须保留确认或仅限播报直达） |
| **12. 设备「假离线」人话诊断 & 详情副标题优先商品名** | • SMZDM `aggq6m57`（2026-09-14）：12 例米家离线反馈中 2 例为 App 假离线、多例为路由器 2.4G/IP 冲突（[SMZDM](https://post.smzdm.com/p/aggq6m57/)）<br>• `MiHome-Windows#44`（2026-11-27）：`"小爱音箱正常 但是软件显示离线"`（[GitHub](https://github.com/huanyuejue/MiHome-Windows/issues/44)）<br>• `MiHome-Windows#35`（2026-11-08）：详情副标题应显示商品名而非英文型号（[GitHub](https://github.com/huanyuejue/MiHome-Windows/issues/35)）<br>• `ha_xiaomi_home#1868`（2026-11-19）：短暂重连反复弹离线通知建议延迟防抖 | **高**<br>【事实】 | **大部分覆盖**：已有本地诊断复制、HTTP 426 重扫提示、`#635` 断连保底、`Shared/deviceLabels.json` 中文名映射；但离线原因提示仍偏技术向，部分冷门机型副标题仍露原始 `model` | **高** | **S** | **无**（纯展示与告警防抖） |
| **13. 告别官方 App 广告卡顿、支持多账号/多地区/共享家庭无空家污染** | • App Store 米家 CN `13943982427`（2026-04-10）：`"米家强制要求账号必须保留至少一个自建家庭，哪怕这个自建家庭0房间、0设备"`（[App Store](https://apps.apple.com/cn/app/id957323480)）<br>• `hass-xiaomi-miot#2921`（2026-08-13）：自有家庭与共享家庭混在列表分不清（[GitHub](https://github.com/al-one/hass-xiaomi-miot/issues/2921)）<br>• `MiHome-Windows#43`（2026-11-26 港澳地区）& `ha_xiaomi_home#1650`（2026-02-12 区域登录失败）<br>• 酷安/B 站/Reddit `r/Xiaomi` 长期吐槽米家 App 开屏广告、商城弹窗、滑动掉帧 | **极高**<br>【事实】 | **已覆盖**：零广告；支持多区域（CN/SG/DE/US/RU）、多小米账号、自有+共享家庭加载与「全部家庭」合并；唯需注意初次选家时自动跳过 0 设备空自建家庭的兜底 | **极适合**（已成 MenuBarHome 核心护城河） | **S**（仅跳过空家庭小补丁） | **无** |
| **14. 门锁开锁事件实时弹窗 / 远程开锁** | • `XiaoMi/ha_xiaomi_home#1213`（2025-06-27）、`#1696`（2026-03-30）、`#1846`（2026-11-01）：门锁状态与室内外开锁事件缺失或延迟（[GitHub #1846](https://github.com/XiaoMi/ha_xiaomi_home/issues/1846)） | **中**<br>【事实】 | **按安全策略只读覆盖**：展示电量与锁状态（已上锁/已开锁/虚掩/卡住/未知）；MIoT 云端不开放远程开锁 | **只读安全状态适合；远程开锁绝不该在桌面做** | — | **①、②**（远程开锁极高危；云端门锁事件轮询在独立米家会话下不稳定） |
| **15. 插座逐日电费账本 & 设备健康周报** | • `XiaoMi/ha_xiaomi_home#1243/#1788/#1820`（2025–2026）：插座功率与电量精度问题（[GitHub #1820](https://github.com/XiaoMi/ha_xiaomi_home/issues/1820)） | **低–中**<br>【推断】 | **已于 1.5.0 `#610` 刻意精简**：保留「当前功率 + 硬件累计电量 + 高功率长开安全守护」，整删 31 天电费账本与健康周报 | **不适合**（属重型能源仪表盘职责，适合 HA Energy 或手机端） | — | **不建议回流** |

---

## 3. 灯组专题（重点深挖）

### 3.1 需求证据：用户到底在痛什么？

**【事实】** 来自开源集成 Issue、中文社区实操帖与桌面端竞品反馈的交叉证据显示，灯组痛点并非「找不到开关」，而是以下四类高频摩擦：

1. **跨品牌 / 跨协议无法在米家建原生灯组**：
   - 无主灯装修家庭通常混用小米自营射灯、Yeelight 吸顶灯/挂灯、第三方 Mesh 筒灯与灯带，甚至同时接入涂鸦/HomeKit/HA。米家 App 原生灯组（`mijia.light.group3` 等 `group.*`）强依赖同协议/同固件族；`XiaoMi/ha_xiaomi_home#1581`（2025-12-30）报告 `yeelink.light.color1` 在灯组里通过 HA 控制开关/亮度/色温全无反应；跨品牌往往根本无法合组，只能靠写自动化硬凑。
   - **SMZDM `a2q9g9rd`（2026-01-21）**：用户为了实现「客厅主灯与背景灯」跨品牌色温与亮度同步，被迫在米家极客版中建 5 个变量与 4 条反向自动化流程才能「勉强达到无感联动」。
2. **原生灯组与 HA 灯组的「不同步 / 假在线 / 误唤醒关闭成员灯」通病**：
   - `XiaoMi/ha_xiaomi_home#1385`（2025-08-24）与社区讨论指出：非中枢网关下的蓝牙 Mesh 或 Wi-Fi 灯组只是「虚拟灯组」，外部开关或无线开关操作成员灯后，灯组状态经常滞后或不更新；`al-one/hass-xiaomi-miot#2724`（2025-12-18）记录 6 颗 Mesh 2.0 组成的 `mijia.light.group3` 运行一周后整组断联。
   - **局部开灯 vs 整组调光的经典冲突**：B 站 `BV1bw1KBLEHa`（2025-10-31）评论区用户 `sylviazcm`（2026-10-11）提问：「其中一个灯其他按键打开，另一个关闭，当我按分组控制按键会怎么样？」；Reddit `r/homeassistant`（`1p2172s` 检索摘要）与 `XiaoMi/ha_xiaomi_home#646`（2025-01-14）共同指出：HA 原生 `light.group` 只要其中几盏亮着就显示整组开启，一旦在面板拖动群组亮度或色温滑块，**会把原本刻意关着的成员灯一并唤醒点亮**，迫使 HA 用户去装 HACS 插件 `Light Sync Master`。
3. **单灯卡片爆炸，桌面面板首屏密度过高**：
   - 客厅 6 个射灯 + 2 条灯带 + 1 个主灯 = 9 张磁贴。用户坐到电脑前不需要单独调节第 3 颗射灯，只想把「客厅射灯」或「书房氛围灯」当作 1 张卡片开关、调亮度和调色温。
4. **桌面竞品的验证**：
   - `Itsyhome` 同时提供两套机制（已核对源码 [DeviceGroup.swift](https://github.com/nickustinov/itsyhome-macos/blob/main/macOSBridge/Models/DeviceGroup.swift) 与 [GroupMenuItem+Actions.swift](https://github.com/nickustinov/itsyhome-macos/blob/main/macOSBridge/MenuItems/GroupMenuItem+Actions.swift)）：① 按房间/顶层自动折叠同类设备的 **Auto groups**（`"All lights"`）；② 允许用户跨房间自定义 **Device groups**，且**明确在 `brightnessSliderChanged` 中仅向「当前已开启 (`isOn`)」的成员写亮度**（只有全灭状态下拖动才全开），并支持展开子菜单单独微调成员灯。2026-12-01 作者又在 `#15` 宣布 `3.4.0` 直接读取并编辑 Apple Home 原生 `HMServiceGroup`。

### 3.2 用户想要的具体形态（拆解四层诉求）

| 诉求层级 | 具体行为预期 | 真实必要性（【推断】） |
| :--- | :--- | :---: |
| **L1：一键齐开齐关** | 多盏指定的灯（比如客厅 4 颗射灯、或「书房挂灯 + 台灯 + 灯带」）合并成一张主卡，点图标齐开/齐关，全灭时显示灭、任一在线开启即显示亮并标注 `2/4`。 | **核心刚需** |
| **L2：同步调亮度 / 色温（且不误亮未开启的灯）** | 展开灯组抽屉拖亮度或色温滑块时，只同步改变**组内当前已开启**的灯（若全部关闭时拖动亮度 >0 则一并点亮），且仅暴露成员交集能力（支持亮度才出亮度条、支持色温才出公共色温区间）。 | **核心差异化体验** |
| **L3：跨品牌、跨小米账号、跨源（Mi + HA）混组** | 允许把米家云端的屏幕挂灯与 HA 接入的 Yeelight/Aqara/Hue 灯带放进同一个本地灯组；不回写、不污染米家云端或 HA 拓扑。 | **桌面端独有优势** |
| **L4：开关与展开成员单控 + 隐藏成员灯** | 可选折叠组成员灯（复用现有 `hideGroupedLights` 思路），同时在灯组详情抽屉底部或长按/展开区允许临时单独开关某一颗灯。 | **高频加分项** |

### 3.3 米家 App / HA / 竞品现状 vs MenuBarHome 1.5.1 现状

- **米家 App**：原生仅允许同协议/兼容固件建 `group.*`；跨品牌或跨账号无法建组，改靠极客版变量同步门槛极高。
- **Home Assistant**：`light.group` 虽能跨品牌，但调光易误唤醒已关成员灯；且在 MenuBarHome 1.5.1 中，**HA 侧的 `light.*` 灯组实体既不会折叠其成员灯，也无法识别成员状态做防误唤醒**（`DeviceSynthesizer.swift:955-997` 仅把 HA `light.*` 当普通单灯渲染；`lightGroupOwners` 仅由 `MiCloudProvider` 的 `v2/groupv2/query_status` 填充，见 `DeviceSynthesizer.swift:264-266` 与 `DeviceDeduplicator.swift:520`）。
- **MenuBarHome 1.5.1 现状**：
  - 仅支持读取米家云端预先建好的 `group.*`（`MiCloudClient.swift:574-615`），并在 `DeviceSynthesizer.reconcileLightGroups`（`DeviceSynthesizer.swift:559-608`）中修补「成员全离线/全关时虚拟灯组仍显示亮」的云端 bug；开启 `hideGroupedLights` 时折叠成员卡，但「全关」、口令（如 `"客厅灯调到50%"`）、场景仍可见成员灯。
  - **缺口**：用户不能在 MenuBarHome 内部创建、编辑自定义灯组；无法将「米家挂灯 + HA 氛围灯」合组；也没有房间级的快速灯光合控 UI。

### 3.4 与 1.5.0 删除自定义分组（#617）的关系 —— 必须说清的关键区分

**【事实】** 经核查 `git show bf62fc20` 与 `docs/research/2026-11-29-slim-down/01-neon-review-r1.md`（R1 第 131 行 **A6**），1.5.0 `#617` 删除了两个表面听起来像「分组」、实则截然不同的功能：
1. **自定义分组文件夹（`DeviceGroup` / `GroupPrefs`，原 `DeviceLayout.swift:216-237` + `ClassicGroupNamePrompt.swift`）**：这是**纯视觉收纳文件夹**（例如把卡片归入「灯光」「电器」可折叠区块），**没有联合开关，也没有统一亮度/色温滑块**，却重度侵入双端拖拽排序和网格布局代码。→ **结论：1.5.0 删得完全正确，不应带回视觉文件夹。**
2. **房间自动按类胶囊（`RoomAutoGroup`，原 `RoomAutoGroup.swift` + `HomeStore+RoomGroups.swift` + `roomAutoGroup.ts` + `roomGroupActions.ts`）**：它才是真正能**按房间把 ≥2 盏灯（及窗帘/插座/风扇/空调）聚合成一颗可点击开关+平均亮度的控制胶囊**！它在 `#617` 被归入「面板花活（P4）」与氛围快照、圆弧手柄一并整包删掉。

**【推断】** 换言之：**用户痛点要的是「控制级虚拟灯组（1 张卡同时控多灯）」，不是「布局级折叠文件夹」。** 1.5.0 砍掉布局文件夹守住了经典面板的干净，但也连带把唯一的 UI 级多灯群控入口（`RoomAutoGroup`）一起砍没了。

### 3.5 给 MenuBarHome 的推荐方案（最小可行版本 MVP）

建议采用**「控制层轻量虚拟灯组卡 + 跨源无感聚合」MVP**，**不恢复**视觉文件夹和复杂自动化规则：

1. **数据结构（本地 ViewPreference，不改云端拓扑）**：
   - 新增极简 `LocalLightGroup`：`id`（前缀 `localgroup:`）、`name`、`roomId`（可选，支持「全局/跨房」或归属某房间）、`memberDeviceIds: [String]`（使用 `CanonicalDeviceRegistry` 规范 ID，天然支持**跨小米账号 + 跨 HA 双源混组**）、`hideMembers: Bool`（默认 `true`，复用现有 `foldedDeviceIds` 折叠通道）。
   - **仅限 `.light` 及已标记为灯的墙壁开关（`SwitchLightMarks`）加入灯组**：避免把风扇、插座、窗帘、车库门塞进灯组引发安全确认逻辑爆炸（高风险写入归「全关」和场景管，不塞进灯组）。
2. **渲染与交互（严格沿用现有 `ClassicDeviceCardView` 磁贴契约）**：
   - 在面板中直接合成一张标准的 `.light(LightSpec)` 虚拟卡片（图标点按齐开/齐关；名称/展开抽屉调**公共交集能力**——只要成员均在线且支持亮度即出亮度条，支持色温则出色温条并取交集区间 `[max(minK), min(maxK)]`）。
   - **防误唤醒规则（关键体验超越原生 HA/米家）**：
     - 拖动灯组亮度/色温滑块时，**仅向组内当前已开启（`isOn == true`）的在线成员下发**；仅当组内全部成员都关闭且用户把亮度拖到 `> 0` 时，才顺带点亮并设亮度（对齐 `Itsyhome GroupMenuItem+Actions.swift` 实践）。
   - **抽屉内附带极简成员芯片列表**：在灯组详情抽屉最底部列出 2–8 个成员小开关胶囊，方便偶尔只单独关掉其中一颗灯而不破坏折叠。
3. **安全与系统边界集成**：
   - **复用既有写入保护**：每成员独立走 `ManualControlPolicy`（若包含未标灯开关则弹窗确认）、锁屏拦截、乐观写锁（`writeEpoch`）与 10/15 秒撤销横幅（记录每个成员写前状态以真实回滚）。
   - **不与 `allOffTargets` 重复计数**：将虚拟灯组卡排除在 `allOffTargets` 与 `QuickAction` 之外，或保持现行 `#189` 口径——「展示层折叠成员，批量/全关层仍展开为真实成员灯」——避免同一个物理灯在全关与撤销时被写两次。
   - **顺带补齐 HA 原生 `light` 组折叠（可选 S 级外挂）**：识别 HA `light.*` 实体携带的 `attributes["entity_id"]` 数组，映射到已知成员设备 ID 注入 `lightGroupOwners`，让 HA 原生灯组也能享受 `hideGroupedLights` 折叠。
4. **配套入口（低成本补充）**：在面板右键「编辑/设置 → 管理灯组」或「+ 新建灯组」弹窗勾选 2+ 盏灯即可创建，不引入拖拽叠卡建文件夹手势（防止重新污染编辑模式拖拽排序）。

---

## 4. 明确不建议做的（以及理由）

以下方向尽管在社区存在声音（部分已在 1.5.0 主动裁剪或写入 `.out-of-scope/`），**基于实证与架构成本评估，明确不建议纳入后续规划**：

1. **恢复米家摄像机私有 P2P 实时画面、`go2rtc`/`ffmpeg` 捆绑与云台（1.5.0 `#605/#608` 已删）**
   - **理由**：**【事实】** 虽然摄像头在全网呼声第一（SMZDM `a826r0g6`、`MiHome-Windows #17/#30/#32`、`MijiaDeck #1–#5`），但小米私有 P2P/TUTK 协议无官方稳定接口，新机型（如 C700）长期打不开，需随包捆绑 40MB+ `go2rtc`/`ffmpeg` 二进制并维护进程守护、签名公证与孤儿清理（#14、#623）。HA 摄像机链路已能稳定承接此需求；重走米家私有 P2P 会直接毁掉 1.5.0 的轻量（7.7 MB DMG）与稳定性成果。
2. **恢复自定义视觉分组文件夹（`DeviceGroup`/`GroupPrefs`，1.5.0 `#617` 已删）**
   - **理由**：**【事实】** 仅用于网格视觉收纳而无联合控制能力，却重度耦合双端布局、拖拽手势与快照基线；用上文「控制级虚拟灯组」+ 已有「房间胶囊 / 置顶常用」即可彻底替代。
3. **恢复完整本地「事件自动化规则引擎」（锁屏/日历/专注/麦克风触发，1.5.0 `#607` 已删）**
   - **理由**：**【事实 + 推断】** 笔记本随时合盖/带出门，非 24/7 家庭服务器，本地事件触发极易与米家/HA 既有定时打架误关设备（参见 `PR #209` 实际事故），且需要日历/定位/专注等敏感系统权限，背离菜单栏快捷遥控定位。（注：唯「按当前 Wi-Fi/子网自动切换默认显示家庭」不发写指令，属于低风险视图便利，可单独低优先级评估。）
4. **7×24 常驻无头网桥、内置 Matter Bridge 或手机伴生端（`.out-of-scope/` 已否决）**
   - **理由**：**【事实】** Matter Bridge 要求 7×24 在线且需 CSA/Attestation 与独立协议栈，笔记本合盖即全屋断连；云端高频轮询换 Matter 订阅也会直接触发小米云端 426/风控（详见 [常见问题（FAQ）](../../faq.zh-CN.md)）。
5. **恢复自选 AI 大模型助手与语音听写（1.5.0 `#604` 已删）**
   - **理由**：**【事实】** 桌面核心不可替代场景是「不便出声时的静音打字/键盘盲操」（SMZDM `a826r0g6`、X `@tuolaji2024` 对比小爱音箱已验证），本机规则引擎 `LocalIntentParser` 已零延迟、零 Key 泄露风险覆盖开关/调光/调温/查状态，外挂云端 LLM 属于低性价比负优化。
6. **恢复插座 31 天电费账本、健康周报与多 Brand 独立电视桥（1.5.0 `#599/#610` 已删）**
   - **理由**：**【事实】** 重型统计报表、能源账本与多品牌私有协议插件（LG/DDC）维护面无限扩大，Home Assistant 本身就是更好的能源看板与多品牌聚合层；MenuBarHome 只需保留「实时功率 + 累计电量 + 异常安全告警」的轻量信息密度。
7. **远程开锁（米家门锁控制写入）**
   - **理由**：**【事实】** 米家云端 MIoT 自身不开放常规远程开锁（仅带直播/特定验证协议，且 `XiaoMi/ha_xiaomi_home#1696` 显示门锁事件尚且错乱），在电脑桌面放置一键开锁违反最基本的入户安防底线；保持门锁只读状态卡片是正确边界。

---

## 附：本轮调研渠道核查与可访问性说明

| 渠道 | 实际核查结果与访问边界说明（2026-12-02） |
| :--- | :--- |
| **GitHub（主仓与竞品/生态）** | 经 `gh` API 实读：`MenuBarHome`、`XiaoMi/ha_xiaomi_home`、`al-one/hass-xiaomi-miot`、`huanyuejue/MiHome-Windows`、`nickustinov/itsyhome-macos`（含 `GroupMenuItem` 源码）、`Songmanual/MijiaDeck`、`iPocket-APP/MijiaLAN`、`handsomejustin/mijia-control`、`PiotrMachowski/Home-Assistant-Taskbar-Menu`、`jaba0x/HassTray`、`geethakash/HomePanel`（100% 原始日期与全文）。 |
| **V2EX / B站 / HN / HA 社区** | 经公开 JSON API 实读：V2EX Topics/Replies API（`t/1249821`、`1238949`、`1225988`、`1210247`、`1097994`）、B 站视频详情与评论 API（`BV1sj4F61Eqz`、`BV1hunb6HERf`、`BV1qEy5zaEUh`、`BV1BaHg6mEEF`、`BV1bw1KBLEHa`、`BV1LF8FzEEfS`）、HN Algolia API（`46967898`）、HA Community Discourse JSON（`t/930629`、`983614`、`1034785`、`1036264`、`333941`）。 |
| **什么值得买 / 少数派 / App Store CN** | 经公开网页直读提取出版时间与正文/评价：`post.smzdm.com/p/{a2q9g9rd,a26x497p,a826r0g6,anvxw50p,a502d893,a95g7w67,aggq6m57,aqrx2pe2}/`、`sspai.com/post/{113794,94916,70089}`、`apps.apple.com/cn/app/id957323480`。 |
| **Reddit / 小米社区 / 知乎 / 酷安 / Mac App Store 评论** | **受限于访问边界**：`reddit.com` 直连返回 `429/登录页`，`web.vip.miui.com`（如 `postId=40805784`）为 JS SPA 空壳，知乎/酷安/Mac App Store 动态评论区在无登录状态下无法直接抓取完整原帖与精确日期。上述来源在表格中仅作为`search_web`检索佐证并明确标注受限状态，未将其当作可直读原话引用。 |

## 决策（2026-12-02）

用户批准本轮只做：① 点顶部「N 台开启」只看开启中设备；② 自建灯组 MVP。快捷键（#617）与延时关（#607）属 1.5.0 刚删减项，本轮不带回。
